#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

extension HostRPCTests {
    private enum ConversationRPCTestFailure: Error { case capture, timeout }

    private func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw ConversationRPCTestFailure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func conversationTabsRequireOwnedCurrentController() async throws {
        let fixture = try OpenCodeServiceFixture.make(version: "2.2.5")
        let systemDirectory = fixture.root.appendingPathComponent("system")
        let runtimeBase = try PrivateRuntimeDirectory.prepare(
            at: URL(fileURLWithPath: "/tmp/mh13-rpc-runtime")
        )
        var environment = fixture.environment
        environment["PATH"] = fixture.root.path + ":/usr/bin:/bin"
        let local = LocalTerminalHost(
            configuration: HostConfiguration(runtimeBase: runtimeBase),
            monitorSession: .shared,
            environment: environment,
            repositoryExecutable: URL(fileURLWithPath: "/usr/bin/git"),
            loginShell: "/bin/sh",
            loginEnvironmentCapture: { _, _, _ in throw ConversationRPCTestFailure.capture },
            captureOpenCodeService: { runtime, captureEnvironment, directory in
                try OpenCodeServiceSnapshot.capture(
                    runtime: runtime, environment: captureEnvironment, workingDirectory: directory,
                    until: .now + .seconds(2), systemDirectory: systemDirectory, preferenceSources: []
                )
            }
        )
        let store = try SessionStore(directory: fixture.root.appendingPathComponent("store"))
        let host = try PersistentTerminalHost(
            local: local, store: store, recoveryValidator: { _, _ in }
        )
        let paths = try HostServicePaths(
            namespace: "test.conversation.tabs." + UUID().uuidString, base: fixture.root
        )
        let server = HostRPCServer(host: host, paths: paths); try server.start()
        let owner = RemoteTerminalHost(paths: paths), viewer = RemoteTerminalHost(paths: paths)
        do {
            let session = try await owner.createConversation(
                OpenCodeConversationRequest(workingDirectory: fixture.root.path)
            )
            let a = try await owner.attachConversation(session.id)
            let b = try await viewer.attachConversation(session.id)
            #expect(a.controlling); #expect(!b.controlling)
            try await eventually {
                await owner.sessions().first { $0.id == session.id }?
                    .openCodeNativeTabs?.snapshot.complete == true
            }
            let state = try #require(
                await owner.sessions().first { $0.id == session.id }?.openCodeNativeTabs
            )
            try await owner.performOpenCodeTabOperation(
                session.id, attachmentID: a.id, bridgeID: state.bridgeID,
                layoutGeneration: state.snapshot.layoutGeneration, operation: .new
            )
            try await eventually {
                await owner.sessions().first { $0.id == session.id }?
                    .openCodeNativeTabs?.snapshot.route == .home
            }
            let current = try #require(
                await owner.sessions().first { $0.id == session.id }?.openCodeNativeTabs
            )
            do {
                try await viewer.performOpenCodeTabOperation(
                    session.id, attachmentID: b.id, bridgeID: current.bridgeID,
                    layoutGeneration: current.snapshot.layoutGeneration, operation: .new
                )
                Issue.record("A noncontroller conversation attachment must not dispatch tabs")
            } catch {
                #expect(error as? TerminalHostError == .openCodeTabs(.readOnly))
            }
            do {
                try await owner.performOpenCodeTabOperation(
                    session.id, attachmentID: UUID(), bridgeID: current.bridgeID,
                    layoutGeneration: current.snapshot.layoutGeneration, operation: .new
                )
                Issue.record("A foreign attachment identity must not dispatch tabs")
            } catch {
                #expect(error as? TerminalHostError == .openCodeTabs(.cancelled))
            }
            do {
                try await owner.performOpenCodeTabOperation(
                    session.id, attachmentID: a.id, bridgeID: current.bridgeID,
                    layoutGeneration: current.snapshot.layoutGeneration + 1, operation: .new
                )
                Issue.record("A stale layout generation must be refused")
            } catch {
                #expect(error as? TerminalHostError == .openCodeTabs(.staleTarget))
            }
            try await viewer.takeControl(session.id)
            do {
                try await owner.performOpenCodeTabOperation(
                    session.id, attachmentID: a.id, bridgeID: current.bridgeID,
                    layoutGeneration: current.snapshot.layoutGeneration, operation: .new
                )
                Issue.record("A revoked controller must not dispatch tabs")
            } catch {
                #expect(error as? TerminalHostError == .openCodeTabs(.readOnly))
            }
            try await viewer.performOpenCodeTabOperation(
                session.id, attachmentID: b.id, bridgeID: current.bridgeID,
                layoutGeneration: current.snapshot.layoutGeneration, operation: .new
            )
            #expect(await owner.sessions().first { $0.id == session.id }?.process == .running)
        } catch {
            await owner.disconnect(); await viewer.disconnect(); server.stop(); await host.shutdown()
            throw error
        }
        await owner.disconnect(); await viewer.disconnect(); server.stop(); await host.shutdown()
    }

    @Test func nativeTabOperationsUseOwnedVirtualAttachmentAndNeverTakeControl() async throws {
        let dir = URL(fileURLWithPath: "/private/tmp/tab-rpc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try PersistentTerminalHost(local: LocalTerminalHost(configuration: .init(runtimeBase: dir)), store: SessionStore(directory: dir.appendingPathComponent("db")))
        #expect(await host.runtimeInfo()?.openCodeNativeTabsRevision == 1)
        #expect(await host.runtimeInfo()?.openCodeSharedServiceRevision == 1)
        #expect(await host.runtimeInfo()?.openCodeTabAttentionRevision == 1)
        let paths = try HostServicePaths(namespace: "test.tabs." + UUID().uuidString, base: dir)
        let server = HostRPCServer(host: host, paths: paths); try server.start(); defer { server.stop() }
        let owner = RemoteTerminalHost(paths: paths), viewer = RemoteTerminalHost(paths: paths)
        let terminal = try await owner.create(.init(executable: "/bin/cat", workingDirectory: "/tmp", title: "fixture", harness: .shell))
        let a = try await owner.attach(terminal.id, openCodeNativeTabsRevision: 1)
        let b = try await viewer.attach(terminal.id, openCodeNativeTabsRevision: 1)
        #expect(await owner.runtimeInfo()?.openCodeNativeTabsRevision == 1)
        #expect(await owner.runtimeInfo()?.openCodeSharedServiceRevision == 1)
        #expect(await owner.runtimeInfo()?.openCodeTabAttentionRevision == 1)
        #expect(a.controlling); #expect(!b.controlling)
        do {
            try await owner.performOpenCodeTabOperation(terminal.id, attachmentID: a.id, bridgeID: UUID(), layoutGeneration: 1, operation: .new)
            Issue.record("A shell has no tab projection")
        } catch { #expect(error as? TerminalHostError == .openCodeTabs(.unavailable)) }
        do {
            try await viewer.performOpenCodeTabOperation(terminal.id, attachmentID: b.id, bridgeID: UUID(), layoutGeneration: 1, operation: .new)
            Issue.record("A viewer cannot dispatch")
        } catch { #expect(error as? TerminalHostError == .openCodeTabs(.readOnly)) }
        try await viewer.setOpenCodeTabsPresentation(terminal.id, attachmentID: b.id, bridgeID: UUID(), layoutGeneration: 1, reportSequence: 1, ready: false)
        try await owner.sendInput([120, 13], to: terminal.id)
        do {
            try await owner.performOpenCodeTabOperation(terminal.id, attachmentID: b.id, bridgeID: UUID(), layoutGeneration: 1, operation: .new)
            Issue.record("A foreign virtual identity cannot be used")
        } catch { #expect(error as? TerminalHostError == .openCodeTabs(.cancelled)) }
        try await viewer.takeControl(terminal.id)
        do {
            try await owner.performOpenCodeTabOperation(terminal.id, attachmentID: a.id, bridgeID: UUID(), layoutGeneration: 1, operation: .new)
            Issue.record("A revoked grant cannot dispatch")
        } catch { #expect(error as? TerminalHostError == .openCodeTabs(.readOnly)) }
        await owner.disconnect(); await viewer.disconnect(); await host.shutdown()
    }

    @Test func synchronizationIsClientLocalAndNeverBecomesAWireTag() {
        if WirePresentation(.synchronization(false)) != nil { Issue.record("Client-local synchronization must have no wire encoding") }
    }
    @Test func oldHostReceivesNoNewOperationTags() async throws {
        let paths = try HostServicePaths(namespace: "test.legacy.tabs." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let legacy = try LegacyTabTestServer(paths: paths); defer { legacy.stop(); try? FileManager.default.removeItem(at: paths.directory) }
        let client = RemoteTerminalHost(paths: paths), terminal = TerminalSessionID()
        let attached = try await client.attach(terminal, openCodeNativeTabsRevision: 1)
        #expect(await client.sessions().isEmpty)
        try await client.sendInput([120], to: terminal); try await client.resize(terminal, columns: 80, rows: 24)
        do {
            try await client.performOpenCodeTabOperation(terminal, attachmentID: attached.id, bridgeID: UUID(), layoutGeneration: 1, operation: .new)
            Issue.record("Old Host must reject new capability locally")
        } catch { #expect(error as? TerminalHostError == .openCodeTabs(.unsupported)) }
        do {
            try await client.setOpenCodeTabsPresentation(terminal, attachmentID: attached.id, bridgeID: UUID(), layoutGeneration: 1, reportSequence: 1, ready: true)
            Issue.record("Old Host must reject readiness locally")
        } catch { #expect(error as? TerminalHostError == .openCodeTabs(.unsupported)) }
        #expect(legacy.operations.filter { ["attachWithOpenCodeTabs", "openCodeTabOperation", "openCodeTabsPresentation"].contains($0) }.isEmpty)
        #expect(legacy.operations.contains("attach")); #expect(legacy.operations.contains("input")); #expect(legacy.operations.contains("resize"))
        await client.disconnect()
    }
}

/// Test-only legacy boundary. The lock owns connection/call snapshots; stop joins its one accept worker.
private final class LegacyTabTestServer: @unchecked Sendable {
    private let lock = NSLock(), group = DispatchGroup()
    private let listener: Int32
    private let generation = UUID(), real = UUID(), hostID = UUID()
    private var connection: HostSocketConnection?, stopped = false, calls: [String] = []
    var operations: [String] { lock.withLock { calls } }
    init(paths: HostServicePaths) throws {
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        var address = try hostSocketAddress(paths.socket)
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard result == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 1) == 0 else { Darwin.close(listener); throw POSIXError(.EIO) }
        group.enter()
        Thread.detachNewThread { [self] in
            defer { group.leave() }
            let fd = accept(listener, nil, nil); guard fd >= 0 else { return }
            let peer = HostSocketConnection(descriptor: fd, maxReceived: 1_048_576)
            lock.withLock { connection = peer }
            peer.start(onFrame: { [weak self, weak peer] bytes in
                guard let self, let peer else { return }
                do {
                    let request = try JSONDecoder().decode(HostRequest.self, from: bytes)
                    let object = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
                    let tags = object["operation"] as! [String: Any]
                    lock.withLock { calls.append(tags.keys.first!) }
                    let body: HostResponse.Body
                    switch request.operation {
                    case .hello: body = .hello(HostHello(version: 1, hostID: hostID, generation: generation))
                    case .attach: body = .attachment(real, true)
                    case .list: body = .sessions([], false)
                    default: body = .ok
                    }
                    try peer.send(HostResponse(id: request.id, generation: generation, body: body))
                    if case .attach = request.operation {
                        try peer.send(HostResponse(id: request.id, generation: generation, sequence: 0, body: .update(.bytes(Data([27, 99])))))
                    }
                } catch { peer.close() }
            }, onClose: {})
        }
    }
    func stop() {
        let should = lock.withLock { if stopped { return false }; stopped = true; return true }
        guard should else { return }; _ = shutdown(listener, SHUT_RDWR); group.wait(); Darwin.close(listener)
        lock.withLock { connection }?.close()
    }
    deinit { stop() }
}
#endif
