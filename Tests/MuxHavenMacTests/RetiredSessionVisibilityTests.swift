#if os(macOS)
import AppKit
import Foundation
import Observation
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

@MainActor
struct RetiredSessionVisibilityTests {
    private func store() -> (root: URL, preferences: PreferencesStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("retired-session-visibility-" + UUID().uuidString)
        return (root, PreferencesStore(directory: root))
    }

    private func ended(_ title: String, _ record: SessionRecordID,
                       terminal: TerminalSessionID = TerminalSessionID()) -> TerminalSession {
        TerminalSession(id: terminal, title: title, workingDirectory: "/tmp",
                        harness: .shell, process: .exited(code: 0),
                        recordID: record)
    }

    private func projection(_ rows: [TerminalSession], host: UUID,
                            history: Set<UUID>? = nil) -> RetiredSessionProjection {
        RetiredSessionProjection(
            retiredOwners: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, host) }),
            hostsWithHistory: history ?? [host])
    }

    @Test func onlyRetiredOwnedEndedSessionsAreHideableAndHidden() async throws {
        _ = NSApplication.shared
        let retiredRecord = SessionRecordID()
        let activeRecord = SessionRecordID()
        let liveRetiredRecord = SessionRecordID()
        let unknownRetiredRecord = SessionRecordID()
        let rows = [
            ended("retired ended", retiredRecord),
            ended("active ended", activeRecord),
            TerminalSession(title: "retired live", workingDirectory: "/tmp", harness: .shell,
                            process: .running, recordID: liveRetiredRecord),
            TerminalSession(title: "retired unknown", workingDirectory: "/tmp", harness: .shell,
                            process: .unavailable, recordID: unknownRetiredRecord),
        ]
        let hostID = UUID()
        // The projection proves retired ownership; the AppModel still refuses
        // to hide live or unavailable rows even if the Host includes them.
        let retired = RetiredSessionProjection(
            retiredOwners: [
                rows[0].id: hostID,
                rows[2].id: hostID,
                rows[3].id: hostID,
            ],
            hostsWithHistory: [hostID])
        let host = RetiredVisibilityHost(values: rows, projection: retired)
        let fixture = store()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = AppModel(host: host, isDemo: true, preferencesStore: fixture.preferences)
        model.apply(rows, retired: retired)

        #expect(model.visibleSessions.count == 4)
        #expect(model.canClearRetiredSessions)
        await model.hideRetiredEndedSessions()

        #expect(model.visibleSessions.map(\.id) == [rows[1].id, rows[2].id, rows[3].id])
        #expect(!model.visibleSessions.contains { $0.recordID == retiredRecord })
        #expect(!model.canClearRetiredSessions)
        #expect(model.sessions == rows)
        #expect(Set(model.groupedSections().flatMap { $0.sessions + $0.ended })
                == Set(rows.dropFirst().map(\.id)))
        #expect(model.preferences.hiddenRetiredHostIDs == [hostID])
        #expect(fixture.preferences.load().hiddenRetiredHostIDs == [hostID])
    }

    @Test func hiddenRetiredSessionsSurviveRecreationAndRestore() async throws {
        _ = NSApplication.shared
        let record = SessionRecordID()
        let rows = [ended("retired", record)]
        let hostID = UUID()
        let retired = projection(rows, host: hostID)
        let host = RetiredVisibilityHost(values: rows, projection: retired)
        let fixture = store()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let first = AppModel(host: host, isDemo: true, preferencesStore: fixture.preferences)
        first.apply(rows, retired: retired)
        await first.hideRetiredEndedSessions()
        #expect(first.visibleSessions.isEmpty)

        let restored = AppModel(host: host, isDemo: true, preferencesStore: fixture.preferences)
        restored.apply(rows, retired: retired)
        #expect(restored.visibleSessions.isEmpty)
        #expect(restored.store.entries[rows[0].id] == nil)

        restored.restoreHiddenRetiredSessions()
        #expect(restored.visibleSessions.map(\.id) == [rows[0].id])
        #expect(restored.store.entries[rows[0].id] != nil)
        #expect(Set(restored.groupedSections().flatMap { $0.sessions + $0.ended }) == [rows[0].id])
        #expect(fixture.preferences.load().hiddenRetiredHostIDs.isEmpty)
    }

    @Test func hidingSelectedSessionMovesRouteAndKeyboardRowsToVisibleSessions() async throws {
        _ = NSApplication.shared
        let hiddenRecord = SessionRecordID()
        let otherRecord = SessionRecordID()
        let hidden = ended("hidden", hiddenRecord)
        let other = ended("other", otherRecord)
        let hostID = UUID()
        let retired = projection([hidden], host: hostID)
        let host = RetiredVisibilityHost(values: [hidden, other], projection: retired)
        let fixture = store()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = AppModel(host: host, isDemo: true, preferencesStore: fixture.preferences)
        model.apply([hidden, other], retired: retired)
        model.open(hidden.id)
        #expect(model.openQuickSwitch())
        model.quickSwitch?.highlighted = .session(hidden.id, hiddenRecord.rawValue)
        #expect(model.quickSwitchRows.map(\.sessionID).contains(hidden.id))

        await model.hideRetiredEndedSessions()

        #expect(model.route == .home)
        #expect(model.quickSwitchRows.compactMap(\.sessionID) == [other.id])
        #expect(model.quickSwitch?.highlighted == nil)
    }

    @Test func loadMoreNeverPublishesHiddenRetiredRows() async throws {
        _ = NSApplication.shared
        let fixture = store()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let retired = try await RetiredVisibilityCatalogue(root: fixture.root)
        for index in 0..<201 { try retired.save(index) }
        let model = AppModel(host: retired.host, isDemo: false, preferencesStore: fixture.preferences)
        // No stream can repair a bad immediate Load More publication.
        await model.refreshHostRuntimes()
        #expect(model.visibleSessions.count == 200)

        await model.hideRetiredEndedSessions()
        #expect(fixture.preferences.load().hiddenRetiredHostIDs == [retired.hostID])
        #expect(model.visibleSessions.isEmpty)

        await model.loadMoreHistory()
        #expect(model.sessions.count == 201)
        #expect(model.visibleSessions.isEmpty)
        #expect(model.store.entries.isEmpty)
        #expect(!model.canClearRetiredSessions)

        model.restoreHiddenRetiredSessions()
        #expect(model.visibleSessions.count == 201)
        #expect(fixture.preferences.load().hiddenRetiredHostIDs.isEmpty)
    }

    @Test func streamNeverRegistersNewRowsOfHiddenRetiredHost() async throws {
        _ = NSApplication.shared
        let fixture = store()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let retired = try await RetiredVisibilityCatalogue(root: fixture.root)
        try retired.save(0)
        var preferences = fixture.preferences.load()
        preferences.hiddenRetiredHostIDs = [retired.hostID]
        try fixture.preferences.save(preferences)

        let model = AppModel(host: retired.host, isDemo: false, preferencesStore: fixture.preferences)
        await model.start()
        await waitForRows(1, in: model)
        #expect(model.visibleSessions.isEmpty)
        #expect(model.store.entries.isEmpty)

        withObservationTracking {
            _ = model.store.entries
        } onChange: {
            Issue.record("A hidden row changed the presentation store before the stream settled")
        }
        try retired.save(1)
        await retired.host.catalogueChanged()
        await waitForRows(2, in: model)
        #expect(model.visibleSessions.isEmpty)
        #expect(model.store.entries.isEmpty)
        try await model.prepareToQuit(ending: nil)
    }

    private func waitForRows(_ count: Int, in model: AppModel) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while model.sessions.count != count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.sessions.count == count)
    }

    @Test func hiddenRowsAreNotPublishedBeforeAnyRefresh() async throws {
        _ = NSApplication.shared
        let hidden = ended("hidden", SessionRecordID())
        let visible = ended("visible", SessionRecordID())
        let hostID = UUID()
        let retired = projection([hidden], host: hostID)
        let host = RetiredVisibilityHost(values: [hidden, visible], projection: retired)
        let fixture = store()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var preferences = fixture.preferences.load()
        preferences.hiddenRetiredHostIDs = [hostID]
        try fixture.preferences.save(preferences)

        let model = AppModel(host: host, isDemo: true, preferencesStore: fixture.preferences)
        model.apply([hidden, visible], retired: retired)

        #expect(model.sessions.map(\.id) == [hidden.id, visible.id])
        #expect(model.visibleSessions.map(\.id) == [visible.id])
        // Registration, read history and notifications are publication; the
        // hidden row must not reach any of them.
        #expect(model.store.entries[hidden.id] == nil)
        #expect(model.store.entries[visible.id] != nil)
        #expect(Set(model.groupedSections().flatMap { $0.sessions + $0.ended }) == [visible.id])
        #expect(model.sessionsNeedingYou.isEmpty)
    }

    @Test func recoveredAttemptStaysVisibleWhenItsReplacementOwnerRetires() async throws {
        _ = NSApplication.shared
        let record = SessionRecordID()
        let original = ended("retired original", record)
        let firstHost = UUID()
        let first = projection([original], host: firstHost)
        let host = RetiredVisibilityHost(values: [original], projection: first)
        let fixture = store()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = AppModel(host: host, isDemo: true, preferencesStore: fixture.preferences)
        model.apply([original], retired: first)
        await model.hideRetiredEndedSessions()
        #expect(model.visibleSessions.isEmpty)

        // A replacement owner recovers the same record in a new attempt.
        let recovered = ended("recovered", record)
        await host.set(values: [recovered], projection: .empty)
        model.apply([recovered], retired: .empty)
        #expect(model.visibleSessions.map(\.id) == [recovered.id])

        // That replacement owner later retires. The hide belongs to the old
        // Host identity, so it must not hide this attempt.
        let secondHost = UUID()
        let second = projection([recovered], host: secondHost)
        await host.set(values: [recovered], projection: second)
        model.apply([recovered], retired: second)
        #expect(model.visibleSessions.map(\.id) == [recovered.id])
        #expect(model.preferences.hiddenRetiredHostIDs == [firstHost])
    }
}

