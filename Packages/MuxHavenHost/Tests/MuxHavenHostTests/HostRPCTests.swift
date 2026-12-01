#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(1)))
struct HostRPCTests {
    @Test func attachmentRetriesAfterTemporaryServiceUnavailability() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MH-rpc-retry-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: SessionStore(directory: dir))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        try server.start()
        let client = RemoteTerminalHost(paths: paths, ensureService: { throw TerminalHostError.notRunning })
        let terminal = try await client.create(TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp", title: "fixture", harness: .shell))
        let attachment = try await client.attach(terminal.id)
        let receiving = Task { for await _ in attachment.updates {} }
        server.stop()
        try await Task.sleep(for: .milliseconds(1500))
        let replacement = HostRPCServer(host: host, paths: paths)
        try replacement.start(); defer { replacement.stop() }
        var resumed = false
        for _ in 0..<60 {
            if (try? await client.sendInput([120,13], to: terminal.id)) != nil { resumed = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(resumed)
        #expect(await host.sessions().first?.id == terminal.id)
        await client.disconnect(); receiving.cancel(); await host.shutdown()
    }
    @Test func clientDisconnectKeepsTheSameTerminalAlive() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MH-rpc-db-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let host = try PersistentTerminalHost(local: local, store: SessionStore(directory: dir))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        try server.start(); defer { server.stop() }
        let first = RemoteTerminalHost(paths: paths)
        let created = try await first.create(TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        let attachment = try await first.attach(created.id)
        #expect(attachment.controlling)
        await first.disconnect()
        let second = RemoteTerminalHost(paths: paths)
        let reconnected = await second.sessions()
        #expect(reconnected.count == 1)
        #expect(reconnected.first?.id == created.id)
        #expect(reconnected.first?.process.isLive == true)
        await second.setMaintenance(true)
        await #expect(throws: (any Error).self) {
            _ = try await second.create(TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "blocked", harness: .shell))
        }
        #expect(await second.sessions().first?.process.isLive == true)
        await second.setMaintenance(false)
        try await second.terminateForQuit([created.id])
        #expect(await second.sessions().first?.retentionReason == .quit)
        await second.disconnect()
        await host.shutdown()
    }
    @Test func simultaneousColdRequestsShareACompleteHandshake() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MH-rpc-handshake-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp"))), store: SessionStore(directory: dir))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        try server.start(); defer { server.stop() }
        let client = RemoteTerminalHost(paths: paths)
        let spec = TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["10"], workingDirectory: "/tmp", title: "fixture", harness: .shell)
        async let first = client.create(spec)
        async let second = client.create(spec)
        do {
            let (a, b) = try await (first, second)
            #expect(a.id != b.id)
            try await client.terminateForQuit([a.id, b.id])
            await client.disconnect(); await host.shutdown()
        } catch { await client.disconnect(); await host.shutdown(); throw error }
    }

    @Test func staleGenerationAndExpiredCreationCannotLaunchTasks() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MH-rpc-stale-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp"))), store: SessionStore(directory: dir))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        try server.start(); defer { server.stop() }
        let channel = try HostRPCChannel(paths: paths)
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let stale = try await channel.request(HostRequest(generation: UUID(), operation: .list))
        guard case .failure = stale.body else { Issue.record("A stale generation was accepted"); return }
        let spec = TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "fixture", harness: .shell)
        let expired = try await channel.request(HostRequest(generation: host.generation, issuedAt: Date().addingTimeInterval(-130), operation: .create(spec)))
        guard case .failure = expired.body else { Issue.record("An expired creation was accepted"); return }
        #expect(await host.sessions().isEmpty)
        let id = UUID()
        let request = HostRequest(id: id, generation: host.generation, operation: .create(spec))
        let a = try await channel.request(request)
        let b = try await channel.request(request)
        guard case .session(let first) = a.body, case .session(let second) = b.body else { Issue.record("Fixture creation failed"); return }
        #expect(first.id == second.id)
        #expect(await host.sessions().count == 1)
        try await host.terminateForQuit([first.id]); channel.close(); await host.shutdown()
    }

    /// An older catalogue record and an older Host must stay readable, and the newer GUI has to
    /// explain what those status details cannot show.
    @Test func legacyCatalogueAndOlderHostKeepStatusDetailsExplicitlyLimited() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MH-rpc-legacy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SessionStore(directory: dir)
        let terminal = TerminalSession(title: "Legacy", workingDirectory: "/tmp/legacy", harness: .claudeCode,
                                       harnessSessionID: HarnessSessionID("ses-legacy"), process: .exited(code: 0))
        let record = RetainedSession(generation: UUID(), terminal: terminal)
        // The stored payload is a catalogue written before permissionTool/transport existed.
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        var legacyTerminal = try #require(legacy["terminal"] as? [String: Any])
        legacyTerminal["activity"] = [
            "harness": "claudeCode", "capabilities": 139, "ended": true,
            "status": ["agent": "waitingForInput", "monitoring": "pushOnly", "isStale": false,
                       "attentionSequence": 1,
                       "evidence": ["source": "claudeHook", "event": "session.status", "observedAt": 1_000,
                                    "pendingRequests": 1, "backgroundTasks": 0]]
        ]
        legacy["terminal"] = legacyTerminal
        try store.execute("INSERT INTO records(id,terminal,active,generation,updated,payload) VALUES(?,?,?,?,?,?)", [
            .text(record.id.rawValue.uuidString), .text(terminal.id.rawValue.uuidString), .integer(0),
            .text(record.generation.uuidString), .double(1_000),
            .data(try JSONSerialization.data(withJSONObject: legacy))
        ])
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths); try server.start(); defer { server.stop() }
        let client = RemoteTerminalHost(paths: paths)
        let listed = try #require(await client.sessions().first)
        #expect(listed.id == terminal.id)
        #expect(listed.activity?.status.evidence?.source == .claudeHook)
        #expect(listed.activity?.status.evidence?.permissionTool == nil)
        #expect(listed.activity?.status.evidence?.transport == nil)
        #expect(listed.activity?.status.attentionSequence == 1)

        let hello = try #require(try await client.runtimeInfo()?.buildIdentity)
        #expect(hello.statusRevision == RuntimeBuildIdentity.currentStatusRevision)
        #expect(RuntimeBuildIdentity(version: hello.version, build: hello.build, statusRevision: 3)
            .statusRevision < RuntimeBuildIdentity.currentStatusRevision)
        await client.disconnect(); await host.shutdown()
    }

    @Test func overlappingCatalogueSnapshotsShareABoundedBudget() throws {        var pair: [Int32] = [-1,-1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let connection = HostSocketConnection(descriptor: pair[0], maxReceived: 1_048_576)
        defer { connection.close(); Darwin.close(pair[1]) }
        try connection.send(Data(repeating: 65, count: 2_097_152), snapshot: true)
        try connection.send(Data(repeating: 66, count: 2_097_152), snapshot: true)
        #expect(!connection.isClosed)
        // Still bounded: an oversized queued aggregate fails without blocking the owner.
        for _ in 0..<40 { if (try? connection.send(Data(repeating: 67, count: 2_097_152), snapshot: true)) == nil { break } }
        #expect(connection.isClosed)
    }
    @Test func blockedWriterHasABoundedQueueAndDisconnects() throws {
        var pair: [Int32] = [-1,-1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let connection = HostSocketConnection(descriptor: pair[0], maxReceived: 1_048_576)
        defer { connection.close(); Darwin.close(pair[1]) }
        let start = ContinuousClock.now
        try connection.send(Data(repeating: 65, count: 2_097_152), snapshot: true)
        for _ in 0..<50 { if (try? connection.send(Data(repeating: 66, count: 65_536))) == nil { break } }
        #expect(connection.isClosed)
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test func secondClientNeedsControlAndCannotReplaceTheOwner() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MH-rpc-control-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let host = try PersistentTerminalHost(local: local, store: SessionStore(directory: dir))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        try server.start(); defer { server.stop() }
        let otherServer = HostRPCServer(host: host, paths: paths)
        #expect(throws: (any Error).self) { try otherServer.start() }
        let owner = RemoteTerminalHost(paths: paths), viewer = RemoteTerminalHost(paths: paths)
        let terminal = try await owner.create(TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp", title: "fixture", harness: .shell))
        let controlled = try await owner.attach(terminal.id)
        let observed = try await viewer.attach(terminal.id)
        #expect(controlled.controlling)
        #expect(!observed.controlling)
        await #expect(throws: (any Error).self) { try await viewer.sendInput([120], to: terminal.id) }
        await owner.detach(controlled.id)
        try await viewer.takeControl(terminal.id)
        try await viewer.sendInput([120,13], to: terminal.id)
        try await viewer.terminateForQuit([terminal.id])
        await owner.disconnect(); await viewer.disconnect(); await host.shutdown()
    }
}
#endif
