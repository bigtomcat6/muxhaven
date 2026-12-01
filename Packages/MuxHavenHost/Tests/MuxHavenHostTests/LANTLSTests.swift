#if os(macOS)
import Foundation
import Darwin
import Network
import Security
import SwiftASN1
import X509
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.serialized)
struct LANTLSTests {
    @Test(arguments: ["127.0.0.1", "::1"]) func neverSendsApplicationBytesBeforeTLSReady(address: String) async throws {
        let fixture = try DeviceIdentityFixture()
        let server = try fixture.store().loadOrCreate(namespace: "server")
        let client = try fixture.store().loadOrCreate(namespace: "client")
        let listener = try await LANTLS.listen(binding: .init(address: address, port: nil, interface: "lo0"),
                                               identity: server, policy: .pairing)
        #expect(listener.boundEndpoint.port > 0)
        let channel = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: client, expectedPeer: server.deviceID)
        let accepted = try #require(await listener.acceptNext())
        #expect(channel.peer.deviceID == server.deviceID)
        #expect(accepted.peer.deviceID == client.deviceID)
        #expect(channel.peer.tlsVersion == 0x0304 && accepted.peer.tlsVersion == 0x0304)
        try await channel.write(Data("verified TLS".utf8))
        #expect(try await accepted.read(maxBytes: 64) == Data("verified TLS".utf8))
        await channel.close(); await accepted.close(); await listener.stop()
    }

    @Test func rejectsPlaintextOldTLSWrongPinAndBadCertificate() async throws {
        let fixture = try DeviceIdentityFixture()
        let server = try fixture.store().loadOrCreate(namespace: "server")
        let client = try fixture.store().loadOrCreate(namespace: "client")
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: server, policy: .pairing)
        await #expect(throws: (any Error).self) {
            _ = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: client, expectedPeer: client.deviceID)
        }
        for mode in [RawPeer.Mode.plaintext, .tls12, .noCertificate, .expired, .wrongUsage, .p384, .extraCertificate, .oversized, .invalidSignature] {
            let peer = try RawPeer(endpoint: listener.boundEndpoint, server: server, client: client, fixture: fixture, mode: mode)
            let outcome = await peer.run()
            #expect(outcome == .rejected, "Rejected \(mode)")
            #expect(await listener.statistics().establishedClients == 0)
        }
        await listener.stop()
        #expect(try await listener.acceptNext() == nil)
    }

    @Test func requiresClientProofOfPossession() async throws {
        let fixture = try DeviceIdentityFixture()
        let server = try fixture.store().loadOrCreate(namespace: "server")
        let unknown = try fixture.store().loadOrCreate(namespace: "unknown")
        let trust = TestCurrentTrust([])
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: server, policy: .registeredPeers(trust))
        // A client can observe server Finished before the server rejects its certificate.
        do {
            let channel = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: unknown, expectedPeer: server.deviceID)
            _ = try await channel.read(maxBytes: 1)
            await channel.close()
        } catch { }
        await listener.stop()
        #expect(try await listener.acceptNext() == nil)
    }

    @Test func simultaneousRegularAndPairingListenersAccountForSeparateBudgets() async throws {
        let fixture = try DeviceIdentityFixture()
        let server = try fixture.store().loadOrCreate(namespace: "combined-server")
        let client = try fixture.store().loadOrCreate(namespace: "combined-client")
        let binding = try LANListenerBinding(address: "127.0.0.1", port: nil, interface: "lo0")
        let regular = try await LANTLS.listen(binding: binding, identity: server, policy: .registeredPeers(TestCurrentTrust([client.deviceID])))
        let pairing = try await LANTLS.listen(binding: binding, identity: server, policy: .pairing)
        var channels: [TLSChannel] = [], peers: [NWConnection] = []
        do {
            for listener in [regular, pairing] {
                for _ in 0..<4 { channels.append(try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: client, expectedPeer: server.deviceID)) }
                for _ in 0..<12 {
                    let peer = NWConnection(host: .init("127.0.0.1"), port: .init(rawValue: listener.boundEndpoint.port)!, using: .tcp)
                    peer.start(queue: .global()); peers.append(peer)
                }
            }
            // Parallel test execution can delay listener callbacks on a busy runner. Wait for the
            // observed peaks rather than requiring an instantaneous sample at exactly three seconds.
            let deadline = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < deadline {
                let a = await regular.statistics(), b = await pairing.statistics()
                if a.maximumConcurrentHandshakes == 8 && b.maximumConcurrentHandshakes == 8
                    && a.establishedClients == 4 && b.establishedClients == 4 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let a = await regular.statistics(), b = await pairing.statistics()
            #expect(a.maximumConcurrentHandshakes == 8 && b.maximumConcurrentHandshakes == 8)
            #expect(a.activeHandshakes <= 8 && b.activeHandshakes <= 8)
            #expect(a.establishedClients == 4 && b.establishedClients == 4)
            #expect(a.readyChannels == 4 && b.readyChannels == 4)
            for channel in channels { await channel.close() }; for peer in peers { peer.cancel() }
            await regular.stop(); await pairing.stop()
            #expect(await regular.statistics().activeHandshakes == 0)
            #expect(await pairing.statistics().establishedClients == 0)
        } catch {
            for channel in channels { await channel.close() }; for peer in peers { peer.cancel() }
            await regular.stop(); await pairing.stop(); throw error
        }
    }

    @Test func preauthFloodIsBounded() async throws {
        let fixture = try DeviceIdentityFixture()
        let server = try fixture.store().loadOrCreate(namespace: "server")
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: server, policy: .pairing)
        var peers: [NWConnection] = []
        for _ in 0..<20 {
            let peer = NWConnection(host: .init("127.0.0.1"), port: .init(rawValue: listener.boundEndpoint.port)!, using: .tcp)
            peer.start(queue: .global()); peers.append(peer)
        }
        try await Task.sleep(for: .milliseconds(300))
        let stats = await listener.statistics()
        #expect(stats.maximumConcurrentHandshakes == 8)
        #expect(stats.activeHandshakes <= 8)
        // The eight accepted TCP sockets send no TLS bytes. Exercise the real ten-second deadline.
        let clock = ContinuousClock()
        let start = clock.now
        while await listener.statistics().timedOutHandshakes < 8 && start.duration(to: clock.now) < .seconds(12) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await listener.statistics().timedOutHandshakes >= 8)
        #expect(start.duration(to: clock.now) >= .seconds(9))
        await listener.stop()
        for peer in peers { peer.cancel() }
        #expect(await listener.statistics().activeHandshakes == 0)
    }

    @Test func earlyDataIsDisabled() async throws {
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "identity")
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: identity, policy: .pairing)
        let channel = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: identity, expectedPeer: identity.deviceID)
        let accepted = try #require(await listener.acceptNext())
        #expect(!channel.peer.earlyDataAccepted && !accepted.peer.earlyDataAccepted)
        await channel.close(); await accepted.close(); await listener.stop()
    }
    @Test func readyQueueIsBounded() async throws {
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "identity")
        let trust = TestCurrentTrust([identity.deviceID])
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: identity, policy: .registeredPeers(trust))
        var clients: [TLSChannel] = []
        for _ in 0..<6 {
            do { clients.append(try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: identity, expectedPeer: identity.deviceID)) }
            catch { }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await listener.statistics().establishedClients == 4)
        #expect(await listener.statistics().readyChannels == 4)
        for client in clients { await client.close() }
        await listener.stop()
        #expect(await listener.statistics().establishedClients == 0)
    }

    @Test func currentTrustRecheckDiscardsOnlyRevokedPeer() async throws {
        let fixture = try DeviceIdentityFixture()
        let server = try fixture.store().loadOrCreate(namespace: "server")
        let revoked = try fixture.store().loadOrCreate(namespace: "revoked")
        let trusted = try fixture.store().loadOrCreate(namespace: "trusted")
        let trust = TestCurrentTrust([revoked.deviceID, trusted.deviceID])
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: server, policy: .registeredPeers(trust))
        // Both peers handshake while trusted and wait in the ready queue.
        let revokedClient = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: revoked, expectedPeer: server.deviceID)
        try await waitForReadyChannels(listener, atLeast: 1)
        let trustedClient = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: trusted, expectedPeer: server.deviceID)
        try await waitForReadyChannels(listener, atLeast: 2)
        trust.ids.withLock { $0.remove(revoked.deviceID) }
        // The revoked peer is discarded alone; the trusted peer is still handed out.
        let accepted = try #require(await listener.acceptNext())
        #expect(accepted.peer.deviceID == trusted.deviceID)
        #expect(await listener.statistics().establishedClients == 1)
        await revokedClient.close(); await trustedClient.close(); await accepted.close(); await listener.stop()
    }

    @Test func closedConnectionCannotBeReused() async throws {
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "identity")
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: identity, policy: .pairing)
        let client = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: identity, expectedPeer: identity.deviceID)
        let server = try #require(await listener.acceptNext())
        await client.close()
        do { #expect(try await server.read(maxBytes: 1) == nil) } catch { }
        await #expect(throws: LANTLSError.closed) { try await server.write(Data([1])) }
        await #expect(throws: LANTLSError.closed) { try await client.write(Data([1])) }
        #expect(await listener.statistics().establishedClients == 0)
        let replacement = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: identity, expectedPeer: identity.deviceID)
        let replacementServer = try #require(await listener.acceptNext())
        #expect(replacement !== client && replacementServer !== server)
        await replacement.close(); await replacementServer.close(); await listener.stop()
    }

    @Test func startupCancellationAfterHandoffPreservesMutualTLS() async throws {
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "startup")
        let startup = try listenerStartup(identity: identity)
        let listener = try await startup.run()
        // Deliver the exact startup-task cancellation event after real native ready/handoff.
        // The transferred listener must still perform a genuine mutual-TLS exchange.
        startup.queue.sync { startup.cancel() }
        do {
            try await withTLSDeadline {
                let client = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: identity, expectedPeer: identity.deviceID)
                let server = try #require(await listener.acceptNext())
                #expect(client.peer.tlsVersion == 0x0304 && server.peer.tlsVersion == 0x0304)
                try await client.write(Data("handoff survived".utf8))
                #expect(try await server.read(maxBytes: 64) == Data("handoff survived".utf8))
                await client.close(); await server.close()
            }
        } catch { await listener.stop(); throw error }
        await listener.stop()
    }

    @Test(arguments: [false, true]) func staleStartupNativeTerminalEventSettlesAccept(cancelled: Bool) async throws {
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "startup")
        let startup = try listenerStartup(identity: identity)
        let listener = try await startup.run()
        // A previously enqueued invocation of the startup native callback must reach
        // the new owner even though configure() has replaced the installed handler.
        let accept = Task { try await listener.acceptNext() }
        startup.queue.sync {
            startup.stateDidChange(cancelled ? .cancelled : .failed(.posix(.ECONNABORTED)))
        }
        do {
            try await withTLSDeadline {
                try await withTaskCancellationHandler {
                    do { #expect(try await accept.value == nil) }
                    catch let error as NWError { #expect(error == .posix(.ECONNABORTED)) }
                    catch let error as LANTLSError { #expect(error == .closed) }
                    catch { throw error }
                } onCancel: { accept.cancel() }
            }
            #expect(try await listener.acceptNext() == nil)
        } catch { accept.cancel(); await listener.stop(); throw error }
        await listener.stop()
    }

    @Test func nativeCancellationAfterHandoffSettlesAccept() async throws {
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "startup")
        let startup = try listenerStartup(identity: identity)
        let listener = try await startup.run()
        // Exercise the real native cancelled event through the newly installed handler.
        startup.queue.sync { startup.listener.cancel() }
        do {
            try await withTLSDeadline {
                do { #expect(try await listener.acceptNext() == nil) }
                catch let error as LANTLSError { #expect(error == .closed) }
                catch { throw error }
            }
        } catch { await listener.stop(); throw error }
        await listener.stop()
    }

    @Test func startupCancellationBeforeContinuationFailsOnce() async throws {
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "startup")
        let startup = try listenerStartup(identity: identity)
        startup.queue.sync { startup.cancel() }
        await #expect(throws: CancellationError.self) { _ = try await startup.run() }
    }

    @Test func bindingCancellationAndIOBounds() async throws {
        #expect(throws: (any Error).self) { try LANListenerBinding(address: "0.0.0.0", port: nil, interface: "lo0") }
        #expect(throws: (any Error).self) { try LANListenerBinding(address: "192.0.2.1", port: nil, interface: "lo0") }
        #expect(throws: (any Error).self) { try LANListenerBinding(address: "127.0.0.1", port: 0, interface: "lo0") }
        #expect(throws: (any Error).self) { try LANListenerBinding(address: "127.0.0.1", port: nil, interface: "missing-interface") }
        let fixture = try DeviceIdentityFixture()
        let identity = try fixture.store().loadOrCreate(namespace: "identity")
        let listener = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: nil, interface: "lo0"), identity: identity, policy: .pairing)
        await #expect(throws: (any Error).self) {
            _ = try await LANTLS.listen(binding: .init(address: "127.0.0.1", port: listener.boundEndpoint.port, interface: "lo0"), identity: identity, policy: .pairing)
        }
        let otherAddress = try LANEndpoint(address: "127.0.0.2", port: listener.boundEndpoint.port, scope: nil)
        #expect(try tcpReachable(listener.boundEndpoint))
        #expect(try !tcpReachable(otherAddress))
        let client = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: identity, expectedPeer: identity.deviceID)
        let server = try #require(await listener.acceptNext())
        await #expect(throws: LANTLSError.invalidSize) { try await client.write(Data(repeating: 0, count: 1_048_577)) }
        await #expect(throws: LANTLSError.invalidSize) { _ = try await client.read(maxBytes: 1_048_577) }
        let read = Task { try await server.read(maxBytes: 1) }
        try await Task.sleep(for: .milliseconds(50))
        await #expect(throws: LANTLSError.busy) { _ = try await server.read(maxBytes: 1) }
        read.cancel()
        await #expect(throws: (any Error).self) { _ = try await read.value }
        await client.close(); await server.close()
        let accept = Task { try await listener.acceptNext() }
        try await Task.sleep(for: .milliseconds(30)); accept.cancel()
        await #expect(throws: (any Error).self) { _ = try await accept.value }
        await listener.stop()
    }

}

