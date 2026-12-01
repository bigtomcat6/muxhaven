#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private actor RecoveryGate {
    var waiting = false
    var release: CheckedContinuation<Void, Never>?
    func wait() async { waiting = true; await withCheckedContinuation { release = $0 } }
    func ready() -> Bool { waiting }
    func open() { release?.resume(); release = nil }
}
private actor ReplyCount { var value = 0; func add() { value += 1 } }
@Suite(.timeLimit(.minutes(1)))
struct RetentionReviewTests {
    func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MH-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
    @Test func recoveryPreservesNewMetadataAndDoesNotUndoForget() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let work = dir.appendingPathComponent("work"); try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        let store = try SessionStore(directory: dir), gate = RecoveryGate()
        let terminal = TerminalSession(title: "OpenCode", workingDirectory: work.path, harness: .opencode, process: .interrupted,
            openCodeResume: OpenCodeResumeContext(sessionID: HarnessSessionID("ses_fixture"), launch: .init(workingDirectory: work.path, home: dir.path)))
        let record = RetainedSession(generation: UUID(), terminal: terminal); try store.save(record)
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store, recoveryValidator: { _,_ in await gate.wait() })
        let recovery = Task { try? await host.recover(terminal.id, configuration: nil, operationID: UUID()) }
        for _ in 0..<100 { if await gate.ready() { break }; try await Task.sleep(for: .milliseconds(10)) }
        try await host.mutateMetadata(terminal.id, mutation: .rename("Committed during validation"))
        await #expect(throws: TerminalHostError.stillRunning) { try await host.forget(terminal.id) }
        try FileManager.default.removeItem(at: work) // Force spawn failure without launching any agent.
        await gate.open(); _ = await recovery.value
        #expect(try store.record(id: record.id)?.terminal.metadata?.customName == "Committed during validation")
        await host.shutdown()
    }
    @Test func returnToShellIsPreservedAtGenerationReconciliation() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        var terminal = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .running)
        terminal.recoveryHarness = .shell
        let record = RetainedSession(generation: UUID(), terminal: terminal); try store.save(record)
        try store.reconcile(generation: UUID())
        #expect(try store.record(id: record.id)?.terminal.recoveryHarness == .shell)
    }
    @Test func quitFailsWhenObservedExitCannotBeCommitted() async throws {
        let dir = try directory()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path); try? FileManager.default.removeItem(at: dir) }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: SessionStore(directory: dir))
        let script = "trap 'chmod 500 \"$1\"; exit 0' HUP INT TERM; printf READY; while :; do sleep 0.05; done"
        let terminal = try await host.create(TerminalLaunchSpec(executable: "/bin/sh", arguments: ["-c", script, "fixture", dir.path], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        for _ in 0..<100 {
            if (try? await host.preview(terminal.id, lines: 2).joined()).map({ $0.contains("READY") }) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await #expect(throws: (any Error).self) { try await host.terminateForQuit([terminal.id]) }
        #expect((try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue == 0o500)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        #expect(await host.sessions().first?.process.isLive == false)
        await host.shutdown()
    }
    @Test func newLaunchReadsUpdatedPreferenceWithoutRestartingHost() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let preferences = PreferencesStore(directory: dir)
        try preferences.save(Preferences(shellIntegration: false))
        var checkout = URL(fileURLWithPath: #filePath); for _ in 0..<5 { checkout.deleteLastPathComponent() }
        let hookExecutable = checkout.appendingPathComponent(".build/debug/muxhaven-hook")
        // A Host can itself be launched from a MuxHaven terminal. Its stale integration
        // variables must not make an integration-disabled launch look integrated.
        let inherited = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": dir.path,
                         MuxHavenEnvironment.terminalID: UUID().uuidString,
                         MuxHavenEnvironment.statusSocket: "/synthetic/stale-status.sock",
                         MuxHavenEnvironment.hook: "/synthetic/stale-hook",
                         MuxHavenEnvironment.userZDOTDIR: dir.path,
                         "MUXHAVEN_USER_ZDOTDIR_UNSET": "1",
                         MuxHavenEnvironment.terminalRuntime: "/synthetic/stale-runtime",
                         "MUXHAVEN_OPENCODE_CONFIG": "/synthetic/stale-opencode.json"]
        let local = LocalTerminalHost(configuration: HostConfiguration(hookExecutable: hookExecutable, shellIntegration: true),
            monitorSession: .shared, environment: inherited)
        let host = try PersistentTerminalHost(local: local, store: SessionStore(directory: dir), launchPreferences: preferences)
        for enabled in [false, true] {
            try preferences.save(Preferences(shellIntegration: enabled))
            let output = dir.appendingPathComponent(UUID().uuidString)
            let startup = #"print -r -- ${MUXHAVEN_HOOK-unset} > "$OBSERVED""#
            try Data(startup.utf8).write(to: dir.appendingPathComponent(".zshrc"))
            let session = try await host.create(TerminalLaunchSpec(executable: "/bin/zsh", arguments: ["-l", "-i"],
                environment: ["HOME": dir.path, "ZDOTDIR": dir.path, "OBSERVED": output.path], workingDirectory: dir.path, title: "fixture", harness: .shell))
            var hook = ""
            for _ in 0..<100 {
                // Wait for the complete line, not just the redirected file's existence.
                if let data = try? Data(contentsOf: output), let text = String(data: data, encoding: .utf8),
                   text.hasSuffix("\n") {
                    hook = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let expected = enabled ? hookExecutable.path : "unset"
            #expect(hook == expected, "enabled=\(enabled) observed=\(hook) expected=\(expected)")
            try await host.terminateForQuit([session.id])
        }
        await host.shutdown()
    }
    @Test func blankOpenCodeCanBeExplicitlyReopenedWithoutAConversationID() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let configuration = dir.appendingPathComponent("selected.json")
        try Data(#"{"autoupdate":false}"#.utf8).write(to: configuration)
        let reference = OpenCodeConfigurationReference(name: "Selected", path: configuration.path)
        let old = TerminalSession(title: "OpenCode", workingDirectory: dir.path, harness: .opencode, process: .interrupted,
                                  openCodeConfiguration: reference, retentionReason: .interrupted)
        let record = RetainedSession(generation: UUID(), terminal: old); try store.save(record)
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        let target = OpenCodeResumeContext(sessionID: HarnessSessionID(""), launch: .init(workingDirectory: dir.path, home: dir.path))
        // An absent local OpenCode may fail after durable allocation; it must not require a made-up ID.
        _ = try? await host.recover(old.id, configuration: reference, operationID: UUID(), target: target, newConversation: true)
        let next = try #require(try store.record(id: record.id))
        #expect(next.terminal.id != old.id)
        #expect(next.terminal.openCodeConfiguration == reference)
        #expect(next.terminal.openCodeResume == nil)
        await host.shutdown()
    }
    @Test func freshRecoveryWithoutTargetUsesOriginalRecordHarness() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fakeClaude = bin.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexec /bin/sleep 20\n".utf8).write(to: fakeClaude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: fakeClaude.path)
        try Data("export PATH=\"$HOME/bin:/usr/bin:/bin\"\n".utf8)
            .write(to: dir.appendingPathComponent(".zprofile"))
        let store = try SessionStore(directory: dir)
        let terminal = TerminalSession(
            title: "Claude", workingDirectory: dir.path, harness: .claudeCode,
            process: .interrupted, retentionReason: .interrupted)
        let record = RetainedSession(generation: UUID(), terminal: terminal)
        try store.save(record)
        let runtimeBase = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-fresh-" + String(UUID().uuidString.prefix(8)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: runtimeBase,
                                                withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: runtimeBase) }
        let hook = dir.appendingPathComponent("muxhaven-hook")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: hook.path)
        let local = LocalTerminalHost(
            configuration: HostConfiguration(hookExecutable: hook,
                                             runtimeBase: runtimeBase),
            monitorSession: .shared,
            environment: ["HOME": dir.path, "ZDOTDIR": dir.path,
                          "PATH": bin.path + ":/usr/bin:/bin", "TERM": "dumb"])
        let host = try PersistentTerminalHost(local: local, store: store)

        let recovered = try await host.recover(
            terminal.id, configuration: nil, operationID: UUID(),
            target: nil, newConversation: true)

        #expect(recovered.recordID == record.id)
        #expect(recovered.harness == .claudeCode)
        #expect(recovered.openCodeResume == nil)
        #expect(recovered.process.isLive)
        try await host.terminateForQuit([recovered.id])
        await host.shutdown()
    }

    @Test func shellRecoveryKeepsTheTerminalsSelectedOpenCodeReference() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("selected.json"); try Data("{}".utf8).write(to: file)
        let reference = OpenCodeConfigurationReference(name: "Selected", path: file.path)
        let terminal = TerminalSession(title: "Shell", workingDirectory: dir.path, harness: .shell, process: .interrupted, openCodeConfiguration: reference)
        let store = try SessionStore(directory: dir); try store.save(RetainedSession(generation: UUID(), terminal: terminal))
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        let next = try await host.recover(terminal.id, configuration: reference, operationID: UUID())
        #expect(next.openCodeConfiguration == reference)
        try await host.terminateForQuit([next.id]); await host.shutdown()
    }
    @Test func catalogueLargerThanOneMiBRemainsReachable() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        for _ in 0..<300 {
            try store.save(RetainedSession(generation: UUID(), terminal: TerminalSession(title: "Shell",
                workingDirectory: "/tmp/" + String(repeating: "a", count: 4096), harness: .shell, process: .exited(code: 0))))
        }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths); try server.start(); defer { server.stop() }
        let client = RemoteTerminalHost(paths: paths)
        _ = await client.sessions(); await client.loadMoreHistory()
        #expect(await client.sessions().count == 300)
        #expect(await client.availabilityProblem() == nil)
        await client.disconnect(); await host.shutdown()
    }
    @Test func concurrentSameRequestIDRepliesToEveryCaller() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: SessionStore(directory: dir))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths); try server.start(); defer { server.stop() }
        let channel = try HostRPCChannel(paths: paths)
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let request = HostRequest(generation: host.generation, operation: .list), count = ReplyCount()
        let first = Task { _ = try? await channel.request(request); await count.add() }
        let second = Task { _ = try? await channel.request(request); await count.add() }
        for _ in 0..<100 { if await count.value == 2 { break }; try await Task.sleep(for: .milliseconds(10)) }
        #expect(await count.value == 2)
        channel.close(); first.cancel(); second.cancel(); await host.shutdown()
    }
}
#endif
