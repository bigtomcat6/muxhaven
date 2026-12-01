#if canImport(Darwin)
import Foundation
import Dispatch
import Testing
import Darwin
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(1)))
struct OpenCodeSharedExecutionTests {
    private struct Context {
        let fixture: OpenCodeServiceFixture
        let runtime: HostRuntime
        let registry: OpenCodeServiceRegistry
        let broker: OpenCodeServiceServer
        let ingress: StatusIngressServer
        let environment: [String: String]
    }
    private func run(mode: String = "ready", _ body: (Context) async throws -> Void) async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: mode)
        let runtime = try HostRuntime(configuration: .init(runtimeBase: URL(fileURLWithPath: "/tmp")))
        let id = TerminalSessionID(), directory = try runtime.terminalDirectory(id)
        try runtime.registerTerminalOwner(id, pid: getpid())
        let registry = OpenCodeServiceRegistry(hostGeneration: runtime.generation)
        let system = fixture.root.appendingPathComponent("system")
        let broker = OpenCodeServiceServer(socketURL: runtime.openCodeServiceSocket, registry: registry) { request, peer in
            let verified = try await runtime.authorizeServiceLaunch(request, peer: peer)
            return try OpenCodeServiceSnapshot.capture(runtime: verified, environment: request.environment, workingDirectory: request.workingDirectory,
                until: .now + .seconds(1), systemDirectory: system, preferenceSources: [])
        }
        let ingress = StatusIngressServer(socketURL: runtime.socket, onMessage: { _ in })
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        var env = fixture.environment
        env.removeValue(forKey: "OPENCODE_CLI_CONFIG_CONTENT")
        env[MuxHavenEnvironment.terminalID] = id.rawValue.uuidString
        env[MuxHavenEnvironment.terminalRuntime] = directory.path
        env[MuxHavenEnvironment.hook] = root.appendingPathComponent(".build/debug/muxhaven-hook").path
        env[MuxHavenEnvironment.statusSocket] = runtime.socket.path
        env[MuxHavenEnvironment.openCodeServiceSocket] = runtime.openCodeServiceSocket.path
        env["FAKE_TUI_WAIT"] = "1"
        try broker.start(); try ingress.start()
        let context = Context(fixture: fixture, runtime: runtime, registry: registry, broker: broker, ingress: ingress, environment: env)
        do { try await body(context) }
        catch { await broker.stop(); await registry.shutdown(); ingress.stop(); runtime.removeAll(); throw error }
        await broker.stop(); await registry.shutdown(); ingress.stop(); runtime.removeAll()
    }
    private func process(_ context: Context, args: [String], environment: [String: String]? = nil, wrapPID: Bool = false, input: Pipe? = nil) throws -> (Process, FileHandle, URL) {
        let output = context.fixture.root.appendingPathComponent("out-" + UUID().uuidString)
        try #require(FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions:0o600]))
        let handle = try FileHandle(forWritingTo: output), child = Process()
        let hook = try #require(context.environment[MuxHavenEnvironment.hook])
        child.executableURL = URL(fileURLWithPath: wrapPID ? "/bin/sh" : hook)
        child.arguments = wrapPID ? ["-c", "export MUXHAVEN_OPENCODE_TUI_PID=$$; exec \"$@\"", "muxhaven-fixture", hook] + args : args
        child.environment = environment ?? context.environment; child.currentDirectoryURL = context.fixture.root
        child.standardInput = input ?? FileHandle.nullDevice as Any
        child.standardOutput = handle; child.standardError = FileHandle.nullDevice
        return (child, handle, output)
    }
    private func execute(_ child: Process) async throws {
        try await withCheckedThrowingContinuation { c in
            Thread.detachNewThread {
                let timeout = DispatchWorkItem { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
                defer { timeout.cancel() }
                do { try child.run(); child.waitUntilExit(); c.resume() } catch { c.resume(throwing: error) }
            }
        }
    }
    private func prepare(_ context: Context) async throws -> [String: String] {
        let (child, handle, output) = try process(context, args: ["opencode-launch-v3", context.fixture.executable.path, "--", "--prompt", "serve \"雪\""])
        defer { try? handle.close() }
        try await execute(child)
        try #require(child.terminationStatus == 0)
        let fields = try Data(contentsOf: output).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        try #require(fields.first == "revision=3")
        var env = context.environment
        for name in ["profile", "version", "bridge"] {
            let value = try #require(fields.first(where: { $0.hasPrefix(name + "=") })).dropFirst(name.count + 1)
            env["MUXHAVEN_OPENCODE_" + (name == "bridge" ? "BRIDGE_ID" : name.uppercased())] = String(value)
        }
        env["OPENCODE_CLI_CONFIG_CONTENT"] = String(try #require(fields.first(where: { $0.hasPrefix("configuration-value=") })).dropFirst("configuration-value=".count))
        return env
    }
    @Test func v3PreparationFinishesBeforeSlowServiceReadiness() async throws {
        try await run(mode: "slow") { context in
            _ = try await prepare(context)
            #expect(try context.fixture.events().isEmpty)
        }
    }
    @Test func v3ExecUsesServerAndActualOwnerPID() async throws {
        try await run { context in
            var env = try await prepare(context); env.removeValue(forKey: "FAKE_TUI_WAIT")
            let bridge = try #require(env["MUXHAVEN_OPENCODE_BRIDGE_ID"])
            let (child, handle, _) = try process(context, args: ["opencode-exec-v3", bridge, "--", context.fixture.executable.path, "--prompt", "serve \"雪\""], environment: env, wrapPID: true)
            defer { try? handle.close() }
            try await execute(child)
            #expect(child.terminationStatus == 7)
            let events = try context.fixture.events()
            let raw = try #require(events.first(where: { $0.hasPrefix("tui-argv:") }))
            let argv = try JSONDecoder().decode([String].self, from: Data(raw.dropFirst("tui-argv:".count).utf8))
            #expect(argv.first == "--server")
            #expect(Array(argv.dropFirst(2)) == ["--prompt", "serve \"雪\""])
            #expect(!argv.contains("--standalone"))
            #expect(events.contains("tui-pid:\(child.processIdentifier)|\(child.processIdentifier)"))
            #expect(events.contains("tui-auth:present"))
            // A consumed receipt cannot be replayed into another service lease.
            let (replay, replayHandle, _) = try process(context, args: ["opencode-exec-v3", bridge, "--", context.fixture.executable.path], environment: env, wrapPID: true)
            defer { try? replayHandle.close() }
            try await execute(replay); #expect(replay.terminationStatus == 3)
        }
    }
    @Test(arguments: [false, true])
    func killedAfterReserveOrBindDoesNotLeakLease(bound: Bool) async throws {
        try await run(mode: bound ? "ready" : "slow") { context in
            let env = try await prepare(context), bridge = try #require(env["MUXHAVEN_OPENCODE_BRIDGE_ID"])
            let input = Pipe()
            let (child, handle, _) = try process(context, args: ["opencode-exec-v3", bridge, "--", context.fixture.executable.path], environment: env, wrapPID: true, input: input)
            defer { try? handle.close(); try? input.fileHandleForWriting.close() }
            let execution = Task { try await execute(child) }
            do {
                let deadline = ContinuousClock.now + .seconds(5)
                let marker = bound ? "tui-auth:present" : "start"
                while try !context.fixture.events().contains(marker), .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                try #require(context.fixture.events().contains(marker))
                child.terminate(); try await execution.value
                let end = ContinuousClock.now + .seconds(5)
                while try !context.fixture.events().contains("eof"), .now < end { try await Task.sleep(for: .milliseconds(10)) }
                #expect(try context.fixture.events().contains("eof"))
            } catch {
                if child.isRunning { child.terminate() }
                _ = await execution.result
                throw error
            }
        }
    }
    @Test func shell225UsesSharedServiceWithoutLegacyPort() async throws {
        // The exact 2.2.5 receipt is accepted by the production v3 shell hook path. The
        // child receives the Host-owned server environment, never a legacy v1 port.
        try await run { context in
            var env = try await prepare(context)
            env.removeValue(forKey: "FAKE_TUI_WAIT")
            let bridge = try #require(env["MUXHAVEN_OPENCODE_BRIDGE_ID"])
            let (child, handle, _) = try process(context, args: ["opencode-exec-v3", bridge, "--",
                context.fixture.executable.path, "--prompt", "serve \"雪\""], environment: env, wrapPID: true)
            defer { try? handle.close() }
            try await execute(child)
            #expect(child.terminationStatus == 7)
            let events = try context.fixture.events()
            let raw = try #require(events.first(where: { $0.hasPrefix("tui-argv:") }))
            let argv = try JSONDecoder().decode([String].self, from: Data(raw.dropFirst("tui-argv:".count).utf8))
            #expect(argv.first == "--server")
            #expect(!argv.contains("--port"))
            #expect(!argv.contains("--standalone"))
            #expect(events.contains("tui-pid:\(child.processIdentifier)|\(child.processIdentifier)"))
        }
    }

    @Test func launchCancellationCannotEndAnotherClient() async throws {
        try await run { context in
            let firstEnv = try await prepare(context), secondEnv = try await prepare(context)
            let firstBridge = try #require(firstEnv["MUXHAVEN_OPENCODE_BRIDGE_ID"])
            let secondBridge = try #require(secondEnv["MUXHAVEN_OPENCODE_BRIDGE_ID"])
            let firstInput = Pipe(), secondInput = Pipe()
            let (first, firstHandle, _) = try process(context, args: ["opencode-exec-v3", firstBridge, "--", context.fixture.executable.path], environment: firstEnv, wrapPID: true, input: firstInput)
            let (second, secondHandle, _) = try process(context, args: ["opencode-exec-v3", secondBridge, "--", context.fixture.executable.path], environment: secondEnv, wrapPID: true, input: secondInput)
            defer { try? firstHandle.close(); try? secondHandle.close(); try? firstInput.fileHandleForWriting.close(); try? secondInput.fileHandleForWriting.close() }
            let a = Task { try await execute(first) }, b = Task { try await execute(second) }
            do {
                let deadline = ContinuousClock.now + .seconds(5)
                while try context.fixture.events().filter({ $0.hasPrefix("tui-argv:") }).count < 2, .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                try #require(context.fixture.events().filter { $0.hasPrefix("tui-argv:") }.count == 2)
                first.terminate(); try await a.value
                try await Task.sleep(for: .milliseconds(100))
                #expect(second.isRunning)
                #expect(try context.fixture.events().filter { $0 == "start" }.count == 1)
                #expect(try !context.fixture.events().contains("eof"))
                second.terminate(); try await b.value
            } catch {
                if first.isRunning { first.terminate() }; if second.isRunning { second.terminate() }
                _ = await a.result; _ = await b.result; throw error
            }
        }
    }

    @Test func explicitNativeModesPassThroughUnchanged() {
        for argv in [["--standalone"], ["--server", "http://127.0.0.1:12345"], ["serve"], ["--unknown"]] {
            #expect(!OpenCodeInvocation.isManagedTUI(argv))
        }
        #expect(OpenCodeInvocation.isManagedTUI(["--prompt", "serve", "project"]))
    }
}
#endif
