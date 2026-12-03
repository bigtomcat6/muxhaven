#if os(macOS)
import Darwin
import Foundation
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private enum LoopbackTrialError: Error, Equatable { case timeout, unexpectedMessage }

/// Test-only inbound source for the exact `LANSharingService` factory seam. It
/// is the already-reviewed `LANTLS` listener, not an in-memory substitute: the
/// service still supplies the live numeric loopback selection, the durable
/// owner generation and the owner-bound trust/gateway, and production still
/// supplies no factory at all.
private final class LoopbackTLSListener: LANInboundListener, @unchecked Sendable {
    let boundEndpoint: LANEndpoint
    private let listener: TLSListener
    private let stopped = Mutex(false)
    private let accepted = Mutex<[TLSPeerEvidence]>([])

    init(_ listener: TLSListener) {
        self.listener = listener
        boundEndpoint = listener.boundEndpoint
    }

    var isStopped: Bool { stopped.withLock { $0 } }
    /// Evidence from channels the actual TLS listener verified before the gateway
    /// could read an application frame. It is recorded, never invented.
    var acceptedPeers: [TLSPeerEvidence] { accepted.withLock { $0 } }

    func acceptNext() async throws -> (any LANGatewayChannel)? {
        guard let channel = try await listener.acceptNext() else { return nil }
        accepted.withLock { $0.append(channel.peer) }
        return channel
    }

    func stop() async {
        stopped.withLock { $0 = true }
        await listener.stop()
    }
}

/// One factory invocation's exact inputs and its resulting listener endpoint.
private struct LoopbackFactoryInvocation: Sendable {
    let binding: LANListenerBinding
    let policy: LANSharingPolicy
    let owner: HostReference
    let deviceID: DeviceID
    let gateway: LANHostGateway
    let endpoint: LANEndpoint
}

/// Synchronous bridge for the service's synchronous factory contract. The
/// factory must decide synchronously whether an exact numeric loopback listener
/// exists; `LANTLS.listen` is async, so this parks one thread for at most its
/// own startup bound plus margin. It creates no listener outside the factory,
/// and never more than one per invocation.
private final class LoopbackListenerFactory: @unchecked Sendable {
    private final class StartupBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<TLSListener, any Error>?
        private var abandoned = false

        func store(_ value: Result<TLSListener, any Error>) {
            let orphan: TLSListener?
            lock.lock()
            result = value
            if case .success(let listener) = value, abandoned { orphan = listener }
            else { orphan = nil }
            lock.unlock()
            if let orphan { Task { await orphan.stop() } }
        }

        /// Called only when the synchronous factory deadline expired before a
        /// result arrived. A later successful startup closes its own listener.
        func abandon() {
            let orphan: TLSListener?
            lock.lock()
            abandoned = true
            if case .success(let listener)? = result { orphan = listener } else { orphan = nil }
            lock.unlock()
            if let orphan { Task { await orphan.stop() } }
        }

        func value() -> Result<TLSListener, any Error>? {
            lock.lock()
            let value = result
            lock.unlock()
            return value
        }
    }

    private struct State {
        var invocations: [LoopbackFactoryInvocation] = []
        var listeners: [LoopbackTLSListener] = []
    }

    private let state = Mutex(State())

    var invocations: [LoopbackFactoryInvocation] { state.withLock { $0.invocations } }
    var listeners: [LoopbackTLSListener] { state.withLock { $0.listeners } }

    func make(binding: LANListenerBinding, policy: LANSharingPolicy,
              identity: DeviceTLSIdentity, owner: HostReference,
              trust: RemoteAccessStore, gateway: LANHostGateway) throws -> any LANInboundListener {
        let box = StartupBox()
        let started = DispatchSemaphore(value: 0)
        Task { [binding, identity, trust] in
            let result: Result<TLSListener, any Error>
            do {
                result = .success(try await LANTLS.listen(
                    binding: binding, identity: identity,
                    policy: .registeredPeers(trust)))
            } catch {
                result = .failure(error)
            }
            box.store(result)
            started.signal()
        }
        guard started.wait(timeout: .now() + 15) == .success else {
            // The native listener has its own five-second startup deadline. If it
            // still completes later, `store` closes it instead of leaking a socket.
            box.abandon()
            throw LANTLSError.handshakeTimedOut
        }
        guard let result = box.value() else { throw LANTLSError.closed }
        let listener = try result.get()
        let wrapped = LoopbackTLSListener(listener)
        let invocation = LoopbackFactoryInvocation(
            binding: binding, policy: policy, owner: owner,
            deviceID: identity.deviceID, gateway: gateway,
            endpoint: wrapped.boundEndpoint)
        state.withLock { $0.invocations.append(invocation); $0.listeners.append(wrapped) }
        return wrapped
    }
}

/// The verified local-owner capability over an isolated socket pair, never a
/// network listener or the user's GUI/Host.
private final class LoopbackLocalOwner {
    let peer: HostPeer
    private let descriptors: [Int32]

