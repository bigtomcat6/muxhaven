import Foundation
import MuxHavenCore

public enum RemoteOutputError: Error, Equatable, Sendable {
    case closed, connectionOverflow, inputOverflow, sequenceExhausted, tooManyAttachments, attachmentMismatch
    case attachmentOverflow(UUID), attachmentNotRegistered(UUID), attachmentClosing(UUID)
}

/// Owned by one connection task/actor. Charges include pending AND active frames, conservatively
/// reserved with a 20-digit envelope sequence. Queued messages retain typed values only; the selected
/// active frame retains encoded bytes only. Gateway owns the single bounded snapshot backing buffer.
public struct RemoteOutputScheduler: Sendable {
    public static let maximumControlBytes = 65_536
    public static let maximumBulkBytes = 1_048_576
    public static let maximumInputEvents = 256
    private enum Lane: Sendable { case control, bulk, presentation }
    private struct InputKey: Hashable, Sendable {
        let connectionID: UUID
        let generation: UUID
        let attachmentID: UUID
        let epoch: UUID
        init(_ grant: ControlGrant) {
            connectionID = grant.connectionID; generation = grant.generation
            attachmentID = grant.attachmentID; epoch = grant.epoch
        }
    }
    private struct Frame: Sendable {
        var message: RemoteMessage?
        var encoded: Data?
        let requestID: UUID
        let chargedBytes: Int
        let attachmentID: UUID?
        let lane: Lane
        let snapshotID: UUID?
        let lastSnapshotChunk: Bool
        let inputKey: InputKey?
        let decodedInputBytes: Int
    }
    private var frames: [Frame] = []
    private var active: Frame?
    private var snapshot = RemoteSnapshotSequence()
    private var snapshotOwner: (id: UUID, attachmentID: UUID)?
    private var nextSequence: UInt64? = 1
    public private(set) var registeredAttachments: Set<UUID> = []
    public private(set) var isClosed = false
    public init() {}

    public var controlByteCount: Int { byteCount(in: .control) }
    var activeRequestID: UUID? { active?.requestID }
    public var bulkByteCount: Int { byteCount(in: .bulk) }
    public var totalByteCount: Int { frames.reduce(0) { $0 + $1.chargedBytes } + (active?.chargedBytes ?? 0) }
    public func presentationBytes(for id: UUID) -> Int {
        frames.reduce(0) { $0 + ($1.lane == .presentation && $1.attachmentID == id ? $1.chargedBytes : 0) }
        + (active?.lane == .presentation && active?.attachmentID == id ? active?.chargedBytes ?? 0 : 0)
    }
    private func byteCount(in lane: Lane) -> Int {
        frames.reduce(0) { $0 + ($1.lane == lane ? $1.chargedBytes : 0) }
        + (active?.lane == lane ? active?.chargedBytes ?? 0 : 0)
    }

    /// A removed registration can still own its last in-flight frame until completion.
    public func ownsAttachment(_ id: UUID) -> Bool {
        registeredAttachments.contains(id) || active?.attachmentID == id
    }

    /// Gateway registers a current lifetime before starting producers. Removed IDs reject stale
    /// producers; no historical tombstone set is retained. A draining active write still owns a slot.
    public mutating func registerAttachment(_ id: UUID) throws {
        guard !isClosed else { throw RemoteOutputError.closed }
        if registeredAttachments.contains(id) { return }
        guard active?.attachmentID != id else { throw RemoteOutputError.attachmentClosing(id) }
        var owned = registeredAttachments
        if let id = active?.attachmentID { owned.insert(id) }
        guard owned.count < RemoteProtocolLimits.maximumAttachmentsPerClient else { throw RemoteOutputError.tooManyAttachments }
        registeredAttachments.insert(id)
    }

