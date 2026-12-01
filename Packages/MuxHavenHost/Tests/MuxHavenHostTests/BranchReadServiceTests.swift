import Foundation
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct BranchReadServiceTests {
    @MainActor @Test func cancelledBeforeReadDoesNotTouchFilesystem() async {
        let reads = Mutex(0)
        let service = BranchReadService(readHead: { _ in reads.withLock { $0 += 1 }; return .branch("unused") })
        let task = Task { await service.read(gitDirectories: [URL(fileURLWithPath: "/unused")]) }
        task.cancel()
        #expect(await task.value.isEmpty)
        #expect(reads.withLock { $0 } == 0)
    }

    @Test func sharedWorktreeReadsOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let reads = Mutex<[URL: Int]>([:])
        let service = BranchReadService(readHead: { url in
            #expect(!Thread.isMainThread)
            reads.withLock { $0[url, default: 0] += 1 }
            return .branch("main")
        })
        let result = await service.read(gitDirectories: [root, root, alias])
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        #expect(result == [canonical: .branch("main")])
        #expect(reads.withLock { $0[canonical] } == 1)
    }

    @Test func linkedWorktreesKeepDifferentHeads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let worktree = root.appendingPathComponent("main")
        let other = root.appendingPathComponent("other")
        try await git(["init", "-b", "main", worktree.path], home: root)
        try await git(["-C", worktree.path, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                       "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture"], home: root)
        try await git(["-C", worktree.path, "worktree", "add", "-b", "other", other.path], home: root)
        let repositories = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: [RepositoryResolver.resolve(launchDirectory: worktree),
                                                RepositoryResolver.resolve(launchDirectory: other)])
            }
        }
        let first = try #require(repositories[0]), second = try #require(repositories[1])
        #expect(first.commonDirectory == second.commonDirectory)
        #expect(first.gitDirectory != second.gitDirectory)
        let main = first.gitDirectory, linked = second.gitDirectory
        let reads = Mutex<[URL: Int]>([:])
        let service = BranchReadService(readHead: { url in
            #expect(!Thread.isMainThread)
            reads.withLock { $0[url, default: 0] += 1 }
            return RepositoryResolver.readHead(gitDirectory: url)
        })
        let result = await service.read(gitDirectories: [main, linked, main, linked])
        #expect(result[main.resolvingSymlinksInPath()] == .branch("main"))
        #expect(result[linked.resolvingSymlinksInPath()] == .branch("other"))
        #expect(reads.withLock { Array($0.values).sorted() } == [1, 1])
    }

    private func git(_ arguments: [String], home: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global().async {
                do {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                    process.arguments = arguments
                    process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin",
                                           "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                                           "GIT_TERMINAL_PROMPT": "0"]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    try process.run()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else { throw GitFixtureError.failed(process.terminationStatus) }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

private enum GitFixtureError: Error { case failed(Int32) }