    init() throws {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw LoopbackTrialError.unexpectedMessage
        }
        descriptors = sockets
        peer = try HostPeer.verifiedUnix(descriptor: sockets[0])
    }

    func localOwner() throws -> LocalOwnerContext { try peer.localOwner() }
    func finish() { for descriptor in descriptors { Darwin.close(descriptor) } }
}

/// Drains the client's presentation stream without letting a test assertion
/// block the actor. Cancellation ownership belongs to `stop()`.
private final class AttachmentStreamProbe: @unchecked Sendable {
    private struct State {
        var synchronized = false
        var receivedBytes = 0
    }
    private let state = Mutex(State())
    private var task: Task<Void, Never>?

    init(_ attachment: TerminalAttachment) {
        task = Task { [weak self] in
            for await update in attachment.updates {
                guard let self else { return }
                switch update {
                case .bytes(let bytes):
                    state.withLock { $0.receivedBytes += bytes.count }
                case .synchronization(let value) where value:
                    state.withLock { $0.synchronized = true }
                default:
                    break
                }
            }
        }
    }

    var isSynchronized: Bool { state.withLock { $0.synchronized } }
    var byteCount: Int { state.withLock { $0.receivedBytes } }

    func cancel() { task?.cancel() }

    func stop() async {
        task?.cancel()
        await task?.value
    }
}

