#if os(macOS)
import AppKit
import Foundation
import Observation
import MuxHavenCore
import MuxHavenHost

/// A visible sheet owns one snapshot read and one selected-file read. Unique generations
/// also reject replies from Hosts/fakes that finish after cancellation, including A → B → A.
@MainActor @Observable final class RepositoryReviewModel: Identifiable {
    struct Selection: Equatable {
        let terminal: TerminalSessionID
        let record: UUID
        let directory: String
        init(_ session: TerminalSession) {
            terminal = session.id; record = session.recordID?.rawValue ?? session.id.rawValue
            directory = session.workingDirectory
        }
    }
    let id = UUID()
    private(set) var selection: Selection
    private(set) var snapshot: RepositorySnapshot?
    private(set) var preview: GitDiffPreview?
    private(set) var problem: RepositoryProblem?
    private(set) var diffProblem: RepositoryProblem?
    private(set) var editorProblem: String?
    private(set) var selectedPath: String?
    private(set) var side = GitDiffSide.unstaged
    private(set) var isVisible = true
    private(set) var isRefreshing = false
    private(set) var isLoadingDiff = false
    private let host: any TerminalHost
    private let editor: ExternalEditor
    @ObservationIgnored private var snapshotGeneration = UUID()
    @ObservationIgnored private var diffGeneration = UUID()
    @ObservationIgnored private(set) var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private(set) var diffTask: Task<Void, Never>?
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    @ObservationIgnored private var editorTask: Task<Void, Never>?

    init(host: any TerminalHost, session: TerminalSession, editor: ExternalEditor = ExternalEditor()) {
        self.host = host; self.editor = editor; selection = Selection(session)
        refresh()
    }
    deinit { snapshotTask?.cancel(); diffTask?.cancel(); activationTask?.cancel(); editorTask?.cancel() }

    var editorDirectory: URL? {
        guard isVisible, !isRefreshing else { return nil }
        if let snapshot { return URL(fileURLWithPath: snapshot.worktreeRoot) }
        // An overflow failure supplies no canonical identity. Offer the known session
        // folder explicitly rather than retaining a possibly stale worktree identity.
        guard problem == .tooLarge, selection.directory.hasPrefix("/"), !selection.directory.utf8.contains(0) else { return nil }
        return URL(fileURLWithPath: selection.directory, isDirectory: true)
    }
    var editorActionTitle: String { snapshot == nil && problem == .tooLarge ? Strings.openSessionFolderInEditor : Strings.openInEditor }
    var problemMessage: String? {
        problem.map { $0 == .tooLarge ? Strings.statusTooLargeHelp : Strings.repositoryProblem($0) }
    }
    var selectedChange: GitFileChange? { snapshot?.changes.first { $0.path == selectedPath } }

    func select(_ session: TerminalSession) {
        let next = Selection(session)
        guard isVisible, selection != next else { return }
        selection = next; snapshot = nil; selectedPath = nil; editorProblem = nil
        editorTask?.cancel(); editorTask = nil
        refresh()
    }

    func refresh() {
        guard isVisible else { return }
        activationTask?.cancel(); activationTask = nil
        snapshotTask?.cancel(); invalidateDiff()
        let generation = UUID(), directory = selection.directory, host = host
        snapshotGeneration = generation; isRefreshing = true; problem = nil
        snapshotTask = Task { [weak self] in
            do {
                if let info = await host.runtimeInfo(), !info.supportsRepositoryReview { throw RepositoryProblem.unsupported }
                try Task.checkCancellation()
                let result = try await host.repositorySnapshot(at: directory)
                guard let self, self.isVisible, self.snapshotGeneration == generation, !Task.isCancelled else { return }
                if let old = self.snapshot, old.worktreeRoot != result.worktreeRoot { self.selectedPath = nil }
                self.snapshot = result; self.isRefreshing = false
                if let path = self.selectedPath {
                    if result.changes.contains(where: { $0.path == path }) { self.selectFile(path, side: self.side) }
                    else { self.selectedPath = nil; self.diffProblem = .changed }
                }
            } catch {
                guard let self, self.isVisible, self.snapshotGeneration == generation, !Task.isCancelled else { return }
                self.snapshot = nil; self.selectedPath = nil; self.isRefreshing = false
                self.problem = error as? RepositoryProblem ?? .changed
            }
        }
    }

