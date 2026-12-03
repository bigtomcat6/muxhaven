#if os(macOS)
import Foundation
import Darwin
import Security
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private enum LANLifecycleTestError: Error, Equatable {
    case timeout, unexpectedMessage
}

private let lifecycleTestBuild = RuntimeBuildIdentity(version: "test", build: "test")

/// Deterministic in-memory inbound source. It models only the two external
/// boundaries the service owns: the factory that binds a listener, and the
/// accepted channel. No socket, TLS, Keychain or live interface is involved.
private final class SyntheticInboundListener: LANInboundListener, @unchecked Sendable {
    // The service owns exactly one accept loop for this listener, so the iterator
    // is mutated only by that loop; the lock guards the model state a test reads.
    private struct State {
        var stopped = false
        var acceptCount = 0
        var acceptWaiters = 0
    }
    let boundEndpoint: LANEndpoint
    private let channels: AsyncStream<any LANGatewayChannel>.Continuation
    private var iterator: AsyncStream<any LANGatewayChannel>.Iterator
    private let state = Mutex(State())
    /// One-shot external teardown seam. A test can hold this to inspect state
    /// before the awaited listener close completes.
    private let stopGate: StartupGate?

    init(endpoint: LANEndpoint, stopGate: StartupGate? = nil) {
        boundEndpoint = endpoint
        self.stopGate = stopGate
        let pair = AsyncStream<any LANGatewayChannel>.makeStream(bufferingPolicy: .unbounded)
        channels = pair.continuation
        iterator = pair.stream.makeAsyncIterator()
    }

    var isStopped: Bool { state.withLock { $0.stopped } }
    var acceptCount: Int { state.withLock { $0.acceptCount } }
    var acceptWaiterCount: Int { state.withLock { $0.acceptWaiters } }

    func acceptNext() async throws -> (any LANGatewayChannel)? {
        guard !state.withLock({ $0.stopped }) else { return nil }
        state.withLock { $0.acceptWaiters += 1 }
        defer { state.withLock { $0.acceptWaiters -= 1 } }
        guard let channel = await iterator.next() else { return nil }
        guard !state.withLock({ $0.stopped }) else { return nil }
        state.withLock { $0.acceptCount += 1 }
        return channel
    }

    /// Hands one already-authenticated channel to this listener's accept loop.
    func deliver(_ channel: any LANGatewayChannel) { channels.yield(channel) }

    /// Ends the accept stream as an unexpected external EOF without marking
    /// this listener stopped. The service must retire the lane itself.
    func finishAccepting() { channels.finish() }

    func stop() async {
        if let stopGate { await stopGate.arrive() }
        let stopped = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.stopped = true
            return true
        }
        guard stopped else { return }
        channels.finish()
    }
}

/// Minimal authenticated transport that records whether the gateway touched it.
/// The peer evidence is fixed at construction and never derived from frames.
private final class LifecycleChannel: LANGatewayChannel, @unchecked Sendable {
    private struct State {
        var closed = false
        var writes = 0
        var reads = 0
    }
    let peer: TLSPeerEvidence
    private let inbound: AsyncStream<Data>.Continuation
    private let outbound: AsyncStream<Data>.Continuation
    private var inboundIterator: AsyncStream<Data>.Iterator
    private var outboundIterator: AsyncStream<Data>.Iterator
    private let state = Mutex(State())

    init(deviceID: DeviceID, tlsVersion: UInt16 = 0x0304, earlyData: Bool = false) {
        peer = TLSPeerEvidence(deviceID: deviceID, certificateDER: Data([1]),
                               tlsVersion: tlsVersion, earlyDataAccepted: earlyData)
        let inboundPair = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let outboundPair = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        inbound = inboundPair.continuation
        outbound = outboundPair.continuation
        inboundIterator = inboundPair.stream.makeAsyncIterator()
        outboundIterator = outboundPair.stream.makeAsyncIterator()
    }

    var isClosed: Bool { state.withLock { $0.closed } }
    var writeCount: Int { state.withLock { $0.writes } }
    var readCount: Int { state.withLock { $0.reads } }

    func read(maxBytes: Int) async throws -> Data? {
        guard (1...1_048_576).contains(maxBytes) else { throw LANLifecycleTestError.unexpectedMessage }
        guard !state.withLock({ $0.closed }) else { return nil }
        state.withLock { $0.reads += 1 }
        return await inboundIterator.next()
    }

