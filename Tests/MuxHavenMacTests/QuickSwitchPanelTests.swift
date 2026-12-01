#if os(macOS)
import AppKit
import SwiftUI
import Foundation
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct QuickSwitchPanelTests {
    private func fixture(_ sessions: [TerminalSession] = [], worktreeRevision: Int? = nil) -> (AppModel, QuickSwitchTestHost) {
        _ = NSApplication.shared
        let host = QuickSwitchTestHost(sessions, worktreeRevision: worktreeRevision)
        let model = AppModel(host: host, isDemo: true,
            healthSleep: { try await Task.sleep(for: .milliseconds(20)) })
        model.apply(sessions)
        return (model, host)
    }
    private func session(_ name: String = "Current", record: SessionRecordID? = nil) -> TerminalSession {
        TerminalSession(title: name, workingDirectory: "/synthetic/quick-switch", harness: .shell, process: .running, recordID: record)
    }
    private func coordinator(_ model: AppModel) throws -> QuickSwitchInputCoordinator {
        let generation = try #require(model.quickSwitch?.id)
        return QuickSwitchInputCoordinator(text: Binding(get: { model.quickSwitch?.query ?? "" },
            set: { model.quickSwitch?.query = $0 }), command: { model.handleQuickSwitchKey($0, generation: generation) })
    }
    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func openingAndTypingNeverReachThePTY() async throws {
        let (model, host) = fixture([session()])
        #expect(model.openQuickSwitch())
        let input = try coordinator(model)
        input.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification,
                                               object: NSTextField(string: "Current")))
        #expect(model.quickSwitch?.query == "Current")
        #expect(model.route == .home)
        #expect(await host.inputCalls == 0)
        #expect(await host.createCalls == 0)
    }

    @Test(arguments: ["return", "escape", "up", "down"])
    func markedTextKeepsCommandsInComposition(_ key: String) throws {
        let (model, _) = fixture([session()]); #expect(model.openQuickSwitch())
        let input = try coordinator(model), editor = NSTextView()
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        let selector = switch key {
        case "return": #selector(NSResponder.insertNewline(_:))
        case "escape": #selector(NSResponder.cancelOperation(_:))
        case "up": #selector(NSResponder.moveUp(_:))
        default: #selector(NSResponder.moveDown(_:))
        }
        #expect(!input.control(NSTextField(), textView: editor, doCommandBy: selector))
        #expect(model.quickSwitch != nil && model.route == .home)
    }

    @Test func unmarkedReturnCommitsTheHighlightedCurrentResult() async throws {
        let value = session(), (model, host) = fixture([value])
        #expect(model.openQuickSwitch())
        #expect(try coordinator(model).control(NSTextField(), textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(model.route == .session(value.id))
        await model.finishQuickSwitchDismissal()
        #expect(await host.inputCalls == 0)
    }

    @Test func escapeCancelsWithFocusOutsideSearchField() throws {
        let (model, _) = fixture([session()]), window = window()
        defer { window.close() }
        #expect(model.openQuickSwitch())
        let panel = try #require(model.quickSwitch)
        let view = NSHostingView(rootView: QuickSwitchPanel(model: model, presentation: panel))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let outside = NSButton(title: "Owned footer focus", target: nil, action: nil)
        view.addSubview(outside)
        #expect(window.makeFirstResponder(outside))
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        _ = window.performKeyEquivalent(with: escape)
        #expect(model.quickSwitch == nil)
        #expect(model.route == .home)
    }

    @Test func panelEscapeShortcutLeavesNativeCompositionOwned() throws {
        let (model, _) = fixture([session()]), window = window()
        defer { window.close() }
        #expect(model.openQuickSwitch())
        let panel = try #require(model.quickSwitch)
        let view = NSHostingView(rootView: QuickSwitchPanel(model: model, presentation: panel))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let field = NSTextField(string: "")
        view.addSubview(field); #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        _ = window.performKeyEquivalent(with: escape)
        #expect(model.quickSwitch?.id == panel.id)
        #expect(editor.hasMarkedText())
    }

    @Test func escapeRestoresPriorRouteAndResponder() async throws {
        let (model, host) = fixture([session()]), window = window()
        defer { window.close() }
        let prior = NSTextView(), other = NSTextView()
        window.contentView?.addSubview(prior); window.contentView?.addSubview(other)
        #expect(window.makeFirstResponder(prior))
        #expect(model.openQuickSwitch())
        model.quickSwitchRestoreFocus = QuickSwitchFocusRestoration.restoration(window: window, responder: prior, model: model)
        #expect(window.makeFirstResponder(other))
        #expect(try coordinator(model).control(NSTextField(), textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        await model.finishQuickSwitchDismissal()
        #expect(model.route == .home && window.firstResponder === prior)
        #expect(await host.inputCalls == 0)
    }

    @Test func fieldEditorRestorationReturnsToItsOwningControl() throws {
        let (model, _) = fixture(), window = window()
        defer { window.close() }
        let field = NSTextField(string: "Native field"), other = NSTextView()
        window.contentView?.addSubview(field); window.contentView?.addSubview(other)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(editor.isFieldEditor)
        let restore = QuickSwitchFocusRestoration.restoration(window: window, responder: editor, model: model)
        #expect(window.makeFirstResponder(other))
        restore()
        #expect(window.firstResponder === field.currentEditor())
        #expect(window.firstResponder !== other)
    }

    @Test func deletedHighlightCannotSelectAnUnrelatedRow() throws {
        let (model, _) = fixture([session("A"), session("B")]); #expect(model.openQuickSwitch())
        let selected = try #require(model.quickSwitch?.highlighted)
        let removed = try #require(model.quickSwitchRows.first { $0.id == selected }?.sessionID)
        model.apply(model.sessions.filter { $0.id != removed })
        model.reconcileQuickSwitchHighlight()
        model.handleQuickSwitchKey(.commit, generation: try #require(model.quickSwitch?.id))
        #expect(model.quickSwitch?.highlighted == nil)
        #expect(model.quickSwitch?.resultsChanged == true && model.route == .home)
    }

    @Test(arguments: ["launch", "recovery"])
    func existingSheetsKeepTheirTargetAndResponder(_ sheet: String) async {
        let (model, host) = fixture([session()]), window = window()
        defer { window.close() }
        let field = NSTextView(); window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        if sheet == "launch" { model.showLaunchPanel() }
        else { model.recoveryTarget = session("Recovery", record: SessionRecordID()) }
        let launch = model.launchPanel?.id, recovery = model.recoveryTarget?.id
        #expect(!model.openQuickSwitch())
        #expect(model.quickSwitch == nil && model.launchPanel?.id == launch && model.recoveryTarget?.id == recovery)
        #expect(window.firstResponder === field)
        #expect(await host.createCalls == 0)
        #expect(await host.recoverCalls == 0)
        #expect(await host.inputCalls == 0)
    }

    @Test(arguments: QuickSwitchAction.allCases)
    func actionsWaitForDismissalAndRunOnlyOnce(_ action: QuickSwitchAction) async throws {
        var value = session()
        value.activity = HarnessActivity(harness: .shell, capabilities: [.inputRequested],
            status: TerminalStatus(agent: .waitingForInput, monitoring: .live))
        let (model, host) = fixture([value], worktreeRevision: action == .newWorktree ? 1 : nil)
        if action == .newWorktree { await model.refreshRuntimeInfo() }
        if action == .showChanges { model.open(value.id) }
        let previousRoute = model.route
        #expect(model.openQuickSwitch())
        #expect(model.commitQuickSwitchAction(action, generation: try #require(model.quickSwitch?.id)))
        #expect(model.quickSwitch == nil && model.launchPanel == nil && model.route == previousRoute && model.repositoryReview == nil)
        #expect(await host.createCalls == 0)
        await model.finishQuickSwitchDismissal()
        let launch = model.launchPanel?.id
        await model.finishQuickSwitchDismissal()
        switch action {
        case .newSession, .newWorktree: #expect(launch != nil && model.launchPanel?.id == launch)
        case .newShell: #expect(await host.createCalls == 1)
        case .settings: #expect(model.route == .settings)
        case .nextNeedsYou: #expect(model.route == .session(value.id))
        case .showChanges: #expect(model.repositoryReview != nil); model.cancelRepositoryReview(); model.finishRepositoryReviewDismissal()
        }
        #expect(await host.inputCalls == 0)
    }

    @Test func committedSelectionIsReadAfterSheetKeyTransition() async {
        var value = session()
        value.activity = HarnessActivity(harness: .shell, capabilities: [.succeeded],
            status: TerminalStatus(agent: .completed, monitoring: .pushOnly, since: Date(timeIntervalSince1970: 100), attentionSequence: 4))
        let (model, _) = fixture([value]); #expect(model.openQuickSwitch())
        #expect(model.commitQuickSwitchSelection(value.id))
        model.windowIsKey = true
        await model.finishQuickSwitchDismissal()
        #expect(model.store.entries[value.id]?.read.unreadSince == nil)
        #expect(model.store.entries[value.id]?.read.readAttentionSequence == 4)
    }

    @Test func cancellationDoesNotReadAttentionArrivingDuringSearch() async {
        var value = session()
        let (model, _) = fixture([value]); model.windowIsKey = true; model.open(value.id)
        #expect(model.openQuickSwitch()); model.windowIsKey = false
        value.activity = HarnessActivity(harness: .shell, capabilities: [.succeeded],
            status: TerminalStatus(agent: .completed, monitoring: .pushOnly, since: Date(timeIntervalSince1970: 200), attentionSequence: 7))
        model.apply([value])
        let read = model.store.entries[value.id]?.read
        model.cancelQuickSwitch(); model.windowIsKey = true
        await model.finishQuickSwitchDismissal()
        #expect(model.store.entries[value.id]?.read == read)
    }

    @Test func oldKeyboardGenerationCannotAffectReopenedPanel() async throws {
        let (model, _) = fixture([session()]); #expect(model.openQuickSwitch())
        let old = try #require(model.quickSwitch?.id)
        model.cancelQuickSwitch(); await model.finishQuickSwitchDismissal(); #expect(model.openQuickSwitch())
        let current = model.quickSwitch?.id
        model.handleQuickSwitchKey(.cancel, generation: old)
        model.handleQuickSwitchKey(.commit, generation: old)
        #expect(model.quickSwitch?.id == current && model.route == .home)
    }

    @Test func accessibilityLabelKeepsObservedStatusAndItsStaleness() throws {
        var value = session()
        value.activity = HarnessActivity(harness: .shell, capabilities: [.succeeded],
            status: TerminalStatus(agent: .completed, monitoring: .pushOnly, isStale: true))
        let (model, _) = fixture([value]); #expect(model.openQuickSwitch())
        let label = try #require(model.quickSwitchRows.first { $0.sessionID == value.id }?.accessibilityLabel)
        #expect(label.contains("quick-switch"))
        #expect(label.contains(Strings.staleStatus(Strings.completed)))
    }

    @Test func aThousandLoadedRecordsStayBoundedAndSearchable() throws {
        let values = (0..<1_000).map { TerminalSession(
            id: TerminalSessionID(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0))!),
            title: "Synthetic \($0)", workingDirectory: "/synthetic/loaded", harness: .shell, process: .running) }
        let (model, _) = fixture(values)
        let start = ContinuousClock.now
        #expect(model.openQuickSwitch())
        #expect(model.quickSwitchRows.count == 50)
        model.quickSwitch?.query = "Synthetic 999"; model.quickSwitchQueryChanged()
        #expect(model.quickSwitchRows.map(\.sessionID) == [values[999].id])
        print("quick-switch-model-proxy: loaded=1000 open-and-query=\(ContinuousClock.now - start); not visible-frame latency")
    }

    @Test func catalogueReconnectKeepsRecencyAndRejectsOldLifetime() async throws {
        let record = SessionRecordID(), original = session("Old", record: record)
        let (model, host) = fixture([original]); model.open(original.id)
        await model.start()
        defer { model.cancelQuickSwitch() }
        #expect(model.openQuickSwitch())
        await host.setDisconnected(true)
        for _ in 0..<100 where model.connectionProblem == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.connectionProblem != nil)
        let replacement = session("Replacement", record: record)
        await host.replace([replacement]); await host.setDisconnected(false)
        for _ in 0..<100 where model.session(replacement.id) == nil || model.connectionProblem != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.session(replacement.id) != nil && model.connectionProblem == nil)
        #expect(model.preferences.recentSessionRecords == [record.rawValue])
        #expect(!model.commitQuickSwitchSelection(original.id))
        #expect(await host.inputCalls == 0)
        try await model.prepareToQuit(ending: nil)
    }

    @Test func changesBlocksOtherSheetsAndRestoresTerminalResponder() async throws {
        let value = session(), (model, host) = fixture([value]), window = window()
        defer { window.close() }
        model.open(value.id)
        let prior = NSTextView(), other = NSTextView()
        window.contentView?.addSubview(prior); window.contentView?.addSubview(other)
        #expect(window.makeFirstResponder(prior)); #expect(model.openRepositoryReview())
        model.repositoryReviewRestoreFocus = QuickSwitchFocusRestoration.restoration(window: window, responder: prior, model: model)
        #expect(!model.openQuickSwitch()); model.showLaunchPanel(); #expect(model.launchPanel == nil)
        #expect(window.makeFirstResponder(other)); model.cancelRepositoryReview()
        #expect(!model.openQuickSwitch())
        model.finishRepositoryReviewDismissal()
        #expect(window.firstResponder === prior && model.route == .session(value.id))
        #expect(await host.inputCalls == 0); #expect(await host.recoverCalls == 0)
    }
    @Test(arguments: ["launch", "recovery"])
    func changesCannotReplaceAnExistingSheet(_ sheet: String) async {
        let value = session(), (model, host) = fixture([value]); model.open(value.id)
        if sheet == "launch" { model.showLaunchPanel() } else { model.recoveryTarget = value }
        let launch = model.launchPanel?.id, recovery = model.recoveryTarget?.id
        #expect(!model.openRepositoryReview())
        #expect(model.launchPanel?.id == launch && model.recoveryTarget?.id == recovery)
        #expect(await host.inputCalls == 0); #expect(await host.recoverCalls == 0)
    }
    @Test func showChangesActionRequiresACurrentSession() throws {
        let value = session(), (model, _) = fixture([value]); #expect(model.openQuickSwitch())
        #expect(!model.quickSwitchRows.contains { $0.id == .action(.showChanges) })
        model.cancelQuickSwitch()
    }

}
#endif
