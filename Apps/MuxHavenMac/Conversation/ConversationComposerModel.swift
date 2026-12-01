#if os(macOS)
import Foundation
import MuxHavenCore
import Observation

/// One immutable composer owner. Async send/options/form/permission results are accepted
/// only while this identity still matches; drafts never cross a terminal, attachment,
/// selected conversation or selection generation.
struct ConversationComposerOwner: Equatable, Sendable {
    let terminalID: TerminalSessionID
    let attachmentID: UUID
    let sessionID: HarnessSessionID?
    let selectionGeneration: UInt64
    let draftKey: String
}

/// Composer-local key and IME reducer. It owns no Host state: every effect is interpreted by
/// `ConversationBottomArea`, which still validates the current owner before an async action.
/// A marked-text key always passes through without touching the chord or interrupt arm.
@MainActor @Observable
final class ConversationComposerModel {
    enum Key: Equatable, Sendable {
        case returnKey(shift: Bool)
        case escape
        case ctrl(Character)
        case shiftTab
        case down
        case character(Character)
    }

    enum Effect: Equatable, Sendable {
        case send
        case newline
        case steerNext
        case armInterrupt
        case interrupt
        case background
        case openPalette
        case closeMenu
        case nextAgent
        case nextVariant
        case copyLast
        case openModels
        case compact
        case openSubagents
        case none
        case passThrough
    }

    var isEmpty = true
    var running = false
    var menuOpen = false
    private(set) var queuedCount = 0
    private(set) var interruptArmed = false
    private(set) var chordActive = false
    private(set) var pendingPermission: OpenCodePendingPermission?
    private(set) var pendingForm: OpenCodePendingForm?
    private(set) var formDraft: ConversationFormDraft?
    private(set) var permissionDraft: ConversationPermissionDraft?
    private(set) var attachments: [OpenCodePromptFile] = []
    /// Monotonic attachment intent. A completed send may clear only the exact submission it
    /// captured; changing/removing/re-adding the same file must not look like the old handoff.
    private(set) var attachmentRevision: UInt64 = 0

    @ObservationIgnored private var interruptArmedAt: ContinuousClock.Instant?
    @ObservationIgnored private var syncedSessionKey: String?

    var formOwnerIsGlobal: Bool {
        guard let pendingForm else { return false }
        if case .global = pendingForm.owner { return true }
        return false
    }

    var formOwnerIsUnknown: Bool {
        guard let pendingForm else { return false }
        if case .unknown = pendingForm.owner { return true }
        return false
    }

    var formValues: [String: OpenCodeFormValue]? {
        guard canSubmitForm else { return nil }
        return formDraft?.values()
    }

    var canSubmitForm: Bool {
        guard let pendingForm, case .supported = pendingForm.presentation,
              let formDraft, formDraft.formID == pendingForm.id else { return false }
        if case .session = pendingForm.owner, formDraft.owner == pendingForm.owner {
            return true
        }
        return false
    }

    var canReplyPermission: Bool {
        guard let pendingPermission, let permissionDraft,
              permissionDraft.permission.id == pendingPermission.id else { return false }
        return true
    }