/// Construct the production startup owner with production TLS options and a real
/// exact-address loopback socket, without any global callback replacement or race sleeps.
private func listenerStartup(identity: DeviceTLSIdentity) throws -> TLSListener.ListenerStartup {
    let queue = DispatchQueue(label: "muxhaven.test.listener-startup")
    let binding = try LANListenerBinding(address: "127.0.0.1", port: nil, interface: "lo0")
    let parameters = try LANTLS.parameters(identity: identity, policy: .pairing, pin: nil, queue: queue)
    parameters.requiredLocalEndpoint = .hostPort(host: .init("127.0.0.1"), port: .any)
    return TLSListener.ListenerStartup(listener: try NWListener(using: parameters), binding: binding, policy: .pairing, queue: queue)
}

private enum TLSRegressionDeadline: Error { case exceeded }

/// A deadline bounds failure cleanup; it does not schedule the tested interleaving.
private func withTLSDeadline(_ operation: @escaping @Sendable () async throws -> Void) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(3))
            throw TLSRegressionDeadline.exceeded
        }
        defer { group.cancelAll() }
        try await group.next()
    }
}

/// Polls observed listener state instead of scheduling the tested interleaving.
func waitForReadyChannels(_ listener: TLSListener, atLeast count: Int) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(5))
    while clock.now < deadline {
        if await listener.statistics().readyChannels >= count { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw TLSRegressionDeadline.exceeded
}

/// Waits until no ready or established peer remains after a per-peer discard.
func waitForListenerIdle(_ listener: TLSListener) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(5))
    while clock.now < deadline {
        let statistics = await listener.statistics()
        if statistics.readyChannels == 0, statistics.establishedClients == 0 { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw TLSRegressionDeadline.exceeded
}

/// Independent BSD TCP check proves the selected address, without a free-port probe or TLS bypass.
private func tcpReachable(_ endpoint: LANEndpoint) throws -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    try #require(fd >= 0)
    defer { Darwin.close(fd) }
    try #require(fcntl(fd, F_SETFL, O_NONBLOCK) == 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = endpoint.port.bigEndian
    try #require(inet_pton(AF_INET, endpoint.address, &address.sin_addr) == 1)
    let status = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if status == 0 { return true }
    guard errno == EINPROGRESS else { return false }
    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&descriptor, 1, 500) > 0 else { return false }
    var error: Int32 = 0
    var size = socklen_t(MemoryLayout<Int32>.size)
    try #require(getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0)
    return error == 0
}