private func waitForPairingApproval(_ coordinator: PairingCoordinator)
    async throws -> PendingPairingApproval {
    let deadline = ContinuousClock.now + .seconds(20)
    while ContinuousClock.now < deadline {
        if let pending = await coordinator.pendingApproval() { return pending }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw LoopbackTrialError.timeout
}

private func waitUntil(timeout: Duration = .seconds(10),
                       _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw LoopbackTrialError.timeout }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// The first real-transport trial at this checkpoint. Both peers are isolated
/// in-process principals: disposable in-memory P-256 identities (no Keychain
/// item), private temporary SQLite trust stores and a kernel-allocated port on
/// the explicit `lo0` / `127.0.0.1` selection. The service still owns its exact
/// owner, stop and publication rules; production opens no listener because the
/// factory is a test-only seam.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct LANAccessIntegrationTests {
    @Test func pairsReadOnlyCatalogueAndAttachOverLoopbackTLS() async throws {
        let serverIdentity = try LANSharingServiceTests.syntheticIdentity()
        let clientIdentity = try LANSharingServiceTests.syntheticIdentity()
        let factory = LoopbackListenerFactory()
        let f = try LANSharingServiceTests.Fixture(
            authorize: false,
            identityProvider: { _ in serverIdentity },
            validateBinding: LANSharingServiceTests.Fixture.loopbackBinding,
            listenerFactory: { binding, policy, identity, owner, trust, gateway in
                try factory.make(binding: binding, policy: policy, identity: identity,
                                 owner: owner, trust: trust, gateway: gateway)
            })
        do {
            try await f.publish()
            try await f.activate()
            try f.enablePolicy()

            // A real PTY in this test-owned Host; no user Host, session or shell is touched.
            let terminal = try await f.host.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp",
                title: "loopback trial", harness: .shell))

            // Pairing runs before the service opens its namespace store, over the real
            // temporary TLS pairing endpoint. Both records are directional.
            let loopbackBinding = try LANListenerBinding(
                address: "127.0.0.1", port: nil, interface: "lo0")
            let serverStore = try RemoteAccessStore(
                directory: f.remote, expectedHostID: f.host.hostID)
            let serverPairing = PairingCoordinator(
                identity: serverIdentity, hostID: f.host.hostID,
                binding: loopbackBinding, store: serverStore)
            let clientStore = try RemoteAccessStore(
                directory: f.root.appendingPathComponent("loopback-client-trust", isDirectory: true))
            let clientPairing = PairingCoordinator(
                identity: clientIdentity, hostID: UUID(),
                binding: loopbackBinding, store: clientStore)
            // The regular endpoint is not allocated until the service binds; pairing
            // only needs B's address for this exact selection.
            let invitation = try await serverPairing.begin(
                endpoint: try LANEndpoint(address: "127.0.0.1", port: 1, scope: nil))
            let pairing = Task {
                try await clientPairing.pair(invitation: invitation, label: "Loopback viewer")
            }
            let pending = try await waitForPairingApproval(serverPairing)
            #expect(pending.peer == clientIdentity.deviceID)
            #expect(pending.label == "Loopback viewer")
            try await serverPairing.approve(attemptID: pending.attemptID, peer: pending.peer)
            try await pairing.value
            #expect(try serverStore.isTrustedInbound(clientIdentity.deviceID))
            // Pairing is directional: A never gains inbound access to B.
            #expect(try !clientStore.isTrustedInbound(serverIdentity.deviceID))
            let saved = try #require(try clientStore.savedDevices().first)
            #expect(saved.deviceID == serverIdentity.deviceID && saved.state == .paired)
            #expect(saved.confirmedHostID == f.host.hostID)
            await serverPairing.cancel()
            try serverStore.cleanShutdown(hostID: f.host.hostID)

            // Exact owner-authorized service activation; the injected factory is the
            // only listener source and receives the already-proven numeric selection.
            await f.service.start()
            #expect(factory.listeners.isEmpty)
            let status = try await f.service.authorize(
                LANSharingSelection(interface: "lo0", address: "127.0.0.1"),
                owner: f.authorization.owner)
            let invocation = try #require(factory.invocations.first)
            let endpoint = try #require(status.boundEndpoint)
            #expect(invocation.binding.address == "127.0.0.1"
                    && invocation.binding.interface == "lo0"
                    && invocation.binding.port == nil)
            #expect(endpoint.address == "127.0.0.1" && endpoint.port > 0 && endpoint.scope == nil)
            #expect(invocation.endpoint == endpoint)
            #expect(status.enabled && status.availability == DeviceAccessAvailability.available)
            #expect(status.deviceID == serverIdentity.deviceID)
            #expect(factory.listeners.first?.boundEndpoint == endpoint)

            // The saved endpoint moves to the kernel-allocated regular port; identity
            // stays the same pinned key.
            try clientStore.updateEndpoint(serverIdentity.deviceID, endpoint: endpoint)
            let client = LANDeviceClient.savedDevice(
                identity: clientIdentity, store: clientStore, pairing: clientPairing,
                label: "Loopback viewer")
            let local = try LoopbackLocalOwner()
            defer { local.finish() }
            try await f.host.accessCoordinator.configureSharing(
                enabled: true, owner: try local.localOwner())
            try await client.connect(deviceID: serverIdentity.deviceID)
            #expect(await client.currentState.connection == .connected)
            // The listener's verifier produced this evidence before any application
            // frame: the exact paired key over TLS 1.3 with early data refused.
            let serverPeer = try #require(factory.listeners.first?.acceptedPeers.first)
            #expect(serverPeer.deviceID == clientIdentity.deviceID)
            #expect(serverPeer.tlsVersion == 0x0304 && !serverPeer.earlyDataAccepted)

            // Read-only catalogue and canonical attach arrive over the real mTLS channel.
            try await waitUntil {
                await client.currentCatalogue.contains { $0.reference.terminalID == terminal.id }
            }
            let record = try #require(await client.currentCatalogue.first {
                $0.reference.terminalID == terminal.id
            })
            #expect(record.title == "loopback trial")
            #expect(record.reference.hostID == f.host.hostID)

            let attachment = try await client.attach(terminal.id)
            #expect(!attachment.controlling)
            #expect(await client.currentState.control[attachment.id] == .readOnly)
            let stream = AttachmentStreamProbe(attachment)
            defer { stream.cancel() }
            try await waitUntil { stream.isSynchronized }
            #expect(stream.byteCount > 0)
            #expect(await client.currentState.synchronization[attachment.id] == .synchronized)

            // A viewer without a grant cannot write at the client boundary; the
            // Host's read-only gateway then refuses a real control request over TLS.
            await #expect(throws: (any Error).self) {
                try await client.sendInput([65], to: terminal.id)
            }
            #expect(await client.currentState.control[attachment.id] == .readOnly)
            let before = try await f.host.accessCoordinator.status(owner: try local.localOwner())
            #expect(before.activeControllers.isEmpty && before.pendingControl.isEmpty)

            let request = try await client.requestControl(attachmentID: attachment.id)
            #expect(request.attachmentID == attachment.id
                    && request.session.terminalID == terminal.id
                    && request.deviceID == clientIdentity.deviceID)
            try await waitUntil {
                if case .failed = await client.currentState.connection { return true }
                return false
            }
            let failure = await client.currentState.connection
            guard case .failed(let reason) = failure else {
                Issue.record("The read-only gateway did not refuse control")
                await stream.stop()
                await f.finish()
                return
            }
            #expect(reason == .accessDenied)
            #expect(await client.currentState.control.values.allSatisfy {
                if case .controlling = $0 { false } else { true }
            })
            let after = try await f.host.accessCoordinator.status(owner: try local.localOwner())
            #expect(after.activeControllers.isEmpty && after.pendingControl.isEmpty)

            // The owning Host and its PTY survive the viewer's refusal and detach.
            #expect(!(await f.host.stopped))
            #expect(await f.host.sessions().contains { $0.id == terminal.id && $0.process.isLive })

            // Service stop closes the real bound listener and clears the publication;
            // the local Host and terminal stay alive.
            await client.disconnect()
            #expect(await client.currentState.connection == .disconnected)
            await stream.stop()
            await f.service.stop()
            let stopped = await f.service.status()
            #expect(!stopped.enabled && stopped.boundEndpoint == nil)
            #expect(factory.listeners.first?.isStopped == true)
            #expect(!(await f.host.stopped))
            #expect(await f.host.sessions().contains { $0.id == terminal.id && $0.process.isLive })
            await f.finish()
        } catch {
            // A failed assertion must still join this fixture's PTY, listener
            // and stores before the next test runs.
            await f.finish()
            throw error
        }
    }
}
#endif
