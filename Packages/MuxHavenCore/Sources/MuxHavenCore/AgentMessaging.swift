import Foundation

/// Versioned local peer-messaging contract. One request and one response per
/// Unix-socket connection. Sender authorization, target resolution and delivery
/// remain Host business logic; this type only fixes the wire shape.
public enum AgentMessagingProtocol {
    /// Bump with any incompatible request/response shape change. An older Host or
    /// launch that did not inject the dedicated socket environment must be
    /// reported as needing an upgrade, never silently replaced by another Host.
    /// Version 2 added the request version discriminator and the unknown-outcome
    /// receipt. Version 3 adds typed pending metadata and the bounded answer
    /// operation; a version-2 Host never sees an answer frame.
    public static let version = 3
    public static let maximumRequestBytes = 65_536
    public static let maximumResponseBytes = 262_144
    public static let maximumMessageBytes = 16_384
    public static let maximumTargetBytes = 512
    public static let maximumSessions = 256
    public static let maximumExplanationBytes = 8_192
    public static let requestTimeout: Duration = .seconds(3)
    public static let maximumRequestIDBytes = 256
    public static let maximumQuestions = 16
    public static let maximumQuestionBytes = 4_096
    public static let maximumQuestionHeaderBytes = 256
    public static let maximumQuestionOptions = 16
    public static let maximumOptionLabelBytes = 512
    public static let maximumOptionDescriptionBytes = 4_096
    public static let maximumAnswerFields = 16
    public static let maximumAnswerTextBytes = 4_096
    public static let maximumAnswerChoices = 16
    public static let maximumAnswerTotalBytes = 16_384
    public static let maximumPermissionToolBytes = 64
    public static let maximumPermissionSummaryBytes = 1_024
    /// The CLI's bound on one question-answer JSON document. The complete
    /// request still has to fit inside `maximumRequestBytes`.
    public static let maximumAnswerJSONBytes = 32_768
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

/// One validated question shown to a peer. Array order is the stable field
/// index used by `agents answer`; it is deliberately not provider-defined text.
public struct AgentMessagingQuestion: Codable, Equatable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public let label: String
        public let description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }

        public var isValid: Bool {
            AgentMessagingValidation.isPrintable(label, maximumBytes: AgentMessagingProtocol.maximumOptionLabelBytes)
                && (description.map {
                    AgentMessagingValidation.isPrintable($0,
                        maximumBytes: AgentMessagingProtocol.maximumOptionDescriptionBytes)
                } ?? true)
        }
    }

    public let header: String?
    public let question: String
    public let options: [Option]
    public let multiSelect: Bool
    /// Whether a free-text answer is accepted in addition to the listed labels.
    public let custom: Bool

    public init(header: String? = nil, question: String, options: [Option] = [],
                multiSelect: Bool = false, custom: Bool = false) {
        self.header = header
        self.question = question
        self.options = options
        self.multiSelect = multiSelect
        self.custom = custom
    }

    public var isValid: Bool {
        AgentMessagingValidation.isPrintable(question,
            maximumBytes: AgentMessagingProtocol.maximumQuestionBytes)
            && (header.map {
                AgentMessagingValidation.isPrintable($0,
                    maximumBytes: AgentMessagingProtocol.maximumQuestionHeaderBytes)
            } ?? true)
            && options.count <= AgentMessagingProtocol.maximumQuestionOptions
            && options.allSatisfy(\.isValid)
            && Set(options.map(\.label)).count == options.count
            && (options.isEmpty ? custom : true)
            && (multiSelect ? !options.isEmpty : true)
    }
}

