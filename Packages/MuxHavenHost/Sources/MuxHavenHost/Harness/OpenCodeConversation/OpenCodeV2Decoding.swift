import Foundation
import MuxHavenCore

/// Host-private token usage of one projected message or usage event. Provider payloads
/// never cross this boundary.
struct OpenCodeV2TokenUsage: Equatable, Sendable {
    let input: Int
    let output: Int
    let reasoning: Int
    let cacheRead: Int
    let cacheWrite: Int

    var total: Int {
        input + output + reasoning + cacheRead + cacheWrite
    }

    var generatedTokens: Int? {
        let (value, overflow) = output.addingReportingOverflow(reasoning)
        return overflow ? nil : value
    }

    var displayTokens: (input: Int, output: Int)? {
        let (inputValue, inputOverflow) = input.addingReportingOverflow(cacheRead)
        guard !inputOverflow else { return nil }
        let (totalInput, inputOverflow2) = inputValue.addingReportingOverflow(cacheWrite)
        let (totalOutput, outputOverflow) = output.addingReportingOverflow(reasoning)
        guard !inputOverflow2, !outputOverflow else { return nil }
        return (totalInput, totalOutput)
    }
}

/// Thin typed turn identity decoded from an assistant message. It is retained only
/// for turn-line derivation and never carries message bodies.
struct OpenCodeV2TurnMetadata: Equatable, Sendable {
    let agent: String
    let providerID: String
    let modelID: String
    let variant: String?
    let interrupted: Bool
    /// 2.4.x request-path timing. Steps from 2.2.x leave it nil and rate from
    /// `fact.created` instead.
    let firstToken: Date?

    init(
        agent: String,
        providerID: String,
        modelID: String,
        variant: String?,
        interrupted: Bool,
        firstToken: Date? = nil
    ) {
        self.agent = agent
        self.providerID = providerID
        self.modelID = modelID
        self.variant = variant
        self.interrupted = interrupted
        self.firstToken = firstToken
    }
}

/// A projected user attachment. Its bytes stay in the provider's base64 payload; only
/// the decoded byte count is retained so the projection cannot hold file bodies.
struct OpenCodeV2UserFile: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case inline
        case uri(String)
    }

    let dataBytes: Int
    let mime: String
    let source: Source
    let name: String?
    let description: String?
}

/// One projected message. Session ownership belongs to the request/event that returned
/// it; a projected message has no sessionID of its own.
struct OpenCodeV2Message: Equatable, Sendable {
    let id: String
    let fact: OpenCodeMessageFact
    let files: [OpenCodeV2UserFile]
    let tokens: OpenCodeV2TokenUsage?
    let cost: Double?
    let turn: OpenCodeV2TurnMetadata?
    private let parts: [OpenCodeV2MessagePart]

    init(
        id: String,
        fact: OpenCodeMessageFact,
        files: [OpenCodeV2UserFile] = [],
        tokens: OpenCodeV2TokenUsage? = nil,
        cost: Double? = nil,
        turn: OpenCodeV2TurnMetadata? = nil,
        parts: [OpenCodeV2MessagePart] = []
    ) {
        self.id = id
        self.fact = fact
        self.files = files
        self.tokens = tokens
        self.cost = cost
        self.turn = turn
        self.parts = parts
    }

    /// Stable row anchors are "<messageID>:<ordinal>"; `ordinal` is the first row's
    /// position in the containing projection.
    func entries(ordinal: Int) -> [OpenCodeConversationEntry] {
        parts.enumerated().map { offset, part in
            OpenCodeConversationEntry(
                id: "\(id):\(ordinal + offset)",
                messageID: id,
                kind: part.kind,
                created: part.created,
                reasoningCompleted: part.reasoningCompleted
            )
        }
    }
}

struct OpenCodeV2MessagePart: Equatable, Sendable {
    let kind: OpenCodeConversationEntry.Kind
    let created: Date?
    let reasoningCompleted: Date?

    init(
        kind: OpenCodeConversationEntry.Kind,
        created: Date?,
        reasoningCompleted: Date? = nil
    ) {
        self.kind = kind
        self.created = created
        self.reasoningCompleted = reasoningCompleted
    }
}

/// The current facts of a session that transcript admission depends on.
struct OpenCodeV2SessionContext: Equatable, Sendable {
    let location: OpenCodeLocationContext
    let revertMessageID: String?
}

struct OpenCodeV2MessagePage: Equatable, Sendable {
    let messages: [OpenCodeV2Message]
    let next: String?
    let previous: String?
}

enum OpenCodeV2ExecutionOutcome: Equatable, Sendable {
    case started, succeeded, failed, interrupted
}

enum OpenCodeV2InterruptReason: String, Equatable, Sendable {
    case user, shutdown, superseded, inactivity
}

struct OpenCodeV2ExecutionEvent: Equatable, Sendable {
    let sessionID: String
    let outcome: OpenCodeV2ExecutionOutcome
    let error: String?
    let reason: OpenCodeV2InterruptReason?
}

struct OpenCodeV2StreamEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case textStarted, textDelta, textEnded
        case reasoningStarted, reasoningDelta, reasoningEnded
    }

    let kind: Kind
    let sessionID: String
    let assistantMessageID: String
    let ordinal: Int
    let delta: String?
    let text: String?
}

struct OpenCodeV2ToolEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case inputStarted, inputDelta, inputEnded, called, progress, success, failed
    }

    let kind: Kind
    let sessionID: String
    let assistantMessageID: String
    let toolID: String
    let name: String?
    let delta: String?
    let text: String?
    /// Object input rendered as JSON text at this boundary.
    let input: String?
    let content: [OpenCodeToolContent]
    let error: String?
    let executed: Bool?
    /// Provider metadata association for a child session, matching the projected
    /// tool-state mapping. Nil when the event carries no evidenced child ID.
    let childSessionID: String?
}

struct OpenCodeV2StepEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case started, firstToken, streamed, ended, failed
    }

    let kind: Kind
    let sessionID: String
    let assistantMessageID: String
    let startedAt: Date?
    let cost: Double?
    let tokens: OpenCodeV2TokenUsage?
    let error: String?
}

enum OpenCodeV2ShellStatus: String, Equatable, Sendable {
    case running, exited, timeout, killed
}

struct OpenCodeV2ShellInfo: Equatable, Sendable {
    let id: String
    let command: String
    let status: OpenCodeV2ShellStatus
    let exit: Int?
}

struct OpenCodeV2ShellOutput: Equatable, Sendable {
    let text: String
    let truncated: Bool
}

struct OpenCodeV2ShellEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case started, ended
    }

    let kind: Kind
    let sessionID: String
    let shell: OpenCodeV2ShellInfo
    let output: OpenCodeV2ShellOutput?
}

enum OpenCodeV2CompactionReason: String, Equatable, Sendable {
    case auto, manual
}

struct OpenCodeV2CompactionEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case started, delta, ended, failed
    }

    let kind: Kind
    let sessionID: String
    let reason: OpenCodeV2CompactionReason?
    let inputID: String?
    let delta: String?
    /// `session.compaction.ended.text` becomes the completed message summary.
    let summary: String?
    let error: String?
    let native: Bool
    let cost: Double?
    let tokens: OpenCodeV2TokenUsage?
}

struct OpenCodeV2PermissionRequest: Equatable, Sendable {
    let id: String
    let sessionID: String
    let action: String
    let resources: [String]
    let save: [String]
    let message: String?
    let toolID: String?

    var pendingPermission: OpenCodePendingPermission {
        var lines = resources
        if let message, !message.isEmpty {
            lines.append(message)
        }
        return OpenCodePendingPermission(
            id: id,
            sessionID: HarnessSessionID(sessionID),
            title: action,
            body: lines.joined(separator: "\n"),
            allowAlways: !save.isEmpty,
            toolID: toolID
        )
    }
}

struct OpenCodeV2PermissionReply: Equatable, Sendable {
    let sessionID: String
    let requestID: String
    let decision: OpenCodePermissionDecision
}

struct OpenCodeV2FormCreated: Equatable, Sendable {
    let form: OpenCodePendingForm
}

struct OpenCodeV2FormReply: Equatable, Sendable {
    let owner: OpenCodeFormOwner
    let formID: String
}

struct OpenCodeV2FormCancelled: Equatable, Sendable {
    let owner: OpenCodeFormOwner
    let formID: String
}

enum OpenCodeV2SelectionEvent: Equatable, Sendable {
    case agent(sessionID: String, agent: String, previous: String?)
    case model(
        sessionID: String,
        providerID: String,
        modelID: String,
        variant: String?,
        previous: OpenCodeV2ModelReference?
    )
    case location(sessionID: String, directory: String)

    var sessionID: String {
        switch self {
        case .agent(let sessionID, _, _): sessionID
        case .model(let sessionID, _, _, _, _): sessionID
        case .location(let sessionID, _): sessionID
        }
    }
}

struct OpenCodeV2ModelReference: Equatable, Sendable {
    let providerID: String
    let id: String
    let variant: String?
}

enum OpenCodeV2SessionEvent: Equatable, Sendable {
    case created(sessionID: String, parentID: String?, title: String?)
    case deleted(sessionID: String)
    case renamed(sessionID: String, title: String)
    case archived(sessionID: String)
    case unarchived(sessionID: String)
    case usage(sessionID: String, cost: Double, tokens: OpenCodeV2TokenUsage)
    case synthetic(sessionID: String, text: String, description: String?)
    case instructions(sessionID: String, text: String?)
    case skill(sessionID: String, name: String, text: String)

    var sessionID: String {
        switch self {
        case .created(let sessionID, _, _), .deleted(let sessionID), .renamed(let sessionID, _),
             .archived(let sessionID), .unarchived(let sessionID), .usage(let sessionID, _, _),
             .synthetic(let sessionID, _, _), .instructions(let sessionID, _),
             .skill(let sessionID, _, _):
            sessionID
        }
    }
}

enum OpenCodeV2InboxEvent: Equatable, Sendable {
    case delivered(sessionID: String, inboxID: String)
    case enqueued(sessionID: String, inboxID: String, itemType: String?)
    case cancelled(sessionID: String, inboxID: String)
    case deliveryChanged(sessionID: String, inboxID: String)

    var sessionID: String {
        switch self {
        case .delivered(let sessionID, _), .enqueued(let sessionID, _, _),
             .cancelled(let sessionID, _), .deliveryChanged(let sessionID, _):
            sessionID
        }
    }
}

enum OpenCodeV2RevertEvent: Equatable, Sendable {
    case staged(sessionID: String, messageID: String)
    case cleared(sessionID: String)
    case committed(sessionID: String, to: String)

    var sessionID: String {
        switch self {
        case .staged(let sessionID, _), .cleared(let sessionID), .committed(let sessionID, _):
            sessionID
        }
    }
}

struct OpenCodeV2RetryEvent: Equatable, Sendable {
    let sessionID: String
    let assistantMessageID: String
    let attempt: Int
    let error: String
}

enum OpenCodeV2EventData: Equatable, Sendable {
    case serverConnected
    case rpc
    case execution(OpenCodeV2ExecutionEvent)
    case stream(OpenCodeV2StreamEvent)
    case tool(OpenCodeV2ToolEvent)
    case step(OpenCodeV2StepEvent)
    case shell(OpenCodeV2ShellEvent)
    case compaction(OpenCodeV2CompactionEvent)
    case permissionAsked(OpenCodeV2PermissionRequest)
    case permissionReplied(OpenCodeV2PermissionReply)
    case formCreated(OpenCodeV2FormCreated)
    case formReplied(OpenCodeV2FormReply)
    case formCancelled(OpenCodeV2FormCancelled)
    case selection(OpenCodeV2SelectionEvent)
    case session(OpenCodeV2SessionEvent)
    case inbox(OpenCodeV2InboxEvent)
    case revert(OpenCodeV2RevertEvent)
    case retry(OpenCodeV2RetryEvent)

