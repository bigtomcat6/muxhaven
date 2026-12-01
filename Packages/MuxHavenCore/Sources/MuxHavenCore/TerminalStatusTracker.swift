import Foundation

public struct TerminalStatus: Codable, Equatable, Sendable {
    public var agent: AgentStatus
    public var monitoring: MonitoringState
    public var boundSession: HarnessSessionID?
    public var isStale: Bool
    public var attention: String?
    /// When the agent status last started: a change, a distinct identified outcome, or an
    /// unidentified outcome after input. Not when any signal last arrived.
    public var since: Date?
    public var lastTurnDuration: Duration?
    public var lastTurnResult: AgentTurnResult?
    public var evidence: StatusEvidence?
    /// Counts attention hints for the terminal's lifetime, so a repeated identical hint is still new.
    /// Clients mark hints read by remembering the sequence they have shown.
    public var attentionSequence: UInt64

    public init(
        agent: AgentStatus, monitoring: MonitoringState, boundSession: HarnessSessionID? = nil,
        isStale: Bool = false, attention: String? = nil, since: Date? = nil, lastTurnDuration: Duration? = nil,
        attentionSequence: UInt64 = 0, lastTurnResult: AgentTurnResult? = nil, evidence: StatusEvidence? = nil
    ) {
        self.agent = agent
        self.monitoring = monitoring
        self.boundSession = boundSession
        self.isStale = isStale
        self.attention = attention
        self.since = since
        self.lastTurnDuration = lastTurnDuration
        self.lastTurnResult = lastTurnResult
        self.evidence = evidence
        self.attentionSequence = attentionSequence
    }
}

/// Reduces ordered harness observations without interpreting terminal output or process exits.
public struct TerminalStatusTracker: Sendable {
    public private(set) var current: TerminalStatus
    private var agentTracker = AgentStatusTracker()
    private var turnStartedAt: Date?
    /// Identity of the last outcome applied for the bound session.
    private var lastOutcome: String?

    /// - Parameter attentionSequence: the previous tracker's value when a terminal starts another
    ///   harness, so the sequence never goes back.
    public init(monitoring: MonitoringState = .unavailable, attentionSequence: UInt64 = 0) {
        let agent: AgentStatus = monitoring == .lost ? .disconnected : .idle
        agentTracker = AgentStatusTracker(initialStatus: agent)
        current = TerminalStatus(agent: agent, monitoring: monitoring, isStale: false,
                                 attentionSequence: attentionSequence)
    }

    public mutating func apply(_ parsed: ParsedSignal, at time: Date = Date()) {
        // The explicit switch payload, not its optional envelope, is the binding authority.
        if case .bindSession(let session) = parsed.signal {
            guard current.boundSession != session else { return }
            let since: Date? = current.agent == .idle ? nil : time
            // A new harness session starts a new status, but hints keep counting for the terminal.
            current = TerminalStatus(agent: .idle, monitoring: current.monitoring,
                                     boundSession: session, isStale: false, since: since,
                                     attentionSequence: current.attentionSequence)
            agentTracker = AgentStatusTracker()
            turnStartedAt = nil
            lastOutcome = nil
            return
        }

        if let session = parsed.session, let bound = current.boundSession, session != bound {
            return
        }
        // Once bound, an unattributed status cannot speak for that session.
        if case .status = parsed.signal, current.boundSession != nil, parsed.session == nil {
            return
        }
        if current.boundSession == nil {
            current.boundSession = parsed.session
        }

        switch parsed.signal {
        case .status(let event):
            var newOutcome = false
            if event.isOutcome, let outcome = parsed.outcome {
                // A replayed outcome changes nothing, not even staleness.
                guard outcome != lastOutcome else { return }
                lastOutcome = outcome
                newOutcome = true
            }
            applyStatus(event, at: time, newOutcome: newOutcome)
            switch event {
            case .executionStarted:
                turnStartedAt = time
            case .executionSucceeded, .executionFailed, .executionCancelled:
                if let start = turnStartedAt, time >= start {
                    current.lastTurnDuration = .seconds(time.timeIntervalSince(start))
                } else {
                    current.lastTurnDuration = nil
                }
                if let result = current.lastTurnResult, let id = parsed.outcome,
                   result.outcome == id, result.session == current.boundSession {
                    current.lastTurnDuration = result.duration
                } else {
                    current.lastTurnResult = AgentTurnResult(status: current.agent, session: current.boundSession,
                        outcome: parsed.outcome, finishedAt: time, duration: current.lastTurnDuration)
                }
                turnStartedAt = nil
            default:
                break
            }
        case .bindSession:
            break
        case .attention(let text):
            current.attention = AttentionText.sanitize(text)
            current.attentionSequence &+= 1
        case .monitoring(let state):
            current.monitoring = state
            if state == .lost {
                applyStatus(.connectionLost, at: time)
            }
        case .evidence(let evidence):
            current.evidence = evidence
        case .turnResult(let result):
            guard result.session == current.boundSession,
                  [.completed, .failed, .cancelled].contains(result.status) else { return }
            current.lastTurnResult = result
            current.lastTurnDuration = result.duration
        }
    }

    /// Host-internal history handoff when a record's terminal lifetime is replaced on the
    /// same pinned core generation. This seeds only the previous result identity and the
    /// attention floor; current activity, monitoring, evidence, staleness, selection and
    /// generation remain whatever the replacement already reported.
    public mutating func adoptSurfaceResult(_ result: AgentTurnResult, attentionFloor: UInt64) -> Bool {
        guard let bound = current.boundSession, let session = result.session, session == bound,
              [.completed, .failed, .cancelled].contains(result.status) else { return false }
        if let existing = current.lastTurnResult, existing != result { return false }
        current.lastTurnResult = result
        current.lastTurnDuration = result.duration
        if let outcome = result.outcome {
            // Same identity replayed later is history, not a new completion.
            lastOutcome = outcome
        }
        current.attentionSequence = max(current.attentionSequence, attentionFloor)
        return true
    }

    public mutating func noteUserInput() {
        switch current.agent {
        case .waitingForInput, .completed, .failed, .cancelled:
            current.isStale = true
        default:
            break
        }
    }

    private mutating func applyStatus(_ event: AgentEvent, at time: Date, newOutcome: Bool = false) {
        agentTracker.apply(event)
        // The same outcome after the user typed belongs to a new turn (Codex reports completion
        // only); a snapshot after a reconnect never does.
        var repeatsAfterInput = current.isStale
        if case .resynchronized = event { repeatsAfterInput = false }
        // Identity is authoritative even when input for a queued next turn preceded the
        // previous completion's delivery, so no intervening input marked that result stale.
        if current.agent != agentTracker.status || repeatsAfterInput || newOutcome {
            current.agent = agentTracker.status
            current.since = time
        }
        current.isStale = false
    }
}

private extension AgentEvent {
    var isOutcome: Bool {
        switch self {
        case .executionSucceeded, .executionFailed, .executionCancelled: true
        default: false
        }
    }
}
