import Foundation
import MuxHavenCore
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import MuxHavenHost

// Real login-shell startup fixtures compete for the same machine resources.
// Explicit concurrent-flight tests below still exercise production sharing.
@Suite(.serialized)
struct HarnessLocatorTests {
    private final class Time: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { lock.withLock { instant } }
        func advance(_ duration: Duration) { lock.withLock { instant += duration } }
    }
    private final class Fixture {
        let root: URL
        let shell: URL
        let executable: URL
        let calls: URL
        init(body: String = "printf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"") throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("locator '雪-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            shell = root.appendingPathComponent("fake-shell")
            executable = root.appendingPathComponent("agent '雪")
            calls = root.appendingPathComponent("calls")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            try Data(("#!/bin/sh\nroot=${0%/*}\nprintf '%s\\n' \"$*\" >> \"$root/calls\"\nprintf '%s\\n' $$ > \"$root/pid\" && : > \"$root/ready\"\n" + body + "\n").utf8).write(to: shell)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        }
        var count: Int { ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").count }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @Test func locatorFindsExecutableThroughLoginShell() async throws {
        let f = try Fixture()
        let locator = HarnessLocator(shell: f.shell.path)
        #expect(await locator.locate(.claudeCode) == f.executable)
        #expect(try String(contentsOf: f.calls, encoding: .utf8).hasPrefix("-l -i -c if _muxhaven_path=$(command -v claude);"))
    }

    @Test func locatorCachesFor60Seconds() async throws {
        let f = try Fixture()
        let time = Time()
        let locator = HarnessLocator(shell: f.shell.path, environment: [:], now: time.now)
        #expect(await locator.locate(.codexCLI) == f.executable)
        time.advance(.seconds(59))
        #expect(await locator.locate(.codexCLI) == f.executable)
        #expect(f.count == 1)
        time.advance(.seconds(1))
        #expect(await locator.locate(.codexCLI) == f.executable)
        #expect(f.count == 2)
    }

    @Test func slowButFiniteLoginInitializationStillFindsInstalledTool() async throws {
        let f = try Fixture(body: "/bin/sleep 6; printf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"")
        let locator = HarnessLocator(shell: f.shell.path, environment: [:])
        #expect(await locator.locate(.opencode) == f.executable)
        try expectReaped(f)
    }

    @Test func failedShellInitializationIsRetriedWithoutNegativeCache() async throws {
        let f = try Fixture(body: "if [ ! -e \"$root/failed\" ]; then : > \"$root/failed\"; exit 1; fi\nprintf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"")
        let locator = HarnessLocator(shell: f.shell.path, environment: [:])
        #expect(await locator.locate(.opencode) == nil)
        #expect(await locator.locate(.opencode) == f.executable)
        #expect(f.count == 2)
    }

    @Test func hostDoesNotReportShellFailureAsToolNotInstalled() async throws {
        let f = try Fixture(body: "exit 1")
        let host = LocalTerminalHost()
        do {
            _ = try await host.create(TerminalLaunchSpec(executable: f.shell.path, workingDirectory: f.root.path,
                                                       title: "fixture", harness: .opencode,
                                                       startup: HarnessStartup(harness: .opencode)))
            Issue.record("Failed shell initialization unexpectedly created a terminal")
        } catch TerminalHostError.launchFailed(let reason) {
            #expect(reason.contains("shell exited"))
            #expect(!reason.contains("not found"))
        }
        await host.shutdown()
    }

    @Test func locatorReturnsNilWhenMissingAndCachesNil() async throws {
        let f = try Fixture(body: "printf '\\n__MUXHAVEN_MISSING__\\n'")
        let time = Time()
        let locator = HarnessLocator(shell: f.shell.path, environment: [:], now: time.now)
        #expect(await locator.locate(.opencode) == nil)
        time.advance(.seconds(59))
        #expect(await locator.locate(.opencode) == nil)
        #expect(f.count == 1)
        time.advance(.seconds(1))
        #expect(await locator.locate(.opencode) == nil)
        #expect(f.count == 2)
    }

    @Test func concurrentLookupsShareOneFlightAndExpiration() async throws {
        let f = try Fixture(body: "/bin/sleep 0.1; printf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"")
        let locator = HarnessLocator(shell: f.shell.path, cacheLifetime: .milliseconds(50))
        let urls = await withTaskGroup(of: URL?.self) { group in
            for _ in 0..<20 { group.addTask { await locator.locate(.opencode) } }
            var values: [URL?] = []
            for await value in group { values.append(value) }
            return values
        }
        #expect(urls.allSatisfy { $0 == f.executable })
        #expect(f.count == 1)
        try await Task.sleep(for: .milliseconds(70))
        #expect(await locator.locate(.opencode) == f.executable)
        #expect(f.count == 2)
    }

    @Test(arguments: [
        "printf '__MUXHAVEN_PATH__relative\\n'",
        "printf '__MUXHAVEN_PATH__/bin/sh\\n__MUXHAVEN_PATH__/bin/sh\\n'",
        "printf '__MUXHAVEN_PATH__/tmp/no-such-agent\\n'",
        "printf '__MUXHAVEN_PATH__/tmp\\n'",
        "printf '__MUXHAVEN_PATH__/bin/sh\\000bad\\n'",
        "printf '__MUXHAVEN_PATH__/bin/sh\\n'; exit 1",
        "printf '__MUXHAVEN_PATH__/bin/./sh\\n'",
        "printf '__MUXHAVEN_PATH__/bin/../bin/sh\\n'",
        "printf '__MUXHAVEN_PATH__/bin/sh\\r\\n'",
        "printf '__MUXHAVEN_PATH__%s\\n' \"$root/calls\"",
        "printf '__MUXHAVEN_PATH__\\n'",
        "printf '__MUXHAVEN_PATH__/bin/sh\\n__MUXHAVEN_PATH__\\n'",
        "printf '__MUXHAVEN_PATH__/bin/sh\\n__MUXHAVEN_PATH__relative\\n'",
        "printf '/bin/sh\\n'",
        "printf 'prefix__MUXHAVEN_PATH__/bin/sh\\n__MUXHAVEN_PATHX__/bin/sh\\n'",
        "printf '__MUXHAVEN_PATH__/bin/sh'",
        "printf '__MUXHAVEN_PATH__/bin/sh\\377\\n'",
    ])
    func rejectsInvalidResolution(body: String) async throws {
        let f = try Fixture(body: body)
        #expect(await HarnessLocator(shell: f.shell.path).locate(.claudeCode) == nil)
    }

    @Test(arguments: ["", "banner\\n/bin/sh\\n", "unterminated banner", "\\377\\n", "prefix__MUXHAVEN_PATH__/bin/sh\\n__MUXHAVEN_PATHX__/bin/sh\\n"])
    func readsOnlyUniqueMarkerLine(noise: String) async throws {
        let f = try Fixture(body: "printf '\(noise)'; printf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"; printf 'logout noise'")
        #expect(await HarnessLocator(shell: f.shell.path, environment: [:]).locate(.codexCLI) == f.executable)
    }

    @Test(arguments: [16_384, 16_385])
    func markerOutputCapIncludesStartupNoise(byteCount: Int) async throws {
        let f = try Fixture()
        let answer = "\n__MUXHAVEN_PATH__\(f.executable.path)\n"
        let noise = String(repeating: "x", count: byteCount - answer.utf8.count)
        try Data(("#!/bin/sh\nprintf '%s' '" + noise + "'\nprintf '\\n__MUXHAVEN_PATH__%s\\n' \"${0%/*}/agent '雪\"\n").utf8).write(to: f.shell)
        let result = await HarnessLocator(shell: f.shell.path, environment: [:]).locate(.codexCLI)
        #expect(result == (byteCount == 16_384 ? f.executable : nil))
    }

    #if os(macOS)
    private func realZshFixture(startup: String = "printf 'startup banner\\n/bin/sh\\nprefix__MUXHAVEN_PATH__/bin/sh\\n__MUXHAVEN_PATHX__/bin/sh\\nunterminated noise'") throws -> Fixture {
        let f = try Fixture()
        let bin = f.root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("codex"), withDestinationURL: f.executable)
        try Data("#!/bin/sh\n: > \"${0%/*}/../invoked\"\nexit 99\n".utf8).write(to: f.executable)
        for name in [".zshenv", ".zlogout"] { try Data().write(to: f.root.appendingPathComponent(name)) }
        try Data("export PATH=/usr/bin:/bin\n".utf8).write(to: f.root.appendingPathComponent(".zprofile"))
        try Data(("printf '%s\\n' $$ > \"$HOME/pid\" && : > \"$HOME/ready\"\nexport PATH=\"$HOME/bin\"\n" + startup + "\n").utf8).write(to: f.root.appendingPathComponent(".zshrc"))
        return f
    }

    private func realZshLocator(_ f: Fixture) -> HarnessLocator {
        HarnessLocator(shell: "/bin/zsh", environment: ["HOME": f.root.path, "ZDOTDIR": f.root.path, "PATH": "/usr/bin:/bin", "TERM": "dumb"])
    }

    @Test func realZshFindsPathAddedOnlyInZshrcDespiteStartupNoise() async throws {
        let f = try realZshFixture()
        #expect(await realZshLocator(f).locate(.codexCLI) == f.root.appendingPathComponent("bin/codex"))
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("invoked").path))
        try expectReaped(f)
    }

    @Test func realZshMissingToolReturnsNilDespitePathLikeNoise() async throws {
        let f = try realZshFixture()
        #expect(await realZshLocator(f).locate(.opencode) == nil)
    }

    @Test func realZshStartupHangIsBoundedAndClassified() async throws {
        let f = try realZshFixture(startup: "trap '' TERM; while kill -0 $PPID 2>/dev/null; do :; done")
        let start = ContinuousClock.now
        let locator = HarnessLocator(shell: "/bin/zsh", environment: ["HOME": f.root.path, "ZDOTDIR": f.root.path], timeout: .milliseconds(200))
        #expect(await locator.resolution(for: .codexCLI) == .failed(.timedOut))
        #expect(ContinuousClock.now - start >= .milliseconds(200))
        #expect(ContinuousClock.now - start < .seconds(3))
        try expectReaped(f)
    }

    @Test func realZshStartupCancellationReapsOwnedChild() async throws {
        let f = try realZshFixture(startup: "while kill -0 $PPID 2>/dev/null; do :; done")
        let locator = realZshLocator(f)
        let task = Task { await locator.locate(.codexCLI) }
        try await waitForReady(f, task: task)
        let start = ContinuousClock.now
        task.cancel()
        #expect(await task.value == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
        try expectReaped(f)
    }

    @Test func realZshStartupOverflowReapsOwnedChild() async throws {
        let f = try realZshFixture(startup: "while :; do printf '1234567890123456789012345678901234567890'; done")
        let start = ContinuousClock.now
        #expect(await realZshLocator(f).locate(.codexCLI) == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
        try expectReaped(f)
    }

    @Test func realZshStartupHasNullStdinAndDiscardedStderr() async throws {
        let f = try realZshFixture(startup: "if read -r input; then exit 99; fi\nprintf '__MUXHAVEN_PATH__/bin/sh\\n' >&2\nprintf 'unterminated stdout'")
        #expect(await realZshLocator(f).locate(.codexCLI) == f.root.appendingPathComponent("bin/codex"))
        try expectReaped(f)
    }
    #endif

    @Test func shellKindDoesNotRunCommandLookup() async throws {
        let f = try Fixture()
        #expect(await HarnessLocator(shell: f.shell.path).locate(.shell) == f.shell)
        #expect(f.count == 0)
    }

    @Test func deadlineKillsOwnedShellAndAllowsImmediateRetry() async throws {
        let f = try Fixture(body: "trap '' TERM; while kill -0 $PPID 2>/dev/null; do :; done")
        let start = ContinuousClock.now
        let locator = HarnessLocator(shell: f.shell.path, environment: [:], timeout: .seconds(2))
        let lookup = Task { await locator.resolution(for: .claudeCode) }
        try await waitForReady(f, task: lookup)
        #expect(await lookup.value == .failed(.timedOut))
        #expect(ContinuousClock.now - start >= .seconds(2))
        #expect(ContinuousClock.now - start < .seconds(5))
        try expectReaped(f)
        try Data("#!/bin/sh\nroot=${0%/*}\nprintf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"\n".utf8).write(to: f.shell)
        #expect(await locator.locate(.claudeCode) == f.executable)
    }

    @Test func cancellationAndOversizedOutputAreBounded() async throws {
        for body in ["while kill -0 $PPID 2>/dev/null; do :; done", "while :; do printf '1234567890123456789012345678901234567890'; done"] {
            let f = try Fixture(body: body)
            let locator = HarnessLocator(shell: f.shell.path)
            let task = Task { await locator.locate(.claudeCode) }
            try await waitForReady(f, task: task)
            let start = ContinuousClock.now
            task.cancel()
            #expect(await task.value == nil)
            #expect(ContinuousClock.now - start < .seconds(2))
            try expectReaped(f)
        }
    }

    @Test func cancellationBeforeLookupDoesNotSpawnChild() async throws {
        let f = try Fixture(body: "while kill -0 $PPID 2>/dev/null; do :; done")
        let locator = HarnessLocator(shell: f.shell.path)
        let start = ContinuousClock.now
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await locator.locate(.claudeCode)
        }
        #expect(await task.value == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(f.count == 0)
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("pid").path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIBDISPATCH_COOPERATIVE_POOL_STRICT"] == "1"))
    func runningLookupDoesNotBlockCooperativeProgress() async throws {
        let f = try Fixture(body: "exec /bin/sleep 30")
        let locator = HarnessLocator(shell: f.shell.path, environment: [:], timeout: .seconds(5))
        let lookup = Task { await locator.resolution(for: .codexCLI) }
        defer { lookup.cancel() }
        try await waitForReady(f, task: lookup)
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(50))
        // Also run with LIBDISPATCH_COOPERATIVE_POOL_STRICT=1: a detached Task is
        // still a cooperative worker and must not poll a child synchronously.
        #expect(ContinuousClock.now - start < .seconds(2))
        lookup.cancel()
        #expect(await lookup.value == .failed(.cancelled))
        try expectReaped(f)
    }

    @Test func oversizedOutputStopsWithoutCancellation() async throws {
        let f = try Fixture(body: "while :; do printf '1234567890123456789012345678901234567890'; done")
        let start = ContinuousClock.now
        #expect(await HarnessLocator(shell: f.shell.path).locate(.codexCLI) == nil)
        #expect(ContinuousClock.now - start < .seconds(2))
        try expectReaped(f)
    }

    @Test(.timeLimit(.minutes(1)))
    func blockedLookupsDoNotStarveTheCooperativeExecutor() async throws {
        // Login-shell discovery blocks on its child (non-blocking read polling plus a blocking
        // reap). If that loop runs on a Swift cooperative thread, one lookup per core occupies the
        // whole executor, so unrelated monitor, ingress and test tasks never start; that read as
        // 2 s readiness and routing failures. The blocking work must leave the executor free.
        let count = ProcessInfo.processInfo.activeProcessorCount
        let fixtures = try (0..<count).map { _ in try GatedFixture() }
        let pids = fixtures.map(\.pid)
        // Create and measure away from the test task, as a terminal's own serial queue would. A
        // Dispatch thread is required: with the defect the test task itself cannot be resumed until
        // the blocked resolvers release their cooperative threads.
        typealias Probe = (lookups: [Task<URL?, Never>], parked: Int, unrelated: Bool)
        let probe = await withCheckedContinuation { (continuation: CheckedContinuation<Probe, Never>) in
            DispatchQueue.global().async {
                let lookups = fixtures.map { fixture in
                    let locator = HarnessLocator(shell: fixture.shell.path, environment: ["HOME": fixture.root.path])
                    return Task.detached { await locator.locate(.claudeCode) }
                }
                let parkedDeadline = ContinuousClock.now + .seconds(5)
                while !pids.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }), ContinuousClock.now < parkedDeadline {
                    usleep(5_000)
                }
                // Without every lookup inside the blocking resolver the measurement proves nothing.
                let parked = pids.count { FileManager.default.fileExists(atPath: $0.path) }
                // Every lookup now sits inside the blocking resolver; unrelated work must still run.
                let entered = DispatchSemaphore(value: 0)
                Task.detached { entered.signal() }
                let unrelated = entered.wait(timeout: .now() + 2) == .success
                // Release before cancelling: a parked child must exit for its lookup to return.
                for fixture in fixtures { fixture.release() }
                lookups.forEach { $0.cancel() }
                continuation.resume(returning: (lookups, parked, unrelated))
            }
        }
        // Join every owned lookup before the test resumes, returns or drops its fixtures. Otherwise
        // resolver work and its child shell would outlive the test, and a later cleanup of a reused
        // PID could signal an unrelated process. The resolver's own deadline bounds a fixture that
        // was never released, so this join cannot wait forever.
        for lookup in probe.lookups { _ = await lookup.value }
        // Every child that published its PID must now be reaped: the resolver kills and reaps on
        // cancellation and on its deadline. This is the leak check for the fixture children.
        for pid in pids where FileManager.default.fileExists(atPath: pid.path) {
            let text = try String(contentsOf: pid, encoding: .utf8)
            let child = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
            var status: Int32 = 0
            #expect(waitpid(child, &status, WNOHANG) == -1)
            #expect(errno == ECHILD)
        }
        try #require(probe.parked == count, "Only \(probe.parked)/\(count) login-shell lookups reached their gated child")
        #expect(probe.unrelated, "An unrelated task could not start while \(count) login-shell lookups were blocked")
    }

    /// A login shell that publishes its PID, then parks until the fixture is released.
    private final class GatedFixture {
        let root: URL
        let shell: URL
        let pid: URL
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("gated '雪-" + UUID().uuidString)
            shell = root.appendingPathComponent("fake-shell")
            pid = root.appendingPathComponent("pid")
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                // The child keeps its own writer on the gate open, so the test's release write can
                // never race the child's open or be lost as EOF. The PID is published only after
                // the gate is open, so a visible PID means the release write will find a reader.
                // That writer also means EOF never comes, so the read is timed: a child orphaned by
                // a test process that died mid-test must not park forever.
                let script = """
                #!/bin/sh
                root=${0%/*}
                mkfifo "$root/gate"
                exec 3<> "$root/gate"
                printf '%s\\n' $$ > "$root/pid"
                read -r -t 60 released <&3
                printf '\\n__MUXHAVEN_PATH__%s\\n' "$root/agent"
                """
                try Data(script.utf8).write(to: shell)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
                let agent = root.appendingPathComponent("agent")
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: agent)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agent.path)
            } catch {
                // A throwing initializer does not run `deinit`, so remove the half-built fixture here.
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }
        /// Unblocks the gated read. Safe to call twice and after the child has already exited.
        func release() {
            let descriptor = open(root.appendingPathComponent("gate").path, O_WRONLY | O_NONBLOCK)
            if descriptor >= 0 { _ = write(descriptor, "x\n", 2); close(descriptor) }
        }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @Test func shortPathUsesOnlyTheSpecifiedLoginShell() async throws {
        let f = try Fixture(body: "[ \"$HOME\" = \"$root\" ] && [ \"$PATH\" = /synthetic-short-path ] && printf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"")
        let locator = HarnessLocator(shell: f.shell.path, environment: ["HOME": f.root.path, "PATH": "/synthetic-short-path"])
        #expect(await locator.locate(.opencode) == f.executable)
        #expect(try String(contentsOf: f.calls, encoding: .utf8).hasPrefix("-l -i -c if _muxhaven_path=$(command -v opencode);"))
    }

    @Test func cancellingSharedFlightFailsClosedWithoutNegativeCache() async throws {
        let f = try Fixture(body: "while kill -0 $PPID 2>/dev/null; do :; done")
        let locator = HarnessLocator(shell: f.shell.path)
        let first = Task { await locator.locate(.claudeCode) }
        try await waitForReady(f, task: first)
        let second = Task { await locator.locate(.claudeCode) }
        try await Task.sleep(for: .milliseconds(50))
        first.cancel()
        #expect(await first.value == nil)
        #expect(await second.value == nil)
        #expect(f.count == 1)
        try expectReaped(f)
        try Data("#!/bin/sh\nroot=${0%/*}\nprintf '\\n__MUXHAVEN_PATH__%s\\n' \"$root/agent '雪\"\n".utf8).write(to: f.shell)
        #expect(await locator.locate(.claudeCode) == f.executable)
    }

    @Test(arguments: [
        ("exit 1", HarnessLocator.Failure.shellExited),
        ("printf 'no protocol response\\n'", .invalidResponse),
        ("printf '__MUXHAVEN_PATH__/bin/sh\\n__MUXHAVEN_MISSING__\\n'", .invalidResponse),
        ("printf '__MUXHAVEN_MISSING__extra\\n'", .invalidResponse),
        ("printf '__MUXHAVEN_PATH__\\n'", .invalidResponse),
        ("while :; do printf '1234567890123456789012345678901234567890'; done", .outputLimit),
    ])
    func transientFailuresAreClassifiedAndNeverCached(body: String, failure: HarnessLocator.Failure) async throws {
        let f = try Fixture(body: body)
        let locator = HarnessLocator(shell: f.shell.path, environment: [:])
        #expect(await locator.resolution(for: .opencode) == .failed(failure))
        #expect(await locator.resolution(for: .opencode) == .failed(failure))
        #expect(f.count == 2)
        try expectReaped(f)
    }

    private func waitForReady<Value: Sendable>(_ f: Fixture, task: Task<Value, Never>) async throws {
        // The child closes its PID file before publishing readiness; elapsed time proves neither.
        let ready = f.root.appendingPathComponent("ready").path
        let deadline = ContinuousClock.now + .seconds(2)
        do {
            while !FileManager.default.fileExists(atPath: ready), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath: ready), "Fixture did not publish its PID within two seconds")
        } catch {
            task.cancel()
            _ = await task.value
            throw error
        }
    }

    private func expectReaped(_ f: Fixture) throws {
        let text = try String(contentsOf: f.root.appendingPathComponent("pid"), encoding: .utf8)
        let pid = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        var status: Int32 = 0
        #expect(waitpid(pid, &status, WNOHANG) == -1)
        #expect(errno == ECHILD)
    }
}
