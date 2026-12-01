#if os(macOS)
import AppKit
import Foundation
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor struct RetainedWorkbenchTests {
    @Test func catalogueProjectsCommittedOrganizationAndFollowsNewAttempt() {
        _ = NSApplication.shared
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let record = SessionRecordID(), group = GroupKey.directory(path: "/tmp/retained")
        var old = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .interrupted,
                                  recordID: record, metadata: SessionMetadata(group: group, customName: "Keep", pinned: true), retentionReason: .interrupted)
        model.apply([old]); model.open(old.id)
        #expect(model.store.entries[old.id]?.customName == "Keep")
        #expect(model.store.entries[old.id]?.group == group)
        #expect(model.store.entries[old.id]?.pinned == true)
        #expect(model.recoveryCandidates.map(\.id) == [old.id])
        let next = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running,
                                   recordID: record, metadata: old.metadata)
        model.apply([next])
        #expect(model.route == .session(next.id))
        #expect(model.store.entries[old.id] == nil)
        #expect(model.recoveryCandidates.isEmpty)
        old.retentionReason = .naturalExit
        model.apply([old])
        #expect(model.recoveryCandidates.isEmpty)
    }
    @Test func deletingWorkspaceStopsWhenHistoryCannotBeLoaded() async throws {
        _ = NSApplication.shared
        let host = HistoryPagingHost(stuck: true)
        let checkingModel = AppModel(host: host, isDemo: false)
        let workspace = checkingModel.createWorkspace(named: "Keep workspace")
        let deleting = checkingModel.deleteWorkspace(workspace, sendingSessionsTo: nil)
        for _ in 0..<100 {
            let requests = await host.pageRequests
            if checkingModel.launchError != nil || requests > 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await host.pageRequests == 1)
        deleting.cancel(); await deleting.value
        #expect(checkingModel.workspaces.contains { $0.id == workspace })
        #expect(checkingModel.launchError != nil)
    }

    @Test(arguments: [
        WorkspaceDeletionScenario(otherWorkspaceCount: 0, destinationIndex: nil),
        WorkspaceDeletionScenario(otherWorkspaceCount: 1, destinationIndex: nil),
        WorkspaceDeletionScenario(otherWorkspaceCount: 1, destinationIndex: 0),
        WorkspaceDeletionScenario(otherWorkspaceCount: 2, destinationIndex: nil),
        WorkspaceDeletionScenario(otherWorkspaceCount: 2, destinationIndex: 1),
        WorkspaceDeletionScenario(otherWorkspaceCount: 4, destinationIndex: nil),
        WorkspaceDeletionScenario(otherWorkspaceCount: 4, destinationIndex: 3)
    ])
    func deletingWorkspacePreservesSessionsAndRoute(_ scenario: WorkspaceDeletionScenario) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("workspace-deletion-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = root.appendingPathComponent("repository")
        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        let source = Workspace(name: "Source")
        let others = (0..<scenario.otherWorkspaceCount).map { Workspace(name: "Other \($0)") }
        let running = record("Running", directory: repository.path, group: .workspace(source.id),
                             process: .running, created: 100)
        let ended = record("Ended", directory: plain.path, group: .workspace(source.id),
                           process: .exited(code: 0), created: 200, retentionReason: .naturalExit)
        let hidden = record("Hidden", directory: plain.path, group: .workspace(source.id),
                            process: .exited(code: 0), created: 300, retentionReason: .naturalExit)
        let otherRecords = others.enumerated().map { index, workspace in
            record("Other member \(index)", directory: plain.path, group: .workspace(workspace.id),
                   process: .running, created: 400 + Double(index))
        }
        // The first page excludes `hidden`, so deletion must load its history before moving it.
        let host = HistoryPagingHost(records: [running, ended] + otherRecords + [hidden], pageSize: 2)
        let model = AppModel(host: host, isDemo: false)
        let firstOther = others.first
        model.updatePreferences { preferences in
            preferences.workspaces = [source] + others
            preferences.collapsedGroups = [.workspace(source.id)]
            preferences.mutedGroups = [.workspace(source.id)]
            if let firstOther {
                preferences.collapsedGroups.insert(.workspace(firstOther.id))
                preferences.mutedGroups.insert(.workspace(firstOther.id))
            }
        }
        model.apply(await host.sessions())
        model.open(running.id)
        #expect(model.newestDirectory(in: .workspace(source.id)) != nil,
                "retained ended records keep a workspace non-empty")

        let destination = scenario.destinationIndex.map { others[$0].id }
        await model.deleteWorkspace(source.id, sendingSessionsTo: destination).value

        #expect(model.launchError == nil)
        let expected: [TerminalSessionID: GroupKey]
        if let destination {
            expected = [running.id: .workspace(destination), ended.id: .workspace(destination),
                        hidden.id: .workspace(destination)]
        } else {
            expected = [
                running.id: .repository(commonDirectory: repository.appendingPathComponent(".git")
                    .resolvingSymlinksInPath().standardizedFileURL.path),
                ended.id: .directory(path: plain.standardizedFileURL.path),
                hidden.id: .directory(path: plain.standardizedFileURL.path)
            ]
        }
        for member in [running, ended, hidden] {
            #expect(model.session(member.id)?.metadata?.group == expected[member.id])
            #expect(model.store.entries[member.id]?.group == expected[member.id])
            #expect(await host.mutationCount(for: member.id) == 1)
        }
        #expect(model.session(running.id)?.recordID == running.recordID)
        #expect(model.session(ended.id)?.recordID == ended.recordID)
        #expect(model.session(hidden.id)?.recordID == hidden.recordID)
        #expect(model.session(running.id)?.process == .running)
        #expect(model.session(ended.id)?.process == .exited(code: 0))
        #expect(model.session(hidden.id)?.process == .exited(code: 0))
        #expect(model.route == .session(running.id))
        #expect(await host.loadedIDs.contains(hidden.id))
        for (index, member) in otherRecords.enumerated() {
            #expect(model.session(member.id)?.metadata?.group == .workspace(others[index].id))
            #expect(model.store.entries[member.id]?.group == .workspace(others[index].id))
            #expect(await host.mutationCount(for: member.id) == 0)
        }
        #expect(model.workspaces.map(\.id) == others.map(\.id))
        #expect(!model.preferences.collapsedGroups.contains(.workspace(source.id)))
        #expect(!model.preferences.mutedGroups.contains(.workspace(source.id)))
        if let firstOther {
            #expect(model.preferences.collapsedGroups.contains(.workspace(firstOther.id)))
            #expect(model.preferences.mutedGroups.contains(.workspace(firstOther.id)))
        }
        #expect(await host.terminateCalls == 0)
        #expect(await host.forgetCalls == 0)
    }

    @Test func deletingEmptyWorkspacePreservesSessionsAndRoute() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("workspace-deletion-empty-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = Workspace(name: "Empty")
        let other = Workspace(name: "Keep")
        let member = record("Other member", directory: root.appendingPathComponent("plain").path,
                            group: .workspace(other.id), process: .running, created: 100)
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: member.workingDirectory),
                                                withIntermediateDirectories: true)
        let host = HistoryPagingHost(records: [member], pageSize: 2)
        let model = AppModel(host: host, isDemo: false)
        model.updatePreferences { preferences in
            preferences.workspaces = [source, other]
            preferences.collapsedGroups = [.workspace(source.id), .workspace(other.id)]
            preferences.mutedGroups = [.workspace(source.id), .workspace(other.id)]
        }
        model.apply(await host.sessions())
        model.open(member.id)

        await model.deleteWorkspace(source.id, sendingSessionsTo: nil).value

        #expect(model.launchError == nil)
        #expect(model.workspaces.map(\.id) == [other.id])
        #expect(!model.preferences.collapsedGroups.contains(.workspace(source.id)))
        #expect(!model.preferences.mutedGroups.contains(.workspace(source.id)))
        #expect(model.preferences.collapsedGroups.contains(.workspace(other.id)))
        #expect(model.preferences.mutedGroups.contains(.workspace(other.id)))
        #expect(model.store.entries[member.id]?.group == .workspace(other.id))
        #expect(model.session(member.id)?.metadata?.group == .workspace(other.id))
        #expect(model.session(member.id)?.process == .running)
        #expect(model.route == .session(member.id))
        #expect(await host.mutationCount(for: member.id) == 0)
        #expect(await host.terminateCalls == 0)
        #expect(await host.forgetCalls == 0)
    }

    private func record(_ title: String, directory: String, group: GroupKey,
                        process: TerminalProcessState, created: TimeInterval,
                        retentionReason: SessionRetentionReason? = nil) -> TerminalSession {
        TerminalSession(title: title, workingDirectory: directory, harness: .shell,
                        process: process, createdAt: Date(timeIntervalSince1970: created),
                        recordID: SessionRecordID(), metadata: SessionMetadata(group: group),
                        retentionReason: retentionReason)
    }
    @Test func uncertaintyDoesNotOfferToReplayLiveSavedTasks() {
        _ = NSApplication.shared
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        var task = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .running)
        task.retentionWarning = "connection unavailable"
        model.apply([task])
        #expect(model.recoveryCandidates.isEmpty)
        #expect(model.sessions.first?.process.isLive == true)
    }
}
struct WorkspaceDeletionScenario: Sendable, CustomTestStringConvertible {
    let otherWorkspaceCount: Int
    let destinationIndex: Int?

