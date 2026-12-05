import Foundation
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

// Synthetic, platform-independent coverage for `LANDeviceClient`.
//
// The suite deliberately uses no Keychain, Security, Network framework, listener or PTY. It
// exercises the production client state machine against an in-memory peer that speaks the same
// framed `RemoteMessage` protocol as the Host gateway. TLS pinning is represented by the narrow
// `LANDevicePeerEvidence` boundary; the macOS TLS adapter is intentionally not re-proven here.

private enum SyntheticTestError: Error, Equatable {
    case closed, unexpectedMessage, timeout, hostChanged
}

// MARK: - Deterministic transport

/// Single-producer/single-consumer byte mailbox. The client performs one awaited read at a time;
/// tests feed one framed message at a time. Values are never dropped, so a test can assert that
/// no unexpected frame (for example replayed input) was written.
private final class ByteMailbox: @unchecked Sendable {
    private struct State {
        var buffer: [Data] = []
        var waiter: CheckedContinuation<Data?, Never>?
        var finished = false
    }
    private let state = Mutex(State())

    func send(_ value: Data) {
        let waiter = state.withLock { state -> CheckedContinuation<Data?, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.buffer.append(value)
            return nil
        }
        waiter?.resume(returning: value)
    }

    func read() async -> Data? {
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> Data?? in
                if !state.buffer.isEmpty { return .some(state.buffer.removeFirst()) }
                if state.finished { return .some(nil) }
                state.waiter = continuation
                return nil
            }
            if let value = immediate { continuation.resume(returning: value) }
        }
    }

    func finish() {
        let waiter = state.withLock { state -> CheckedContinuation<Data?, Never>? in
            state.finished = true
            let waiter = state.waiter
            state.waiter = nil
            return waiter
        }
        waiter?.resume(returning: nil)
    }

    var bufferedCount: Int { state.withLock { $0.buffer.count } }
}

private final class SyntheticChannel: LANDeviceChannel, @unchecked Sendable {
    let peer: LANDevicePeerEvidence
    private let inbound = ByteMailbox()
    private let outbound = ByteMailbox()
    private struct WriteState {
        var hold = false
        var held = 0
        var release: CheckedContinuation<Void, Never>?
        var closed = false
    }
    private let writes = Mutex(WriteState())

    init(peer: LANDevicePeerEvidence) {
        self.peer = peer
    }

    func read(maxBytes: Int) async throws -> Data? {
        await inbound.read()
    }

    func write(_ bytes: Data) async throws {
        guard bytes.count <= RemoteProtocolLimits.maximumFrameBytes + 4 else {
            throw SyntheticTestError.unexpectedMessage
        }
        let shouldWait = writes.withLock { state -> Bool in
            guard !state.closed else { return false }
            if state.hold { state.held += 1; return true }
            return false
        }
        if shouldWait {
            await withCheckedContinuation { continuation in
                let resumeNow = writes.withLock { state -> Bool in
                    if !state.hold { return true }
                    state.release = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        let closed = writes.withLock { $0.closed }
        if closed { throw SyntheticTestError.closed }
        outbound.send(bytes)
    }

    func close() async {
        let release = writes.withLock { state -> CheckedContinuation<Void, Never>? in
            state.closed = true
            let release = state.release
            state.release = nil
            return release
        }
        release?.resume()
        inbound.finish()
        outbound.finish()
    }

    func feed(_ bytes: Data) {
        inbound.send(bytes)
    }

    func nextFrame() async -> Data? {
        await outbound.read()
    }

    func nextMessage() async throws -> RemoteMessage? {
        guard let frame = await outbound.read() else { return nil }
        guard frame.count > 4 else { throw SyntheticTestError.unexpectedMessage }
        return try RemoteMessage.decodeFrame(Data(frame.dropFirst(4)))
    }

    func setHoldWrites(_ hold: Bool) {
        let release = writes.withLock { state -> CheckedContinuation<Void, Never>? in
            state.hold = hold
            guard !hold else { return nil }
            let release = state.release
            state.release = nil
            return release
        }
        release?.resume()
    }

    var heldWriteCount: Int { writes.withLock { $0.held } }
    var bufferedFrameCount: Int { outbound.bufferedCount }
    var isClosed: Bool { writes.withLock { $0.closed } }
}

private final class SyntheticDialer: LANDeviceDialer, @unchecked Sendable {
    private struct State {
        var channels: [SyntheticChannel]
        var errors: [RemoteConnectionFailure] = []
        var endpoints: [LANEndpoint] = []
        var peers: [DeviceID] = []
    }
    private let state = Mutex(State(channels: []))

    init(channels: [SyntheticChannel]) {
        state.withLock { $0.channels = channels }
    }

    func enqueue(_ channel: SyntheticChannel) {
        state.withLock { $0.channels.append(channel) }
    }

    func failNext(_ failure: RemoteConnectionFailure) {
        state.withLock { $0.errors.append(failure) }
    }

    func connect(endpoint: LANEndpoint, expectedPeer: DeviceID) async throws -> any LANDeviceChannel {
        let next = state.withLock { state -> (RemoteConnectionFailure?, SyntheticChannel?) in
            state.endpoints.append(endpoint)
            state.peers.append(expectedPeer)
            if !state.errors.isEmpty { return (state.errors.removeFirst(), nil) }
            guard !state.channels.isEmpty else { return (RemoteConnectionFailure.unreachable, nil) }
            return (nil, state.channels.removeFirst())
        }
        if let failure = next.0 { throw failure }
        guard let channel = next.1 else { throw RemoteConnectionFailure.unreachable }
        return channel
    }

    var endpoints: [LANEndpoint] { state.withLock { $0.endpoints } }
    var peers: [DeviceID] { state.withLock { $0.peers } }
    var connectCount: Int { state.withLock { $0.endpoints.count } }
    /// Reads the queued channel without removing it; `connect` still owns the dequeue.
    var queuedChannels: [SyntheticChannel] { state.withLock { $0.channels } }
}

private final class SyntheticTrust: LANDeviceTrust, @unchecked Sendable {
    private struct State {
        var devices: [SavedDevice]
        var confirmations: [(DeviceID, UUID)] = []
    }
    private let state: Mutex<State>

    init(device: SavedDevice) {
        state = Mutex(State(devices: [device]))
    }

    func savedDevices() throws -> [SavedDevice] {
        state.withLock { $0.devices }
    }

    func confirmPeer(_ id: DeviceID, hostID: UUID) throws {
        try state.withLock { state in
            guard let index = state.devices.firstIndex(where: { $0.deviceID == id }) else {
                throw SyntheticTestError.unexpectedMessage
            }
            let saved = state.devices[index]
            if let previous = saved.confirmedHostID, previous != hostID {
                throw SyntheticTestError.hostChanged
            }
            state.devices[index] = try SavedDevice(
                deviceID: saved.deviceID,
                confirmedHostID: hostID,
                label: saved.label,
                endpoint: saved.endpoint,
                state: .paired)
            state.confirmations.append((id, hostID))
        }
    }

    func updateEndpoint(_ id: DeviceID, endpoint: LANEndpoint) throws {
        try state.withLock { state in
            guard let index = state.devices.firstIndex(where: { $0.deviceID == id }) else {
                throw SyntheticTestError.unexpectedMessage
            }
            state.devices[index] = try state.devices[index].updatingEndpoint(endpoint)
        }
    }

    var device: SavedDevice? { state.withLock { $0.devices.first } }
    var confirmations: [(DeviceID, UUID)] { state.withLock { $0.confirmations } }
}

private final class SyntheticPairing: LANDevicePairing, @unchecked Sendable {
    private let calls = Mutex<[PairingInvitation]>([])
    func pair(invitation: PairingInvitation, label: String, localScope: String?) async throws {
        calls.withLock { $0.append(invitation) }
    }
    var invitations: [PairingInvitation] { calls.withLock { $0 } }
}

/// Manually advanced monotonic clock. Sleepers are resumed only by `advance` or cancellation;
/// no wall-clock timing enters the client tests.
private final class ManualClock: LANDeviceClock, @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var base = ContinuousClock.now
        var offset: Duration = .zero
        var waiters: [Waiter] = []
    }
    private let state = Mutex(State())

    func now() -> ContinuousClock.Instant {
        state.withLock { $0.base.advanced(by: $0.offset) }
    }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLock { state -> Bool in
                    if deadline <= state.base.advanced(by: state.offset) { return true }
                    state.waiters.append(Waiter(id: id, deadline: deadline, continuation: continuation))
                    return false
                }
                if immediate { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Waiter] in
            state.offset += duration
            let now = state.base.advanced(by: state.offset)
            let due = state.waiters.filter { $0.deadline <= now }
            state.waiters.removeAll { $0.deadline <= now }
            return due
        }
        for waiter in due { waiter.continuation.resume() }
    }

    var pendingSleepers: Int { state.withLock { $0.waiters.count } }
}

