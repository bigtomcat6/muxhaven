#if os(macOS)
import AppKit
import Darwin
import Foundation
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct WorktreeLaunchTests {
    init() { _ = NSApplication.shared }
    @Test func nativeConversationLaunchKeepsWorkspaceDirectoryAheadOfNewestSession() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        let workspace = Workspace(name: "Native workspace", directory: f.source.path)
        let group = GroupKey.workspace(workspace.id)
        f.model.updatePreferences { $0.workspaces = [workspace] }
        f.model.apply([TerminalSession(title: "Newest", workingDirectory: f.root.path,
            harness: .shell, process: .running, metadata: SessionMetadata(group: group))])
        f.model.launchPanel = nil
        f.model.showLaunchPanel(group: group)
        let panel = try #require(f.model.launchPanel)
        #expect(panel.directory == f.source.path)
        #expect(f.model.newestDirectory(in: group) == f.root.path)
        #expect(await f.model.launch(LaunchRequest(harness: .opencode, directory: panel.directory,
            workspace: workspace.id), available: [.opencode]) == nil)
        let request = try #require(await f.host.conversationRequests.first)
        #expect(request.workingDirectory == f.source.path)
        #expect(await f.host.lastSpec == nil)
        #expect(f.model.sessions.contains { $0.surface == .conversation && $0.workingDirectory == f.source.path })
    }

    @Test func olderHostLeavesPlainFolderLaunchAvailableButGatesWorktreeModes() async throws {
        let f = try WorktreeLaunchFixture(capability: false); defer { f.cleanup() }
        await f.model.worktreeLaunch?.reload(host: f.host)
        #expect(f.model.worktreeLaunch?.isSupported == false)
        #expect(await f.model.launch(LaunchRequest(harness: .shell, directory: f.source.path), available: [.shell]) == nil)
        #expect(await f.host.createCalls == 1)
        #expect(await f.host.preparationCalls == 0)
        f.model.showLaunchPanel()
        #expect(await f.model.launch(f.newRequest(), available: [.shell]) != nil)
        #expect(await f.host.createCalls == 1)
        #expect(await f.host.preparationCalls == 0)
    }
    @Test func branchIsExplicitAndSiblingSuggestionIsEditable() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        let form = try #require(f.model.worktreeLaunch)
        await form.reload(host: f.host)
        form.mode = .newWorktree
        #expect(form.location == nil)
        form.newBranch = "feature/雪 task"
        #expect(form.destination == f.source.deletingLastPathComponent().appendingPathComponent("source-feature-雪-task").path)
        form.destination = f.root.appendingPathComponent("chosen destination").path
        form.newBranch = "other"
        #expect(form.destination == f.root.appendingPathComponent("chosen destination").path)
        #expect(form.baseCommit == String(repeating: "a", count: 40))
    }
    @Test func changingSourceRepinsDefaultBaseInsteadOfReusingAnotherRepositoryHash() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        let form = try #require(f.model.worktreeLaunch)
        await form.reload(host: f.host)
        #expect(form.baseCommit == String(repeating: "a", count: 40))
        let other = f.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        await f.host.setListedWorktrees([GitWorktree(path: other.path, branch: "other", commit: String(repeating: "b", count: 40))])
        form.sourceDirectory = other.path
        await form.reload(host: f.host)
        #expect(form.baseCommit == String(repeating: "b", count: 40))
    }
    @Test func nestedWorktreeUsesLongestCanonicalRootEvenWhenGitUsesPhysicalAliases() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        let nested = f.source.appendingPathComponent("a")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        func physical(_ url: URL) throws -> String {
            let pointer = try #require(realpath(url.path,nil)); defer { free(pointer) }; return String(cString: pointer)
        }
        let main = GitWorktree(path: try physical(f.source), branch: "main", commit: String(repeating: "a", count: 40))
        let linked = GitWorktree(path: try physical(nested), branch: "nested", commit: String(repeating: "b", count: 40))
        await f.host.setListedWorktrees([main,linked])
        let form = try #require(f.model.worktreeLaunch); form.sourceDirectory = nested.path
        await form.reload(host: f.host)
        #expect(form.currentWorktree?.path == linked.path)
        #expect(form.baseCommit == String(repeating: "b", count: 40))
    }

    @Test(arguments: ["harness", "configuration", "workspace"])
    func invalidChoicesCannotMutateRepository(_ reason: String) async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        var request = f.newRequest()
        if reason == "configuration" { request.harness = .opencode; request.openCodeConfiguration = OpenCodeConfigurationReference(name: "removed", path: "/synthetic/removed.jsonc") }
        if reason == "workspace" { request.workspace = UUID() }
        let available: Set<HarnessKind> = reason == "harness" ? [] : [.shell,.opencode]
        #expect(await f.model.launch(request, available: available) != nil)
        #expect(await f.host.preparationCalls == 0)
        #expect(await f.host.createCalls == 0)
    }
    @Test(arguments: [RepositoryProblem.busy, .invalidRequest, .notRepository, .gitFailed(exitCode: 128), .cancelled])
    func explicitRetryAfterUnmutatedRefusalUsesAFreshOperation(_ problem: RepositoryProblem) async throws {
        let f = try WorktreeLaunchFixture(firstPreparationFailure: problem); defer { f.cleanup() }
        if problem == .invalidRequest { try FileManager.default.createDirectory(at: f.destination, withIntermediateDirectories: true) }
        #expect(await f.model.launch(f.newRequest(), available: [.shell]) != nil)
        #expect(await f.host.createCalls == 0)
        if problem == .invalidRequest { try FileManager.default.removeItem(at: f.destination) }
        #expect(!FileManager.default.fileExists(atPath: f.destination.path))
        await f.model.worktreeLaunch?.reload(host: f.host)
        #expect(await f.model.launch(f.newRequest(), available: [.shell]) == nil)
        #expect(await f.host.createCalls == 1)
        #expect(FileManager.default.fileExists(atPath: f.destination.path))
    }

    @Test(arguments: ["source-timeout", "target-disconnect", "source-membership", "target-membership"])
    func failedPostCreationVerificationRetainsLocationAndRequiresExplicitReconciliation(_ failure: String) async throws {
        let f = try WorktreeLaunchFixture(verificationFailure: failure); defer { f.cleanup() }
        let form = try #require(f.model.worktreeLaunch)
        await form.reload(host: f.host)
        form.mode = .newWorktree; form.newBranch = "new"; form.destination = f.destination.path
        #expect(await f.model.launch(f.newRequest(), available: [.shell]) != nil)
        #expect(FileManager.default.fileExists(atPath: f.destination.path))
        #expect(form.retainedDirectory == f.destination.path)
        #expect(form.requiresReconciliation && !form.canStart)
        #expect(await f.host.createCalls == 0)
        #expect(await f.model.launch(f.newRequest(), available: [.shell]) != nil)
        #expect(await f.host.preparationCalls == 1)
        await form.reload(host: f.host)
        #expect(!form.requiresReconciliation && form.canReuseRetainedWorktree)
        form.reuseRetainedWorktree()
        let location = try #require(form.location)
        #expect(await f.model.launch(LaunchRequest(harness: .shell, directory: f.source.path, location: location), available: [.shell]) == nil)
        #expect(await f.host.preparationCalls == 1)
        #expect(await f.host.createCalls == 1)
    }

    @Test func existingWorktreeMustStillBelongToCurrentSourceRepository() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        #expect(await f.model.launch(LaunchRequest(harness: .shell, directory: f.source.path, location: .existingWorktree(path: f.root.appendingPathComponent("foreign").path)), available: [.shell]) != nil)
        #expect(await f.host.createCalls == 0)
    }
    @Test(arguments: [false,true])
    func dismissedOrReplacedPanelCannotLaunchAfterDelayedPreparation(_ replace: Bool) async throws {
        let f = try WorktreeLaunchFixture(delayPreparation: true); defer { f.cleanup() }
        let task = Task { await f.model.launch(f.newRequest(), available: [.shell]) }
        try await f.host.preparationGate.waitForEntry()
        #expect(f.model.worktreeLaunch?.canCancel == false)
        f.model.launchPanel = nil
        if replace { f.model.showLaunchPanel() }
        let replacement = f.model.launchPanel
        task.cancel(); await f.host.preparationGate.release(); _ = await task.value
        #expect(await f.host.createCalls == 0)
        #expect(f.model.launchPanel == replacement && f.model.route == .home)
        #expect(FileManager.default.fileExists(atPath: f.destination.path))
    }
    @Test func staleVerificationCannotLaunchAfterReplacement() async throws {
        let f = try WorktreeLaunchFixture(delayVerification: true); defer { f.cleanup() }
        let task = Task { await f.model.launch(f.newRequest(), available: [.shell]) }
        try await f.host.verificationGate.waitForEntry()
        f.model.launchPanel = nil; f.model.showLaunchPanel()
        let replacement = f.model.launchPanel
        await f.host.verificationGate.release(); _ = await task.value
        #expect(await f.host.createCalls == 0)
        #expect(f.model.launchPanel == replacement)
    }
    @Test func failedTerminalLaunchPreservesPreparedWorktreeAndExplicitReuse() async throws {
        let f = try WorktreeLaunchFixture(failTerminal: true); defer { f.cleanup() }
        #expect(await f.model.launch(f.newRequest(), available: [.shell]) != nil)
        let form = try #require(f.model.worktreeLaunch)
        #expect(form.retainedDirectory == f.destination.path)
        #expect(FileManager.default.fileExists(atPath: f.destination.path))
        await form.reload(host: f.host)
        #expect(form.canReuseRetainedWorktree)
        form.reuseRetainedWorktree()
        #expect(form.location == .existingWorktree(path: f.destination.path))
        #expect(await f.host.preparationCalls == 1)
    }
    @Test func cancelledBeforePreparationCreatesNothing() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        let task = Task { withUnsafeCurrentTask { $0?.cancel() }; return await f.model.launch(f.newRequest(), available: [.shell]) }
        _ = await task.value
        #expect(await f.host.preparationCalls == 0)
        #expect(await f.host.createCalls == 0)
        #expect(!FileManager.default.fileExists(atPath: f.destination.path))
    }
    @Test func lateTerminalCreateEndsOnlyOwnedResultAndPreservesReplacementPanel() async throws {
        let f = try WorktreeLaunchFixture(delayTerminal: true); defer { f.cleanup() }
        let task = Task { await f.model.launch(f.newRequest(), available: [.shell]) }
        try await f.host.terminalGate.waitForEntry()
        f.model.launchPanel = nil; f.model.showLaunchPanel(); let replacement = f.model.launchPanel
        task.cancel(); await f.host.terminalGate.release(); _ = await task.value
        #expect(f.model.launchPanel == replacement && f.model.route == .home)
        #expect(await f.host.terminated.count == 1)
        #expect(FileManager.default.fileExists(atPath: f.destination.path))
    }
    @Test func launchPreservesOpenCodeConfigurationWorkspaceOrderAndNoFirstPrompt() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        let workspace = Workspace(name: "owned workspace")
        let config = OpenCodeConfigurationReference(name: "selected", path: f.root.appendingPathComponent("selected.jsonc").path)
        f.model.updatePreferences { $0.workspaces = [workspace]; $0.openCodeConfigurations = [config] }
        var request = f.newRequest(); request.harness = .opencode; request.workspace = workspace.id; request.openCodeConfiguration = config; request.firstPrompt = "not delivered"
        #expect(await f.model.launch(request, available: [.opencode]) == nil)
        let conversation = try #require(await f.host.conversationRequests.first)
        #expect(conversation.workingDirectory == f.destination.path && conversation.configuration == config)
        #expect(await f.host.lastSpec == nil)
        let terminal = try #require(f.model.sessions.first)
        #expect(terminal.harness == .opencode && terminal.surface == .conversation)
        for _ in 0..<100 where f.model.store.entries[terminal.id]?.group != .workspace(workspace.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(f.model.store.entries[terminal.id]?.group == .workspace(workspace.id))
        #expect(f.model.preferences.lastOpenCodeConfigurationID == config.id)
        #expect(f.model.preferences.recentDirectories.first == f.destination.path)
    }
    @Test func quickActionWaitsForDismissalThenOpensNewWorktreeMode() async throws {
        let f = try WorktreeLaunchFixture(); defer { f.cleanup() }
        f.model.launchPanel = nil; await f.model.refreshRuntimeInfo()
        #expect(f.model.openQuickSwitch())
        let id = try #require(f.model.quickSwitch?.id)
        #expect(f.model.commitQuickSwitchAction(.newWorktree, generation: id))
        #expect(f.model.launchPanel == nil)
        await f.model.finishQuickSwitchDismissal()
        #expect(f.model.worktreeLaunch?.mode == .newWorktree)
    }
}

