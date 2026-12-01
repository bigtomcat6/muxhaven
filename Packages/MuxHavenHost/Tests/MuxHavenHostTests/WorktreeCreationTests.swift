#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(HeavyTestWork(), .serialized)
struct WorktreeCreationTests {
    @Test func explicitBaseCreatesOnlyCommittedFilesAndLeavesDirtySourceUntouched() async throws {
        let f = try GitRepositoryFixture(), destination = f.root.appendingPathComponent("new 雪 ' worktree")
        let hash = String(decoding: try f.git(["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .newlines)
        try Data("dirty\n".utf8).write(to: f.a.appendingPathComponent("tracked.txt"))
        try Data("private\n".utf8).write(to: f.a.appendingPathComponent("untracked"))
        try Data("ignored\n".utf8).write(to: f.a.appendingPathComponent(".gitignore"))
        try Data("ignored bytes".utf8).write(to: f.a.appendingPathComponent("ignored"))
        let before = try f.git(["status", "--porcelain=v1", "-z", "--ignored"])
        let service = RepositoryService(runner: GitCommandRunner(environment: f.environment))
        do {
            let request = WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "feature/雪", baseCommit: hash)
            let worktree = try await service.createWorktree(request, operationID: UUID())
            #expect(worktree.path == destination.path && worktree.branch == "feature/雪" && worktree.commit == hash)
            #expect(try String(contentsOf: destination.appendingPathComponent("tracked.txt"), encoding: .utf8) == "base-a\n")
            #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("untracked").path))
            #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("ignored").path))
            #expect(try f.git(["status", "--porcelain=v1", "-z", "--ignored"]) == before)
            #expect(try String(contentsOf: f.a.appendingPathComponent("tracked.txt"), encoding: .utf8) == "dirty\n")
        } catch { await service.shutdown(); throw error }
        await service.shutdown()
    }
    @Test(arguments: ["bad ref", "-force", "@{-1}", "fixture", "missing-base", "occupied", "dangling", "missing-parent", "unwritable-parent", "unborn", "bare"])
    func invalidPreflightNeverCreatesOrOverwrites(_ mode: String) async throws {
        let f = try GitRepositoryFixture(); var source = f.a, destination = f.root.appendingPathComponent("new"), branch = "new-branch", base = "HEAD"
        switch mode {
        case "bad ref", "-force", "@{-1}", "fixture": branch = mode
        case "missing-base": base = "missing-local-commit"
        case "occupied": try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true); try Data("keep".utf8).write(to: destination.appendingPathComponent("keep"))
        case "dangling": try FileManager.default.createSymbolicLink(atPath: destination.path, withDestinationPath: f.root.appendingPathComponent("absent").path)
        case "missing-parent": destination = f.root.appendingPathComponent("absent/new")
        case "unwritable-parent":
            let parent = f.root.appendingPathComponent("read-only"); try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path); destination = parent.appendingPathComponent("new")
        case "unborn": source = f.root.appendingPathComponent("unborn"); try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true); try f.git(["init", "-q"], at: source)
        case "bare": source = f.root.appendingPathComponent("bare.git"); try f.git(["clone", "--bare", f.a.path, source.path])
        default: break
        }
        defer { if mode == "unwritable-parent" { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.deletingLastPathComponent().path) } }
        let before = try f.git(["show-ref"]), original = try Data(contentsOf: f.a.appendingPathComponent("tracked.txt"))
        let service = RepositoryService(runner: GitCommandRunner(environment: f.environment))
        let request = WorktreeCreation(sourceDirectory: source.path, destination: destination.path, newBranch: branch, baseCommit: base)
        do { _ = try await service.createWorktree(request, operationID: UUID()); Issue.record("Invalid preflight succeeded: \(mode)") }
        catch { #expect(error is RepositoryProblem) }
        #expect(try f.git(["show-ref"]) == before)
        #expect(try Data(contentsOf: f.a.appendingPathComponent("tracked.txt")) == original)
        if mode == "occupied" { #expect(try String(contentsOf: destination.appendingPathComponent("keep"), encoding: .utf8) == "keep") }
        else if mode != "dangling" { #expect(!FileManager.default.fileExists(atPath: destination.path)) }
        await service.shutdown()
    }
    @Test func inheritedRetargetingCannotRedirectPreflightOrMutation() async throws {
        let f = try GitRepositoryFixture(), before = try f.fingerprintB()
        for (index, environment) in f.conflictingEnvironments().enumerated() {
            let service = RepositoryService(runner: GitCommandRunner(environment: environment))
            let destination = f.root.appendingPathComponent("work-\(index)")
            let result = try await service.createWorktree(WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "isolated-\(index)", baseCommit: "HEAD"), operationID: UUID())
            #expect(result.branch == "isolated-\(index)")
            #expect(try String(contentsOf: destination.appendingPathComponent("tracked.txt"), encoding: .utf8) == "base-a\n")
            #expect(try f.fingerprintB() == before)
            await service.shutdown()
        }
    }
    @Test(arguments: ["destination", "branch", "parent", "source", "checkout"])
    func racesAndNativeFailurePreserveAttemptedState(_ mode: String) async throws {
        let f = try GitRepositoryFixture(), parent = f.root.appendingPathComponent("parent")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let destination = parent.appendingPathComponent("new"), log = f.root.appendingPathComponent("mutation.json")
        let source = String(reflecting: f.a.path), dest = String(reflecting: destination.path), parentText = String(reflecting: parent.path)
        let script = try f.script("""
        import os,sys,json,subprocess
        a=sys.argv[1:]
        if 'worktree' in a and 'add' in a:
         json.dump(a,open(\(String(reflecting: log.path)),'w'))
         if \(String(reflecting: mode))=='destination':
          os.mkdir(\(dest));open(\(dest)+'/keep','w').write('keep')
         if \(String(reflecting: mode))=='branch': subprocess.run(['/usr/bin/git','-C',\(source),'branch','raced'],check=True)
         if \(String(reflecting: mode))=='checkout':
          os.mkdir(\(dest));open(\(dest)+'/partial','w').write('partial');sys.exit(7)
        if 'rev-parse' in a and '--verify' in a and \(String(reflecting: mode)) in ['parent','source']:
         target=\(parentText) if \(String(reflecting: mode))=='parent' else \(source)
         os.rename(target,target+'-moved');os.mkdir(target)
        os.execv('/usr/bin/git',['/usr/bin/git']+a)
        """)
        let service = RepositoryService(runner: GitCommandRunner(executable: script, environment: f.environment))
        do { _ = try await service.createWorktree(WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "raced", baseCommit: "HEAD"), operationID: UUID()); Issue.record("Race unexpectedly succeeded") }
        catch let p as RepositoryProblem {
            if mode == "parent" || mode == "source" { #expect(p == .changed || p == .notRepository); #expect(!FileManager.default.fileExists(atPath: log.path)) }
            else { if case .partialCreation(let path, _) = p { #expect(path == destination.path) } else { Issue.record("Mutation ambiguity was hidden: \(p)") } }
        }
        if mode == "destination" { #expect(try String(contentsOf: destination.appendingPathComponent("keep"), encoding: .utf8) == "keep") }
        if mode == "checkout" { #expect(try String(contentsOf: destination.appendingPathComponent("partial"), encoding: .utf8) == "partial") }
        await service.shutdown()
    }
    @Test func exactMutationArgvPinsMovingBaseAndDuplicateIDRunsOnce() async throws {
        let f = try GitRepositoryFixture(), log = f.root.appendingPathComponent("argv.json"), destination = f.root.appendingPathComponent("new")
        let hash = String(decoding: try f.git(["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .newlines)
        try f.git(["branch", "moving", "HEAD"])
        let tree = String(decoding: try f.git(["rev-parse", "HEAD^{tree}"]), as: UTF8.self).trimmingCharacters(in: .newlines)
        let later = String(decoding: try f.git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit-tree", tree, "-p", "HEAD", "-m", "later"]), as: UTF8.self).trimmingCharacters(in: .newlines)
        let executable = try f.script("""
        import os,sys,json,subprocess
        if 'worktree' in sys.argv and 'add' in sys.argv:
         subprocess.run(['/usr/bin/git','-C',\(String(reflecting: f.a.path)),'update-ref','refs/heads/moving',\(String(reflecting: later))],check=True)
         with open(\(String(reflecting: log.path)),'a') as f: f.write(json.dumps(sys.argv[1:])+'\\n')
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """)
        let service = RepositoryService(runner: GitCommandRunner(executable: executable, environment: f.environment))
        let request = WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "literal-branch", baseCommit: "moving"), id = UUID()
        async let a = service.createWorktree(request, operationID: id); async let b = service.createWorktree(request, operationID: id)
        #expect(try await a == b)
        #expect(try await service.createWorktree(request, operationID: id).commit == hash)
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 1)
        let argv = try JSONDecoder().decode([String].self, from: Data(try #require(lines.first).utf8))
        #expect(Array(argv.suffix(7)) == ["worktree", "add", "-b", "literal-branch", "--", destination.path, hash])
        await service.shutdown()
    }
    @Test func concurrentDestinationsNeverOverwriteAndLeaveRootHeadUnchanged() async throws {
        let f = try GitRepositoryFixture(), destination = f.root.appendingPathComponent("shared-destination")
        let before = try f.git(["rev-parse", "HEAD"]), service = RepositoryService(runner: GitCommandRunner(environment: f.environment))
        let requests = ["one", "two"].map { WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: $0, baseCommit: "HEAD") }
        var successes = 0
        await withTaskGroup(of: Bool.self) { group in
            for request in requests { group.addTask { do { _ = try await service.createWorktree(request, operationID: UUID()); return true } catch { return false } } }
            for await success in group { if success { successes += 1 } }
        }
        #expect(successes == 1)
        #expect(try String(contentsOf: destination.appendingPathComponent("tracked.txt"), encoding: .utf8) == "base-a\n")
        #expect(try f.git(["rev-parse", "HEAD"]) == before)
        #expect(try await service.worktrees(at: f.a.path).count == 2)
        await service.shutdown()
    }
    @Test func sameCanonicalDestinationHasOnlyOneOwnedMutationInFlight() async throws {
        let f = try GitRepositoryFixture(), destination = f.root.appendingPathComponent("exclusive"), ready = f.root.appendingPathComponent("first-ready"), release = f.root.appendingPathComponent("first-release"), log = f.root.appendingPathComponent("invocations")
        let script = try f.script("""
        import os,sys,time
        if 'worktree' in sys.argv and 'add' in sys.argv:
         with open(\(String(reflecting: log.path)),'a') as f: f.write('mutation\\n')
         if 'first-owner' in sys.argv:
          open(\(String(reflecting: ready.path)),'w').close()
          while not os.path.exists(\(String(reflecting: release.path))): time.sleep(.005)
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """)
        let service = RepositoryService(runner: GitCommandRunner(executable: script, environment: f.environment))
        let first = Task { try await service.createWorktree(WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "first-owner", baseCommit: "HEAD"), operationID: UUID()) }
        do {
            let until = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
            try #require(FileManager.default.fileExists(atPath: ready.path))
            await #expect(throws: RepositoryProblem.busy) {
                _ = try await service.createWorktree(WorktreeCreation(sourceDirectory: f.a.path, destination: destination.resolvingSymlinksInPath().path, newBranch: "second-owner", baseCommit: "HEAD"), operationID: UUID())
            }
            #expect(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count == 1)
            try Data().write(to: release)
            #expect(try await first.value.branch == "first-owner")
            #expect(try String(contentsOf: destination.appendingPathComponent("tracked.txt"), encoding: .utf8) == "base-a\n")
        } catch { try? Data().write(to: release); _ = await first.result; await service.shutdown(); throw error }
        await service.shutdown()
    }

    @Test func nativeCheckoutHookFailureKeepsCreatedBranchAndFiles() async throws {
        let f = try GitRepositoryFixture(), hooks = f.root.appendingPathComponent("owned-hooks"), destination = f.root.appendingPathComponent("partial-native")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let hook = hooks.appendingPathComponent("post-checkout")
        try Data("#!/bin/sh\nexit 7\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        try f.git(["config", "core.hooksPath", hooks.path])
        let service = RepositoryService(runner: GitCommandRunner(environment: f.environment))
        do { _ = try await service.createWorktree(WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "partial-native", baseCommit: "HEAD"), operationID: UUID()); Issue.record("Failed native hook was hidden") }
        catch let error as RepositoryProblem { if case .partialCreation(let path, _) = error { #expect(path == destination.path) } else { Issue.record("Partial native creation was not explained") } }
        #expect(try String(contentsOf: destination.appendingPathComponent("tracked.txt"), encoding: .utf8) == "base-a\n")
        #expect(try await service.worktrees(at: f.a.path).first { $0.path == destination.path }?.branch == "partial-native")
        await service.shutdown()
    }

    @Test(arguments: [false, true])
    func cancellationCancelsPreflightButPreservesStartedCheckout(_ afterMutation: Bool) async throws {
        let f = try GitRepositoryFixture(), ready = f.root.appendingPathComponent("ready"), release = f.root.appendingPathComponent("release"), destination = f.root.appendingPathComponent("cancel-boundary")
        let script = try f.script("""
        import os,sys,time
        a=sys.argv[1:]
        if (\(afterMutation ? "True" : "False") and 'worktree' in a and 'add' in a) or (not \(afterMutation ? "True" : "False") and 'check-ref-format' in a):
         open(\(String(reflecting: ready.path)),'w').close()
         while not os.path.exists(\(String(reflecting: release.path))): time.sleep(.005)
        os.execv('/usr/bin/git',['/usr/bin/git']+a)
        """)
        let service = RepositoryService(runner: GitCommandRunner(executable: script, environment: f.environment))
        let request = WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "cancel-boundary", baseCommit: "HEAD")
        let task = Task { try await service.createWorktree(request, operationID: UUID()) }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: ready.path) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        task.cancel()
        // Let the cancellation handler own the preparing task before releasing the external gate.
        try await Task.sleep(for: .milliseconds(50))
        try Data().write(to: release)
        if afterMutation { #expect(try await task.value.branch == "cancel-boundary"); #expect(FileManager.default.fileExists(atPath: destination.path)) }
        else { await #expect(throws: RepositoryProblem.cancelled) { _ = try await task.value }; #expect(!FileManager.default.fileExists(atPath: destination.path)) }
        await service.shutdown()
    }

    @Test(.timeLimit(.minutes(2))) func mutationDeadlinePreservesPartialDirectoryAndReapsOwnedChild() async throws {
        let f = try GitRepositoryFixture(), destination = f.root.appendingPathComponent("deadline-partial"), pidFile = f.root.appendingPathComponent("mutation-pid")
        let script = try f.script("""
        import os,sys,time
        if 'worktree' in sys.argv and 'add' in sys.argv:
         os.mkdir(\(String(reflecting: destination.path)))
         open(\(String(reflecting: pidFile.path)),'w').write(str(os.getpid()))
         while True: time.sleep(.01)
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """)
        let service = RepositoryService(runner: GitCommandRunner(executable: script, environment: f.environment))
        let start = ContinuousClock.now
        do { _ = try await service.createWorktree(WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "deadline", baseCommit: "HEAD"), operationID: UUID()); Issue.record("Unbounded mutation finished successfully") }
        catch let error as RepositoryProblem { if case .partialCreation(let path, _) = error { #expect(path == destination.path) } else { Issue.record("Partial timeout was not explained") } }
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .seconds(59) && elapsed < .seconds(65))
        #expect(FileManager.default.fileExists(atPath: destination.path))
        let pid = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        var status: Int32 = 0
        #expect(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD)
        await service.shutdown()
    }

    @Test func cancellationBeforeAdmissionCreatesNothing() async throws {
        let f = try GitRepositoryFixture(), service = RepositoryService(runner: GitCommandRunner(environment: f.environment))
        let destination = f.root.appendingPathComponent("cancelled")
        let task = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await service.createWorktree(WorktreeCreation(sourceDirectory: f.a.path, destination: destination.path, newBranch: "cancelled", baseCommit: "HEAD"), operationID: UUID()) }
        await #expect(throws: RepositoryProblem.cancelled) { _ = try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path)); await service.shutdown()
    }
}
#endif
