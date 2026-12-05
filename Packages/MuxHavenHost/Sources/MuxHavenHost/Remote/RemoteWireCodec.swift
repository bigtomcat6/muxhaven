import Foundation
import MuxHavenCore

public enum RemoteWireError: Error, Equatable, Sendable {
    case invalidLength(Int), readTooLarge, excessiveDepth, excessiveCollection
    case truncatedFrame, truncatedSnapshot, invalidSnapshot, connectionChanged, closed
    case unvalidatedFrames, invalidValidationState
}

/// Regular authenticated-session framing only. Pairing and local HostWire are separate protocols.
public enum RemoteWireCodec {
    public static let maximumReadBytes = 65_536
    public static let maximumJSONDepth = 16
    public static let maximumBodyBytes = RemoteProtocolLimits.maximumFrameBytes - 4

    public static func encode(_ message: RemoteMessage) throws -> Data {
        try validateCollections(message)
        let body = try message.encodedFrame()
        guard !body.isEmpty, body.count <= maximumBodyBytes else { throw RemoteWireError.invalidLength(body.count) }
        try preflight(body)
        let size = UInt32(body.count)
        var frame = Data([UInt8(size >> 24), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)])
        frame.append(body)
        return frame
    }

    fileprivate static func validateCollections(_ message: RemoteMessage) throws {
        switch message.payload {
        case .catalogue(.update(let records)), .catalogue(.page(_, let records, _)):
            guard records.count <= RemoteProtocolLimits.maximumHistoryRecords else { throw RemoteWireError.excessiveCollection }
        default: break
        }
    }

    /// Scan bytes before Foundation allocates decoded containers. ASCII JSON punctuation cannot occur
    /// inside a UTF-8 continuation byte; escaped quotes/backslashes must not affect nesting.
    fileprivate static func preflight(_ body: Data) throws {
        struct Container { var commas = 0 }
        var containers: [Container] = []
        var inString = false
        var escaped = false
        for byte in body {
            if inString {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { inString = false }
                continue
            }
            switch byte {
            case 34: inString = true
            case 91, 123:
                guard containers.count < maximumJSONDepth else { throw RemoteWireError.excessiveDepth }
                containers.append(Container())
            case 93, 125:
                if !containers.isEmpty { containers.removeLast() }
            case 44:
                if !containers.isEmpty {
                    let index = containers.count - 1
                    containers[index].commas += 1
                    guard containers[index].commas < RemoteProtocolLimits.maximumPreviewLines else {
                        throw RemoteWireError.excessiveCollection
                    }
                }
            default: break
            }
        }
        // Foundation remains responsible for full JSON grammar, mismatched delimiters and UTF-8.
    }
}

/// Owned by one connection task/actor. Accumulates only one validated body and four header bytes;
/// never reserves capacity based on an unvalidated announcement. Any parse failure is terminal.
public struct RemoteWireDecoder: Sendable {
    private var header = Data()
    private var body = Data()
    private var expectedBodyBytes: Int?
    private var identity: (connection: UUID, generation: UUID)?
    private var snapshot = RemoteSnapshotSequence()
    private var closed = false
    private let deferPresentationValidation: Bool
    private var pendingValidations = 0

    /// Live clients defer presentation validation so each decoded message can observe attachment
    /// registration changes made while dispatching preceding messages from the same socket read.
    public init(deferPresentationValidation: Bool = false) {
        self.deferPresentationValidation = deferPresentationValidation
    }

    /// Nonterminal local detach/cancel. Retains header/body bytes and authenticated identity:
    /// partially received frames must finish parsing, never be discarded from the byte stream.
    public mutating func removeAttachment(_ id: UUID) { snapshot.removeAttachment(id) }

    /// Deferred mode only: call exactly once for EVERY returned message, in wire order, after
    /// connection-sequence validation and preceding dispatch has updated the current registry.
    /// False means inactive presentation: still account its wire sequence, then ignore its content.
    /// No old attachment IDs are retained. All framing/Core validation happens even for late frames.
    public mutating func validatePresentation(_ message: RemoteMessage, activeAttachmentIDs: Set<UUID>) throws -> Bool {
        guard !closed else { throw RemoteWireError.closed }
        do {
            guard deferPresentationValidation, pendingValidations > 0 else { throw RemoteWireError.invalidValidationState }
            guard activeAttachmentIDs.count <= RemoteProtocolLimits.maximumAttachmentsPerClient else {
                throw RemoteWireError.excessiveCollection
            }
            guard identity?.connection == message.connectionID, identity?.generation == message.generation else {
                throw RemoteWireError.connectionChanged
            }
            let attachmentID: UUID?
            switch message.payload {
            case .snapshot(let chunk): attachmentID = chunk.attachmentID
            case .delta(let delta): attachmentID = delta.attachmentID
            default: attachmentID = nil
            }
            if let attachmentID, !activeAttachmentIDs.contains(attachmentID) {
                pendingValidations -= 1
                return false
            }
            try snapshot.accept(message)
            pendingValidations -= 1
            return true
        } catch {
            cancel()
            throw error
        }
    }
    public var bufferedByteCount: Int { header.count + body.count }

