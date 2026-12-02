#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(1)))
struct RemoteControlRPCTests {
    @Test func oldHostNeverReceivesAdministrationFrames() async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths,
                                   deviceAccessEnabled: false)
        try server.start()
        defer { server.stop() }
        let client = RemoteTerminalHost(paths: fixture.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        #expect(info.supportsDeviceAccess == false)
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await client.remoteControlStatus(for: owner)
        }
        // The client refused from the negotiated hello; no unsupported frame
        // reached a Host that did not advertise the revision.
        #expect(await server.deviceAdministrationFrameCountForTesting() == 0)
        await client.disconnect()
    }

    @Test func administrationIsOwnerBoundAndCanObserveTheLocalController() async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        defer { server.stop() }
        let client = RemoteTerminalHost(paths: fixture.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        #expect(info.supportsDeviceAccess)
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })
        let empty = try await client.remoteControlStatus(for: owner)
        #expect(empty.owner == owner)
        #expect(!empty.sharingEnabled)
        #expect(empty.pendingControl.isEmpty)
        #expect(empty.activeControllers.isEmpty)

        let terminal = try await client.create(TerminalLaunchSpec(
            executable: "/bin/cat", workingDirectory: "/tmp",
            title: "control fixture", harness: .shell))
        let attachment = try await client.attach(terminal.id)
        #expect(attachment.controlling)
        let attached = try await client.remoteControlStatus(for: owner)
        // The roster lists authenticated remote controllers only. The local
        // owner's own attachment remains implicit and is shown as the current
        // controller on a pending remote request.
        #expect(attached.activeControllers.isEmpty)
        await client.detach(attachment.id)
        let detached = try await client.remoteControlStatus(for: owner)
        #expect(detached.activeControllers.isEmpty)

        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await client.remoteControlStatus(for: HostReference(
                hostID: owner.hostID, generation: UUID()))
        }
        let unknown = ControlRequest(
            id: UUID(), deviceID: try DeviceID(spkiSHA256: Data(repeating: 1, count: 32)),
            connectionID: UUID(), generation: owner.generation,
            session: RemoteSessionReference(hostID: owner.hostID,
                                            terminalID: terminal.id),
            attachmentID: UUID())
        await #expect(throws: RemoteControlAccessError.self) {
            try await client.approveRemoteControl(unknown)
        }
        try await client.terminateForQuit([terminal.id])
        await client.disconnect()
    }

    @Test func reclaimValidatesExactOwnerOnTheSendingConnection() async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        defer { server.stop() }
        let observer = RemoteTerminalHost(paths: fixture.paths)
        _ = await observer.sessions()
        let info = try #require(await observer.runtimeInfo())
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })

        // A fresh sender has no cached hello. The owner check must run after
        // it connects, on the exact connection that sends the reclaim frame.
        let sender = RemoteTerminalHost(paths: fixture.paths)
        let terminal = HostedTerminalReference(host: owner,
                                               terminalID: TerminalSessionID())
        try await sender.reclaimRemoteControl(terminal)
        #expect(await server.deviceAdministrationFrameCountForTesting() == 1)

        await #expect(throws: RemoteControlAccessError.self) {
            try await sender.reclaimRemoteControl(HostedTerminalReference(
                host: HostReference(hostID: owner.hostID, generation: UUID()),
                terminalID: terminal.terminalID))
        }
        // The wrong owner is refused before any administration frame.
        #expect(await server.deviceAdministrationFrameCountForTesting() == 1)
        await sender.disconnect()
        await observer.disconnect()
    }

    @Test func legacyControlRejectionUsesTheExistingFailureBody() async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        defer { server.stop() }
        let channel = try HostRPCChannel(paths: fixture.paths)
        defer { channel.close() }
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let created = try await channel.request(HostRequest(
            generation: fixture.host.generation,
            operation: .create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp",
                title: "legacy control failure fixture", harness: .shell))))
        guard case .session(let terminal) = created.body else {
            Issue.record("The fixture terminal was not created")
            return
        }
        // A second local attachment on the same connection takes control; the
        // first attachment is then the legacy non-controller input path.
        let first = try await channel.request(HostRequest(
            generation: fixture.host.generation, operation: .attach(terminal.id)))
        let second = try await channel.request(HostRequest(
            generation: fixture.host.generation, operation: .attach(terminal.id)))
        guard case .attachment(let firstAttachment, true) = first.body,
              case .attachment(_, true) = second.body else {
            Issue.record("The fixture attachments were not synchronized")
            return
        }
        let rejected = try await channel.request(HostRequest(
            generation: fixture.host.generation,
            operation: .input(terminal.id, firstAttachment, Data([65]))))
        switch rejected.body {
        case .failure:
            break
        case .controlFailure(let error):
            Issue.record("Legacy input received the administration-only body: \(error)")
        default:
            Issue.record("Legacy input was not rejected")
        }
        _ = try? await channel.request(HostRequest(
            generation: fixture.host.generation, operation: .terminate(terminal.id)))
    }

    @Test(arguments: [false, true])
    func conversationProducerEndReleasesOnlyItsAttachment(replaced: Bool) async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let terminal = try await fixture.host.create(TerminalLaunchSpec(
            executable: "/bin/cat", workingDirectory: "/tmp", title: "Conversation EOF", harness: .shell))
        let (updates, producer) = AsyncStream<OpenCodeConversationUpdate>.makeStream()
        defer { producer.finish() }
        let conversation = OpenCodeConversationAttachment(
            terminalID: terminal.id, controlling: true, updates: updates)
        producer.yield(.snapshot(sequence: 0, OpenCodeConversationState(
            sessionID: HarnessSessionID("ses_eof"), selectionGeneration: 1)))
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths,
                                  beforeRepositoryAdmission: {}, attachConversation: { id in
            guard id == terminal.id else { throw TerminalHostError.notRunning }
            return conversation
        }, permissionPeerVerifier: { _ in false })
        try server.start()
        defer { server.stop() }

        let channel = try HostRPCChannel(paths: fixture.paths)
        defer { channel.close() }
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let generation = fixture.host.generation
        let request = HostRequest(generation: generation, operation: .attachConversation(terminal.id, 1))
        let (ack, stream) = try await channel.open(request)
        guard case .attachment(conversation.id, true) = ack.body else {
            Issue.record("Expected the conversation to own control before EOF")
            return
        }

        let successor = replaced ? channel : try HostRPCChannel(paths: fixture.paths)
        defer { if !replaced { successor.close() } }
        if !replaced {
            _ = try await successor.request(HostRequest(operation: .hello(HostHello.version)))
        }
        let attach = HostRequest(generation: generation, operation: .attach(terminal.id))
        var successorAck: HostResponse?
        if replaced { successorAck = try await successor.request(attach) }

        producer.finish()
        let ended = await withTaskGroup(of: HostResponse?.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                guard let initial = await iterator.next(), initial.sequence == 0,
                      case .conversation(.snapshot) = initial.body else { return nil }
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let response = await group.next() ?? nil
            group.cancelAll()
            return response
        }
        let notice = try #require(ended, "Expected a request-scoped notification on natural EOF")
        #expect(notice.id == request.id && notice.generation == generation)
        guard case .failure(.notRunning) = notice.body else {
            Issue.record("Expected the existing conversation reattach signal")
            return
        }

        let stale = try await channel.request(HostRequest(generation: generation,
            operation: .takeControl(terminal.id, conversation.id)))
        guard case .failure = stale.body else {
            Issue.record("The ended conversation can still take control")
            return
        }
        if !replaced { successorAck = try await successor.request(attach) }
        guard case .attachment(let current, true) = try #require(successorAck).body else {
            Issue.record("Expected a different attachment to hold control after EOF")
            return
        }
        let input = try await successor.request(HostRequest(generation: generation,
            operation: .input(terminal.id, current, Data([65]))))
        guard case .ok = input.body else {
            Issue.record("EOF must not stop the terminal or revoke the successor's control")
            return
        }
        await fixture.host.shutdown()
        #expect(await server.stopAndJoinForTesting())
    }

    @Test func helloRevisionIsAdditiveForBothDirections() throws {
        let hostID = UUID(), generation = UUID()
        var object: [String: Any] = [
            "version": HostHello.version,
            "hostID": hostID.uuidString,
            "generation": generation.uuidString,
        ]
        let old = try JSONDecoder().decode(
            HostHello.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.deviceAccessRevision == nil)
        #expect(!old.supportsDeviceAccess)

        object["deviceAccessRevision"] = 1
        let current = try JSONDecoder().decode(
            HostHello.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(current.deviceAccessRevision == 1)
        #expect(current.supportsDeviceAccess)

        struct LegacyHostHello: Decodable {
            let version: Int
            let hostID: UUID
            let generation: UUID
        }
        let legacy = try JSONDecoder().decode(
            LegacyHostHello.self, from: JSONEncoder().encode(current))
        #expect(legacy.version == HostHello.version)
        #expect(legacy.hostID == hostID)
        #expect(legacy.generation == generation)
    }
}

private struct RPCHostFixture {
    let root: URL
    let paths: HostServicePaths
    let host: PersistentTerminalHost

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-remote-control-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let catalogue = root.appendingPathComponent("catalogue", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogue, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let store = try SessionStore(directory: catalogue)
        host = try PersistentTerminalHost(local: LocalTerminalHost(), store: store)
        paths = try HostServicePaths(namespace: "test." + UUID().uuidString,
                                     base: URL(fileURLWithPath: "/private/tmp"))
    }

    func cleanup() {
        Task { await host.shutdown() }
        try? FileManager.default.removeItem(at: root)
    }
}
#endif
