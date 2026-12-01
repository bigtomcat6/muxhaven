#if os(macOS)
import Foundation
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.serialized)
struct PairingTests {
    @Test func pairsOnlyExactApprovedTLSKey() async throws {
        let fixture = try PairingFixture()
        let invitation = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        #expect(invitation.secret.count == 32)
        let clientCoordinator = fixture.client
        let pairing = Task { try await clientCoordinator.pair(invitation: invitation, label: "Client") }
        let pending = try await waitForApproval(fixture.server)
        #expect(pending.peer == fixture.clientIdentity.deviceID)
        await #expect(throws: PairingError.staleApproval) {
            try await fixture.server.approve(attemptID: pending.attemptID, peer: fixture.serverIdentity.deviceID)
        }
        try await fixture.server.approve(attemptID: pending.attemptID, peer: pending.peer)
        try await pairing.value
        #expect(try fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        #expect(try !fixture.clientStore.isTrustedInbound(fixture.serverIdentity.deviceID))
        #expect(try fixture.clientStore.savedDevices().first?.confirmedHostID == fixture.hostID)
        await #expect(throws: PairingError.staleApproval) { try await fixture.server.approve(attemptID: pending.attemptID, peer: pending.peer) }
        await fixture.server.cancel(); await fixture.client.cancel()
    }

    @Test func expiresOnceUsingMonotonicTime() async throws {
        let fixture = try PairingFixture()
        let clock = ManualPairingClock()
        let server = PairingCoordinator(identity: fixture.serverIdentity, hostID: fixture.hostID, binding: fixture.binding, store: fixture.serverStore, clock: clock)
        let invitation = try await server.begin(endpoint: fixture.serviceEndpoint)
        let first = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: invitation.deviceID)
        try await PairingWire.write(.request(secret: invitation.secret, label: "Client"), to: first)
        let approval = try await waitForApproval(server)
        clock.advance(to: 119)
        try await server.approve(attemptID: approval.attemptID, peer: approval.peer)
        #expect(try fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        await first.close()
        let next = try await server.begin(endpoint: fixture.serviceEndpoint)
        let second = try await LANTLS.connect(endpoint: next.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: next.deviceID)
        try await PairingWire.write(.request(secret: next.secret, label: "Client"), to: second)
        let stale = try await waitForApproval(server)
        _ = try await PairingWire.read(from: second) // Consume the pending reply before expiry.
        clock.advance(to: 239) // Exactly 120 seconds after this invitation began.
        do {
            _ = try await withPairingDeadline { try await PairingWire.read(from: second) }
            Issue.record("Expired pairing endpoint remained open")
        } catch let error as PairingTestTimeout { throw error } catch { }
        await #expect(throws: PairingError.staleApproval) { try await server.approve(attemptID: stale.attemptID, peer: stale.peer) }
        #expect(await server.currentInvitation() == nil)
        #expect(await server.pendingApproval() == nil)
        await second.close(); await server.cancel()
    }

    @Test func lostAcknowledgementRecoversWithoutSecondApproval() async throws {
        let fixture = try PairingFixture()
        let server = PairingCoordinator(identity: fixture.serverIdentity, hostID: fixture.hostID, binding: fixture.binding,
                                        store: fixture.serverStore, clock: MonotonicPairingClock(), startListener: { binding, identity in
            try await LANTLS.listen(binding: binding, identity: identity, policy: .pairing)
        }, acknowledge: { _, _, channel in
            // This boundary runs only after the actual SQLite commit. Drop the real TLS
            // connection before delivering an ACK, rather than replacing authentication.
            await channel.close()
            throw LANTLSError.closed
        })
        let invitation = try await server.begin(endpoint: fixture.serviceEndpoint)
        _ = try fixture.clientStore.savePending(invitation)
        let channel = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: invitation.deviceID)
        try await PairingWire.write(.request(secret: invitation.secret, label: "Client"), to: channel)
        let pending = try await waitForApproval(server)
        _ = try await PairingWire.read(from: channel)
        try await server.approve(attemptID: pending.attemptID, peer: pending.peer)
        #expect(await server.lastCommit?.acknowledgementDelivered == false)
        #expect(try fixture.clientStore.savedDevices().first?.state == .pending)
        do { #expect(try await channel.read(maxBytes: 1) == nil) } catch { }
        await channel.close()
        let listener = try await LANTLS.listen(binding: fixture.binding, identity: fixture.serverIdentity, policy: .registeredPeers(fixture.serverStore))
        let client = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: fixture.clientIdentity, expectedPeer: fixture.serverIdentity.deviceID)
        let accepted = try #require(await listener.acceptNext())
        let hello = RemoteHello(minimumVersion: 1, maximumVersion: 1, hostID: fixture.hostID, build: .current, capabilities: .view)
        let bytes = try JSONEncoder().encode(hello)
        try await accepted.write(bytes)
        let received = try #require(await client.read(maxBytes: 8192))
        let reloadedStore = try RemoteAccessStore(directory: fixture.keys.root.appendingPathComponent("trust-client"))
        let restartedClient = PairingCoordinator(identity: fixture.clientIdentity, hostID: UUID(), binding: fixture.binding, store: reloadedStore)
        try await restartedClient.reconcile(channel: client, hello: JSONDecoder().decode(RemoteHello.self, from: received))
        #expect(try fixture.clientStore.savedDevices().first?.state == .paired)
        #expect(try !fixture.clientStore.isTrustedInbound(fixture.serverIdentity.deviceID))
        await #expect(throws: PairingError.staleApproval) { try await server.approve(attemptID: pending.attemptID, peer: pending.peer) }
        await client.close(); await accepted.close(); await listener.stop(); await server.cancel()
    }

    @Test(arguments: [false, true]) func fencesListenerReturnedAfterCancelOrReplacement(replacement: Bool) async throws {
        let fixture = try PairingFixture()
        let gate = PairingStartupGate()
        let server = PairingCoordinator(identity: fixture.serverIdentity, hostID: fixture.hostID, binding: fixture.binding,
                                        store: fixture.serverStore, clock: MonotonicPairingClock(), startListener: { binding, identity in
            let listener = try await LANTLS.listen(binding: binding, identity: identity, policy: .pairing)
            await gate.holdFirst(listener)
            return listener
        })
        let endpoint = fixture.serviceEndpoint
        let beginning = Task { try await server.begin(endpoint: endpoint) }
        let orphan = await gate.arrived()
        var next: PairingInvitation?
        if replacement { next = try await server.begin(endpoint: endpoint) }
        else { await server.cancel() }
        await gate.release()
        await #expect(throws: PairingError.cancelled) { _ = try await beginning.value }
        #expect(try await withPairingDeadline { try await orphan.acceptNext() } == nil)
        #expect(await server.currentInvitation()?.pairingEndpoint == next?.pairingEndpoint)
        if let next {
            let channel = try await LANTLS.connect(endpoint: next.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: fixture.serverIdentity.deviceID)
            await channel.close()
        }
        await server.cancel()
    }

    @Test func listenerEndClearsInvitationWithoutWaitingForExpiry() async throws {
        let fixture = try PairingFixture()
        let server = PairingCoordinator(identity: fixture.serverIdentity, hostID: fixture.hostID, binding: fixture.binding,
                                        store: fixture.serverStore, clock: ManualPairingClock(), startListener: { binding, identity in
            let listener = try await LANTLS.listen(binding: binding, identity: identity, policy: .pairing)
            // Terminate before accept starts so acceptNext returns nil rather than throwing.
            await listener.stop()
            return listener
        })
        _ = try await server.begin(endpoint: fixture.serviceEndpoint)
        do {
            try await withPairingDeadline {
                while await server.currentInvitation() != nil { try await Task.sleep(for: .milliseconds(10)) }
            }
        } catch is PairingTestTimeout {
            Issue.record("A terminated listener left its invitation active")
        }
        await server.cancel()
    }

    @Test func rejectsRegularMessagesAndFiveInvalidSecrets() async throws {
        let fixture = try PairingFixture()
        let invitation = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        // A regular session request is not in the temporary endpoint's explicit allowlist.
        let regular = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: invitation.deviceID)
        let request = try RemoteMessage(requestID: UUID(), connectionID: UUID(), generation: UUID(), sequence: 1, payload: .catalogue(.subscribe))
        let payload = try request.encodedFrame()
        let length = UInt32(payload.count)
        try await regular.write(Data([UInt8(length >> 24), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)]) + payload)
        do { #expect(try await withPairingDeadline { try await regular.read(maxBytes: 1) } == nil) } catch let error as PairingTestTimeout { throw error } catch { }
        #expect(await fixture.server.pendingApproval() == nil)
        for index in 0..<5 {
            let channel = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: invitation.deviceID)
            try await PairingWire.write(.request(secret: Data(repeating: 0, count: 32), label: "Invalid"), to: channel)
            do { #expect(try await withPairingDeadline { try await channel.read(maxBytes: 1) } == nil) } catch let error as PairingTestTimeout { throw error } catch { }
            await channel.close()
            #expect((await fixture.server.currentInvitation() != nil) == (index < 4))
        }
        #expect(await fixture.server.currentInvitation() == nil)
        #expect(try !fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        await fixture.server.cancel()
    }

    @Test func outboundDeadlineClosesPendingTLSAndAllowsRetry() async throws {
        let fixture = try PairingFixture()
        let clock = ManualPairingClock()
        let client = PairingCoordinator(identity: fixture.clientIdentity, hostID: UUID(), binding: fixture.binding,
                                        store: fixture.clientStore, clock: clock)
        let invitation = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let result = Mutex<Result<Void, Error>?>(nil)
        let pairing = Task { do { try await client.pair(invitation: invitation, label: "Client"); result.withLock { $0 = .success(()) } } catch { result.withLock { $0 = .failure(error) } } }
        _ = try await waitForApproval(fixture.server)
        clock.advance(to: 120)
        try await Task.sleep(for: .milliseconds(200))
        #expect(result.withLock { $0 != nil }, "Local deadline must settle a pending real TLS approval read")
        pairing.cancel(); await pairing.value
        #expect(result.withLock { if case .failure(let error) = $0 { return error as? PairingError == .expired }; return false })
        #expect(try fixture.clientStore.savedDevices().first?.state == .pending)
        // The inbound invitation is independent of A's timeout.
        #expect(await fixture.server.currentInvitation() != nil)
        await fixture.server.cancel()
        let next = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let retry = Task { try await client.pair(invitation: next, label: "Retry") }
        let pending = try await waitForApproval(fixture.server)
        try await fixture.server.approve(attemptID: pending.attemptID, peer: pending.peer)
        try await retry.value
        await client.cancel(); await fixture.server.cancel()
    }

    @Test func cancellingOutboundTaskClosesExactChannelAndPreservesInboundInvitation() async throws {
        let fixture = try PairingFixture()
        let ownInvitation = try await fixture.client.begin(endpoint: fixture.serviceEndpoint)
        let remote = try await LANTLS.listen(binding: fixture.binding, identity: fixture.serverIdentity, policy: .pairing)
        let invitation = try PairingInvitation(deviceID: fixture.serverIdentity.deviceID, pairingEndpoint: remote.boundEndpoint,
                                              serviceEndpoint: fixture.serviceEndpoint, secret: Data(repeating: 7, count: 32))
        let client = fixture.client
        let pairing = Task { try await client.pair(invitation: invitation, label: "Client") }
        let accepted = try #require(await remote.acceptNext())
        guard case .request = try await PairingWire.read(from: accepted) else { throw PairingError.invalidMessage }
        try await PairingWire.write(.pending(attemptID: UUID()), to: accepted)
        pairing.cancel()
        await #expect(throws: CancellationError.self) { try await pairing.value }
        do { #expect(try await withPairingDeadline { try await accepted.read(maxBytes: 1) } == nil) }
        catch let timeout as PairingTestTimeout { throw timeout } catch { }
        #expect(await client.currentInvitation() == ownInvitation)
        #expect(try fixture.clientStore.savedDevices().first?.state == .pending)
        await accepted.close(); await remote.stop(); await client.cancel()
    }

    @Test func inboundRejectionDoesNotCancelOutboundPairing() async throws {
        let fixture = try PairingFixture()
        let inbound = PairingCoordinator(identity: try fixture.keys.store().loadOrCreate(namespace: "pair-inbound"),
                                         hostID: UUID(), binding: fixture.binding,
                                         store: try RemoteAccessStore(directory: fixture.keys.root.appendingPathComponent("trust-inbound")))
        let target = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let clientInvitation = try await fixture.client.begin(endpoint: fixture.serviceEndpoint)
        let outbound = Task { try await fixture.client.pair(invitation: target, label: "Client") }
        let outboundApproval = try await waitForApproval(fixture.server)
        let inboundPairing = Task { try await inbound.pair(invitation: clientInvitation, label: "Inbound") }
        let inboundApproval = try await waitForApproval(fixture.client)
        try await fixture.client.reject(attemptID: inboundApproval.attemptID)
        #expect(await fixture.client.currentInvitation() == nil)
        #expect(await fixture.client.pendingApproval() == nil)
        // The independent outbound attempt still completes after the inbound rejection.
        try await fixture.server.approve(attemptID: outboundApproval.attemptID, peer: outboundApproval.peer)
        try await outbound.value
        #expect(try fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        do { try await inboundPairing.value; Issue.record("Rejected inbound pairing completed") } catch { }
        await inbound.cancel(); await fixture.server.cancel(); await fixture.client.cancel()
    }

    @Test func inboundExpiryDoesNotCancelOutboundPairing() async throws {
        let fixture = try PairingFixture()
        let clock = ManualPairingClock()
        let client = PairingCoordinator(identity: fixture.clientIdentity, hostID: UUID(), binding: fixture.binding,
                                        store: fixture.clientStore, clock: clock)
        let inbound = PairingCoordinator(identity: try fixture.keys.store().loadOrCreate(namespace: "pair-inbound"),
                                         hostID: UUID(), binding: fixture.binding,
                                         store: try RemoteAccessStore(directory: fixture.keys.root.appendingPathComponent("trust-inbound-expiry")))
        let target = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let clientInvitation = try await client.begin(endpoint: fixture.serviceEndpoint)
        clock.advance(to: 119)
        let outbound = Task { try await client.pair(invitation: target, label: "Client") }
        let outboundApproval = try await waitForApproval(fixture.server)
        let inboundPairing = Task { try await inbound.pair(invitation: clientInvitation, label: "Inbound") }
        _ = try await waitForApproval(client)
        // Only the inbound invitation expires; the outbound attempt still has its own deadline.
        clock.advance(to: 120)
        #expect(await client.currentInvitation() == nil)
        #expect(await client.pendingApproval() == nil)
        try await fixture.server.approve(attemptID: outboundApproval.attemptID, peer: outboundApproval.peer)
        try await outbound.value
        #expect(try fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        do { try await inboundPairing.value; Issue.record("Expired inbound pairing completed") } catch { }
        await inbound.cancel(); await fixture.server.cancel(); await client.cancel()
    }

    @Test func concurrentOutboundImportsAreBounded() async throws {
        let fixture = try PairingFixture()
        let invitation = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let client = fixture.client
        let pairing = Task { try await client.pair(invitation: invitation, label: "Client") }
        _ = try await waitForApproval(fixture.server)
        await #expect(throws: PairingError.busy) { try await client.pair(invitation: invitation, label: "Another") }
        await client.cancel()
        do { try await pairing.value; Issue.record("Cancelled outbound pairing succeeded") } catch { }
        await fixture.server.cancel()
    }

    @Test func rejectAndRestartCannotReuseLocalApproval() async throws {
        let fixture = try PairingFixture()
        let invitation = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let channel = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: invitation.deviceID)
        try await PairingWire.write(.request(secret: invitation.secret, label: "Client"), to: channel)
        let pending = try await waitForApproval(fixture.server)
        try await fixture.server.reject(attemptID: pending.attemptID)
        let restarted = PairingCoordinator(identity: fixture.serverIdentity, hostID: fixture.hostID, binding: fixture.binding, store: fixture.serverStore)
        #expect(await restarted.currentInvitation() == nil)
        await #expect(throws: PairingError.staleApproval) { try await restarted.approve(attemptID: pending.attemptID, peer: pending.peer) }
        #expect(try !fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        await channel.close(); await restarted.cancel()
    }

    @Test func concurrentAttemptCannotSubstitutePendingKey() async throws {
        let fixture = try PairingFixture()
        let other = try fixture.keys.store().loadOrCreate(namespace: "pair-other")
        let invitation = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let first = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: invitation.deviceID)
        try await PairingWire.write(.request(secret: invitation.secret, label: "First"), to: first)
        let pending = try await waitForApproval(fixture.server)
        let second = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: other, expectedPeer: invitation.deviceID)
        try await PairingWire.write(.request(secret: invitation.secret, label: "Other"), to: second)
        do { #expect(try await withPairingDeadline { try await second.read(maxBytes: 1) } == nil) } catch let error as PairingTestTimeout { throw error } catch { }
        #expect(await fixture.server.pendingApproval() == pending)
        try await fixture.server.approve(attemptID: pending.attemptID, peer: pending.peer)
        #expect(try !fixture.serverStore.isTrustedInbound(other.deviceID))
        #expect(try fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        await first.close(); await second.close(); await fixture.server.cancel()
    }

    @Test func rejectsOversizedImportAndKeySubstitution() async throws {
        #expect(throws: PairingError.invalidInvitation) { _ = try PairingCoordinator.parseInvitation(Data(repeating: 0, count: 8193)) }
        let fixture = try PairingFixture()
        let invitation = try await fixture.server.begin(endpoint: fixture.serviceEndpoint)
        let wrong = try PairingInvitation(deviceID: fixture.clientIdentity.deviceID, pairingEndpoint: invitation.pairingEndpoint,
                                          serviceEndpoint: invitation.serviceEndpoint, secret: invitation.secret)
        await #expect(throws: (any Error).self) { try await fixture.client.pair(invitation: wrong, label: "Client") }
        #expect(await fixture.server.pendingApproval() == nil)
        #expect(try !fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        await fixture.server.cancel(); await fixture.client.cancel()
    }

    @Test func revocationWinsHandshakeRace() async throws {
        let fixture = try PairingFixture()
        let restored = try fixture.keys.store().loadOrCreate(namespace: "pair-restored")
        try fixture.serverStore.commitPairing(attemptID: UUID(), peer: fixture.clientIdentity.deviceID, label: "Client")
        let listener = try await LANTLS.listen(binding: fixture.binding, identity: fixture.serverIdentity, policy: .registeredPeers(fixture.serverStore))
        let client = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: fixture.clientIdentity, expectedPeer: fixture.serverIdentity.deviceID)
        try await waitForReadyChannels(listener, atLeast: 1)
        try fixture.serverStore.revokeInbound(fixture.clientIdentity.deviceID)
        let accept = Task { try await listener.acceptNext() }
        // The queued channel is discarded without returning it or stopping the listener.
        try await waitForListenerIdle(listener)
        try fixture.serverStore.commitPairing(attemptID: UUID(), peer: restored.deviceID, label: "Restored")
        let fresh = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: restored, expectedPeer: fixture.serverIdentity.deviceID)
        let accepted = try #require(try await accept.value)
        #expect(accepted.peer.deviceID == restored.deviceID)
        #expect(try !fixture.serverStore.isCurrentlyTrusted(fixture.clientIdentity.deviceID))
        await client.close(); await fresh.close(); await accepted.close(); await listener.stop()
    }

    @Test func revokedReadyPeerDoesNotEndInvitation() async throws {
        let fixture = try PairingFixture()
        let revoked = try fixture.keys.store().loadOrCreate(namespace: "pair-revoked")
        let trust = TestCurrentTrust([fixture.clientIdentity.deviceID, revoked.deviceID])
        let gate = PairingStartupGate()
        let server = PairingCoordinator(identity: fixture.serverIdentity, hostID: fixture.hostID, binding: fixture.binding,
                                        store: fixture.serverStore, clock: MonotonicPairingClock(), startListener: { binding, identity in
            let listener = try await LANTLS.listen(binding: binding, identity: identity, policy: .registeredPeers(trust))
            await gate.holdFirst(listener)
            return listener
        })
        let beginning = Task { try await server.begin(endpoint: fixture.serviceEndpoint) }
        let listener = await gate.arrived()
        // The peer handshakes while trusted, then waits in the ready queue.
        let revokedChannel = try await LANTLS.connect(endpoint: listener.boundEndpoint, identity: revoked, expectedPeer: fixture.serverIdentity.deviceID)
        try await waitForReadyChannels(listener, atLeast: 1)
        trust.ids.withLock { $0.remove(revoked.deviceID) }
        await gate.release()
        let invitation = try await beginning.value
        try await waitForListenerIdle(listener)
        #expect(await server.currentInvitation() != nil)
        let channel = try await LANTLS.connect(endpoint: invitation.pairingEndpoint, identity: fixture.clientIdentity, expectedPeer: invitation.deviceID)
        try await PairingWire.write(.request(secret: invitation.secret, label: "Client"), to: channel)
        let pending = try await waitForApproval(server)
        try await server.approve(attemptID: pending.attemptID, peer: pending.peer)
        #expect(try fixture.serverStore.isTrustedInbound(fixture.clientIdentity.deviceID))
        #expect(await server.lastCommit?.peer == pending.peer)
        await revokedChannel.close(); await channel.close(); await server.cancel()
    }
}

