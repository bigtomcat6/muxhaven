import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor
struct OpenCodeConfigurationModelTests {
    private func fixture() throws -> (URL, PreferencesStore, ConfigurationTestHost, AppModel) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("config-model-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let store = PreferencesStore(directory: root.appendingPathComponent("preferences"))
        let host = ConfigurationTestHost()
        return (root, store, host, AppModel(host: host, isDemo: true, preferencesStore: store))
    }

    @Test func committedListSurvivesNewModelAndReselectionKeepsIdentity() throws {
        let (root, store, host, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("配置 A.jsonc"), b = root.appendingPathComponent("B.json")
        let entry = try model.registerOpenCodeConfiguration(name: "Work", file: a)
        try model.renameOpenCodeConfiguration(id: entry.id, name: "Renamed")
        try model.reselectOpenCodeConfiguration(id: entry.id, file: b)
        var proposed = model.preferences
        proposed.lastOpenCodeConfigurationID = entry.id
        try model.commitOpenCodeConfigurationPreferences(proposed)
        let restored = AppModel(host: host, isDemo: true, preferencesStore: store)
        #expect(restored.preferences.openCodeConfigurations == [OpenCodeConfigurationReference(id: entry.id, name: "Renamed", path: b.path)])
        #expect(restored.preferences.lastOpenCodeConfigurationID == entry.id)
        try restored.removeOpenCodeConfiguration(id: entry.id)
        #expect(store.load().openCodeConfigurations.isEmpty)
        #expect(store.load().lastOpenCodeConfigurationID == nil)
    }

    @Test func failedSaveKeepsPublishedAndCommittedList() throws {
        let (root, store, _, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try model.registerOpenCodeConfiguration(name: "Original", file: root.appendingPathComponent("a.json"))
        let directory = root.appendingPathComponent("preferences")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        #expect(throws: (any Error).self) { try model.renameOpenCodeConfiguration(id: entry.id, name: "Lost") }
        #expect(model.preferences.openCodeConfigurations == [entry])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(store.load().openCodeConfigurations == [entry])
    }

    @Test func removedPanelChoiceCannotSilentlyBecomeDefault() async throws {
        let (root, _, host, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try model.registerOpenCodeConfiguration(name: "Work", file: root.appendingPathComponent("a.json"))
        model.showLaunchPanel()
        try model.removeOpenCodeConfiguration(id: entry.id)
        let error = await model.launch(LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: entry), available: [.opencode])
        #expect(error != nil)
        #expect(model.launchPanel != nil)
        #expect(await host.sessions().isEmpty)
    }

    @Test func launchRecordsSnapshotAndLastSuccessfulChoice() async throws {
        let (root, store, host, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try model.registerOpenCodeConfiguration(name: "Work", file: root.appendingPathComponent("a.json"))
        model.showLaunchPanel()
        let error = await model.launch(LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: entry), available: [.opencode])
        #expect(error == nil)
        #expect(store.load().lastOpenCodeConfigurationID == entry.id)
        let created = try #require(await host.sessions().first)
        #expect(created.openCodeConfiguration == entry)
        try model.removeOpenCodeConfiguration(id: entry.id)
        #expect(created.openCodeConfiguration == entry)
        model.showOpenCodeLaunchPanel(from: created)
        #expect(model.launchPanel?.directory == root.path)
        #expect(model.launchPanel?.openCodeConfiguration == entry)
        #expect(await host.sessions().first?.process.isLive == true)
    }

    @Test func renamedReferenceStillLaunchesFromOriginalSessionSnapshot() async throws {
        let (root, _, host, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try model.registerOpenCodeConfiguration(name: "Original", file: root.appendingPathComponent("a.json"))
        let session = TerminalSession(title: "Existing", workingDirectory: root.path, harness: .shell, process: .running, openCodeConfiguration: original)
        try model.renameOpenCodeConfiguration(id: original.id, name: "Renamed")
        model.showOpenCodeLaunchPanel(from: session)
        let error = await model.launch(LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: original), available: [.opencode])
        #expect(error == nil)
        #expect(await host.sessions().first?.openCodeConfiguration?.name == "Renamed")
        #expect(session.openCodeConfiguration?.name == "Original")
    }

    @Test func removalWhileCreatingDoesNotRememberRemovedID() async throws {
        let (root, store, host, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try model.registerOpenCodeConfiguration(name: "Work", file: root.appendingPathComponent("a.json"))
        await host.enableDelay()
        model.showLaunchPanel()
        let task = Task { await model.launch(LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: entry), available: [.opencode]) }
        await host.waitForCreation()
        try model.removeOpenCodeConfiguration(id: entry.id)
        await host.finishCreation()
        _ = await task.value
        #expect(model.preferences.lastOpenCodeConfigurationID == nil)
        #expect(store.load().lastOpenCodeConfigurationID == nil)
        #expect(await host.sessions().first?.openCodeConfiguration == entry)
    }

    @Test(arguments: [false, true])
    func unsuccessfulConfiguredLaunchKeepsPreviousSelection(cancel: Bool) async throws {
        let (root, store, host, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try model.registerOpenCodeConfiguration(name: "First", file: root.appendingPathComponent("a.json"))
        let second = try model.registerOpenCodeConfiguration(name: "Second", file: root.appendingPathComponent("b.json"))
        var saved = model.preferences; saved.lastOpenCodeConfigurationID = first.id
        try model.commitOpenCodeConfigurationPreferences(saved)
        model.showLaunchPanel()
        if cancel { await host.enableDelay() } else { await host.enableFailure() }
        let task = Task { await model.launch(LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: second), available: [.opencode]) }
        if cancel {
            await host.waitForCreation()
            model.launchPanel = nil
            model.showLaunchPanel()
            let replacement = model.launchPanel?.id
            task.cancel()
            await host.finishCreation()
            _ = await task.value
            #expect(model.launchPanel?.id == replacement)
            #expect(await host.sessions().allSatisfy { !$0.process.isLive })
        } else { #expect(await task.value != nil) }
        #expect(store.load().lastOpenCodeConfigurationID == first.id)
    }

    @Test func defaultLaunchClearsLastSelection() async throws {
        let (root, store, _, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try model.registerOpenCodeConfiguration(name: "Work", file: root.appendingPathComponent("a.json"))
        var saved = model.preferences; saved.lastOpenCodeConfigurationID = entry.id
        try model.commitOpenCodeConfigurationPreferences(saved)
        model.showLaunchPanel()
        _ = await model.launch(LaunchRequest(harness: .opencode, directory: root.path), available: [.opencode])
        #expect(store.load().lastOpenCodeConfigurationID == nil)
    }

    @Test func unresolvedPickerIDPreservesUnavailableChoice() async throws {
        let (root, _, _, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let removed = OpenCodeConfigurationReference(name: "Removed", path: root.appendingPathComponent("a.json").path)
        #expect(model.resolveOpenCodeConfigurationSelection(id: removed.id, current: removed) == removed)
        #expect(model.resolveOpenCodeConfigurationSelection(id: UUID(), current: removed) == removed)
        #expect(model.resolveOpenCodeConfigurationSelection(id: nil, current: removed) == nil)
    }

    @Test func failedLastChoiceSaveDoesNotEndCreatedTerminal() async throws {
        let (root, _, host, model) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try model.registerOpenCodeConfiguration(name: "Work", file: root.appendingPathComponent("a.json"))
        let directory = root.appendingPathComponent("preferences")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        model.showLaunchPanel()
        _ = await model.launch(LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: entry), available: [.opencode])
        #expect(await host.sessions().first?.process.isLive == true)
        #expect(model.preferences.lastOpenCodeConfigurationID == nil)
        #expect(model.launchError != nil)
    }
}

private actor ConfigurationTestHost: TerminalHost {
    private var records: [TerminalSession] = []
    private var delayed = false
    private var fails = false
    private var started = false
    private var onStart: CheckedContinuation<Void, Never>?
    private var resume: CheckedContinuation<Void, Never>?
    func enableDelay() { delayed = true }
    func enableFailure() { fails = true }
    func waitForCreation() async {
        if started { return }
        await withCheckedContinuation { onStart = $0 }
    }
    func finishCreation() { resume?.resume(); resume = nil }
    func runtimeInfo() -> HostRuntimeInfo? {
        HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1)
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        if fails { throw TerminalHostError.launchFailed("Synthetic failure") }
        await waitIfNeeded()
        let session = TerminalSession(title: "Synthetic", workingDirectory: spec.workingDirectory, harness: .shell, process: .running, openCodeConfiguration: spec.openCodeConfiguration)
        records.append(session)
        return session
    }
    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        if fails { throw TerminalHostError.launchFailed("Synthetic failure") }
        await waitIfNeeded()
        let session = TerminalSession(
            title: "Synthetic", workingDirectory: request.workingDirectory,
            harness: .opencode, process: .running,
            openCodeConfiguration: request.configuration, surface: .conversation
        )
        records.append(session)
        return session
    }
    private func waitIfNeeded() async {
        started = true
        if delayed {
            await withCheckedContinuation { continuation in
                resume = continuation
                onStart?.resume(); onStart = nil
            }
        }
    }
    func sessions() -> [TerminalSession] { records }
    func terminate(_ id: TerminalSessionID) { if let i = records.firstIndex(where: { $0.id == id }) { records[i].process = .exited(code: nil) } }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.unknownTerminal }
    func detach(_ attachmentID: UUID) {}
    func setFocus(_ attachmentID: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
}
