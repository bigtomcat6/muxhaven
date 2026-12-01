#if os(macOS)
import AppKit
import SwiftUI
import Foundation
import Testing
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct RepositoryReviewModelTests {
    private func session(_ path: String) -> TerminalSession {
        TerminalSession(title: path, workingDirectory: path, harness: .shell, process: .running, recordID: SessionRecordID())
    }
    private func snapshot(_ path: String, files: [GitFileChange] = [Self.change()]) -> RepositorySnapshot {
        RepositorySnapshot(worktreeRoot: path, commonDirectory: path + "/.git", gitDirectory: path + "/.git", head: .branch("test"), observedAt: Date(), changes: files)
    }
    private static func change(_ path: String = "file.txt", staged: Bool = true, unstaged: Bool = true, untracked: Bool = false) -> GitFileChange {
        GitFileChange(path: path, indexStatus: untracked ? "?" : staged ? "M" : " ", worktreeStatus: untracked ? "?" : unstaged ? "M" : " ", staged: staged, unstaged: unstaged, untracked: untracked, conflicted: false)
    }
    private func wait(_ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while await !condition() {
            try #require(ContinuousClock.now < end, "Timed out waiting for an owned UI read")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    @Test func aToBToARejectsBothOldResponses() async throws {
        let host = ReviewTestHost(), a = session("/A"), b = session("/B")
        let model = RepositoryReviewModel(host: host, session: a)
        defer { model.close(); Task { await host.finish() } }
        defer { Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        let oldA = model.snapshotTask
        model.select(b)
        try await wait { await host.snapshotPaths.count == 2 }
        let oldB = model.snapshotTask
        model.select(a)
        try await wait { await host.snapshotPaths.count == 3 }
        await host.completeSnapshot(0, .success(snapshot("/stale-A"))); await oldA?.value
        #expect(model.snapshot == nil)
        await host.completeSnapshot(1, .success(snapshot("/B"))); await oldB?.value
        #expect(model.snapshot == nil)
        await host.completeSnapshot(2, .success(snapshot("/canonical-A"))); await model.snapshotTask?.value
        #expect(model.snapshot?.worktreeRoot == "/canonical-A")
        #expect(await host.snapshotPaths == ["/A", "/B", "/A"])
    }
    @Test func manualRefreshRejectsLateSnapshotAndDisappearedFileDiff() async throws {
        let host = ReviewTestHost()
        let review = RepositoryReviewModel(host: host, session: session("/A")); defer { review.close(); Task { await host.finish() } }
        defer { Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        let old = review.snapshotTask
        review.refresh(); try await wait { await host.snapshotPaths.count == 2 }
        await host.completeSnapshot(1, .success(snapshot("/A"))); await review.snapshotTask?.value
        review.selectFile("file.txt", side: .staged)
        try await wait { await host.diffPaths.count == 1 }
        let diff = review.diffTask
        review.refresh(); try await wait { await host.snapshotPaths.count == 3 }
        await host.completeSnapshot(2, .success(snapshot("/A", files: []))); await review.snapshotTask?.value
        await host.completeDiff(0, .success(GitDiffPreview(text: "old file", isBinary: false, isTruncated: false))); await diff?.value
        await host.completeSnapshot(0, .success(snapshot("/stale"))); await old?.value
        #expect(review.snapshot?.changes.isEmpty == true && review.preview == nil && review.selectedPath == nil)
    }
    @Test func selectedSideAndSheetLifetimeOwnDiffResults() async throws {
        let host = ReviewTestHost(), review = RepositoryReviewModel(host: host, session: session("/A"))
        defer { Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        await host.completeSnapshot(0, .success(snapshot("/A"))); await review.snapshotTask?.value
        review.selectFile("file.txt", side: .staged); try await wait { await host.diffPaths.count == 1 }
        let staged = review.diffTask
        review.selectFile("file.txt", side: .unstaged); try await wait { await host.diffPaths.count == 2 }
        let unstaged = review.diffTask
        await host.completeDiff(0, .success(GitDiffPreview(text: "staged", isBinary: false, isTruncated: false))); await staged?.value
        #expect(review.preview == nil)
        review.close()
        await host.completeDiff(1, .success(GitDiffPreview(text: "unstaged", isBinary: false, isTruncated: false))); await unstaged?.value
        #expect(review.preview == nil && !review.isVisible)
    }
    @Test func absentCapabilityAndNonRepositoryHaveVisibleTypedFailures() async throws {
        let old = ReviewTestHost(); await old.setRevision(nil)
        let review = RepositoryReviewModel(host: old, session: session("/A"))
        try await wait { let count = await old.snapshotPaths.count; return review.problem != nil || count > 0 }
        if await !old.snapshotPaths.isEmpty { await old.completeSnapshot(0, .failure(.unsupported)) }
        await review.snapshotTask?.value
        #expect(review.problem == .unsupported && !review.isRefreshing)
        #expect(await old.snapshotPaths.isEmpty)
        review.close()
        let host = ReviewTestHost(), next = RepositoryReviewModel(host: host, session: session("/plain"))
        defer { Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        await host.completeSnapshot(0, .failure(.notRepository)); await next.snapshotTask?.value
        #expect(next.problem == .notRepository && next.snapshot == nil)
        next.close()
    }
    @Test func activationCoalescesAndClosedSheetDoesNoWork() async throws {
        let host = ReviewTestHost(), model = RepositoryReviewModel(host: host, session: session("/A"))
        defer { Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        await host.completeSnapshot(0, .success(snapshot("/A"))); await model.snapshotTask?.value
        for _ in 0..<8 { model.activated() }
        try await Task.sleep(for: .milliseconds(120))
        #expect(await host.snapshotPaths.count == 1)
        try await wait { await host.snapshotPaths.count == 2 }
        await host.completeSnapshot(1, .success(snapshot("/A"))); await model.snapshotTask?.value
        model.activated(); model.close(); model.activated()
        try await Task.sleep(for: .milliseconds(300))
        #expect(await host.snapshotPaths.count == 2)
    }
    @Test func untrackedIsListedWithoutFakeDiffAndEditorGetsCanonicalRoot() async throws {
        let host = ReviewTestHost()
        var opened: [URL] = []
        let editor = ExternalEditor(resolveApplication: { _ in URL(fileURLWithPath: "/Applications/Synthetic.app") }, openItem: { item, _ in opened.append(item) })
        let review = RepositoryReviewModel(host: host, session: session("/A/sub"), editor: editor)
        defer { Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        await host.completeSnapshot(0, .success(snapshot("/canonical/A", files: [Self.change("new '雪.txt", staged: false, unstaged: false, untracked: true)])))
        await review.snapshotTask?.value
        review.selectFile("new '雪.txt", side: .unstaged)
        #expect(review.preview == nil && review.selectedChange?.untracked == true)
        #expect(await host.diffPaths.isEmpty)
        await review.openInEditor(bundleIdentifier: "synthetic.editor")
        #expect(opened == [URL(fileURLWithPath: "/canonical/A")])
        #expect(await host.inputCalls == 0)
        #expect(await host.createCalls == 0)
        review.close()
    }
    @Test(arguments: [false, true])
    func oversizedStatusKeepsAnExplicitSessionFolderEditorAction(_ hadSnapshot: Bool) async throws {
        let host = ReviewTestHost(); var opened: [URL] = []
        let editor = ExternalEditor(resolveApplication: { _ in URL(fileURLWithPath: "/Synthetic.app") }, openItem: { url, _ in opened.append(url) })
        let review = RepositoryReviewModel(host: host, session: session("/session/subfolder"), editor: editor)
        defer { review.close(); Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        var index = 0
        if hadSnapshot {
            await host.completeSnapshot(0, .success(snapshot("/old/canonical/root"))); await review.snapshotTask?.value
            review.refresh(); index = 1; try await wait { await host.snapshotPaths.count == 2 }
        }
        await host.completeSnapshot(index, .failure(.tooLarge)); await review.snapshotTask?.value
        #expect(review.snapshot == nil && review.problem == .tooLarge)
        #expect(review.editorDirectory == URL(fileURLWithPath: "/session/subfolder", isDirectory: true))
        #expect(review.editorActionTitle != Strings.openInEditor)
        await review.openInEditor(bundleIdentifier: "synthetic.editor")
        #expect(opened == [URL(fileURLWithPath: "/session/subfolder", isDirectory: true)])
    }
    @Test func opaqueUntrackedDirectoryCanOpenWithoutReadingItsContents() async throws {
        let host = ReviewTestHost(); var opened: [URL] = []
        let editor = ExternalEditor(resolveApplication: { _ in URL(fileURLWithPath: "/Synthetic.app") }, openItem: { url, _ in opened.append(url) })
        let review = RepositoryReviewModel(host: host, session: session("/session"), editor: editor)
        defer { review.close(); Task { await host.finish() } }
        try await wait { await host.snapshotPaths.count == 1 }
        await host.completeSnapshot(0, .success(snapshot("/canonical/root", files: [Self.change("nested '雪/", staged: false, unstaged: false, untracked: true)])))
        await review.snapshotTask?.value; review.selectFile("nested '雪/", side: .unstaged)
        await review.openSelectedFile(bundleIdentifier: "synthetic.editor")
        #expect(opened == [URL(fileURLWithPath: "/canonical/root/nested '雪", isDirectory: true)])
        #expect(await host.diffPaths.isEmpty)
    }
    @Test func readOnlyNativeTextViewBoundsUTF8AndCannotEdit() throws {
        let text = String(repeating: "雪", count: 100_000)
        let view = ReadOnlyDiffView.makeScrollView(text: text)
        let editor = try #require(view.documentView as? NSTextView)
        #expect(!editor.isEditable && editor.isSelectable && !editor.isRichText)
        #expect(editor.string.utf8.count <= 262_144 && !editor.string.contains("�"))
        #expect(!editor.isAutomaticLinkDetectionEnabled)
    }
}

/// Synthetic Host boundary; held replies deliberately ignore cancellation to test UI generations.
actor ReviewTestHost: TerminalHost {
    var revision: Int? = 1
    var snapshotPaths: [String] = [], diffPaths: [String] = []
    private var snapshots: [Int: CheckedContinuation<RepositorySnapshot, any Error>] = [:]
    private var diffs: [Int: CheckedContinuation<GitDiffPreview, any Error>] = [:]
    var inputCalls = 0, createCalls = 0
    func setRevision(_ value: Int?) { revision = value }
    func runtimeInfo() -> HostRuntimeInfo? { HostRuntimeInfo(buildIdentity: .current, repositoryRevision: revision) }
    func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        let index = snapshotPaths.count; snapshotPaths.append(directory)
        return try await withCheckedThrowingContinuation { snapshots[index] = $0 }
    }
    func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        let index = diffPaths.count; diffPaths.append(directory + "/" + path + ":" + side.rawValue)
        return try await withCheckedThrowingContinuation { diffs[index] = $0 }
    }
    func completeSnapshot(_ index: Int, _ result: Result<RepositorySnapshot, RepositoryProblem>) { snapshots.removeValue(forKey: index)?.resume(with: result.mapError { $0 as any Error }) }
    func completeDiff(_ index: Int, _ result: Result<GitDiffPreview, RepositoryProblem>) { diffs.removeValue(forKey: index)?.resume(with: result.mapError { $0 as any Error }) }
    func finish() {
        for read in snapshots.values { read.resume(throwing: RepositoryProblem.cancelled) }; snapshots.removeAll()
        for read in diffs.values { read.resume(throwing: RepositoryProblem.cancelled) }; diffs.removeAll()
    }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { createCalls += 1; throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) { inputCalls += 1 }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
}
#endif
