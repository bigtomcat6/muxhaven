#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// Explicit service-process injection after `OpenCodeServiceSnapshot` removes
/// every inherited `MUXHAVEN_*` value. It is never stored in the snapshot key or
/// persisted; a service generation owns exactly one socket/token pair.
struct OpenCodeAgentMessageBinding: Equatable, Sendable {
    let socketURL: URL
    let token: String
}

/// The validated token identifies one live owned service generation. The
/// endpoint itself stays in the registry and is never returned to the caller.
struct OpenCodeAgentMessageService: Equatable, Sendable {
    let generation: UUID
}

struct OpenCodeAgentMessageSender: Equatable, Sendable {
    let target: OpenCodeAgentMessageTarget
    var terminalID: TerminalSessionID { target.ticket.launch.terminalID }
    var root: HarnessSessionID { target.root }
    var directory: String { target.directory }
    var serviceGeneration: UUID { target.ticket.serviceGeneration }
}
#endif

struct OpenCodeAgentMessageTarget: Hashable, Sendable {
    let ticket: OpenCodeServiceTicket
    let root: HarnessSessionID
    let directory: String
    let lifetime: OpenCodePeerRootLifetime
}

/// The generation reader revokes this witness before it drops or retargets a
/// binding. A recipient cannot silently follow the same ticket back to a root.
final class OpenCodePeerRootLifetime: Hashable, @unchecked Sendable {
    private let lock = NSLock()
    private var live = true
    static func == (lhs: OpenCodePeerRootLifetime, rhs: OpenCodePeerRootLifetime) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    func revoke() { lock.withLock { live = false } }
    func whileLive<T>(_ body: () throws -> T) rethrows -> T? {
        try lock.withLock { try live ? body() : nil }
    }
}

#if canImport(Darwin)
struct OpenCodeAgentMessagePrompt: Equatable, Sendable {
    let text: String
    let session: HarnessSessionID
    let directory: String
}

enum OpenCodeAgentMessageRoute {
    /// The provider's dedicated non-user peer-input route. It produces a
    /// non-user message role, so Host-stamped peer text cannot be mistaken for
    /// user input. The normal GUI Send path continues to use its unchanged prompt
    /// route and this is not a fallback for it.
    static let peer = "synthetic"
}

/// The Host-owned native-conversation admission decision. The Host must keep its
/// delivery gate closed from this check until the POST has started.
enum OpenCodeAgentMessageAdmission: Equatable, Sendable {
    case open
    case closed
}

/// A provider acknowledgement only. It is not delivery, a reply, or a completed
/// turn, and the caller must not retry an ambiguous submission automatically.
enum OpenCodeAgentMessageAcceptance: Equatable, Sendable {
    case accepted
}

/// The ambiguous peer-result class. It is thrown only after the request has
/// crossed the provider dispatch boundary; callers must not treat it as a
/// definite refusal or retry it automatically.
enum OpenCodeAgentMessageError: Error, Equatable, Sendable {
    case outcomeUnknown
}

