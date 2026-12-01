#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import SwiftUI
import Testing
@testable import MuxHavenMac

/// Small reference box so the native view's effect callback can be inspected after keyDown.
private final class ComposerEffectRecorder {
    var values: [ConversationComposerModel.Effect] = []
}

/// Task 15 FINALreview1 regressions against the frozen UI candidate. These tests deliberately
/// target the production decision seams and native adapter that currently exist, so they fail
/// on behaviour rather than missing test-only APIs.
@MainActor
@Suite(.serialized)
struct ConversationComposerRegressionTests {
    private let session = HarnessSessionID("ses_root")
    private let otherSession = HarnessSessionID("ses_other")
    private let start = ContinuousClock.now

    init() { _ = NSApplication.shared }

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

    private func owner(
        terminal: TerminalSessionID,
        attachment: UUID = UUID(),
        session: HarnessSessionID? = HarnessSessionID("ses_root"),
        draftKey: String = "ses_root"
    ) -> ConversationComposerOwner {
        ConversationComposerOwner(
            terminalID: terminal, attachmentID: attachment,
            sessionID: session, selectionGeneration: 7, draftKey: draftKey
        )
    }

    private func promptFile(_ name: String) -> OpenCodePromptFile {
        OpenCodePromptFile(
            uri: "file:///synthetic/\(name)", name: name,
            description: nil, mention: nil
        )
    }

    // MARK: - 1. Consumed text is never an ordinary draft