    /// Derived from typed data, including a nested form owner. `global` and unknown
    /// form owners are not sessions and yield nil.
    var sessionID: String? {
        switch self {
        case .serverConnected, .rpc:
            nil
        case .execution(let event): event.sessionID
        case .stream(let event): event.sessionID
        case .tool(let event): event.sessionID
        case .step(let event): event.sessionID
        case .shell(let event): event.sessionID
        case .compaction(let event): event.sessionID
        case .permissionAsked(let request): request.sessionID
        case .permissionReplied(let reply): reply.sessionID
        case .formCreated(let created): ownerSessionID(created.form.owner)
        case .formReplied(let reply): ownerSessionID(reply.owner)
        case .formCancelled(let cancelled): ownerSessionID(cancelled.owner)
        case .selection(let event): event.sessionID
        case .session(let event): event.sessionID
        case .inbox(let event): event.sessionID
        case .revert(let event): event.sessionID
        case .retry(let event): event.sessionID
        }
    }
}

struct OpenCodeV2EventLocation: Equatable, Sendable {
    let directory: String
}

struct OpenCodeV2EventDurable: Equatable, Sendable {
    let aggregateID: String
    let seq: UInt64
    let version: Int
}

struct OpenCodeV2Event: Equatable, Sendable {
    let id: String
    let created: Date
    let type: String
    let data: OpenCodeV2EventData
    let location: OpenCodeV2EventLocation?
    let durable: OpenCodeV2EventDurable?

    var sessionID: String? {
        data.sessionID
    }

    /// The adapter's typed transcript invalidation map. It carries only observed
    /// identity fields and never fabricates an ordinal, attempt or creation event.
    var transcriptInvalidation: OpenCodeV2TranscriptInvalidation? {
        switch data {
        case .step(let step):
            return OpenCodeV2TranscriptInvalidation(
                sessionID: step.sessionID,
                messageID: step.assistantMessageID,
                scope: step.kind == .started ? .windowAndMessage : .message,
                part: OpenCodeV2TranscriptPartIdentity(kind: .step, ordinal: nil, toolID: nil),
                stepStartedAt: step.startedAt
            )
        case .stream(let stream):
            let kind: OpenCodeV2TranscriptPartIdentity.Kind =
                stream.kind == .textStarted || stream.kind == .textDelta || stream.kind == .textEnded
                ? .text
                : .reasoning
            return OpenCodeV2TranscriptInvalidation(
                sessionID: stream.sessionID,
                messageID: stream.assistantMessageID,
                scope: .message,
                part: OpenCodeV2TranscriptPartIdentity(
                    kind: kind, ordinal: stream.ordinal, toolID: nil
                ),
                stepStartedAt: nil
            )
        case .tool(let tool):
            return OpenCodeV2TranscriptInvalidation(
                sessionID: tool.sessionID,
                messageID: tool.assistantMessageID,
                scope: .message,
                part: OpenCodeV2TranscriptPartIdentity(
                    kind: .tool, ordinal: nil, toolID: tool.toolID
                ),
                stepStartedAt: nil
            )
        case .retry(let retry):
            return OpenCodeV2TranscriptInvalidation(
                sessionID: retry.sessionID,
                messageID: retry.assistantMessageID,
                scope: .message,
                part: OpenCodeV2TranscriptPartIdentity(kind: .retry, ordinal: nil, toolID: nil),
                stepStartedAt: nil
            )
        case .execution(let execution):
            return windowInvalidation(execution.sessionID)
        case .inbox(.delivered(let sessionID, _)):
            return windowInvalidation(sessionID)
        case .inbox(.enqueued), .inbox(.cancelled), .inbox(.deliveryChanged):
            return nil
        case .session(.synthetic(let sessionID, _, _)):
            return windowInvalidation(sessionID)
        case .session(.instructions(let sessionID, let text)):
            guard text != nil else { return nil }
            return windowInvalidation(sessionID)
        case .session(.skill(let sessionID, _, _)):
            return windowInvalidation(sessionID)
        case .session(.created), .session(.deleted), .session(.renamed),
             .session(.archived), .session(.unarchived), .session(.usage):
            return nil
        case .selection(let selection):
            return windowInvalidation(selection.sessionID)
        case .shell(let shell):
            return windowInvalidation(shell.sessionID)
        case .compaction(let compaction):
            return windowInvalidation(compaction.sessionID)
        case .revert(let revert):
            return windowInvalidation(revert.sessionID)
        case .permissionAsked, .permissionReplied,
             .formCreated, .formReplied, .formCancelled,
             .serverConnected, .rpc:
            return nil
        }
    }

    private func windowInvalidation(
        _ sessionID: String
    ) -> OpenCodeV2TranscriptInvalidation {
        OpenCodeV2TranscriptInvalidation(
            sessionID: sessionID,
            messageID: nil,
            scope: .window,
            part: nil,
            stepStartedAt: nil
        )
    }
}

struct OpenCodeV2TranscriptPartIdentity: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case text, reasoning, tool, retry, step
    }

    let kind: Kind
    let ordinal: Int?
    let toolID: String?
}

struct OpenCodeV2TranscriptInvalidation: Equatable, Sendable {
    enum Scope: Equatable, Sendable {
        case window
        case message
        case windowAndMessage
    }

    let sessionID: String
    let messageID: String?
    let scope: Scope
    let part: OpenCodeV2TranscriptPartIdentity?
    let stepStartedAt: Date?
}

enum OpenCodeV2DecodingError: Error, Equatable {
    case malformedResponse
    case toolNotFound(String)
    case toolMalformed(String)
}

private func ownerSessionID(_ owner: OpenCodeFormOwner) -> String? {
    guard case .session(let sessionID) = owner else { return nil }
    return sessionID.rawValue
}

enum OpenCodeV2Decoding {
    /// Local tool-detail display budget. Provider completeness stays unknown because a
    /// provider may already have truncated or omitted data.
    static let detailDisplayBudget = 16 << 20
    /// Reviewed structural proxy for one potential split piece or file row.
    /// This bounds pre-split accounting, not exact heap use.
    private static let detailStructuralBytes = 64

    static func message(_ data: Data) -> OpenCodeV2Message? {
        try? decodeMessage(data, decoder: JSONDecoder())
    }

    /// Decodes the `{data: message}` response of a whole-message read.
    static func wrappedMessage(_ data: Data) throws -> OpenCodeV2Message {
        let decoder = JSONDecoder()
        let response = try decoder.decode(WireDataResponse<JSONValue>.self, from: data)
        guard let raw = response.data.jsonData,
              let message = try decodeMessage(raw, decoder: decoder) as OpenCodeV2Message? else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        return message
    }

    static func messagePage(_ data: Data) throws -> OpenCodeV2MessagePage {
        let decoder = JSONDecoder()
        let page = try decoder.decode(WireMessagePage.self, from: data)
        let messages = page.data.compactMap { item -> OpenCodeV2Message? in
            guard let value = item.value, let encoded = value.jsonData else { return nil }
            return message(encoded)
        }
        return OpenCodeV2MessagePage(messages: messages, next: page.cursor.next, previous: page.cursor.previous)
    }

    static func event(_ data: Data) -> OpenCodeV2Event? {
        try? decodeEvent(data)
    }

    static func permission(_ data: Data) throws -> OpenCodePendingPermission {
        let request = try JSONDecoder().decode(WirePermissionRequest.self, from: data)
        let sessionID = try checkedSessionID(request.sessionID)
        return OpenCodeV2PermissionRequest(
            id: request.id,
            sessionID: sessionID,
            action: request.action,
            resources: request.resources,
            save: request.save ?? [],
            message: request.message,
            toolID: request.toolID
        ).pendingPermission
    }

    static func form(_ data: Data) throws -> OpenCodePendingForm {
        let form = try JSONDecoder().decode(WireFormInfo.self, from: data)
        return try pendingForm(form)
    }

    /// Peer-only question decoding. This is deliberately separate from the
    /// native `pendingForm`/`supportedField` path: a real OpenCode question
    /// always sets `custom: true`, which the native UI keeps on its explicit TUI
    /// fallback. The peer path retains the question header, text, options and
    /// custom-answer capability without changing native presentation.
    static func peerForms(_ data: Data, session: HarnessSessionID)
        throws -> [OpenCodeAgentMessageQuestionForm] {
        let elements = try peerElements(data)
        var forms: [OpenCodeAgentMessageQuestionForm] = []
        for element in elements {
            let wire = try JSONDecoder().decode(WireFormInfo.self, from: element)
            if let form = try peerForm(wire, session: session) {
                forms.append(form)
            }
        }
        return forms
    }

    /// Peer-only permission decoding. Only the exact safe literals are
    /// answerable; every other pending permission becomes a content-free
    /// human-only candidate. Provider resources, messages, save scopes, source
    /// identities and metadata never enter the peer projection.
    static func peerPermissions(_ data: Data, session: HarnessSessionID)
        throws -> [OpenCodeAgentMessagePermissionCandidate] {
        let elements = try peerElements(data)
        return try elements.map { element in
            let request = try JSONDecoder().decode(WirePermissionRequest.self, from: element)
            let requestSession = try checkedSessionID(request.sessionID)
            guard requestSession == session.rawValue else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            let id = try required(request.id, field: "id")
            guard let safe = safePermission(request) else { return .humanOnly(id: id) }
            let permission = OpenCodeAgentMessagePermission(
                requestID: id,
                session: session,
                safe: safe
            )
            guard permission.pending.isValid else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            return .answerable(permission)
        }
    }