    func write(_ bytes: Data, admitting: @escaping LANGatewayWriteAdmission) async throws {
        guard !state.withLock({ $0.closed }) else { throw LANLifecycleTestError.unexpectedMessage }
        try admitting {
            self.state.withLock { $0.writes += 1 }
            self.outbound.yield(bytes)
        }
    }

    func close() async {
        let alreadyClosed = state.withLock { state -> Bool in
            defer { state.closed = true }
            return state.closed
        }
        guard !alreadyClosed else { return }
        inbound.finish()
        outbound.finish()
    }

    func feed(_ message: RemoteMessage) throws { inbound.yield(try RemoteWireCodec.encode(message)) }

    func nextMessage() async throws -> RemoteMessage? {
        guard let frame = await outboundIterator.next() else { return nil }
        guard frame.count > 4 else { throw LANLifecycleTestError.unexpectedMessage }
        return try RemoteMessage.decodeFrame(Data(frame.dropFirst(4)))
    }
}

/// One retained, authenticated synthetic client for the listener/gateway lane.
private struct LifecycleClient {
    let channel: LifecycleChannel
    private(set) var connectionID: UUID
    private(set) var generation: UUID
    private var sequence: UInt64 = 1

    init(channel: LifecycleChannel) {
        self.channel = channel
        connectionID = UUID()
        generation = UUID()
    }

    mutating func hello(hostID: UUID) throws {
        try send(payload: .hello(RemoteHello(minimumVersion: 1, maximumVersion: 1,
                                             hostID: hostID, build: lifecycleTestBuild,
                                             capabilities: [.view])))
    }

    mutating func adopt(_ message: RemoteMessage) {
        connectionID = message.connectionID
        generation = message.generation
        sequence = max(sequence, message.sequence + 1)
    }

    mutating func send(payload: RemoteMessage.Payload, requestID: UUID = UUID()) throws {
        try channel.feed(try RemoteMessage(requestID: requestID, connectionID: connectionID,
                                          generation: generation, sequence: sequence,
                                          payload: payload))
        sequence += 1
    }
}

/// Records each factory invocation's inputs and every listener it returned so the
/// test can prove what the service did, not just what it later reported.
private final class ListenerFactoryProbe: @unchecked Sendable {
    struct Invocation: Sendable {
        let binding: LANListenerBinding
        let policy: LANSharingPolicy
        let owner: HostReference
        let deviceID: DeviceID
        let store: RemoteAccessStore
        let trustIsDisabled: Bool
        let gateway: LANHostGateway
    }

    private struct State {
        var invocations: [Invocation] = []
        var listeners: [SyntheticInboundListener] = []
    }

    private let endpoint: LANEndpoint
    private let state = Mutex(State())
    private let gate = StartupGate()
    private let listenerStopGate: StartupGate?

    init(endpoint: LANEndpoint, listenerStopGate: StartupGate? = nil) {
        self.endpoint = endpoint
        self.listenerStopGate = listenerStopGate
    }

    var invocations: [Invocation] { state.withLock { $0.invocations } }
    var listeners: [SyntheticInboundListener] { state.withLock { $0.listeners } }

    func holdStartup() { gate.hold() }
    func releaseStartup() { gate.release() }
    var arrivalCount: Int { gate.arrivalCount }

    func make(binding: LANListenerBinding, policy: LANSharingPolicy,
              identity: DeviceTLSIdentity, owner: HostReference,
              trust: RemoteAccessStore, gateway: LANHostGateway) async throws -> any LANInboundListener {
        await gate.arrive()
        let invocation = Invocation(binding: binding, policy: policy, owner: owner,
                                     deviceID: identity.deviceID, store: trust,
                                     trustIsDisabled: trust.isAccessDisabled, gateway: gateway)
        let listener = SyntheticInboundListener(endpoint: endpoint,
                                                stopGate: listenerStopGate)
        state.withLock { $0.invocations.append(invocation); $0.listeners.append(listener) }
        return listener
    }
}

/// One-shot startup hold so a test can place a committed stop inside the bind.
private final class StartupGate: @unchecked Sendable {
    private struct State {
        var held = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var arrivals = 0
    }
    private let state = Mutex(State())

    var arrivalCount: Int { state.withLock { $0.arrivals } }

    func hold() { state.withLock { $0.held = true } }