    func updateText(_ text: String) {
        isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func handle(
        _ key: Key, composing: Bool, at instant: ContinuousClock.Instant
    ) -> Effect {
        // The system input method owns every marked-text key, including Return and Escape.
        // Do not alter chord or interrupt state on this path.
        if composing { return .passThrough }

        if chordActive {
            chordActive = false
            switch key {
            case .character(let character), .ctrl(let character):
                switch Character(character.lowercased()) {
                case "y": return .copyLast
                case "m": return .openModels
                case "c": return .compact
                default: return .passThrough
                }
            default:
                return .passThrough
            }
        }

        if menuOpen {
            if key == .escape {
                menuOpen = false
                return .closeMenu
            }
            return .passThrough
        }

        switch key {
        case .returnKey(let shift):
            if shift { return .newline }
            if isEmpty { return queuedCount > 0 ? .steerNext : .none }
            return .send
        case .escape:
            guard running else { return .none }
            if interruptArmed, let armedAt = interruptArmedAt,
               instant - armedAt <= .seconds(5) {
                interruptArmed = false
                interruptArmedAt = nil
                return .interrupt
            }
            interruptArmed = true
            interruptArmedAt = instant
            return .armInterrupt
        case .ctrl(let character):
            switch Character(character.lowercased()) {
            case "x":
                chordActive = true
                return .none
            case "b":
                return running ? .background : .none
            case "p":
                return .openPalette
            case "t":
                return .nextVariant
            default:
                return .passThrough
            }
        case .shiftTab:
            return .nextAgent
        case .down:
            return isEmpty ? .openSubagents : .passThrough
        case .character:
            return .passThrough
        }
    }

    /// Applies the current Host presentation. Request drafts are retained only for the same
    /// request identity and visible owner; a different request starts a fresh draft.
    func sync(state: OpenCodeConversationState?) {
        let sessionKey = state?.sessionID?.rawValue ?? ""
        if syncedSessionKey != sessionKey {
            syncedSessionKey = sessionKey
            chordActive = false
            menuOpen = false
            interruptArmed = false
            interruptArmedAt = nil
        }

        running = state?.bottom.running ?? false
        queuedCount = state?.bottom.queued.count ?? 0
        if !running {
            interruptArmed = false
            interruptArmedAt = nil
        }

        let permission = ConversationBottomPresentation.visiblePermission(state)
        if pendingPermission?.id != permission?.id {
            permissionDraft = permission.map { ConversationPermissionDraft(permission: $0) }
        }
        pendingPermission = permission

        let form = ConversationBottomPresentation.visibleForm(state)
        if formDraft?.formKey != form.map(ConversationFormDraft.key(for:)) {
            formDraft = form.map(ConversationFormDraft.init(form:))
        }
        pendingForm = form
    }

    // MARK: - Attachments

    @discardableResult
    func addAttachment(_ file: OpenCodePromptFile) -> Bool {
        guard file.mention == nil else { return false }
        guard !attachments.contains(where: { $0.uri == file.uri && $0.name == file.name }) else {
            return false
        }
        attachments.append(file)
        attachmentRevision &+= 1
        return true
    }

    func removeAttachment(at index: Int) {
        guard attachments.indices.contains(index) else { return }
        attachments.remove(at: index)
        attachmentRevision &+= 1
    }

    func clearAttachments() {
        attachments.removeAll()
        attachmentRevision &+= 1
    }

    /// Exact attachment intent captured before an async send. The owner and revision are
    /// recorded now so a completion can prove it still owns the same composer intent.
    struct AttachmentSubmission: Equatable, Sendable {
        let owner: ConversationComposerOwner?
        let revision: UInt64
        let files: [OpenCodePromptFile]
    }

    func attachmentSubmission(owner: ConversationComposerOwner?) -> AttachmentSubmission {
        AttachmentSubmission(owner: owner, revision: attachmentRevision, files: attachments)
    }

    /// Finishes the production send handler. Clears only when the captured owner, revision and
    /// exact file intent still match; a late acknowledgement never erases a newer composer.
    @discardableResult
    func finishSend(
        _ submission: AttachmentSubmission,
        currentOwner: ConversationComposerOwner?
    ) -> Bool {
        guard currentOwner == submission.owner,
              attachmentRevision == submission.revision,
              attachments == submission.files else { return false }
        clearAttachments()
        return true
    }

    // MARK: - Typed form and permission drafts

    func setFormText(_ value: String, for key: String) {
        guard canSubmitForm else { return }
        formDraft?.setText(value, for: key)
    }

    func setFormBool(_ value: Bool, for key: String) {
        guard canSubmitForm else { return }
        formDraft?.setBool(value, for: key)
    }

    func toggleFormChoice(_ value: String, for key: String) {
        guard canSubmitForm else { return }
        formDraft?.toggleChoice(value, for: key)
    }

    func formText(for key: String) -> String {
        formDraft?.textValue(key) ?? ""
    }

    func formBool(for key: String) -> Bool {
        formDraft?.boolValue(key) ?? false
    }

    func formChoices(for key: String) -> Set<String> {
        formDraft?.choiceValues(key) ?? []
    }

    func setPermissionReason(_ value: String) {
        permissionDraft?.rejectionReason = value
    }

    func permissionAction(
        _ decision: OpenCodePermissionDecision
    ) -> OpenCodeConversationAction? {
        guard canReplyPermission else { return nil }
        return permissionDraft?.action(decision)
    }

    /// The clickable `esc` status label uses the same arm/interrupt reducer as the keyboard.
    func requestInterrupt(at instant: ContinuousClock.Instant) -> Effect {
        handle(.escape, composing: false, at: instant)
    }
}

/// A typed native form draft. Values are submitted, never option labels, and the whole draft
/// is invalid until every required field is present. Unsupported/global requests never reach
/// this model's submit path.
struct ConversationFormDraft: Equatable {
    let formID: String
    let owner: OpenCodeFormOwner
    let fields: [OpenCodeFormField]
    let formKey: String

