#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI

/// The TUI-shaped bottom area. It renders only typed Core values, keeps the text draft in the
/// Task 13 `ConversationModel`, and fences every async Host action with the captured owner.
struct ConversationBottomArea: View {
    let appModel: AppModel
    let conversation: ConversationModel

    @State private var composer = ConversationComposerModel()
    @State private var palette: ConversationPaletteState?
    @State private var fileSearch = ConversationFileSearchState()
    @State private var fileSearchTask: Task<Void, Never>?
    @State private var sending = false
    @FocusState private var childFocused: Bool

    private var state: OpenCodeConversationState? { conversation.state }

    var body: some View {
        VStack(spacing: 6) {
            if let state {
                content(state)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 800)
        .frame(maxWidth: .infinity)
        .onAppear { composer.sync(state: state) }
        .onChange(of: state?.bottom) { composer.sync(state: state) }
        .onChange(of: state?.parent) { composer.sync(state: state) }
        .onChange(of: state?.sessionID) {
            composer.sync(state: state)
            composer.clearAttachments()
            closePalette()
        }
        .onChange(of: state?.location) {
            fileSearch.invalidateLocation(state?.location)
            fileSearchTask?.cancel()
            fileSearchTask = nil
        }
        .onChange(of: conversation.draft) {
            composer.updateText(conversation.draft)
        }
        .onDisappear {
            fileSearchTask?.cancel()
            fileSearchTask = nil
        }
    }

    @ViewBuilder
    private func content(_ state: OpenCodeConversationState) -> some View {
        if let permission = ConversationBottomPresentation.visiblePermission(state) {
            permissionPanel(permission, state: state)
        } else if let form = ConversationBottomPresentation.visibleForm(state) {
            formPanel(form, state: state)
        } else if ConversationBottomPresentation.showsComposer(state) {
            composerStack(state)
        } else {
            returnRow(state)
        }
    }

    // MARK: - Composer

    private func composerStack(_ state: OpenCodeConversationState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if state.bottom.backgroundHint && state.bottom.running {
                Text(Strings.openCodeBackgroundHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let queued = ConversationBottomText.queuedLine(queued: state.bottom.queued) {
                Text(queued)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let palette {
                paletteView(palette, state: state)
            }
            if !composer.attachments.isEmpty {
                attachmentRow
            }
            composerRow(state)
            if let metadata = ConversationBottomText.metadata(state.bottom) {
                metadataRow(metadata, state: state)
            }
            statusRow(state)
        }
    }

    private func composerRow(_ state: OpenCodeConversationState) -> some View {
        HStack(alignment: .top, spacing: 8) {
            bar(state.bottom.agentColor)
            ComposerTextView(
                text: Binding(
                    get: { conversation.draft },
                    set: { conversation.draft = $0 }
                ),
                composer: composer,
                onTextChanged: { text in
                    conversation.draft = text
                    composer.updateText(text)
                    updatePaletteForText(text)
                },
                onEffect: { effect in
                    apply(effect, state: state)
                },
                onAttach: { files in
                    for file in files { composer.addAttachment(file) }
                }
            )
            .frame(minHeight: 24, maxHeight: 120)
        }
        .padding(.vertical, 2)
    }

    private func metadataRow(_ metadata: String, state: OpenCodeConversationState) -> some View {
        HStack(spacing: 8) {
            bar(state.bottom.agentColor)
            HStack(spacing: 0) {
                if !state.bottom.agent.isEmpty {
                    metadataButton(state.bottom.agent) {
                        openPalette(.agents, origin: .metadata, state: state)
                    }
                }
                if !state.bottom.agent.isEmpty,
                   !state.bottom.model.isEmpty || !state.bottom.provider.isEmpty
                    || state.bottom.variant?.isEmpty == false {
                    Text(" · ").foregroundStyle(.secondary)
                }
                if !state.bottom.model.isEmpty || !state.bottom.provider.isEmpty {
                    metadataButton([state.bottom.model, state.bottom.provider]
                        .filter { !$0.isEmpty }.joined(separator: " ")) {
                        openPalette(.models, origin: .metadata, state: state)
                    }
                }
                if state.bottom.variant?.isEmpty == false,
                   !state.bottom.agent.isEmpty
                    || !state.bottom.model.isEmpty || !state.bottom.provider.isEmpty {
                    Text(" · ").foregroundStyle(.secondary)
                }
                if let variant = state.bottom.variant, !variant.isEmpty {
                    metadataButton(variant) {
                        openPalette(.variants, origin: .metadata, state: state)
                    }
                }
            }
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(metadata)
    }

    private func metadataButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(Strings.openCodeChooseOption)
    }

    private func statusRow(_ state: OpenCodeConversationState) -> some View {
        HStack(spacing: 8) {
            if state.bottom.running {
                ProgressView().controlSize(.small)
                Button {
                    apply(composer.requestInterrupt(at: .now), state: state)
                } label: {
                    Text(composer.interruptArmed
                        ? Strings.openCodeInterruptArmed : Strings.openCodeInterruptHint)
                        .font(.system(.caption, design: .monospaced))
                }
                .buttonStyle(.plain)
                .help(Strings.openCodeInterruptHelp)
            } else {
                Text(state.bottom.location)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let summary = ConversationBottomText.statusSummary(
                subagents: state.bottom.subagents.count,
                shells: state.bottom.shells,
                contextTokens: state.bottom.contextTokens,
                contextPercent: state.bottom.contextPercent,
                cost: state.bottom.cost
            ) {
                Button {
                    openPalette(.subagents, origin: .metadata, state: state)
                } label: {
                    Text(summary)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(Strings.openCodeShowSubagents)
            }
            if let hint = ConversationBottomText.usageHint(
                contextTokens: state.bottom.contextTokens,
                contextPercent: state.bottom.contextPercent,
                cost: state.bottom.cost
            ) {
                Text(hint)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Button {
                openPalette(.commands, origin: .metadata, state: state)
            } label: {
                Text(Strings.openCodeCommandsHint)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(Strings.openCodeCommandsHelp)
        }
    }

    private var attachmentRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(composer.attachments.enumerated()), id: \.offset) { index, file in
                    HStack(spacing: 4) {
                        Image(systemName: "paperclip")
                        Text(file.name ?? file.uri)
                            .lineLimit(1)
                        Button {
                            composer.removeAttachment(at: index)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .help(Strings.openCodeRemoveAttachment)
                    }
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color(nsColor: NightSlate.raised))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
            }
        }
    }

    // MARK: - Permission and form replacements

    private func permissionPanel(
        _ permission: OpenCodePendingPermission, state: OpenCodeConversationState
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                bar(state.bottom.agentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Strings.openCodePendingPermission)
                        .font(.caption).foregroundStyle(.secondary)
                    Text(permission.title).font(.callout.weight(.medium))
                    if !permission.body.isEmpty {
                        Text(permission.body)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                }
            }
            TextField(
                Strings.openCodeRejectionReason,
                text: Binding(
                    get: { composer.permissionDraft?.rejectionReason ?? "" },
                    set: { composer.setPermissionReason($0) }
                )
            )
            .textFieldStyle(.roundedBorder)
            .font(.callout)
            HStack(spacing: 8) {
                Button(Strings.openCodeAllowOnce) {
                    replyPermission(permission, .once, state: state)
                }
                Button(Strings.openCodeAllowAlways) {
                    replyPermission(permission, .always, state: state)
                }
                .disabled(!permission.allowAlways)
                Button(Strings.reject, role: .destructive) {
                    replyPermission(permission, .reject, state: state)
                }
                Spacer()
                Button(Strings.openCodeSwitchToTUI) {
                    Task {
                        await appModel.switchSurface(
                            conversation.terminalID, to: .tui, draft: conversation.draft
                        )
                    }
                }
                .buttonStyle(.borderless)
                .help(Strings.draftAttachmentsStay)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private func replyPermission(
        _ permission: OpenCodePendingPermission,
        _ decision: OpenCodePermissionDecision,
        state: OpenCodeConversationState
    ) {
        guard let owner = conversation.composerOwner,
              composer.permissionAction(decision) != nil else { return }
        Task {
            _ = await conversation.replyPermission(
                permission, decision: decision,
                message: permissionMessage(decision), owner: owner
            )
        }
    }

    private func permissionMessage(_ decision: OpenCodePermissionDecision) -> String? {
        guard decision == .reject else { return nil }
        let value = composer.permissionDraft?.rejectionReason
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    private func formPanel(
        _ form: OpenCodePendingForm, state: OpenCodeConversationState
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                bar(state.bottom.agentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Strings.openCodePendingForm)
                        .font(.caption).foregroundStyle(.secondary)
                    Text(form.title).font(.callout.weight(.medium))
                    Text(formOwnerLabel(form))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if case .supported(let fields) = form.presentation,
               case .session = form.owner {
                ForEach(fields, id: \.key) { field in
                    formField(field, form: form)
                }
                HStack {
                    Button(Strings.openCodeSubmitForm) {
                        submitForm(form)
                    }
                    .disabled(composer.formValues == nil || sending)
                    Spacer()
                    Button(Strings.openCodeSwitchToTUI) {
                        Task {
                            await appModel.switchSurface(
                                conversation.terminalID, to: .tui, draft: conversation.draft
                            )
                        }
                    }
                    .buttonStyle(.borderless)
                    .help(Strings.draftAttachmentsStay)
                }
                .controlSize(.small)
            } else {
                if case .unsupported(let reason) = form.presentation {
                    Text(reason)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else {
                    Text(Strings.openCodeFormTUIFallback)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    deficitSpacer
                    Button(Strings.openCodeSwitchToTUI) {
                        Task {
                            await appModel.switchSurface(
                                conversation.terminalID, to: .tui, draft: conversation.draft
                            )
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help(Strings.draftAttachmentsStay)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func formField(_ field: OpenCodeFormField, form: OpenCodePendingForm) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(field.title ?? field.key)
                if field.required { Text("*").foregroundStyle(.red) }
            }
            .font(.callout)
            if let description = field.description, !description.isEmpty {
                Text(description).font(.caption).foregroundStyle(.secondary)
            }
            switch field.type {
            case .string:
                if let options = field.options, !options.isEmpty {
                    Picker("", selection: Binding(
                        get: { composer.formText(for: field.key) },
                        set: { composer.setFormText($0, for: field.key) }
                    )) {
                        Text(Strings.openCodeChooseOption).tag("")
                        ForEach(options, id: \.value) { option in
                            Text(option.label).tag(option.value)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                } else {
                    TextField("", text: Binding(
                        get: { composer.formText(for: field.key) },
                        set: { composer.setFormText($0, for: field.key) }
                    ))
                    .textFieldStyle(.roundedBorder)
                }
            case .boolean:
                Toggle("", isOn: Binding(
                    get: { composer.formBool(for: field.key) },
                    set: { composer.setFormBool($0, for: field.key) }
                ))
                .labelsHidden()
            case .multiselect:
                ForEach(field.options ?? [], id: \.value) { option in
                    Toggle(option.label, isOn: Binding(
                        get: { composer.formChoices(for: field.key).contains(option.value) },
                        set: { enabled in
                            if enabled != composer.formChoices(for: field.key).contains(option.value) {
                                composer.toggleFormChoice(option.value, for: field.key)
                            }
                        }
                    ))
                }
            }
        }
    }

    private func formOwnerLabel(_ form: OpenCodePendingForm) -> String {
        switch form.owner {
        case .session(let id):
            return Strings.openCodeFormSessionOwner(id.rawValue)
        case .global:
            return Strings.openCodeGlobalFormOwner
        case .unknown(let owner):
            return Strings.openCodeUnknownFormOwner(owner)
        }
    }

    private func submitForm(_ form: OpenCodePendingForm) {
        guard let owner = conversation.composerOwner,
              let values = composer.formValues else { return }
        sending = true
        Task {
            _ = await conversation.replyForm(form, values: values, owner: owner)
            sending = false
        }
    }

    private func returnRow(_ state: OpenCodeConversationState) -> some View {
        HStack(spacing: 8) {
            Text(Strings.openCodeBackToMainConversation)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .focusable()
        .focused($childFocused)
        .onAppear { childFocused = true }
        .onKeyPress(.escape) {
            Task { await conversation.goBack() }
            return .handled
        }
        .onTapGesture { Task { await conversation.goBack() } }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Strings.openCodeBackToMainConversation)
    }

    // MARK: - Palette

    private struct ConversationPaletteState: Equatable {
        var mode: ConversationPaletteMode
        var query: String
        var origin: ConversationPaletteInvocation
        var capturedText: String
    }

    private func paletteView(
        _ palette: ConversationPaletteState, state: OpenCodeConversationState
    ) -> some View {
        ConversationCommandPalette(
            mode: palette.mode,
            query: Binding(
                get: { self.palette?.query ?? "" },
                set: { updatePaletteQuery($0) }
            ),
            items: ConversationCommandPaletteModel.items(
                mode: palette.mode, query: palette.query, state: state,
                files: fileSearch.results
            ),
            isLoading: palette.mode == .files && fileSearchTask != nil,
            onSelect: { item in selectPaletteItem(item, state: state) },
            onCancel: { closePalette() }
        )
    }

    private func openPalette(
        _ mode: ConversationPaletteMode,
        origin: ConversationPaletteInvocation,
        state: OpenCodeConversationState
    ) {
        guard ConversationCommandPaletteModel.canUseOptions(state) || mode == .commands
                || mode == .subagents else { return }
        palette = .init(
            mode: mode, query: "", origin: origin, capturedText: conversation.draft
        )
        composer.menuOpen = true
        fileSearch.clearResults()
        if mode == .files { searchFiles(query: "", state: state) }
    }

    private func closePalette() {
        palette = nil
        composer.menuOpen = false
        fileSearchTask?.cancel()
        fileSearchTask = nil
        fileSearch.clearResults()
    }

    private func updatePaletteQuery(_ query: String) {
        guard var palette else { return }
        palette.query = query
        self.palette = palette
        if palette.mode == .files, let state { searchFiles(query: query, state: state) }
    }

    private func updatePaletteForText(_ text: String) {
        if let trigger = ConversationPaletteTrigger.detect(text: text) {
            if palette?.mode != trigger.mode {
                guard ConversationCommandPaletteModel.canUseOptions(state)
                        || trigger.mode == .commands || trigger.mode == .subagents else { return }
                palette = .init(
                    mode: trigger.mode, query: trigger.query,
                    origin: .slashCommand, capturedText: text
                )
                composer.menuOpen = true
                fileSearch.clearResults()
            } else {
                palette?.query = trigger.query
            }
            if trigger.mode == .files, let state { searchFiles(query: trigger.query, state: state) }
        } else if palette?.mode == .files || palette?.mode == .commands {
            closePalette()
        }
    }

    private func searchFiles(query: String, state: OpenCodeConversationState) {
        fileSearchTask?.cancel()
        fileSearch.clearResults()
        guard let owner = conversation.composerOwner,
              ConversationCommandPaletteModel.canUseOptions(state) else { return }
        let token = fileSearch.begin(location: state.location)
        fileSearchTask = Task {
            let values = await conversation.composerFiles(query: query, owner: owner)
            guard !Task.isCancelled,
                  fileSearch.finish(
                    token: token, location: state.location, results: values
                  ) else { return }
            fileSearchTask = nil
        }
    }

    private func selectPaletteItem(
        _ item: ConversationPaletteItem, state: OpenCodeConversationState
    ) {
        let text = conversation.draft
        let paletteInvocation: ConversationComposerInvocation? = palette.flatMap {
            ConversationComposerPaletteCommand.invocation(
                mode: $0.mode, origin: $0.origin, text: text
            )
        }
        let clearsCommand = paletteInvocation.flatMap {
            ConversationComposerTextConsumption.consumedText(
                invocation: $0, currentText: conversation.draft
            )
        } != nil
        let canInsertSelectedFile: Bool
        if case .insertFile(let path) = item.action {
            canInsertSelectedFile = fileSearch.canSelect(path, location: state.location)
        } else {
            canInsertSelectedFile = false
        }
        closePalette()
        switch item.action {
        case .insertFile(let path):
            guard canInsertSelectedFile,
                  let location = state.location else { return }
            let replacement = ConversationComposerMention.replacement(
                in: text, path: path, location: location
            )
            ConversationComposerFileSelection.apply(
                replacement, conversation: conversation, composer: composer
            )
        case .showModels, .showAgents, .showVariants, .showSubagents:
            if clearsCommand, conversation.draft == text {
                conversation.clearCurrentDraft()
                composer.updateText("")
            }
            if let mode = paletteMode(for: item.action) {
                openPalette(mode, origin: .keyboard, state: state)
            }
        default:
            performPalette(
                item.action, expectedText: clearsCommand ? text : nil,
                invocation: paletteInvocation, state: state
            )
        }
    }

    private func paletteMode(for action: ConversationPaletteAction) -> ConversationPaletteMode? {
        switch action {
        case .showModels: .models
        case .showAgents: .agents
        case .showVariants: .variants
        case .showSubagents: .subagents
        default: nil
        }
    }

    // MARK: - Key effects

    private func apply(_ effect: ConversationComposerModel.Effect, state: OpenCodeConversationState) {
        switch effect {
        case .send:
            submitDraft(state: state)
        case .newline, .passThrough:
            break
        case .steerNext:
            guard let first = state.bottom.queued.first else { return }
            performConversation(.steerQueued(id: first.id), state: state)
        case .armInterrupt, .none:
            break
        case .interrupt:
            performConversation(.interrupt, state: state)
        case .background:
            performConversation(.background, state: state)
        case .openPalette:
            openPalette(.commands, origin: .keyboard, state: state)
        case .closeMenu:
            closePalette()
        case .nextAgent:
            nextAgent(state)
        case .nextVariant:
            nextVariant(state)
        case .copyLast:
            _ = conversation.copyReply(through: nil)
        case .openModels:
            openPalette(.models, origin: .keyboard, state: state)
        case .compact:
            let expected = conversation.draft
            performConversation(
                .compact, expectedText: expected,
                invocation: .keyboardChord, state: state
            )
        case .openSubagents:
            openPalette(.subagents, origin: .keyboard, state: state)
        }
    }

    private func submitDraft(state: OpenCodeConversationState) {
        guard !sending else { return }
        let text = conversation.draft
        switch ConversationComposerSubmission.make(text) {
        case .empty:
            return
        case .send(let exact):
            guard let owner = conversation.composerOwner else { return }
            let submission = composer.attachmentSubmission(owner: owner)
            sending = true
            Task {
                let sent = await conversation.sendComposer(
                    text: exact, files: submission.files, draftKey: owner.draftKey,
                    expectedDraft: exact, owner: owner
                )
                if sent {
                    composer.finishSend(
                        submission, currentOwner: conversation.composerOwner
                    )
                }
                sending = false
            }
        case .local(let action):
            performPalette(
                action, expectedText: text,
                invocation: .slashCommand(text: text), state: state
            )
        case .runCommand(let name, let arguments):
            performConversation(
                .runCommand(name: name, arguments: arguments), expectedText: text,
                invocation: .slashCommand(text: text), state: state
            )
        }
    }

    private func performConversation(
        _ action: OpenCodeConversationAction, expectedText: String? = nil,
        invocation: ConversationComposerInvocation = .keyboardChord,
        state: OpenCodeConversationState
    ) {
        guard let owner = conversation.composerOwner else { return }
        Task {
            let ok = await conversation.performComposer(action, owner: owner)
            guard let expectedText,
                  ConversationComposerTextConsumption.clearText(
                    invocation: invocation,
                    currentText: conversation.draft,
                    expectedText: expectedText,
                    acknowledged: ok,
                    ownerStillCurrent: conversation.composerOwner == owner
                  ) != nil else { return }
            conversation.clearCurrentDraft()
        }
    }

    private func performPalette(
        _ action: ConversationPaletteAction, expectedText: String? = nil,
        invocation: ConversationComposerInvocation? = nil,
        state: OpenCodeConversationState
    ) {
        let invocation = invocation ?? .keyboardChord
        switch action {
        case .copyLast:
            let copied = conversation.copyReply(through: nil)
            if copied == .copied, let expectedText,
               ConversationComposerTextConsumption.consumedText(
                    invocation: invocation, currentText: conversation.draft
               ) != nil,
               conversation.draft == expectedText {
                conversation.clearCurrentDraft()
            }
        case .compact:
            performConversation(
                .compact, expectedText: expectedText,
                invocation: invocation, state: state
            )
        case .background:
            performConversation(
                .background, expectedText: expectedText,
                invocation: invocation, state: state
            )
        case .interrupt:
            performConversation(
                .interrupt, expectedText: expectedText,
                invocation: invocation, state: state
            )
        case .runCommand(let name):
            performConversation(
                .runCommand(name: name, arguments: ""), expectedText: expectedText,
                invocation: invocation, state: state
            )
        case .selectAgent(let name):
            performConversation(
                .selectAgent(name), expectedText: expectedText,
                invocation: invocation, state: state
            )
        case .selectModel(let provider, let model, let variant):
            performConversation(
                .selectModel(providerID: provider, modelID: model, variant: variant),
                expectedText: expectedText, invocation: invocation, state: state
            )
        case .selectVariant(let provider, let model, let variant):
            performConversation(
                .selectModel(providerID: provider, modelID: model, variant: variant),
                expectedText: expectedText, invocation: invocation, state: state
            )
        case .showSession(let id):
            performConversation(
                .showSession(id), expectedText: expectedText,
                invocation: invocation, state: state
            )
        case .showModels, .showAgents, .showVariants, .showSubagents:
            break
        case .insertFile:
            break
        }
    }

    private func nextAgent(_ state: OpenCodeConversationState) {
        guard ConversationCommandPaletteModel.canUseOptions(state) else { return }
        let names = state.options.agents.map(\.name)
        guard !names.isEmpty else { return }
        let next: String
        if let index = names.firstIndex(of: state.bottom.agent) {
            next = names[(index + 1) % names.count]
        } else {
            next = names[0]
        }
        performConversation(.selectAgent(next), state: state)
    }

    private func nextVariant(_ state: OpenCodeConversationState) {
        guard ConversationCommandPaletteModel.canUseOptions(state),
              let model = ConversationCommandPaletteModel.currentModel(state),
              !model.variants.isEmpty else { return }
        let current = state.bottom.variant
        let next: String
        if let current, let index = model.variants.firstIndex(of: current) {
            next = model.variants[(index + 1) % model.variants.count]
        } else {
            next = model.variants[0]
        }
        performConversation(
            .selectModel(providerID: model.providerID, modelID: model.id, variant: next),
            state: state
        )
    }

    private func bar(_ colour: UInt32?) -> some View {
        Rectangle()
            .fill(colour.map { Color(nsColor: TerminalProfile.color(hex: $0)) }
                ?? Color(nsColor: NightSlate.raisedBorder))
            .frame(width: 3)
            .accessibilityHidden(true)
    }

    private var deficitSpacer: some View { Spacer() }
}

// MARK: - Native NSTextView

/// The composer is a native `NSTextView`: selection, copy, bracketed paste and input-method
/// marked text stay inside AppKit. Only the composer-local chords are consumed here.
/// Internal visibility is a test seam: the suites drive this exact native adapter.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    let composer: ConversationComposerModel
    let onTextChanged: (String) -> Void
    let onEffect: (ConversationComposerModel.Effect) -> Void
    let onAttach: ([OpenCodePromptFile]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let view = ComposerNSTextView()
        view.coordinator = context.coordinator
        view.delegate = context.coordinator
        view.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textColor = NightSlate.foreground
        view.backgroundColor = .clear
        view.drawsBackground = false
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.textContainerInset = NSSize(width: 2, height: 2)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.string = text
        view.registerForDraggedTypes([.fileURL])
        scroll.documentView = view
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ComposerNSTextView else { return }
        context.coordinator.parent = self
        guard view.string != text, !view.hasMarkedText() else { return }
        let selection = view.selectedRange()
        context.coordinator.applying = true
        view.string = text
        context.coordinator.applying = false
        view.setSelectedRange(NSRange(
            location: min(selection.location, view.string.utf16.count), length: 0
        ))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        var applying = false

        init(_ parent: ComposerTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard !applying, let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            parent.onTextChanged(view.string)
        }

        func key(for event: NSEvent) -> ConversationComposerModel.Key? {
            let flags = event.modifierFlags
            if flags.contains(.command) || flags.contains(.option) { return nil }
            if flags.contains(.control) {
                guard let characters = event.charactersIgnoringModifiers?.lowercased(),
                      characters.count == 1, let character = characters.first else { return nil }
                return .ctrl(character)
            }
            switch event.keyCode {
            case 53: return .escape
            case 36, 76: return .returnKey(shift: flags.contains(.shift))
            case 48 where flags.contains(.shift): return .shiftTab
            case 125: return .down
            default:
                guard let characters = event.charactersIgnoringModifiers,
                      characters.count == 1, let character = characters.first else { return nil }
                return .character(character)
            }
        }
    }
}

/// Internal test seam; production owns every key path below unchanged.
final class ComposerNSTextView: NSTextView {
    weak var coordinator: ComposerTextView.Coordinator?

    override func keyDown(with event: NSEvent) {
        guard let coordinator else { return super.keyDown(with: event) }
        // Marked text belongs to the input method. Do not let any chord or Esc state change.
        if hasMarkedText() { return super.keyDown(with: event) }
        guard let key = coordinator.key(for: event) else {
            // A non-composing second key still cancels the open chord before AppKit sees it.
            if coordinator.parent.composer.chordActive {
                _ = coordinator.parent.composer.handle(
                    .character("\u{0}"), composing: false, at: .now
                )
            }
            return super.keyDown(with: event)
        }
        let effect = coordinator.parent.composer.handle(key, composing: false, at: .now)
        switch effect {
        case .passThrough, .newline:
            super.keyDown(with: event)
        default:
            coordinator.parent.onEffect(effect)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let coordinator, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        if hasMarkedText() {
            return super.performKeyEquivalent(with: event)
        }
        // Mapped keys reach keyDown with the chord intact; only that path reduces them.
        if coordinator.parent.composer.chordActive, coordinator.key(for: event) == nil {
            _ = coordinator.parent.composer.handle(
                .character("\u{0}"), composing: false, at: .now
            )
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        guard let coordinator else { return super.paste(sender) }
        let urls = (NSPasteboard.general.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
        guard !urls.isEmpty else { return super.paste(sender) }
        coordinator.parent.onAttach(urls.map(ConversationComposerAttachment.promptFile(for:)))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? super.draggingUpdated(sender) : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        coordinator?.parent.onAttach(urls.map(ConversationComposerAttachment.promptFile(for:)))
        return true
    }

    private func fileURLs(_ sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
    }
}
#endif