    public mutating func enqueue(_ message: RemoteMessage, attachmentID: UUID?) throws {
        guard !isClosed else { throw RemoteOutputError.closed }
        let lane: Lane
        let requiredAttachment: UUID?
        var inputKey: InputKey?
        var decodedInputBytes = 0
        switch message.payload {
        case .snapshot(let chunk): lane = .presentation; requiredAttachment = chunk.attachmentID
        case .delta(let delta): lane = .presentation; requiredAttachment = delta.attachmentID
        case .catalogue(.update), .catalogue(.page), .history(.page), .preview(.lines): lane = .bulk; requiredAttachment = nil
        case .continuityTransition(let transition): lane = .control; requiredAttachment = transition.attachmentID
        case .appliedSnapshot(let acknowledgement): lane = .control; requiredAttachment = acknowledgement.attachmentID
        case .input(let input):
            lane = .bulk; requiredAttachment = input.grant.attachmentID; inputKey = InputKey(input.grant)
            if case .input(let bytes) = input.event { decodedInputBytes = bytes.count }
        case .attach(.attached(let attachment)): lane = .control; requiredAttachment = attachment.attachmentID
        case .detach(let reference): lane = .control; requiredAttachment = reference.attachmentID
        case .requestControl(let request): lane = .control; requiredAttachment = request.attachmentID
        case .release(let grant), .ack(.controlGranted(let grant)): lane = .control; requiredAttachment = grant.attachmentID
        case .ack(.input(let id, _, _)), .ack(.synchronized(let id, _)): lane = .control; requiredAttachment = id
        default: lane = .control; requiredAttachment = nil
        }
        guard requiredAttachment == nil || requiredAttachment == attachmentID else { throw RemoteOutputError.attachmentMismatch }
        if let attachmentID, !registeredAttachments.contains(attachmentID) { throw RemoteOutputError.attachmentNotRegistered(attachmentID) }
        var snapshotID: UUID?
        var lastSnapshotChunk = false
        if case .snapshot(let chunk) = message.payload {
            if let snapshotOwner {
                guard snapshot.isInProgress, snapshotOwner.id == chunk.snapshotID,
                      snapshotOwner.attachmentID == chunk.attachmentID else { throw RemoteWireError.invalidSnapshot }
            }
            snapshotID = chunk.snapshotID; lastSnapshotChunk = chunk.isLast
        }
        // Reserve worst-case sequence width before admission, then discard the measured copy.
        let chargedBytes = try RemoteWireCodec.encode(resequence(message, to: UInt64.max)).count
        if let inputKey {
            var inputBytes = decodedInputBytes
            var inputEvents = 1
            var allInputEvents = 1
            for frame in frames + (active.map { [$0] } ?? []) {
                if frame.inputKey != nil { allInputEvents += 1 }
                if frame.inputKey == inputKey { inputBytes += frame.decodedInputBytes; inputEvents += 1 }
            }
            guard inputBytes <= RemoteProtocolLimits.maximumInputQueueBytes,
                  inputEvents <= Self.maximumInputEvents, allInputEvents <= Self.maximumInputEvents else {
                closePending()
                throw RemoteOutputError.inputOverflow
            }
        }
        switch lane {
        case .presentation:
            if let attachmentID, presentationBytes(for: attachmentID) + chargedBytes > RemoteProtocolLimits.maximumPresentationQueueBytes {
                removeAttachment(attachmentID)
                throw RemoteOutputError.attachmentOverflow(attachmentID)
            }
        case .control, .bulk:
            let cap = lane == .control ? Self.maximumControlBytes : Self.maximumBulkBytes
            guard byteCount(in: lane) + chargedBytes <= cap else {
                closePending()
                throw RemoteOutputError.connectionOverflow
            }
        }
        var nextSnapshot = snapshot
        try nextSnapshot.accept(message)
        snapshot = nextSnapshot
        if let snapshotID, let attachmentID { snapshotOwner = (snapshotID, attachmentID) }
        frames.append(Frame(message: message, encoded: nil, requestID: message.requestID,
                            chargedBytes: chargedBytes, attachmentID: attachmentID,
                            lane: lane, snapshotID: snapshotID, lastSnapshotChunk: lastSnapshotChunk,
                            inputKey: inputKey, decodedInputBytes: decodedInputBytes))
    }

    /// Priority controls can pass bulk/presentation only without overtaking earlier owned frames.
    /// Envelope sequences describe selected wire order; nested inputSequence remains untouched.
    /// Nil means no pending frame or one write already active. Errors poison pending connection work.
    public mutating func nextFrame() throws -> Data? {
        guard !isClosed else { throw RemoteOutputError.closed }
        guard active == nil, !frames.isEmpty else { return nil }
        do {
            guard let nextSequence else { throw RemoteOutputError.sequenceExhausted }
            let control = frames.indices.first { index in
                guard frames[index].lane == .control else { return false }
                guard let id = frames[index].attachmentID else { return true }
                return !frames[..<index].contains { $0.attachmentID == id }
            }
            var frame = frames.remove(at: control ?? 0)
            guard let message = frame.message else { throw RemoteOutputError.closed }
            let encoded = try RemoteWireCodec.encode(resequence(message, to: nextSequence))
            self.nextSequence = nextSequence == UInt64.max ? nil : nextSequence + 1
            frame.message = nil; frame.encoded = encoded
            active = frame
            return encoded
        } catch {
            closePending()
            throw error
        }
    }

    private func resequence(_ message: RemoteMessage, to sequence: UInt64) throws -> RemoteMessage {
        try RemoteMessage(version: message.version, requestID: message.requestID, connectionID: message.connectionID,
                          generation: message.generation, sequence: sequence, payload: message.payload)
    }

    /// Only after the matching awaited write completes. Failed/uncertain writes require cancel()
    /// AND closing TLS; never retry or replay the frame with this or a replacement sequence.
    public mutating func completeWrite() {
        if let active, let snapshotID = active.snapshotID, let id = active.attachmentID,
           snapshotOwner?.id == snapshotID, active.lastSnapshotChunk || !registeredAttachments.contains(id) {
            snapshotOwner = nil
        }
        active = nil
    }

    public mutating func removeAttachment(_ id: UUID) {
        registeredAttachments.remove(id)
        frames.removeAll { $0.attachmentID == id }
        snapshot.removeAttachment(id)
        if snapshotOwner?.attachmentID == id, active?.snapshotID != snapshotOwner?.id { snapshotOwner = nil }
    }

    private mutating func closePending() {
        isClosed = true
        frames = []; registeredAttachments = []; snapshot = RemoteSnapshotSequence(); snapshotOwner = nil
    }

    /// Owner cancels/awaits any transport write before releasing its final scheduler ownership.
    public mutating func cancel() { closePending(); active = nil }
}
