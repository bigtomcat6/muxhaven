#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(HeavyTestWork(), .serialized, .timeLimit(.minutes(1)))
struct GitCommandRunnerTests {
    @Test func argumentsRemainLiteralAndStdinIsClosed() async throws {
        let fixture = try GitRepositoryFixture()
        let executable = try fixture.script("import sys,json\nassert sys.stdin.buffer.read() == b''\nprint(json.dumps(sys.argv[1:]))")
        let sentinel = fixture.root.appendingPathComponent("must-not-exist")
        let arguments = ["$(touch \(sentinel.path))", "`touch \(sentinel.path)`", "-leading", ":(glob)*", "space ' 雪\nname"]
        let runner = GitCommandRunner(executable: executable, environment: fixture.environment)
        let result = try await runner.run(directory: fixture.a, arguments: arguments, timeout: .seconds(5), maximumOutputBytes: 4096)
        #expect(try JSONDecoder().decode([String].self, from: result.stdout) == arguments)
        #expect(result.exitCode == 0 && result.stderr.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sentinel.path))
    }

    @Test func drainsBothPipesWithoutWaitingForTheOtherToClose() async throws {
        let fixture = try GitRepositoryFixture()
        let executable = try fixture.script("import os\nfor _ in range(16):\n os.write(1,b'o'*65536)\n os.write(2,b'e'*1024)")
        let runner = GitCommandRunner(executable: executable, environment: fixture.environment)
        let result = try await runner.run(directory: fixture.a, arguments: [], timeout: .seconds(5), maximumOutputBytes: 2_097_152)
        #expect(result.stdout.count == 1_048_576)
        #expect(result.stderr.count == 16_384)
        #expect(result.exitCode == 0)
    }

    @Test func nonzeroExitKeepsSeparateBoundedDiagnostics() async throws {
        let fixture = try GitRepositoryFixture()
        let executable = try fixture.script("import os,sys\nos.write(1,b'out')\nos.write(2,b'err')\nsys.exit(7)")
        let result = try await GitCommandRunner(executable: executable, environment: fixture.environment)
            .run(directory: fixture.a, arguments: [], timeout: .seconds(5), maximumOutputBytes: 100)
        #expect(result.exitCode == 7 && result.stdout == Data("out".utf8) && result.stderr == Data("err".utf8))
    }