@MainActor private final class WorktreeLaunchFixture {
    let root: URL, source: URL, destination: URL
    let host: WorktreeLaunchHost
    let model: AppModel
    init(capability: Bool = true, delayPreparation: Bool = false, delayVerification: Bool = false, delayTerminal: Bool = false, failTerminal: Bool = false, firstPreparationFailure: RepositoryProblem? = nil, verificationFailure: String? = nil) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("mh-worktree-ui-" + UUID().uuidString)
        source = root.appendingPathComponent("source"); destination = root.appendingPathComponent("source-new")
        try FileManager.default.createDirectory(at: source.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: source.appendingPathComponent(".git/HEAD"))
        host = WorktreeLaunchHost(source: source, destination: destination, capability: capability, delayPreparation: delayPreparation, delayVerification: delayVerification, delayTerminal: delayTerminal, failTerminal: failTerminal, firstPreparationFailure: firstPreparationFailure, verificationFailure: verificationFailure)
        model = AppModel(host: host, isDemo: true)
        model.updatePreferences { $0.lastLaunchDirectory = source.path }
        model.showLaunchPanel()
    }
    func newRequest() -> LaunchRequest { LaunchRequest(harness: .shell, directory: source.path, location: .newWorktree(WorktreeCreation(sourceDirectory: source.path, destination: destination.path, newBranch: "new", baseCommit: String(repeating: "a", count: 40)))) }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