    private var textValues: [String: String] = [:]
    private var boolValues: [String: Bool] = [:]
    private var choiceValues: [String: Set<String>] = [:]
    private var touched: Set<String> = []

    static func key(for form: OpenCodePendingForm) -> String {
        let presentation: String
        switch form.presentation {
        case .supported(let fields):
            presentation = fields.map { field in
                "\(field.key):\(field.type.rawValue):\(field.required):\(field.options?.map(\.value).joined(separator: ",") ?? "")"
            }.joined(separator: "|")
        case .unsupported(let reason):
            presentation = "unsupported:\(reason)"
        }
        return "\(form.id)|\(form.owner)|\(presentation)"
    }

    init(form: OpenCodePendingForm) {
        formID = form.id
        owner = form.owner
        formKey = Self.key(for: form)
        guard case .supported(let fields) = form.presentation else {
            self.fields = []
            return
        }
        self.fields = fields
        for field in fields {
            guard let value = field.defaultValue else { continue }
            switch (field.type, value) {
            case (.string, .text(let text)):
                if field.options == nil || field.options?.contains(where: { $0.value == text }) == true {
                    textValues[field.key] = text
                    touched.insert(field.key)
                }
            case (.boolean, .bool(let bool)):
                boolValues[field.key] = bool
                touched.insert(field.key)
            case (.multiselect, .choices(let choices)):
                let allowed = Set((field.options ?? []).map(\.value))
                let retained = Set(choices).intersection(allowed)
                choiceValues[field.key] = retained
                touched.insert(field.key)
            default:
                break
            }
        }
    }

    mutating func setText(_ value: String, for key: String) {
        textValues[key] = value
        touched.insert(key)
    }

    mutating func setBool(_ value: Bool, for key: String) {
        boolValues[key] = value
        touched.insert(key)
    }

    mutating func toggleChoice(_ value: String, for key: String) {
        var values = choiceValues[key] ?? []
        if values.contains(value) { values.remove(value) } else { values.insert(value) }
        choiceValues[key] = values
        touched.insert(key)
    }

    func textValue(_ key: String) -> String { textValues[key] ?? "" }
    func boolValue(_ key: String) -> Bool { boolValues[key] ?? false }
    func choiceValues(_ key: String) -> Set<String> { choiceValues[key] ?? [] }

    var missingRequired: [String] {
        fields.compactMap { field in
            guard field.required else { return nil }
            switch field.type {
            case .string:
                guard let value = textValues[field.key],
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return field.key
                }
                if let options = field.options, !options.contains(where: { $0.value == value }) {
                    return field.key
                }
                return nil
            case .boolean:
                return boolValues[field.key] == nil ? field.key : nil
            case .multiselect:
                return (choiceValues[field.key] ?? []).isEmpty ? field.key : nil
            }
        }
    }

    /// Nil means invalid or a required field is absent. Optional untouched fields are omitted.
    func values() -> [String: OpenCodeFormValue]? {
        guard missingRequired.isEmpty else { return nil }
        var result: [String: OpenCodeFormValue] = [:]
        for field in fields {
            switch field.type {
            case .string:
                guard let text = textValues[field.key], touched.contains(field.key) else { continue }
                if let options = field.options {
                    guard options.contains(where: { $0.value == text }) else { return nil }
                }
                result[field.key] = .text(text)
            case .boolean:
                guard touched.contains(field.key), let value = boolValues[field.key] else { continue }
                result[field.key] = .bool(value)
            case .multiselect:
                guard touched.contains(field.key) else { continue }
                let chosen = choiceValues[field.key] ?? []
                let allowed = Set((field.options ?? []).map(\.value))
                guard chosen.isSubset(of: allowed) else { return nil }
                let ordered = (field.options ?? []).map(\.value).filter(chosen.contains)
                result[field.key] = .choices(ordered)
            }
        }
        return result
    }
}

struct ConversationPermissionDraft: Equatable {
    let permission: OpenCodePendingPermission
    var rejectionReason = ""

    init(permission: OpenCodePendingPermission) {
        self.permission = permission
    }

    func action(_ decision: OpenCodePermissionDecision) -> OpenCodeConversationAction? {
        if decision == .always, !permission.allowAlways { return nil }
        let reason: String?
        if decision == .reject {
            let trimmed = rejectionReason.trimmingCharacters(in: .whitespacesAndNewlines)
            reason = trimmed.isEmpty ? nil : trimmed
        } else {
            reason = nil
        }
        return .replyPermission(id: permission.id, decision: decision, message: reason)
    }
}

