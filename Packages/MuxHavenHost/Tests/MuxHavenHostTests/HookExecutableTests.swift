import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
import MuxHavenHost
#if canImport(Darwin)
import Darwin

@Suite(.serialized)
struct HookExecutableTests {
    private func privateDirectory() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("h4-" + UUID().uuidString.prefix(8)))
    }

    private func launchEnvironment(_ directory: URL) -> [String: String] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return ["HOME": directory.path, MuxHavenEnvironment.terminalID: UUID().uuidString,
                MuxHavenEnvironment.terminalRuntime: directory.path,
                MuxHavenEnvironment.hook: root.appendingPathComponent(".build/debug/muxhaven-hook").path]
    }

    private func query(_ arguments: [String], environment: [String: String],
                       diagnoseTiming: Bool = false) async throws -> (status: Int32, output: Data, elapsed: Duration) {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("stdout")
        try #require(FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]))
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: launchEnvironment(directory)[MuxHavenEnvironment.hook]!)
        child.arguments = arguments
        child.environment = environment.merging(["HOME": environment["HOME"] ?? directory.path]) { _, new in new }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = handle
        child.standardError = FileHandle.nullDevice
        let elapsed = try await queryElapsed(child,
            diagnoseTiming: diagnoseTiming && arguments == ["launch-args", "opencode"])
        #expect(child.terminationReason == .exit)
        return (child.terminationStatus, try Data(contentsOf: output), elapsed)
    }

    private func queryElapsed(_ child: Process,
                              diagnoseTiming: Bool = false,
                              beforeObservation: @Sendable () async throws -> Void = {}) async throws -> Duration {
        let elapsed: Duration = try await withCheckedThrowingContinuation { continuation in
            // Spawn and reap on one owned run loop, never on the cooperative executor.
            Thread.detachNewThread {
                let notificationStamp = diagnoseTiming ? ExitStamp() : nil
                let processExitStamp = diagnoseTiming ? ExitStamp() : nil
                // Recorded on the watchdog's own thread: the deadline bound belongs to the instant
                // the helper acts on the cutoff, not to this thread's later return from the reap.
                let killStamp = ExitStamp()
                let processExitQueue = diagnoseTiming ? DispatchQueue(label: "MuxHavenTests.hook-query-exit") : nil
                var processExitSource: (any DispatchSourceProcess)?
                defer { processExitSource?.cancel() }
                let observer = notificationStamp.map { stamp in
                    NotificationCenter.default.addObserver(forName: Process.didTerminateNotification,
                        object: child, queue: nil) { _ in stamp.record() }
                }
                defer { if let observer { NotificationCenter.default.removeObserver(observer) } }
                let deadline = DispatchWorkItem {
                    if child.isRunning {
                        killStamp.record()
                        kill(child.processIdentifier, SIGKILL)
                    }
                }
                let start = ContinuousClock.now
                DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(2), execute: deadline)
                defer { deadline.cancel() }
                do {
                    try child.run()
                    let runReturned = diagnoseTiming ? ContinuousClock.now : nil
                    if let processExitStamp, let processExitQueue {
                        let source = DispatchSource.makeProcessSource(identifier: child.processIdentifier,
                            eventMask: .exit, queue: processExitQueue)
                        source.setEventHandler { processExitStamp.record() }
                        processExitSource = source
                        source.activate()
                    }
                    if start.duration(to: .now) >= .seconds(2), child.isRunning {
                        killStamp.record()
                        kill(child.processIdentifier, SIGKILL)
                    }
                    child.waitUntilExit()
                    let waitReturned = ContinuousClock.now
                    let elapsed = start.duration(to: waitReturned)
                    let exitEvent = processExitStamp?.value
                    if let notificationStamp, let runReturned {
                        let notified = notificationStamp.value.map { String(describing: start.duration(to: $0)) } ?? "unavailable"
                        let processEvent = exitEvent.map { String(describing: start.duration(to: $0)) } ?? "unavailable"
                        let killed = killStamp.value.map { String(describing: start.duration(to: $0)) } ?? "watchdog-never-fired"
                        // Scheduled delivery is an upper bound, not kernel exit/reaping proof; registration can race exit.
                        print("Owned hook query phases: spawn-start=0 seconds, run-return=\(start.duration(to: runReturned)), kill-sent=\(killed), notification=\(notified), scheduled-exit-event-callback=\(processEvent), wait-return=\(elapsed)")
                    }
                    guard elapsed < .seconds(2) else {
                        throw QueryDeadlineExceeded(elapsed: elapsed,
                            killSent: killStamp.value.map { start.duration(to: $0) })
                    }
                    continuation.resume(returning: elapsed)
                } catch { continuation.resume(throwing: error) }
            }
        }
        try await beforeObservation()
        return elapsed
    }

    private struct QueryDeadlineExceeded: Error {
        let elapsed: Duration
        /// Offset at which the helper sent SIGKILL, stamped on the thread that sends it (the armed
        /// watchdog or the post-spawn fallback). Nil means neither path ever killed the child, so
        /// the run simply outlived its cutoff rather than proving the deadline was enforced.
        let killSent: Duration?
    }

    private final class ExitStamp: @unchecked Sendable {
        private let lock = NSLock()
        private var instant: ContinuousClock.Instant?
        func record() { lock.withLock { instant = .now } }
        var value: ContinuousClock.Instant? { lock.withLock { instant } }
    }

    /// Captures a `Process` termination exactly when Foundation reports it, so
    /// assertions never read `terminationStatus` from a still-running process.
    /// All access to the recorded result is protected by the lock.
    private final class ProcessTermination: @unchecked Sendable {
        typealias Result = (observedAt: DispatchTime, reason: Process.TerminationReason, status: Int32)
        private let lock = NSLock()
        private var recorded: Result?
        private let done = DispatchSemaphore(value: 0)

        func record(_ process: Process) {
            let value = (DispatchTime.now(), process.terminationReason, process.terminationStatus)
            lock.withLock { recorded = value }
            done.signal()
        }

        func wait(until timeout: DispatchTime) -> Bool {
            done.wait(timeout: timeout) == .success
        }

        var value: Result? {
            lock.withLock { recorded }
        }
    }

    private func syntheticChild(_ arguments: [String], home: URL) -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c"] + arguments
        child.environment = ["HOME": home.path]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        return child
    }

    private func expectReaped(_ child: Process) {
        var status: Int32 = 0
        #expect(waitpid(child.processIdentifier, &status, WNOHANG) == -1)
        #expect(errno == ECHILD)
    }

    @Test func queryMeasurementExcludesDelayedParentObservation() async throws {
        let home = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let child = syntheticChild(["exit 0"], home: home), stamp = ExitStamp()
        child.terminationHandler = { _ in stamp.record() }
        let start = ContinuousClock.now
        let elapsed = try await queryElapsed(child) { try await Task.sleep(for: .milliseconds(350)) }
        let observed = start.duration(to: .now)
        let reaped = start.duration(to: try #require(stamp.value))
        print("Immediate child: measured=\(elapsed), independent exit=\(reaped), parent observation=\(observed)")
        #expect(reaped < .milliseconds(250))
        #expect(observed >= .milliseconds(350))
        #expect(elapsed < .milliseconds(250))
        #expect(child.terminationReason == .exit)
        #expect(child.terminationStatus == 0)
        expectReaped(child)
    }

    @Test func queryMeasurementIncludesSlowChildStartup() async throws {
        let home = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let child = syntheticChild(["exec /bin/sleep 0.4"], home: home)
        let elapsed = try await queryElapsed(child)
        print("Slow child: measured=\(elapsed), 250 ms gate accepts=\(elapsed < .milliseconds(250))")
        #expect(elapsed >= .milliseconds(400))
        #expect(!(elapsed < .milliseconds(250)))
        #expect(child.terminationReason == .exit)
        #expect(child.terminationStatus == 0)
        expectReaped(child)
    }

    @Test func queryDeadlineKillsAndReapsOwnedChild() async throws {
        let home = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let child = syntheticChild(["exec /bin/sleep 10"], home: home)
        let failure = try #require(await #expect(throws: QueryDeadlineExceeded.self) {
            _ = try await queryElapsed(child, diagnoseTiming: true)
        })
        let killSent = try #require(failure.killSent, "The 2 s watchdog must send SIGKILL")
        // The 2 s cutoff is armed by a dispatch timer and observed here at the instant that
        // watchdog's own thread sends SIGKILL, so the bound covers exactly what the helper controls.
        // The measured elapsed additionally spans this thread's resumption after the reap: the
        // parallel suite's burst can leave the owning thread descheduled for seconds after the
        // signal, which is scheduler latency and says nothing about the cutoff (the same guest
        // observed a 350 ms parent sleep 4.7 s late while its owned-thread measurement was intact).
        print("Owned child deadline: measured=\(failure.elapsed), kill-sent=\(killSent), reason=\(child.terminationReason), status=\(child.terminationStatus)")
        #expect(failure.elapsed >= .seconds(2), "The helper must not report success before its cutoff")
        #expect(killSent >= .seconds(2))
        #expect(killSent < .seconds(3))
        #expect(!child.isRunning)
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(child.terminationStatus == SIGKILL)
        expectReaped(child)
    }

    private func fields(_ output: Data) throws -> [String] {
        try #require(output.last == 0, "Every field must be NUL terminated")
        return output.dropLast().split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func versionAwareReceiptPreservesArgvAndSeparatesBudgets() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("native '雪'")
        try Data("#!/bin/sh\n/bin/sleep 0.3\nprintf '2.1.4\\n'\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        var sharedEnvironment = launchEnvironment(directory)
        sharedEnvironment[MuxHavenEnvironment.openCodeServiceSocket] = directory.appendingPathComponent("g").path
        let writer = try IngressDirectory(directory, create: false)
        try writer.writePrivateFile(.init(url: directory.appendingPathComponent("opencode-service-auth.json"),
            contents: JSONEncoder().encode(OpenCodeServiceAuthorization(hostGeneration: UUID(), token: UUID()))), until: .now + .seconds(1))
        let argv = ["--prompt", "serve '雪'\nquoted"]
        let result = try await query(["opencode-launch-v3", binary.path, "--"] + argv, environment: sharedEnvironment)
        #expect(result.status == 0)
        #expect(result.elapsed >= .milliseconds(300))
        let receipt = try fields(result.output)
        #expect(Array(receipt.prefix(5)) == ["revision=3", "executable=" + binary.path, "profile=v2_1_4", "version=2.1.4", "port="])
        #expect(receipt[6] == "configuration-key=OPENCODE_CLI_CONFIG_CONTENT")
        #expect(receipt[8] == "--")
        #expect(Array(receipt.dropFirst(9)) == argv)
        let passthrough = try await query(["opencode-launch-v3", binary.path, "--", "serve"], environment: sharedEnvironment)
        #expect(passthrough.status == 2 && passthrough.output.isEmpty)
        var invalid = sharedEnvironment
        invalid["OPENCODE_CLI_CONFIG_CONTENT"] = "{invalid"
        let failure = try await query(["opencode-launch-v3", binary.path, "--"], environment: invalid)
        #expect(failure.status == 3 && failure.output.isEmpty)
    }

    @Test func finalExecRejectsExecutableReplacedAfterReceipt() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("native")
        try Data("#!/bin/sh\nprintf '1.19.4\\n'\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let environment = launchEnvironment(directory)
        let receipt = try fields(try await query(["opencode-launch-v2", binary.path, "--"], environment: environment).output)
        let bridge = String(receipt[5].dropFirst(7))
        let replacement = directory.appendingPathComponent("replacement")
        try Data("#!/bin/sh\nprintf replacement-executed\n".utf8).write(to: replacement)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: replacement.path)
        try FileManager.default.removeItem(at: binary); try FileManager.default.moveItem(at: replacement, to: binary)
        let result = try await query(["opencode-exec-v2", bridge, "--", binary.path], environment: environment)
        #expect(result.status == 3 && result.output.isEmpty)
    }

    @Test func launchArgsPrintsPortThenArguments() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await query(["launch-args", "opencode"], environment: launchEnvironment(dir), diagnoseTiming: true)
        #expect(result.status == 0)
        let values = try fields(result.output)
        try #require(values.count == 5)
        let port = try #require(Int(values[0].dropFirst(5)))
        #expect((1...65535).contains(port))
        #expect(values == ["port=\(port)", "--port", String(port), "--hostname", "127.0.0.1"])
        print("Owned hook launch-args: spawn-to-reap=\(result.elapsed)")
        #expect(result.elapsed < .milliseconds(250))
    }

    @Test func launchArgsWritesPrivateSettings() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let runtime = dir.appendingPathComponent("a b'ç")
        _ = try PrivateRuntimeDirectory.prepare(at: runtime)
        var env = launchEnvironment(dir)
        env[MuxHavenEnvironment.terminalRuntime] = runtime.path
        for _ in 0..<2 {
            let result = try await query(["launch-args", "claude"], environment: env)
            #expect(result.status == 0)
            let values = try fields(result.output)
            #expect(values.prefix(4) == ["port=", "--settings", runtime.appendingPathComponent("claude-settings.json").path, "--session-id"])
            #expect(values.count == 5 && UUID(uuidString: values[4]) != nil)
            let file = runtime.appendingPathComponent("claude-settings.json")
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            #expect((attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid())
            let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            let hooks = try #require(json["hooks"] as? [String: Any])
            #expect(Set(hooks.keys) == ["SessionStart", "UserPromptSubmit", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"])
        }
    }

    @Test func launchArgsFailsClosedWithoutTerminal() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let valid = launchEnvironment(dir)
        for key in [MuxHavenEnvironment.terminalID, MuxHavenEnvironment.terminalRuntime, MuxHavenEnvironment.hook] {
            var env = valid
            env.removeValue(forKey: key)
            let result = try await query(["launch-args", "claude"], environment: env)
            #expect(result.status == 1)
            #expect(result.output.isEmpty)
        }
        for arguments in [["launch-args"], ["launch-args", "shell"], ["launch-args", "codex", "extra"]] {
            let result = try await query(arguments, environment: valid)
            #expect(result.status == 1)
            #expect(result.output.isEmpty)
        }
        var env = valid
        env[MuxHavenEnvironment.terminalID] = "invalid"
        let result = try await query(["launch-args", "opencode"], environment: env)
        #expect(result.status == 1)
        #expect(result.output.isEmpty)
    }

    @Test func launchArgsRejectsUnsafeRuntimeAndHookPaths() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        let unsafe = dir.appendingPathComponent("unsafe")
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        for path in [link.path, link.appendingPathComponent("child").path, unsafe.path, dir.path + "/../" + dir.lastPathComponent, "relative", "/", dir.appendingPathComponent("missing").path] {
            var env = launchEnvironment(dir)
            env[MuxHavenEnvironment.terminalRuntime] = path
            let result = try await query(["launch-args", "claude"], environment: env)
            #expect(result.status == 1, "Unsafe runtime: \(path)")
            #expect(result.output.isEmpty)
        }
        for path in ["relative", "/", "/tmp/../hook"] {
            var env = launchEnvironment(dir)
            env[MuxHavenEnvironment.hook] = path
            let result = try await query(["launch-args", "claude"], environment: env)
            #expect(result.status == 1)
            #expect(result.output.isEmpty)
        }
    }

    @Test func launchArgsNeverFollowsOrTruncatesUnsafeSettings() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("keep")
        try Data("unchanged".utf8).write(to: target)
        let file = dir.appendingPathComponent("claude-settings.json")
        for kind in ["symlink", "hardlink", "fifo", "directory", "public-file"] {
            switch kind {
            case "symlink": try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            case "hardlink": try FileManager.default.linkItem(at: target, to: file)
            case "fifo": try #require(mkfifo(file.path, 0o600) == 0)
            case "directory": try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            default: try Data("public".utf8).write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            }
            let result = try await query(["launch-args", "claude"], environment: launchEnvironment(dir))
            #expect(result.status == 1)
            #expect(result.output.isEmpty)
            #expect(try Data(contentsOf: target) == Data("unchanged".utf8))
            try FileManager.default.removeItem(at: file)
        }
    }

    @Test func launchArgsReadsOnlyFakeHomeCodexNotifyAndFailsClosed() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configDir = dir.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = configDir.appendingPathComponent("config.toml")
        for text in [nil, "notify = []\n", "notify = ['synthetic notify', 'space argument', '雪']\n", "notify = [invalid]\n"] as [String?] {
            if let text { try Data(text.utf8).write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
            let result = try await query(["launch-args", "codex"], environment: launchEnvironment(dir))
            if text == "notify = [invalid]\n" {
                #expect(result.status == 1)
                #expect(result.output.isEmpty)
            } else {
                #expect(result.status == 0)
                let values = try fields(result.output)
                try #require(values.count == 5)
                #expect(values[0] == "port=")
                #expect(values[1] == "-c")
                #expect(Array(values.suffix(2)) == ["-c", "tui.notifications=true"])
                let notify = try JSONDecoder().decode([String].self, from: Data(values[2].dropFirst(7).utf8))
                let prefix = [launchEnvironment(dir)[MuxHavenEnvironment.hook]!, "codex-notify"]
                #expect(notify == prefix + (text?.contains("synthetic") == true ? ["--", "synthetic notify", "space argument", "雪"] : []))
            }
            if let text { #expect(try String(contentsOf: file, encoding: .utf8) == text) }
        }
        var env = launchEnvironment(dir)
        env.removeValue(forKey: "HOME")
        let result = try await query(["launch-args", "codex"], environment: env.merging(["HOME": "relative"]) { _, new in new })
        #expect(result.status == 1)
        #expect(result.output.isEmpty)
    }

    @Test func codexArrayTableQueryPreservesNotifyAndItsNULTerminatedProtocol() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configDir = dir.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let config = configDir.appendingPathComponent("config.toml")
        let prefix = "notify=['synthetic notify','space argument','雪']\n"
        for header in ["[synthetic]", "[[synthetic]]", "[synthetic]"] {
            let text = prefix + header + "\nflag=true\n"
            try Data(text.utf8).write(to: config)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
            let environment = launchEnvironment(dir)
            let result = try await query(["launch-args", "codex"], environment: environment)
            #expect(result.status == 0)
            let values = try fields(result.output)
            #expect(values.count == 5)
            #expect(Array(values.prefix(2)) == ["port=", "-c"])
            #expect(Array(values.suffix(2)) == ["-c", "tui.notifications=true"])
            let encoded = try #require(values.first(where: { $0.hasPrefix("notify=") }))
            let notify = try JSONDecoder().decode([String].self, from: Data(encoded.dropFirst(7).utf8))
            #expect(notify == [environment[MuxHavenEnvironment.hook]!, "codex-notify", "--",
                               "synthetic notify", "space argument", "雪"])
            #expect(try String(contentsOf: config, encoding: .utf8) == text)
        }
    }

    @Test func launchArgsRefusesUnverifiedCodexConfigurationOverrides() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var env = launchEnvironment(dir)
        env["CODEX_HOME"] = dir.appendingPathComponent("custom-codex-home").path
        let result = try await query(["launch-args", "codex"], environment: env)
        #expect(result.status == 1, "Never replace notify after reading the wrong configuration")
        #expect(result.output.isEmpty)
    }

    @Test func announceDeliversStartAndEnd() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = Inbox(), socket = dir.appendingPathComponent("s"), id = TerminalSessionID()
        let server = StatusIngressServer(socketURL: socket, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let env = ["HOME": dir.path, MuxHavenEnvironment.terminalID: id.rawValue.uuidString, MuxHavenEnvironment.statusSocket: socket.path]
        for args in [["announce", "start", "opencode", "4123"], ["announce", "end", "opencode", "130"], ["announce", "start", "claude"], ["announce", "end", "claude", "7"]] {
            let result = try await query(args, environment: env)
            #expect(result.status == 0)
            #expect(result.output.isEmpty)
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while inbox.messages.count < 4 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(inbox.messages.map(\.terminalID) == Array(repeating: id, count: 4))
        #expect(inbox.messages.allSatisfy { $0.source == .shellIntegration })
        #expect(try inbox.messages.map { try JSONDecoder().decode(ShellIntegrationEvent.self, from: $0.payload) } == [
            .openCodeStart(port: 4123, context: OpenCodeLaunchContext(workingDirectory: FileManager.default.currentDirectoryPath, home: dir.path)), .end(.opencode, exitStatus: 130), .start(.claudeCode, port: nil), .end(.claudeCode, exitStatus: 7)])
    }

    @Test func announceNeverFailsAndRejectsInvalidEventsAndTrust() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = Inbox(), socket = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: socket, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let env = [MuxHavenEnvironment.terminalID: UUID().uuidString, MuxHavenEnvironment.statusSocket: socket.path]
        for args in [["announce"], ["announce", "start", "shell"], ["announce", "start", "opencode"], ["announce", "start", "opencode", "0"], ["announce", "start", "opencode", "65536"], ["announce", "start", "claude", "4123"], ["announce", "end", "codex", "-1"], ["announce", "end", "codex", "256"], ["announce", "end", "codex", "1", "extra"], ["announce", "end", "codex", "bad"]] {
            let result = try await query(args, environment: env)
            #expect(result.status == 0)
            #expect(result.output.isEmpty)
            #expect(result.elapsed < .milliseconds(250))
        }
        for overrides in [[:], [MuxHavenEnvironment.terminalID: "invalid", MuxHavenEnvironment.statusSocket: socket.path], [MuxHavenEnvironment.terminalID: UUID().uuidString, MuxHavenEnvironment.statusSocket: "relative"]] {
            let result = try await query(["announce", "start", "codex"], environment: overrides)
            #expect(result.status == 0)
            #expect(result.elapsed < .milliseconds(250))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: socket.path)
        let result = try await query(["announce", "start", "codex"], environment: env)
        #expect(result.status == 0)
        #expect(inbox.messages.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: socket.path)
    }

    @Test func startupArgvRoundTrips() async throws {
        for values in [["claude", "fix the tests"], ["codex", "", "a b'\"雪\n$(never)"]] {
            let encoded = try JSONEncoder().encode(values).base64EncodedString()
            let result = try await query(["startup-argv"], environment: [MuxHavenEnvironment.startup: encoded])
            #expect(result.status == 0)
            #expect(try fields(result.output) == values)
        }
    }

    @Test func startupArgvRejectsInvalidNULAndOversizedInputWithoutPartialOutput() async throws {
        for json in ["[]", "{}", "[1]", "[\"claude\",null]", "[\"claude\",\"bad\\u0000arg\"]", "[\"\"]", "[\"claude\",\"" + String(repeating: "x", count: 50_000) + "\"]"] {
            let result = try await query(["startup-argv"], environment: [MuxHavenEnvironment.startup: Data(json.utf8).base64EncodedString()])
            #expect(result.status == 1)
            #expect(result.output.isEmpty)
        }
        for env in [[:], [MuxHavenEnvironment.startup: "not base64!"], [MuxHavenEnvironment.startup: ""]] {
            let result = try await query(["startup-argv"], environment: env)
            #expect(result.status == 1)
            #expect(result.output.isEmpty)
        }
        let encoded = Data("[\"claude\"]".utf8).base64EncodedString()
        let result = try await query(["startup-argv", "extra"], environment: [MuxHavenEnvironment.startup: encoded])
        #expect(result.status == 1)
        #expect(result.output.isEmpty)
    }

    @Test func startupArgvCannotBlockOnAnUnreadOutputPipe() throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let child = Process(), output = Pipe()
        let fd = output.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        try #require(flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0)
        let buffer = [UInt8](repeating: 120, count: 4096)
        var filled = 0
        while true {
            let count = Darwin.write(fd, buffer, buffer.count)
            if count < 0 { try #require(errno == EAGAIN); break }
            try #require(count > 0)
            filled += count
        }
        try #require(fcntl(fd, F_SETFL, flags) == 0)
        child.executableURL = URL(fileURLWithPath: launchEnvironment(dir)[MuxHavenEnvironment.hook]!)
        child.arguments = ["startup-argv"]
        child.environment = ["HOME": dir.path, MuxHavenEnvironment.startup:
            try JSONEncoder().encode(["claude", String(repeating: "x", count: 45_000)]).base64EncodedString()]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let termination = ProcessTermination()
        child.terminationHandler = { termination.record($0) }
        try child.run()
        let livenessDeadline = DispatchTime.now() + .milliseconds(900)
        // Kill and confirm termination on every exit path, including a thrown
        // require. Reading `terminationStatus` or the read end is only safe
        // after the handler has observed termination.
        defer {
            if termination.value == nil {
                _ = kill(child.processIdentifier, SIGKILL)
                _ = termination.wait(until: .now() + .seconds(2))
            }
        }
        try output.fileHandleForWriting.close()
        // The helper's 250 ms watchdog starts only after launch. A normal query
        // is separately covered by `launchArgsPrintsPortThenArguments` (<250 ms);
        // this fixture proves an unread output pipe cannot defeat the watchdog.
        // Allow 650 ms beyond the watchdog for hosted launch and scheduling while
        // still failing a watchdog delayed past one second.
        guard termination.wait(until: livenessDeadline) else {
            _ = kill(child.processIdentifier, SIGKILL)
            let reaped = termination.wait(until: .now() + .seconds(2))
            Issue.record(reaped
                ? "The hook exited only after the 900 ms liveness bound"
                : "The hook did not exit within the 900 ms liveness bound")
            return
        }
        let result = try #require(termination.value)
        // An already-signaled semaphore can succeed even after the deadline.
        #expect(result.observedAt <= livenessDeadline,
                "The hook's termination was observed after the 900 ms liveness bound")
        #expect(result.reason == .exit)
        #expect(result.status == 1)
        #expect(try output.fileHandleForReading.readToEnd()?.count == filled)
    }

    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [StatusIngressMessage] = []
        func receive(_ value: StatusIngressMessage) { lock.withLock { values.append(value) } }
        var messages: [StatusIngressMessage] { lock.withLock { values } }
    }

    private func hook(_ arguments: [String], environment: [String: String], input: Data? = nil,
                      leaveOpen: Bool = false, fileInput: Bool = false,
                      checkOutputEOF: Bool = false) async throws -> Duration {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let executable = root.appendingPathComponent(".build/debug/muxhaven-hook")
        try #require(FileManager.default.isExecutableFile(atPath: executable.path), "Build muxhaven-hook before executable tests")
        let child = Process(), pipe = Pipe()
        child.executableURL = executable
        child.arguments = arguments
        let home = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        child.environment = environment.merging(["HOME": home.path]) { _, new in new }
        child.standardInput = pipe
        var inputDirectory: URL?, inputHandle: FileHandle?
        defer {
            try? inputHandle?.close()
            if let inputDirectory { try? FileManager.default.removeItem(at: inputDirectory) }
        }
        if fileInput {
            let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("hi-" + UUID().uuidString.prefix(8)))
            inputDirectory = dir
            let file = dir.appendingPathComponent("stdin")
            try #require(FileManager.default.createFile(atPath: file.path, contents: input,
                                                       attributes: [.posixPermissions: 0o600]))
            inputHandle = try FileHandle(forReadingFrom: file)
            child.standardInput = inputHandle
        }
        let output = Pipe()
        child.standardOutput = checkOutputEOF ? output : FileHandle.nullDevice
        child.standardError = checkOutputEOF ? output : FileHandle.nullDevice
        // Fill stdin before the spawn. The hook's budget starts with the process, so a stalled writer
        // would make it drop the input, and writing after it exited would SIGPIPE the test process.
        if let input, !fileInput { try pipe.fileHandleForWriting.write(contentsOf: input) }
        if !leaveOpen { try pipe.fileHandleForWriting.close() }
        let start = ContinuousClock.now
        try child.run()
        while child.isRunning && start.duration(to: .now) < .seconds(2) {
            try await Task.sleep(for: .milliseconds(5))
        }
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            let reapDeadline = ContinuousClock.now + .seconds(1)
            while child.isRunning && ContinuousClock.now < reapDeadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        // waitUntilExit can deadlock a cooperative executor after an async hop to another run loop.
        try #require(!child.isRunning)
        let elapsed = start.duration(to: .now)
        try? pipe.fileHandleForWriting.close()
        #expect(child.terminationReason == .exit)
        #expect(child.terminationStatus == 0)
        #expect(elapsed < .milliseconds(750))
        if checkOutputEOF {
            try output.fileHandleForWriting.close()
            // Reaping the hook does not bound the pipe's descriptor close or the reader's wake-up,
            // which can trail the 250 ms budget under load. Wait for the pipe's own hang-up instead
            // of treating one short window as retention evidence; the caller proves the detached
            // command had not finished when the EOF arrived.
            let eofDeadline = ContinuousClock.now + TestDeadline.progress
            while true {
                var item = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let remaining = ContinuousClock.now.duration(to: eofDeadline).components
                let milliseconds = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
                let ready = poll(&item, 1, Int32(clamping: max(0, milliseconds)))
                if ready > 0 {
                    if item.revents & Int16(POLLHUP) != 0 {
                        #expect(try output.fileHandleForReading.readToEnd()?.isEmpty != false)
                    } else {
                        Issue.record("Expected EOF, not output from the user command")
                    }
                    break
                }
                if ready < 0 {
                    if errno == EINTR { continue }
                    Issue.record("Waiting for the hook's output EOF failed: errno \(errno)")
                    break
                }
                if ContinuousClock.now >= eofDeadline {
                    Issue.record("Notify must not retain the hook's output pipes")
                    break
                }
            }
        }
        return elapsed
    }

    @Test func actualExecutableForwardsBothSourcesAndInputForms() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("hk-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = TerminalSessionID(), inbox = Inbox(), path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let environment = [MuxHavenEnvironment.terminalID: id.rawValue.uuidString, MuxHavenEnvironment.statusSocket: path.path]
        let claude = StatusIngressMessage(terminalID: id, source: .claudeCode, payload: Data("{}".utf8))
        let codex = StatusIngressMessage(terminalID: id, source: .codex, payload: Data("opaque payload".utf8))
        try await expectDelivery(of: claude, to: inbox) {
            try await hook(["--source", "claude-code"], environment: environment, input: Data("{}".utf8))
        }
        try await expectDelivery(of: codex, to: inbox) {
            try await hook(["--source", "codex", "--payload-arg", "opaque payload"], environment: environment, leaveOpen: true)
        }
        #expect(inbox.messages.allSatisfy { $0 == claude || $0 == codex })
    }

    /// The hook drops a message by contract once its 250 ms budget is spent, so only a run that
    /// outlived the budget may be repeated. A faster run must deliver, however late it arrives.
    private func expectDelivery(of message: StatusIngressMessage, to inbox: Inbox,
                                run: () async throws -> Duration) async throws {
        for _ in 0..<5 {
            let budgetSpent = try await run() >= .milliseconds(250)
            let deadline = ContinuousClock.now + (budgetSpent ? .seconds(1) : TestDeadline.progress)
            while !inbox.messages.contains(message), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            if inbox.messages.contains(message) || !budgetSpent { break }
        }
        #expect(inbox.messages.contains(message))
    }

    @Test func actualExecutableAlwaysSucceedsForUnavailableAndInvalidInput() async throws {
        for arguments in [[], ["--source"], ["--source", "unknown"], ["--source", "codex", "--payload-arg"],
                          ["--source", "codex", "--payload-arg", "{}"]] {
            _ = try await hook(arguments, environment: [:], leaveOpen: true)
        }
        let env = [MuxHavenEnvironment.terminalID: UUID().uuidString, MuxHavenEnvironment.statusSocket: "/nonexistent/muxhaven.sock"]
        _ = try await hook(["--source", "codex", "--payload-arg", "{}"], environment: env)
        var invalid = env
        invalid[MuxHavenEnvironment.terminalID] = "not-a-uuid"
        _ = try await hook(["--source", "codex"], environment: invalid, leaveOpen: true)
    }

    @Test func actualExecutableBoundsStalledAndOversizedInput() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("hk-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = Inbox(), path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let env = [MuxHavenEnvironment.terminalID: UUID().uuidString, MuxHavenEnvironment.statusSocket: path.path]
        _ = try await hook(["--source", "claude-code"], environment: env, leaveOpen: true)
        _ = try await hook(["--source", "claude-code"], environment: env, input: Data("partial".utf8), leaveOpen: true)
        _ = try await hook(["--source", "codex", "--payload-arg", String(repeating: "x", count: 70_000)], environment: env)
        // Below the raw cap but over the encoded cap because Data is base64 in the envelope.
        _ = try await hook(["--source", "codex", "--payload-arg", String(repeating: "x", count: 50_000)], environment: env)
        _ = try await hook(["--source", "claude-code"], environment: env,
                           input: Data(repeating: 120, count: 65_537), fileInput: true)
        _ = try await hook(["--source", "claude-code"], environment: env,
                           input: Data(repeating: 120, count: 50_000), fileInput: true)
        #expect(inbox.messages.isEmpty)
    }

    private func awaitFile(_ url: URL) async throws -> Data {
        let deadline = ContinuousClock.now + .seconds(4)
        while !FileManager.default.fileExists(atPath: url.path) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: url.path), "Synthetic notify did not complete")
        return try Data(contentsOf: url)
    }

    @Test func codexNotifyForwardsOpaquePayloadAndPreservesOriginalArgv() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("cn-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = TerminalSessionID(), inbox = Inbox(), path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let file = dir.appendingPathComponent("argv")
        let payload = "not JSON: \"quote\" 'single' 雪🦊\n-- $(never-execute)"
        let fixed = ["space argument", "\"quotes\"", "雪🦊", "", "--", "$(touch never-execute)"]
        // The shell is the explicitly requested synthetic user program, not a hook interpolator.
        let command = ["/bin/sh", "-c", "out=$1; shift; printf '%s\\0' \"$@\" > \"$out.tmp\"; /bin/mv \"$out.tmp\" \"$out\"", "fixture", file.path] + fixed
        let env = [MuxHavenEnvironment.terminalID: id.rawValue.uuidString, MuxHavenEnvironment.statusSocket: path.path]
        _ = try await hook(["codex-notify", "--"] + command + [payload], environment: env, leaveOpen: true)
        #expect(try await awaitFile(file) == Data((fixed + [payload]).joined(separator: "\0").appending("\0").utf8))
        let deadline = ContinuousClock.now + .seconds(1)
        while inbox.messages.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(inbox.messages == [StatusIngressMessage(terminalID: id, source: .codex, payload: Data(payload.utf8))])
        _ = try await hook(["codex-notify", payload], environment: env, leaveOpen: true)
        let noCommandDeadline = ContinuousClock.now + .seconds(1)
        while inbox.messages.count < 2 && ContinuousClock.now < noCommandDeadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(inbox.messages.count == 2)
    }

    @Test func codexNotifyChainsDespiteUnavailableIngressAndOversizedPayload() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("cn-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let environments: [[String: String]] = [[:],
            [MuxHavenEnvironment.terminalID: UUID().uuidString, MuxHavenEnvironment.statusSocket: dir.appendingPathComponent("missing").path],
            [MuxHavenEnvironment.terminalID: "invalid", MuxHavenEnvironment.statusSocket: "relative"],
            [MuxHavenEnvironment.terminalID: UUID().uuidString, MuxHavenEnvironment.statusSocket: dir.appendingPathComponent("missing").path]]
        for (index, environment) in environments.enumerated() {
            let file = dir.appendingPathComponent("argv-\(index)")
            let payload = index == 3 ? String(repeating: "x", count: 70_000) : "malformed { JSON 雪"
            _ = try await hook(["codex-notify", "--", "/bin/sh", "-c", "printf '%s' \"$2\" > \"$1.tmp\"; /bin/mv \"$1.tmp\" \"$1\"", "fixture", file.path, payload],
                               environment: environment, leaveOpen: true)
            #expect(try await awaitFile(file) == Data(payload.utf8))
        }
    }

    @Test func codexNotifyDetachesLongRunningUserCommandAndItsStdio() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("cn-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("done")
        let release = dir.appendingPathComponent("release")
        // The user command stays alive until the test releases it, so an EOF observed while `done`
        // is absent cannot be blamed on the command finishing or on a retained stdout/stderr pipe.
        // Removing the fixture directory cancels it; the bounded wait in the script only keeps a
        // failed test from leaving the command running forever. The command writes `done` only after
        // observing `release`, never when that bound expires or the directory disappears.
        let script = "if read -r line; then exit 9; fi; printf 'ignored stdout'; printf 'ignored stderr' >&2; i=0; while [ ! -e \"$2\" ] && [ -d \"${1%/*}\" ] && [ \"$i\" -lt 200 ]; do /bin/sleep 0.05; i=$((i+1)); done; [ -e \"$2\" ] || exit 1; printf '%s' \"$3\" > \"$1.tmp\"; /bin/mv \"$1.tmp\" \"$1\""
        let elapsed = try await hook(["codex-notify", "--", "/bin/sh", "-c", script, "fixture", file.path, release.path, "opaque"],
                                     environment: [:], leaveOpen: true, checkOutputEOF: true)
        print("Synthetic detached notify: parent returned in \(elapsed); user command awaited the test's release")
        #expect(!FileManager.default.fileExists(atPath: file.path),
                "The detached command must not have finished when the hook's output pipe reaches EOF")
        try Data().write(to: release)
        #expect(try await awaitFile(file) == Data("opaque".utf8))
    }

    @Test func codexNotifyInvalidCLIAndUserFailuresAlwaysExitZero() async throws {
        for arguments in [["codex-notify"], ["codex-notify", "--"], ["codex-notify", "--", "payload"],
                          ["codex-notify", "unexpected", "payload"], ["codex-notify", "--", "", "payload"],
                          ["codex-notify", ""], ["codex-notify", "--", "/nonexistent/notify", "payload"],
                          ["codex-notify", "--", "/bin/sh", "-c", "exit 42", "fixture", "payload"]] {
            _ = try await hook(arguments, environment: [:], leaveOpen: true)
        }
    }

    @Test func codexNotifyWithoutUserCommandNeverExecutesItsPayload() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("cn-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = dir.appendingPathComponent("payload")
        try Data("#!/bin/sh\nprintf x > \"$0.ran\"\n".utf8).write(to: payload)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: payload.path)
        _ = try await hook(["codex-notify", "--", payload.path], environment: [:], leaveOpen: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: payload.path + ".ran"))
    }

    @Test func codexNotifyResolvesUserCommandOnPATHPreservesEnvironmentAndIgnoresItsFailure() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("cn-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake notify 雪")
        try Data("#!/bin/sh\nprintf '%s\\0' \"$SYNTHETIC_VALUE\" \"$@\" > \"$SYNTHETIC_RESULT.tmp\"\n/bin/mv \"$SYNTHETIC_RESULT.tmp\" \"$SYNTHETIC_RESULT\"\nexit 42\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let file = dir.appendingPathComponent("result")
        let environment = ["PATH": dir.path, "SYNTHETIC_RESULT": file.path, "SYNTHETIC_VALUE": "inherited 雪"]
        _ = try await hook(["codex-notify", "--", script.lastPathComponent, "fixed space", "opaque last"], environment: environment)
        #expect(try await awaitFile(file) == Data("inherited 雪\0fixed space\0opaque last\0".utf8))
    }

    @Test func codexNotifyTreatsEmptyAndOptionLikeFinalArgumentsAsOpaquePayload() async throws {
        let dir = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent("cn-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = TerminalSessionID(), inbox = Inbox(), path = dir.appendingPathComponent("s")
        let server = StatusIngressServer(socketURL: path, onMessage: inbox.receive)
        try server.start(); defer { server.stop() }
        let env = [MuxHavenEnvironment.terminalID: id.rawValue.uuidString, MuxHavenEnvironment.statusSocket: path.path]
        var expected: [StatusIngressMessage] = []
        for prefix in [["codex-notify"], ["codex-notify", "--"]] {
            for payload in ["--", "", "--source"] {
                _ = try await hook(prefix + [payload], environment: env, leaveOpen: true)
                expected.append(StatusIngressMessage(terminalID: id, source: .codex, payload: Data(payload.utf8)))
            }
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while inbox.messages.count < expected.count && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(inbox.messages == expected)
    }
}
#endif
