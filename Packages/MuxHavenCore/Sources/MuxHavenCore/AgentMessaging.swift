import Foundation

/// Versioned local peer-messaging contract. One request and one response per
/// Unix-socket connection. Sender authorization, target resolution and delivery
/// remain Host business logic; this type only fixes the wire shape.
public enum AgentMessagingProtocol {
    /// Bump with any incompatible request/response shape change. An older Host or
    /// launch that did not inject the dedicated socket environment must be
    /// reported as needing an upgrade, never silently replaced by another Host.
    /// Version 2 adds the request version discriminator and the unknown-outcome
    /// receipt.
    public static let version = 2
    public static let maximumRequestBytes = 65_536
    public static let maximumResponseBytes = 262_144
    public static let maximumMessageBytes = 16_384
    public static let maximumTargetBytes = 512
    public static let maximumSessions = 256
    public static let maximumExplanationBytes = 8_192
    public static let requestTimeout: Duration = .seconds(3)
}

public enum AgentMessagingIdentity: Codable, Equatable, Sendable {
    case terminal(id: String, credential: String)
    case openCode(sessionID: String, credential: String)

    private enum CodingKeys: String, CodingKey {
        case type, id, sessionID, credential
    }

    private enum Kind: String, Codable {
        case terminal, openCode
    }

    public var credential: String {
        switch self {
        case let .terminal(_, credential), let .openCode(_, credential): credential
        }
    }