/// Pure presentation decisions for the bottom area. A child has no composer, but a visible
/// form still replaces the return row; requests owned by another session are never reassigned.
enum ConversationBottomPresentation {
    static func visiblePermission(
        _ state: OpenCodeConversationState?
    ) -> OpenCodePendingPermission? {
        guard let state, let permission = state.bottom.permission,
              permission.sessionID == state.sessionID else { return nil }
        return permission
    }

    static func visibleForm(_ state: OpenCodeConversationState?) -> OpenCodePendingForm? {
        guard let state, let form = state.bottom.form else { return nil }
        switch form.owner {
        case .session(let owner):
            return owner == state.sessionID ? form : nil
        case .global, .unknown:
            return form
        }
    }

    static func showsComposer(_ state: OpenCodeConversationState?) -> Bool {
        state?.parent == nil
    }

    static func showsReturnRow(_ state: OpenCodeConversationState?) -> Bool {
        guard let state, state.parent != nil else { return false }
        return visibleForm(state) == nil && visiblePermission(state) == nil
    }

    static func escapeTargetsParent(_ state: OpenCodeConversationState?) -> Bool {
        state?.parent != nil
    }
}

/// What Return should do for the current raw composer text. Local commands never send, and a
/// server slash command remains distinct from ordinary prompt text.
enum ConversationComposerSubmission: Equatable, Sendable {
    case send(String)
    case local(ConversationPaletteAction)
    case runCommand(name: String, arguments: String)
    case empty

    static func make(_ text: String) -> Self {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard trimmed.hasPrefix("/") else { return .send(text) }
        let body = String(trimmed.dropFirst())
        let parts = body.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let name = parts.first else { return .empty }
        let arguments = parts.dropFirst().joined(separator: " ")
        if arguments.isEmpty {
            switch name {
            case "copy": return .local(.copyLast)
            case "compact": return .local(.compact)
            case "models": return .local(.showModels)
            case "agents": return .local(.showAgents)
            case "variants": return .local(.showVariants)
            case "subagents": return .local(.showSubagents)
            case "background": return .local(.background)
            case "interrupt": return .local(.interrupt)
            default: break
            }
        }
        return .runCommand(name: name, arguments: arguments)
    }
}

/// Records how a palette was opened. Only a palette opened by an actual slash token may
/// consume typed command text; Ctrl+P and metadata pickers never consume the draft.
enum ConversationPaletteInvocation: Equatable, Sendable {
    case keyboard
    case metadata
    case slashCommand
}

/// Why a composer handoff ran. The view records this before awaiting the Host so a late
/// acknowledgement cannot be attributed to a different command source.
enum ConversationComposerInvocation: Equatable, Sendable {
    case keyboardChord
    case palette(ConversationPaletteInvocation, capturedText: String)
    case slashCommand(text: String)
}

/// Testable text-consumption policy used by the production bottom-area handlers. The current
/// baseline consumes the whole captured draft for a keyboard chord and for any command
/// palette; only the slash-command case is already exact.
enum ConversationComposerTextConsumption {
    static func consumedText(
        invocation: ConversationComposerInvocation,
        currentText: String
    ) -> String? {
        switch invocation {
        case .keyboardChord:
            return nil
        case .palette(.slashCommand, let capturedText):
            return currentText == capturedText ? capturedText : nil
        case .palette:
            return nil
        case .slashCommand(let text):
            return currentText == text ? text : nil
        }
    }

    static func clearText(
        invocation: ConversationComposerInvocation,
        currentText: String,
        expectedText: String?,
        acknowledged: Bool,
        ownerStillCurrent: Bool
    ) -> String? {
        guard acknowledged, ownerStillCurrent, let expectedText,
              currentText == expectedText else { return nil }
        return consumedText(invocation: invocation, currentText: currentText)
    }
}

/// Production bridge between an open palette and the text-consumption policy. Only the command
/// palette may consume text; the origin still decides whether that text is an explicit command.
enum ConversationComposerPaletteCommand {
    static func invocation(
        mode: ConversationPaletteMode,
        origin: ConversationPaletteInvocation,
        text: String
    ) -> ConversationComposerInvocation? {
        mode == .commands ? .palette(origin, capturedText: text) : nil
    }
}

/// Native prompt-file construction. The legacy `mention` is always nil; the URI query used for
/// line selection is not a mention offset and is preserved unchanged.
enum ConversationComposerAttachment {
    static func promptFile(for url: URL) -> OpenCodePromptFile {
        OpenCodePromptFile(
            uri: url.absoluteString,
            name: url.lastPathComponent.isEmpty ? nil : url.lastPathComponent,
            description: nil,
            mention: nil
        )
    }