    func release() {
        let waiters = state.withLock { value -> [CheckedContinuation<Void, Never>] in
            value.held = false
            let waiters = value.waiters
            value.waiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func arrive() async {
        state.withLock { $0.arrivals += 1 }
        await withCheckedContinuation { continuation in
            var admitted = false
            state.withLock { value in
                if value.held { value.waiters.append(continuation) }
                else { admitted = true }
            }
            if admitted { continuation.resume() }
        }
    }
}

/// Builds the production managed fixture and one service wired only through the
/// injected listener factory. The service is started dormant; each test supplies
/// the explicit owner authorization, so the bind always follows the existing
/// exact preflight instead of bypassing it.
private struct LANLifecycleFixture {
    let base: LANSharingServiceTests.Fixture
    let factory: ListenerFactoryProbe
    let service: LANSharingService
    let identity: DeviceTLSIdentity

    init(endpoint: LANEndpoint,
         identity: DeviceTLSIdentity? = nil,
         validateBinding: @escaping @Sendable (LANSharingPolicy) throws -> Void
            = LANSharingServiceTests.Fixture.loopbackBinding,
         listenerStopGate: StartupGate? = nil) throws {
        let probe = ListenerFactoryProbe(endpoint: endpoint,
                                         listenerStopGate: listenerStopGate)
        let resolvedIdentity = try identity ?? LANSharingServiceTests.syntheticIdentity()
        factory = probe
        self.identity = resolvedIdentity
        base = try LANSharingServiceTests.Fixture(validateBinding: validateBinding)
        service = LANSharingService(
            host: base.host, ownership: base.ownership, directory: base.remote,
            authorization: nil, identityProvider: { _ in resolvedIdentity },
            validateBinding: validateBinding,
            listenerFactory: { binding, policy, identity, owner, trust, gateway in
                try await probe.make(binding: binding, policy: policy, identity: identity,
                                     owner: owner, trust: trust, gateway: gateway)
            })
    }

    func publish() async throws { try await base.publish() }
    func enablePolicy(interface: String = "lo0", address: String = "127.0.0.1") throws {
        try base.enablePolicy(interface: interface, address: address)
    }

    func selection(interface: String = "lo0",
                   address: String = "127.0.0.1") -> LANSharingSelection {
        LANSharingSelection(interface: interface, address: address)
    }

    var selection: LANSharingSelection { selection() }
    var owner: HostReference { base.authorization.owner }

    func finish() async {
        await service.stop()
        await base.finish()
    }
}

/// The one verified local-owner peer a lifecycle test needs to enable the
/// in-memory sharing switch. It uses a private Unix socket pair, never a network
/// listener, and mints the same capability as the production Unix route.
private final class LifecycleLocalOwner {
    let peer: HostPeer
    private let descriptors: [Int32]

    init() throws {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw LANLifecycleTestError.unexpectedMessage
        }
        descriptors = sockets
        peer = try HostPeer.verifiedUnix(descriptor: sockets[0])
    }

    func localOwner() throws -> LocalOwnerContext { try peer.localOwner() }
    func finish() { for descriptor in descriptors { Darwin.close(descriptor) } }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct LANSharingLifecycleTests {
    private func makeEndpoint(port: UInt16 = 47_321) throws -> LANEndpoint {
        try LANEndpoint(address: "127.0.0.1", port: port, scope: nil)
    }

    /// Default-off stays off: no listener factory is invoked and no namespace
    /// store is created, even with an enabled durable policy.
    @Test func defaultOffNeverBindsAListener() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        #expect(f.factory.invocations.isEmpty)
        #expect(!f.base.hasNamespaceStore)
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        await f.finish()
    }

    /// The factory receives exactly the already-proven live numeric selection,
    /// current opt-in, exact owner generation, enrolled identity and the
    /// owner-bound disabled-admission store plus its view-only gateway.
    @Test func authorizedBindUsesExactProofAndReportsItsOwnEndpoint() async throws {
        let endpoint = try makeEndpoint()
        let f = try LANLifecycleFixture(endpoint: endpoint)
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()

        let status = try await f.service.authorize(f.selection, owner: f.owner)
        let invocation = try #require(f.factory.invocations.first)
        #expect(invocation.binding.address == "127.0.0.1")
        #expect(invocation.binding.interface == "lo0")
        // The durable opt-in in this fixture leaves the regular port unallocated;
        // the synthetic listener still reports its own nonzero bound port.
        #expect(invocation.binding.port == nil)
        #expect(invocation.policy.enabled && invocation.policy.address == "127.0.0.1")
        #expect(invocation.owner == f.owner)
        #expect(invocation.deviceID == f.identity.deviceID)
        #expect(!invocation.trustIsDisabled)
        try invocation.store.verifyOwner(f.base.host.hostID)
        let gateway = try #require(await f.service.gateway)
        #expect(invocation.gateway === gateway)

        #expect(status.enabled)
        #expect(status.boundEndpoint == endpoint)
        #expect(status.port == nil)
        #expect(status.availability == .available)
        #expect(status.deviceID == f.identity.deviceID)
        #expect(f.factory.listeners.first?.acceptCount == 0)
        await f.finish()
    }

    /// A listener that reports a different address is not this activation's exact
    /// selection; it is closed and the activation refuses without publishing it.
    @Test func listenerReportingAnotherBindingIsClosedAndRefused() async throws {
        let f = try LANLifecycleFixture(
            endpoint: try LANEndpoint(address: "10.255.255.1", port: 47_321, scope: nil))
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()

        await #expect(throws: DeviceAdministrationError.invalidSelection) {
            _ = try await f.service.authorize(f.selection, owner: f.owner)
        }
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        await f.finish()
    }

