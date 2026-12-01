import MuxHavenCore

/// Message identities remain inside the version-specific Host adapter, not the shared wire format.
enum OpenCodeObservation: Sendable {
    case prompt(session: HarnessSessionID, message: String, created: Double)
    case assistant(session: HarnessSessionID, message: String, parent: String,
                   created: Double, completed: Double?, finish: String?)
    case signal(ParsedSignal)
    case inputRequest(session: HarnessSessionID, key: String, pending: Bool)
    case userUpdate(session: HarnessSessionID, message: String, created: Double)
    case unsupportedEvent(session: HarnessSessionID)

    var session: HarnessSessionID? {
        switch self {
        case .prompt(let session, _, _), .assistant(let session, _, _, _, _, _): session
        case .signal(let signal): signal.session
        case .inputRequest(let session, _, _), .userUpdate(let session, _, _), .unsupportedEvent(let session): session
        }
    }
}

/// Orders equal-timestamp messages as observed, ignores old replays, and bounds tie storage.
private struct OpenCodeMessageCursor: Sendable {
    private var timestamp: Double?
    private var seen: Set<String> = []
    private(set) var latest: String?

    func isNew(_ id: String, at time: Double) -> Bool {
        guard let timestamp else { return true }
        return time > timestamp || (time == timestamp && !seen.contains(id))
    }

    mutating func accept(_ id: String, at time: Double, updates: Bool) throws -> Bool {
        if let timestamp, time < timestamp { return false }
        if timestamp != time { timestamp = time; seen.removeAll(keepingCapacity: true) }
        if seen.contains(id) { return updates && latest == id }
        guard seen.count < 256 else { throw OpenCodeSessionMetadata.Error.invalid }
        seen.insert(id); latest = id
        return true
    }
}

/// Consumes one ordered stream after the monitor has authorized session identity.
struct OpenCodeTurnState: Sendable {
    private(set) var boundSession: HarnessSessionID?
    private var prompts = OpenCodeMessageCursor()
    private var assistants = OpenCodeMessageCursor()
    private var candidate: String?
    private var completedMessage: String?
    private var conclusion: AgentEvent?
    private var requiresFreshPrompt = false
    private var pendingRequests: Set<String> = []

    init(boundSession: HarnessSessionID? = nil) { self.boundSession = boundSession }

    func needsPrompt(_ message: String, created: Double) -> Bool { prompts.isNew(message, at: created) }

    mutating func transportLost() {
        candidate = nil; completedMessage = nil; conclusion = nil
        assistants = OpenCodeMessageCursor()
        requiresFreshPrompt = true
        pendingRequests.removeAll()
    }

    mutating func apply(_ observation: OpenCodeObservation) throws -> [ParsedSignal] {
        if case let .prompt(session, message, created) = observation {
            guard try prompts.accept(message, at: created, updates: false) else { return [] }
            let changed = boundSession != session
            if changed { pendingRequests.removeAll() }
            boundSession = session
            assistants = OpenCodeMessageCursor()
            candidate = nil; completedMessage = nil; conclusion = nil
            requiresFreshPrompt = false
            return (changed ? [ParsedSignal(.bindSession(session), session: session)] : [])
                + [ParsedSignal(.status(.executionStarted), session: session)]
                + (pendingRequests.isEmpty ? [] : [ParsedSignal(.status(.inputRequested), session: session)])
        }
        guard let session = boundSession, observation.session == session, !requiresFreshPrompt else { return [] }
        switch observation {
        case let .assistant(_, message, parent, created, completed, finish):
            guard parent == prompts.latest, message != completedMessage,
                  conclusion != .executionFailed, conclusion != .executionCancelled,
                  try assistants.accept(message, at: created, updates: true) else { return [] }
            let restarting = conclusion != nil
            conclusion = nil
            candidate = pendingRequests.isEmpty && completed != nil && finish == "stop" ? message : nil
            return restarting ? [ParsedSignal(.status(.executionStarted), session: session)] : []
        case let .inputRequest(_, key, pending):
            if pending {
                guard pendingRequests.contains(key) || pendingRequests.count < 128 else {
                    throw OpenCodeSessionMetadata.Error.invalid
                }
                pendingRequests.insert(key)
            } else {
                guard pendingRequests.remove(key) != nil else { return [] }
            }
            candidate = nil; conclusion = nil
            return [ParsedSignal(.status(pendingRequests.isEmpty ? .inputProvided : .inputRequested), session: session)]
        case .signal(let parsed):
            guard case .status(let status) = parsed.signal else { return [parsed] }
            switch status {
            case .resynchronized(.idle):
                // Idle and busy describe activity; neither resolves an unanswered request.
                guard pendingRequests.isEmpty else {
                    return [ParsedSignal(.status(.inputRequested), session: session)]
                }
                guard conclusion == nil else { return [] }
                if let candidate {
                    conclusion = .executionSucceeded
                    completedMessage = candidate
                    self.candidate = nil
                    return [ParsedSignal(.status(.executionSucceeded), session: session, outcome: "message:\(candidate)")]
                }
                // An older prompt may finish while the latest submitted prompt is still queued.
                guard prompts.latest == nil || assistants.latest != nil else { return [] }
                conclusion = status
            case .executionFailed, .executionCancelled:
                guard conclusion == nil else { return [] }
                pendingRequests.removeAll()
                candidate = nil; conclusion = status
            case .executionStarted:
                // Busy is current activity, even when a previous result remains in history.
                // Only a prompt observation establishes the origin of a new measured turn.
                if conclusion != nil { conclusion = nil; candidate = nil }
                return [ParsedSignal(.status(.resynchronized(pendingRequests.isEmpty ? .working : .waitingForInput)), session: session)]
            case .retryScheduled, .inputRequested, .inputProvided:
                if conclusion != nil { conclusion = nil; candidate = nil }
                if status != .executionStarted { candidate = nil }
                if !pendingRequests.isEmpty {
                    return [ParsedSignal(.status(.inputRequested), session: session)]
                }
            default: break
            }
            return [parsed]
        case .prompt: return []
        case let .userUpdate(_, message, created):
            guard !prompts.isNew(message, at: created) else { throw OpenCodeSessionMetadata.Error.invalid }
            return []
        case .unsupportedEvent:
            throw OpenCodeSessionMetadata.Error.invalid
        }
    }
}