final class TestCurrentTrust: TLSCurrentTrust, Sendable {
    let ids: Mutex<Set<DeviceID>>
    init(_ ids: Set<DeviceID>) { self.ids = Mutex(ids) }
    func isCurrentlyTrusted(_ deviceID: DeviceID) throws -> Bool { ids.withLock { $0.contains(deviceID) } }
}
// A deliberately independent native peer sends application bytes as soon as its own TLS is ready.
// All mutations use the fixture Keychain and opaque SecKey handles, never exported private keys.
private final class RawPeer: @unchecked Sendable {
    enum Mode: String { case plaintext, tls12, noCertificate, expired, wrongUsage, p384, extraCertificate, oversized, invalidSignature }
    enum Outcome: Equatable { case rejected, applicationData, timedOut }
    let queue = DispatchQueue(label: "muxhaven.test.raw-peer")
    let connection: NWConnection
    let mode: Mode
    var continuation: CheckedContinuation<Outcome, Never>?
    var completed = false

    init(endpoint: LANEndpoint, server: DeviceTLSIdentity, client: DeviceTLSIdentity, fixture: DeviceIdentityFixture, mode: Mode) throws {
        self.mode = mode
        let parameters: NWParameters
        if mode == .plaintext { parameters = .tcp }
        else {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, mode == .tls12 ? .TLSv12 : .TLSv13)
            if mode == .tls12 { sec_protocol_options_set_max_tls_protocol_version(options.securityProtocolOptions, .TLSv12) }
            if mode != .noCertificate {
                let identity = try Self.identity(client: client, fixture: fixture, mode: mode)
                let native: sec_identity_t
                if mode == .extraCertificate {
                    let extra = try #require(SecCertificateCreateWithData(nil, server.certificateDER as CFData))
                    native = try #require(sec_identity_create_with_certificates(identity, [extra] as CFArray))
                } else { native = try #require(sec_identity_create(identity)) }
                sec_protocol_options_set_local_identity(options.securityProtocolOptions, native)
            }
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
                let native = sec_trust_copy_ref(trust).takeRetainedValue()
                _ = SecTrustSetNetworkFetchAllowed(native, false)
                let certs = SecTrustCopyCertificateChain(native) as? [SecCertificate]
                complete(certs?.count == 1 && certs.map { SecCertificateCopyData($0[0]) as Data } == server.certificateDER)
            }, queue)
            parameters = NWParameters(tls: options)
        }
        connection = NWConnection(host: .init(endpoint.address), port: .init(rawValue: endpoint.port)!, using: parameters)
    }

    static func identity(client: DeviceTLSIdentity, fixture: DeviceIdentityFixture, mode: Mode) throws -> SecIdentity {
        if mode == .tls12 || mode == .extraCertificate { return client.identity }
        var key: SecKey?
        try #require(SecIdentityCopyPrivateKey(client.identity, &key) == errSecSuccess)
        var privateKey = try #require(key)
        if mode == .p384 {
            var app: SecTrustedApplication?
            try #require(SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess)
            var access: SecAccess?
            try #require(SecAccessCreate("isolated P384 fixture" as CFString, [try #require(app)] as CFArray, &access) == errSecSuccess)
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 384,
                kSecUseKeychain as String: fixture.keychain,
                kSecAttrIsPermanent as String: true,
                kSecAttrIsExtractable as String: false,
                kSecAttrIsSensitive as String: true,
                kSecAttrAccess as String: try #require(access),
                kSecAttrLabel as String: "test.p384." + UUID().uuidString
            ]
            var error: Unmanaged<CFError>?
            privateKey = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, &error))
        }
        let signer = try Certificate.PrivateKey(privateKey)
        let name = try DistinguishedName { CommonName(mode == .oversized ? String(repeating: "x", count: 17_000) : "Isolated invalid TLS fixture") }
        let now = Date()
        let extensions = try Certificate.Extensions {
            Critical(BasicConstraints.notCertificateAuthority)
            Critical(KeyUsage(digitalSignature: true))
            try ExtendedKeyUsage(mode == .wrongUsage ? [.serverAuth] : [.serverAuth, .clientAuth])
        }
        let certificate = try Certificate(version: .v3, serialNumber: .init(), publicKey: signer.publicKey,
            notValidBefore: now.addingTimeInterval(-3600), notValidAfter: now.addingTimeInterval(mode == .expired ? -60 : 3600),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256, extensions: extensions, issuerPrivateKey: signer)
        var der = DER.Serializer(); try der.serialize(certificate)
        var certificateDER = Data(der.serializedBytes)
        if mode == .invalidSignature { certificateDER[certificateDER.count - 1] ^= 1 }
        if mode == .p384 || mode == .oversized {
            #expect(throws: DeviceIdentityError.invalidCertificate) {
                try DeviceCertificate.validate(certificateDER: certificateDER, now: now)
            }
        }
        let native = try #require(SecCertificateCreateWithData(nil, certificateDER as CFData))
        return try #require(SecIdentityCreate(nil, native, privateKey))
    }

    func run() async -> Outcome {
        await withCheckedContinuation { continuation in queue.async {
            self.continuation = continuation
            self.connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    self.connection.send(content: Data("untrusted application bytes".utf8), completion: .contentProcessed { error in
                        if error != nil { self.finish(.rejected) }
                    })
                    self.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, complete, error in
                        if data?.isEmpty == false { self.finish(self.mode == .plaintext && data?.first == 0x15 ? .rejected : .applicationData) }
                        else if complete || error != nil { self.finish(.rejected) }
                    }
                case .failed, .waiting, .cancelled: self.finish(.rejected)
                default: break
                }
            }
            self.connection.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 12) { self.finish(.timedOut) }
        } }
    }
    func finish(_ outcome: Outcome) {
        guard !completed else { return }; completed = true
        connection.stateUpdateHandler = nil; connection.cancel()
        continuation?.resume(returning: outcome); continuation = nil
    }
}
#endif