    /// Switches the pinned envelope identity exactly once, after a verified hello has
    /// established the Host-minted connection/generation. A client sends no other frame
    /// before receiving that hello, so no already-buffered application frame can be
    /// reinterpreted under the new identity.
    public mutating func switchIdentity(connectionID: UUID, generation: UUID) {
        guard !closed else { return }
        identity = (connectionID, generation)
    }

    public mutating func append(_ bytes: Data) throws -> [RemoteMessage] {
        guard !closed else { throw RemoteWireError.closed }
        do {
            guard bytes.count <= RemoteWireCodec.maximumReadBytes else { throw RemoteWireError.readTooLarge }
            var offset = bytes.startIndex
            var result: [RemoteMessage] = []
            while offset < bytes.endIndex {
                if expectedBodyBytes == nil {
                    let count = min(4 - header.count, bytes.endIndex - offset)
                    header.append(contentsOf: bytes[offset..<(offset + count)])
                    offset += count
                    if header.count < 4 { break }
                    let length = header.reduce(0) { ($0 << 8) | Int($1) }
                    guard length > 0, length <= RemoteWireCodec.maximumBodyBytes else { throw RemoteWireError.invalidLength(length) }
                    expectedBodyBytes = length
                    header.removeAll(keepingCapacity: false)
                }
                if let length = expectedBodyBytes {
                    let count = min(length - body.count, bytes.endIndex - offset)
                    body.append(contentsOf: bytes[offset..<(offset + count)])
                    offset += count
                    if body.count == length {
                        try RemoteWireCodec.preflight(body)
                        let message = try RemoteMessage.decodeFrame(body)
                        try RemoteWireCodec.validateCollections(message)
                        if let identity {
                            guard identity.connection == message.connectionID, identity.generation == message.generation else {
                                throw RemoteWireError.connectionChanged
                            }
                        } else { identity = (message.connectionID, message.generation) }
                        if deferPresentationValidation { pendingValidations += 1 }
                        else { try snapshot.accept(message) }
                        result.append(message)
                        body.removeAll(keepingCapacity: false)
                        expectedBodyBytes = nil
                    }
                }
            }
            return result
        } catch {
            cancel()
            throw error
        }
    }

    /// Call on transport EOF AFTER dispatch/validation of every decoded message. Deferred mode
    /// rejects unvalidated frames rather than reporting a clean EOF without snapshot validation.
    public mutating func finish() throws {
        guard !closed else { throw RemoteWireError.closed }
        let truncated = expectedBodyBytes != nil || !header.isEmpty
        let incompleteSnapshot = snapshot.isInProgress
        let unvalidated = pendingValidations > 0
        cancel()
        if truncated { throw RemoteWireError.truncatedFrame }
        if unvalidated { throw RemoteWireError.unvalidatedFrames }
        if incompleteSnapshot { throw RemoteWireError.truncatedSnapshot }
    }

    public mutating func cancel() {
        closed = true
        header = Data(); body = Data(); expectedBodyBytes = nil; identity = nil; pendingValidations = 0
        snapshot = RemoteSnapshotSequence()
    }
}

/// Tracks only snapshot metadata, never a backing snapshot or presentation bytes.
struct RemoteSnapshotSequence: Sendable {
    private struct State: Sendable {
        let session: RemoteSessionReference
        let attachmentID: UUID
        let snapshotID: UUID
        let grid: TerminalGrid
        let totalBytes: Int
        var nextIndex = 0
        var receivedBytes = 0
    }
    private var current: State?
    var isInProgress: Bool { current != nil }
    mutating func removeAttachment(_ id: UUID) {
        if current?.attachmentID == id { current = nil }
    }
    mutating func accept(_ message: RemoteMessage) throws {
        if case .detach(let reference) = message.payload { removeAttachment(reference.attachmentID) }
        if case .delta(let delta) = message.payload, current?.attachmentID == delta.attachmentID {
            throw RemoteWireError.invalidSnapshot
        }
        guard case .snapshot(let chunk) = message.payload else { return }
        var state: State
        if let current { state = current }
        else {
            guard chunk.chunkIndex == 0 else { throw RemoteWireError.invalidSnapshot }
            state = State(session: chunk.session, attachmentID: chunk.attachmentID, snapshotID: chunk.snapshotID,
                          grid: chunk.grid, totalBytes: chunk.totalBytes)
        }
        guard chunk.session == state.session, chunk.attachmentID == state.attachmentID,
              chunk.snapshotID == state.snapshotID, chunk.grid == state.grid,
              chunk.totalBytes == state.totalBytes, chunk.chunkIndex == state.nextIndex,
              chunk.bytes.count <= state.totalBytes - state.receivedBytes else { throw RemoteWireError.invalidSnapshot }
        state.receivedBytes += chunk.bytes.count
        state.nextIndex += 1
        guard chunk.isLast == (state.receivedBytes == state.totalBytes) else { throw RemoteWireError.invalidSnapshot }
        current = chunk.isLast ? nil : state
    }
}