    public var isValid: Bool {
        switch self {
        case let .terminal(id, credential):
            guard let uuid = UUID(uuidString: id),
                  uuid.uuidString.caseInsensitiveCompare(id) == .orderedSame else { return false }
            return Self.validCredential(credential)
        case let .openCode(sessionID, credential):
            return Self.validText(sessionID, maximumBytes: 256)
                && Self.validCredential(credential)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let credential = try container.decode(String.self, forKey: .credential)
        switch try container.decode(Kind.self, forKey: .type) {
        case .terminal:
            self = .terminal(id: try container.decode(String.self, forKey: .id), credential: credential)
        case .openCode:
            self = .openCode(sessionID: try container.decode(String.self, forKey: .sessionID),
                             credential: credential)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .terminal(id, credential):
            try container.encode(Kind.terminal, forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(credential, forKey: .credential)
        case let .openCode(sessionID, credential):
            try container.encode(Kind.openCode, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(credential, forKey: .credential)
        }
    }

    private static func validCredential(_ value: String) -> Bool {
        validText(value, maximumBytes: 256)
    }

    private static func validText(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximumBytes
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

public enum AgentMessagingOperation: Codable, Equatable, Sendable {
    case list
    case send(target: String, message: String)

    private enum CodingKeys: String, CodingKey {
        case type, target, message
    }

    private enum Kind: String, Codable {
        case list, send
    }

    public var isValid: Bool {
        switch self {
        case .list:
            return true
        case let .send(target, message):
            let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowedControls = CharacterSet(charactersIn: "\n\t\r")
            let forbiddenControls = CharacterSet.controlCharacters.subtracting(allowedControls)
            return !trimmed.isEmpty
                && trimmed.utf8.count <= AgentMessagingProtocol.maximumTargetBytes
                && trimmed.rangeOfCharacter(from: .controlCharacters) == nil
                && message.utf8.count <= AgentMessagingProtocol.maximumMessageBytes
                && !message.utf8.contains(0)
                && message.rangeOfCharacter(from: forbiddenControls) == nil
                && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .list:
            self = .list
        case .send:
            self = .send(target: try container.decode(String.self, forKey: .target),
                         message: try container.decode(String.self, forKey: .message))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .list:
            try container.encode(Kind.list, forKey: .type)
        case let .send(target, message):
            try container.encode(Kind.send, forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encode(message, forKey: .message)
        }
    }
}

public struct AgentMessagingRequest: Codable, Equatable, Sendable {
    /// The protocol revision the sender implemented. The listener rejects a
    /// mismatch before any handler side effect so a launch and a Host from
    /// different builds cannot half-interpret a request.
    public let version: Int
    public let identity: AgentMessagingIdentity
    public let operation: AgentMessagingOperation

    public init(version: Int = AgentMessagingProtocol.version,
                identity: AgentMessagingIdentity, operation: AgentMessagingOperation) {
        self.version = version
        self.identity = identity
        self.operation = operation
    }

    /// Transport-level validation only. The Host handler revalidates the sender
    /// credential and target binding immediately before delivery.
    public var isWellFormed: Bool {
        version == AgentMessagingProtocol.version && identity.isValid && operation.isValid
    }
}

public struct AgentMessagingSession: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable {
        case notMonitored, idle, working, retrying, waitingForInput
        case completed, failed, cancelled, disconnected, exited
    }

    public enum Availability: String, Codable, Equatable, Sendable {
        /// A verified receiver is ready now; it can still refuse a later race.
        case receivesNow
        /// A verified busy Claude turn can hold one bounded queued item.
        case queues
        /// The receiver harness has no verified receive path.
        case unsupported
        /// The receiver is known but its delivery preconditions are not met.
        case unreceptive
    }

    /// The full ID is Host-side catalogue information. The wire snapshot exposes
    /// the short ID; an older catalogue builder may not fill the full value.
    public let terminalID: String
    public let shortID: String
    public let name: String
    public let harness: HarnessKind
    public let directory: String
    public let branch: String?
    public let status: Status
    public let availability: Availability

    public init(terminalID: String = "", shortID: String, name: String, harness: HarnessKind,
                directory: String, branch: String? = nil, status: Status,
                availability: Availability) {
        self.terminalID = terminalID
        self.shortID = shortID
        self.name = name
        self.harness = harness
        self.directory = directory
        self.branch = branch
        self.status = status
        self.availability = availability
    }

    /// Compatibility for catalogue builders that carry the richer availability
    /// separately. The wire entry only needs the resulting receive capability.
    public init(terminalID: String = "", shortID: String, name: String, harness: HarnessKind,
                directory: String, branch: String? = nil, status: Status,
                canReceive: Bool) {
        self.init(terminalID: terminalID, shortID: shortID, name: name, harness: harness,
                  directory: directory, branch: branch, status: status,
                  availability: canReceive ? .receivesNow : .unreceptive)
    }

    public var canReceive: Bool {
        availability == .receivesNow || availability == .queues
    }

    public var isValid: Bool {
        (terminalID.isEmpty || UUID(uuidString: terminalID) != nil)
            && !shortID.isEmpty && shortID.utf8.count <= 32
            && shortID.rangeOfCharacter(from: .controlCharacters) == nil
            && !name.isEmpty && name.utf8.count <= 512
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && directory.hasPrefix("/") && directory.utf8.count <= 4_096
            && !directory.utf8.contains(0)
            && directory.rangeOfCharacter(from: .controlCharacters) == nil
            && (branch.map {
                $0.utf8.count <= 512 && $0.rangeOfCharacter(from: .controlCharacters) == nil
            } ?? true)
    }
}

public struct AgentMessagingReceipt: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        /// The provider accepted a text-only delivery, not a reply or completion.
        case submitted
        /// A bounded queue receipt; this is not delivery.
        case queued
        case refused
        /// The request crossed the dispatch boundary but no bounded result
        /// arrived. It is not a refusal, delivery is unproven, and the caller
        /// must not retry automatically.
        case unknown
    }

    public let outcome: Outcome
    public let explanation: String
    public let candidates: [AgentMessagingSession]

    public init(outcome: Outcome, explanation: String,
                candidates: [AgentMessagingSession] = []) {
        self.outcome = outcome
        self.explanation = explanation
        self.candidates = candidates
    }

    public static func refused(_ explanation: String,
                               candidates: [AgentMessagingSession] = []) -> Self {
        .init(outcome: .refused, explanation: explanation, candidates: candidates)
    }
}

public struct AgentMessagingResponse: Codable, Equatable, Sendable {
    public let version: Int
    public let sessions: [AgentMessagingSession]?
    public let receipt: AgentMessagingReceipt?

    public init(version: Int = AgentMessagingProtocol.version,
                sessions: [AgentMessagingSession]? = nil,
                receipt: AgentMessagingReceipt? = nil) {
        self.version = version
        self.sessions = sessions
        self.receipt = receipt
    }

    public static func listed(_ sessions: [AgentMessagingSession]) -> Self {
        Self(sessions: sessions)
    }

    public static func receipt(_ receipt: AgentMessagingReceipt) -> Self {
        Self(receipt: receipt)
    }

    public var isValid: Bool {
        guard version > 0, (sessions != nil) != (receipt != nil) else { return false }
        if let sessions {
            guard sessions.count <= AgentMessagingProtocol.maximumSessions,
                  sessions.allSatisfy(\.isValid) else { return false }
        }
        if let receipt {
            guard !receipt.explanation.isEmpty,
                  receipt.explanation.utf8.count <= AgentMessagingProtocol.maximumExplanationBytes,
                  receipt.candidates.count <= AgentMessagingProtocol.maximumSessions,
                  receipt.candidates.allSatisfy(\.isValid) else { return false }
        }
        return true
    }
}

/// Exact, case-insensitive target matching shared by the Host resolver and the
/// CLI's ambiguity report. A snapshot match is never a reservation.
public enum AgentMessagingTarget {
    public static func shortID(for terminalID: String) -> String {
        String(terminalID.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
    }

    public static func candidates(for target: String,
                                  in sessions: [AgentMessagingSession]) -> [AgentMessagingSession] {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= AgentMessagingProtocol.maximumTargetBytes,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return [] }
        return sessions.filter { session in
            session.shortID.caseInsensitiveCompare(trimmed) == .orderedSame
                || (!session.terminalID.isEmpty
                    && session.terminalID.caseInsensitiveCompare(trimmed) == .orderedSame)
                || session.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }
}