enum OpenCodeAgentMessageToken {
    static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func matches(_ provided: String, _ expected: String) -> Bool {
        let a = Array(provided.utf8), b = Array(expected.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}

enum OpenCodeAgentMessageSocket {
    /// Mirrors the `sockaddr_un.sun_path` bound used by the Host listener. A
    /// malformed path disables injection instead of breaking the terminal launch.
    static func isValid(_ url: URL) -> Bool {
        url.isFileURL && url.path.hasPrefix("/") && !url.path.isEmpty
            && !url.lastPathComponent.isEmpty && !url.path.utf8.contains(0)
            && url.path.utf8.count < 104 && url.path.utf8.count <= 8_192
    }
}

#endif

import Foundation
import MuxHavenCore

/// The exact OpenCode permission shapes the operator may allow a peer to
/// decide. Unlike the native conversation UI, the peer path deliberately drops
/// provider resources it cannot prove are non-secret.
enum OpenCodeAgentMessageSafePermission: String, Equatable, Sendable {
    case shellPwd = "pwd"
    case shellGitStatusShort = "git status --short"
    case readDevNull = "/dev/null"

    var summary: String { rawValue }
}

struct OpenCodeAgentMessagePermission: Equatable, Sendable {
    let requestID: String
    let session: HarnessSessionID
    let safe: OpenCodeAgentMessageSafePermission

    var pending: AgentMessagingPending {
        .answerablePermission(requestID: requestID)
    }

    var summary: String { safe.summary }
}

/// One permission encountered on the target root. `humanOnly` intentionally
/// carries no request ID, resource, message or metadata, so it cannot be
/// answered from the agent socket and cannot leak provider input.
enum OpenCodeAgentMessagePermissionCandidate: Equatable, Sendable {
    case answerable(OpenCodeAgentMessagePermission)
    case humanOnly(id: String)

    var pending: AgentMessagingPending {
        switch self {
        case .answerable(let permission): permission.pending
        case .humanOnly: .humanOnlyPermission
        }
    }

    var requestID: String? {
        switch self {
        case .answerable(let permission): permission.requestID
        case .humanOnly: nil
        }
    }

    var summary: String? {
        switch self {
        case .answerable(let permission): permission.summary
        case .humanOnly: nil
        }
    }

    var noticeID: String? {
        if case .humanOnly(let id) = self { return id }
        return requestID
    }
}

struct OpenCodeAgentMessageQuestionOption: Equatable, Sendable {
    let value: String
    let label: String
    let description: String?

    var isValid: Bool {
        // Provider option values are labels for the question tool. Validate
        // both sides with the same printable/bounded peer rules.
        AgentMessagingQuestion.Option(label: value).isValid
            && AgentMessagingQuestion.Option(label: label, description: description).isValid
    }
}

/// One OpenCode question form field. The provider's original field key and
/// option values stay here; the peer projection is built only by `pending`.
struct OpenCodeAgentMessageQuestionField: Equatable, Sendable {
    let key: String
    let header: String?
    let question: String
    let options: [OpenCodeAgentMessageQuestionOption]
    let multiSelect: Bool
    let custom: Bool
    let required: Bool

    var isValid: Bool {
        guard !key.isEmpty,
              options.count <= AgentMessagingProtocol.maximumQuestionOptions,
              options.allSatisfy(\.isValid),
              Set(options.map(\.label)).count == options.count,
              Set(options.map(\.value)).count == options.count,
              let peer = peerQuestion else { return false }
        return peer.isValid && (multiSelect ? !options.isEmpty : true)
    }

    var peerQuestion: AgentMessagingQuestion? {
        let peer = AgentMessagingQuestion(
            header: header,
            question: question,
            options: options.map {
                AgentMessagingQuestion.Option(label: $0.label, description: $0.description)
            },
            multiSelect: multiSelect,
            custom: custom
        )
        return peer.isValid ? peer : nil
    }

    func providerAnswer(_ answer: AgentMessagingQuestionAnswer) -> OpenCodeAgentMessageProviderAnswer? {
        switch (multiSelect, answer) {
        case (false, .text(let text)):
            return providerValue(for: text)
        case (true, .choices(let values)):
            guard !values.isEmpty else { return nil }
            var resolved: [String] = []
            for value in values {
                guard let answer = providerValue(for: value) else { return nil }
                guard case .text(let provider) = answer else { return nil }
                resolved.append(provider)
            }
            guard Set(resolved).count == resolved.count else { return nil }
            return .choices(resolved)
        default:
            return nil
        }
    }

    private func providerValue(for label: String) -> OpenCodeAgentMessageProviderAnswer? {
        guard AgentMessagingQuestionAnswer.text(label).isValid else { return nil }
        if let option = options.first(where: { $0.label == label }) {
            return .text(option.value)
        }
        guard custom else { return nil }
        return .text(label)
    }
}

struct OpenCodeAgentMessageQuestionForm: Equatable, Sendable {
    let id: String
    let session: HarnessSessionID
    let title: String
    let fields: [OpenCodeAgentMessageQuestionField]

    var isValid: Bool {
        guard !id.isEmpty, !title.isEmpty, title.utf8.count <= 4_096,
              (1...AgentMessagingProtocol.maximumQuestions).contains(fields.count),
              fields.enumerated().allSatisfy({ index, field in
                  field.key == "q\(index)" && field.isValid
              }) else { return false }
        return pending != nil
    }

    var pending: AgentMessagingPending? {
        let questions = fields.compactMap(\.peerQuestion)
        guard questions.count == fields.count, !questions.isEmpty else { return nil }
        let pending = AgentMessagingPending.question(requestID: id, questions: questions)
        return pending.isValid ? pending : nil
    }

    /// Validates the peer answer against the exact current form and converts
    /// stable question indexes (`0`, `1`, ...) into provider keys (`q0`, `q1`).
    func providerAnswer(_ answers: AgentMessagingQuestionAnswers)
        -> [String: OpenCodeAgentMessageProviderAnswer]? {
        guard isValid, answers.isValid, answers.fields.count == fields.count else { return nil }
        var result: [String: OpenCodeAgentMessageProviderAnswer] = [:]
        for (index, field) in fields.enumerated() {
            guard field.key == "q\(index)",
                  let answer = answers.fields[String(index)],
                  let provider = field.providerAnswer(answer) else { return nil }
            result[field.key] = provider
        }
        return result
    }
}

enum OpenCodeAgentMessagePending: Equatable, Sendable {
    case question(OpenCodeAgentMessageQuestionForm)
    case permission(OpenCodeAgentMessagePermission)
    case humanOnlyPermission(id: String)

    var pending: AgentMessagingPending? {
        switch self {
        case .question(let form): form.pending
        case .permission(let permission): permission.pending
        case .humanOnlyPermission: .humanOnlyPermission
        }
    }

    var requestID: String? {
        switch self {
        case .question(let form): form.id
        case .permission(let permission): permission.requestID
        case .humanOnlyPermission: nil
        }
    }

    var summary: String? {
        switch self {
        case .question: nil
        case .permission(let permission): permission.summary
        case .humanOnlyPermission: nil
        }
    }

    // Internal de-duplication only. Never enters the peer projection.
    var noticeID: String? {
        if case .humanOnlyPermission(let id) = self { return id }
        return requestID
    }
}

enum OpenCodeAgentMessagePermissionDecision: String, Equatable, Sendable, Encodable {
    case once
    case reject
}

enum OpenCodeAgentMessageAnswer: Equatable, Sendable {
    case question(requestID: String, fields: AgentMessagingQuestionAnswers)
    case permission(requestID: String, decision: OpenCodeAgentMessagePermissionDecision)

    var requestID: String {
        switch self {
        case .question(let requestID, _), .permission(let requestID, _): requestID
        }
    }
}

enum OpenCodeAgentAnswerError: Error, Equatable, Sendable {
    /// The request is not pending, is a different request, or has already been
    /// settled by the provider/TUI. This is a definite refusal, never a retry.
    case notPending
    /// The supplied answer does not match the exact current form fields.
    case invalidAnswer
    /// The reply was submitted but no bounded provider result was received.
    /// The outcome is unknown and must not be retried automatically.
    case outcomeUnknown
    /// This exact service generation/root/request ID already crossed the
    /// dispatch boundary in this Host lifetime. The second attempt is refused
    /// without another POST.
    case alreadySubmitted
}

enum OpenCodeAgentMessageProviderAnswer: Equatable, Sendable, Encodable {
    case text(String)
    case choices([String])

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value): try container.encode(value)
        case .choices(let values): try container.encode(values)
        }
    }
}

struct OpenCodeAgentMessageFormReply: Equatable, Sendable, Encodable {
    let answer: [String: OpenCodeAgentMessageProviderAnswer]
}

struct OpenCodeAgentMessagePermissionReply: Equatable, Sendable, Encodable {
    let decision: OpenCodeAgentMessagePermissionDecision
}