    static func promptFile(uri: String, name: String?, description: String?) -> OpenCodePromptFile {
        OpenCodePromptFile(uri: uri, name: name, description: description, mention: nil)
    }

    /// Resolve a Host file-search result against the authoritative location context. The
    /// path is never read; only its URL/name metadata becomes a prompt file.
    static func promptFile(
        forSearchPath path: String, location: OpenCodeLocationContext
    ) -> OpenCodePromptFile {
        let base = URL(fileURLWithPath: location.directory, isDirectory: true)
        let url = path.hasPrefix("/")
            ? URL(fileURLWithPath: path)
            : base.appendingPathComponent(path)
        return promptFile(for: url)
    }
}

/// Deterministic `@` token replacement used by file-palette selection. The baseline appends
/// the selected path after the still-live query; production routes selection through this
/// helper so the regression is observable without rendering the view.
enum ConversationComposerMention {
    struct Replacement: Equatable, Sendable {
        let text: String
        let file: OpenCodePromptFile
    }

    static func replacement(
        in text: String, path: String, location: OpenCodeLocationContext
    ) -> Replacement {
        let file = ConversationComposerAttachment.promptFile(
            forSearchPath: path, location: location
        )
        let ns = text as NSString
        let trailingWhitespace = ns.rangeOfCharacter(
            from: .whitespacesAndNewlines, options: .backwards
        )
        let tokenStart = trailingWhitespace.location == NSNotFound
            ? 0
            : trailingWhitespace.location + trailingWhitespace.length
        let tokenRange = NSRange(
            location: tokenStart, length: ns.length - tokenStart
        )
        let token = tokenRange.length > 0 ? ns.substring(with: tokenRange) : ""
        if token.hasPrefix("@") {
            return Replacement(
                text: ns.replacingCharacters(in: tokenRange, with: "@\(path) "),
                file: file
            )
        }
        let separator = text.isEmpty || text.last?.isWhitespace == true ? "" : " "
        return Replacement(text: text + separator + "@\(path) ", file: file)
    }
}

/// Production file-palette application. Replaces the active token and attaches the resolved
/// prompt file so the following send carries the exact current-location metadata.
@MainActor
enum ConversationComposerFileSelection {
    static func apply(
        _ replacement: ConversationComposerMention.Replacement,
        conversation: ConversationModel,
        composer: ConversationComposerModel
    ) {
        conversation.draft = replacement.text
        composer.updateText(replacement.text)
        composer.addAttachment(replacement.file)
    }
}

/// Bottom-area text derived only from typed Host values. Key names stay unchanged while the
/// surrounding words resolve through `Strings`.
enum ConversationBottomText {
    static func metadata(_ bottom: OpenCodeBottomState) -> String? {
        var parts: [String] = []
        if !bottom.agent.isEmpty { parts.append(bottom.agent) }
        let modelProvider = [bottom.model, bottom.provider]
            .filter { !$0.isEmpty }.joined(separator: " ")
        if !modelProvider.isEmpty { parts.append(modelProvider) }
        if let variant = bottom.variant, !variant.isEmpty { parts.append(variant) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func queuedLine(queued: [OpenCodeQueuedPrompt]) -> String? {
        guard let first = queued.first else { return nil }
        let count = Strings.openCodeQueuedCount(queued.count)
        return first.text.isEmpty ? count : "\(count) · \(first.text)"
    }

    static func statusSummary(
        subagents: Int, shells: Int, contextTokens: Int?, contextPercent: Int?, cost: Double?
    ) -> String? {
        var parts: [String] = []
        if subagents > 0 { parts.append(Strings.openCodeSubagentCount(subagents)) }
        if shells > 0 { parts.append(Strings.openCodeShellCount(shells)) }
        if let contextTokens { parts.append(tokenText(contextTokens, percent: contextPercent)) }
        if let cost { parts.append(costText(cost)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func usageHint(
        contextTokens: Int?, contextPercent: Int?, cost: Double?
    ) -> String? {
        contextTokens == nil && contextPercent == nil && cost == nil
            ? Strings.openCodeAgentsHint : nil
    }

    static func tokenText(_ tokens: Int, percent: Int?) -> String {
        let amount: String
        switch tokens {
        case ..<1_000:
            amount = "\(tokens)"
        case ..<1_000_000:
            amount = String(format: "%.1fK", Double(tokens) / 1_000)
        default:
            amount = String(format: "%.1fM", Double(tokens) / 1_000_000)
        }
        guard let percent else { return amount }
        return "\(amount) (\(percent)%)"
    }

    static func costText(_ cost: Double) -> String {
        String(format: "$%.2f", cost)
    }
}
#endif