    func selectFile(_ path: String, side requestedSide: GitDiffSide) {
        guard isVisible, !isRefreshing, let snapshot,
              let change = snapshot.changes.first(where: { $0.path == path }) else { return }
        invalidateDiff(); selectedPath = path; editorProblem = nil
        side = requestedSide
        guard !change.untracked else { return }
        if side == .staged && !change.staged { side = .unstaged }
        if side == .unstaged && !change.unstaged { side = .staged }
        let generation = diffGeneration, root = snapshot.worktreeRoot, side = side, host = host
        isLoadingDiff = true
        diffTask = Task { [weak self] in
            do {
                let result = try await host.repositoryDiff(at: root, path: path, side: side)
                guard let self, self.isVisible, self.diffGeneration == generation, !Task.isCancelled else { return }
                self.preview = result; self.isLoadingDiff = false
            } catch {
                guard let self, self.isVisible, self.diffGeneration == generation, !Task.isCancelled else { return }
                self.diffProblem = error as? RepositoryProblem ?? .changed; self.isLoadingDiff = false
            }
        }
    }

    /// Event coalescing, not a timer loop. Closing the sheet cancels the one pending event.
    func activated() {
        guard isVisible else { return }
        activationTask?.cancel()
        activationTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    func close() {
        isVisible = false; snapshotGeneration = UUID(); invalidateDiff()
        snapshotTask?.cancel(); snapshotTask = nil
        activationTask?.cancel(); activationTask = nil
        editorTask?.cancel(); editorTask = nil
    }

    private func invalidateDiff() {
        diffGeneration = UUID(); diffTask?.cancel(); diffTask = nil
        preview = nil; diffProblem = nil; isLoadingDiff = false
    }

    func openInEditor(bundleIdentifier: String?) async {
        guard let directory = editorDirectory else { return }
        await open(directory, bundleIdentifier: bundleIdentifier)
    }
    func openSelectedFile(bundleIdentifier: String?) async {
        guard let file = selectedFileURL else { return }
        await open(file, bundleIdentifier: bundleIdentifier)
    }
    func requestEditorOpen(bundleIdentifier: String?, selectedFile: Bool = false) {
        editorTask?.cancel()
        editorTask = Task { [weak self] in
            if selectedFile { await self?.openSelectedFile(bundleIdentifier: bundleIdentifier) }
            else { await self?.openInEditor(bundleIdentifier: bundleIdentifier) }
        }
    }
    func revealSelectedFile() {
        guard let file = selectedFileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
    private var selectedFileURL: URL? {
        guard isVisible, !isRefreshing, let snapshot, let change = selectedChange else { return nil }
        // Host paths are relative porcelain records. Recheck at the local file-opening boundary.
        let directory = change.untracked && change.path.hasSuffix("/")
        let path = directory ? String(change.path.dropLast()) : change.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.utf8.contains(0),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return URL(fileURLWithPath: snapshot.worktreeRoot).appendingPathComponent(path, isDirectory: directory)
    }
    private func open(_ item: URL, bundleIdentifier: String?) async {
        let generation = snapshotGeneration
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { editorProblem = Strings.chooseEditorHelp; return }
        do {
            try Task.checkCancellation()
            try await editor.open(directory: item, bundleIdentifier: bundleIdentifier)
            if isVisible, snapshotGeneration == generation { editorProblem = nil }
        } catch {
            guard isVisible, snapshotGeneration == generation, !Task.isCancelled else { return }
            editorProblem = (error as? ExternalEditor.Problem ?? .openFailed).message
        }
    }
}
#endif