    private static func peerElements(_ data: Data) throws -> [Data] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        guard let envelope = object as? [String: Any],
              let elements = envelope["data"] as? [Any],
              elements.count <= 64 else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        return try elements.map { element in
            guard JSONSerialization.isValidJSONObject(element) else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            return try JSONSerialization.data(withJSONObject: element)
        }
    }

    private static func peerForm(_ wire: WireFormInfo, session: HarnessSessionID)
        throws -> OpenCodeAgentMessageQuestionForm? {
        guard case .session(let owner) = formOwner(wire.sessionID) else { return nil }
        guard owner == session else { throw OpenCodeV2DecodingError.malformedResponse }
        guard case .object(let metadata)? = wire.metadata,
              case .string("question")? = metadata["kind"] else { return nil }
        guard wire.id.hasPrefix("frm_") else { throw OpenCodeV2DecodingError.malformedResponse }
        let id = try required(wire.id, field: "id")
        let title = try required(wire.title, field: "title")
        guard title.utf8.count <= 4_096, !wire.fields.isEmpty,
              wire.fields.count <= AgentMessagingProtocol.maximumQuestions else {
            throw OpenCodeV2DecodingError.malformedResponse
        }

        var fields: [OpenCodeAgentMessageQuestionField] = []
        for (index, field) in wire.fields.enumerated() {
            guard field.key == "q\(index)" else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            // These shapes are not answerable through the peer API. The whole
            // form stays human/TUI-only rather than inventing support.
            guard field.hidden == nil, field.when == nil, field.format == nil,
                  field.minLength == nil, field.maxLength == nil, field.pattern == nil,
                  field.minItems == nil, field.maxItems == nil else {
                return nil
            }
            let multiSelect: Bool
            switch field.type {
            case "string": multiSelect = false
            case "multiselect": multiSelect = true
            default: return nil
            }
            let question = try required(field.description ?? "", field: "description")
            let header = field.title.flatMap { $0.isEmpty ? nil : $0 }
            let options = try (field.options ?? []).map { option -> OpenCodeAgentMessageQuestionOption in
                guard !option.value.isEmpty, !option.label.isEmpty else {
                    throw OpenCodeV2DecodingError.malformedResponse
                }
                return OpenCodeAgentMessageQuestionOption(
                    value: option.value,
                    label: option.label,
                    description: option.description.flatMap { $0.isEmpty ? nil : $0 }
                )
            }
            let typed = OpenCodeAgentMessageQuestionField(
                key: field.key,
                header: header,
                question: question,
                options: options,
                multiSelect: multiSelect,
                custom: field.custom ?? false,
                required: field.required ?? false
            )
            guard typed.isValid else { throw OpenCodeV2DecodingError.malformedResponse }
            fields.append(typed)
        }

        let form = OpenCodeAgentMessageQuestionForm(
            id: id,
            session: session,
            title: title,
            fields: fields
        )
        guard form.isValid else { throw OpenCodeV2DecodingError.malformedResponse }
        return form
    }

    private static func safePermission(_ request: WirePermissionRequest)
        -> OpenCodeAgentMessageSafePermission? {
        // A denial message is free text and is never forwarded to a peer. The
        // provider's `save` scope is only used by `always`; this path never sends
        // `always`, and it is deliberately not included in the peer projection.
        guard request.message == nil,
              request.resources.count == 1,
              let resource = request.resources.first else { return nil }
        switch request.action {
        case "shell":
            switch resource {
            case "pwd": return .shellPwd
            case "git status --short": return .shellGitStatusShort
            default: return nil
            }
        case "read":
            return resource == "/dev/null" ? .readDevNull : nil
        default:
            return nil
        }
    }

    static func toolDetail(_ data: Data, toolID: String) throws -> OpenCodeToolDetail {
        let decoder = JSONDecoder()
        let response = try decoder.decode(WireDataResponse<JSONValue>.self, from: data)
        guard let raw = response.data.jsonData else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        let header = try decoder.decode(WireMessageHeader.self, from: raw)
        guard header.type == "assistant" else {
            throw OpenCodeV2DecodingError.toolNotFound(toolID)
        }
        _ = try decoder.decode(WireAssistantMessage.self, from: raw)
        let rawContent = try decoder.decode(WireAssistantRawContent.self, from: raw).content
        var found: JSONValue?
        for item in rawContent {
            guard case .object(let object) = item,
                  case .string("tool")? = object["type"],
                  case .string(toolID)? = object["id"] else { continue }
            found = item
        }
        guard let found else {
            throw OpenCodeV2DecodingError.toolNotFound(toolID)
        }
        guard let foundData = found.jsonData else {
            throw OpenCodeV2DecodingError.toolMalformed(toolID)
        }
        let foundTool: WireTool
        do {
            foundTool = try JSONDecoder().decode(WireTool.self, from: foundData)
        } catch {
            throw OpenCodeV2DecodingError.toolMalformed(toolID)
        }

        let input: String
        let content: [OpenCodeToolContent]
        let error: String?
        switch foundTool.state {
        case .streaming(let text):
            input = text
            content = []
            error = nil
        case .running(let object, _):
            input = object.jsonText
            content = []
            error = nil
        case .completed(let object, let rawContent, _):
            input = object.jsonText
            content = rawContent
            error = nil
        case .failed(let object, let failure, let rawContent, _):
            input = object.jsonText
            content = rawContent
            error = failure.message
        }

        let limited = applyDetailBudget(input: input, content: content, error: error)
        let files: [OpenCodeToolFileDiff]?
        var filesLimited = false
        if ["edit", "patch"].contains(foundTool.canonicalName) {
            let remaining = max(0, detailDisplayBudget - limited.used)
            let parsed = parseToolFiles(
                foundTool.state.metadataObject?["files"],
                remaining: remaining
            )
            files = parsed.files
            filesLimited = parsed.limited
        } else {
            files = nil
        }
        return OpenCodeToolDetail(
            input: limited.input,
            content: limited.content,
            error: limited.error,
            files: files,
            locallyLimited: limited.limited || filesLimited,
            providerCompleteness: .unknown
        )
    }

    /// Decodes `/api/agent`'s `{data: [...]}` response. Agent colours are provider
    /// strings; only recognized RGB hex values become numeric colours.
    static func agents(_ data: Data) throws -> [OpenCodeAgentOption] {
        let response = try JSONDecoder().decode(WireAgentResponse.self, from: data)
        return response.data.map {
            // Agent identity is the value sent back in select/launch actions; the
            // provider display name is presented by the GUI with its normal casing.
            OpenCodeAgentOption(name: $0.id, colour: normalizedColour($0.color))
        }
    }

    private static func decodeMessage(_ data: Data, decoder: JSONDecoder) throws -> OpenCodeV2Message {
        let header = try decoder.decode(WireMessageHeader.self, from: data)
        let created = date(milliseconds: header.time.created)
        switch header.type {
        case "agent-switched":
            let wire = try decoder.decode(WireAgentSwitched.self, from: data)
            _ = try required(wire.agent, field: "agent")
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .agentSwitched, created: created),
                parts: [OpenCodeV2MessagePart(
                    kind: .notice(OpenCodeConversationNotice(
                        kind: .agentSwitched, text: wire.agent
                    )),
                    created: created
                )]
            )
        case "model-switched":
            let wire = try decoder.decode(WireModelSwitched.self, from: data)
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .modelSwitched, created: created),
                parts: [OpenCodeV2MessagePart(
                    kind: .notice(OpenCodeConversationNotice(
                        kind: .modelSwitched,
                        text: "\(wire.model.providerID)/\(wire.model.id)"
                    )),
                    created: created
                )]
            )
        case "location-switched":
            let wire = try decoder.decode(WireLocationSwitched.self, from: data)
            _ = try required(wire.location.directory, field: "location.directory")
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .locationSwitched, created: created),
                parts: [OpenCodeV2MessagePart(
                    kind: .notice(OpenCodeConversationNotice(
                        kind: .moved, text: wire.location.directory
                    )),
                    created: created
                )]
            )
        case "user":
            let wire = try decoder.decode(WireUserMessage.self, from: data)
            let files = (wire.files ?? []).compactMap(\.value).compactMap(projectedFile)
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .user, created: created),
                files: files,
                parts: [OpenCodeV2MessagePart(kind: .user(text: wire.text, canRevert: true), created: created)]
            )
        case "synthetic":
            let wire = try decoder.decode(WireSyntheticMessage.self, from: data)
            let metadata = wire.metadata ?? [:]
            let source = syntheticSource(metadata["source"])
            let description = wire.description ?? ""
            if let source {
                let childID: HarnessSessionID?
                if source == .subagent,
                   case .string(let value)? = metadata["childID"] {
                    childID = HarnessSessionID(value)
                } else {
                    childID = nil
                }
                let agent: String?
                if case .string(let value)? = metadata["agent"] {
                    agent = value
                } else {
                    agent = nil
                }
                return OpenCodeV2Message(
                    id: header.id,
                    fact: fact(header: header, kind: .synthetic, created: created),
                    parts: [OpenCodeV2MessagePart(
                        kind: .completion(OpenCodeBackgroundCompletion(
                            source: source,
                            agent: agent,
                            state: completionState(metadata["state"]),
                            description: description,
                            childSessionID: childID
                        )),
                        created: created
                    )]
                )
            }
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .synthetic, created: created),
                parts: [OpenCodeV2MessagePart(
                    kind: .notice(OpenCodeConversationNotice(
                        kind: .info,
                        text: description,
                        instructionPaths: instructionPaths(in: metadata)
                    )),
                    created: created
                )]
            )
        case "system":
            let wire = try decoder.decode(WireSystemMessage.self, from: data)
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .system, created: created),
                parts: [OpenCodeV2MessagePart(
                    kind: .notice(OpenCodeConversationNotice(
                        kind: .info, text: wire.description ?? wire.text
                    )),
                    created: created
                )]
            )
        case "skill":
            _ = try decoder.decode(WireSkillMessage.self, from: data)
            return message(header: header, kind: .skill, created: created)
        case "shell":
            let wire = try decoder.decode(WireShellMessage.self, from: data)
            guard let status = OpenCodeV2ShellStatus(rawValue: wire.status) else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            let summary = OpenCodeToolSummary(
                toolID: wire.shellID,
                name: "shell",
                display: .shell,
                summary: wire.command,
                state: shellState(status: status, exit: wire.exit)
            )
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .shell, created: created),
                parts: [OpenCodeV2MessagePart(kind: .tool(summary), created: created)]
            )
        case "assistant":
            let wire = try decoder.decode(WireAssistantMessage.self, from: data)
            var parts: [OpenCodeV2MessagePart] = []
            for item in wire.content {
                guard let part = item.value else {
                    parts.append(OpenCodeV2MessagePart(kind: .unknown, created: created))
                    continue
                }
                switch part {
                case .text(let text):
                    parts.append(OpenCodeV2MessagePart(kind: .text(text), created: created))
                case .reasoning(let text, let started, let completed):
                    parts.append(OpenCodeV2MessagePart(
                        kind: .reasoning(text),
                        created: started ?? created,
                        reasoningCompleted: completed
                    ))
                case .tool(let tool):
                    parts.append(OpenCodeV2MessagePart(
                        kind: toolEntry(tool),
                        created: date(milliseconds: tool.time.created)
                    ))
                }
            }
            let interrupted = wire.error?.message == "Step interrupted"
            if let failure = wire.error, !interrupted, wire.retry == nil {
                if failure.type == "provider.free-limit" {
                    parts.append(OpenCodeV2MessagePart(
                        kind: .notice(OpenCodeConversationNotice(
                            kind: .freeLimit,
                            text: failure.message,
                            resetAt: freeLimitReset(
                                failure,
                                base: header.time.completed ?? header.time.created
                            )
                        )),
                        created: created
                    ))
                } else {
                    parts.append(OpenCodeV2MessagePart(
                        kind: .notice(OpenCodeConversationNotice(kind: .error, text: failure.message)),
                        created: created
                    ))
                }
            }
            if let retry = wire.retry {
                let noticeRetry: OpenCodeRetryNotice?
                if retry.at.isFinite {
                    noticeRetry = OpenCodeRetryNotice(
                        attempt: retry.attempt,
                        at: date(milliseconds: retry.at)
                    )
                } else {
                    noticeRetry = nil
                }
                parts.append(OpenCodeV2MessagePart(
                    kind: .notice(OpenCodeConversationNotice(
                        kind: .retry, text: retry.error.message, retry: noticeRetry
                    )),
                    created: created
                ))
            }
            let tokens = wire.tokens.map(tokenUsage)
            let turn = OpenCodeV2TurnMetadata(
                agent: wire.agent,
                providerID: wire.model.providerID,
                modelID: wire.model.id,
                variant: wire.model.variant,
                interrupted: interrupted,
                firstToken: header.time.firstToken.map(date(milliseconds:))
            )
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(
                    header: header,
                    kind: .assistant,
                    created: created,
                    assistantCompleted: header.time.completed.map(date(milliseconds:)),
                    assistantStreamed: header.time.streamed.map(date(milliseconds:)),
                    generatedTokens: tokens?.generatedTokens
                ),
                tokens: tokens,
                cost: wire.cost,
                turn: turn,
                parts: parts
            )
        case "compaction":
            let wire = try decoder.decode(WireCompactionMessage.self, from: data)
            let compaction = try compactedFact(wire)
            let entryKind: OpenCodeConversationEntry.Kind
            switch compaction {
            case .running(let summary):
                entryKind = .notice(OpenCodeConversationNotice(kind: .compaction, text: summary))
            case .completed(let summary, _):
                entryKind = .notice(OpenCodeConversationNotice(kind: .compaction, text: summary))
            case .cancelled:
                entryKind = .notice(OpenCodeConversationNotice(kind: .compaction, text: ""))
            case .failed(let error):
                entryKind = .notice(OpenCodeConversationNotice(kind: .error, text: error))
            }
            let tokens = wire.tokens.map(tokenUsage)
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(
                    header: header,
                    kind: .compaction,
                    created: created,
                    compaction: compaction,
                    compactionTokens: tokens?.displayTokens.map {
                        OpenCodeCompactionTokens(input: $0.input, output: $0.output)
                    }
                ),
                tokens: tokens,
                cost: wire.cost,
                parts: [OpenCodeV2MessagePart(kind: entryKind, created: created)]
            )
        case "idle":
            let wire = try decoder.decode(WireIdleMessage.self, from: data)
            guard ["succeeded", "failed", "interrupted"].contains(wire.outcome) else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            var parts: [OpenCodeV2MessagePart] = []
            if let failure = wire.error {
                parts.append(OpenCodeV2MessagePart(
                    kind: .notice(OpenCodeConversationNotice(kind: .error, text: failure.message)),
                    created: created
                ))
            }
            return OpenCodeV2Message(
                id: header.id,
                fact: fact(header: header, kind: .idle, created: created),
                parts: parts
            )
        default:
            throw OpenCodeV2DecodingError.malformedResponse
        }
    }

    private static func fact(
        header: WireMessageHeader,
        kind: OpenCodeMessageKind,
        created: Date,
        assistantCompleted: Date? = nil,
        compaction: OpenCodeCompactionFact? = nil,
        assistantStreamed: Date? = nil,
        generatedTokens: Int? = nil,
        compactionTokens: OpenCodeCompactionTokens? = nil
    ) -> OpenCodeMessageFact {
        OpenCodeMessageFact(
            id: header.id,
            kind: kind,
            created: created,
            assistantCompleted: assistantCompleted,
            compaction: compaction,
            assistantStreamed: assistantStreamed,
            generatedTokens: generatedTokens,
            compactionTokens: compactionTokens
        )
    }

    /// Only a synthetic message's `metadata.instruction.paths` array names instruction
    /// files. System `instructionSources` keys and empty/unknown shapes stay unknown.
    private static func instructionPaths(in metadata: [String: JSONValue]) -> [String]? {
        guard case .object(let instruction)? = metadata["instruction"],
              case .array(let values)? = instruction["paths"] else { return nil }
        let paths = values.compactMap { value -> String? in
            guard case .string(let path) = value else { return nil }
            return path
        }
        return paths.isEmpty ? nil : paths
    }

    private static func syntheticSource(_ value: JSONValue?) -> OpenCodeBackgroundCompletion.Source? {
        guard case .string(let source)? = value else { return nil }
        return OpenCodeBackgroundCompletion.Source(rawValue: source)
    }

    private static func completionState(_ value: JSONValue?) -> OpenCodeBackgroundCompletion.State {
        guard case .string(let state)? = value else { return .other("") }
        switch state {
        case "completed": return .completed
        case "error": return .failed
        case "cancelled": return .cancelled
        default: return .other(state)
        }
    }

    private static func freeLimitReset(_ error: WireError, base: Double) -> Date? {
        guard let delay = error.retryAfterMs, delay.isFinite, delay >= 0,
              delay <= 7 * 86_400_000, base.isFinite else { return nil }
        let at = base + delay
        guard at.isFinite else { return nil }
        return date(milliseconds: at)
    }

    private static func message(
        header: WireMessageHeader,
        kind: OpenCodeMessageKind,
        created: Date
    ) -> OpenCodeV2Message {
        OpenCodeV2Message(id: header.id, fact: fact(header: header, kind: kind, created: created))
    }

    private static func isNativeCompaction(_ value: JSONValue?) -> Bool {
        guard case .object(let object)? = value,
              let messages = object["messages"], messages != .null else {
            return false
        }
        return true
    }

    private static func compactedFact(_ wire: WireCompactionMessage) throws -> OpenCodeCompactionFact {        guard OpenCodeV2CompactionReason(rawValue: wire.reason) != nil else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        switch wire.status {
        case "running":
            guard let summary = wire.summary else { throw OpenCodeV2DecodingError.malformedResponse }
            return .running(summary: summary)
        case "completed":
            guard let summary = wire.summary else { throw OpenCodeV2DecodingError.malformedResponse }
            return .completed(summary: summary, native: isNativeCompaction(wire.native))
        case "failed":
            guard let error = wire.error else { throw OpenCodeV2DecodingError.malformedResponse }
            if error.type == "aborted" {
                return .cancelled
            }
            return .failed(error: error.message)
        default:
            throw OpenCodeV2DecodingError.malformedResponse
        }
    }

    private static func toolEntry(_ tool: WireTool) -> OpenCodeConversationEntry.Kind {
        let state = toolState(tool)
        if tool.canonicalName == "subagent" {
            let sessionID: HarnessSessionID?
            if let child = tool.state.childSessionID {
                sessionID = HarnessSessionID(child)
            } else {
                sessionID = nil
            }
            let agent = inputString(tool, key: "agent") ?? inputString(tool, key: "subagent_type")
            let background = state == .completed && tool.metadataStatus == "running"
            return .subagent(OpenCodeSubagentRow(
                toolID: tool.id,
                sessionID: sessionID,
                agent: agent,
                description: inputString(tool, key: "description"),
                model: inputString(tool, key: "model"),
                continued: tool.inputString != nil,
                background: background,
                state: subagentState(state)
            ))
        }
        return .tool(OpenCodeToolSummary(
            toolID: tool.id,
            name: tool.name,
            display: tool.display,
            summary: tool.summary,
            state: state
        ))
    }

    private static func toolState(_ tool: WireTool) -> OpenCodeToolSummary.State {
        let state = tool.state.state
        if state == .failed, let error = tool.state.errorMessage, isDenied(error) {
            return .denied
        }
        return state
    }

    private static func isDenied(_ message: String) -> Bool {
        message.contains("QuestionRejectedError")
            || message.contains("rejected permission")
            || message.contains("specified a rule")
            || message.contains("user dismissed")
    }

    private static func subagentState(_ state: OpenCodeToolSummary.State) -> OpenCodeSubagentRow.State {
        switch state {
        case .streaming: .streaming
        case .running: .running
        case .completed: .completed
        case .failed: .failed
        case .denied: .denied
        }
    }

    private static func inputString(_ tool: WireTool, key: String) -> String? {
        guard case .string(let value)? = tool.state.inputObject?[key], !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func shellState(status: OpenCodeV2ShellStatus, exit: Int?) -> OpenCodeToolSummary.State {
        switch status {
        case .running: return .running
        case .exited: return exit == nil || exit == 0 ? .completed : .failed
        case .timeout, .killed: return .failed
        }
    }

    private static func projectedFile(_ wire: WireProjectedFile) -> OpenCodeV2UserFile? {
        guard let bytes = Data(base64Encoded: wire.data) else { return nil }
        let source: OpenCodeV2UserFile.Source
        switch wire.source {
        case .inline:
            source = .inline
        case .uri(let uri):
            source = .uri(uri)
        }
        return OpenCodeV2UserFile(
            dataBytes: bytes.count,
            mime: wire.mime,
            source: source,
            name: wire.name,
            description: wire.description
        )
    }

    private static func parseToolFiles(
        _ value: JSONValue?,
        remaining: Int
    ) -> (files: [OpenCodeToolFileDiff]?, limited: Bool) {
        guard case .array(let items)? = value else { return (nil, false) }
        var files: [OpenCodeToolFileDiff] = []
        var used = 0
        for item in items {
            guard case .object(let object) = item,
                  let path = stringValue(object["file"]) ?? stringValue(object["relativePath"]),
                  let patch = stringValue(object["patch"]),
                  let additions = nonNegativeInt(object["additions"]),
                  let deletions = nonNegativeInt(object["deletions"]),
                  stringValue(object["status"]) != nil || stringValue(object["type"]) != nil else {
                return (nil, false)
            }
            // Charge raw text plus potential split/file structure before calling
            // split(separator:) or building any row.
            guard let cost = structuralCost(path: path, patch: patch) else {
                return (nil, true)
            }
            let (nextUsed, usedOverflow) = used.addingReportingOverflow(cost)
            guard !usedOverflow, nextUsed <= remaining else {
                return (nil, true)
            }
            used = nextUsed
            files.append(OpenCodeToolFileDiff(
                path: path,
                additions: additions,
                deletions: deletions,
                lines: diffLines(patch)
            ))
        }
        return (files, false)
    }

    private static func structuralCost(path: String, patch: String) -> Int? {
        let (rawCost, rawOverflow) = path.utf8.count.addingReportingOverflow(patch.utf8.count)
        guard !rawOverflow, let pieces = splitPieceCount(patch) else { return nil }
        let (splitCost, splitOverflow) = pieces.multipliedReportingOverflow(
            by: detailStructuralBytes
        )
        guard !splitOverflow else { return nil }
        let (fileCost, fileOverflow) = rawCost.addingReportingOverflow(detailStructuralBytes)
        guard !fileOverflow else { return nil }
        let (total, totalOverflow) = fileCost.addingReportingOverflow(splitCost)
        return totalOverflow ? nil : total
    }

    /// Counts every subsequence `split(omittingEmptySubsequences: false)` can
    /// create, including empty and trailing-line pieces, without allocating them.
    private static func splitPieceCount(_ text: String) -> Int? {
        var count = 1
        for byte in text.utf8 where byte == 0x0A {
            let (next, overflow) = count.addingReportingOverflow(1)
            guard !overflow else { return nil }
            count = next
        }
        return count
    }

    private static func stringValue(_ value: JSONValue?) -> String? {
        guard case .string(let value)? = value else { return nil }
        return value
    }

    private static func nonNegativeInt(_ value: JSONValue?) -> Int? {
        guard case .number(let value)? = value, value.isFinite, value >= 0,
              let converted = Int(exactly: value), converted >= 0 else { return nil }
        return converted
    }

    private static func diffLines(_ patch: String) -> [DiffLine] {
        var result: [DiffLine] = []
        for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty { continue }
            if line.hasPrefix("@@") || line.hasPrefix("---") || line.hasPrefix("+++") {
                result.append(DiffLine(kind: .header, text: line))
            } else if line.hasPrefix("+") {
                result.append(DiffLine(kind: .added, text: String(line.dropFirst())))
            } else if line.hasPrefix("-") {
                result.append(DiffLine(kind: .removed, text: String(line.dropFirst())))
            } else if line.hasPrefix(" ") {
                result.append(DiffLine(kind: .context, text: String(line.dropFirst())))
            } else {
                result.append(DiffLine(kind: .header, text: line))
            }
        }
        return result
    }

    private static func decodeEvent(_ data: Data) throws -> OpenCodeV2Event {
        let decoder = JSONDecoder()
        let header = try decoder.decode(WireEventHeader.self, from: data)
        switch header.type {
        case "server.connected":
            let wire = try decoder.decode(WireEventEnvelope<WireEmpty>.self, from: data)
            return makeEvent(wire, data: .serverConnected)
        case let type where type.hasPrefix("rpc."):
            let wire = try decoder.decode(WireEventEnvelope<WireEmpty>.self, from: data)
            return makeEvent(wire, data: .rpc)
        case "session.execution.started", "session.execution.succeeded":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionData>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            let outcome: OpenCodeV2ExecutionOutcome = header.type.hasSuffix("started") ? .started : .succeeded
            return makeEvent(wire, data: .execution(OpenCodeV2ExecutionEvent(
                sessionID: sessionID, outcome: outcome, error: nil, reason: nil
            )))
        case "session.execution.failed":
            let wire = try decoder.decode(WireEventEnvelope<WireExecutionFailed>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            return makeEvent(wire, data: .execution(OpenCodeV2ExecutionEvent(
                sessionID: sessionID, outcome: .failed, error: wire.data.error.message, reason: nil
            )))
        case "session.execution.interrupted":
            let wire = try decoder.decode(WireEventEnvelope<WireExecutionInterrupted>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            guard let reason = OpenCodeV2InterruptReason(rawValue: wire.data.reason) else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            return makeEvent(wire, data: .execution(OpenCodeV2ExecutionEvent(
                sessionID: sessionID, outcome: .interrupted, error: nil, reason: reason
            )))
        case "session.text.started", "session.reasoning.started":
            let wire = try decoder.decode(WireEventEnvelope<WireStreamStarted>.self, from: data)
            return makeEvent(wire, data: .stream(try streamStarted(wire.data, reasoning: header.type.contains("reasoning"))))
        case "session.text.delta", "session.reasoning.delta":
            let wire = try decoder.decode(WireEventEnvelope<WireStreamDelta>.self, from: data)
            return makeEvent(wire, data: .stream(try streamDelta(wire.data, reasoning: header.type.contains("reasoning"))))
        case "session.text.ended", "session.reasoning.ended":
            let wire = try decoder.decode(WireEventEnvelope<WireStreamEnded>.self, from: data)
            return makeEvent(wire, data: .stream(try streamEnded(wire.data, reasoning: header.type.contains("reasoning"))))
        case "session.tool.input.started":
            let wire = try decoder.decode(WireEventEnvelope<WireToolInputStarted>.self, from: data)
            return makeEvent(wire, data: .tool(try toolEvent(
                kind: .inputStarted, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID, toolID: wire.data.id,
                name: wire.data.name
            )))
        case "session.tool.input.delta":
            let wire = try decoder.decode(WireEventEnvelope<WireToolInputDelta>.self, from: data)
            return makeEvent(wire, data: .tool(try toolEvent(
                kind: .inputDelta, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID, toolID: wire.data.id,
                delta: wire.data.delta
            )))
        case "session.tool.input.ended":
            let wire = try decoder.decode(WireEventEnvelope<WireToolInputEnded>.self, from: data)
            return makeEvent(wire, data: .tool(try toolEvent(
                kind: .inputEnded, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID, toolID: wire.data.id,
                text: wire.data.text
            )))
        case "session.tool.called":
            let wire = try decoder.decode(WireEventEnvelope<WireToolCalled>.self, from: data)
            return makeEvent(wire, data: .tool(try toolEvent(
                kind: .called, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID, toolID: wire.data.id,
                input: try objectText(wire.data.input), executed: wire.data.executed
            )))
        case "session.tool.progress":
            let wire = try decoder.decode(WireEventEnvelope<WireToolProgress>.self, from: data)
            let metadata = try object(wire.data.metadata)
            return makeEvent(wire, data: .tool(try toolEvent(
                kind: .progress, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID, toolID: wire.data.id,
                childSessionID: metadataChildSessionID(in: metadata)
            )))
        case "session.tool.success":
            let wire = try decoder.decode(WireEventEnvelope<WireToolSuccess>.self, from: data)
            guard !wire.data.content.isEmpty else { throw OpenCodeV2DecodingError.malformedResponse }
            let metadata = try wire.data.metadata.map(object)
            return makeEvent(wire, data: .tool(try toolEvent(
                kind: .success, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID, toolID: wire.data.id,
                content: wire.data.content.compactMap(\.recognizedContent),
                executed: wire.data.executed,
                childSessionID: metadata.flatMap(metadataChildSessionID(in:))
            )))
        case "session.tool.failed":
            let wire = try decoder.decode(WireEventEnvelope<WireToolFailed>.self, from: data)
            let metadata = try wire.data.metadata.map(object)
            return makeEvent(wire, data: .tool(try toolEvent(
                kind: .failed, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID, toolID: wire.data.id,
                content: (wire.data.content ?? []).compactMap(\.recognizedContent),
                error: wire.data.error.message, executed: wire.data.executed,
                childSessionID: metadata.flatMap(metadataChildSessionID(in:))
            )))
        case "session.step.first-token":
            let wire = try decoder.decode(WireEventEnvelope<WireStepFirstToken>.self, from: data)
            return makeEvent(wire, data: .step(try stepEvent(
                kind: .firstToken, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID
            )))
        case "session.step.started":
            let wire = try decoder.decode(WireEventEnvelope<WireStepStarted>.self, from: data)
            _ = try checkedSessionID(wire.data.sessionID)
            _ = try required(wire.data.assistantMessageID, field: "assistantMessageID")
            _ = try required(wire.data.agent, field: "agent")
            return makeEvent(wire, data: .step(OpenCodeV2StepEvent(
                kind: .started, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID,
                startedAt: date(milliseconds: wire.data.started),
                cost: nil, tokens: nil, error: nil
            )))
        case "session.step.streamed":
            let wire = try decoder.decode(WireEventEnvelope<WireStepStreamed>.self, from: data)
            return makeEvent(wire, data: .step(try stepEvent(
                kind: .streamed, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID
            )))
        case "session.step.ended":
            let wire = try decoder.decode(WireEventEnvelope<WireStepEnded>.self, from: data)
            return makeEvent(wire, data: .step(try stepEvent(
                kind: .ended, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID,
                cost: wire.data.cost, tokens: tokenUsage(wire.data.tokens)
            )))
        case "session.step.failed":
            let wire = try decoder.decode(WireEventEnvelope<WireStepFailed>.self, from: data)
            return makeEvent(wire, data: .step(try stepEvent(
                kind: .failed, sessionID: wire.data.sessionID,
                assistantMessageID: wire.data.assistantMessageID,
                cost: wire.data.cost, tokens: wire.data.tokens.map(tokenUsage),
                error: wire.data.error.message
            )))
        case "session.shell.started", "session.shell.ended":
            if header.type.hasSuffix("started") {
                let wire = try decoder.decode(WireEventEnvelope<WireShellStarted>.self, from: data)
                return makeEvent(wire, data: .shell(try shellEvent(
                    kind: .started, wire: wire.data, output: nil
                )))
            }
            let wire = try decoder.decode(WireEventEnvelope<WireShellEnded>.self, from: data)
            return makeEvent(wire, data: .shell(try shellEvent(
                kind: .ended, wire: wire.data,
                output: OpenCodeV2ShellOutput(text: wire.data.output.output, truncated: wire.data.output.truncated)
            )))
        case "session.compaction.started":
            let wire = try decoder.decode(WireEventEnvelope<WireCompactionStarted>.self, from: data)
            return makeEvent(wire, data: .compaction(try compactionEvent(
                kind: .started, sessionID: wire.data.sessionID,
                reason: wire.data.reason, inputID: wire.data.inputID
            )))
        case "session.compaction.delta":
            let wire = try decoder.decode(WireEventEnvelope<WireCompactionDelta>.self, from: data)
            return makeEvent(wire, data: .compaction(try compactionEvent(
                kind: .delta, sessionID: wire.data.sessionID, delta: wire.data.text
            )))
        case "session.compaction.ended":
            let wire = try decoder.decode(WireEventEnvelope<WireCompactionEnded>.self, from: data)
            return makeEvent(wire, data: .compaction(try compactionEvent(
                kind: .ended, sessionID: wire.data.sessionID,
                reason: wire.data.reason, summary: wire.data.text,
                native: isNativeCompaction(wire.data.native),
                cost: wire.data.cost, tokens: wire.data.tokens.map(tokenUsage)
            )))
        case "session.compaction.failed":
            let wire = try decoder.decode(WireEventEnvelope<WireCompactionFailed>.self, from: data)
            return makeEvent(wire, data: .compaction(try compactionEvent(
                kind: .failed, sessionID: wire.data.sessionID,
                reason: wire.data.reason, inputID: wire.data.inputID,
                error: wire.data.error.message,
                cost: wire.data.cost, tokens: wire.data.tokens.map(tokenUsage)
            )))
        case "permission.asked":
            let wire = try decoder.decode(WireEventEnvelope<WirePermissionAsked>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            return makeEvent(wire, data: .permissionAsked(OpenCodeV2PermissionRequest(
                id: wire.data.id,
                sessionID: sessionID,
                action: wire.data.action,
                resources: wire.data.resources,
                save: wire.data.save ?? [],
                message: wire.data.message,
                toolID: wire.data.toolID
            )))
        case "permission.replied":
            let wire = try decoder.decode(WireEventEnvelope<WirePermissionReplied>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            guard let decision = OpenCodePermissionDecision(rawValue: wire.data.reply) else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            return makeEvent(wire, data: .permissionReplied(OpenCodeV2PermissionReply(
                sessionID: sessionID, requestID: wire.data.requestID, decision: decision
            )))
        case "form.created":
            let wire = try decoder.decode(WireEventEnvelope<WireFormCreated>.self, from: data)
            return makeEvent(wire, data: .formCreated(OpenCodeV2FormCreated(form: try pendingForm(wire.data.form))))
        case "form.replied":
            let wire = try decoder.decode(WireEventEnvelope<WireFormReplied>.self, from: data)
            _ = try object(wire.data.answer)
            return makeEvent(wire, data: .formReplied(OpenCodeV2FormReply(
                owner: formOwner(wire.data.sessionID), formID: wire.data.id
            )))
        case "form.cancelled":
            let wire = try decoder.decode(WireEventEnvelope<WireFormCancelled>.self, from: data)
            return makeEvent(wire, data: .formCancelled(OpenCodeV2FormCancelled(
                owner: formOwner(wire.data.sessionID), formID: wire.data.id
            )))
        case "session.agent.selected":
            let wire = try decoder.decode(WireEventEnvelope<WireAgentSelected>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            return makeEvent(wire, data: .selection(.agent(
                sessionID: sessionID, agent: wire.data.agent, previous: wire.data.previous
            )))
        case "session.model.selected":
            let wire = try decoder.decode(WireEventEnvelope<WireModelSelected>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            let model = wire.data.model
            return makeEvent(wire, data: .selection(.model(
                sessionID: sessionID, providerID: model.providerID, modelID: model.id,
                variant: model.variant, previous: wire.data.previous.map(modelReference)
            )))
        case "session.moved":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionMoved>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            return makeEvent(wire, data: .selection(.location(
                sessionID: sessionID, directory: wire.data.location.directory
            )))
        case "session.created":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionCreated>.self, from: data)
            let sessionID = try checkedSessionID(wire.data.sessionID)
            return makeEvent(wire, data: .session(.created(
                sessionID: sessionID, parentID: wire.data.parentID, title: wire.data.title
            )))
        case "session.deleted":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionData>.self, from: data)
            return makeEvent(wire, data: .session(.deleted(sessionID: try checkedSessionID(wire.data.sessionID))))
        case "session.renamed":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionRenamed>.self, from: data)
            return makeEvent(wire, data: .session(.renamed(
                sessionID: try checkedSessionID(wire.data.sessionID), title: wire.data.title
            )))
        case "session.archived":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionData>.self, from: data)
            return makeEvent(wire, data: .session(.archived(sessionID: try checkedSessionID(wire.data.sessionID))))
        case "session.unarchived":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionData>.self, from: data)
            return makeEvent(wire, data: .session(.unarchived(sessionID: try checkedSessionID(wire.data.sessionID))))
        case "session.usage.updated":
            let wire = try decoder.decode(WireEventEnvelope<WireUsageUpdated>.self, from: data)
            return makeEvent(wire, data: .session(.usage(
                sessionID: try checkedSessionID(wire.data.sessionID),
                cost: wire.data.cost, tokens: tokenUsage(wire.data.tokens)
            )))
        case "session.synthetic":
            let wire = try decoder.decode(WireEventEnvelope<WireSyntheticEvent>.self, from: data)
            return makeEvent(wire, data: .session(.synthetic(
                sessionID: try checkedSessionID(wire.data.sessionID),
                text: wire.data.text, description: wire.data.description
            )))
        case "session.instructions.updated":
            let wire = try decoder.decode(WireEventEnvelope<WireInstructionsUpdated>.self, from: data)
            _ = try object(wire.data.delta)
            return makeEvent(wire, data: .session(.instructions(
                sessionID: try checkedSessionID(wire.data.sessionID), text: wire.data.text
            )))
        case "session.skill.activated":
            let wire = try decoder.decode(WireEventEnvelope<WireSkillActivated>.self, from: data)
            return makeEvent(wire, data: .session(.skill(
                sessionID: try checkedSessionID(wire.data.sessionID),
                name: wire.data.name, text: wire.data.text
            )))
        case "session.inbox.delivered":
            let wire = try decoder.decode(WireEventEnvelope<WireInboxRef>.self, from: data)
            return makeEvent(wire, data: .inbox(.delivered(
                sessionID: try checkedSessionID(wire.data.sessionID), inboxID: wire.data.inboxID
            )))
        case "session.inbox.enqueued":
            let wire = try decoder.decode(WireEventEnvelope<WireInboxEnqueued>.self, from: data)
            let item = try object(wire.data.item)
            let itemType: String?
            if case .string(let value)? = item["type"] {
                itemType = value
            } else {
                itemType = nil
            }
            return makeEvent(wire, data: .inbox(.enqueued(
                sessionID: try checkedSessionID(wire.data.sessionID),
                inboxID: wire.data.inboxID,
                itemType: itemType
            )))
        case "session.inbox.cancelled":
            let wire = try decoder.decode(WireEventEnvelope<WireInboxRef>.self, from: data)
            return makeEvent(wire, data: .inbox(.cancelled(
                sessionID: try checkedSessionID(wire.data.sessionID), inboxID: wire.data.inboxID
            )))
        case "session.inbox.delivery.changed":
            let wire = try decoder.decode(WireEventEnvelope<WireInboxDelivery>.self, from: data)
            guard ["steer", "queue"].contains(wire.data.delivery) else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            return makeEvent(wire, data: .inbox(.deliveryChanged(
                sessionID: try checkedSessionID(wire.data.sessionID), inboxID: wire.data.inboxID
            )))
        case "session.revert.staged":
            let wire = try decoder.decode(WireEventEnvelope<WireRevertStaged>.self, from: data)
            return makeEvent(wire, data: .revert(.staged(
                sessionID: try checkedSessionID(wire.data.sessionID),
                messageID: wire.data.revert.messageID
            )))
        case "session.revert.cleared":
            let wire = try decoder.decode(WireEventEnvelope<WireSessionData>.self, from: data)
            return makeEvent(wire, data: .revert(.cleared(
                sessionID: try checkedSessionID(wire.data.sessionID)
            )))
        case "session.revert.committed":
            let wire = try decoder.decode(WireEventEnvelope<WireRevertCommitted>.self, from: data)
            return makeEvent(wire, data: .revert(.committed(
                sessionID: try checkedSessionID(wire.data.sessionID), to: wire.data.to
            )))
        case "session.retry.scheduled":
            let wire = try decoder.decode(WireEventEnvelope<WireRetryScheduled>.self, from: data)
            return makeEvent(wire, data: .retry(OpenCodeV2RetryEvent(
                sessionID: try checkedSessionID(wire.data.sessionID),
                assistantMessageID: wire.data.assistantMessageID,
                attempt: wire.data.attempt,
                error: wire.data.error.message
            )))
        default:
            throw OpenCodeV2DecodingError.malformedResponse
        }
    }

    private static func makeEvent<T>(_ wire: WireEventEnvelope<T>, data: OpenCodeV2EventData) -> OpenCodeV2Event {
        OpenCodeV2Event(
            id: wire.id,
            created: date(milliseconds: wire.created),
            type: wire.type,
            data: data,
            location: wire.location.map { OpenCodeV2EventLocation(directory: $0.directory) },
            durable: wire.durable.map {
                OpenCodeV2EventDurable(aggregateID: $0.aggregateID, seq: $0.seq, version: $0.version)
            }
        )
    }

    private static func streamStarted(_ wire: WireStreamStarted, reasoning: Bool) throws -> OpenCodeV2StreamEvent {
        OpenCodeV2StreamEvent(
            kind: reasoning ? .reasoningStarted : .textStarted,
            sessionID: try checkedSessionID(wire.sessionID),
            assistantMessageID: try required(wire.assistantMessageID, field: "assistantMessageID"),
            ordinal: try checkedOrdinal(wire.ordinal),
            delta: nil,
            text: nil
        )
    }

    private static func streamDelta(_ wire: WireStreamDelta, reasoning: Bool) throws -> OpenCodeV2StreamEvent {
        OpenCodeV2StreamEvent(
            kind: reasoning ? .reasoningDelta : .textDelta,
            sessionID: try checkedSessionID(wire.sessionID),
            assistantMessageID: try required(wire.assistantMessageID, field: "assistantMessageID"),
            ordinal: try checkedOrdinal(wire.ordinal),
            delta: wire.delta,
            text: nil
        )
    }

    private static func streamEnded(_ wire: WireStreamEnded, reasoning: Bool) throws -> OpenCodeV2StreamEvent {
        OpenCodeV2StreamEvent(
            kind: reasoning ? .reasoningEnded : .textEnded,
            sessionID: try checkedSessionID(wire.sessionID),
            assistantMessageID: try required(wire.assistantMessageID, field: "assistantMessageID"),
            ordinal: try checkedOrdinal(wire.ordinal),
            delta: nil,
            text: wire.text
        )
    }

    private static func toolEvent(
        kind: OpenCodeV2ToolEvent.Kind,
        sessionID: String,
        assistantMessageID: String,
        toolID: String,
        name: String? = nil,
        delta: String? = nil,
        text: String? = nil,
        input: String? = nil,
        content: [OpenCodeToolContent] = [],
        error: String? = nil,
        executed: Bool? = nil,
        childSessionID: String? = nil
    ) throws -> OpenCodeV2ToolEvent {
        OpenCodeV2ToolEvent(
            kind: kind,
            sessionID: try checkedSessionID(sessionID),
            assistantMessageID: try required(assistantMessageID, field: "assistantMessageID"),
            toolID: try required(toolID, field: "id"),
            name: name,
            delta: delta,
            text: text,
            input: input,
            content: content,
            error: error,
            executed: executed,
            childSessionID: childSessionID
        )
    }

    private static func stepEvent(
        kind: OpenCodeV2StepEvent.Kind,
        sessionID: String,
        assistantMessageID: String,
        cost: Double? = nil,
        tokens: OpenCodeV2TokenUsage? = nil,
        error: String? = nil
    ) throws -> OpenCodeV2StepEvent {
        OpenCodeV2StepEvent(
            kind: kind,
            sessionID: try checkedSessionID(sessionID),
            assistantMessageID: try required(assistantMessageID, field: "assistantMessageID"),
            startedAt: nil,
            cost: cost,
            tokens: tokens,
            error: error
        )
    }

    private static func shellEvent(
        kind: OpenCodeV2ShellEvent.Kind,
        wire: WireShellStarted,
        output: OpenCodeV2ShellOutput?
    ) throws -> OpenCodeV2ShellEvent {
        try shellEvent(kind: kind, sessionID: wire.sessionID, shell: wire.shell, output: output)
    }

    private static func shellEvent(
        kind: OpenCodeV2ShellEvent.Kind,
        wire: WireShellEnded,
        output: OpenCodeV2ShellOutput?
    ) throws -> OpenCodeV2ShellEvent {
        try shellEvent(kind: kind, sessionID: wire.sessionID, shell: wire.shell, output: output)
    }

    private static func shellEvent(
        kind: OpenCodeV2ShellEvent.Kind,
        sessionID: String,
        shell: WireShellInfo,
        output: OpenCodeV2ShellOutput?
    ) throws -> OpenCodeV2ShellEvent {
        guard let status = OpenCodeV2ShellStatus(rawValue: shell.status) else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        return OpenCodeV2ShellEvent(
            kind: kind,
            sessionID: try checkedSessionID(sessionID),
            shell: OpenCodeV2ShellInfo(
                id: shell.id, command: shell.command, status: status, exit: shell.exit
            ),
            output: output
        )
    }

    private static func compactionEvent(
        kind: OpenCodeV2CompactionEvent.Kind,
        sessionID: String,
        reason: String? = nil,
        inputID: String? = nil,
        delta: String? = nil,
        summary: String? = nil,
        error: String? = nil,
        native: Bool = false,
        cost: Double? = nil,
        tokens: OpenCodeV2TokenUsage? = nil
    ) throws -> OpenCodeV2CompactionEvent {
        var typedReason: OpenCodeV2CompactionReason?
        if let reason {
            guard let parsed = OpenCodeV2CompactionReason(rawValue: reason) else {
                throw OpenCodeV2DecodingError.malformedResponse
            }
            typedReason = parsed
        }
        return OpenCodeV2CompactionEvent(
            kind: kind,
            sessionID: try checkedSessionID(sessionID),
            reason: typedReason,
            inputID: inputID,
            delta: delta,
            summary: summary,
            error: error,
            native: native,
            cost: cost,
            tokens: tokens
        )
    }

    private static func pendingForm(_ wire: WireFormInfo) throws -> OpenCodePendingForm {
        guard !wire.fields.isEmpty else { throw OpenCodeV2DecodingError.malformedResponse }
        let owner = formOwner(wire.sessionID)
        guard case .session = owner else {
            let reason = owner == .global
                ? "This form belongs to a global request and can only be completed in the TUI."
                : "This form has an unknown owner and can only be completed in the TUI."
            return OpenCodePendingForm(
                id: try required(wire.id, field: "id"),
                owner: owner,
                title: try required(wire.title, field: "title"),
                presentation: .unsupported(reason: reason)
            )
        }

        var fields: [OpenCodeFormField] = []
        for field in wire.fields {
            switch supportedField(field) {
            case .supported(let supported):
                fields.append(supported)
            case .unsupported(let reason):
                return OpenCodePendingForm(
                    id: try required(wire.id, field: "id"),
                    owner: owner,
                    title: try required(wire.title, field: "title"),
                    presentation: .unsupported(reason: reason)
                )
            }
        }
        return OpenCodePendingForm(
            id: try required(wire.id, field: "id"),
            owner: owner,
            title: try required(wire.title, field: "title"),
            presentation: .supported(fields)
        )
    }

    private static func supportedField(_ field: WireFormField) -> FieldSupport {
        if field.hidden != nil {
            return .unsupported("This form contains a hidden field and can only be completed in the TUI.")
        }
        if field.when != nil {
            return .unsupported("This form contains a conditional field and can only be completed in the TUI.")
        }

        let options = field.options?.map {
            OpenCodeFormOption(value: $0.value, label: $0.label, description: $0.description)
        }

        switch field.type {
        case "string":
            if field.format != nil || field.minLength != nil || field.maxLength != nil || field.pattern != nil {
                return .unsupported("This form contains a validated text field and can only be completed in the TUI.")
            }
            if field.custom == true {
                return .unsupported("This form contains a custom-answer field and can only be completed in the TUI.")
            }
            var defaultValue: OpenCodeFormValue?
            if let value = field.defaultValue {
                guard case .string(let text) = value else {
                    return .unsupported("This form contains an unsupported default value and can only be completed in the TUI.")
                }
                defaultValue = .text(text)
            }
            return .supported(OpenCodeFormField(
                key: field.key,
                title: field.title,
                description: field.description,
                type: .string,
                options: options,
                required: field.required ?? false,
                defaultValue: defaultValue
            ))
        case "boolean":
            var defaultValue: OpenCodeFormValue?
            if let value = field.defaultValue {
                guard case .bool(let flag) = value else {
                    return .unsupported("This form contains an unsupported default value and can only be completed in the TUI.")
                }
                defaultValue = .bool(flag)
            }
            return .supported(OpenCodeFormField(
                key: field.key,
                title: field.title,
                description: field.description,
                type: .boolean,
                required: field.required ?? false,
                defaultValue: defaultValue
            ))
        case "multiselect":
            if field.minItems != nil || field.maxItems != nil {
                return .unsupported("This form contains a bounded selection and can only be completed in the TUI.")
            }
            if field.custom == true {
                return .unsupported("This form contains a custom-answer field and can only be completed in the TUI.")
            }
            guard let options else {
                return .unsupported("This form contains a selection without options and can only be completed in the TUI.")
            }
            var defaultValue: OpenCodeFormValue?
            if let value = field.defaultValue {
                guard case .array(let values) = value else {
                    return .unsupported("This form contains an unsupported default value and can only be completed in the TUI.")
                }
                var strings: [String] = []
                for item in values {
                    guard case .string(let text) = item else {
                        return .unsupported("This form contains an unsupported default value and can only be completed in the TUI.")
                    }
                    strings.append(text)
                }
                defaultValue = .choices(strings)
            }
            return .supported(OpenCodeFormField(
                key: field.key,
                title: field.title,
                description: field.description,
                type: .multiselect,
                options: options,
                required: field.required ?? false,
                defaultValue: defaultValue
            ))
        case "number", "integer", "external":
            return .unsupported("This form contains an unsupported \(field.type) field and can only be completed in the TUI.")
        default:
            return .unsupported("This form contains an unknown field type and can only be completed in the TUI.")
        }
    }

    private static func formOwner(_ raw: String) -> OpenCodeFormOwner {
        if raw == "global" {
            return .global
        }
        if (try? checkedSessionID(raw)) != nil {
            return .session(HarnessSessionID(raw))
        }
        return .unknown(raw)
    }

    private static func checkedSessionID(_ raw: String) throws -> String {
        guard raw.hasPrefix("ses") else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        return raw
    }

    private static func checkedOrdinal(_ value: Int) throws -> Int {
        guard value >= 0 else { throw OpenCodeV2DecodingError.malformedResponse }
        return value
    }

    private static func required(_ value: String, field: String) throws -> String {
        guard !value.isEmpty else { throw OpenCodeV2DecodingError.malformedResponse }
        return value
    }

    private static func object(_ value: JSONValue) throws -> [String: JSONValue] {
        guard case .object(let object) = value else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        return object
    }

    private static func objectText(_ value: JSONValue) throws -> String {
        _ = try object(value)
        guard let data = value.jsonData else { throw OpenCodeV2DecodingError.malformedResponse }
        return String(decoding: data, as: UTF8.self)
    }

    private static func tokenUsage(_ wire: WireTokens) -> OpenCodeV2TokenUsage {
        OpenCodeV2TokenUsage(
            input: wire.input,
            output: wire.output,
            reasoning: wire.reasoning,
            cacheRead: wire.cache.read,
            cacheWrite: wire.cache.write
        )
    }

    private static func modelReference(_ wire: WireModelReference) -> OpenCodeV2ModelReference {
        OpenCodeV2ModelReference(providerID: wire.providerID, id: wire.id, variant: wire.variant)
    }

    static func date(milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private static func normalizedColour(_ raw: String?) -> UInt32? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        guard text.allSatisfy(\.isHexDigit) else { return nil }
        if text.count == 3 {
            text = text.map { "\($0)\($0)" }.joined()
        }
        guard text.count == 6 else { return nil }
        return UInt32(text, radix: 16)
    }

    private static func applyDetailBudget(
        input: String,
        content: [OpenCodeToolContent],
        error: String?
    ) -> (
        input: String,
        content: [OpenCodeToolContent],
        error: String?,
        limited: Bool,
        used: Int
    ) {
        let inputCount = input.utf8.count
        if inputCount > detailDisplayBudget {
            return (
                truncateUTF8(input, to: detailDisplayBudget),
                [],
                error == nil ? nil : "",
                true,
                detailDisplayBudget
            )
        }

        var used = inputCount
        var limited = false
        var result: [OpenCodeToolContent] = []
        for item in content {
            let size = displaySize(item)
            if used + size <= detailDisplayBudget {
                result.append(item)
                used += size
                continue
            }
            if case .text(let text) = item {
                let prefix = truncateUTF8(text, to: max(0, detailDisplayBudget - used))
                if !prefix.isEmpty {
                    result.append(.text(prefix))
                    used += prefix.utf8.count
                }
            }
            limited = true
            break
        }

        var budgetedError = error
        if let error {
            let remaining = max(0, detailDisplayBudget - used)
            if error.utf8.count > remaining {
                budgetedError = truncateUTF8(error, to: remaining)
                limited = true
            }
            used += budgetedError?.utf8.count ?? 0
        }
        return (input, result, budgetedError, limited, used)
    }

    private static func displaySize(_ content: OpenCodeToolContent) -> Int {
        switch content {
        case .text(let text):
            text.utf8.count
        case .file(let uri, let mime, let name):
            uri.utf8.count + mime.utf8.count + (name?.utf8.count ?? 0)
        }
    }

    private static func truncateUTF8(_ text: String, to budget: Int) -> String {
        guard budget > 0 else { return "" }
        var used = 0
        var result = ""
        for character in text {
            let size = character.utf8.count
            if used + size > budget { break }
            result.append(character)
            used += size
        }
        return result
    }
}