private final class UpdateCollector: @unchecked Sendable {
    private struct State {
        var values: [PresentationUpdate] = []
        var finished = false
    }
    private let state = Mutex(State())
    private var task: Task<Void, Never>?

    func start(_ stream: AsyncStream<PresentationUpdate>) {
        task = Task { [self] in
            for await update in stream { state.withLock { $0.values.append(update) } }
            state.withLock { $0.finished = true }
        }
    }

    var values: [PresentationUpdate] { state.withLock { $0.values } }
    var finished: Bool { state.withLock { $0.finished } }
    func cancel() { task?.cancel() }
}

// MARK: - Synthetic Host peer

/// Emits Host-to-client frames with the negotiated envelope identity and a contiguous sequence.
private final class SyntheticHost: @unchecked Sendable {
    let hostID: UUID
    let connectionID = UUID()
    let generation = UUID()
    private let sequence = Mutex<UInt64>(0)

    init(hostID: UUID) {
        self.hostID = hostID
    }

    func frame(_ payload: RemoteMessage.Payload, requestID: UUID = UUID()) throws -> Data {
        let sequence = sequence.withLock { value -> UInt64 in
            value += 1
            return value
        }
        return try RemoteWireCodec.encode(try RemoteMessage(
            requestID: requestID,
            connectionID: connectionID,
            generation: generation,
            sequence: sequence,
            payload: payload))
    }
}

// MARK: - Fixture and protocol helpers

private struct Fixture: Sendable {
    let deviceID: DeviceID
    let localDeviceID: DeviceID
    let hostID: UUID
    let session: TerminalSessionID
    let endpoint: LANEndpoint
    let trust: SyntheticTrust
    let clock: ManualClock
    let dialer: SyntheticDialer
    let channel: SyntheticChannel
    let client: LANDeviceClient
    let pairing: SyntheticPairing?
}

private func makeFixture(
    channels: Int = 1,
    hostID: UUID = UUID(),
    confirmedHostID: UUID? = nil,
    pending: Bool = false,
    tlsVersion: UInt16 = 0x0304,
    earlyData: Bool = false,
    withPairing: Bool = false
) throws -> Fixture {
    let deviceID = try DeviceID(spkiSHA256: Data(repeating: 0x31, count: 32))
    let localDeviceID = try DeviceID(spkiSHA256: Data(repeating: 0x42, count: 32))
    let endpoint = try LANEndpoint(address: "192.0.2.10", port: 9443, scope: nil)
    let saved = try SavedDevice(
        deviceID: deviceID,
        confirmedHostID: pending ? nil : (confirmedHostID ?? hostID),
        label: "Synthetic Studio",
        endpoint: endpoint,
        state: pending ? .pending : .paired)
    let trust = SyntheticTrust(device: saved)
    let peer = LANDevicePeerEvidence(
        deviceID: deviceID,
        tlsVersion: tlsVersion,
        earlyDataAccepted: earlyData)
    let allChannels = (0..<channels).map { _ in SyntheticChannel(peer: peer) }
    let dialer = SyntheticDialer(channels: allChannels)
    let clock = ManualClock()
    let pairing = withPairing ? SyntheticPairing() : nil
    let client = LANDeviceClient(
        dialer: dialer,
        trust: trust,
        pairing: pairing,
        localDeviceID: localDeviceID,
        label: "Synthetic viewer",
        localScope: nil,
        clock: clock)
    return Fixture(
        deviceID: deviceID,
        localDeviceID: localDeviceID,
        hostID: hostID,
        session: TerminalSessionID(),
        endpoint: endpoint,
        trust: trust,
        clock: clock,
        dialer: dialer,
        channel: allChannels[0],
        client: client,
        pairing: pairing)
}

private func nextMessage(_ channel: SyntheticChannel) async throws -> RemoteMessage {
    guard let message = try await channel.nextMessage() else {
        throw SyntheticTestError.closed
    }
    return message
}

private func eventually(_ predicate: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await predicate()) {
        guard ContinuousClock.now < deadline else { throw SyntheticTestError.timeout }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func awaitConnected(_ fixture: Fixture) async throws {
    try await eventually { await fixture.client.currentState.connection == .connected }
}

/// Client-first handshake required by the current gateway: the client addresses the owning Host
/// in its hello, the Host replies with the negotiated connection/generation, then the client
/// subscribes to the catalogue. `catalogue` substitutes the reply to that subscribe request.
private func handshake(
    _ fixture: Fixture,
    host: SyntheticHost,
    catalogue: RemoteMessage.Payload = .catalogue(.update([])),
    channel: SyntheticChannel? = nil
) async throws {
    let channel = channel ?? fixture.channel
    let connecting = Task { try await fixture.client.connect(deviceID: fixture.deviceID) }
    let helloMessage = try await nextMessage(channel)
    guard case .hello(let hello) = helloMessage.payload else {
        throw SyntheticTestError.unexpectedMessage
    }
    #expect(hello.hostID == fixture.hostID)
    #expect(hello.minimumVersion <= RemoteProtocolLimits.version)
    #expect(hello.maximumVersion >= RemoteProtocolLimits.version)
    channel.feed(try host.frame(
        .hello(RemoteHello(
            minimumVersion: RemoteProtocolLimits.version,
            maximumVersion: RemoteProtocolLimits.version,
            hostID: fixture.hostID,
            build: .current,
            capabilities: [.view, .requestControl])),
        requestID: helloMessage.requestID))

    let subscribe = try await nextMessage(channel)
    guard case .catalogue(.subscribe) = subscribe.payload else {
        throw SyntheticTestError.unexpectedMessage
    }
    channel.feed(try host.frame(catalogue, requestID: subscribe.requestID))
    try await connecting.value
    try await awaitConnected(fixture)
}

private struct AttachedFixture {
    let descriptor: RemoteAttachment
    let attachment: TerminalAttachment
    let collector: UpdateCollector
}

private func attach(
    _ fixture: Fixture,
    host: SyntheticHost,
    session: TerminalSessionID? = nil,
    grid: TerminalGrid? = nil,
    channel: SyntheticChannel? = nil,
    collectUpdates: Bool = true
) async throws -> AttachedFixture {
    let resolvedGrid = try grid ?? TerminalGrid(columns: 80, rows: 24)
    let resolvedSession = session ?? fixture.session
    let channel = channel ?? fixture.channel
    let attaching = Task { try await fixture.client.attach(resolvedSession) }
    let request = try await nextMessage(channel)
    guard case .attach(.request(let requestedSession)) = request.payload else {
        throw SyntheticTestError.unexpectedMessage
    }
    #expect(requestedSession == RemoteSessionReference(hostID: fixture.hostID,
                                                       terminalID: resolvedSession))
    let descriptor = RemoteAttachment(
        session: requestedSession,
        attachmentID: UUID(),
        grid: resolvedGrid,
        snapshotID: UUID(),
        baselineSequence: 1)
    // The gateway sends the attachment descriptor with a fresh envelope request ID when its
    // first snapshot starts; it does not echo the attach request ID. Match that here.
    channel.feed(try host.frame(
        .attach(.attached(descriptor)),
        requestID: UUID()))
    let attachment = try await attaching.value
    #expect(attachment.id == descriptor.attachmentID)
    #expect(!attachment.controlling)
    let collector = UpdateCollector()
    if collectUpdates { collector.start(attachment.updates) }
    return AttachedFixture(descriptor: descriptor, attachment: attachment, collector: collector)
}

