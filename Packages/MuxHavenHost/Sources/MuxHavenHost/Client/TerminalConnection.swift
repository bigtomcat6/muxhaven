import Foundation
import Synchronization
import MuxHavenCore

/// The attachment and grant epoch a view observed when it produced an input, focus or resize
/// event. A remote adapter admits the event against this exact pair so a newer grant never
/// inherits work queued for an older one.
public struct TerminalInputAuthorization: Equatable, Sendable {
    public let attachmentID: UUID
    public let epoch: UUID

    public init(attachmentID: UUID, epoch: UUID) {
        self.attachmentID = attachmentID
        self.epoch = epoch
    }
}

/// Optional capability for hosts that can validate an event against the authorization observed
/// by the view. Local hosts keep the unqualified `TerminalHost` methods.
public protocol AuthorizedInputTerminalHost: TerminalHost {
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID,
                   authorization: TerminalInputAuthorization) async throws
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int,
                authorization: TerminalInputAuthorization) async throws
    func setFocus(_ attachmentID: UUID, focused: Bool,
                  authorization: TerminalInputAuthorization) async
}

/// The client side of one attachment, shared by every client view.
///
/// It attaches once, delivers the view's input, grid size and focus to the Host in the order the
/// view produced them, and detaches only after everything sent before `close()`. Messages sent
/// while the attachment is still being set up wait for it, so a program never receives a
/// keystroke ahead of the focus change that preceded it.
public final class TerminalConnection: Sendable {
    public enum Message: Equatable, Sendable {
        case input([UInt8])
        case resize(columns: Int, rows: Int)
        case focus(Bool)
    }

    private enum Event: Sendable {
        case message(Message, TerminalInputAuthorization?)
        case close
    }

    private let events: AsyncStream<Event>.Continuation
    private let fencedHost: (any AuthorizedInputTerminalHost)?
    private let claudePermissions: ClaudePermissionBridge

    /// - Parameter onInputSent: receives only the accepted input byte count, never the bytes.
    ///   It runs after the Host accepts the input so failed delivery is not reported as sent.
    /// - Parameter onAttachment: receives the synchronized attachment identity, or nil after
    ///   synchronization loss while the stream stays open.
    /// - Parameter onStreamClosed: receives the unexpected end of the attachment's update
    ///   stream. Synchronization loss keeps the stream open and is reported through `onAttachment`.
    /// - Parameter onUpdate: receives the attachment's presentation updates, in order, on the main actor.
    public init(
        host: any TerminalHost,
        terminalID: TerminalSessionID,
        openCodeNativeTabsRevision: Int? = nil,
        onUnavailable: @escaping @MainActor @Sendable () -> Void = {},
        onAttached: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
        onInputSent: (@Sendable (Int) -> Void)? = nil,
        onAttachment: @escaping @MainActor @Sendable (UUID?) -> Void = { _ in },
        onStreamClosed: @escaping @MainActor @Sendable () -> Void = {},
        onUpdate: @escaping @MainActor @Sendable (PresentationUpdate) -> Void
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        events = continuation
fencedHost = host as? any AuthorizedInputTerminalHost
        // Capture the optional capability locally: the delivery task must not capture `self`,
        // or its strong reference would keep the connection alive and skip `deinit`, which is
        // what detaches a connection dropped without `close()`.
        let fencedHost = fencedHost
        // A client-initiated close cancels the receiving task, which also ends its
        // stream iteration. Only an end before close is an unexpected disconnection.
        let closing = TerminalConnectionClosing()
        let claudePermissions = ClaudePermissionBridge(host: host, terminalID: terminalID)
        self.claudePermissions = claudePermissions
        Task {
            let attachment = try? await host.attach(terminalID, openCodeNativeTabsRevision: openCodeNativeTabsRevision)
            if let attachment {
                claudePermissions.setAttachment(attachment.id)
                await onAttached(attachment.controlling)
            } else { claudePermissions.setAttachment(nil); await onAttachment(nil); await onUnavailable() }
            let receiving = attachment.map { attachment in
                Task {
                    var synchronized = false
                    for await update in attachment.updates {
                        if case .synchronization(let ready) = update {
                            if !ready { synchronized = false; await onAttachment(nil) }
                            continue
                        }
                        await onUpdate(update)
                        if case .bytes = update, !synchronized { synchronized = true; await onAttachment(attachment.id) }
                    }
                    // The stream ended without an explicit close. Synchronization loss
                    // keeps the stream open and is reported through onAttachment(nil);
                    // reaching here means the transport itself closed.
                    if !closing.isClosing {
                        await onStreamClosed()
                    }
                    await onAttachment(nil)
                }
            }
            delivery: for await event in stream {
                switch event {
                case .message(.input(let bytes), let authorization):
                    if let authorization {
                        // An event that carried event-time authorization must never fall back to
                        // an unqualified method: that would let a newer grant inherit it.
                        guard let fencedHost else { continue }
                        if (try? await fencedHost.sendInput(
                            bytes, to: terminalID, authorization: authorization)) != nil {
                            onInputSent?(bytes.count)
                        }
                    } else if (try? await host.sendInput(bytes, to: terminalID)) != nil {
                        onInputSent?(bytes.count)
                    }
                case .message(.resize(let columns, let rows), let authorization):
                    if let authorization {
                        guard let fencedHost else { continue }
                        try? await fencedHost.resize(
                            terminalID, columns: columns, rows: rows,
                            authorization: authorization)
                    } else {
                        try? await host.resize(terminalID, columns: columns, rows: rows)
                    }
                case .message(.focus(let focused), let authorization):
                    guard let attachment else { continue }
                    if let authorization {
                        guard let fencedHost else { continue }
                        await fencedHost.setFocus(
                            attachment.id, focused: focused, authorization: authorization)
                    } else {
                        await host.setFocus(attachment.id, focused: focused)
                    }
                case .close:
                    closing.close()
                    continuation.finish()
                    break delivery
                }
            }
            receiving?.cancel()
            await receiving?.value
            claudePermissions.setAttachment(nil)
            await onAttachment(nil)
            if let attachment { await host.detach(attachment.id) }
        }
    }

