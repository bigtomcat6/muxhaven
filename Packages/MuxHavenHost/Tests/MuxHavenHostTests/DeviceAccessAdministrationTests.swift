#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Deterministic synthetic coverage for the additive local-owner LAN status
/// and explicit sharing authorization seam. No live network, Keychain or
/// listener is exercised; this checkpoint keeps the service dormant and
/// reports honest unavailable status instead of fabricating availability.
@Suite(.timeLimit(.minutes(1)))
struct DeviceAccessAdministrationTests {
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
        #expect(!info.supportsDeviceAccessAdministration)
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })
        await #expect(throws: DeviceAdministrationError.self) {
            _ = try await client.lanSharingStatus(for: owner)
        }
        await #expect(throws: DeviceAdministrationError.self) {
            _ = try await client.authorizeLANSharing(
                interface: "lo0", address: "127.0.0.1", for: owner)
        }
        // The client refused from the negotiated hello; no administration
        // frame reached a Host that did not advertise the revision.
        #expect(await server.deviceAdministrationFrameCountForTesting() == 0)
        await client.disconnect()
    }

    @Test func statusIsReadOnlyAndDoesNotCreateNamespaceStore() async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        defer { server.stop() }
        let client = RemoteTerminalHost(paths: fixture.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        #expect(info.supportsDeviceAccessAdministration)
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })
        let status = try await client.lanSharingStatus(for: owner)
        #expect(!status.enabled)
        #expect(status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        #expect(status.problem != nil)
        // A read-only status must never create the namespace inbound store,
        // activate identity or start a listener.
        #expect(await server.deviceAdministrationFrameCountForTesting() == 1)
        await client.disconnect()
    }

    @Test func authorizeRejectsWrongOwnerBeforeSendingFrame() async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        defer { server.stop() }
        let client = RemoteTerminalHost(paths: fixture.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        #expect(info.supportsDeviceAccessAdministration)
        let wrong = HostReference(hostID: UUID(), generation: UUID())
        await #expect(throws: RemoteControlAccessError.self) {
            _ = try await client.authorizeLANSharing(
                interface: "lo0", address: "127.0.0.1", for: wrong)
        }
        // The client-side owner check runs before any frame is sent.
        #expect(await server.deviceAdministrationFrameCountForTesting() == 0)
        await client.disconnect()
    }

    @Test func authorizeRefusesWithoutDurablePolicyOrLiveAddress() async throws {
        let fixture = try RPCHostFixture()
        defer { fixture.cleanup() }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        defer { server.stop() }
        let client = RemoteTerminalHost(paths: fixture.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })
        // No durable enabled policy exists for this unmanaged fixture Host,
        // so the authorization must refuse with an administration error
        // rather than fabricating availability or opening a listener.
        await #expect(throws: DeviceAdministrationError.self) {
            _ = try await client.authorizeLANSharing(
                interface: "lo0", address: "127.0.0.1", for: owner)
        }
        #expect(await server.deviceAdministrationFrameCountForTesting() == 1)
        await client.disconnect()
    }

    /// The synthetic injected authorization path proves the exact handoff from
    /// the verified Unix owner route into the existing managed service seam:
    /// status before authorization creates nothing; the explicit current
    /// numeric selection authorizes the exact running generation, opens its
    /// namespace store and identity, and still starts no listener.
    @Test func exactSyntheticAuthorizationHandsOffWithoutListener() async throws {
        let identity = try LANSharingServiceTests.syntheticIdentity()
        let f = try LANSharingServiceTests.Fixture(identityProvider: { _ in identity })
        try await f.publish()
        try f.enablePolicy(interface: "lo0", address: "127.0.0.1")
        await f.host.startLANSharingForTesting(
            ownership: f.ownership, directory: f.remote,
            identityProvider: { _ in identity })
        let service = try #require(await f.host.lanSharingForTesting)

        let server = HostRPCServer(host: f.host, paths: f.ownership.paths,
                                   ownership: f.ownership)
        try server.start()
        defer { server.stop() }
        let client = RemoteTerminalHost(paths: f.ownership.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })

        // Dormant before authorization: the durable policy and identity are not
        // read as authority, and no namespace inbound store is created.
        let before = try await client.lanSharingStatus(for: owner)
        #expect(!before.enabled && before.boundEndpoint == nil)
        #expect(before.availability == .unavailable)
        #expect(!f.hasNamespaceStore)
        #expect(await service.trustForTesting() == nil)

        // A stale or foreign numeric selection is refused without mutation.
        await #expect(throws: DeviceAdministrationError.self) {
            _ = try await client.authorizeLANSharing(
                interface: "lo0", address: "10.255.255.1", for: owner)
        }
        #expect(!f.hasNamespaceStore)
        #expect(await service.trustForTesting() == nil)

        let after = try await client.authorizeLANSharing(
            interface: "lo0", address: "127.0.0.1", for: owner)
        #expect(!after.enabled)
        #expect(after.boundEndpoint == nil)
        #expect(after.deviceID == identity.deviceID)
        #expect(after.interface == "lo0" && after.address == "127.0.0.1")
        #expect(after.availability == .unavailable)
        #expect(after.problem == "LAN listener start is disabled in this build")
        #expect(f.hasNamespaceStore)
        #expect(await service.trustForTesting() != nil)

        await client.disconnect()
        await f.finish()
    }

    /// A negotiated Host that rejects the request with an ordinary Host failure
    /// must keep that failure honest; it is not reported as the pre-negotiation
    /// `.unsupported` refusal. The typed administration refusal stays typed.
    @Test func negotiatedOrdinaryFailureIsNotReportedAsUnsupported() async throws {
        let ordinary = try SyntheticAdministrationServer(
            body: .failure(.launchFailed("The background Host operation is unavailable")))
        defer { ordinary.stop() }
        let client = RemoteTerminalHost(paths: ordinary.paths)
        _ = await client.sessions()
        let info = try #require(await client.runtimeInfo())
        #expect(info.supportsDeviceAccessAdministration)
        let owner = try #require(info.hostID.flatMap { hostID in
            info.generation.map { HostReference(hostID: hostID, generation: $0) }
        })
        do {
            _ = try await client.lanSharingStatus(for: owner)
            Issue.record("An ordinary Host failure was reported as success")
        } catch let error as TerminalHostError {
            #expect(error == .launchFailed("The background Host operation is unavailable"))
        } catch {
            Issue.record("Ordinary Host failure was remapped: \(error)")
        }
        #expect(ordinary.administrationFrames == 1)
        await client.disconnect()

        let typed = try SyntheticAdministrationServer(body: .deviceAccessFailure(.invalidSelection))
        defer { typed.stop() }
        let typedClient = RemoteTerminalHost(paths: typed.paths)
        _ = await typedClient.sessions()
        let typedInfo = try #require(await typedClient.runtimeInfo())
        let typedOwner = try #require(typedInfo.hostID.flatMap { hostID in
            typedInfo.generation.map { HostReference(hostID: hostID, generation: $0) }
        })
        do {
            _ = try await typedClient.authorizeLANSharing(
                interface: "lo0", address: "127.0.0.1", for: typedOwner)
            Issue.record("A typed administration refusal was reported as success")
        } catch let error as DeviceAdministrationError {
            #expect(error == .invalidSelection)
        } catch {
            Issue.record("Typed administration refusal was remapped: \(error)")
        }
        #expect(typed.administrationFrames == 1)
        await typedClient.disconnect()
    }
}