// MARK: - Private wire shapes

private func metadataChildSessionID(in metadata: [String: JSONValue]) -> String? {
    for key in ["sessionID", "sessionId"] {
        if case .string(let value)? = metadata[key], value.hasPrefix("ses") {
            return value
        }
    }
    return nil
}

private enum FieldSupport {
    case supported(OpenCodeFormField)
    case unsupported(String)
}

private struct Failable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

private struct WireEmpty: Decodable {}

private struct WireDataResponse<Value: Decodable>: Decodable {
    let data: Value
}

private enum JSONValue: Decodable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
    }

    var foundationObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.foundationObject)
        case .object(let values): values.mapValues(\.foundationObject)
        }
    }

    var jsonData: Data? {
        guard JSONSerialization.isValidJSONObject(foundationObject) else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: foundationObject,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    var jsonText: String {
        guard let data = jsonData else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

private struct WireMessageHeader: Decodable {
    let id: String
    let type: String
    let time: WireMessageTime
}

private struct WireMessageTime: Decodable {
    let created: Double
    let firstToken: Double?
    let streamed: Double?
    let completed: Double?
}

private struct WireMessagePage: Decodable {
    let data: [Failable<JSONValue>]
    let cursor: WireCursor
}

private struct WireCursor: Decodable {
    let previous: String?
    let next: String?
}

private struct WireModelReference: Decodable {
    let providerID: String
    let id: String
    let variant: String?
}

private struct WireLocationRef: Decodable {
    let directory: String
}

private struct WireError: Decodable, Equatable {
    let type: String
    let message: String
    let retryAfterMs: Double?
}

private struct WireTokens: Decodable {
    struct Cache: Decodable {
        let read: Int
        let write: Int
    }

    let input: Int
    let output: Int
    let reasoning: Int
    let cache: Cache
}

private struct WireAgentSwitched: Decodable {
    let agent: String
    let previous: String?
}

private struct WireModelSwitched: Decodable {
    let model: WireModelReference
    let previous: WireModelReference?
}

private struct WireLocationSwitched: Decodable {
    let location: WireLocationRef
}

private struct WireUserMessage: Decodable {
    let text: String
    let files: [Failable<WireProjectedFile>]?
}

private struct WireProjectedFile: Decodable {
    enum Source: Decodable {
        case inline
        case uri(String)
    }

    let data: String
    let mime: String
    let source: Source
    let name: String?
    let description: String?

    private enum CodingKeys: String, CodingKey {
        case data, mime, source, name, description
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        data = try container.decode(String.self, forKey: .data)
        mime = try container.decode(String.self, forKey: .mime)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        let sourceContainer = try container.nestedContainer(
            keyedBy: ProjectedSourceKeys.self, forKey: .source
        )
        switch try sourceContainer.decode(String.self, forKey: .type) {
        case "inline":
            source = .inline
        case "uri":
            source = .uri(try sourceContainer.decode(String.self, forKey: .uri))
        default:
            throw OpenCodeV2DecodingError.malformedResponse
        }
    }

    private enum ProjectedSourceKeys: String, CodingKey {
        case type, uri
    }
}

private struct WireSyntheticMessage: Decodable {
    let text: String
    let description: String?
    let metadata: [String: JSONValue]?
}

private struct WireSystemMessage: Decodable {
    let text: String
    let description: String?
}

private struct WireSkillMessage: Decodable {
    let skill: String
    let name: String
    let text: String
}

private struct WireShellMessage: Decodable {
    let shellID: String
    let command: String
    let status: String
    let exit: Int?
}

private struct WireAssistantMessage: Decodable {
    let agent: String
    let model: WireModelReference
    let content: [Failable<WireAssistantPart>]
    let tokens: WireTokens?
    let cost: Double?
    let error: WireError?
    let retry: WireAssistantRetry?
}

private struct WireAssistantRawContent: Decodable {
    let content: [JSONValue]
}

private struct WireAssistantRetry: Decodable {
    let attempt: Int
    let at: Double
    let error: WireError
}

private enum WireAssistantPart: Decodable {
    case text(String)
    case reasoning(text: String, created: Date?, completed: Date?)
    case tool(WireTool)

    private enum CodingKeys: String, CodingKey {
        case type, text, time
    }

    private struct ReasoningTime: Decodable {
        let created: Double
        let completed: Double?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "reasoning":
            let time = try container.decodeIfPresent(ReasoningTime.self, forKey: .time)
            self = .reasoning(
                text: try container.decode(String.self, forKey: .text),
                created: time.map { OpenCodeV2Decoding.date(milliseconds: $0.created) },
                completed: time?.completed.map { OpenCodeV2Decoding.date(milliseconds: $0) }
            )
        case "tool":
            self = .tool(try WireTool(from: decoder))
        default:
            throw OpenCodeV2DecodingError.malformedResponse
        }
    }
}

private struct WireTool: Decodable {
    let id: String
    let name: String
    let state: WireToolState
    let time: WireToolTime

    var subagentTitle: String {
        let values = state.inputObject
        for key in ["description", "agent", "subagent_type"] {
            if case .string(let value)? = values?[key], !value.isEmpty {
                return value
            }
        }
        return "Subagent"
    }

    var canonicalName: String {
        switch name {
        case "bash": "shell"
        case "task": "subagent"
        case "apply_patch": "patch"
        default: name
        }
    }

    var display: OpenCodeToolDisplay {
        switch canonicalName {
        case "shell": .shell
        case "glob": .glob
        case "read": .read
        case "grep": .grep
        case "webfetch": .webfetch
        case "websearch": .websearch
        case "write": .write
        case "edit": .edit
        case "subagent": .subagent
        case "execute": .execute
        case "patch": .patch
        case "todowrite": .todowrite
        case "question": .question
        case "skill": .skill
        default: .generic
        }
    }

    var summary: String {
        switch state {
        case .streaming(let input):
            return input
        case .running, .completed, .failed:
            break
        }
        let values = state.inputObject
        for key in ["command", "filePath", "path", "pattern", "url", "query", "description", "id"] {
            if case .string(let value)? = values?[key], !value.isEmpty {
                return value
            }
        }
        return ""
    }

    var inputString: String? {
        guard let values = state.inputObject else { return nil }
        if case .string(let value)? = values["sessionID"], !value.isEmpty {
            return value
        }
        return nil
    }

    var metadataStatus: String? {
        guard case .string(let value)? = state.metadataObject?["status"] else {
            return nil
        }
        return value
    }
}

private struct WireToolTime: Decodable {
    let created: Double
}

private enum WireToolState {
    case streaming(String)
    case running(JSONValue, metadata: [String: JSONValue])
    case completed(JSONValue, [OpenCodeToolContent], metadata: [String: JSONValue]?)
    case failed(JSONValue, WireError, [OpenCodeToolContent], metadata: [String: JSONValue]?)

    var state: OpenCodeToolSummary.State {
        switch self {
        case .streaming: .streaming
        case .running: .running
        case .completed: .completed
        case .failed: .failed
        }
    }

    var inputObject: [String: JSONValue]? {
        switch self {
        case .streaming:
            return nil
        case .running(let input, _), .completed(let input, _, _), .failed(let input, _, _, _):
            guard case .object(let object) = input else { return nil }
            return object
        }
    }

    var childSessionID: String? {
        let metadata: [String: JSONValue]?
        switch self {
        case .streaming:
            metadata = nil
        case .running(_, let value):
            metadata = value
        case .completed(_, _, let value):
            metadata = value
        case .failed(_, _, _, let value):
            metadata = value
        }
        guard let metadata else { return nil }
        return metadataChildSessionID(in: metadata)
    }

    var metadataObject: [String: JSONValue]? {
        switch self {
        case .streaming:
            return nil
        case .running(_, let metadata):
            return metadata
        case .completed(_, _, let metadata):
            return metadata
        case .failed(_, _, _, let metadata):
            return metadata
        }
    }

    var errorMessage: String? {
        guard case .failed(_, let error, _, _) = self else { return nil }
        return error.message
    }
}

extension WireToolState: Decodable {
    private enum CodingKeys: String, CodingKey {
        case status, input, content, error, metadata
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .status) {
        case "streaming":
            self = .streaming(try container.decode(String.self, forKey: .input))
        case "running":
            let input = try Self.objectDictionary(container.decode(JSONValue.self, forKey: .input))
            let metadata = try Self.objectDictionary(container.decode(JSONValue.self, forKey: .metadata))
            self = .running(.object(input), metadata: metadata)
        case "completed":
            let input = try Self.objectDictionary(container.decode(JSONValue.self, forKey: .input))
            let raw = try container.decode([WireToolContentItem].self, forKey: .content)
            guard !raw.isEmpty else { throw OpenCodeV2DecodingError.malformedResponse }
            let content = raw.compactMap(\.recognizedContent)
            let metadata = try container.decodeIfPresent(JSONValue.self, forKey: .metadata)
                .map { try Self.objectDictionary($0) }
            self = .completed(.object(input), content, metadata: metadata)
        case "error":
            let input = try Self.objectDictionary(container.decode(JSONValue.self, forKey: .input))
            let failure = try container.decode(WireError.self, forKey: .error)
            let raw = try container.decodeIfPresent([WireToolContentItem].self, forKey: .content)
            if let raw, raw.isEmpty { throw OpenCodeV2DecodingError.malformedResponse }
            let content = (raw ?? []).compactMap(\.recognizedContent)
            let metadata = try container.decodeIfPresent(JSONValue.self, forKey: .metadata)
                .map { try Self.objectDictionary($0) }
            self = .failed(.object(input), failure, content, metadata: metadata)
        default:
            throw OpenCodeV2DecodingError.malformedResponse
        }
    }

    private static func objectDictionary(_ value: JSONValue) throws -> [String: JSONValue] {
        guard case .object(let object) = value else {
            throw OpenCodeV2DecodingError.malformedResponse
        }
        return object
    }
}

