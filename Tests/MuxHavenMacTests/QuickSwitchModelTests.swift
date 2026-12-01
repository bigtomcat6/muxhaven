#if os(macOS)
import AppKit
import Foundation
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor struct QuickSwitchModelTests {
    private func model(_ values: [TerminalSession] = [], store: PreferencesStore? = nil) -> (AppModel, QuickSwitchTestHost) {
        _ = NSApplication.shared
        let host = QuickSwitchTestHost(values)
        let model = AppModel(host: host, isDemo: true, preferencesStore: store)
        model.apply(values)
        return (model, host)
    }

    @Test(arguments: [false, true])
    func aggregateAttentionIsDisplayedAcrossTheNeedsYouAndWorkingFilters(complete: Bool) throws {
        let bridge = UUID()
        var value = TerminalSession(title: "Pending OpenCode", workingDirectory: "/synthetic/attention", harness: .opencode,
            activity: HarnessActivity(harness: .opencode, capabilities: [.started, .succeeded],
                status: TerminalStatus(agent: .working, monitoring: .live, since: Date(timeIntervalSince1970: 100))), process: .running)
        value.openCodeAttention = OpenCodeAttentionState(bridgeID: bridge, scopeGeneration: 1,
            complete: complete, navigationAvailable: complete,
            targets: [.init(key: .init(bridgeID: bridge, kind: .permission, requestID: "pending-b", sessionID: .init("ses-b")),
                rootSessionID: .init("ses-b"), firstObservedAt: Date(timeIntervalSince1970: 101), admissionOrder: 1)])
        let (model, _) = model([value])
        #expect(model.openQuickSwitch())
        model.quickSwitch?.filter = .needsYou
        let row = try #require(model.quickSwitchRows.first { $0.sessionID == value.id })
        #expect(row.subtitle.contains(complete ? Strings.waitingForYou : Strings.openCodeWaitingUnconfirmed))
        #expect(!row.subtitle.contains(Strings.working))
        // Working membership still uses observed execution, independently of pending requests.
        model.quickSwitch?.filter = .working
        #expect(model.quickSwitchRows.map(\.sessionID) == [value.id])
        value.activity?.status.agent = .completed
        model.apply([value])
        #expect(model.quickSwitchRows.isEmpty)
        model.quickSwitch?.filter = .needsYou
        let completed = try #require(model.quickSwitchRows.first { $0.sessionID == value.id })
        #expect(completed.subtitle.contains(complete ? Strings.waitingForYou : Strings.openCodeWaitingUnconfirmed))
    }

    @Test func sidebarSelectionRecordsKeyboardNavigation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = PreferencesStore(directory: directory)
        let first = TerminalSession(title: "First", workingDirectory: "/synthetic/sidebar", harness: .shell, recordID: SessionRecordID())
        let second = TerminalSession(title: "Second", workingDirectory: "/synthetic/sidebar", harness: .shell, recordID: SessionRecordID())
        let (model, host) = model([first, second], store: preferences)
        model.open(first.id)
        // This is the binding consumed by every sidebar List, including keyboard/AX selection.
        let selection = SidebarView(model: model).selection
        selection.wrappedValue = .session(second.id)
        let expected = [second.recordID!.rawValue, first.recordID!.rawValue]
        #expect(model.route == .session(second.id))
        #expect(model.preferences.recentSessionRecords == expected)
        #expect(preferences.load().recentSessionRecords == expected)
        selection.wrappedValue = .home
        selection.wrappedValue = .settings
        selection.wrappedValue = .session(TerminalSessionID())
        #expect(model.route == .settings)
        #expect(model.preferences.recentSessionRecords == expected)
        #expect(await host.inputCalls == 0)
    }

    @Test func searchDoesNotMarkRead() async throws {
        let session = TerminalSession(title: "Search me", workingDirectory: "/synthetic/search", harness: .shell,
            activity: HarnessActivity(harness: .shell, capabilities: [.started, .succeeded],
                status: TerminalStatus(agent: .completed, monitoring: .live, since: Date(timeIntervalSince1970: 100), attentionSequence: 3)),
            process: .running)
        let (model, host) = model([session])
        let before = model.store.entries[session.id]?.read
        #expect(model.openQuickSwitch())
        model.quickSwitch?.query = "Search"
        #expect(model.quickSwitchRows.contains { $0.sessionID == session.id })
        #expect(model.route == .home)
        #expect(model.store.entries[session.id]?.read == before)
        #expect(model.preferences.recentSessionRecords.isEmpty)
        #expect(await host.inputCalls == 0)
        model.windowIsKey = true
        #expect(model.commitQuickSwitchSelection(session.id))
        #expect(model.route == .session(session.id))
        #expect(model.store.entries[session.id]?.read.unreadSince == nil)
        #expect(model.store.entries[session.id]?.read.readAttentionSequence == 3)
        #expect(await host.inputCalls == 0)
    }

    @Test func disappearedResultDoesNotNavigate() {
        let session = TerminalSession(title: "Removed", workingDirectory: "/synthetic/removed", harness: .shell)
        let (model, _) = model([session])
        #expect(model.openQuickSwitch())
        model.apply([])
        #expect(!model.commitQuickSwitchSelection(session.id))
        #expect(model.route == .home)
        #expect(model.quickSwitch?.resultsChanged == true)
    }

    @Test func staleGenerationAndRecordCannotNavigate() async throws {
        let session = TerminalSession(title: "Old", workingDirectory: "/synthetic/old", harness: .shell, recordID: SessionRecordID())
        let (model, _) = model([session])
        #expect(model.openQuickSwitch())
        let old = try #require(model.quickSwitch?.id)
        model.cancelQuickSwitch(); await model.finishQuickSwitchDismissal()
        #expect(model.openQuickSwitch())
        #expect(!model.commitQuickSwitchSelection(session.id, generation: old))
        #expect(!model.commitQuickSwitchSelection(session.id, recordID: UUID()))
        #expect(model.route == .home)
    }

    @Test func recoveredRecordKeepsRecency() {
        let record = SessionRecordID()
        let first = TerminalSession(title: "First", workingDirectory: "/synthetic/first", harness: .shell, recordID: record)
        let (model, _) = model([first])
        model.open(first.id)
        let next = TerminalSession(title: "Next", workingDirectory: "/synthetic/first", harness: .shell, recordID: record)
        model.apply([next])
        #expect(model.preferences.recentSessionRecords == [record.rawValue])
        #expect(model.openQuickSwitch())
        #expect(model.quickSwitchRows.first?.sessionID == next.id)
    }

    @Test func cancelledPanelDoesNotChangeControl() async {
        let session = TerminalSession(title: "Read only", workingDirectory: "/synthetic/read-only", harness: .shell)
        let (model, host) = model([session])
        model.readOnlySessions.insert(session.id)
        let before = model.readOnlySessions
        #expect(model.openQuickSwitch())
        model.cancelQuickSwitch(); await model.finishQuickSwitchDismissal()
        #expect(model.route == .home && model.readOnlySessions == before)
        #expect(await host.inputCalls == 0)
        #expect(await host.controlCalls == 0)
    }

    @Test func loadMoreUsesExistingPagination() async {
        let (model, host) = model()
        model.moreHistory = true
        #expect(model.openQuickSwitch())
        await model.loadMoreQuickSwitchHistory()
        #expect(await host.pageCalls == 1)
        #expect(model.sessions.count == 1 && !model.moreHistory)
        #expect(model.quickSwitchRows.contains { $0.sessionID == model.sessions.first?.id })
    }

    @Test func filtersRequireObservedWorkingAndActionsShareTheBound() {
        let unobserved = TerminalSession(title: "Working", workingDirectory: "/synthetic/codex", harness: .codexCLI, process: .running)
        let working = TerminalSession(title: "Observed", workingDirectory: "/synthetic/observed", harness: .shell,
            activity: HarnessActivity(harness: .shell, capabilities: [.started], status: TerminalStatus(agent: .working, monitoring: .live)), process: .running)
        let (model, _) = model([unobserved, working])
        #expect(model.openQuickSwitch())
        model.quickSwitch?.filter = .working
        #expect(model.quickSwitchRows.map(\.sessionID) == [working.id])
        model.quickSwitch?.filter = .all
        #expect(model.quickSwitchRows.contains { $0.id == .action(.settings) })
        model.apply((0..<100).map { TerminalSession(title: "Loaded \($0)", workingDirectory: "/synthetic/loaded", harness: .shell) })
        #expect(model.quickSwitchRows.count == 50)
    }

    @Test func failedRecencySaveKeepsNavigationAndWarns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-switch-save-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let unsafe = root.appendingPathComponent("not-a-directory")
        try Data().write(to: unsafe)
        let session = TerminalSession(title: "Navigate", workingDirectory: "/synthetic/navigation", harness: .shell)
        let (model, _) = model([session], store: PreferencesStore(directory: unsafe))
        model.open(session.id)
        #expect(model.route == .session(session.id))
        #expect(model.preferences.recentSessionRecords == [session.id.rawValue])
        #expect(model.quickSwitchPersistenceWarning != nil)
    }

    @Test func retryingUsesObservedRetryCapability() {
        let session = TerminalSession(title: "Retry", workingDirectory: "/synthetic/retry", harness: .shell,
            activity: HarnessActivity(harness: .shell, capabilities: [.retry],
                status: TerminalStatus(agent: .retrying, monitoring: .live)), process: .running)
        let (model, _) = model([session])
        #expect(model.openQuickSwitch())
        model.quickSwitch?.filter = .working
        #expect(model.quickSwitchRows.map(\.sessionID) == [session.id])
    }

    @Test func projectionSearchesCommittedNamesWorkspaceBranchAndHarness() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-switch-repository-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("ref: refs/heads/feature/雪\n".utf8).write(to: root.appendingPathComponent(".git/HEAD"))
        let (model, _) = model()
        let workspace = Workspace(name: "TeamSpace")
        model.updatePreferences { $0.workspaces = [workspace] }
        let session = TerminalSession(title: "Original", workingDirectory: root.path, harness: .opencode,
            process: .running, metadata: SessionMetadata(group: .workspace(workspace.id), customName: "Café 项目"))
        model.apply([session])
        #expect(model.openQuickSwitch())
        model.quickSwitch?.query = "cafe TeamSpace feature/雪 OpenCode"
        #expect(model.quickSwitchRows.map(\.sessionID) == [session.id])
        #expect(model.quickSwitchRows.first?.accessibilityLabel.contains("TeamSpace") == true)
        #expect(model.quickSwitchRows.first?.accessibilityLabel.contains("feature/雪") == true)
    }
}

