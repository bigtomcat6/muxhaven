import Foundation
import SwiftTerm

/// Queue-confined PTY outbox. The active write remains charged until its completion.
struct TerminalWriteQueue {
    private static let maximumReplyBytes = 65_536
    enum Outcome: Equatable, Sendable {
        case written, notRunning, contextPublication
    }

    struct Write {
        let id = UUID()
        var bytes: [UInt8]
        let isReply: Bool
        /// Admitted control epoch. Queued control writes are discarded when the
        /// exact grant is revoked; an already submitted kernel write is not.
        let epoch: UUID?
        /// Monotonic submission time for tracing; replies remain untraced.
        let enqueuedAt: UInt64?
        let completion: (@Sendable (Outcome) -> Void)?
    }
    private var pending: [Write] = []
    private var active: Write?
    private var replyBytes = 0
    private var stopped = false

    mutating func enqueue(_ bytes: [UInt8], isReply: Bool, epoch: UUID? = nil,
                          enqueuedAt: UInt64? = nil,
                          completion: (@Sendable (Outcome) -> Void)? = nil) -> Bool {
        guard !stopped else { return false }
        if isReply {
            guard bytes.count <= Self.maximumReplyBytes - replyBytes else { return false }
            replyBytes += bytes.count
        }
        // Coalesce adjacent replies, but never move them past user input or
        // across control epochs whose revocation must own its reply.
        if isReply, epoch == nil, let last = pending.indices.last,
           pending[last].isReply, pending[last].epoch == nil {
            pending[last].bytes += bytes
        } else {
            pending.append(Write(bytes: bytes, isReply: isReply, epoch: epoch,
                                 enqueuedAt: enqueuedAt, completion: completion))
        }
        return true
    }

    /// Discard queued work for one revoked control epoch. The active kernel write
    /// stays charged and reports its own result; it cannot be replayed.
    mutating func cancelPending(epoch: UUID) {
        guard !stopped else { return }
        var kept: [Write] = []
        var cancelled: [Write] = []
        for write in pending {
            if write.epoch == epoch { cancelled.append(write) } else { kept.append(write) }
        }
        pending = kept
        for write in cancelled {
            if write.isReply { replyBytes -= write.bytes.count }
            write.completion?(.notRunning)
        }
    }

    /// Drop queued user input without touching replies or an already submitted
    /// kernel write. A reviewed context publication owns the next terminal turn;
    /// those input bytes must not reach the PTY.
    mutating func cancelPendingUserInput() {
        guard !stopped else { return }
        var kept: [Write] = []
        for write in pending {
            if write.isReply { kept.append(write) } else { write.completion?(.contextPublication) }
        }
        pending = kept
    }

    var nextPending: Write? {
        guard !stopped, active == nil else { return nil }
        return pending.first
    }

    mutating func next() -> Write? {
        guard nextPending != nil else { return nil }
        let write = pending.removeFirst()
        active = write
        return write
    }

    mutating func complete(_ id: UUID, succeeded: Bool) {
        guard let write = active, write.id == id else { return }
        guard succeeded else { stop(); return }
        active = nil
        if write.isReply { replyBytes -= write.bytes.count }
        write.completion?(.written)
    }

    /// A final channel error can follow a complete kernel write during child exit.
    /// Settle that write from its byte count, but fail unsent work and stop the stream.
    @discardableResult
    mutating func complete(_ id: UUID, result: Result<Int, LocalProcessError>, expectedBytes: Int) -> Bool {
        let accepted: Bool
        let healthy: Bool
        switch result {
        case .success(let written): accepted = written == expectedBytes; healthy = accepted
        case .failure(.writeFailed(_, let written)): accepted = written == expectedBytes; healthy = false
        case .failure: accepted = false; healthy = false
        }
        complete(id, succeeded: accepted)
        if !healthy { stop() }
        return healthy
    }

    /// Exit may be delivered before DispatchIO's final callback for a write already sent.
    /// Reject unsent work now, but let that accepted write report its actual byte result.
    mutating func finishAfterExit() {
        guard !stopped else { return }
        stopped = true
        let queued = pending
        pending.removeAll()
        replyBytes = active.flatMap { $0.isReply ? $0.bytes.count : nil } ?? 0
        for write in queued { write.completion?(.notRunning) }
    }

    mutating func stop(preservingActiveWrite: Bool = false) {
        stopped = true
        let unfinished = preservingActiveWrite ? [] : active.map { [$0] } ?? []
        let queued = pending
        if !preservingActiveWrite { active = nil }
        pending.removeAll()
        replyBytes = active.map { $0.isReply ? $0.bytes.count : 0 } ?? 0
        for write in unfinished + queued { write.completion?(.notRunning) }
    }
}