private enum WireToolContentItem: Decodable {
    case recognized(OpenCodeToolContent)
    case unknownVariant

    private enum CodingKeys: String, CodingKey {
        case type, text, uri, mime, name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "text":
            self = .recognized(.text(try container.decode(String.self, forKey: .text)))
        case "file":
            self = .recognized(.file(
                uri: try container.decode(String.self, forKey: .uri),
                mime: try container.decode(String.self, forKey: .mime),
                name: try container.decodeIfPresent(String.self, forKey: .name)
            ))
        default:
            self = .unknownVariant
        }
    }

    var recognizedContent: OpenCodeToolContent? {
        guard case .recognized(let content) = self else { return nil }
        return content
    }
}

private struct WireCompactionMessage: Decodable {
    let status: String
    let reason: String
    let summary: String?
    let error: WireError?
    let native: JSONValue?
    let cost: Double?
    let tokens: WireTokens?
}

private struct WireIdleMessage: Decodable {
    let outcome: String
    let error: WireError?
}

private struct WirePermissionRequest: Decodable {
    let id: String
    let sessionID: String
    let action: String
    let resources: [String]
    let save: [String]?
    let message: String?
    let source: WirePermissionSource?

    var toolID: String? {
        guard source?.type == "tool" else { return nil }
        return source?.id
    }
}

