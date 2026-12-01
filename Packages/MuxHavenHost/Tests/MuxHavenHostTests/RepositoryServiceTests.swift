#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(HeavyTestWork(), .serialized, .timeLimit(.minutes(2)))
struct RepositoryServiceTests {
    private func service(_ fixture: GitRepositoryFixture, executable: URL = URL(fileURLWithPath: "/usr/bin/git")) -> RepositoryService {
        RepositoryService(runner: GitCommandRunner(executable: executable, environment: fixture.environment))
    }
    private func commit(_ fixture: GitRepositoryFixture, message: String = "change") throws {
        try fixture.git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", message])
    }

    @Test func nestedRepositoryIsOneOpaqueUntrackedEntryAlongsideOrdinaryChanges() async throws {
        let trace = TestStageTrace("RepositoryServiceTests.nestedRepositoryIsOneOpaqueUntrackedEntryAlongsideOrdinaryChanges")
        trace.mark("fixture:create:begin")
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        trace.mark("fixture:create:completed")
        let nested = fixture.a.appendingPathComponent("nested '雪")
        trace.mark("nested:directory:begin")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        trace.mark("nested:directory:completed")
        trace.mark("nested:git-init:begin")
        try fixture.git(["init", "-q"], at: nested)
        trace.mark("nested:git-init:completed")
        try Data("opaque nested contents\n".utf8).write(to: nested.appendingPathComponent("inside.txt"))
        try Data("ordinary change\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt"))
        trace.mark("fixture:files-written")
        let snapshot: RepositorySnapshot
        do {
            trace.mark("service:snapshot:begin")
            snapshot = try await service.snapshot(at: fixture.a.path)
            trace.mark("service:snapshot:completed", "changes=\(snapshot.changes.count)")
        } catch {
            trace.failure("service:snapshot", error)
            throw error
        }
        #expect(snapshot.changedCount == 2)
        #expect(Set(snapshot.changes.map(\.path)) == Set(["tracked.txt", "nested '雪/"]))
        #expect(snapshot.changes.first { $0.path.hasSuffix("/") }?.untracked == true)
        let diff: GitDiffPreview
        do {
            trace.mark("service:diff:begin")
            diff = try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged)
            trace.mark("service:diff:completed", "bytes=\(diff.text.utf8.count)")
        } catch {
            trace.failure("service:diff", error)
            throw error
        }
        #expect(diff.text.contains("+ordinary change"))
        trace.mark("test:completed")
    }

    @Test func stagedAndUnstagedDiffsUseOneDestinationEntry() async throws {
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        try Data("staged\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt"))
        try fixture.git(["add", "--", "tracked.txt"])
        try Data("unstaged\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt"))
        let snapshot = try await service.snapshot(at: fixture.a.path)
        #expect(snapshot.worktreeRoot == fixture.a.path && snapshot.gitDirectory == fixture.a.appendingPathComponent(".git").path)
        #expect(snapshot.changedCount == 1 && snapshot.stagedCount == 1 && snapshot.unstagedCount == 1)
        let staged = try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .staged)
        let unstaged = try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged)
        #expect(staged.text.contains("+staged") && !staged.text.contains("+unstaged"))
        #expect(unstaged.text.contains("-staged") && unstaged.text.contains("+unstaged"))
    }

    @Test func pathsRemainLiteralAcrossQuotesNewlinesDashAndPathspecMagic() async throws {
        let trace = TestStageTrace("RepositoryServiceTests.pathsRemainLiteralAcrossQuotesNewlinesDashAndPathspecMagic")
        trace.mark("fixture:create:begin")
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        trace.mark("fixture:create:completed")
        let paths = ["quote ' space.txt", "line\nbreak.txt", "雪.txt", "-leading.txt", ":(glob)*.txt"]
        for path in paths { try Data("base\n".utf8).write(to: fixture.a.appendingPathComponent(path)) }
        trace.mark("fixture:paths-written")
        try Data("collateral-base\n".utf8).write(to: fixture.a.appendingPathComponent("collateral.txt"))
        trace.mark("fixture:git-add:begin")
        try fixture.git(["--literal-pathspecs", "add", "--"] + paths + ["collateral.txt"])
        trace.mark("fixture:git-add:completed")
        trace.mark("fixture:commit:begin")
        try commit(fixture)
        trace.mark("fixture:commit:completed")
        for (index, path) in paths.enumerated() { try Data("unique-\(index)\n".utf8).write(to: fixture.a.appendingPathComponent(path)) }
        trace.mark("fixture:modified-paths-written")
        try Data("must-not-appear\n".utf8).write(to: fixture.a.appendingPathComponent("collateral.txt"))
        trace.mark("fixture:collateral-written")
        for (index, path) in paths.enumerated() {
            let diff: GitDiffPreview
            do {
                trace.mark("service:diff:begin", "index=\(index)")
                diff = try await service.diff(at: fixture.a.path, path: path, side: .unstaged)
                trace.mark("service:diff:completed", "index=\(index) bytes=\(diff.text.utf8.count)")
            } catch {
                trace.failure("service:diff[\(index)]", error)
                throw error
            }
            #expect(diff.text.contains("+unique-\(index)"))
            #expect(!diff.text.contains("must-not-appear"))
        }
        let snapshot: RepositorySnapshot
        do {
            trace.mark("service:snapshot:begin")
            snapshot = try await service.snapshot(at: fixture.a.path)
            trace.mark("service:snapshot:completed", "changes=\(snapshot.changes.count)")
        } catch {
            trace.failure("service:snapshot", error)
            throw error
        }
        #expect(Set(snapshot.changes.map(\.path)) == Set(paths + ["collateral.txt"]))
        trace.mark("test:completed")
    }

    @Test func unbornDetachedAndLinkedWorktreesResolveTheirOwnHead() async throws {
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        let unborn = fixture.root.appendingPathComponent("unborn")
        try FileManager.default.createDirectory(at: unborn, withIntermediateDirectories: false)
        try fixture.git(["init", "-q", "--initial-branch=empty"], at: unborn)
        try Data("new\n".utf8).write(to: unborn.appendingPathComponent("new.txt")); try fixture.git(["add", "new.txt"], at: unborn)
        #expect(try await service.snapshot(at: unborn.path).head == .branch("empty"))
        #expect(try await service.diff(at: unborn.path, path: "new.txt", side: .staged).text.contains("+new"))
        let linked = fixture.root.appendingPathComponent("linked ' 雪\nworktree")
        try fixture.git(["worktree", "add", "-q", "--detach", linked.path, "HEAD"])
        let snapshot = try await service.snapshot(at: linked.path)
        #expect(snapshot.worktreeRoot == linked.path && snapshot.commonDirectory == fixture.a.appendingPathComponent(".git").path)
        #expect(snapshot.gitDirectory != fixture.a.appendingPathComponent(".git").path)
        if case .detached(let hash) = snapshot.head { #expect(hash.count >= 7) } else { Issue.record("Linked HEAD must remain detached") }
    }

    @Test func untrackedDisappearedAndDeletedFilesHaveHonestStates() async throws {
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        let untracked = fixture.a.appendingPathComponent("untracked")
        try Data("private new text".utf8).write(to: untracked)
        #expect(try await service.snapshot(at: fixture.a.path).changes.contains { $0.path == "untracked" && $0.untracked })
        await #expect(throws: RepositoryProblem.invalidRequest) { _ = try await service.diff(at: fixture.a.path, path: "untracked", side: .unstaged) }
        try FileManager.default.removeItem(at: untracked)
        await #expect(throws: RepositoryProblem.changed) { _ = try await service.diff(at: fixture.a.path, path: "untracked", side: .unstaged) }
        try FileManager.default.removeItem(at: fixture.a.appendingPathComponent("tracked.txt"))
        #expect(try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged).text.contains("deleted file mode"))
    }

    @Test func renameKeepsBothPathsAndBothDiffSides() async throws {
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        let destination = "renamed 雪\n.txt"
        try fixture.git(["mv", "--", "tracked.txt", destination])
        try Data("after-rename\n".utf8).write(to: fixture.a.appendingPathComponent(destination))
        let snapshot = try await service.snapshot(at: fixture.a.path), change = try #require(snapshot.changes.first)
        #expect(change.path == destination && change.originalPath == "tracked.txt" && change.staged && change.unstaged)
        #expect(try await service.diff(at: fixture.a.path, path: destination, side: .staged).text.contains("rename from tracked.txt"))
        #expect(try await service.diff(at: fixture.a.path, path: destination, side: .unstaged).text.contains("+after-rename"))
    }

    @Test func binaryAndEscapedLargeTextStayWithinBothBudgets() async throws {
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        let file = fixture.a.appendingPathComponent("tracked.txt")
        try Data([0, 1, 2, 255]).write(to: file)
        #expect(try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged).isBinary)
        try Data((String(repeating: "x", count: 320_000) + "\n").utf8).write(to: file)
        let large = try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged)
        #expect(large.isTruncated && large.text.utf8.count <= 262_144)
        try Data((String(repeating: "\u{1}", count: 160_000) + "\n").utf8).write(to: file)
        let escaped = try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged)
        #expect(escaped.isTruncated && !escaped.isBinary)
        #expect(try JSONEncoder().encode(escaped).count <= 393_216)
    }

    @Test func escapedStatusBodyCannotBecomeAnOversizedWireMessage() async throws {
        let fixture = try GitRepositoryFixture()
        let executable = try fixture.script(#"""
        import os,sys
        if 'status' in sys.argv:
         for i in range(500): os.write(1,b'?? '+b'\x01'*160+str(i).encode()+b'\0')
         sys.exit(0)
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """#)
        await #expect(throws: RepositoryProblem.tooLarge) { _ = try await service(fixture, executable: executable).snapshot(at: fixture.a.path) }
    }

    @Test func inheritedEnvironmentCannotRetargetAnyServiceStage() async throws {
        let fixture = try GitRepositoryFixture()
        try Data("changed-a\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt"))
        try Data("changed-b\n".utf8).write(to: fixture.b.appendingPathComponent("tracked.txt"))
        let before = try fixture.fingerprintB(), index = try Data(contentsOf: fixture.a.appendingPathComponent(".git/index"))
        for environment in fixture.conflictingEnvironments() {
            let service = RepositoryService(runner: GitCommandRunner(environment: environment))
            let snapshot = try await service.snapshot(at: fixture.a.path)
            #expect(snapshot.worktreeRoot == fixture.a.path && snapshot.commonDirectory == fixture.a.appendingPathComponent(".git").path)
            let diff = try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged)
            #expect(diff.text.contains("changed-a") && !diff.text.contains("changed-b"))
        }
        #expect(try fixture.fingerprintB() == before)
        #expect(try Data(contentsOf: fixture.a.appendingPathComponent(".git/index")) == index)
    }

    @Test(arguments: ["GIT_GLOB_PATHSPECS", "GIT_ICASE_PATHSPECS"])
    func inheritedMatchingModesCannotOverrideLiteralReads(_ mode: String) async throws {
        let fixture = try GitRepositoryFixture()
        try Data("literal-only\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt"))
        let runner = GitCommandRunner(environment: fixture.environment.merging([mode: "1"]) { _, new in new })
        #expect(try await RepositoryService(runner: runner).diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged).text.contains("literal-only"))
    }

    @Test func externalDiffTextconvAndFsmonitorCannotRun() async throws {
        let fixture = try GitRepositoryFixture(), sentinel = fixture.root.appendingPathComponent("must-not-run")
        let executable = try fixture.script("import sys\nopen(\(String(reflecting: sentinel.path)),'a').write('executed')\nprint('unsafe')")
        let command = "'" + executable.path + "'"
        try fixture.git(["config", "diff.external", command]); try fixture.git(["config", "diff.fixture.textconv", command])
        try fixture.git(["config", "diff.fixture.command", command]); try fixture.git(["config", "core.fsmonitor", command])
        try Data("*.txt diff=fixture\n".utf8).write(to: fixture.a.appendingPathComponent(".gitattributes"))
        try Data("safe-native-diff\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt"))
        let service = service(fixture)
        _ = try await service.snapshot(at: fixture.a.path)
        #expect(try await service.diff(at: fixture.a.path, path: "tracked.txt", side: .unstaged).text.contains("safe-native-diff"))
        #expect(!FileManager.default.fileExists(atPath: sentinel.path))
    }

    @Test func conflictsAndSubmoduleDirtinessStayVisible() async throws {
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        try fixture.git(["checkout", "-qb", "other"])
        try Data("other\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt")); try fixture.git(["add", "tracked.txt"]); try commit(fixture)
        try fixture.git(["checkout", "-q", "fixture"])
        try Data("fixture\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt")); try fixture.git(["add", "tracked.txt"]); try commit(fixture)
        #expect(throws: (any Error).self) { try fixture.git(["merge", "other"]) }
        #expect(try await service.snapshot(at: fixture.a.path).changes.contains { $0.path == "tracked.txt" && $0.conflicted })
        try fixture.git(["merge", "--abort"])
        try fixture.git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", fixture.b.path, "module"])
        try fixture.git(["add", ".gitmodules", "module"]); try commit(fixture)
        try Data("dirty-submodule\n".utf8).write(to: fixture.a.appendingPathComponent("module/tracked.txt"))
        let snapshot = try await service.snapshot(at: fixture.a.path)
        #expect(snapshot.changes.contains { $0.path == "module" && $0.unstaged })
        #expect(!snapshot.changes.contains { $0.path == "module/tracked.txt" })
    }

    @Test func nonRepositoryAndUnsafePathsFailExplicitly() async throws {
        let fixture = try GitRepositoryFixture(), service = service(fixture)
        await #expect(throws: RepositoryProblem.notRepository) { _ = try await service.snapshot(at: fixture.root.path) }
        for path in ["/etc/passwd", "../tracked.txt", "a/../tracked.txt", "./tracked.txt", "tracked.txt\0suffix"] {
            await #expect(throws: RepositoryProblem.invalidRequest) { _ = try await service.diff(at: fixture.a.path, path: path, side: .unstaged) }
        }
    }
}
#endif