/// The same read-only facade and managed SQLite layout as production, without a service.
private struct RetiredVisibilityCatalogue {
    let host: MultiplexedTerminalHost
    let hostID: UUID
    private let store: SessionStore
    private let generation = UUID()

    init(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let namespace = HostDeploymentNamespace.development
        let key = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
        let directory = try HostDirectoryStore(directory: root.appendingPathComponent("Directory"))
        let catalogue = try HostServicePaths.managedCatalogueDirectory(namespace: namespace, build: key, base: root)
        store = try SessionStore(directory: catalogue, managed: true, namespace: namespace)
        hostID = store.hostID
        host = MultiplexedTerminalHost(directory: directory, catalogueBase: root) { _ in
            Issue.record("The retired catalogue must not connect to a Host")
            throw TerminalHostError.notRunning
        }
        try await directory.register(HostRuntimeRecord(
            key: key, hostID: hostID, namespace: namespace,
            bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app", phase: .ready))
        let reference = HostReference(hostID: hostID, generation: generation)
        try await directory.beginRetirement(reference, expectedRevision: directory.snapshot().revision)
        let receipt = try await HostRetirementReceipt(host: reference, directoryRevision: directory.snapshot().revision)
        try await directory.recordRetirementReceipt(receipt)
        try await directory.finishRetirement(receipt)
    }

    func save(_ index: Int) throws {
        let record = SessionRecordID()
        let session = TerminalSession(title: "retired \(index)", workingDirectory: "/tmp", harness: .shell,
                                      process: .exited(code: 0), createdAt: Date(timeIntervalSince1970: Double(index)),
                                      recordID: record, metadata: SessionMetadata(group: .directory(path: "/tmp")))
        try store.save(RetainedSession(id: record, generation: generation, terminal: session))
    }
}

/// A catalogue-only Host. It never creates, attaches to, or ends a process; the
/// retired projection is the only mutable capability the tests observe.
private actor RetiredVisibilityHost: TerminalHost, HostRuntimeSummariesProviding {
    private(set) var values: [TerminalSession]
    private(set) var projection: RetiredSessionProjection

    init(values: [TerminalSession], projection: RetiredSessionProjection) {
        self.values = values
        self.projection = projection
    }

    func set(values: [TerminalSession], projection: RetiredSessionProjection) {
        self.values = values
        self.projection = projection
    }

    func sessionCatalogue() -> SessionCatalogue? { SessionCatalogue(sessions: values, retired: projection) }
    func sessionCatalogue(forUpdate _: [TerminalSession]?) -> SessionCatalogue? { sessionCatalogue() }
    func runtimeSummaries() async -> [HostRuntimeSummary] { [] }
    func newWorkProblem() async -> String? { nil }
    func acceptSelectedRuntimeForNewWork() async {}
    func blockNewWorkForHostCandidate(_ reason: String) async {}

    func sessions() async -> [TerminalSession] { values }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.unknownTerminal
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) async {}
}
#endif