    @Test func keyboardOpenedCommandPaletteDoesNotConsumeOrdinaryDraft() {
        let invocation = ConversationComposerInvocation.palette(
            .keyboard, capturedText: "hello"
        )
        #expect(ConversationComposerTextConsumption.consumedText(
            invocation: invocation, currentText: "hello"
        ) == nil)
    }

    @Test func metadataOpenedCommandPaletteDoesNotConsumeOrdinaryDraft() {
        let invocation = ConversationComposerInvocation.palette(
            .metadata, capturedText: "hello"
        )
        #expect(ConversationComposerTextConsumption.consumedText(
            invocation: invocation, currentText: "hello"
        ) == nil)
    }

    @Test func slashOpenedCommandPaletteConsumesOnlyItsExactToken() {
        let invocation = ConversationComposerInvocation.palette(
            .slashCommand, capturedText: "/models"
        )
        #expect(ConversationComposerTextConsumption.consumedText(
            invocation: invocation, currentText: "/models"
        ) == "/models")
        #expect(ConversationComposerTextConsumption.consumedText(
            invocation: invocation, currentText: "/models edited"
        ) == nil)
        #expect(ConversationComposerTextConsumption.consumedText(
            invocation: invocation, currentText: "ordinary draft"
        ) == nil)
    }

    @Test func productionPaletteBridgeKeepsKeyboardAndSlashOriginsDistinct() throws {
        let keyboard = ConversationComposerPaletteCommand.invocation(
            mode: .commands, origin: .keyboard, text: "hello"
        )
        let slash = ConversationComposerPaletteCommand.invocation(
            mode: .commands, origin: .slashCommand, text: "/models"
        )
        #expect(keyboard == ConversationComposerInvocation.palette(
            .keyboard, capturedText: "hello"
        ))
        #expect(slash == ConversationComposerInvocation.palette(
            .slashCommand, capturedText: "/models"
        ))
        #expect(ConversationComposerPaletteCommand.invocation(
            mode: .models, origin: .keyboard, text: "hello"
        ) == nil)
        let requiredKeyboard = try #require(keyboard)
        #expect(ConversationComposerTextConsumption.consumedText(
            invocation: requiredKeyboard, currentText: "hello"
        ) == nil)
    }

    @Test func keyboardCompactChordDoesNotConsumeOrdinaryDraftAfterAcknowledgement() {
        #expect(ConversationComposerTextConsumption.clearText(
            invocation: .keyboardChord,
            currentText: "hello",
            expectedText: "hello",
            acknowledged: true,
            ownerStillCurrent: true
        ) == nil)
        #expect(ConversationComposerTextConsumption.clearText(
            invocation: .keyboardChord,
            currentText: "hello plus late edit",
            expectedText: "hello",
            acknowledged: true,
            ownerStillCurrent: true
        ) == nil)
        #expect(ConversationComposerTextConsumption.clearText(
            invocation: .keyboardChord,
            currentText: "hello",
            expectedText: "hello",
            acknowledged: true,
            ownerStillCurrent: false
        ) == nil)
    }

    @Test func slashCompactConsumesOnlyExactTextAndPreservesLateEditsAndOwner() {
        #expect(ConversationComposerTextConsumption.clearText(
            invocation: .slashCommand(text: "/compact"),
            currentText: "/compact",
            expectedText: "/compact",
            acknowledged: true,
            ownerStillCurrent: true
        ) == "/compact")
        #expect(ConversationComposerTextConsumption.clearText(
            invocation: .slashCommand(text: "/compact"),
            currentText: "/compact plus late edit",
            expectedText: "/compact",
            acknowledged: true,
            ownerStillCurrent: true
        ) == nil)
        #expect(ConversationComposerTextConsumption.clearText(
            invocation: .slashCommand(text: "/compact"),
            currentText: "/compact",
            expectedText: "/compact",
            acknowledged: true,
            ownerStillCurrent: false
        ) == nil)
        #expect(ConversationComposerTextConsumption.clearText(
            invocation: .slashCommand(text: "/compact"),
            currentText: "/compact",
            expectedText: "/compact",
            acknowledged: false,
            ownerStillCurrent: true
        ) == nil)
    }

    @Test func productionCompactAcknowledgementDoesNotAuthorizeOrdinaryDraftClear() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let conversation = try await attachedConversation(
            host: host, terminal: terminal, state: state()
        )
        let owner = try #require(conversation.composerOwner)
        conversation.drafts[owner.draftKey] = "hello"

        let acknowledged = await conversation.performComposer(.compact, owner: owner)
        #expect(acknowledged)
        let consumed = ConversationComposerTextConsumption.clearText(
            invocation: .keyboardChord,
            currentText: conversation.draft,
            expectedText: "hello",
            acknowledged: acknowledged,
            ownerStillCurrent: conversation.composerOwner == owner
        )
        #expect(consumed == nil)
        #expect(conversation.draft == "hello")
        await conversation.detach()
    }

    @Test func productionSlashCompactAcknowledgementConsumesExactCommandOnly() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let conversation = try await attachedConversation(
            host: host, terminal: terminal, state: state()
        )
        let owner = try #require(conversation.composerOwner)
        conversation.drafts[owner.draftKey] = "/compact"

        let acknowledged = await conversation.performComposer(.compact, owner: owner)
        #expect(acknowledged)
        let consumed = ConversationComposerTextConsumption.clearText(
            invocation: .slashCommand(text: "/compact"),
            currentText: conversation.draft,
            expectedText: "/compact",
            acknowledged: acknowledged,
            ownerStillCurrent: conversation.composerOwner == owner
        )
        #expect(consumed == "/compact")
        conversation.clearCurrentDraft()
        #expect(conversation.draft.isEmpty)
        await conversation.detach()
    }

    // MARK: - 2. Attachment handoff captures owner, revision and exact files

    @Test func completedSendDoesNotClearSameFileReattachedForAnotherOwner() {
        let composer = ConversationComposerModel()
        let file = promptFile("notes.txt")
        let ownerA = owner(terminal: TerminalSessionID(), session: session)
        let ownerB = owner(terminal: TerminalSessionID(), session: otherSession)

        #expect(composer.addAttachment(file))
        let submission = composer.attachmentSubmission(owner: ownerA)
        composer.clearAttachments()
        #expect(composer.addAttachment(file))

        #expect(!composer.finishSend(submission, currentOwner: ownerB))
        #expect(composer.attachments == [file])
    }

    @Test func completedSendDoesNotClearRemovedAndReaddedSameFile() {
        let composer = ConversationComposerModel()
        let file = promptFile("notes.txt")
        let owner = owner(terminal: TerminalSessionID(), session: session)

        #expect(composer.addAttachment(file))
        let submission = composer.attachmentSubmission(owner: owner)
        composer.removeAttachment(at: 0)
        #expect(composer.addAttachment(file))

        #expect(!composer.finishSend(submission, currentOwner: owner))
        #expect(composer.attachments == [file])
    }

    @Test func completedSendDoesNotClearWhenOwnerChangedWithSameFiles() {
        let composer = ConversationComposerModel()
        let file = promptFile("notes.txt")
        let ownerA = owner(terminal: TerminalSessionID(), session: session)
        let ownerB = owner(terminal: TerminalSessionID(), session: otherSession)

        #expect(composer.addAttachment(file))
        let submission = composer.attachmentSubmission(owner: ownerA)

        #expect(!composer.finishSend(submission, currentOwner: ownerB))
        #expect(composer.attachments == [file])
    }

    @Test func completedSendPreservesNewerAttachmentIntent() {
        let composer = ConversationComposerModel()
        let first = promptFile("first.txt")
        let second = promptFile("second.txt")
        let owner = owner(terminal: TerminalSessionID(), session: session)

        #expect(composer.addAttachment(first))
        let submission = composer.attachmentSubmission(owner: owner)
        #expect(composer.addAttachment(second))

        #expect(!composer.finishSend(submission, currentOwner: owner))
        #expect(composer.attachments == [first, second])
    }

    @Test func completedSendClearsOnlyTheExactUnchangedSubmission() {
        let composer = ConversationComposerModel()
        let file = promptFile("notes.txt")
        let owner = owner(terminal: TerminalSessionID(), session: session)

        #expect(composer.addAttachment(file))
        let submission = composer.attachmentSubmission(owner: owner)

        #expect(composer.finishSend(submission, currentOwner: owner))
        #expect(composer.attachments.isEmpty)
    }

    // MARK: - 3. File selection replaces the active token and carries a prompt file

    @Test func fileSelectionReplacesActiveMentionInsteadOfAppendingIt() {
        let location = OpenCodeLocationContext(
            owner: .home, directory: "/synthetic/project"
        )
        let path = "Sources/雪.txt"
        let replacement = ConversationComposerMention.replacement(
            in: "please @sou", path: path, location: location
        )
        let expectedURL = URL(fileURLWithPath: "/synthetic/project", isDirectory: true)
            .appendingPathComponent(path)

        #expect(replacement.text == "please @Sources/雪.txt ")
        #expect(replacement.file.uri == expectedURL.absoluteString)
        #expect(replacement.file.name == "雪.txt")
        #expect(replacement.file.description == nil)
        #expect(replacement.file.mention == nil)
    }

    @Test func fileSelectionPreservesNonASCIIPrefixAndUTF16Text() {
        let location = OpenCodeLocationContext(
            owner: .home, directory: "/synthetic/project"
        )
        let replacement = ConversationComposerMention.replacement(
            in: "📎 @so", path: "Sources/雪.txt", location: location
        )
        #expect(replacement.text == "📎 @Sources/雪.txt ")
    }

    @Test func productionFileSelectionAddsResolvedPromptFile() {
        let composer = ConversationComposerModel()
        let conversation = ConversationModel(
            host: ConversationTestHost(), terminalID: TerminalSessionID()
        )
        conversation.drafts[""] = "please @sou"
        let replacement = ConversationComposerMention.replacement(
            in: "please @sou", path: "Sources/雪.txt",
            location: OpenCodeLocationContext(owner: .home, directory: "/synthetic/project")
        )

        ConversationComposerFileSelection.apply(
            replacement, conversation: conversation, composer: composer
        )

        #expect(conversation.draft == "please @Sources/雪.txt ")
        #expect(composer.attachments == [replacement.file])
    }

    @Test func productionFileSelectionSendsResolvedPromptFilePayload() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let location = OpenCodeLocationContext(owner: .home, directory: "/synthetic/project")
        let conversation = try await attachedConversation(
            host: host, terminal: terminal, state: state(location: location)
        )
        let owner = try #require(conversation.composerOwner)
        let composer = ConversationComposerModel()
        conversation.drafts[owner.draftKey] = "please @sou"
        let replacement = ConversationComposerMention.replacement(
            in: "please @sou", path: "Sources/雪.txt", location: location
        )

        ConversationComposerFileSelection.apply(
            replacement, conversation: conversation, composer: composer
        )
        let sent = await conversation.sendComposer(
            text: conversation.draft, files: composer.attachments,
            draftKey: owner.draftKey, expectedDraft: conversation.draft, owner: owner
        )
        #expect(sent)

        let actions = await host.conversationActions
        #expect(actions.count == 1)
        guard let action = actions.first?.action else {
            Issue.record("Expected send action"); return
        }
        guard case .send(let text, let files, _) = action else {
            Issue.record("Expected send action"); return
        }
        #expect(text == "please @Sources/雪.txt ")
        #expect(files == [replacement.file])
        #expect(files.first?.mention == nil)
        await conversation.detach()
    }

    // MARK: - 4. File lookup context changes invalidate displayed stale results

    @Test func locationChangeInvalidatesDisplayedFileResults() {
        let first = OpenCodeLocationContext(owner: .home, directory: "/synthetic/one")
        let second = OpenCodeLocationContext(owner: .home, directory: "/synthetic/two")
        var search = ConversationFileSearchState()
        let token = search.begin(location: first)
        let firstAccepted = search.finish(
            token: token, location: first, results: ["Sources/a.swift"]
        )
        #expect(firstAccepted)
        #expect(search.results == ["Sources/a.swift"])

        search.invalidateLocation(second)
        #expect(search.results.isEmpty)
        #expect(!search.canSelect("Sources/a.swift", location: second))
    }

    @Test func staleFileResponseFromOldLocationIsRejected() {
        let first = OpenCodeLocationContext(owner: .home, directory: "/synthetic/one")
        let second = OpenCodeLocationContext(owner: .home, directory: "/synthetic/two")
        var search = ConversationFileSearchState()
        let token = search.begin(location: first)

        let staleAccepted = search.finish(
            token: token, location: second, results: ["stale"]
        )
        #expect(!staleAccepted)
        #expect(search.results.isEmpty)
    }

    @Test func lateOldResponseCannotReplaceNewLocationResults() {
        let first = OpenCodeLocationContext(owner: .home, directory: "/synthetic/one")
        let second = OpenCodeLocationContext(owner: .home, directory: "/synthetic/two")
        var search = ConversationFileSearchState()
        let oldToken = search.begin(location: first)
        let newToken = search.begin(location: second)

        let newAccepted = search.finish(
            token: newToken, location: second, results: ["Sources/new.swift"]
        )
        let oldAccepted = search.finish(
            token: oldToken, location: first, results: ["Sources/old.swift"]
        )
        #expect(newAccepted)
        #expect(!oldAccepted)
        #expect(search.results == ["Sources/new.swift"])
    }

    @Test func locationChangeKeepsOrdinaryDraftAndExplicitAttachments() {
        let composer = ConversationComposerModel()
        let file = promptFile("explicit.png")
        #expect(composer.addAttachment(file))
        let conversation = ConversationModel(
            host: ConversationTestHost(), terminalID: TerminalSessionID()
        )
        conversation.drafts[""] = "keep this draft"

        var search = ConversationFileSearchState()
        _ = search.begin(location: OpenCodeLocationContext(
            owner: .home, directory: "/synthetic/one"
        ))
        search.invalidateLocation(OpenCodeLocationContext(
            owner: .home, directory: "/synthetic/two"
        ))

        #expect(conversation.draft == "keep this draft")
        #expect(composer.attachments == [file])
    }

    @Test func productionSnapshotLocationChangeRejectsInFlightFileSearch() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let first = OpenCodeLocationContext(owner: .home, directory: "/synthetic/one")
        let second = OpenCodeLocationContext(owner: .home, directory: "/synthetic/two")
        let conversation = try await attachedConversation(
            host: host, terminal: terminal, state: state(location: first)
        )
        let owner = try #require(conversation.composerOwner)
        await host.setFileSearchResults(["Sources/stale.swift"])
        await host.setHoldFileSearch()

        let search = Task { await conversation.composerFiles(query: "stale", owner: owner) }
        await host.waitForFileSearchStart()
        await host.yield(
            .snapshot(sequence: 2, state(location: second)), to: terminal
        )
        try await waitUntil { conversation.state?.location == second }
        await host.releaseFileSearch()

        #expect(await search.value.isEmpty)
        #expect(await host.fileSearchCalls.count == 1)
        await conversation.detach()
    }

    // MARK: - 5. Native adapter cancels chords before pass-through

    private struct NativeComposer {
        let window: NSWindow
        let scroll: NSScrollView
        let view: ComposerNSTextView
        let coordinator: ComposerTextView.Coordinator
        let effects: () -> [ConversationComposerModel.Effect]
    }

    private func nativeComposer(
        _ composer: ConversationComposerModel
    ) throws -> NativeComposer {
        let effects = ComposerEffectRecorder()
        let parent = ComposerTextView(
            text: .constant(""),
            composer: composer,
            onTextChanged: { _ in },
            onEffect: { effect in
                if effect != .none { effects.values.append(effect) }
            },
            onAttach: { _ in }
        )
        let coordinator = parent.makeCoordinator()
        let view = ComposerNSTextView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 80)
        )
        view.coordinator = coordinator
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
        scroll.documentView = view
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 80),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        _ = window.makeFirstResponder(view)
        return NativeComposer(
            window: window, scroll: scroll, view: view,
            coordinator: coordinator, effects: { effects.values }
        )
    }

    private func keyEvent(
        _ window: NSWindow,
        characters: String,
        ignoringModifiers: String,
        flags: NSEvent.ModifierFlags = NSEvent.ModifierFlags(),
        keyCode: UInt16
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: ignoringModifiers,
            isARepeat: false, keyCode: keyCode
        ))
    }

    private func ctrlEvent(
        _ character: Character, keyCode: UInt16, window: NSWindow
    ) throws -> NSEvent {
        let control: String
        switch character {
        case "x": control = "\u{18}"
        case "y": control = "\u{19}"
        case "c": control = "\u{03}"
        case "m": control = "\r"
        default: control = String(character)
        }
        return try keyEvent(
            window, characters: control,
            ignoringModifiers: String(character), flags: .control, keyCode: keyCode
        )
    }

    private func dispatch(_ event: NSEvent, to native: NativeComposer) {
        if !native.view.performKeyEquivalent(with: event) {
            native.view.keyDown(with: event)
        }
    }

    @Test(arguments: ["y", "m", "c"], [false, true])
    func nativeDispatchPreservesPlainAndHeldControlChord(
        _ character: String, heldControl: Bool
    ) throws {
        let (keyCode, effect): (UInt16, ConversationComposerModel.Effect) = switch character {
        case "y": (16, .copyLast)
        case "m": (46, .openModels)
        default: (8, .compact)
        }
        let composer = ConversationComposerModel()
        let native = try nativeComposer(composer)
        defer { native.window.close() }
        #expect(native.window.firstResponder === native.view)
        native.view.string = "keep this draft"
        let selection = NSRange(location: 5, length: 4)
        native.view.setSelectedRange(selection)

        dispatch(try ctrlEvent("x", keyCode: 7, window: native.window), to: native)
        #expect(composer.chordActive)
        let event: NSEvent
        if heldControl {
            event = try ctrlEvent(Character(character), keyCode: keyCode, window: native.window)
        } else {
            event = try keyEvent(
                native.window, characters: character,
                ignoringModifiers: character, keyCode: keyCode
            )
        }
        let handled = native.view.performKeyEquivalent(with: event)
        if !handled {
            #expect(composer.chordActive)
            #expect(native.effects().isEmpty)
            native.view.keyDown(with: event)
        }

        #expect(native.effects() == [effect])
        #expect(!composer.chordActive)
        #expect(native.view.string == "keep this draft")
        #expect(native.view.selectedRange() == selection)
    }

    @Test func nativeDispatchUnmappedOptionArrowCancelsBeforePassThrough() throws {
        let composer = ConversationComposerModel()
        let native = try nativeComposer(composer)
        defer { native.window.close() }
        dispatch(try ctrlEvent("x", keyCode: 7, window: native.window), to: native)
        #expect(composer.chordActive)

        let event = try keyEvent(
            native.window, characters: "\u{F702}", ignoringModifiers: "\u{F702}",
            flags: .option, keyCode: 123
        )
        let handled = native.view.performKeyEquivalent(with: event)
        #expect(!composer.chordActive)
        if !handled { native.view.keyDown(with: event) }
        #expect(!composer.chordActive)
        dispatch(try ctrlEvent("c", keyCode: 8, window: native.window), to: native)
        #expect(native.effects().isEmpty)
    }

    @Test func nativeUnfocusedPreflightLeavesChordAndInterruptArmUntouched() throws {
        for optionArrow in [false, true] {
            let composer = ConversationComposerModel()
            composer.sync(state: state(bottom: .init(running: true)))
            let native = try nativeComposer(composer)
            defer { native.window.close() }
            dispatch(try keyEvent(
                native.window, characters: "\u{1b}", ignoringModifiers: "\u{1b}", keyCode: 53
            ), to: native)
            dispatch(try ctrlEvent("x", keyCode: 7, window: native.window), to: native)
            #expect(composer.chordActive)
            #expect(composer.interruptArmed)
            let effects = native.effects()
            let other = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
            native.scroll.addSubview(other)
            #expect(native.window.makeFirstResponder(other))
            #expect(native.window.firstResponder === other)

            let event: NSEvent
            if optionArrow {
                event = try keyEvent(
                    native.window, characters: "\u{F702}", ignoringModifiers: "\u{F702}",
                    flags: .option, keyCode: 123
                )
            } else {
                event = try ctrlEvent("y", keyCode: 16, window: native.window)
            }
            _ = native.view.performKeyEquivalent(with: event)

            #expect(composer.chordActive)
            #expect(composer.interruptArmed)
            #expect(native.effects() == effects)
        }
    }

    @Test func nativeDispatchMarkedTextLeavesChordAndInterruptArmUntouched() throws {
        let events: [(String, String, NSEvent.ModifierFlags, UInt16)] = [
            ("\u{F702}", "\u{F702}", .option, 123),
            ("y", "y", NSEvent.ModifierFlags(), 16),
            ("\u{19}", "y", .control, 16),
            ("\u{1b}", "\u{1b}", NSEvent.ModifierFlags(), 53),
            ("\r", "\r", NSEvent.ModifierFlags(), 36)
        ]
        for (characters, ignoring, flags, keyCode) in events {
            let composer = ConversationComposerModel()
            composer.sync(state: state(bottom: .init(running: true)))
            let native = try nativeComposer(composer)
            defer { native.window.close() }
            dispatch(try keyEvent(
                native.window, characters: "\u{1b}", ignoringModifiers: "\u{1b}", keyCode: 53
            ), to: native)
            dispatch(try ctrlEvent("x", keyCode: 7, window: native.window), to: native)
            #expect(composer.chordActive)
            #expect(composer.interruptArmed)
            let effects = native.effects()
            native.view.setMarkedText(
                "に", selectedRange: NSRange(location: 1, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            #expect(native.view.hasMarkedText())

            dispatch(try keyEvent(
                native.window, characters: characters,
                ignoringModifiers: ignoring, flags: flags, keyCode: keyCode
            ), to: native)

            #expect(composer.chordActive)
            #expect(composer.interruptArmed)
            #expect(native.effects() == effects)
        }
    }

    @Test func nativeDispatchCtrlYOutsideChordRemainsNormalEditing() throws {
        let composer = ConversationComposerModel()
        let native = try nativeComposer(composer)
        defer { native.window.close() }
        dispatch(try ctrlEvent("y", keyCode: 16, window: native.window), to: native)
        #expect(native.effects().isEmpty)
        #expect(!composer.chordActive)
    }

    @Test func nativeDispatchEscapeClosesMenuThenArmsThenInterrupts() throws {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        composer.menuOpen = true
        let native = try nativeComposer(composer)
        defer { native.window.close() }
        let escape = try keyEvent(
            native.window, characters: "\u{1b}", ignoringModifiers: "\u{1b}", keyCode: 53
        )

        dispatch(escape, to: native)
        #expect(native.effects() == [.closeMenu])
        #expect(!composer.menuOpen)
        #expect(!composer.interruptArmed)
        dispatch(escape, to: native)
        #expect(native.effects() == [.closeMenu, .armInterrupt])
        #expect(composer.interruptArmed)
        dispatch(escape, to: native)
        #expect(native.effects() == [.closeMenu, .armInterrupt, .interrupt])
        #expect(!composer.interruptArmed)
    }

    @Test func nativeUnmappedOptionArrowCancelsChordBeforePassThrough() throws {
        let composer = ConversationComposerModel()
        let native = try nativeComposer(composer)
        defer { native.window.close() }

        native.view.keyDown(with: try ctrlEvent("x", keyCode: 7, window: native.window))
        #expect(composer.chordActive)
        native.view.keyDown(with: try keyEvent(
            native.window, characters: "\u{F702}", ignoringModifiers: "\u{F702}",
            flags: .option, keyCode: 123
        ))
        #expect(!composer.chordActive)
        #expect(native.effects().isEmpty)

        native.view.keyDown(with: try ctrlEvent("c", keyCode: 8, window: native.window))
        #expect(!native.effects().contains(.compact))
    }

    @Test func nativePerformKeyEquivalentCancelsChordBeforeMenuPassThrough() throws {
        let composer = ConversationComposerModel()
        let native = try nativeComposer(composer)
        defer { native.window.close() }

        native.view.keyDown(with: try ctrlEvent("x", keyCode: 7, window: native.window))
        #expect(composer.chordActive)
        let menuEvent = try keyEvent(
            native.window, characters: "s", ignoringModifiers: "s",
            flags: .command, keyCode: 1
        )
        _ = native.view.performKeyEquivalent(with: menuEvent)
        #expect(!composer.chordActive)

        native.view.keyDown(with: try ctrlEvent("c", keyCode: 8, window: native.window))
        #expect(!native.effects().contains(.compact))
    }

    @Test func nativeMarkedTextLeavesChordAndInterruptArmUntouched() throws {
        let events: [(String, String, NSEvent.ModifierFlags, UInt16)] = [
            ("\u{F702}", "\u{F702}", .option, 123),
            ("\u{19}", "y", .control, 16),
            ("\u{1b}", "\u{1b}", NSEvent.ModifierFlags(), 53),
            ("\r", "\r", NSEvent.ModifierFlags(), 36)
        ]
        for (characters, ignoring, flags, keyCode) in events {
            let composer = ConversationComposerModel()
            composer.sync(state: state(bottom: .init(running: true)))
            #expect(composer.handle(.escape, composing: false, at: start) == .armInterrupt)
            #expect(composer.handle(.ctrl("x"), composing: false, at: start) == .none)
            let native = try nativeComposer(composer)
            defer { native.window.close() }

            native.view.setMarkedText(
                "に", selectedRange: NSRange(location: 1, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            #expect(native.view.hasMarkedText())
            let armedEffects = native.effects()

            native.view.keyDown(with: try keyEvent(
                native.window, characters: characters,
                ignoringModifiers: ignoring, flags: flags, keyCode: keyCode
            ))

            #expect(composer.chordActive)
            #expect(composer.interruptArmed)
            #expect(native.effects() == armedEffects)
        }
    }

    @Test func nativePlainAndHeldControlSecondKeysProduceOneEffect() throws {
        let expectations: [(String, String, NSEvent.ModifierFlags, UInt16, ConversationComposerModel.Effect)] = [
            ("y", "y", NSEvent.ModifierFlags(), 16, .copyLast),
            ("y", "y", .control, 16, .copyLast),
            ("m", "m", NSEvent.ModifierFlags(), 46, .openModels),
            ("m", "m", .control, 46, .openModels),
            ("c", "c", NSEvent.ModifierFlags(), 8, .compact),
            ("c", "c", .control, 8, .compact)
        ]
        for (characters, ignoring, flags, keyCode, effect) in expectations {
            let composer = ConversationComposerModel()
            let native = try nativeComposer(composer)
            defer { native.window.close() }
            native.view.keyDown(with: try ctrlEvent("x", keyCode: 7, window: native.window))
            native.view.keyDown(with: try keyEvent(
                native.window, characters: characters,
                ignoringModifiers: ignoring, flags: flags, keyCode: keyCode
            ))
            #expect(native.effects() == [effect])
            #expect(!composer.chordActive)
        }
    }

    @Test func nativeCtrlYOutsideChordRemainsNormalEditing() throws {
        let composer = ConversationComposerModel()
        let native = try nativeComposer(composer)
        defer { native.window.close() }
        native.view.keyDown(with: try ctrlEvent("y", keyCode: 16, window: native.window))
        #expect(native.effects().isEmpty)
        #expect(!composer.chordActive)
    }

    @Test func nativeEscapeClosesMenuThenArmsThenInterruptsWithinFiveSeconds() throws {
        let composer = ConversationComposerModel()
        composer.sync(state: state(bottom: .init(running: true)))
        composer.menuOpen = true
        let native = try nativeComposer(composer)
        defer { native.window.close() }

        native.view.keyDown(with: try keyEvent(
            native.window, characters: "\u{1b}", ignoringModifiers: "\u{1b}", keyCode: 53
        ))
        #expect(native.effects() == [.closeMenu])
        #expect(!composer.menuOpen)
        #expect(!composer.interruptArmed)

        native.view.keyDown(with: try keyEvent(
            native.window, characters: "\u{1b}", ignoringModifiers: "\u{1b}", keyCode: 53
        ))
        #expect(native.effects() == [.closeMenu, .armInterrupt])
        #expect(composer.interruptArmed)

        native.view.keyDown(with: try keyEvent(
            native.window, characters: "\u{1b}", ignoringModifiers: "\u{1b}", keyCode: 53
        ))
        #expect(native.effects() == [.closeMenu, .armInterrupt, .interrupt])
        #expect(!composer.interruptArmed)
    }
}
#endif