private func sendSnapshot(
    _ fixture: Fixture,
    host: SyntheticHost,
    descriptor: RemoteAttachment,
    bytes: Data,
    channel: SyntheticChannel? = nil
) throws {
    let channel = channel ?? fixture.channel
    channel.feed(try host.frame(.snapshot(RemoteSnapshotChunk(
        session: descriptor.session,
        attachmentID: descriptor.attachmentID,
        snapshotID: descriptor.snapshotID,
        grid: descriptor.grid,
        chunkIndex: 0,
        totalBytes: bytes.count,
        bytes: bytes,
        isLast: true))))
    channel.feed(try host.frame(.ack(.synchronized(
        attachmentID: descriptor.attachmentID,
        snapshotID: descriptor.snapshotID))))
}

private func sendSnapshotChunks(
    _ fixture: Fixture,
    host: SyntheticHost,
    descriptor: RemoteAttachment,
    bytes: Data,
    channel: SyntheticChannel? = nil
) throws {
    let channel = channel ?? fixture.channel
    let maximum = RemoteProtocolLimits.maximumSnapshotChunkBytes
    var offset = bytes.startIndex
    var index = 0
    while offset < bytes.endIndex {
        let end = min(offset + maximum, bytes.endIndex)
        let isLast = end == bytes.endIndex
        feedFrame(try host.frame(.snapshot(RemoteSnapshotChunk(
            session: descriptor.session,
            attachmentID: descriptor.attachmentID,
            snapshotID: descriptor.snapshotID,
            grid: descriptor.grid,
            chunkIndex: index,
            totalBytes: bytes.count,
            bytes: Data(bytes[offset..<end]),
            isLast: isLast))), channel: channel)
        offset = end
        index += 1
    }
    channel.feed(try host.frame(.ack(.synchronized(
        attachmentID: descriptor.attachmentID,
        snapshotID: descriptor.snapshotID))))
}

/// Mirrors the production transport's read cap: one synthetic read never returns more than
/// `maximumReadBytes`, so a frame larger than that arrives in several pieces and the client's
/// decoder must reassemble it.
private func feedFrame(_ frame: Data, channel: SyntheticChannel) {
    let maximum = RemoteWireCodec.maximumReadBytes
    var offset = frame.startIndex
    while offset < frame.endIndex {
        let end = min(offset + maximum, frame.endIndex)
        channel.feed(Data(frame[offset..<end]))
        offset = end
    }
}

private func synchronize(
    _ fixture: Fixture,
    host: SyntheticHost,
    attached: AttachedFixture,
    bytes: Data = Data("synthetic screen".utf8),
    channel: SyntheticChannel? = nil
) async throws {
    try sendSnapshot(fixture, host: host, descriptor: attached.descriptor, bytes: bytes, channel: channel)
    try await eventually {
        await fixture.client.currentState.synchronization[attached.descriptor.attachmentID] == .synchronized
    }
}

@discardableResult
private func requestAndGrant(
    _ fixture: Fixture,
    host: SyntheticHost,
    attachmentID: UUID,
    channel: SyntheticChannel? = nil
) async throws -> ControlGrant {
    let channel = channel ?? fixture.channel
    let request = try await fixture.client.requestControl(attachmentID: attachmentID)
    let frame = try await nextMessage(channel)
    guard case .requestControl(let sent) = frame.payload else {
        throw SyntheticTestError.unexpectedMessage
    }
    #expect(sent.id == request.id)
    #expect(sent.deviceID == fixture.localDeviceID)
    #expect(sent.connectionID == host.connectionID)
    #expect(sent.generation == host.generation)
    let grant = ControlGrant(
        deviceID: fixture.localDeviceID,
        connectionID: host.connectionID,
        generation: host.generation,
        session: sent.session,
        attachmentID: attachmentID,
        epoch: UUID(),
        permissions: .all,
        nextInputSequence: 1)
    channel.feed(try host.frame(.ack(.controlGranted(grant)), requestID: frame.requestID))
    try await eventually {
        await fixture.client.currentState.control[attachmentID]?.grant == grant
    }
    return grant
}

private func catalogueRecord(
    hostID: UUID,
    terminalID: TerminalSessionID,
    title: String
) throws -> RemoteSessionDescriptor {
    try RemoteSessionDescriptor(
        reference: RemoteSessionReference(hostID: hostID, terminalID: terminalID),
        title: title,
        groupDisplay: nil,
        workingDirectoryDisplay: "~/synthetic",
        activity: nil,
        process: .running,
        exitCode: nil,
        createdAt: Date(timeIntervalSince1970: 1_000),
        lastActivityAt: Date(timeIntervalSince1970: 2_000))
}

// MARK: - Tests

@Suite(.serialized, .timeLimit(.minutes(1)))
struct LANDeviceClientTests {
    @Test func connectsSavedIdentityAfterEndpointUpdate() async throws {
        let fixture = try makeFixture()
        let updated = try LANEndpoint(address: "198.51.100.7", port: 9555, scope: nil)
        try fixture.trust.updateEndpoint(fixture.deviceID, endpoint: updated)
        let host = SyntheticHost(hostID: fixture.hostID)
        let record = try catalogueRecord(
            hostID: fixture.hostID,
            terminalID: fixture.session,
            title: "Remote shell")

        try await handshake(fixture, host: host, catalogue: .catalogue(.update([record])))

        #expect(fixture.dialer.endpoints == [updated])
        #expect(fixture.dialer.peers == [fixture.deviceID])
        #expect(await fixture.client.currentState.connection == .connected)
        // The handshake completes at `.connected`; the catalogue reply is a separate
        // asynchronous publication that can arrive after `connect` returns.
        try await eventually { await fixture.client.currentCatalogue == [record] }
        #expect(await fixture.client.currentCatalogue == [record])
        #expect(fixture.trust.device?.state == .paired)
        #expect(fixture.trust.device?.hostID == fixture.hostID)
        await fixture.client.disconnect()
        #expect(await fixture.client.currentState.connection == .disconnected)
    }