/// The bounded peer projection of one pending request on a target session.
///
/// A question carries a Host-correlated request ID, its validated display data
/// and no provider tool input. A human-only permission carries no request ID,
/// no provider fields and no questions: only the user may decide it. A provider
/// permission that is answerable by a peer carries only its opaque request ID.
public struct AgentMessagingPending: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case question, permission
    }

    public let kind: Kind
    /// Present only when a peer may answer this request. Human-only permission
    /// requests never expose one, so an answer cannot target them.
    public let requestID: String?
    public let humanOnly: Bool
    /// The #111 tool name and exact summary for an answerable Claude permission.
    /// They are absent for questions, OpenCode permissions and human-only
    /// prompts; no other provider field is projected.
    public let tool: String?
    public let summary: String?
    public let questions: [AgentMessagingQuestion]

    public init(kind: Kind, requestID: String? = nil, humanOnly: Bool = false,
                tool: String? = nil, summary: String? = nil,
                questions: [AgentMessagingQuestion] = []) {
        self.kind = kind
        self.requestID = requestID
        self.humanOnly = humanOnly
        self.tool = tool
        self.summary = summary
        self.questions = questions
    }

    public static func question(requestID: String,
                                questions: [AgentMessagingQuestion]) -> Self {
        .init(kind: .question, requestID: requestID, humanOnly: false, questions: questions)
    }

    /// A permission reserved to the human viewer. It deliberately has no peer
    /// request ID or provider detail, so it cannot be answered from the socket.
    public static var humanOnlyPermission: Self {
        .init(kind: .permission, requestID: nil, humanOnly: true, questions: [])
    }

    /// A provider-owned permission that the Host can redeem by exact ID.
    public static func answerablePermission(requestID: String) -> Self {
        .init(kind: .permission, requestID: requestID, humanOnly: false, questions: [])
    }

    /// A Claude permission with exactly the tool name and summary the #111 Mac
    /// view displays. The summary is the admitted command or absolute path.
    public static func answerablePermission(requestID: String, tool: String,
                                            summary: String) -> Self {
        .init(kind: .permission, requestID: requestID, humanOnly: false,
              tool: tool, summary: summary, questions: [])
    }

    public var isAnswerable: Bool {
        !humanOnly && requestID != nil
    }

    public var isValid: Bool {
        switch kind {
        case .question:
            return !humanOnly
                && tool == nil && summary == nil
                && AgentMessagingValidation.isRequestID(requestID)
                && (1...AgentMessagingProtocol.maximumQuestions).contains(questions.count)
                && questions.allSatisfy(\.isValid)
        case .permission:
            guard questions.isEmpty else { return false }
            if humanOnly { return requestID == nil && tool == nil && summary == nil }
            guard AgentMessagingValidation.isRequestID(requestID) else { return false }
            switch (tool, summary) {
            case (nil, nil):
                return true
            case let (tool?, summary?):
                return AgentMessagingValidation.isPrintable(
                    tool, maximumBytes: AgentMessagingProtocol.maximumPermissionToolBytes)
                    && AgentMessagingValidation.isPrintable(
                        summary, maximumBytes: AgentMessagingProtocol.maximumPermissionSummaryBytes)
            default:
                return false
            }
        }
    }
}

/// One question's answer from a peer: either one label/custom string or an
/// ordered set of labels for a multiselect question. The wire value is a plain
/// JSON string or array of strings.
public enum AgentMessagingQuestionAnswer: Equatable, Sendable {
    case text(String)
    case choices([String])

    public var isValid: Bool {
        switch self {
        case .text(let value):
            return AgentMessagingValidation.isAnswerText(value, maximumBytes:
                AgentMessagingProtocol.maximumAnswerTextBytes)
        case .choices(let values):
            return (1...AgentMessagingProtocol.maximumAnswerChoices).contains(values.count)
                && Set(values).count == values.count
                && values.allSatisfy {
                    AgentMessagingValidation.isAnswerText($0, maximumBytes:
                        AgentMessagingProtocol.maximumOptionLabelBytes)
                }
                && values.reduce(0, { $0 + $1.utf8.count })
                    <= AgentMessagingProtocol.maximumAnswerTotalBytes
        }
    }
}

extension AgentMessagingQuestionAnswer: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            guard AgentMessagingValidation.isAnswerText(value, maximumBytes:
                AgentMessagingProtocol.maximumAnswerTextBytes) else {
                throw DecodingError.dataCorruptedError(in: container,
                    debugDescription: "invalid question answer text")
            }
            self = .text(value)
        } else if let values = try? container.decode([String].self) {
            let answer = Self.choices(values)
            guard answer.isValid else {
                throw DecodingError.dataCorruptedError(in: container,
                    debugDescription: "invalid question answer choices")
            }
            self = answer
        } else {
            throw DecodingError.dataCorruptedError(in: container,
                debugDescription: "a question answer must be a string or an array of strings")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value): try container.encode(value)
        case .choices(let values): try container.encode(values)
        }
    }
}

