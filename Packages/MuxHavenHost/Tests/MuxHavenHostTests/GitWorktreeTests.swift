#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(HeavyTestWork(), .serialized)
struct GitWorktreeTests {
    @Test func nulRecordsPreserveLiteralPathsAndUnavailableFlags() throws {
        let hash = String(repeating: "a", count: 40)
        let bytes = Data("worktree /repo 雪\nquoted\0HEAD \(hash)\0branch refs/heads/main\0\0worktree /linked\0HEAD \(hash)\0detached\0locked maintenance\nreason\0prunable missing directory\0\0worktree /bare.git\0bare\0\0".utf8)
        let entries = try GitWorktreeParser.parse(bytes)
        #expect(entries.count == 3)
        #expect(entries[0].path == "/repo 雪\nquoted")
        #expect(entries[0].branch == "main" && entries[0].commit == hash)
        #expect(entries[1].branch == nil && entries[1].isDetached)
        #expect(entries[1].isLocked && entries[1].isPrunable)
        #expect(entries[2].isBare && entries[2].commit == nil)
    }
    @Test(arguments: ["worktree /repo\0\0", "worktree relative\0bare\0\0", "worktree /repo\0HEAD bad\0detached\0\0", "worktree /repo\0bare\0bare\0\0", "worktree /repo\0bare\0", "worktree /repo\0HEAD aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\0\0"])
    func malformedRecordsAreRejected(_ text: String) {
        #expect(throws: RepositoryProblem.invalidRequest) { _ = try GitWorktreeParser.parse(Data(text.utf8)) }
    }
    @Test func invalidUTF8AndEntryOverflowAreExplicit() {
        #expect(throws: RepositoryProblem.unsupportedPath) { _ = try GitWorktreeParser.parse(Data([119,111,114,107,116,114,101,101,32,47,255,0,98,97,114,101,0,0])) }
        let records = (0...1_000).map { "worktree /\($0)\0bare\0\0" }.joined()
        #expect(throws: RepositoryProblem.tooLarge) { _ = try GitWorktreeParser.parse(Data(records.utf8)) }
    }
    @Test func realSubdirectoryEnumerationRetainsCommonAndIndependentIdentity() async throws {
        let f = try GitRepositoryFixture(), linked = f.root.appendingPathComponent("linked 雪 space")
        try f.git(["worktree", "add", "-b", "independent", "--", linked.path, "HEAD"])
        let sub = f.a.appendingPathComponent("subdir")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let service = RepositoryService(runner: GitCommandRunner(environment: f.environment))
        do {
            let list = try await service.worktrees(at: sub.path)
            #expect(list.count == 2)
            let first = try #require(list.first { $0.path == f.a.path }), second = try #require(list.first { $0.path == linked.path })
            #expect(first.branch == "fixture" && second.branch == "independent")
            let a = try #require(RepositoryResolver.resolve(launchDirectory: URL(fileURLWithPath: first.path)))
            let b = try #require(RepositoryResolver.resolve(launchDirectory: URL(fileURLWithPath: second.path)))
            #expect(a.commonDirectory == b.commonDirectory)
            #expect(a.gitDirectory != b.gitDirectory)
            #expect(RepositoryResolver.readHead(gitDirectory: b.gitDirectory) == .branch("independent"))
            try f.git(["worktree", "lock", "--reason", "fixture", "--", linked.path])
            #expect(try await service.worktrees(at: sub.path).first { $0.path == linked.path }?.isLocked == true)
        } catch { await service.shutdown(); throw error }
        await service.shutdown()
    }
    @Test func enumerationEscapingCannotExceedDomainBodyBudget() async throws {
        let f = try GitRepositoryFixture()
        let executable = try f.script(#"""
        import os,sys
        if 'worktree' in sys.argv:
         for i in range(900): os.write(1,b'worktree /'+b'\x01'*90+str(i).encode()+b'\0bare\0\0')
         sys.exit(0)
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """#)
        let service = RepositoryService(runner: GitCommandRunner(executable: executable, environment: f.environment))
        await #expect(throws: RepositoryProblem.tooLarge) { _ = try await service.worktrees(at: f.a.path) }
        await service.shutdown()
    }
}
#endif