    /// The live address vanishes while the bind is suspended at the factory. The
    /// late listener is closed and nothing is published.
    @Test func staleLiveAddressAfterFactoryClosesListenerWithoutPublishing() async throws {
        let available = Mutex(true)
        let live: @Sendable (LANSharingPolicy) throws -> Void = { _ in
            guard available.withLock({ $0 }) else { throw LANTLSError.interfaceUnavailable }
        }
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint(), validateBinding: live)
        try await f.publish()
        try f.enablePolicy()
        f.factory.holdStartup()
        await f.service.start()
        let attempt = Task { () -> DeviceAdministrationError? in
            do {
                _ = try await f.service.authorize(f.selection, owner: f.owner)
                return nil
            } catch let error as DeviceAdministrationError {
                return error
            } catch {
                return .unavailable
            }
        }
        let arrived = await waitForArrival(f.factory, count: 1)
        #expect(arrived)
        // The exact live address vanishes while the bind is suspended.
        available.withLock { $0 = false }
        f.factory.releaseStartup()
        let outcome = await attempt.value
        #expect(outcome == .unavailable)
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        await f.finish()
    }

    /// A committed stop while the bind is still suspended waits for the late
    /// listener and owns its cleanup: the listener is closed before stop returns
    /// and the attempt reports the typed refusal. No endpoint is published.
    @Test func stopDuringStartupOwnsTheLateListener() async throws {
        let listenerStopGate = StartupGate()
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint(),
                                        listenerStopGate: listenerStopGate)
        try await f.publish()
        try f.enablePolicy()
        f.factory.holdStartup()
        await f.service.start()
        let attempt = Task { () -> DeviceAdministrationError? in
            do {
                _ = try await f.service.authorize(f.selection, owner: f.owner)
                return nil
            } catch let error as DeviceAdministrationError {
                return error
            } catch {
                return .unavailable
            }
        }
        let arrived = await waitForArrival(f.factory, count: 1)
        #expect(arrived)
        let stopFinished = Mutex(false)
        let stopping = Task {
            await f.service.stop()
            stopFinished.withLock { $0 = true }
        }
        for _ in 0..<200 where !(await f.base.host.lanSharingClosedForTesting) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await f.base.host.lanSharingClosedForTesting)
        listenerStopGate.hold()
        f.factory.releaseStartup()
        let listenerStopEntered = await waitForListenerStop(listenerStopGate)
        #expect(listenerStopEntered)
        // The stop lost the bind claim race and must still be waiting for the
        // externally created listener to close; it may not report success early.
        #expect(!stopFinished.withLock { $0 })
        listenerStopGate.release()
        await stopping.value
        let outcome = await attempt.value
        #expect(outcome == .unavailable)
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        #expect(!(await f.service.status().enabled))
        await f.finish()
    }

    /// A stop that commits after the pre-bind proof but before the synchronous
    /// bind claim wins: no listener factory is invoked at all, the admitted
    /// tenure is dropped dirty and no endpoint is published.
    @Test func stopWinsBeforeBindInitiationWithoutInvokingTheFactory() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        let (arrivalStream, arrival) = AsyncStream<Void>.makeStream()
        let (releaseStream, release) = AsyncStream<Void>.makeStream()
        await f.service.setBindBarrierForTesting {
            arrival.yield(())
            var iterator = releaseStream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let attempt = Task { () -> DeviceAdministrationError? in
            do {
                _ = try await f.service.authorize(f.selection, owner: f.owner)
                return nil
            } catch let error as DeviceAdministrationError {
                return error
            } catch {
                return .unavailable
            }
        }
        var iterator = arrivalStream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        await f.service.stop()
        release.yield(())
        let outcome = await attempt.value
        #expect(outcome == .unavailable)
        #expect(f.factory.invocations.isEmpty)
        #expect(f.factory.listeners.isEmpty)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        // The local Host is never part of the LAN stop.
        #expect(!(await f.base.host.stopped))
        #expect(await f.base.host.runtimeInfo() != nil)
        await f.finish()
    }

    /// The managed generation is superseded while the listener factory is
    /// suspended. Re-proving the exact published generation after the factory
    /// returns closes the late listener and keeps the endpoint unavailable.
    @Test func retiredGenerationAtFactoryReturnKeepsEndpointUnavailable() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        f.factory.holdStartup()
        await f.service.start()
        let attempt = Task { () -> DeviceAdministrationError? in
            do {
                _ = try await f.service.authorize(f.selection, owner: f.owner)
                return nil
            } catch let error as DeviceAdministrationError {
                return error
            } catch {
                return .unavailable
            }
        }
        let arrived = await waitForArrival(f.factory, count: 1)
        #expect(arrived)
        // A successor generation is published for the same managed build while
        // the factory is still suspended.
        try await f.base.directory.publishExecutingGeneration(
            HostReference(hostID: f.base.host.hostID, generation: UUID()),
            build: f.base.build)
        f.factory.releaseStartup()
        let outcome = await attempt.value
        #expect(outcome == .unavailable)
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        await f.finish()
    }

    /// A link-local listener must report the selected interface's exact scope;
    /// a foreign interface name is refused and closed, and no endpoint is
    /// published.
    @Test func linkLocalListenerWithForeignScopeIsClosedAndRefused() async throws {
        let linkLocal: @Sendable (LANSharingPolicy) throws -> Void = { policy in
            guard policy.interface == "lo0", policy.address == "fe80::1" else {
                throw LANTLSError.invalidBinding
            }
        }
        let f = try LANLifecycleFixture(
            endpoint: try LANEndpoint(address: "fe80::1", port: 47_321, scope: "en1"),
            validateBinding: linkLocal)
        try await f.publish()
        try f.enablePolicy(interface: "lo0", address: "fe80::1")
        await f.service.start()
        await #expect(throws: DeviceAdministrationError.invalidSelection) {
            _ = try await f.service.authorize(f.selection(interface: "lo0", address: "fe80::1"),
                                              owner: f.owner)
        }
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        #expect(!(await f.service.status().enabled))
        await f.finish()
    }

    /// A numeric scope is not translated or guessed at; it is refused rather
    /// than accepted as the selected interface.
    @Test func linkLocalListenerWithNumericScopeIsClosedAndRefused() async throws {
        let linkLocal: @Sendable (LANSharingPolicy) throws -> Void = { policy in
            guard policy.interface == "lo0", policy.address == "fe80::1" else {
                throw LANTLSError.invalidBinding
            }
        }
        let f = try LANLifecycleFixture(
            endpoint: try LANEndpoint(address: "fe80::1", port: 47_321, scope: "7"),
            validateBinding: linkLocal)
        try await f.publish()
        try f.enablePolicy(interface: "lo0", address: "fe80::1")
        await f.service.start()
        await #expect(throws: DeviceAdministrationError.invalidSelection) {
            _ = try await f.service.authorize(f.selection(interface: "lo0", address: "fe80::1"),
                                              owner: f.owner)
        }
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        await f.finish()
    }

    /// The matching selected-interface scope still publishes the exact endpoint;
    /// the stricter check does not blanket-refuse link-local sharing.
    @Test func linkLocalListenerWithSelectedScopePublishesExactEndpoint() async throws {
        let endpoint = try LANEndpoint(address: "fe80::1", port: 47_323, scope: "lo0")
        let linkLocal: @Sendable (LANSharingPolicy) throws -> Void = { policy in
            guard policy.interface == "lo0", policy.address == "fe80::1" else {
                throw LANTLSError.invalidBinding
            }
        }
        let f = try LANLifecycleFixture(endpoint: endpoint, validateBinding: linkLocal)
        try await f.publish()
        try f.enablePolicy(interface: "lo0", address: "fe80::1")
        await f.service.start()
        let status = try await f.service.authorize(
            f.selection(interface: "lo0", address: "fe80::1"), owner: f.owner)
        #expect(status.enabled && status.availability == .available)
        #expect(status.boundEndpoint == endpoint)
        await f.finish()
    }

    /// A refused bind synchronously fences the admitted store's inbound
    /// admission before the awaited listener cleanup. A factory-retained handle
    /// therefore cannot admit trust or writes while teardown suspends, and the
    /// tenure stays dirty.
    @Test func refusedBindFencesRetainedStoreBeforeAwaitedCleanup() async throws {
        let stopGate = StartupGate()
        let f = try LANLifecycleFixture(
            endpoint: try LANEndpoint(address: "10.255.255.1", port: 47_321, scope: nil),
            listenerStopGate: stopGate)
        try await f.publish()
        try f.enablePolicy()
        stopGate.hold()
        await f.service.start()
        let attempt = Task { () -> DeviceAdministrationError? in
            do {
                _ = try await f.service.authorize(f.selection, owner: f.owner)
                return nil
            } catch let error as DeviceAdministrationError {
                return error
            } catch {
                return .unavailable
            }
        }
        let entered = await waitForListenerStop(stopGate)
        #expect(entered)
        let invocation = try #require(f.factory.invocations.first)
        // The factory retained this store; it must already be fenced while the
        // awaited listener close below is still suspended.
        #expect(invocation.store.isAccessDisabled)
        #expect(!invocation.store.isShutDown)
        let device = try DeviceID(spkiSHA256: Data(repeating: 0x51, count: 32))
        let admission = invocation.store.writeAdmission(for: device)
        #expect(throws: LANTLSError.self) { try admission {} }
        stopGate.release()
        let outcome = await attempt.value
        #expect(outcome == .invalidSelection)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        let reopened = try RemoteAccessStore(directory: f.base.remote,
                                             expectedHostID: f.base.host.hostID)
        #expect(reopened.requiresRecovery)
        try reopened.recoverAfterUncleanShutdown(hostID: f.base.host.hostID)
        #expect(!reopened.requiresRecovery)
        try reopened.cleanShutdown(hostID: f.base.host.hostID)
        await f.finish()
    }

    /// Unexpected accept EOF for the current listener clears availability and
    /// tears down its gateway and viewer connection. A local terminal is not
    /// touched, and an intentional stop afterwards stays idempotent.
    @Test func unexpectedAcceptEndRetiresTheViewingLane() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        _ = try await f.service.authorize(f.selection, owner: f.owner)
        let listener = try #require(f.factory.listeners.first)
        let device = try DeviceID(spkiSHA256: Data(repeating: 0xD8, count: 32))
        let trust = try #require(await f.service.trustForTesting())
        try trust.commitPairing(attemptID: UUID(), peer: device, label: "Synthetic viewer")
        let local = try LifecycleLocalOwner()
        defer { local.finish() }
        try await f.base.host.accessCoordinator.configureSharing(
            enabled: true, owner: try local.localOwner())
        let channel = LifecycleChannel(deviceID: device)
        var client = LifecycleClient(channel: channel)
        listener.deliver(channel)
        try client.hello(hostID: f.base.host.hostID)
        let reply = try #require(try await channel.nextMessage())
        guard case .hello = reply.payload else {
            Issue.record("Trusted authenticated channel did not reach the gateway hello")
            await f.finish()
            return
        }
        client.adopt(reply)
        #expect(!channel.isClosed)

        // The external listener stops accepting without an intentional stop.
        listener.finishAccepting()
        let stopped = await waitForStopped(listener)
        #expect(stopped)
        let unavailable = await waitForLaneUnavailable(f.service)
        #expect(unavailable)
        let closed = await waitForClosed(channel)
        #expect(closed)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        #expect(status.problem == "LAN listener stopped accepting connections")
        // Local Host and terminals stay out of LAN teardown.
        #expect(!(await f.base.host.stopped))
        #expect(await f.base.host.runtimeInfo() != nil)
        // An intentional stop after the unexpected end remains idempotent.
        await f.service.stop()
        #expect(listener.isStopped)
        #expect(!(await f.base.host.stopped))
        await f.finish()
    }

    /// Stop closes the bound listener before it returns and the status no longer
    /// reports an endpoint. It must not wait for a pending accept or transport.
    @Test func stopClosesBoundListenerBeforeAcknowledging() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        let status = try await f.service.authorize(f.selection, owner: f.owner)
        #expect(status.enabled)
        let listener = try #require(f.factory.listeners.first)
        await f.service.stop()
        #expect(listener.isStopped)
        let closed = await f.service.status()
        #expect(!closed.enabled && closed.boundEndpoint == nil)
        #expect(await f.service.gateway == nil)
        // Shutting down the LAN lane never ends the owning Host or its local PTYs.
        #expect(!(await f.base.host.stopped))
        #expect(await f.base.host.runtimeInfo() != nil)
        await f.finish()
    }

    /// A listener that reports the same address but a different nonzero regular
    /// port than the durable allocation is also a stale/broadened bind.
    @Test func listenerReportingAnotherPortIsClosedAndRefused() async throws {
        let identity = try LANSharingServiceTests.syntheticIdentity()
        let f = try LANLifecycleFixture(
            endpoint: try LANEndpoint(address: "127.0.0.1", port: 47_999, scope: nil),
            identity: identity)
        try await f.publish()
        try f.enablePolicy()
        // Seed an explicit durable regular port so the proof checks exact reuse.
        let store = try LANSharingPolicyStore(directory: f.base.remote,
                                              namespace: f.base.ownership.paths.namespace)
        var policy = try store.read()
        policy.port = 47_321
        try store.write(policy)
        await f.service.start()

        await #expect(throws: DeviceAdministrationError.invalidSelection) {
            _ = try await f.service.authorize(f.selection, owner: f.owner)
        }
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        await f.finish()
    }

    /// A refused bind drops the admitted tenure dirty and publishes no trust or
    /// gateway. A later open must take the explicit local recovery path; it cannot
    /// silently resume the failed activation. The local Host stays operational.
    @Test func refusedBindLeavesDirtyTenureWithoutTrustOrGateway() async throws {
        let f = try LANLifecycleFixture(
            endpoint: try LANEndpoint(address: "10.255.255.1", port: 47_321, scope: nil))
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        await #expect(throws: DeviceAdministrationError.invalidSelection) {
            _ = try await f.service.authorize(f.selection, owner: f.owner)
        }
        let listener = try #require(f.factory.listeners.first)
        #expect(listener.isStopped)
        #expect(await f.service.gateway == nil)
        #expect(await f.service.trustForTesting() == nil)
        #expect(!(await f.base.host.stopped))
        #expect(await f.base.host.runtimeInfo() != nil)

        let reopened = try RemoteAccessStore(directory: f.base.remote,
                                             expectedHostID: f.base.host.hostID)
        #expect(reopened.requiresRecovery)
        try reopened.recoverAfterUncleanShutdown(hostID: f.base.host.hostID)
        #expect(!reopened.requiresRecovery)
        try reopened.cleanShutdown(hostID: f.base.host.hostID)
        await f.finish()
    }

    /// Unknown and revoked identities reach the gateway only as closed channels
    /// with no application read or write. No frame from any other route is served.
    @Test func staleAndDeniedIdentityChannelsNeverDispatch() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        _ = try await f.service.authorize(f.selection, owner: f.owner)
        let listener = try #require(f.factory.listeners.first)
        let trust = try #require(await f.service.trustForTesting())

        let unknown = try DeviceID(spkiSHA256: Data(repeating: 0xA5, count: 32))
        let unknownChannel = LifecycleChannel(deviceID: unknown)
        listener.deliver(unknownChannel)
        let unknownClosed = await waitForClosed(unknownChannel)
        #expect(unknownClosed)
        #expect(unknownChannel.readCount == 0)
        #expect(unknownChannel.writeCount == 0)

        let revoked = try DeviceID(spkiSHA256: Data(repeating: 0xB6, count: 32))
        try trust.commitPairing(attemptID: UUID(), peer: revoked, label: "Synthetic viewer")
        try trust.revokeInbound(revoked)
        let revokedChannel = LifecycleChannel(deviceID: revoked)
        listener.deliver(revokedChannel)
        let revokedClosed = await waitForClosed(revokedChannel)
        #expect(revokedClosed)
        #expect(revokedChannel.readCount == 0)
        await f.finish()
    }

    /// A trusted authenticated channel reaches the exact view-only gateway and
    /// gets a hello reply. Control is refused at dispatch without any authority.
    @Test func trustedChannelRoutesOnlyThroughViewOnlyGateway() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        _ = try await f.service.authorize(f.selection, owner: f.owner)
        let listener = try #require(f.factory.listeners.first)
        let trust = try #require(await f.service.trustForTesting())

        let device = try DeviceID(spkiSHA256: Data(repeating: 0xC7, count: 32))
        try trust.commitPairing(attemptID: UUID(), peer: device, label: "Synthetic viewer")
        let local = try LifecycleLocalOwner()
        defer { local.finish() }
        try await f.base.host.accessCoordinator.configureSharing(
            enabled: true, owner: try local.localOwner())
        let channel = LifecycleChannel(deviceID: device)
        var client = LifecycleClient(channel: channel)
        listener.deliver(channel)
        try client.hello(hostID: f.base.host.hostID)
        let reply = try #require(try await channel.nextMessage())
        guard case .hello(let hello) = reply.payload else {
            Issue.record("Trusted authenticated channel did not reach the gateway hello")
            await f.finish()
            return
        }
        #expect(hello.hostID == f.base.host.hostID)
        #expect(!hello.capabilities.contains(.requestControl))
        client.adopt(reply)

        try client.send(payload: .requestControl(ControlRequest(
            id: UUID(), deviceID: device, connectionID: client.connectionID,
            generation: client.generation,
            session: RemoteSessionReference(hostID: f.base.host.hostID,
                                            terminalID: TerminalSessionID()),
            attachmentID: UUID())))
        // The view-only gateway rejects the control-bearing operation; the peer
        // sees the typed failure or a close, never a grant or input dispatch.
        let refusal = try await channel.nextMessage()
        #expect(refusal?.payload == .error(.accessDenied) || refusal == nil)
        await f.finish()
    }

    /// A stop while the service is parked in accept closes the listener before it
    /// returns; the pending accept observes the close and no channel is admitted
    /// into the torn-down gateway.
    @Test func stopDuringAcceptClosesListenerAndAdmitsNothing() async throws {
        let f = try LANLifecycleFixture(endpoint: try makeEndpoint())
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        _ = try await f.service.authorize(f.selection, owner: f.owner)
        let listener = try #require(f.factory.listeners.first)
        // Give the accept loop a chance to park on the empty stream.
        for _ in 0..<200 where listener.acceptWaiterCount == 0 {
            await Task.yield()
        }
        #expect(listener.acceptWaiterCount > 0)
        await f.service.stop()
        #expect(listener.isStopped)
        let drained = await waitForNoAcceptWaiters(listener)
        #expect(drained)
        #expect(await f.service.gateway == nil)
        #expect(!(await f.service.status().enabled))
        await f.finish()
    }

    /// A fresh service with the durable policy already enabled is still dormant
    /// without a new explicit owner authorization; no listener is restored
    /// automatically. The exact live selection can then be authorized once.
    @Test func freshServiceWithoutOwnerOptInStaysDormantThenRebinds() async throws {
        let identity = try LANSharingServiceTests.syntheticIdentity()
        let endpoint = try makeEndpoint(port: 47_322)
        let f = try LANLifecycleFixture(endpoint: endpoint, identity: identity)
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        #expect(f.factory.invocations.isEmpty)
        let dormant = await f.service.status()
        #expect(!dormant.enabled && dormant.boundEndpoint == nil)
        #expect(dormant.availability == .unavailable)
        #expect(dormant.problem != nil)

        _ = try await f.service.authorize(f.selection, owner: f.owner)
        #expect(f.factory.invocations.count == 1)
        #expect((await f.service.status()).boundEndpoint == endpoint)
        await f.finish()
    }
}

private func waitForArrival(_ probe: ListenerFactoryProbe, count: Int) async -> Bool {
    for _ in 0..<200 {
        if probe.arrivalCount >= count { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return probe.arrivalCount >= count
}

private func waitForClosed(_ channel: LifecycleChannel) async -> Bool {
    for _ in 0..<200 {
        if channel.isClosed { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return channel.isClosed
}

private func waitForNoAcceptWaiters(_ listener: SyntheticInboundListener) async -> Bool {
    for _ in 0..<200 {
        if listener.acceptWaiterCount == 0 { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return listener.acceptWaiterCount == 0
}

private func waitForListenerStop(_ gate: StartupGate) async -> Bool {
    for _ in 0..<200 {
        if gate.arrivalCount > 0 { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return gate.arrivalCount > 0
}

private func waitForStopped(_ listener: SyntheticInboundListener) async -> Bool {
    for _ in 0..<200 {
        if listener.isStopped { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return listener.isStopped
}

private func waitForLaneUnavailable(_ service: LANSharingService) async -> Bool {
    for _ in 0..<200 {
        if await service.status().boundEndpoint == nil { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await service.status().boundEndpoint == nil
}
#endif