/// Peer answers keyed by the stable zero-based question index. Decoding is
/// strict: an unknown index, a nested value or an over-budget answer is
/// rejected instead of being guessed into a provider decision.
public struct AgentMessagingQuestionAnswers: Codable, Equatable, Sendable {
    public let fields: [String: AgentMessagingQuestionAnswer]

    public init?(fields: [String: AgentMessagingQuestionAnswer]) {
        guard Self.isValid(fields) else { return nil }
        self.fields = fields
    }

    public var isValid: Bool { Self.isValid(fields) }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.singleValueContainer()
            .decode([String: AgentMessagingQuestionAnswer].self)
        guard Self.isValid(fields) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "invalid question answer fields"))
        }
        self.fields = fields
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(fields)
    }

    private static func isValid(_ fields: [String: AgentMessagingQuestionAnswer]) -> Bool {
        guard (1...AgentMessagingProtocol.maximumAnswerFields).contains(fields.count),
              fields.allSatisfy({ isStableIndex($0.key) && $0.value.isValid }) else { return false }
        let total = fields.values.reduce(0) { total, answer in
            switch answer {
            case .text(let value): return total + value.utf8.count
            case .choices(let values): return total + values.reduce(0) { $0 + $1.utf8.count }
            }
        }
        return total <= AgentMessagingProtocol.maximumAnswerTotalBytes
    }

    private static func isStableIndex(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= 2,
              key.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }),
              let index = Int(key), (0..<AgentMessagingProtocol.maximumAnswerFields).contains(index)
        else { return false }
        return String(index) == key
    }
}

public enum AgentMessagingAnswer: Codable, Equatable, Sendable {
    case question(AgentMessagingQuestionAnswers)
    case allowOnce
    case deny

    public var isValid: Bool {
        switch self {
        case .question(let answers): return answers.isValid
        case .allowOnce, .deny: return true
        }
    }

    private enum Kind: String, Codable {
        case question, allowOnce, deny
    }

    private enum CodingKeys: String, CodingKey {
        case type, fields
    }

    public init(from decoder: any Decoder) throws {
        // A dynamic key pass is required because `allKeys` on a typed container
        // silently omits unknown members. An answer must not carry a scope,
        // remember or other saved-policy field.
        let keys = try decoder.container(keyedBy: AgentMessagingAnyKey.self)
            .allKeys.map(\.stringValue)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .question:
            guard keys.sorted() == ["fields", "type"] else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: container.codingPath,
                    debugDescription: "a question answer carries only fields"))
            }
            self = .question(try container.decode(AgentMessagingQuestionAnswers.self, forKey: .fields))
        case .allowOnce:
            guard keys == ["type"] else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: container.codingPath,
                    debugDescription: "a permission answer carries no saved policy"))
            }
            self = .allowOnce
        case .deny:
            guard keys == ["type"] else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: container.codingPath,
                    debugDescription: "a permission answer carries no saved policy"))
            }
            self = .deny
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .question(let answers):
            try container.encode(Kind.question, forKey: .type)
            try container.encode(answers, forKey: .fields)
        case .allowOnce:
            try container.encode(Kind.allowOnce, forKey: .type)
        case .deny:
            try container.encode(Kind.deny, forKey: .type)
        }
    }
}

public enum AgentMessagingOperation: Codable, Equatable, Sendable {
    case list
    case send(target: String, message: String)
    case answer(target: String, requestID: String, answer: AgentMessagingAnswer)

    private enum CodingKeys: String, CodingKey {
        case type, target, message, requestID, answer
    }

    private enum Kind: String, Codable {
        case list, send, answer
    }