    @Test func pendingPinWithoutConfirmedHostFailsClosedAndPreservesPairing() async throws {
        let fixture = try makeFixture(pending: true)
        await #expect(throws: RemoteConnectionFailure.accessDenied) {
            try await fixture.client.connect(deviceID: fixture.deviceID)
        }
        #expect(fixture.dialer.connectCount == 0)
        #expect(fixture.trust.device?.state == .pending)
        #expect(fixture.trust.device?.hostID == nil)
        #expect(fixture.trust.confirmations.isEmpty)
    }

    @Test func rejectsTLS12AndEarlyDataBeforeSendingHello() async throws {
        let weakTLS = try makeFixture(tlsVersion: 0x0303)
        await #expect(throws: RemoteConnectionFailure.incompatible) {
            try await weakTLS.client.connect(deviceID: weakTLS.deviceID)
        }
        #expect(await weakTLS.client.currentState.connection == .failed(.incompatible))
        #expect(weakTLS.channel.isClosed)

        let early = try makeFixture(earlyData: true)
        await #expect(throws: RemoteConnectionFailure.incompatible) {
            try await early.client.connect(deviceID: early.deviceID)
        }
        #expect(await early.client.currentState.connection == .failed(.incompatible))
        #expect(early.channel.isClosed)
    }

    @Test func rejectsSameKeyDifferentHostNamespaceWithoutRepairingTrust() async throws {
        let fixture = try makeFixture()
        let otherHost = SyntheticHost(hostID: UUID())
        let connecting = Task { try await fixture.client.connect(deviceID: fixture.deviceID) }
        let helloMessage = try await nextMessage(fixture.channel)
        guard case .hello = helloMessage.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        fixture.channel.feed(try otherHost.frame(
            .hello(RemoteHello(
                minimumVersion: RemoteProtocolLimits.version,
                maximumVersion: RemoteProtocolLimits.version,
                hostID: otherHost.hostID,
                build: .current,
                capabilities: [.view, .requestControl])),
            requestID: helloMessage.requestID))

        await #expect(throws: RemoteConnectionFailure.identityChanged) {
            try await connecting.value
        }
        #expect(await fixture.client.currentState.connection == .failed(.identityChanged))
        #expect(fixture.trust.device?.hostID == fixture.hostID)
        #expect(fixture.trust.confirmations.isEmpty)
    }

    @Test func dialerFailureIsTypedAndPreservesPairing() async throws {
        let fixture = try makeFixture()
        fixture.dialer.failNext(.identityChanged)
        await #expect(throws: RemoteConnectionFailure.identityChanged) {
            try await fixture.client.connect(deviceID: fixture.deviceID)
        }
        #expect(await fixture.client.currentState.connection == .failed(.identityChanged))
        #expect(fixture.trust.device?.state == .paired)
        #expect(fixture.trust.device?.hostID == fixture.hostID)
    }

    @Test func connectionAttemptTimesOutAtTenSeconds() async throws {
        let fixture = try makeFixture()
        let connecting = Task { try await fixture.client.connect(deviceID: fixture.deviceID) }
        _ = try await nextMessage(fixture.channel) // client hello; the peer never answers
        try await eventually { fixture.clock.pendingSleepers >= 1 }
        fixture.clock.advance(by: .seconds(10))
        await #expect(throws: RemoteConnectionFailure.timeout) {
            try await connecting.value
        }
        #expect(await fixture.client.currentState.connection == .failed(.timeout))
        #expect(fixture.channel.isClosed)
    }

    @Test func partialSnapshotPlusDeltaFailsClosedWithoutDeliveringBytes() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        let bytes = Data("partial".utf8)

        fixture.channel.feed(try host.frame(.snapshot(RemoteSnapshotChunk(
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            snapshotID: attached.descriptor.snapshotID,
            grid: attached.descriptor.grid,
            chunkIndex: 0,
            totalBytes: bytes.count + 1,
            bytes: bytes,
            isLast: false))))
        // A middle-VT update while one reset is still incomplete cannot be applied safely.
        fixture.channel.feed(try host.frame(.delta(RemotePresentationDelta(
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            bytes: Data("middle".utf8)))))

        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
        #expect(!attached.collector.values.contains { if case .bytes = $0 { return true }; return false })
        attached.collector.cancel()
    }

    @Test func incompleteSnapshotAtTransportLossFailsClosed() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        let bytes = Data("partial".utf8)

        fixture.channel.feed(try host.frame(.snapshot(RemoteSnapshotChunk(
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            snapshotID: attached.descriptor.snapshotID,
            grid: attached.descriptor.grid,
            chunkIndex: 0,
            totalBytes: bytes.count + 4,
            bytes: bytes,
            isLast: false))))
        await fixture.channel.close()

        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
        #expect(!attached.collector.values.contains { if case .bytes = $0 { return true }; return false })
        attached.collector.cancel()
    }

    @Test func wrongSnapshotGridIsRejectedBeforeAnyByteIsDelivered() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        let wrongGrid = try TerminalGrid(columns: 100, rows: 40)
        let bytes = Data("reset".utf8)

        fixture.channel.feed(try host.frame(.snapshot(RemoteSnapshotChunk(
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            snapshotID: attached.descriptor.snapshotID,
            grid: wrongGrid,
            chunkIndex: 0,
            totalBytes: bytes.count,
            bytes: bytes,
            isLast: true))))

        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
        #expect(!attached.collector.values.contains { if case .bytes = $0 { return true }; return false })
        attached.collector.cancel()
    }

    @Test func deltaBeforeSynchronizationFailsClosed() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)

        fixture.channel.feed(try host.frame(.delta(RemotePresentationDelta(
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            bytes: Data("delta".utf8)))))

        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
        #expect(attached.collector.values.isEmpty)
        attached.collector.cancel()
    }

    @Test func unsolicitedAttachAndSequenceGapFailClosed() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let descriptor = RemoteAttachment(
            session: RemoteSessionReference(hostID: fixture.hostID, terminalID: fixture.session),
            attachmentID: UUID(),
            grid: try TerminalGrid(columns: 80, rows: 24),
            snapshotID: UUID(),
            baselineSequence: 1)
        fixture.channel.feed(try host.frame(.attach(.attached(descriptor))))
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))

        let second = try makeFixture()
        let secondHost = SyntheticHost(hostID: second.hostID)
        try await handshake(second, host: secondHost)
        let gap = try RemoteMessage(
            requestID: UUID(),
            connectionID: secondHost.connectionID,
            generation: secondHost.generation,
            sequence: 4,
            payload: .heartbeat(.ping(UUID())))
        second.channel.feed(try RemoteWireCodec.encode(gap))
        try await eventually {
            if case .failed = await second.client.currentState.connection { return true }
            return false
        }
        #expect(await second.client.currentState.connection == .failed(.incompatible))
    }

    @Test func catalogueAssemblesOnlyCompleteMatchingRevisions() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        let first = try catalogueRecord(hostID: fixture.hostID, terminalID: fixture.session, title: "One")
        let secondID = TerminalSessionID()
        let second = try catalogueRecord(hostID: fixture.hostID, terminalID: secondID, title: "Two")

        try await handshake(
            fixture,
            host: host,
            catalogue: .catalogue(.page(revision: host.generation, records: [first], nextCursor: "1")))
        let pageRequest = try await nextMessage(fixture.channel)
        guard case .catalogue(.request(let cursor)) = pageRequest.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(cursor == "1")
        #expect(await fixture.client.currentCatalogue.isEmpty)
        fixture.channel.feed(try host.frame(
            .catalogue(.page(revision: host.generation, records: [second], nextCursor: nil)),
            requestID: pageRequest.requestID))
        try await eventually { await fixture.client.currentCatalogue.count == 2 }
        #expect(await fixture.client.currentCatalogue == [first, second])
        await fixture.client.disconnect()
    }

    @Test func catalogueRecordFromAnotherHostFailsBeforePublication() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        let foreign = try catalogueRecord(hostID: UUID(), terminalID: fixture.session, title: "Foreign")
        try await handshake(
            fixture,
            host: host,
            catalogue: .catalogue(.update([foreign])))
        // The handshake only waits for `connected`, so the catalogue failure may arrive just
        // after it. Both outcomes are fail-closed; assert the final state.
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
        #expect(await fixture.client.currentCatalogue.isEmpty)
    }

    @Test func reattachResyncDropsControlAndRequiresFreshGrant() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        let oldGrant = try await requestAndGrant(
            fixture, host: host, attachmentID: attached.descriptor.attachmentID)

        let newGrid = try TerminalGrid(columns: 100, rows: 30)
        let replacement = RemoteAttachment(
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            grid: newGrid,
            snapshotID: UUID(),
            baselineSequence: 1)
        fixture.channel.feed(try host.frame(.attach(.attached(replacement))))

        let release = try await nextMessage(fixture.channel)
        guard case .release(let released) = release.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(released == oldGrant)
        fixture.channel.feed(try host.frame(.ack(.accepted), requestID: release.requestID))

        try await eventually {
            await fixture.client.currentState.synchronization[attached.descriptor.attachmentID] == .synchronizing
        }
        #expect(await fixture.client.currentState.control[attached.descriptor.attachmentID] == .readOnly)
        #expect(throws: RemoteInputPipeline.Failure.invalidated) {
            try fixture.client.enqueue(
                .input(Data("stale".utf8)),
                attachmentID: attached.descriptor.attachmentID,
                expectedEpoch: oldGrant.epoch)
        }
        try await eventually {
            attached.collector.values.contains(.control(false)) &&
            attached.collector.values.contains(.synchronization(false))
        }

        let replacementBytes = Data("replacement screen".utf8)
        try sendSnapshot(
            fixture, host: host, descriptor: replacement, bytes: replacementBytes)
        try await eventually {
            await fixture.client.currentState.synchronization[attached.descriptor.attachmentID] == .synchronized
        }
        #expect(await fixture.client.currentState.control[attached.descriptor.attachmentID] == .readOnly)
        try await eventually {
            let values = attached.collector.values
            return values.contains(.bytes(Array(replacementBytes)))
                && values.contains(.synchronization(true))
        }

        let newGrant = try await requestAndGrant(
            fixture, host: host, attachmentID: attached.descriptor.attachmentID)
        #expect(newGrant.epoch != oldGrant.epoch)
        try fixture.client.enqueue(
            .input(Data("fresh".utf8)),
            attachmentID: attached.descriptor.attachmentID,
            expectedEpoch: newGrant.epoch)
        let input = try await nextMessage(fixture.channel)
        guard case .input(let frame) = input.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(frame.inputSequence == 1)
        #expect(frame.grant.epoch == newGrant.epoch)
        fixture.channel.feed(try host.frame(.ack(.input(
            attachmentID: attached.descriptor.attachmentID,
            epoch: newGrant.epoch,
            acceptedSequence: 1))))
        try await eventually {
            fixture.client.outstandingInputEvents(attachmentID: attached.descriptor.attachmentID) == 0
        }
        attached.collector.cancel()
        await fixture.client.disconnect()
    }

    @Test func inputIsOrderedCoalescedAndAcknowledged() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        let grant = try await requestAndGrant(
            fixture, host: host, attachmentID: attached.descriptor.attachmentID)
        let grid = try TerminalGrid(columns: 91, rows: 31)

        try fixture.client.enqueue(.focus(true), attachmentID: attached.descriptor.attachmentID)
        try fixture.client.enqueue(.input(Data("paste".utf8)), attachmentID: attached.descriptor.attachmentID)
        try fixture.client.enqueue(.resize(try TerminalGrid(columns: 90, rows: 30)), attachmentID: attached.descriptor.attachmentID)
        try fixture.client.enqueue(.resize(grid), attachmentID: attached.descriptor.attachmentID)

        var events: [RemoteInputEvent] = []
        for _ in 0..<3 {
            let frame = try await nextMessage(fixture.channel)
            guard case .input(let input) = frame.payload else {
                throw SyntheticTestError.unexpectedMessage
            }
            #expect(input.grant == grant)
            events.append(input.event)
            if input.inputSequence > 1 {
                fixture.channel.feed(try host.frame(.ack(.input(
                    attachmentID: attached.descriptor.attachmentID,
                    epoch: grant.epoch,
                    acceptedSequence: input.inputSequence))))
            }
        }
        #expect(events == [
            .focus(true),
            .input(Data("paste".utf8)),
            .resize(grid),
        ])
        try await eventually {
            fixture.client.outstandingInputEvents(attachmentID: attached.descriptor.attachmentID) == 0
        }
        #expect(await fixture.client.currentState.connection == .connected)
        attached.collector.cancel()
        await fixture.client.disconnect()
    }

    @Test func inputOverflowFailsClosedBeforeUnboundedAsyncDelivery() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        _ = try await requestAndGrant(
            fixture, host: host, attachmentID: attached.descriptor.attachmentID)
        fixture.channel.setHoldWrites(true)

        let maximum = RemoteProtocolLimits.maximumInputBytes
        try fixture.client.enqueue(
            .input(Data(repeating: 0x41, count: maximum)),
            attachmentID: attached.descriptor.attachmentID)
        try await eventually { fixture.channel.heldWriteCount == 1 }
        #expect(throws: RemoteInputPipeline.Failure.overflow) {
            try fixture.client.enqueue(
                .input(Data([0x42])),
                attachmentID: attached.descriptor.attachmentID)
        }
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.localUnavailable))
        #expect(fixture.client.outstandingInputEvents(attachmentID: attached.descriptor.attachmentID) == 0)
        #expect(throws: RemoteInputPipeline.Failure.invalidated) {
            try fixture.client.enqueue(
                .input(Data([0x43])),
                attachmentID: attached.descriptor.attachmentID)
        }
        fixture.channel.setHoldWrites(false)
        attached.collector.cancel()
    }

    @Test func heartbeatExpiresAtTwentySecondsWithoutMatchingPong() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)

        try await eventually { fixture.clock.pendingSleepers >= 1 }
        fixture.clock.advance(by: .seconds(5))
        let ping = try await nextMessage(fixture.channel)
        guard case .heartbeat(.ping(let nonce)) = ping.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        fixture.channel.feed(try host.frame(.heartbeat(.pong(nonce))))
        fixture.clock.advance(by: .seconds(14))
        #expect(await fixture.client.currentState.connection == .connected)

        fixture.clock.advance(by: .seconds(6))
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.timeout))
        #expect(fixture.channel.isClosed)
    }

    @Test func unsolicitedPongFailsClosed() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        fixture.channel.feed(try host.frame(.heartbeat(.pong(UUID()))))
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
    }

    @Test func grantWithWrongBindingNeverEnablesInput() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        let request = try await fixture.client.requestControl(
            attachmentID: attached.descriptor.attachmentID)
        let frame = try await nextMessage(fixture.channel)
        guard case .requestControl = frame.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        let wrong = ControlGrant(
            deviceID: try DeviceID(spkiSHA256: Data(repeating: 0x99, count: 32)),
            connectionID: host.connectionID,
            generation: host.generation,
            session: request.session,
            attachmentID: request.attachmentID,
            epoch: UUID(),
            permissions: .all,
            nextInputSequence: 1)
        fixture.channel.feed(try host.frame(.ack(.controlGranted(wrong)), requestID: frame.requestID))
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
        #expect(throws: RemoteInputPipeline.Failure.invalidated) {
            try fixture.client.enqueue(
                .input(Data([0x41])),
                attachmentID: attached.descriptor.attachmentID)
        }
        attached.collector.cancel()
    }

    @Test func detachAwaitsCorrelatedAcknowledgement() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        let detaching = Task { await fixture.client.detach(attached.descriptor.attachmentID) }
        let request = try await nextMessage(fixture.channel)
        guard case .detach(let reference) = request.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(reference.attachmentID == attached.descriptor.attachmentID)
        try await eventually {
            await fixture.client.currentState.synchronization[attached.descriptor.attachmentID] == nil
        }
        #expect(fixture.client.outstandingInputEvents(attachmentID: attached.descriptor.attachmentID) == 0)

        fixture.channel.feed(try host.frame(.ack(.accepted), requestID: request.requestID))
        await detaching.value

        #expect(await fixture.client.currentState.connection == .connected)
        try await eventually { attached.collector.finished }
        let replacement = try await attach(fixture, host: host)
        #expect(replacement.descriptor.attachmentID != attached.descriptor.attachmentID)
        attached.collector.cancel()
        replacement.collector.cancel()
        await fixture.client.disconnect()
    }

    @Test func uncorrelatedDetachAcknowledgementFailsClosed() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        let detaching = Task { await fixture.client.detach(attached.descriptor.attachmentID) }
        _ = try await nextMessage(fixture.channel)
        fixture.channel.feed(try host.frame(.ack(.accepted)))
        await detaching.value
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.incompatible))
        attached.collector.cancel()
    }

    @Test func voluntaryReleaseStaysConnectedAndIgnoresItsAck() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        let grant = try await requestAndGrant(
            fixture, host: host, attachmentID: attached.descriptor.attachmentID)

        try await fixture.client.releaseControl(attachmentID: attached.descriptor.attachmentID)
        let release = try await nextMessage(fixture.channel)
        guard case .release(let released) = release.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(released == grant)
        #expect(await fixture.client.currentState.control[attached.descriptor.attachmentID] == .readOnly)
        #expect(throws: RemoteInputPipeline.Failure.invalidated) {
            try fixture.client.enqueue(
                .input(Data([0x41])),
                attachmentID: attached.descriptor.attachmentID)
        }
        fixture.channel.feed(try host.frame(.ack(.accepted), requestID: release.requestID))
        try await eventually { fixture.channel.bufferedFrameCount == 0 }
        #expect(await fixture.client.currentState.connection == .connected)
        attached.collector.cancel()
        await fixture.client.disconnect()
    }

    @Test func reconnectIsFreshReadOnlyAndNeverReplaysInput() async throws {
        let fixture = try makeFixture(channels: 2)
        let firstHost = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: firstHost)
        let first = try await attach(fixture, host: firstHost)
        try await synchronize(fixture, host: firstHost, attached: first)
        let firstGrant = try await requestAndGrant(
            fixture, host: firstHost, attachmentID: first.descriptor.attachmentID)
        try fixture.client.enqueue(
            .input(Data("old-session\n".utf8)),
            attachmentID: first.descriptor.attachmentID,
            expectedEpoch: firstGrant.epoch)
        let firstInput = try await nextMessage(fixture.channel)
        guard case .input = firstInput.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        await fixture.client.disconnect()
        #expect(await fixture.client.currentState.connection == .disconnected)

        // The second channel is a distinct connection lifetime. A new Host generation and
        // connection ID are minted, and no attachment, grant or queued byte survives.
        let secondChannel = try #require(fixture.dialer.queuedChannels.first)
        let secondHost = SyntheticHost(hostID: fixture.hostID)
        let connecting = Task { try await fixture.client.connect(deviceID: fixture.deviceID) }
        let hello = try await nextMessage(secondChannel)
        guard case .hello = hello.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        secondChannel.feed(try secondHost.frame(
            .hello(RemoteHello(
                minimumVersion: RemoteProtocolLimits.version,
                maximumVersion: RemoteProtocolLimits.version,
                hostID: fixture.hostID,
                build: .current,
                capabilities: [.view, .requestControl])),
            requestID: hello.requestID))
        let subscribe = try await nextMessage(secondChannel)
        guard case .catalogue(.subscribe) = subscribe.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        secondChannel.feed(try secondHost.frame(.catalogue(.update([])), requestID: subscribe.requestID))
        try await connecting.value
        try await awaitConnected(fixture)

        #expect(await fixture.client.currentState.synchronization.isEmpty)
        #expect(await fixture.client.currentState.control.isEmpty)
        #expect(throws: RemoteInputPipeline.Failure.invalidated) {
            try fixture.client.enqueue(
                .input(Data("do-not-replay".utf8)),
                attachmentID: first.descriptor.attachmentID,
                expectedEpoch: firstGrant.epoch)
        }
        #expect(secondChannel.bufferedFrameCount == 0)

        let replacement = try await attach(fixture, host: secondHost, channel: secondChannel)
        try await synchronize(fixture, host: secondHost, attached: replacement, channel: secondChannel)
        #expect(await fixture.client.currentState.control[replacement.descriptor.attachmentID] == .readOnly)
        let replacementGrant = try await requestAndGrant(
            fixture, host: secondHost, attachmentID: replacement.descriptor.attachmentID,
            channel: secondChannel)
        #expect(replacementGrant.epoch != firstGrant.epoch)
        try fixture.client.enqueue(
            .input(Data("new-session\n".utf8)),
            attachmentID: replacement.descriptor.attachmentID,
            expectedEpoch: replacementGrant.epoch)
        let replacementInput = try await nextMessage(secondChannel)
        guard case .input(let input) = replacementInput.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(input.grant.epoch == replacementGrant.epoch)
        #expect(input.inputSequence == 1)
        #expect(input.grant.attachmentID == replacement.descriptor.attachmentID)
        first.collector.cancel()
        replacement.collector.cancel()
        await fixture.client.disconnect()
    }

    @Test func pairingDelegatesToInjectedCoordinator() async throws {
        let fixture = try makeFixture(withPairing: true)
        let invitation = try PairingInvitation(
            deviceID: fixture.deviceID,
            pairingEndpoint: fixture.endpoint,
            serviceEndpoint: fixture.endpoint,
            secret: Data(repeating: 0x5a, count: 32))
        try await fixture.client.pair(invitation)
        #expect(fixture.pairing?.invitations == [invitation])
        #expect(fixture.dialer.connectCount == 0)
    }

    // MARK: - Review regressions: concurrency and lifetime binding

    @Test(arguments: [false, true])
    func lateGrantCannotAnswerNewRequestAfterResync(unrelatedReplyID: Bool) async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)

        // The viewer asks for control; the Host has not answered yet.
        let request = try await fixture.client.requestControl(
            attachmentID: attached.descriptor.attachmentID)
        let requestFrame = try await nextMessage(fixture.channel)
        guard case .requestControl = requestFrame.payload else {
            throw SyntheticTestError.unexpectedMessage
        }

        // The Host resynchronizes the attachment before the grant arrives.
        let replacement = RemoteAttachment(
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            grid: try TerminalGrid(columns: 100, rows: 30),
            snapshotID: UUID(),
            baselineSequence: 1)
        fixture.channel.feed(try host.frame(.attach(.attached(replacement))))
        try sendSnapshot(fixture, host: host, descriptor: replacement, bytes: Data("new".utf8))
        try await eventually {
            let state = await fixture.client.currentState
            return state.synchronization[request.attachmentID] == .synchronized
                && state.control[request.attachmentID] == .readOnly
        }
        let fresh = try await fixture.client.requestControl(attachmentID: request.attachmentID)
        let freshFrame = try await nextMessage(fixture.channel)
        guard case .requestControl(let sent) = freshFrame.payload, sent == fresh else {
            throw SyntheticTestError.unexpectedMessage
        }

        // Now the obsolete grant arrives. It must be released, never applied.
        let stale = ControlGrant(
            deviceID: fixture.localDeviceID,
            connectionID: host.connectionID,
            generation: host.generation,
            session: request.session,
            attachmentID: attached.descriptor.attachmentID,
            epoch: UUID(),
            permissions: .all,
            nextInputSequence: 1)
        fixture.channel.feed(try host.frame(.ack(.controlGranted(stale)),
            requestID: unrelatedReplyID ? UUID() : requestFrame.requestID))

        // A ping is a wire-order barrier even if the client never sends the expected release.
        let nonce = UUID()
        fixture.channel.feed(try host.frame(.heartbeat(.ping(nonce))))
        let release = try await nextMessage(fixture.channel)
        #expect(await fixture.client.currentState.control[request.attachmentID] == .waiting(fresh))
        #expect(throws: RemoteInputPipeline.Failure.invalidated) {
            try fixture.client.enqueue(
                .input(Data("stale".utf8)),
                attachmentID: attached.descriptor.attachmentID,
                expectedEpoch: stale.epoch)
        }

        try #require(release.payload == .release(stale))
        let pong = try await nextMessage(fixture.channel)
        #expect(pong.payload == .heartbeat(.pong(nonce)))
        fixture.channel.feed(try host.frame(.ack(.accepted), requestID: release.requestID))
        let approved = ControlGrant(
            deviceID: fixture.localDeviceID,
            connectionID: host.connectionID,
            generation: host.generation,
            session: fresh.session,
            attachmentID: fresh.attachmentID,
            epoch: UUID(),
            permissions: .all,
            nextInputSequence: 1)
        fixture.channel.feed(try host.frame(.ack(.controlGranted(approved)), requestID: freshFrame.requestID))
        try await eventually {
            await fixture.client.currentState.control[fresh.attachmentID] == .controlling(approved)
        }
        attached.collector.cancel()
        await fixture.client.disconnect()
    }

    /// A valid grant that no pending request explains (for example a duplicate or replayed grant)
    /// is released and never enables input.
    @Test func unsolicitedGrantIsReleasedWithoutActivatingInput() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)

        let unsolicited = ControlGrant(
            deviceID: fixture.localDeviceID,
            connectionID: host.connectionID,
            generation: host.generation,
            session: attached.descriptor.session,
            attachmentID: attached.descriptor.attachmentID,
            epoch: UUID(),
            permissions: .all,
            nextInputSequence: 1)
        fixture.channel.feed(try host.frame(.ack(.controlGranted(unsolicited))))

        let release = try await nextMessage(fixture.channel)
        guard case .release(let released) = release.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(released == unsolicited)
        #expect(await fixture.client.currentState.connection == .connected)
        #expect(await fixture.client.currentState.control[attached.descriptor.attachmentID] == .readOnly)
        #expect(throws: RemoteInputPipeline.Failure.invalidated) {
            try fixture.client.enqueue(
                .input(Data([0x41])),
                attachmentID: attached.descriptor.attachmentID)
        }
        attached.collector.cancel()
        await fixture.client.disconnect()
    }

    /// A denial or expiry that answers the exact pending ask is nonfatal: only that consent
    /// request fails, while another grant and the live read-only view remain usable.
    @Test func correlatedControlDenialOrExpiryKeepsOtherGrantsAndTheLiveView() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let controlling = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: controlling)
        let grant = try await requestAndGrant(
            fixture, host: host, attachmentID: controlling.descriptor.attachmentID)

        let waiting = try await attach(fixture, host: host, session: TerminalSessionID())
        try await synchronize(fixture, host: host, attached: waiting)
        let waitingID = waiting.descriptor.attachmentID

        let denied = try await fixture.client.requestControl(attachmentID: waitingID)
        let deniedFrame = try await nextMessage(fixture.channel)
        try #require(deniedFrame.payload == .requestControl(denied))
        fixture.channel.feed(try host.frame(.error(.accessDenied),
                                            requestID: deniedFrame.requestID))
        try await eventually {
            await fixture.client.currentState.control[waitingID] == .failed(.accessDenied)
        }
        #expect(await fixture.client.currentState.connection == .connected)
        #expect(await fixture.client.currentState.control[controlling.descriptor.attachmentID]
            == .controlling(grant))
        #expect(await fixture.client.currentState.synchronization[waitingID] == .synchronized)
        try fixture.client.enqueue(
            .input(Data([0x41])),
            attachmentID: controlling.descriptor.attachmentID,
            expectedEpoch: grant.epoch)
        let input = try await nextMessage(fixture.channel)
        guard case .input(let sentInput) = input.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(sentInput.grant == grant)
        fixture.channel.feed(try host.frame(
            .ack(.input(attachmentID: grant.attachmentID, epoch: grant.epoch,
                        acceptedSequence: 1)),
            requestID: input.requestID))

        let expired = try await fixture.client.requestControl(attachmentID: waitingID)
        let expiredFrame = try await nextMessage(fixture.channel)
        try #require(expiredFrame.payload == .requestControl(expired))
        fixture.channel.feed(try host.frame(.error(.timeout),
                                            requestID: expiredFrame.requestID))
        try await eventually {
            await fixture.client.currentState.control[waitingID] == .failed(.timeout)
        }
        #expect(await fixture.client.currentState.connection == .connected)
        #expect(await fixture.client.currentState.control[controlling.descriptor.attachmentID]
            == .controlling(grant))
        #expect(await fixture.client.currentState.synchronization[waitingID] == .synchronized)

        controlling.collector.cancel()
        waiting.collector.cancel()
        await fixture.client.disconnect()
    }

    /// An outcome that no pending ask explains is not converted into a local consent result;
    /// it remains a connection failure so the viewer cannot keep unverified authority state.
    @Test func uncorrelatedControlFailureStillFailsClosed() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        _ = try await fixture.client.requestControl(
            attachmentID: attached.descriptor.attachmentID)
        _ = try await nextMessage(fixture.channel)
        fixture.channel.feed(try host.frame(.error(.accessDenied), requestID: UUID()))
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(await fixture.client.currentState.connection == .failed(.accessDenied))
        attached.collector.cancel()
    }

    /// The hello reply can be read before `connect` reaches its await. Installing the completion
    /// before IO must make the handshake observable without waiting for the 10-second timeout.
    @Test func helloReplyRacingConnectCompletionStillFinishesHandshake() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        // Feed the reply pre-emptively: the reader may dispatch it immediately after the hello
        // write, racing the connect task's own suspension point.
        let connecting = Task { try await fixture.client.connect(deviceID: fixture.deviceID) }
        let helloMessage = try await nextMessage(fixture.channel)
        fixture.channel.feed(try host.frame(
            .hello(RemoteHello(
                minimumVersion: RemoteProtocolLimits.version,
                maximumVersion: RemoteProtocolLimits.version,
                hostID: fixture.hostID,
                build: .current,
                capabilities: [.view, .requestControl])),
            requestID: helloMessage.requestID))
        let subscribe = try await nextMessage(fixture.channel)
        fixture.channel.feed(try host.frame(.catalogue(.update([])), requestID: subscribe.requestID))
        try await connecting.value
        #expect(await fixture.client.currentState.connection == .connected)
        // The heartbeat loop now owns the only outstanding sleep; the handshake did not fall
        // back to the 10-second connection timeout.
        #expect(fixture.clock.pendingSleepers <= 1)
        await fixture.client.disconnect()
    }

    /// A hello that does not echo this attempt's own request ID is rejected rather than treated
    /// as the negotiated connection.
    @Test func helloWithUnrelatedRequestIDFailsClosed() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        let connecting = Task { try await fixture.client.connect(deviceID: fixture.deviceID) }
        _ = try await nextMessage(fixture.channel)
        fixture.channel.feed(try host.frame(
            .hello(RemoteHello(
                minimumVersion: RemoteProtocolLimits.version,
                maximumVersion: RemoteProtocolLimits.version,
                hostID: fixture.hostID,
                build: .current,
                capabilities: [.view, .requestControl])),
            requestID: UUID()))
        await #expect(throws: (any Error).self) { try await connecting.value }
        try await eventually {
            if case .failed = await fixture.client.currentState.connection { return true }
            return false
        }
        #expect(fixture.channel.isClosed)
    }

    @Test func cancellingConnectWithoutHelloThrowsAndAllowsReconnect() async throws {
        let fixture = try makeFixture()
        fixture.channel.setHoldWrites(true)
        let connecting = Task { try await fixture.client.connect(deviceID: fixture.deviceID) }
        // Enter the hello wait already cancelled; the peer never sends a hello reply.
        try await eventually { fixture.channel.heldWriteCount == 1 }
        connecting.cancel()
        fixture.channel.setHoldWrites(false)
        switch await connecting.result {
        case .failure(let failure):
            #expect(failure as? RemoteConnectionFailure == .cancelled)
        case .success:
            Issue.record("connect returned success without a verified hello")
            await fixture.client.disconnect()
            return
        }
        try #require(await fixture.client.currentState.connection == .failed(.cancelled))
        #expect(fixture.channel.isClosed)

        let replacement = SyntheticChannel(peer: fixture.channel.peer)
        fixture.dialer.enqueue(replacement)
        try await handshake(fixture, host: SyntheticHost(hostID: fixture.hostID), channel: replacement)
        await fixture.client.disconnect()
    }

    /// A correlated release receipt clears only the exact attachment/epoch that is releasing, so
    /// a fresh control request can be made on the same attachment afterwards.
    @Test func releaseAcknowledgementClearsOnlyMatchingLifetime() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host)
        try await synchronize(fixture, host: host, attached: attached)
        let first = try await requestAndGrant(
            fixture, host: host, attachmentID: attached.descriptor.attachmentID)

        try await fixture.client.releaseControl(attachmentID: attached.descriptor.attachmentID)
        let release = try await nextMessage(fixture.channel)
        guard case .release(let released) = release.payload else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(released == first)
        // While the release is unacknowledged a second request is refused.
        await #expect(throws: RemoteConnectionFailure.accessDenied) {
            try await fixture.client.requestControl(attachmentID: attached.descriptor.attachmentID)
        }

        fixture.channel.feed(try host.frame(.ack(.accepted), requestID: release.requestID))
        // The matching receipt clears `releasing` when the reader dispatches it; the same
        // attachment may then be requested again without a connection reset.
        var second: ControlRequest?
        try await eventually {
            second = try? await fixture.client.requestControl(
                attachmentID: attached.descriptor.attachmentID)
            return second != nil
        }
        let secondRequest = try #require(second)
        #expect(secondRequest.attachmentID == attached.descriptor.attachmentID)
        #expect(secondRequest.session == attached.descriptor.session)
        #expect(await fixture.client.currentState.control[attached.descriptor.attachmentID]
                == .waiting(secondRequest))
        attached.collector.cancel()
        await fixture.client.disconnect()
    }

    @Test func maximalQueuedSnapshotPrecedesAllowedDeltas() async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host, collectUpdates: false)
        let bytes = Data(repeating: 0x41, count: RemoteProtocolLimits.maximumSnapshotBytes)
        try sendSnapshotChunks(fixture, host: host, descriptor: attached.descriptor, bytes: bytes)
        let delta = Data(repeating: 0x42, count: RemoteProtocolLimits.maximumSnapshotChunkBytes)
        for _ in 0..<4 {
            try sendDelta(delta, fixture: fixture, host: host, attached: attached)
        }
        let nonce = UUID()
        fixture.channel.feed(try host.frame(.heartbeat(.ping(nonce))))
        // Do not begin draining until the client has dispatched the snapshot and all deltas.
        let reply = try await fixture.channel.nextMessage()
        try #require(reply?.payload == .heartbeat(.pong(nonce)))
        var updates = attached.attachment.updates.makeAsyncIterator()
        guard case .bytes(let delivered) = await updates.next() else {
            throw SyntheticTestError.unexpectedMessage
        }
        #expect(delivered.count == bytes.count)
        #expect(delivered.withUnsafeBytes { bytes.elementsEqual($0) })
        #expect(await updates.next() == .synchronization(true))
        for _ in 0..<4 {
            #expect(await updates.next() == .bytes(Array(delta)))
        }
        #expect(await fixture.client.currentState.connection == .connected)
        await fixture.client.disconnect()
    }

    @Test(arguments: [false, true])
    func undrainedDeltasRemainBounded(byEntries: Bool) async throws {
        let fixture = try makeFixture()
        let host = SyntheticHost(hostID: fixture.hostID)
        try await handshake(fixture, host: host)
        let attached = try await attach(fixture, host: host, collectUpdates: false)
        try await synchronize(fixture, host: host, attached: attached)
        let delta = Data(repeating: 0x42, count: byEntries ? 1 : RemoteProtocolLimits.maximumSnapshotChunkBytes)
        // The snapshot and synchronization marker already occupy two of the 256 entries.
        for _ in 0..<(byEntries ? 254 : 4) {
            try sendDelta(delta, fixture: fixture, host: host, attached: attached)
        }
        let nonce = UUID()
        fixture.channel.feed(try host.frame(.heartbeat(.ping(nonce))))
        let reply = try await nextMessage(fixture.channel)
        #expect(reply.payload == .heartbeat(.pong(nonce)))
        try sendDelta(Data([0x43]), fixture: fixture, host: host, attached: attached)
        try await eventually { await fixture.client.currentState.connection == .failed(.incompatible) }
    }

    private func sendDelta(_ bytes: Data, fixture: Fixture, host: SyntheticHost, attached: AttachedFixture) throws {
        feedFrame(try host.frame(.delta(RemotePresentationDelta(
            session: attached.descriptor.session, attachmentID: attached.descriptor.attachmentID,
            bytes: bytes))), channel: fixture.channel)
    }
}
