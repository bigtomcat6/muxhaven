#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// One wire watch attempt. The lock orders cancellation against ACK/verdict
/// writes, including while an RPC handler is suspended on another owner.
final class ClaudePermissionWatch: @unchecked Sendable {
    let terminal: TerminalSessionID
    let attachment: UUID
    private enum State { case opening, live, cancelled }
    private let lock = NSLock()
    private var state = State.opening
    /// The control epoch that authorized this watch. Bound before the watch is
    /// activated so the terminal-queue verdict commit can compare against the
    /// exact current epoch after every await.
    private var boundControlEpoch: UUID?

    init(terminal: TerminalSessionID, attachment: UUID) {
        self.terminal = terminal
        self.attachment = attachment
    }

    var isLive: Bool { lock.withLock { state == .live } }
    var controlEpoch: UUID? { lock.withLock { boundControlEpoch } }
    func bindControlEpoch(_ epoch: UUID) -> Bool {
        lock.withLock {
            guard state != .cancelled else { return false }
            if let boundControlEpoch { return boundControlEpoch == epoch }
            boundControlEpoch = epoch
            return true
        }
    }
    func activate() -> Bool {
        lock.withLock {
            guard state == .opening else { return false }
            state = .live
            return true
        }
    }
    func cancel() { lock.withLock { state = .cancelled } }
    func whileLive(_ action: () -> Bool) -> Bool {
        lock.withLock { state == .live && action() }
    }

    /// The reader sees watch/cancel frames in order, even when actor tasks don't.
    final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var watches: [UUID: ClaudePermissionWatch] = [:]
        private var closed = false

        func open(_ id: UUID, terminal: TerminalSessionID, attachment: UUID) -> ClaudePermissionWatch? {
            lock.withLock {
                guard !closed, watches.count < 8, watches[id] == nil else { return nil }
                let watch = ClaudePermissionWatch(terminal: terminal, attachment: attachment)
                watches[id] = watch
                return watch
            }
        }

        func watch(_ id: UUID) -> ClaudePermissionWatch? { lock.withLock { watches[id] } }

        func close() {
            lock.withLock {
                closed = true
                for watch in watches.values { watch.cancel() }
            }
        }

        func retire(where shouldRetire: (UUID, ClaudePermissionWatch) -> Bool) -> [UUID: ClaudePermissionWatch] {
            lock.withLock {
                let retired = watches.filter(shouldRetire)
                for (id, watch) in retired {
                    watch.cancel()
                    watches.removeValue(forKey: id)
                }
                return retired
            }
        }
    }
}
#endif