private struct WirePermissionSource: Decodable {
    let type: String
    let id: String?
}

private struct WirePermissionAsked: Decodable {
    let id: String
    let sessionID: String
    let action: String
    let resources: [String]
    let save: [String]?
    let message: String?
    let source: WirePermissionSource?

    var toolID: String? {
        guard source?.type == "tool" else { return nil }
        return source?.id
    }
}

private struct WirePermissionReplied: Decodable {
    let sessionID: String
    let requestID: String
    let reply: String
}

private struct WireFormInfo: Decodable {
    let id: String
    let sessionID: String
    let title: String
    let metadata: JSONValue?
    let fields: [WireFormField]
}

private struct WireFormField: Decodable {
    let key: String
    let title: String?
    let description: String?
    let type: String
    let required: Bool?
    let hidden: Bool?
    let when: [WireWhen]?
    let options: [WireFormOption]?
    let defaultValue: JSONValue?
    let format: String?
    let minLength: Int?
    let maxLength: Int?
    let pattern: String?
    let minItems: Int?
    let maxItems: Int?
    let custom: Bool?

    private enum CodingKeys: String, CodingKey {
        case key, title, description, type, required, hidden, when, options
        case defaultValue = "default"
        case format, minLength, maxLength, pattern, minItems, maxItems, custom
    }
}

