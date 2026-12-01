import Foundation

/// What a session row shows for its harness: only states the harness can actually report.
public enum StatusLabel: Equatable, Sendable {
    /// No harness is monitored in the terminal (for example a plain shell).
    case notMonitored
    /// The harness reports only finished turns, and none has finished yet.
    case completionOnly
    case working(since: Date?)
    case retrying(since: Date?)
    case waiting(since: Date?, stale: Bool)
    /// Verified pending requests retained while their current scope cannot be refreshed.
    case waitingUnconfirmed(since: Date?)
    case completed(stale: Bool, duration: Duration? = nil)
    case failed(stale: Bool, duration: Duration? = nil)
    case cancelled(stale: Bool, duration: Duration? = nil)
    case idle
    /// Reports arrive, but current activity cannot be verified from their state.
    case snapshotIncomplete
    case monitoringLost
    /// The harness has exited without an outcome to keep, for example a turn interrupted with Esc.
    case exited

    public static func label(for session: TerminalSession) -> StatusLabel {
        if session.process.isLive, let attention = session.openCodeAttention, let oldest = attention.oldest {
            return attention.complete && attention.navigationAvailable
                ? .waiting(since: oldest.firstObservedAt, stale: false)
                : .waitingUnconfirmed(since: oldest.firstObservedAt)
        }
        return label(for: session.activity)
    }

    public static func label(for activity: HarnessActivity?) -> StatusLabel {
        guard let activity else { return .notMonitored }
        let status = activity.status
        // After the harness exits, only an outcome is history worth showing.
        if activity.ended, ![.completed, .failed, .cancelled].contains(status.agent) { return .exited }
        if status.monitoring == .lost || status.agent == .disconnected {
            switch status.evidence?.ignoredReason {
            case .snapshotIncomplete?, .invalidSnapshot?, .unsupportedSchema?: return .snapshotIncomplete
            default: return .monitoringLost
            }
        }
        switch status.agent {
        case .idle:
            return activity.capabilities.contains(.started) ? .idle : .completionOnly
        case .working: return .working(since: status.since)
        case .retrying: return .retrying(since: status.since)
        case .waitingForInput: return .waiting(since: status.since, stale: status.isStale)
        case .completed: return .completed(stale: status.isStale, duration: status.lastTurnDuration)
        case .failed: return .failed(stale: status.isStale, duration: status.lastTurnDuration)
        case .cancelled: return .cancelled(stale: status.isStale, duration: status.lastTurnDuration)
        case .disconnected: return .monitoringLost
        }
    }
}