actor QuickSwitchTestHost: TerminalHost {
    var values: [TerminalSession]
    var inputCalls = 0, controlCalls = 0, pageCalls = 0, createCalls = 0, recoverCalls = 0
    var disconnected = false
    var updates: AsyncStream<[TerminalSession]>.Continuation?
    private let worktreeRevision: Int?
    init(_ values: [TerminalSession] = [], worktreeRevision: Int? = nil) { self.values = values; self.worktreeRevision = worktreeRevision }
    func runtimeInfo() -> HostRuntimeInfo? { HostRuntimeInfo(buildIdentity: nil, worktreeRevision: worktreeRevision) }
    func create(_ spec: TerminalLaunchSpec) -> TerminalSession {
        createCalls += 1
        let value = TerminalSession(title: "New shell", workingDirectory: spec.workingDirectory, harness: .shell, process: .running)
        values.append(value); return value
    }
    func sessions() -> [TerminalSession] { values }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) { inputCalls += 1 }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func takeControl(_ id: TerminalSessionID) { controlCalls += 1 }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> {
        let (stream, continuation) = AsyncStream<[TerminalSession]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = continuation; continuation.yield(values)
        return stream
    }
    func replace(_ snapshot: [TerminalSession]) { values = snapshot; updates?.yield(snapshot) }
    func setDisconnected(_ value: Bool) { disconnected = value }
    func availabilityProblem() -> String? { disconnected ? "Synthetic reconnect" : nil }
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID,
                 target: OpenCodeResumeContext?, newConversation: Bool) throws -> TerminalSession {
        recoverCalls += 1; throw TerminalHostError.notRunning
    }
    func loadMoreHistory() { pageCalls += 1; values.append(TerminalSession(title: "Earlier", workingDirectory: "/synthetic/earlier", harness: .shell)) }
    func moreHistoryAvailable() -> Bool { pageCalls == 0 }
}
#endif
