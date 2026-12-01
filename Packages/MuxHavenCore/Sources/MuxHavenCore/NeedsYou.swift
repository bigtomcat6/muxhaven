import Foundation

/// What the user has seen of one session, kept by the client (UI spec §5).
public struct ReadState: Codable, Equatable, Sendable {
    /// Set on each transition into completed or failed; cleared when the session is shown.
    public var unreadSince: Date?
    /// The attention sequence the user has seen.
    public var readAttentionSequence: UInt64
    /// When the client first saw an attention hint the user has not seen yet.
    public var attentionNoticedAt: Date?

    public init(unreadSince: Date? = nil, readAttentionSequence: UInt64 = 0, attentionNoticedAt: Date? = nil) {
        self.unreadSince = unreadSince
        self.readAttentionSequence = readAttentionSequence
        self.attentionNoticedAt = attentionNoticedAt
    }

    /// Updates for a new catalogue observation; `previous` is the activity observed before it.
    public mutating func observe(_ activity: HarnessActivity?, previous: HarnessActivity?, at now: Date) {
        guard let activity else { return }
        let status = activity.status
        if status.agent == .completed || status.agent == .failed,
           previous?.status.agent != status.agent || previous?.status.since != status.since {
            unreadSince = status.since ?? now
        }
        if status.attentionSequence < readAttentionSequence {
            readAttentionSequence = status.attentionSequence
        }
        if status.attentionSequence > readAttentionSequence, attentionNoticedAt == nil {
            attentionNoticedAt = now
        }
    }

    /// Marks what the session shows now as read.
    public mutating func markRead(_ activity: HarnessActivity?) {
        unreadSince = nil
        attentionNoticedAt = nil
        if let activity { readAttentionSequence = activity.status.attentionSequence }
    }
}

public enum NeedsYou {
    /// When the session started needing the user, or nil: waiting for input, not stale and the
    /// harness still running; failed or completed and unread; or an unread attention hint. An
    /// exited harness keeps its unread outcome and hints until they are read. The oldest reason wins.
    public static func since(activity: HarnessActivity?, read: ReadState, openCodeAttention: OpenCodeAttentionState? = nil) -> Date? {
        var reasons = activity?.ended == true ? [] : (openCodeAttention?.targets.map(\.firstObservedAt) ?? [])
        guard let activity else { return reasons.min() }
        let status = activity.status
        if status.agent == .waitingForInput, !status.isStale, !activity.ended {
            reasons.append(status.since ?? .distantPast)
        }
        if status.agent == .completed || status.agent == .failed, let unread = read.unreadSince {
            reasons.append(unread)
        }
        if status.attentionSequence > read.readAttentionSequence, let noticed = read.attentionNoticedAt {
            reasons.append(noticed)
        }
        return reasons.min()
    }
}
