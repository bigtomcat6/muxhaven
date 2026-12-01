import Foundation

/// Wire callbacks are ordered; actor tasks are not. Register only repository reads
/// before dispatch, so their following cancellation owns a token even before admission.
/// The lock protects the bounded registry; each token separately owns its cancellation/task.
final class RepositoryReadAdmission: @unchecked Sendable {
    final class Read: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var task: Task<Void, Never>?
        var isCancelled: Bool { lock.withLock { cancelled } }
        func install(_ task: Task<Void, Never>) {
            let cancel = lock.withLock {
                if cancelled { return true }
                self.task = task; return false
            }
            if cancel { task.cancel() }
        }
        func cancel() {
            let owned = lock.withLock {
                cancelled = true
                let owned = task; task = nil
                return owned
            }
            owned?.cancel()
        }
    }
    private let lock = NSLock()
    private var reads: [UUID: Read] = [:]
    func register(_ id: UUID) -> Read? {
        lock.withLock {
            guard reads.count < 18, reads[id] == nil else { return nil }
            let read = Read(); reads[id] = read; return read
        }
    }
    func cancel(_ id: UUID) { lock.withLock { reads[id] }?.cancel() }
    func finish(_ id: UUID, read: Read?) {
        guard let read else { return }
        lock.withLock { if reads[id] === read { reads.removeValue(forKey: id) } }
    }
    func cancelAll() {
        let owned = lock.withLock { let owned = Array(reads.values); reads.removeAll(); return owned }
        for read in owned { read.cancel() }
    }
}
