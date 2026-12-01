#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

/// Task 15 composer contract: local key/IME reduction, typed form and permission drafts,
/// command/file palettes, native attachment construction, and exact send ownership.
@MainActor
struct ConversationComposerTests {
    private let session = HarnessSessionID("ses_root")
    private let otherSession = HarnessSessionID("ses_other")
    private let start = ContinuousClock.now

    private func state(
        session: HarnessSessionID? = HarnessSessionID("ses_root"),
        parent: HarnessSessionID? = nil,
        bottom: OpenCodeBottomState = OpenCodeBottomState(),
        location: OpenCodeLocationContext? = OpenCodeLocationContext(
            owner: .home, directory: "/synthetic/project"
        ),
        options: OpenCodeConversationOptions = OpenCodeConversationOptions()
    ) -> OpenCodeConversationState {
        OpenCodeConversationState(
            sessionID: session, location: location, bottom: bottom,
            parent: parent, options: options, selectionGeneration: 7
        )
    }

    private func waitUntil(
        _ timeout: Duration = .seconds(2), _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            await Task.yield()
        }
    }

    // MARK: - Key and IME reducer

    @Test func returnSendsAndShiftReturnNewline() {
        let composer = ConversationComposerModel()
        composer.updateText("hello")
        #expect(composer.handle(.returnKey(shift: false), composing: false, at: start) == .send)
        #expect(composer.handle(.returnKey(shift: true), composing: false, at: start) == .newline)
    }

    @Test func returnOnEmptySteersWhenQueued() {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(queued: [.init(id: "q", text: "next")])))
        #expect(composer.isEmpty)
        #expect(composer.handle(.returnKey(shift: false), composing: false, at: start) == .steerNext)

        composer.sync(state: state())
        #expect(composer.handle(.returnKey(shift: false), composing: false, at: start) == .none)
    }

    @Test func escapeArmsThenInterruptsWithinFiveSeconds() {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        #expect(composer.handle(.escape, composing: false, at: start) == .armInterrupt)
        #expect(composer.interruptArmed)
        #expect(composer.handle(
            .escape, composing: false, at: start.advanced(by: .milliseconds(4_900))
        ) == .interrupt)
        #expect(!composer.interruptArmed)
    }

    @Test func armExpiresAfterFiveSeconds() {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        #expect(composer.handle(.escape, composing: false, at: start) == .armInterrupt)
        #expect(composer.handle(
            .escape, composing: false, at: start.advanced(by: .milliseconds(5_100))
        ) == .armInterrupt)
        #expect(composer.interruptArmed)
        #expect(composer.handle(
            .escape, composing: false, at: start.advanced(by: .milliseconds(6_000))
        ) == .interrupt)
    }

    @Test func escapeClosesMenuFirst() {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        composer.menuOpen = true
        #expect(composer.handle(.escape, composing: false, at: start) == .closeMenu)
        #expect(!composer.menuOpen)
        #expect(!composer.interruptArmed)
        #expect(composer.handle(.escape, composing: false, at: start) == .armInterrupt)
        #expect(composer.handle(
            .escape, composing: false, at: start.advanced(by: .seconds(1))
        ) == .interrupt)
    }

    @Test func chordCopyModelsCompact() {
        let expectations: [(Character, ConversationComposerModel.Effect)] = [
            ("y", .copyLast), ("m", .openModels), ("c", .compact)
        ]
        for (key, effect) in expectations {
            let composer = ConversationComposerModel()
            #expect(composer.handle(.ctrl("x"), composing: false, at: start) == .none)
            #expect(composer.chordActive)
            #expect(composer.handle(.character(key), composing: false, at: start) == effect)
            #expect(!composer.chordActive)
        }
    }

    @Test func ctrlShortcutsMap() {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        #expect(composer.handle(.ctrl("b"), composing: false, at: start) == .background)
        #expect(composer.handle(.ctrl("p"), composing: false, at: start) == .openPalette)
        #expect(composer.handle(.ctrl("t"), composing: false, at: start) == .nextVariant)
        #expect(composer.handle(.shiftTab, composing: false, at: start) == .nextAgent)

        composer.sync(state: state())
        #expect(composer.handle(.ctrl("b"), composing: false, at: start) == .none)
    }

    @Test func chordOtherKeyCancelsAndPassesThrough() {
        let composer = ConversationComposerModel()
        #expect(composer.handle(.ctrl("x"), composing: false, at: start) == .none)
        #expect(composer.handle(.character("z"), composing: false, at: start) == .passThrough)
        #expect(!composer.chordActive)
        #expect(composer.handle(.character("y"), composing: false, at: start) == .passThrough)
    }

    @Test func composingReturnDoesNotSend() {
        let composer = ConversationComposerModel()
        composer.updateText("hello")
        #expect(composer.handle(.returnKey(shift: false), composing: true, at: start) == .passThrough)
        #expect(composer.handle(.returnKey(shift: true), composing: true, at: start) == .passThrough)
    }

    @Test func composingEscapeDoesNotArm() {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        #expect(composer.handle(.escape, composing: true, at: start) == .passThrough)
        #expect(!composer.interruptArmed)
    }

    @Test func composingDoesNotCompleteChord() {
        let composer = ConversationComposerModel()
        #expect(composer.handle(.ctrl("x"), composing: false, at: start) == .none)
        #expect(composer.handle(.character("y"), composing: true, at: start) == .passThrough)
        #expect(composer.chordActive)
        #expect(composer.handle(.character("y"), composing: false, at: start) == .copyLast)
    }

    @Test func ctrlYIsNotTextYankInsideChord() {
        let composer = ConversationComposerModel()
        #expect(composer.handle(.ctrl("y"), composing: false, at: start) == .passThrough)
        #expect(composer.handle(.ctrl("x"), composing: false, at: start) == .none)
        #expect(composer.handle(.ctrl("y"), composing: false, at: start) == .copyLast)
    }

    @Test func downOnNonEmptyPassesThrough() {
        let composer = ConversationComposerModel()
        composer.updateText("hello")
        #expect(composer.handle(.down, composing: false, at: start) == .passThrough)
        composer.updateText("")
        #expect(composer.handle(.down, composing: false, at: start) == .openSubagents)
    }

    @Test func chordAcceptsPlainAndHeldControlSecondKeys() {
        let expectations: [(Character, ConversationComposerModel.Effect)] = [
            ("y", .copyLast), ("m", .openModels), ("c", .compact)
        ]
        for (key, effect) in expectations {
            for second in [
                ConversationComposerModel.Key.character(key),
                ConversationComposerModel.Key.ctrl(key)
            ] {
                let composer = ConversationComposerModel()
                #expect(composer.handle(.ctrl("x"), composing: false, at: start) == .none)
                #expect(composer.handle(second, composing: false, at: start) == effect)
            }
        }
    }

    @Test func ctrlYOutsideChordRemainsNormalTextEditing() {
        let composer = ConversationComposerModel()
        composer.updateText("hello")
        #expect(composer.handle(.ctrl("y"), composing: false, at: start) == .passThrough)
        #expect(!composer.chordActive)
    }

    @Test func composingDoesNotChangeExistingChordOrInterruptArm() {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        #expect(composer.handle(.escape, composing: false, at: start) == .armInterrupt)
        #expect(composer.handle(.ctrl("x"), composing: false, at: start) == .none)
        let armedBefore = composer.interruptArmed
        let chordBefore = composer.chordActive

        for key in [
            ConversationComposerModel.Key.returnKey(shift: false),
            .escape,
            .ctrl("y"),
            .character("y"),
            .ctrl("x"),
            .down,
            .shiftTab
        ] {
            #expect(composer.handle(key, composing: true, at: start) == .passThrough)
        }
        #expect(composer.interruptArmed == armedBefore)
        #expect(composer.chordActive == chordBefore)
    }

    // MARK: - Typed form and permission drafts

    private func optionsForm() -> OpenCodePendingForm {
        OpenCodePendingForm(
            id: "form_1",
            owner: .session(session),
            title: "Synthetic form",
            presentation: .supported([
                .init(
                    key: "agent", title: "Agent", type: .string,
                    options: [
                        .init(value: "build", label: "Build"),
                        .init(value: "plan", label: "Plan")
                    ],
                    required: true, defaultValue: .text("build")
                ),
                .init(
                    key: "enabled", title: "Enabled", type: .boolean,
                    required: true, defaultValue: .bool(true)
                ),
                .init(
                    key: "tags", title: "Tags", type: .multiselect,
                    options: [
                        .init(value: "a", label: "Alpha"),
                        .init(value: "b", label: "Beta")
                    ],
                    required: true, defaultValue: .choices(["b"])
                ),
                .init(key: "note", title: "Note", type: .string, required: true)
            ])
        )
    }

    @Test func formOptionsSendValuesNotLabelsAndDefaultsStayTyped() {
        let form = optionsForm()
        var draft = ConversationFormDraft(form: form)
        #expect(draft.values() == nil)
        #expect(draft.missingRequired == ["note"])
        draft.setText("Synthetic note", for: "note")
        #expect(draft.values() == [
            "agent": .text("build"),
            "enabled": .bool(true),
            "tags": .choices(["b"]),
            "note": .text("Synthetic note")
        ])
        #expect(draft.values()?.values.contains(where: {
            if case .text("Build") = $0 { return true }
            return false
        }) == false)

        draft.setText("Build", for: "agent")
        #expect(draft.values() == nil)
    }

    @Test func unsupportedFormOffersTUIAndPreservesDraftAndRequest() {
        let conversation = ConversationModel(host: ConversationTestHost(), terminalID: TerminalSessionID())
        conversation.drafts[""] = "keep me"
        let form = OpenCodePendingForm(
            id: "form_numeric", owner: .session(session), title: "Numeric",
            presentation: .unsupported(reason: "Numeric fields are not supported.")
        )
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(form: form)))
        #expect(composer.pendingForm?.id == "form_numeric")
        #expect(composer.canSubmitForm == false)
        #expect(conversation.draft == "keep me")
    }

    @Test func globalFormIsLabeledAndCannotSubmitAsSelectedSession() {
        let form = OpenCodePendingForm(
            id: "form_global", owner: .global, title: "Global request",
            presentation: .supported([.init(key: "note", type: .string)])
        )
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(form: form)))
        #expect(composer.pendingForm?.id == "form_global")
        #expect(composer.formOwnerIsGlobal)
        #expect(composer.canSubmitForm == false)
    }

    @Test func permissionReplacesComposerAndKeepsDraft() {
        let conversation = ConversationModel(host: ConversationTestHost(), terminalID: TerminalSessionID())
        conversation.drafts[""] = "keep me"
        let permission = OpenCodePendingPermission(
            id: "perm_1", sessionID: session, title: "Run", body: "Synthetic body",
            allowAlways: true
        )
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(permission: permission)))
        #expect(composer.pendingPermission?.id == "perm_1")
        #expect(composer.pendingForm == nil)
        #expect(conversation.draft == "keep me")

        composer.sync(state: state(bottom: .init(permission: OpenCodePendingPermission(
            id: "perm_2", sessionID: otherSession, title: "Other", body: "", allowAlways: false
        ))))
        #expect(composer.pendingPermission == nil)
    }

    @Test func childSessionHasNoComposerAndEscapeReturnsToParent() {
        let child = state(parent: session)
        #expect(ConversationBottomPresentation.showsComposer(child) == false)
        #expect(ConversationBottomPresentation.showsReturnRow(child))
        #expect(ConversationBottomPresentation.escapeTargetsParent(child))
        #expect(ConversationBottomPresentation.showsComposer(state()))
    }

    @Test func childSessionFormReplacesReturnRow() {
        let form = OpenCodePendingForm(
            id: "form_child", owner: .session(session), title: "Child form",
            presentation: .supported([.init(key: "note", type: .string)])
        )
        let child = state(parent: otherSession, bottom: .init(form: form))
        #expect(ConversationBottomPresentation.showsComposer(child) == false)
        #expect(ConversationBottomPresentation.visibleForm(child)?.id == "form_child")
        #expect(ConversationBottomPresentation.showsReturnRow(child) == false)
    }

    @Test func formForAnotherOwningSessionIsNotReassignedToVisibleSession() {
        let form = OpenCodePendingForm(
            id: "form_other", owner: .session(otherSession), title: "Other",
            presentation: .supported([.init(key: "note", type: .string)])
        )
        #expect(ConversationBottomPresentation.visibleForm(state(bottom: .init(form: form))) == nil)
    }

    // MARK: - Footer formatting

    @Test func footerShowsAgentsHintWithoutUsage() {
        #expect(ConversationBottomText.statusSummary(
            subagents: 0, shells: 0, contextTokens: nil, contextPercent: nil, cost: nil
        ) == nil)
        #expect(ConversationBottomText.usageHint(
            contextTokens: nil, contextPercent: nil, cost: nil
        ) == Strings.openCodeAgentsHint)
    }

    @Test func footerFormatsUsage() {
        let text = ConversationBottomText.statusSummary(
            subagents: 1, shells: 0, contextTokens: 199_400, contextPercent: 19, cost: 0.12
        )
        #expect(text == "↓ 1 subagent · 199.4K (19%) · $0.12")
        #expect(ConversationBottomText.tokenText(199_400, percent: 19) == "199.4K (19%)")
        #expect(ConversationBottomText.costText(0.12) == "$0.12")
    }

    @Test func queuedLineUsesCountAndNextPromptText() {
        #expect(ConversationBottomText.queuedLine(
            queued: [.init(id: "1", text: "first"), .init(id: "2", text: "second")]
        ) == "2 queued · first")
        #expect(ConversationBottomText.queuedLine(queued: []) == nil)
    }

    // MARK: - Palette, slash commands and fencing

    @Test func slashCopyDoesNotSend() {
        #expect(ConversationComposerSubmission.make("/copy") == .local(.copyLast))
        #expect(ConversationComposerSubmission.make("/compact") == .local(.compact))
        #expect(ConversationComposerSubmission.make("/review now") == .runCommand(
            name: "review", arguments: "now"
        ))
        #expect(ConversationComposerSubmission.make("ordinary text") == .send("ordinary text"))
        #expect(ConversationComposerSubmission.make("   ") == .empty)
    }

    @Test func unresolvedLocationDisablesOptionsAndFileSearch() {
        let options = OpenCodeConversationOptions(
            agents: [.init(name: "build")],
            models: [.init(providerID: "p", providerName: "Provider", id: "m", name: "Model", variants: [])],
            commands: [.init(name: "review")]
        )
        let unresolved = state(location: nil, options: options)
        #expect(ConversationCommandPaletteModel.canUseOptions(unresolved) == false)
        #expect(ConversationCommandPaletteModel.items(
            mode: .agents, query: "", state: unresolved, files: []
        ).isEmpty)
        #expect(ConversationCommandPaletteModel.items(
            mode: .models, query: "", state: unresolved, files: []
        ).isEmpty)
        #expect(ConversationCommandPaletteModel.items(
            mode: .files, query: "", state: unresolved, files: ["a"]
        ).isEmpty)

        let resolved = state(options: options)
        #expect(ConversationCommandPaletteModel.canUseOptions(resolved))
        #expect(ConversationCommandPaletteModel.items(
            mode: .agents, query: "", state: resolved, files: []
        ).count == 1)
    }

    @Test func paletteListsFixedAndServerCommands() {
        let state = state(options: .init(commands: [
            .init(name: "review", description: "Review changes"),
            .init(name: "deploy", description: nil)
        ]))
        let items = ConversationCommandPaletteModel.items(
            mode: .commands, query: "", state: state, files: []
        )
        #expect(items.contains { $0.action == .copyLast })
        #expect(items.contains { $0.action == .runCommand(name: "review") })
        #expect(items.contains { $0.action == .runCommand(name: "deploy") })

        let filtered = ConversationCommandPaletteModel.items(
            mode: .commands, query: "rev", state: state, files: []
        )
        #expect(filtered.map(\.action) == [.runCommand(name: "review")])
    }

    @Test func paletteTriggerFindsSlashAndMentionQueries() {
        #expect(ConversationPaletteTrigger.detect(text: "/rev") == .init(mode: .commands, query: "rev"))
        #expect(ConversationPaletteTrigger.detect(text: "please @sou") == .init(mode: .files, query: "sou"))
        #expect(ConversationPaletteTrigger.detect(text: "ordinary") == nil)
        #expect(ConversationPaletteTrigger.detect(text: "completed @file ") == nil)
    }

    // MARK: - Native attachments

    @Test func nativeAttachmentsHaveNilMentionAndKeepURINameDescription() throws {
        let url = try #require(URL(string: "file:///synthetic/notes.txt?start=2&end=4"))
        let file = ConversationComposerAttachment.promptFile(for: url)
        #expect(file.uri == url.absoluteString)
        #expect(file.name == "notes.txt")
        #expect(file.description == nil)
        #expect(file.mention == nil)

        let described = ConversationComposerAttachment.promptFile(
            uri: "file:///synthetic/image.png", name: "image.png",
            description: "Synthetic image"
        )
        #expect(described.uri == "file:///synthetic/image.png")
        #expect(described.name == "image.png")
        #expect(described.description == "Synthetic image")
        #expect(described.mention == nil)
    }

    // MARK: - Owner-fenced Host handoff

    private func attachedConversation(
        host: ConversationTestHost,
        terminal: TerminalSessionID,
        state: OpenCodeConversationState
    ) async throws -> ConversationModel {
        let conversation = ConversationModel(host: host, terminalID: terminal)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state), to: terminal)
        try await waitUntil { conversation.state != nil }
        return conversation
    }

    @Test func composerSendClearsOnlyExactConfirmedDraft() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let conversation = try await attachedConversation(
            host: host, terminal: terminal, state: state()
        )
        let owner = try #require(conversation.composerOwner)
        conversation.drafts[owner.draftKey] = "hello"
        let files = [OpenCodePromptFile(
            uri: "file:///synthetic/notes.txt", name: "notes.txt", description: nil, mention: nil
        )]

        let sent = await conversation.sendComposer(
            text: "hello", files: files, draftKey: owner.draftKey,
            expectedDraft: "hello", owner: owner
        )
        #expect(sent)
        #expect(conversation.draft.isEmpty)
        let actions = await host.conversationActions
        #expect(actions.count == 1)
        guard let action = actions.first?.action,
              case .send(let text, let sentFiles, _) = action else {
            Issue.record("Expected send action"); return
        }
        #expect(text == "hello")
        #expect(sentFiles == files)

        conversation.drafts[owner.draftKey] = "newer edit"
        let stale = await conversation.sendComposer(
            text: "old", files: [], draftKey: owner.draftKey,
            expectedDraft: "old", owner: owner
        )
        #expect(!stale)
        #expect(conversation.draft == "newer edit")
        #expect(await host.conversationActions.count == 1)
        await conversation.detach()
    }

    @Test func composerSendStaleOwnerDoesNotReachHost() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let conversation = try await attachedConversation(
            host: host, terminal: terminal, state: state()
        )
        let owner = try #require(conversation.composerOwner)
        conversation.drafts[owner.draftKey] = "hello"
        let stale = ConversationComposerOwner(
            terminalID: owner.terminalID, attachmentID: UUID(),
            sessionID: owner.sessionID, selectionGeneration: owner.selectionGeneration,
            draftKey: owner.draftKey
        )
        let sent = await conversation.sendComposer(
            text: "hello", files: [], draftKey: owner.draftKey,
            expectedDraft: "hello", owner: stale
        )
        #expect(!sent)
        #expect(conversation.draft == "hello")
        #expect(await host.conversationActions.isEmpty)
        await conversation.detach()
    }

    @Test func formAndPermissionRepliesRequireCurrentOwnerAndSupport() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let form = optionsForm()
        let permission = OpenCodePendingPermission(
            id: "perm_1", sessionID: session, title: "Run", body: "", allowAlways: true
        )
        let conversation = try await attachedConversation(
            host: host, terminal: terminal,
            state: state(bottom: .init(permission: permission, form: form))
        )
        let owner = try #require(conversation.composerOwner)

        let values: [String: OpenCodeFormValue] = [
            "agent": .text("build"), "enabled": .bool(true),
            "tags": .choices(["b"]), "note": .text("Synthetic note")
        ]
        #expect(await conversation.replyForm(form, values: values, owner: owner))
        #expect(await conversation.replyPermission(
            permission, decision: .reject, message: "Synthetic reason", owner: owner
        ))
        let actions = await host.conversationActions.map(\.action)
        #expect(actions.contains(.replyForm(id: "form_1", values: values)))
        #expect(actions.contains(.replyPermission(
            id: "perm_1", decision: .reject, message: "Synthetic reason"
        )))

        let unsupported = OpenCodePendingForm(
            id: "form_numeric", owner: .session(session), title: "Numeric",
            presentation: .unsupported(reason: "Numeric")
        )
        #expect(await conversation.replyForm(unsupported, values: [:], owner: owner) == false)
        let global = OpenCodePendingForm(
            id: "form_global", owner: .global, title: "Global",
            presentation: .supported([.init(key: "note", type: .string)])
        )
        #expect(await conversation.replyForm(global, values: [:], owner: owner) == false)
        let other = OpenCodePendingPermission(
            id: "perm_other", sessionID: otherSession, title: "Other", body: "", allowAlways: true
        )
        #expect(await conversation.replyPermission(
            other, decision: .once, message: nil, owner: owner
        ) == false)
        #expect(await host.conversationActions.count == 2)
        await conversation.detach()
    }

    @Test func composerFileSearchRequiresCurrentOwnerAndResolvedLocation() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let conversation = try await attachedConversation(
            host: host, terminal: terminal, state: state(location: nil)
        )
        let owner = try #require(conversation.composerOwner)
        #expect(await conversation.composerFiles(query: "a", owner: owner).isEmpty)

        let stale = ConversationComposerOwner(
            terminalID: owner.terminalID, attachmentID: UUID(),
            sessionID: owner.sessionID, selectionGeneration: owner.selectionGeneration,
            draftKey: owner.draftKey
        )
        #expect(await conversation.composerFiles(query: "a", owner: stale).isEmpty)
        await conversation.detach()
    }
}
#endif