    deinit {
        // A connection dropped without `close()` still detaches after its pending messages.
        events.finish()
    }

    public func send(_ message: Message,
                     authorization: TerminalInputAuthorization? = nil) {
        events.yield(.message(message, authorization))
    }

    /// Detaches after every message sent before this call; later messages are dropped.
    public func close() {
        events.yield(.close)
        events.finish()
    }

    /// Watches the current attachment's Host-validated managed Claude question.
    /// The first value is the current question or nil; cancellation revokes this
    /// viewer. A Host without revision 1 returns an already-finished stream.
    public func claudePermissionRequests() async -> AsyncStream<ClaudePermissionRequest?> {
        await claudePermissions.requests()
    }

    /// Sends one verdict through the current attachment. The Host rechecks the
    /// exact attachment and pending request; no status is changed optimistically.
    public func answerClaudePermission(_ requestID: UUID,
                                       decision: ClaudePermissionDecision) async {
        await claudePermissions.answer(requestID, decision: decision)
    }
}

/// A Sendable reference to the close flag shared by the connection's two tasks.
///
/// Swift 6.2 rejects capturing the noncopyable `Atomic` in the receiving task
/// while the delivery task can also write it. A Mutex-backed reference keeps the
/// flag shared and Sendable without an isolation escape.
private final class TerminalConnectionClosing: Sendable {
    private let closed = Mutex(false)

    func close() { closed.withLock { $0 = true } }
    var isClosing: Bool { closed.withLock { $0 } }
}

/// Serializes the attachment identity shared by the connection's main delivery
/// task and the permission API. Each attached lifetime invalidates permission
/// streams created for the previous attachment.
private final class ClaudePermissionBridge: @unchecked Sendable {
    private let host: any TerminalHost
    private let terminalID: TerminalSessionID
    private let lock = NSLock()
    private var attachment: UUID?
    private var waiters: [CheckedContinuation<UUID?, Never>] = []
    private var streams: [UUID: (generation: UUID, task: Task<Void, Never>, continuation: AsyncStream<ClaudePermissionRequest?>.Continuation)] = [:]
    private var generation = UUID()

    init(host: any TerminalHost, terminalID: TerminalSessionID) {
        self.host = host; self.terminalID = terminalID
    }

    func setAttachment(_ id: UUID?) {
        let current = lock.withLock { () -> (generation: UUID, streams: [(generation: UUID, task: Task<Void, Never>, continuation: AsyncStream<ClaudePermissionRequest?>.Continuation)], waiters: [CheckedContinuation<UUID?, Never>]) in
            attachment = id
            generation = UUID()
            let values = Array(streams.values)
            streams.removeAll()
            let pending = waiters
            waiters.removeAll()
            return (generation, values, pending)
        }
        for waiter in current.waiters { waiter.resume(returning: id) }
        for value in current.streams {
            value.task.cancel()
            value.continuation.finish()
        }
    }

    private func currentAttachment() async -> UUID? {
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock { () -> UUID?? in
                if let attachment { return .some(attachment) }
                waiters.append(continuation)
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }

    func requests() async -> AsyncStream<ClaudePermissionRequest?> {
        guard let attachment = await currentAttachment() else {
            return AsyncStream { $0.finish() }
        }
        let id = UUID()
        let pair = AsyncStream<ClaudePermissionRequest?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let streamGeneration = lock.withLock { generation }
        let task = Task { [weak self, host, terminalID] in
            let stream = await host.watchClaudePermission(terminalID, attachmentID: attachment)
            for await value in stream {
                guard let self else { break }
                let current = self.lock.withLock { self.generation == streamGeneration && self.attachment == attachment }
                guard current else { break }
                pair.continuation.yield(value)
            }
            pair.continuation.finish()
        }
        let active = lock.withLock { () -> Bool in
            guard generation == streamGeneration, self.attachment == attachment else { return false }
            streams[id] = (streamGeneration, task, pair.continuation)
            return true
        }
        if !active { task.cancel(); pair.continuation.finish(); return pair.stream }
        pair.continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            let task = self.lock.withLock { self.streams.removeValue(forKey: id)?.task }
            task?.cancel()
        }
        return pair.stream
    }

    func answer(_ requestID: UUID, decision: ClaudePermissionDecision) async {
        guard let attachment = await currentAttachment() else { return }
        try? await host.answerClaudePermission(requestID, decision: decision,
                                               terminal: terminalID,
                                               attachmentID: attachment)
    }
}