private struct WireWhen: Decodable {
    let key: String
    let op: String
    let value: JSONValue
}

private struct WireFormOption: Decodable {
    let value: String
    let label: String
    let description: String?
}

private struct WireFormCreated: Decodable {
    let form: WireFormInfo
}

private struct WireFormReplied: Decodable {
    let id: String
    let sessionID: String
    let answer: JSONValue
}

private struct WireFormCancelled: Decodable {
    let id: String
    let sessionID: String
}

private struct WireAgentResponse: Decodable {
    let data: [WireAgent]
}

private struct WireAgent: Decodable {
    let id: String
    let name: String
    let color: String?
}

private struct WireEventHeader: Decodable {
    let id: String
    let created: Double
    let type: String
}

private struct WireEventEnvelope<Payload: Decodable>: Decodable {
    let id: String
    let created: Double
    let type: String
    let data: Payload
    let location: WireEventLocation?
    let durable: WireEventDurable?
}

private struct WireEventLocation: Decodable {
    let directory: String
}

private struct WireEventDurable: Decodable {
    let aggregateID: String
    let seq: UInt64
    let version: Int
}

private struct WireSessionData: Decodable {
    let sessionID: String
}

private struct WireExecutionFailed: Decodable {
    let sessionID: String
    let error: WireError
}