    var testDescription: String {
        "\(otherWorkspaceCount + 1) workspaces, destination \(destinationIndex.map(String.init) ?? "own groups")"
    }
}

/// Paginates like the persistent Host: `sessions()` returns the current page, and
/// `loadMoreHistory()` reveals one more page. `stuck` never reveals anything.
private actor HistoryPagingHost: TerminalHost {
    private let stuck: Bool
    private var records: [TerminalSession] = []
    private var pageSize = 0
    private var historyLimit = 0
    private var mutations: [TerminalSessionID: Int] = [:]
    private(set) var pageRequests = 0
    private(set) var loadedIDs: Set<TerminalSessionID> = []
    private(set) var terminateCalls = 0
    private(set) var forgetCalls = 0

    init(stuck: Bool) {
        self.stuck = stuck
    }

    init(records: [TerminalSession], pageSize: Int) {
        stuck = false
        self.records = records
        self.pageSize = pageSize
        historyLimit = pageSize
    }

    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw TerminalHostError.unknownTerminal }
        var metadata = records[index].metadata ?? SessionMetadata()
        mutation.apply(to: &metadata, activity: records[index].activity)
        records[index].metadata = metadata
        mutations[id, default: 0] += 1
    }

    func mutationCount(for id: TerminalSessionID) -> Int { mutations[id] ?? 0 }

    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] {
        let visible = Array(records.prefix(historyLimit))
        loadedIDs.formUnion(visible.map(\.id))
        return visible
    }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) { terminateCalls += 1 }
    func forget(_ id: TerminalSessionID) { forgetCalls += 1 }
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func moreHistoryAvailable() async -> Bool { stuck || records.count > historyLimit }
    func loadMoreHistory() async {
        pageRequests += 1
        if stuck { try? await Task.sleep(for: .milliseconds(20)) }
        else { historyLimit += pageSize }
    }
}
#endif
