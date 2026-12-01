/// A harness-agnostic status shown on a terminal tab.
public enum AgentStatus: String, Codable, Sendable {
    case idle
    case working
    case retrying
    case waitingForInput
    case completed
    case failed
    case cancelled
    case disconnected
}

/// Normalized observations, produced by a version-specific harness adapter.
public enum AgentEvent: Equatable, Sendable {
    case executionStarted
    case retryScheduled
    case inputRequested
    case inputProvided
    case executionSucceeded
    case executionFailed
    case executionCancelled
    case connectionLost
    /// Uses an authoritative status snapshot after reconnect; never infers success.
    case resynchronized(AgentStatus)
}

/// Owns UI status transitions without inspecting terminal screen text.
public struct AgentStatusTracker: Sendable {
    public private(set) var status: AgentStatus

    public init(initialStatus: AgentStatus = .idle) {
        self.status = initialStatus
    }

    public mutating func apply(_ event: AgentEvent) {
        switch event {
        case .executionStarted, .inputProvided:
            status = .working
        case .retryScheduled:
            status = .retrying
        case .inputRequested:
            status = .waitingForInput
        case .executionSucceeded:
            status = .completed
        case .executionFailed:
            status = .failed
        case .executionCancelled:
            status = .cancelled
        case .connectionLost:
            status = .disconnected
        case .resynchronized(let snapshot):
            status = snapshot
        }
    }
}