    public var isValid: Bool {
        switch self {
        case .list:
            return true
        case let .send(target, message):
            let allowedControls = CharacterSet(charactersIn: "\n\t\r")
            let forbiddenControls = CharacterSet.controlCharacters.subtracting(allowedControls)
            return Self.isValidTarget(target)
                && message.utf8.count <= AgentMessagingProtocol.maximumMessageBytes
                && !message.utf8.contains(0)
                && message.rangeOfCharacter(from: forbiddenControls) == nil
                && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let .answer(target, requestID, answer):
            return Self.isValidTarget(target)
                && AgentMessagingValidation.isRequestID(requestID)
                && answer.isValid
        }
    }

    private static func isValidTarget(_ target: String) -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed.utf8.count <= AgentMessagingProtocol.maximumTargetBytes
            && trimmed.rangeOfCharacter(from: .controlCharacters) == nil
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .list:
            self = .list
        case .send:
            self = .send(target: try container.decode(String.self, forKey: .target),
                         message: try container.decode(String.self, forKey: .message))
        case .answer:
            self = .answer(target: try container.decode(String.self, forKey: .target),
                           requestID: try container.decode(String.self, forKey: .requestID),
                           answer: try container.decode(AgentMessagingAnswer.self, forKey: .answer))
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
        case let .answer(target, requestID, answer):
            try container.encode(Kind.answer, forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(answer, forKey: .answer)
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
    /// One bounded pending request on this target, or nil when it has none.
    /// This is display/answer discovery only; the Host revalidates the exact
    /// request and binding immediately before any answer is redeemed.
    public let pending: AgentMessagingPending?

    public init(terminalID: String = "", shortID: String, name: String, harness: HarnessKind,
                directory: String, branch: String? = nil, status: Status,
                availability: Availability, pending: AgentMessagingPending? = nil) {
        self.terminalID = terminalID
        self.shortID = shortID
        self.name = name
        self.harness = harness
        self.directory = directory
        self.branch = branch
        self.status = status
        self.availability = availability
        self.pending = pending
    }

    /// Compatibility for catalogue builders that carry the richer availability
    /// separately. The wire entry only needs the resulting receive capability.
    public init(terminalID: String = "", shortID: String, name: String, harness: HarnessKind,
                directory: String, branch: String? = nil, status: Status,
                canReceive: Bool, pending: AgentMessagingPending? = nil) {
        self.init(terminalID: terminalID, shortID: shortID, name: name, harness: harness,
                  directory: directory, branch: branch, status: status,
                  availability: canReceive ? .receivesNow : .unreceptive, pending: pending)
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
            && (pending?.isValid ?? true)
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

private struct AgentMessagingAnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Shared bounds and printable-text checks for peer-visible metadata. Provider
/// text is data: controls and invisible formatting are rejected rather than
/// normalized so a caller can never render a spoofed field.
private enum AgentMessagingValidation {
    static func isPrintable(_ text: String, maximumBytes: Int) -> Bool {
        guard !text.isEmpty, text.utf8.count <= maximumBytes,
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              text.rangeOfCharacter(from: .illegalCharacters) == nil else { return false }
        return !containsInvisibleFormatting(text)
    }

    static func isAnswerText(_ text: String, maximumBytes: Int) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= maximumBytes, !text.utf8.contains(0),
              text.rangeOfCharacter(from: .illegalCharacters) == nil else { return false }
        let allowedControls = CharacterSet(charactersIn: "\n\t\r")
        return text.rangeOfCharacter(from: .controlCharacters.subtracting(allowedControls)) == nil
            && !containsInvisibleFormatting(text)
    }

    static func isRequestID(_ value: String?) -> Bool {
        guard let value else { return false }
        return isPrintable(value, maximumBytes: AgentMessagingProtocol.maximumRequestIDBytes)
            && value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    private static func containsInvisibleFormatting(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value == 0x061C || value == 0x2028 || value == 0x2029
                || (0x200B...0x200F).contains(value)
                || (0x202A...0x202E).contains(value)
                || (0x2066...0x2069).contains(value)
                || (0xFE00...0xFE0F).contains(value)
                || value & 0xFFFF == 0xFFFE || value & 0xFFFF == 0xFFFF {
                return true
            }
        }
        return false
    }
}