    @Test(arguments: [false, true]) func outputLimitsStopAndReapTheOwnedChild(stderr: Bool) async throws {
        let fixture = try GitRepositoryFixture()
        let pidFile = fixture.root.appendingPathComponent("pid")
        let executable = try fixture.script("import os,time\nopen(\(String(reflecting: pidFile.path)),'w').write(str(os.getpid()))\nwhile True: os.write(\(stderr ? 2 : 1), b'x'*65536)")
        let runner = GitCommandRunner(executable: executable, environment: fixture.environment)
        await #expect(throws: RepositoryProblem.tooLarge) {
            _ = try await runner.run(directory: fixture.a, arguments: [], timeout: .seconds(5), maximumOutputBytes: 1024)
        }
        try assertReaped(pidFile)
    }

    @Test func deadlineStopsAChildThatIgnoresTermination() async throws {
        let fixture = try GitRepositoryFixture(), pidFile = fixture.root.appendingPathComponent("pid")
        let executable = try fixture.script("import os,time,signal\nsignal.signal(signal.SIGTERM,signal.SIG_IGN)\nopen(\(String(reflecting: pidFile.path)),'w').write(str(os.getpid()))\nwhile True: time.sleep(.1)")
        let runner = GitCommandRunner(executable: executable, environment: fixture.environment)
        await #expect(throws: RepositoryProblem.timedOut) {
            _ = try await runner.run(directory: fixture.a, arguments: [], timeout: .seconds(1), maximumOutputBytes: 1024)
        }
        try assertReaped(pidFile)
    }

    @Test func cancellationWaitsForOwnedChildAndPipeCleanup() async throws {
        let fixture = try GitRepositoryFixture(), pidFile = fixture.root.appendingPathComponent("pid")
        let executable = try fixture.script("import os,time,sys\nif sys.argv[1:] == ['probe']: print('ready'); sys.exit(0)\nopen(\(String(reflecting: pidFile.path)),'w').write(str(os.getpid()))\nwhile True: time.sleep(.1)")
        let runner = GitCommandRunner(executable: executable, environment: fixture.environment)
        let task = Task { try await runner.run(directory: fixture.a, arguments: [], timeout: .seconds(5), maximumOutputBytes: 1024) }
        defer { task.cancel() }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: pidFile.path) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(FileManager.default.fileExists(atPath: pidFile.path))
        task.cancel()
        await #expect(throws: RepositoryProblem.cancelled) { _ = try await task.value }
        try assertReaped(pidFile)
        // A fresh read proves the service slot was released after cleanup.
        let result = try await runner.run(directory: fixture.a, arguments: ["probe"], timeout: .seconds(5), maximumOutputBytes: 1024)
        #expect(result.stdout == Data("ready\n".utf8))
    }

    @Test func twoChildrenAndSixteenQueuedReadsAreTheWholeAdmissionBudget() async throws {
        let fixture = try GitRepositoryFixture(), gate = fixture.root.appendingPathComponent("release"), events = fixture.root.appendingPathComponent("events")
        let executable = try fixture.script("""
        import os,time,fcntl
        def event(value):
         with open(\(String(reflecting: events.path)),'a') as f:
          fcntl.flock(f,fcntl.LOCK_EX); f.write(value+'\\n'); f.flush()
        event('+')
        while not os.path.exists(\(String(reflecting: gate.path))): time.sleep(.01)
        time.sleep(.05)
        event('-')
        """)
        let runner = GitCommandRunner(executable: executable, environment: fixture.environment)
        let directory = fixture.a
        var results: [RepositoryProblem?] = []
        await withTaskGroup(of: RepositoryProblem?.self) { group in
            for _ in 0..<25 { group.addTask {
                do { _ = try await runner.run(directory: directory, arguments: [], timeout: .seconds(5), maximumOutputBytes: 1024); return nil }
                catch { return error as? RepositoryProblem ?? .invalidRequest }
            } }
            for _ in 0..<7 { results.append(await group.next()!) }
            #expect(results.allSatisfy { $0 == .busy })
            do { try Data().write(to: gate) } catch { Issue.record(error) }
            for await result in group { results.append(result) }
        }
        #expect(results.filter { $0 == .busy }.count == 7)
        #expect(results.filter { $0 == nil }.count == 18)
        let lines = try String(contentsOf: events, encoding: .utf8).split(separator: "\n")
        var current = 0, peak = 0
        for line in lines { current += line == "+" ? 1 : -1; peak = max(peak, current) }
        #expect(peak == 2 && current == 0)
    }

    @Test func inheritedRepositoryEnvironmentCannotRetargetCommand() async throws {
        let fixture = try GitRepositoryFixture()
        try Data("changed-a\n".utf8).write(to: fixture.a.appendingPathComponent("tracked.txt"))
        try Data("changed-b\n".utf8).write(to: fixture.b.appendingPathComponent("tracked.txt"))
        try Data().write(to: fixture.a.appendingPathComponent("only-a.txt"))
        try Data().write(to: fixture.b.appendingPathComponent("only-b.txt"))
        let before = try fixture.fingerprintB()
        for environment in fixture.conflictingEnvironments() {
            let runner = GitCommandRunner(environment: environment)
            let root = try await runner.run(directory: fixture.a, arguments: ["rev-parse", "--show-toplevel"], timeout: .seconds(5), maximumOutputBytes: 4096)
            #expect(String(decoding: root.stdout, as: UTF8.self) == fixture.a.path + "\n")
            let status = try await runner.run(directory: fixture.a, arguments: ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"], timeout: .seconds(5), maximumOutputBytes: 4096)
            #expect(String(decoding: status.stdout, as: UTF8.self).contains("only-a.txt"))
            #expect(!String(decoding: status.stdout, as: UTF8.self).contains("only-b.txt"))
            let diff = try await runner.run(directory: fixture.a, arguments: ["diff", "--no-ext-diff", "--no-textconv", "--no-color"], timeout: .seconds(5), maximumOutputBytes: 4096)
            #expect(String(decoding: diff.stdout, as: UTF8.self).contains("changed-a"))
            #expect(!String(decoding: diff.stdout, as: UTF8.self).contains("changed-b"))
        }
        #expect(try fixture.fingerprintB() == before)
    }

    private func assertReaped(_ file: URL) throws {
        let pid = try #require(Int32(String(contentsOf: file, encoding: .utf8)))
        var status: Int32 = 0
        #expect(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }
}
#endif