final class ManualPairingClock: PairingClock, Sendable {
    private struct State {
        var time: TimeInterval = 0
        var waiters: [UUID: (TimeInterval, CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<UUID> = []
    }
    private let value = Mutex(State())
    func now() -> TimeInterval { value.withLock { $0.time } }
    func advance(to time: TimeInterval) {
        let ready = value.withLock { state in
            state.time = time
            let ids = state.waiters.filter { $0.value.0 <= time }.map(\.key)
            return ids.compactMap { state.waiters.removeValue(forKey: $0)?.1 }
        }
        for continuation in ready { continuation.resume() }
    }
    func sleep(until deadline: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = value.withLock { state in
                    if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if state.time >= deadline { return .success(()) }
                    state.waiters[id] = (deadline, continuation)
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, any Error>? = value.withLock { state in
                if let entry = state.waiters.removeValue(forKey: id) { return entry.1 }
                state.cancelled.insert(id)
                return nil
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

final class PairingFixture {
    let keys: DeviceIdentityFixture
    let serverIdentity: DeviceTLSIdentity
    let clientIdentity: DeviceTLSIdentity
    let serverStore: RemoteAccessStore
    let clientStore: RemoteAccessStore
    let hostID = UUID()
    let binding: LANListenerBinding
    let serviceEndpoint: LANEndpoint
    let server: PairingCoordinator
    let client: PairingCoordinator
    init() throws {
        keys = try DeviceIdentityFixture()
        serverIdentity = try keys.store().loadOrCreate(namespace: "pair-server")
        clientIdentity = try keys.store().loadOrCreate(namespace: "pair-client")
        serverStore = try RemoteAccessStore(directory: keys.root.appendingPathComponent("trust-server"))
        clientStore = try RemoteAccessStore(directory: keys.root.appendingPathComponent("trust-client"))
        binding = try LANListenerBinding(address: "127.0.0.1", port: nil, interface: "lo0")
        serviceEndpoint = try LANEndpoint(address: "127.0.0.1", port: 4000, scope: nil)
        server = PairingCoordinator(identity: serverIdentity, hostID: hostID, binding: binding, store: serverStore)
        client = PairingCoordinator(identity: clientIdentity, hostID: UUID(), binding: binding, store: clientStore)
    }
}

func waitForApproval(_ server: PairingCoordinator) async throws -> PendingPairingApproval {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(20))
    while clock.now < deadline {
        if let pending = await server.pendingApproval() { return pending }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw PairingError.expired
}
#endif

#if os(macOS)
actor PairingStartupGate {
    private var first: TLSListener?
    private var arrival: CheckedContinuation<TLSListener, Never>?
    private var resume: CheckedContinuation<Void, Never>?
    func holdFirst(_ listener: TLSListener) async {
        guard first == nil else { return }
        first = listener
        arrival?.resume(returning: listener); arrival = nil
        await withCheckedContinuation { resume = $0 }
    }
    func arrived() async -> TLSListener {
        if let first { return first }
        return await withCheckedContinuation { arrival = $0 }
    }
    func release() { resume?.resume(); resume = nil }
}
#endif

#if os(macOS)
struct PairingTestTimeout: Error {}
func withPairingDeadline<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask { try await Task.sleep(for: .seconds(3)); throw PairingTestTimeout() }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
#endif