/// Test-only verified-Unix Host boundary. It advertises the administration
/// revision and answers the device administration frame with one controlled
/// body; it starts no service, store or identity.
private final class SyntheticAdministrationServer: @unchecked Sendable {
    let paths: HostServicePaths
    private let body: HostResponse.Body
    private let hostID = UUID()
    private let generation = UUID()
    private let listener: Int32
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var parsedFrames = 0

    var administrationFrames: Int { lock.withLock { parsedFrames } }

    init(body: HostResponse.Body) throws {
        self.body = body
        paths = try HostServicePaths(namespace: "test.admin." + UUID().uuidString,
                                     base: URL(fileURLWithPath: "/private/tmp"))
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener)
            throw POSIXError(.EIO)
        }
        group.enter()
        Thread.detachNewThread { [self] in
            defer { group.leave() }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            let peer = HostSocketConnection(descriptor: fd, maxReceived: 1_048_576)
            peer.start(onFrame: { [weak self, weak peer] data in
                guard let self, let peer else { return }
                do {
                    let request = try JSONDecoder().decode(HostRequest.self, from: data)
                    let response: HostResponse
                    switch request.operation {
                    case .hello:
                        response = HostResponse(id: request.id, generation: generation,
                                                body: .hello(HostHello(
                                                    version: HostHello.version, hostID: hostID,
                                                    generation: generation,
                                                    deviceAccessRevision: 1,
                                                    deviceAccessAdministrationRevision: 1)))
                    case .list:
                        response = HostResponse(id: request.id, generation: generation,
                                                body: .sessions([], false))
                    case .deviceAdministration:
                        lock.withLock { parsedFrames += 1 }
                        response = HostResponse(id: request.id, generation: generation, body: body)
                    default:
                        response = HostResponse(id: request.id, generation: generation, body: .ok)
                    }
                    try peer.send(response)
                } catch { peer.close() }
            }, onClose: {})
        }
    }

    func stop() {
        _ = shutdown(listener, SHUT_RDWR)
        group.wait()
        Darwin.close(listener)
        try? FileManager.default.removeItem(at: paths.directory)
    }
}
#endif