private actor WorktreeLaunchGate {
    private var entered = false, released = false
    private var entryWaiters: [CheckedContinuation<Void,Never>] = [], held: [CheckedContinuation<Void,Never>] = []
    func hold() async { entered = true; for w in entryWaiters { w.resume() }; entryWaiters.removeAll(); if !released { await withCheckedContinuation { held.append($0) } } }
    func waitForEntry() async throws {
        let until = ContinuousClock.now + .seconds(5)
        while !entered { guard ContinuousClock.now < until else { throw RepositoryProblem.timedOut }; try await Task.sleep(for: .milliseconds(5)) }
    }
    func release() { released = true; for w in held { w.resume() }; held.removeAll() }
}
private actor WorktreeLaunchHost: TerminalHost {
    let source: URL, destination: URL
    let preparationGate = WorktreeLaunchGate(), verificationGate = WorktreeLaunchGate(), terminalGate = WorktreeLaunchGate()
    let capability: Bool, delayPreparation: Bool, delayVerification: Bool, delayTerminal: Bool, failTerminal: Bool
    let firstPreparationFailure: RepositoryProblem?, verificationFailure: String?
    private var failedOperation: UUID?
    private var verificationReads = 0
    var preparationCalls = 0, createCalls = 0
    var lastSpec: TerminalLaunchSpec?, conversationRequests: [OpenCodeConversationRequest] = [], terminated: [TerminalSessionID] = []
    private var records: [TerminalSession] = [], prepared = false
    private var listedOverride: [GitWorktree]?
    func setListedWorktrees(_ value: [GitWorktree]) { listedOverride = value }
    init(source: URL, destination: URL, capability: Bool, delayPreparation: Bool, delayVerification: Bool, delayTerminal: Bool, failTerminal: Bool, firstPreparationFailure: RepositoryProblem?, verificationFailure: String?) {
        self.source = source; self.destination = destination; self.capability = capability; self.delayPreparation = delayPreparation; self.delayVerification = delayVerification; self.delayTerminal = delayTerminal; self.failTerminal = failTerminal; self.firstPreparationFailure = firstPreparationFailure; self.verificationFailure = verificationFailure
    }
    func runtimeInfo() -> HostRuntimeInfo? { HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 5, repositoryRevision: 1, worktreeRevision: capability ? 1 : nil, openCodeConversationRevision: 1) }
    func worktrees(at directory: String) async throws -> [GitWorktree] {
        guard capability else { throw RepositoryProblem.unsupported }
        if let listedOverride { return listedOverride }
        if prepared && delayVerification { await verificationGate.hold() }
        if prepared { verificationReads += 1 }
        if verificationFailure == "source-timeout", verificationReads == 1 { throw RepositoryProblem.timedOut }
        if verificationFailure == "target-disconnect", verificationReads == 2 { throw TerminalHostError.notRunning }
        if verificationFailure == "target-membership", verificationReads == 2 { return [] }
        let root = GitWorktree(path: source.path, branch: "main", commit: String(repeating: "a", count: 40))
        if verificationFailure == "source-membership", verificationReads == 1 { return [root] }
        return prepared ? [root,GitWorktree(path: destination.path, branch: "new", commit: String(repeating: "a", count: 40))] : [root]
    }
    func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        preparationCalls += 1
        if let firstPreparationFailure {
            if failedOperation == nil { failedOperation = operationID }
            if failedOperation == operationID { throw firstPreparationFailure }
        }
        if delayPreparation { await preparationGate.hold() }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let git = source.appendingPathComponent(".git/worktrees/new")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("gitdir: \(git.path)\n".utf8).write(to: destination.appendingPathComponent(".git"))
        try Data("../..\n".utf8).write(to: git.appendingPathComponent("commondir"))
        try Data("ref: refs/heads/new\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        prepared = true
        return GitWorktree(path: destination.path, branch: "new", commit: String(repeating: "a", count: 40))
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        createCalls += 1; lastSpec = spec
        if delayTerminal { await terminalGate.hold() }
        if failTerminal { throw TerminalHostError.launchFailed("Synthetic terminal refusal") }
        let value = TerminalSession(title: "owned launch", workingDirectory: spec.workingDirectory, harness: .shell, process: .running, openCodeConfiguration: spec.openCodeConfiguration)
        records.append(value); return value
    }
    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        conversationRequests.append(request)
        let value = TerminalSession(
            title: "owned conversation", workingDirectory: request.workingDirectory,
            harness: .opencode, process: .running,
            openCodeConfiguration: request.configuration, metadata: request.metadata,
            surface: .conversation
        )
        records.append(value); return value
    }
    func sessions() -> [TerminalSession] { records }
    func terminate(_ id: TerminalSessionID) { terminated.append(id); if let i = records.firstIndex(where: { $0.id == id }) { records[i].process = .exited(code: nil) } }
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
#endif