private struct WireExecutionInterrupted: Decodable {
    let sessionID: String
    let reason: String
}

private struct WireStreamStarted: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let ordinal: Int
}

private struct WireStreamDelta: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let ordinal: Int
    let delta: String
}

private struct WireStreamEnded: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let ordinal: Int
    let text: String
}

private struct WireToolInputStarted: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let id: String
    let name: String
}

private struct WireToolInputDelta: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let id: String
    let delta: String
}

private struct WireToolInputEnded: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let id: String
    let text: String
}

private struct WireToolCalled: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let id: String
    let input: JSONValue
    let executed: Bool
}

private struct WireToolProgress: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let id: String
    let metadata: JSONValue
}

private struct WireToolSuccess: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let id: String
    let content: [WireToolContentItem]
    let executed: Bool
    let metadata: JSONValue?
}

private struct WireToolFailed: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let id: String
    let error: WireError
    let content: [WireToolContentItem]?
    let executed: Bool
    let metadata: JSONValue?
}

private struct WireStepStarted: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let agent: String
    let model: WireModelReference
    let started: Double
}

private struct WireStepFirstToken: Decodable {
    let sessionID: String
    let assistantMessageID: String
}

private struct WireStepStreamed: Decodable {
    let sessionID: String
    let assistantMessageID: String
}

private struct WireStepEnded: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let finish: String
    let cost: Double
    let tokens: WireTokens
}

private struct WireStepFailed: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let error: WireError
    let cost: Double?
    let tokens: WireTokens?
}

private struct WireShellInfo: Decodable {
    let id: String
    let status: String
    let command: String
    let cwd: String
    let shell: String
    let file: String
    let metadata: JSONValue
    let time: WireShellInfoTime
    let exit: Int?
}

private struct WireShellInfoTime: Decodable {
    let started: Double
}

private struct WireShellOutput: Decodable {
    let output: String
    let cursor: Int
    let size: Int
    let truncated: Bool
}

private struct WireShellStarted: Decodable {
    let sessionID: String
    let shell: WireShellInfo
}

private struct WireShellEnded: Decodable {
    let sessionID: String
    let shell: WireShellInfo
    let output: WireShellOutput
}

private struct WireCompactionStarted: Decodable {
    let sessionID: String
    let reason: String
    let inputID: String?
}

private struct WireCompactionDelta: Decodable {
    let sessionID: String
    let text: String
}

private struct WireCompactionEnded: Decodable {
    let sessionID: String
    let reason: String
    let text: String
    let native: JSONValue?
    let cost: Double?
    let tokens: WireTokens?
}

private struct WireCompactionFailed: Decodable {
    let sessionID: String
    let reason: String
    let error: WireError
    let inputID: String?
    let cost: Double?
    let tokens: WireTokens?
}

private struct WireAgentSelected: Decodable {
    let sessionID: String
    let agent: String
    let previous: String?
}

private struct WireModelSelected: Decodable {
    let sessionID: String
    let model: WireModelReference
    let previous: WireModelReference?
}

private struct WireSessionMoved: Decodable {
    let sessionID: String
    let projectID: String
    let location: WireLocationRef
    let subpath: String?
}

private struct WireSessionCreated: Decodable {
    let sessionID: String
    let projectID: String
    let location: WireLocationRef
    let subpath: String?
    let parentID: String?
    let slug: String
    let title: String?
    let version: String
}

private struct WireSessionRenamed: Decodable {
    let sessionID: String
    let title: String
}

private struct WireUsageUpdated: Decodable {
    let sessionID: String
    let cost: Double
    let tokens: WireTokens
}

private struct WireSyntheticEvent: Decodable {
    let sessionID: String
    let text: String
    let description: String?
}

private struct WireInstructionsUpdated: Decodable {
    let sessionID: String
    let delta: JSONValue
    let text: String?
}

private struct WireSkillActivated: Decodable {
    let sessionID: String
    let id: String
    let name: String
    let text: String
}

private struct WireInboxRef: Decodable {
    let sessionID: String
    let inboxID: String
}

private struct WireInboxEnqueued: Decodable {
    let sessionID: String
    let inboxID: String
    let item: JSONValue
}

private struct WireInboxDelivery: Decodable {
    let sessionID: String
    let inboxID: String
    let delivery: String
}

private struct WireRevertStaged: Decodable {
    let sessionID: String
    let revert: WireRevert
}

private struct WireRevert: Decodable {
    let messageID: String
}

private struct WireRevertCommitted: Decodable {
    let sessionID: String
    let to: String
}

private struct WireRetryScheduled: Decodable {
    let sessionID: String
    let assistantMessageID: String
    let attempt: Int
    let at: Double
    let error: WireError
}
