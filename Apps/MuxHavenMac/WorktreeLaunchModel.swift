#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost
import Observation

@MainActor @Observable
final class WorktreeLaunchModel {
    enum Mode: String, CaseIterable { case currentDirectory, existingWorktree, newWorktree }
    var mode: Mode { didSet { generation = UUID() } }
    var sourceDirectory: String {
        didSet {
            if oldValue != sourceDirectory {
                generation = UUID(); listingGeneration = UUID()
                worktrees = []; currentWorktree = nil; pathAvailability = [:]
                baseCommit = ""; problem = nil
            }
        }
    }
    var selectedPath: String? { didSet { generation = UUID() } }
    var newBranch = "" { didSet { generation = UUID(); updateSuggestion() } }
    var baseCommit = "" { didSet { generation = UUID() } }
    var destination = "" { didSet { generation = UUID() } }
    private(set) var worktrees: [GitWorktree] = []
    private(set) var isSupported = false
    private(set) var isLoading = false
    var isCreating = false
    var retainedDirectory: String?
    var requiresReconciliation = false
    var problem: String?
    private(set) var generation = UUID()
    private var listingGeneration = UUID()
    private(set) var isValid = true
    private var previousSuggestion = ""
    private var pathAvailability: [String: Bool] = [:]
    @ObservationIgnored private var pathDiscovery: Task<(GitWorktree?, [String: Bool]), Never>?
    private var previousCreation: WorktreeCreation?
    private var operationID = UUID()

    init(sourceDirectory: String, mode: Mode = .currentDirectory) { self.sourceDirectory = sourceDirectory; self.mode = mode }
    var canCancel: Bool { !isCreating }
    var canStart: Bool { !isCreating && (mode == .currentDirectory || (isSupported && !isLoading && !requiresReconciliation && currentWorktree != nil && location != nil)) }
    var location: LaunchLocation? {
        switch mode {
        case .currentDirectory: .currentDirectory
        case .existingWorktree: selectedPath.map { .existingWorktree(path: $0) }
        case .newWorktree:
            if newBranch.isEmpty || baseCommit.isEmpty || !destination.hasPrefix("/") { nil }
            else { .newWorktree(WorktreeCreation(sourceDirectory: sourceDirectory, destination: destination, newBranch: newBranch, baseCommit: baseCommit)) }
        }
    }
    private(set) var currentWorktree: GitWorktree?
    func operationID(for request: WorktreeCreation) -> UUID {
        if previousCreation != request { previousCreation = request; operationID = UUID() }
        return operationID
    }
    func discardUnmutatedCreation() { previousCreation = nil; operationID = UUID() }
    func invalidate() { isValid = false; generation = UUID(); listingGeneration = UUID(); pathDiscovery?.cancel() }
    func reload(host: any TerminalHost) async {
        guard isValid, !isCreating else { return }
        let token = UUID(), source = sourceDirectory
        listingGeneration = token; generation = UUID(); isLoading = true; problem = nil
        do {
            let values = try await host.worktrees(at: source)
            let info = await host.runtimeInfo()
            guard isValid, listingGeneration == token, sourceDirectory == source, !Task.isCancelled else { return }
            if let previous = pathDiscovery { previous.cancel(); _ = await previous.value }
            guard isValid, listingGeneration == token, !Task.isCancelled else { return }
            let discovery = Task.detached(priority: .utility) { () -> (GitWorktree?, [String: Bool]) in
                let source = URL(fileURLWithPath: source).resolvingSymlinksInPath().standardizedFileURL.path
                var current: GitWorktree?, available: [String: Bool] = [:]
                var currentLength = 0
                for value in values {
                    guard !Task.isCancelled else { break }
                    let root = URL(fileURLWithPath: value.path).resolvingSymlinksInPath().standardizedFileURL.path
                    var directory: ObjCBool = false
                    available[value.path] = FileManager.default.fileExists(atPath: value.path, isDirectory: &directory) && directory.boolValue
                    if (source == root || source.hasPrefix(root == "/" ? root : root + "/")), root.count > currentLength { current = value; currentLength = root.count }
                }
                return (current, available)
            }
            pathDiscovery = discovery
            let discovered = await discovery.value
            guard isValid, listingGeneration == token, sourceDirectory == source, !Task.isCancelled else { return }
            pathDiscovery = nil
            currentWorktree = discovered.0; pathAvailability = discovered.1
            isSupported = info?.supportsWorktreeLaunch == true
            worktrees = values
            if baseCommit.isEmpty { baseCommit = currentWorktree?.commit ?? "" }
            if selectedPath == nil || !values.contains(where: { $0.path == selectedPath }) { selectedPath = values.first(where: isUsable)?.path }
            updateSuggestion()
            if requiresReconciliation { previousCreation = nil; operationID = UUID(); requiresReconciliation = false }
        } catch {
            guard isValid, listingGeneration == token, sourceDirectory == source, !Task.isCancelled else { return }
            let info = await host.runtimeInfo()
            guard isValid, listingGeneration == token, !Task.isCancelled else { return }
            isSupported = info?.supportsWorktreeLaunch == true
            worktrees = []; problem = Self.message(error)
        }
        if listingGeneration == token { isLoading = false }
    }
    func isUsable(_ worktree: GitWorktree) -> Bool {
        guard !worktree.isBare, !worktree.isLocked, !worktree.isPrunable else { return false }
        return pathAvailability[worktree.path] ?? true
    }
    var canReuseRetainedWorktree: Bool { worktrees.contains { $0.path == retainedDirectory && isUsable($0) } }
    func reuseRetainedWorktree() {
        guard canReuseRetainedWorktree else { return }
        selectedPath = retainedDirectory; mode = .existingWorktree; problem = nil; requiresReconciliation = false
    }
    private func updateSuggestion() {
        guard let root = currentWorktree?.path else { return }
        let slug = newBranch.map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "-" }.joined().split(separator: "-").joined(separator: "-")
        let base = URL(fileURLWithPath: root), leaf = base.lastPathComponent + (slug.isEmpty ? "-new" : "-" + slug)
        let next = base.deletingLastPathComponent().appendingPathComponent(leaf).path
        if destination.isEmpty || destination == previousSuggestion { destination = next }
        previousSuggestion = next
    }
    static func contains(_ directory: String, root: String) -> Bool {
        let path = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
        let root = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }
    static func message(_ error: any Error) -> String {
        switch error as? RepositoryProblem {
        case .unsupported: Strings.worktreeUnsupported
        case .partialCreation, .timedOut: Strings.worktreeReconcile
        case .invalidRequest: Strings.worktreeInvalidRequest
        case .busy: Strings.worktreeBusy
        case .changed: Strings.worktreeChanged
        case .cancelled: Strings.worktreeCancelled
        case .notRepository: Strings.notGitWorktree
        case .tooLarge: Strings.worktreeTooLarge
        case .unsupportedPath: Strings.repositoryUnsupportedPath
        case .gitFailed, nil: Strings.worktreeGitFailed
        }
    }
}
#endif
