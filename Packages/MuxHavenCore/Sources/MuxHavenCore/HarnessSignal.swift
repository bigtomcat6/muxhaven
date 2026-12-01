public enum MonitoringState: String, Codable, Sendable {
    case unavailable, pushOnly, live, lost
}

public enum StatusSource: String, Codable, Sendable {
    case openCode, claudeCode, codex, terminal
    /// `start` / `end` announcements from MuxHaven's zsh integration; the payload is a `ShellIntegrationEvent`.
    case shellIntegration
    case openCodePlugin
}

public enum HarnessSignal: Equatable, Sendable {
    case status(AgentEvent)
    case bindSession(HarnessSessionID)
    case attention(String)
    case monitoring(MonitoringState)
    case evidence(StatusEvidence)
    case turnResult(AgentTurnResult)
}

public struct ParsedSignal: Equatable, Sendable {
    public let signal: HarnessSignal
    public let session: HarnessSessionID?
    /// The harness's own identity for a reported outcome (its turn, prompt or message), when the
    /// payload carries one. The same outcome delivered again is then a replay, not a new turn.
    public let outcome: String?

    public init(_ signal: HarnessSignal, session: HarnessSessionID? = nil, outcome: String? = nil) {
        self.signal = signal
        self.session = session
        self.outcome = outcome
    }
}
