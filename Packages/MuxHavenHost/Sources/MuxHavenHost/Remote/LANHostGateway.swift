#if os(macOS)
import Foundation
import Synchronization
import MuxHavenCore

/// Runs the nonblocking submission at the transport's acceptance boundary, or throws
/// without submitting. Acceptance is not delivery; it does not permit later retraction.
public typealias LANGatewayWriteAdmission = @Sendable (_ submit: () throws -> Void) throws -> Void

/// The narrow transport a gateway accepts. Production passes a mutually authenticated
/// `TLSChannel`; tests pass a deterministic in-memory channel. The peer evidence is
/// verifier-produced and is rechecked against the durable trust store at admission.
public protocol LANGatewayChannel: Sendable {
    var peer: TLSPeerEvidence { get }
    func read(maxBytes: Int) async throws -> Data?
    func write(_ bytes: Data, admitting: @escaping LANGatewayWriteAdmission) async throws
    func close() async
}

extension TLSChannel: LANGatewayChannel {}

/// Durable admission state consumed before a remote session can be served. Sharing
/// enablement and the exact owner stay separate: this store never chooses an owner.
public protocol LANGatewayTrust: TLSCurrentTrust {
    var isAccessDisabled: Bool { get }
    /// The connection's immediate revocation fence, complementary to the durable lookup.
    func writeAdmission(for deviceID: DeviceID) -> LANGatewayWriteAdmission
    /// Bounded durable-store lifecycle notifications. The gateway subscribes once and
    /// fails closed when the stream ends while it is still serving, so revocation cannot
    /// silently stop being observed.
    func accessChanges() -> AsyncStream<RemoteAccessChange>
}

extension RemoteAccessStore: LANGatewayTrust {
    public func accessChanges() -> AsyncStream<RemoteAccessChange> { changes() }
}

public enum LANGatewayError: Error, Equatable, Sendable {
    case unsupported, unauthenticated, capacity, invalidMessage, sessionUnavailable
    case snapshotTooLarge, snapshotInProgress, closed
}

/// Internal selection of the dormant snapshot-continuity surface.
///
/// Production is always `.disabled`: the public initializer keeps that default, the gateway
/// never advertises or negotiates `RemoteCapabilities.snapshotContinuity`, and every
/// continuity record therefore fails closed on a served connection. `.synthetic` exists only
/// so the Host transition fence and its cut validation can be exercised end to end against a
/// synthetic channel until a real client renderer can prove snapshot application. Selecting
/// it must never be reachable from configuration, the wire or the app.
enum LANHostContinuitySeam: Equatable, Sendable {
    case disabled
    case synthetic
}

/// The presentation/grid boundary owned by the Host. Implemented by the persistent
/// catalogue owner; a test fixture supplies the same values without PTYs or Keychain.
protocol LANHostSessionSource: Sendable {
    func sessions() async -> [TerminalSession]
    func previewRemote(_ id: TerminalSessionID, lines: Int) async throws -> [String]
    /// Signal producer retirement synchronously, before finishing the buffered stream.
    func attachRemote(_ id: TerminalSessionID,
                      onEnd: @escaping @Sendable () -> Void) async throws -> LANHostAttachment
    func detachRemote(_ attachmentID: UUID) async
}

struct LANHostAttachment: Sendable {
    let attachment: TerminalAttachment
    let control: any RemoteControlTerminal
    let grid: TerminalGrid
    /// The canonical emulator grid can change only from the owning Host. A viewer never
    /// resizes it; a grid change is surfaced as a fresh snapshot rather than a delta.
    let currentGrid: @Sendable () -> TerminalGrid?
}

extension PersistentTerminalHost: LANHostSessionSource {
    func attachRemote(_ id: TerminalSessionID,
                      onEnd: @escaping @Sendable () -> Void = {}) async throws -> LANHostAttachment {
        let recordID = policy == nil ? nil : try store.record(terminalID: id)?.id
        guard policy == nil || recordID != nil else { throw LANGatewayError.sessionUnavailable }
        // Resolve the control target first so a terminal without a canonical grid fails
        // before a presentation attachment is created.
        let control = try await remoteControlTerminal(id)
        guard let terminal = control as? HostedTerminal, let grid = terminal.currentGrid() else {
            throw LANGatewayError.sessionUnavailable
        }
        // A LAN viewer observes the canonical presentation only. The passive seam keeps
        // it out of local OpenCode tab admission and never makes it the local focus or
        // grid owner; a later control grant still targets this exact attachment.
        let attachment = try await local.attachPassive(id, expected: terminal, onEnd: onEnd)
        do {
            if let barrier = managedRemoteAttachBarrier { try await barrier(attachment) }
            // Same exact executing-generation and fresh durable-attempt proof as
            // the LAN preview, so both observation paths share one authority.
            try await requireRemoteAttempt(recordID: recordID, for: id)
            guard !stopped else { throw LANGatewayError.sessionUnavailable }
        } catch {
            // The allocating terminal may already have left the Local registry.
            terminal.detach(attachment.id)
            throw LANGatewayError.sessionUnavailable
        }
        return LANHostAttachment(attachment: attachment, control: control, grid: grid,
                                 currentGrid: { terminal.currentGrid() })
    }

    func detachRemote(_ attachmentID: UUID) async { await detach(attachmentID) }
}

/// Monotonic time source. Heartbeat cadence and liveness deadlines use this clock,
/// never a peer wall clock. Tests inject a manually advanced clock.
protocol LANGatewayClock: Sendable {
    func now() -> ContinuousClock.Instant
    func sleep(until deadline: ContinuousClock.Instant) async throws
}

struct SystemLANGatewayClock: LANGatewayClock {
    func now() -> ContinuousClock.Instant { .now }
    func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await Task.sleep(until: deadline, clock: .continuous)
    }
}

/// One writer per connection. Frames are admitted by the existing bounded scheduler and
/// written in scheduler order; a failed or uncertain write closes the transport instead
/// of retrying or replaying a frame.
actor LANOutbound {
    private let channel: any LANGatewayChannel
    private let peer: HostPeer
    private let coordinator: HostAccessCoordinator
    private let admission: RemoteEffectAdmission
    private let onFailure: @Sendable () async -> Void
    private var scheduler = RemoteOutputScheduler()
    private var writer: Task<Void, Never>?
    private var failed = false
    private var presentationWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    init(channel: any LANGatewayChannel, peer: HostPeer,
         coordinator: HostAccessCoordinator, admission: @escaping RemoteEffectAdmission,
         onFailure: @escaping @Sendable () async -> Void) {
        self.channel = channel
        self.peer = peer
        self.coordinator = coordinator
        self.admission = admission
        self.onFailure = onFailure
    }

    func register(_ attachmentID: UUID) throws {
        guard !failed else { throw LANGatewayError.closed }
        try scheduler.registerAttachment(attachmentID)
    }

    func enqueue(_ message: RemoteMessage, attachmentID: UUID?) throws {
        guard !failed, peer.admitsWork else { throw LANGatewayError.closed }
        try scheduler.enqueue(message, attachmentID: attachmentID)
        kick()
    }

    func remove(_ attachmentID: UUID) {
        scheduler.removeAttachment(attachmentID)
        resumePresentationWaiters(attachmentID)
        kick()
    }

    /// Used to serialize snapshots across attachments. The scheduler charges active writes.
    /// Returns whether every presentation byte for this attachment completed its transport
    /// write; a close or failed write resumes the waiter with false so a caller never records a
    /// queued frame as delivered.
    @discardableResult
    func waitForPresentationDrain(_ attachmentID: UUID) async -> Bool {
        guard scheduler.presentationBytes(for: attachmentID) > 0 else { return !failed }
        await withCheckedContinuation { presentationWaiters[attachmentID, default: []].append($0) }
        return !failed && scheduler.presentationBytes(for: attachmentID) == 0
    }

    /// A payload-free diagnostic is best effort on an idle transport only. Never drain
    /// queued work or wait for a previous write when admission has been closed.
    func sendTerminalError(_ message: RemoteMessage) async throws {
        guard case .error = message.payload, !failed, writer == nil,
              scheduler.totalByteCount == 0 else { return }
        failed = true
        try scheduler.enqueue(message, attachmentID: nil)
        guard let frame = try scheduler.nextFrame() else { return }
        try await channel.write(frame, admitting: { try $0() })
    }

    func close() {
        failed = true
        scheduler.cancel()
        writer?.cancel()
        writer = nil
        resumeAll()
    }

    private func kick() {
        guard writer == nil, !failed, scheduler.totalByteCount > 0 else { return }
        writer = Task { [weak self] in await self?.drain() }
    }

    private func drain() async {
        defer { writer = nil }
        do {
            while !failed, let frame = try scheduler.nextFrame() {
                // Bounds include this selected frame while its durable trust check and
                // write are outstanding. The transport rechecks the revocation fences
                // on its own queue, not before hopping to it.
                try await coordinator.validateRemoteView(peer)
                guard !failed else { return }
                try await channel.write(frame, admitting: admission)
                guard !failed else { return }
                scheduler.completeWrite()
                resumeDrainedPresentations()
            }
        } catch {
            guard !failed else { return } // Explicit close already owns teardown.
            peer.closeAdmission()
            failed = true
            scheduler.cancel()
            resumeAll()
            await onFailure()
        }
    }

    private func resumeDrainedPresentations() {
        for (id, waiters) in presentationWaiters where scheduler.presentationBytes(for: id) == 0 {
            presentationWaiters.removeValue(forKey: id)
            for waiter in waiters { waiter.resume() }
        }
    }

    private func resumePresentationWaiters(_ id: UUID) {
        guard let waiters = presentationWaiters.removeValue(forKey: id) else { return }
        for waiter in waiters { waiter.resume() }
    }

    private func resumeAll() {
        for waiters in presentationWaiters.values {
            for waiter in waiters { waiter.resume() }
        }
        presentationWaiters.removeAll()
    }
}

/// Serializes complete snapshot streams on one connection. The bounded scheduler permits
/// one in-progress snapshot; holding this gate until the last chunk is written keeps a
/// second attachment from being rejected while the first is still draining.
actor LANGatewaySnapshotGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().resume() }
    }
}

/// Authenticated network admission for exactly one owning Host generation.
///
/// Authority is minted only from TLS evidence plus the durable trust lookup. The gateway
/// never constructs a local-owner context and never maps wire fields to local operations.
/// It owns per-connection read/heartbeat tasks, and releases attachments without ending
/// PTYs. Local-owner admission stays in the existing Unix RPC path.
public actor LANHostGateway {
    /// The producer and voluntary detach race only for this attachment's end notification.
    private final class PassiveObservation: Sendable {
        let watching = Atomic(true)
    }

    private struct AttachmentState {
        let session: RemoteSessionReference
        let attachment: TerminalAttachment
        let observation: PassiveObservation
        var pump: Task<Void, Never>?
        var synchronized = false
        /// Both resets and deltas must be exactly one past the last passive event.
        var passiveSequence: UInt64 = 0
        /// Dormant continuity fence. `nil` in production, so a served connection keeps its
        /// legacy reset behavior unchanged.
        var continuity: RemoteSnapshotContinuityFence?
        /// Proof/input bindings that named a position of the current lifetime which has not
        /// drained yet. The producer pump resumes them; a close answers false so a stalled
        /// snapshot can never be mistaken for delivery.
        var deliveryWaiters: [DeliveryWaiter] = []
        /// The producer position whose transport write is in flight. Its bytes may already be
        /// observable to the client before this pump records the delivery, so a proof that
        /// names it must wait for the exact completion rather than being read as an invented
        /// position. `nil` when no write is outstanding for the current lifetime.
        var inflightPosition: UInt64?
    }

    private struct DeliveryWaiter {
        let snapshotID: UUID
        let position: UInt64
        let continuation: CheckedContinuation<Bool, Never>
    }

    private final class ConnectionState: @unchecked Sendable {
        let id: UUID
        let peer: HostPeer
        let channel: any LANGatewayChannel
        let outbound: LANOutbound
        let gate = LANGatewaySnapshotGate()
        let continuity: LANHostContinuitySeam
        var attachments: [UUID: AttachmentState] = [:]
        var negotiatedConnectionID: UUID
        var lastSequence: UInt64 = 0
        var outstandingPing: UUID?
        var changeTask: Task<Void, Never>?
        var reader: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
        var livenessTask: Task<Void, Never>?
        var helloTimer: Task<Void, Never>?
        var pumpTasks: [UUID: Task<Void, Never>] = [:]
        var helloSeen = false
        var closed = false
        var retirement: Task<Void, Never>?

        init(id: UUID, peer: HostPeer, channel: any LANGatewayChannel,
             coordinator: HostAccessCoordinator, admission: @escaping RemoteEffectAdmission,
             continuity: LANHostContinuitySeam,
             onWriteFailure: @escaping @Sendable () async -> Void) {
            self.id = id
            self.peer = peer
            self.channel = channel
            self.continuity = continuity
            self.outbound = LANOutbound(channel: channel, peer: peer, coordinator: coordinator,
                                        admission: admission, onFailure: onWriteFailure)
            self.negotiatedConnectionID = peer.connectionID
        }
    }

    private let owner: HostReference
    private let trust: any LANGatewayTrust
    private let coordinator: HostAccessCoordinator
    private let source: any LANHostSessionSource
    private let clock: any LANGatewayClock
    private let continuity: LANHostContinuitySeam
    private var connections: [UUID: ConnectionState] = [:]
    private var stopped = false
    private var trustTask: Task<Void, Never>?

    /// Service-facing entry for the owning Host and its durable trust store. The store must
    /// positively prove this stable Host identity from its durable owner binding; a store
    /// opened for another Host, or with no bound Host, is rejected before it can admit
    /// peers. The exact owner generation is taken from the persistent Host; no active-pointer
    /// or catalogue lookup is consulted. Tests use the internal initializer with synthetic
    /// sources/clocks.
    public init(host: PersistentTerminalHost, trust: RemoteAccessStore) throws {
        try trust.verifyOwner(host.hostID)
        self.init(owner: HostReference(hostID: host.hostID, generation: host.generation),
                  trust: trust, coordinator: host.accessCoordinator, source: host,
                  clock: SystemLANGatewayClock())
    }

    init(owner: HostReference, trust: any LANGatewayTrust,
         coordinator: HostAccessCoordinator, source: any LANHostSessionSource,
         clock: any LANGatewayClock = SystemLANGatewayClock(),
         continuity: LANHostContinuitySeam = .disabled) {
        self.owner = owner
        self.trust = trust
        self.coordinator = coordinator
        self.source = source
        self.clock = clock
        self.continuity = continuity
    }

    /// Accepts one already-verified transport. A peer rejected by trust, capacity or
    /// shutdown is closed before any application frame is read.
    public func accept(_ channel: any LANGatewayChannel) async {
        let admitTrust = trust.writeAdmission(for: channel.peer.deviceID)
        guard !stopped, coordinator.owner == owner, !trust.isAccessDisabled,
              (try? trust.isCurrentlyTrusted(channel.peer.deviceID)) == true,
              connections.count < RemoteProtocolLimits.maximumClients else {
            await channel.close()
            return
        }
        let peer: HostPeer
        do {
            peer = try HostPeer.authenticatedTLS(evidence: channel.peer, trust: trust,
                                                 admitTrust: admitTrust, coordinator: coordinator)
        }
        catch {
            await channel.close()
            return
        }
        guard let admission = peer.remoteAdmission else {
            await channel.close()
            return
        }
        startTrustObserverIfNeeded()
        peer.startLiveness(now: { [clock] in clock.now() })
        let id = UUID()
        let state = ConnectionState(id: id, peer: peer, channel: channel,
                                    coordinator: coordinator, admission: admission,
                                    continuity: continuity) { [weak self] in
            await self?.transportFailed(id)
        }
        connections[state.id] = state
        startHelloDeadline(state)
        state.reader = Task { await self.serve(state) }
    }

    /// Durable revocation closes every connection for that device immediately. The
    /// coordinator removes grants/synchronization; the owning PTYs stay alive.
    public func disconnect(deviceID: DeviceID) async {
        let retirements = connections.values.filter { $0.peer.deviceID == deviceID }.map(close)
        for retirement in retirements { await retirement.value }
    }

    public func stop() async {
        stopped = true
        trustTask?.cancel(); trustTask = nil
        let retirements = connections.values.map(close)
        for retirement in retirements { await retirement.value }
    }

    /// Subscribes to durable trust/access changes exactly once. The stream ending while
    /// the gateway is still serving is treated as loss of the authorization fence: the
    /// gateway stops admitting and closes every connection. A pending or failed
    /// revocation must never become silently unobservable.
    private func startTrustObserverIfNeeded() {
        guard trustTask == nil, !stopped else { return }
        // Subscribe before serving: a change published between hello admission and the
        // observer task starting would otherwise be missed by this connection's fence.
        let changes = trust.accessChanges()
        trustTask = Task { [weak self] in
            for await change in changes {
                guard let self else { return }
                await self.handle(trustChange: change)
            }
            await self?.trustObserverEnded()
        }
    }

    private func handle(trustChange change: RemoteAccessChange) {
        switch change {
        case .revokedInbound(let deviceID):
            // Exact-peer fence for every connection of that device, including an
            // authenticated peer that only sent hello and never registered an attachment.
            for state in connections.values where state.peer.deviceID == deviceID {
                close(state)
            }
        case .accessDisabled:
            for state in connections.values { close(state) }
        case .forgotOutbound:
            // Removing a saved outbound device changes A's view of B, not B's inbound grants.
            break
        }
    }

    private func trustObserverEnded() {
        guard !stopped else { return }
        stopped = true
        for state in connections.values { close(state) }
    }

    /// A post-TLS peer that never reaches a valid hello holds only a bounded application
    /// slot. The TLS listener's own pre-authentication counters remain separate.
    private func startHelloDeadline(_ state: ConnectionState) {
        state.helloTimer = Task { [weak self, clock] in
            let deadline = clock.now() + .seconds(Int64(RemoteProtocolLimits.heartbeatInterval))
            do { try await clock.sleep(until: deadline) } catch { return }
            guard let self else { return }
            await self.expireHello(state)
        }
    }

    private func expireHello(_ state: ConnectionState) {
        guard !state.helloSeen, !state.closed else { return }
        close(state)
    }

    private func serve(_ state: ConnectionState) async {
        do {
            try await run(state)
        } catch {
            await sendTerminalError(state, failure(for: error))
        }
        close(state)
    }

    private func run(_ state: ConnectionState) async throws {
        var decoder = RemoteWireDecoder(deferPresentationValidation: true)
        var helloSeen = false
        while !state.closed {
            guard let bytes = try await state.channel.read(maxBytes: RemoteWireCodec.maximumReadBytes) else {
                break
            }
            guard state.peer.admitsWork else { return }
            let messages = try decoder.append(bytes)
            for message in messages {
                guard state.peer.admitsWork else { return }
                let active = Set(state.attachments.keys)
                _ = try decoder.validatePresentation(message, activeAttachmentIDs: active)
                if !helloSeen {
                    try await acceptHello(state, message: message)
                    decoder.switchIdentity(connectionID: state.negotiatedConnectionID,
                                           generation: owner.generation)
                    helloSeen = true
                    continue
                }
                guard message.connectionID == state.negotiatedConnectionID,
                      message.generation == owner.generation,
                      message.sequence > state.lastSequence else {
                    throw LANGatewayError.invalidMessage
                }
                state.lastSequence = message.sequence
                try await dispatch(state, message: message)
            }
        }
        try decoder.finish()
    }

    private func acceptHello(_ state: ConnectionState, message: RemoteMessage) async throws {
        guard case .hello(let hello) = message.payload,
              hello.minimumVersion <= RemoteProtocolLimits.version,
              hello.maximumVersion >= RemoteProtocolLimits.version,
              hello.hostID == owner.hostID,
              hello.capabilities.contains(.view) else {
            throw LANGatewayError.unsupported
        }
        // Durable opt-in plus the in-memory exact-owner switch. A verified device with
        // sharing off gets no catalogue, attachment or control surface.
        // Subscribe atomically with registration so hello cannot miss retirement.
        let changes = try await coordinator.registerRemotePeer(state.peer)
        guard state.peer.admitsWork else { throw LANGatewayError.closed }
        startChangeListener(state, changes: changes)
        state.helloSeen = true
        state.helloTimer?.cancel()
        state.helloTimer = nil
        state.lastSequence = message.sequence
        let reply = try RemoteMessage(
            requestID: message.requestID,
            connectionID: state.negotiatedConnectionID,
            generation: owner.generation,
            sequence: 1,
            payload: .hello(RemoteHello(minimumVersion: RemoteProtocolLimits.version,
                                        maximumVersion: RemoteProtocolLimits.version,
                                        hostID: owner.hostID, build: .current,
                                        capabilities: [.view, .requestControl])))
        try await send(state, reply)
        guard state.peer.admitsWork else { close(state); throw LANGatewayError.closed }
        startHeartbeat(state)
    }

    private func startHeartbeat(_ state: ConnectionState) {
        // Pings advertise the peer's liveness deadline. Expiry is owned by a separate task
        // below, so a stalled ping write, backpressure or a slow clock waiter can never
        // postpone or extend the twenty-second deadline.
        state.heartbeatTask = Task { [weak self, clock] in
            while !Task.isCancelled {
                let deadline = clock.now() + .seconds(Int64(RemoteProtocolLimits.heartbeatInterval))
                do { try await clock.sleep(until: deadline) } catch { return }
                guard let self else { return }
                if await self.heartbeat(state) { return }
            }
        }
        startLivenessDeadline(state)
    }

    /// Returns true when the connection must stop. A ping envelope failure also closes this
    /// peer: an unsuccessful write is never retried or replayed.
    private func heartbeat(_ state: ConnectionState) async -> Bool {
        guard state.peer.admitsWork else {
            close(state)
            return true
        }
        let challenge = UUID()
        state.outstandingPing = challenge
        do {
            try await send(state, try RemoteMessage(
                requestID: UUID(), connectionID: state.negotiatedConnectionID,
                generation: owner.generation, sequence: 1,
                payload: .heartbeat(.ping(challenge))))
        } catch {
            close(state)
            return true
        }
        return false
    }

    /// Expiry is scheduled at exactly twenty seconds after the last valid response,
    /// independently of the five-second ping cadence. The sleep follows the exact instant
    /// recorded on pong admission; it is never derived from a ping envelope write.
    private func startLivenessDeadline(_ state: ConnectionState) {
        state.livenessTask?.cancel()
        guard let deadline = state.peer.livenessDeadline else { return }
        state.livenessTask = Task { [weak self, clock] in
            do { try await clock.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.expireLiveness(state, deadline: deadline)
        }
    }

    private func expireLiveness(_ state: ConnectionState,
                                deadline: ContinuousClock.Instant) {
        guard !state.closed, state.peer.livenessDeadline == deadline else { return }
        close(state)
    }

    private func startChangeListener(_ state: ConnectionState,
                                     changes: AsyncStream<HostAccessCoordinator.ControlChange>) {
        state.changeTask = Task { [weak self] in
            for await change in changes {
                guard let self else { return }
                if await self.handle(change, state: state) { return }
            }
            if !Task.isCancelled { await self?.transportFailed(state.id) }
        }
    }

    /// Returns true when this change closes the connection.
    private func handle(_ change: HostAccessCoordinator.ControlChange,
                        state: ConnectionState) async -> Bool {
        guard change.connectionID == state.peer.connectionID, !state.closed else { return false }
        if change.connectionClosed {
            close(state)
            return true
        }
        guard state.peer.admitsWork else { return false }
        if let grant = change.grant {
            // The grant must answer the exact peer ask the coordinator captured. A missing
            // envelope is a broken invariant, not consent to reuse another request or a
            // grant epoch; close so the grant is revoked and the client reconnects read-only.
            guard let requestEnvelopeID = change.requestEnvelopeID else {
                close(state)
                return true
            }
            do {
                try await send(state, try RemoteMessage(
                    requestID: requestEnvelopeID, connectionID: state.negotiatedConnectionID,
                    generation: owner.generation, sequence: 1,
                    payload: .ack(.controlGranted(grant))), attachmentID: grant.attachmentID)
            } catch {
                close(state)
                return true
            }
            return false
        }
        guard !change.controlling else { return false }
        if let failure = change.failure {
            // An approval outcome is not loss of the connection or of another grant. It must
            // answer the exact peer ask the coordinator captured. A missing envelope is a
            // broken invariant; close so no fabricated or borrowed correlation is accepted.
            guard let requestEnvelopeID = change.requestEnvelopeID else {
                close(state)
                return true
            }
            do {
                try await send(state, try RemoteMessage(
                    requestID: requestEnvelopeID, connectionID: state.negotiatedConnectionID,
                    generation: owner.generation, sequence: 1, payload: .error(failure)))
                return false
            } catch {
                close(state)
                return true
            }
        }
        // The coordinator marks only the loss actually caused by a peer release/detach.
        if change.voluntaryLoss { return false }
        // Local reclaim, revocation, sharing disable or generation change. Keep the
        // connection fail-closed: the client must reconnect read-only and request again.
        await sendTerminalError(state, .accessDenied)
        close(state)
        return true
    }

    /// Exact current authority for one connection: this owner generation has not been
    /// invalidated, local sharing is still explicitly on, the transport has not lost
    /// admission, and the durable trust record still admits this device. Called before a
    /// view operation is dispatched and again after every source/transport suspension, so
    /// a revocation, sharing disable or generation end that lands mid-read can never be
    /// followed by catalogue, preview or presentation data.
    private func revalidate(_ state: ConnectionState) async throws {
        guard !stopped, !state.closed, coordinator.owner == owner,
              state.peer.admitsWork else {
            throw LANGatewayError.closed
        }
        try await coordinator.validateRemoteView(state.peer)
    }

    private func dispatch(_ state: ConnectionState, message: RemoteMessage) async throws {
        // Snapshot continuity is dormant: this gateway never advertises or negotiates
        // `snapshotContinuity`, so an applied-snapshot binding on request-control or input
        // names a scope this connection never established. Reject it at the gateway before
        // any operation dispatch, coordinator ask or input admission, instead of treating it
        // as the legacy unbound path. The unbound shapes keep their existing behavior.
        switch message.payload {
        case .requestControl(let request):
            guard request.appliedSnapshot == nil else { throw LANGatewayError.invalidMessage }
        case .input(let input):
            // Only the internal synthetic seam admits a binding, and only so the dormancy
            // fence can be exercised end to end; it is still validated against the exact
            // fence before admission. Production rejects it here, before any await.
            if state.continuity == .disabled, input.appliedSnapshot != nil {
                throw LANGatewayError.invalidMessage
            }
        case .appliedSnapshot:
            guard state.continuity == .synthetic else { throw LANGatewayError.invalidMessage }
        case .continuityTransition:
            // The Host is the sole producer of transition records. A client record is never
            // authority and never rewrites a lifetime.
            throw LANGatewayError.invalidMessage
        default:
            break
        }
        switch message.payload {
        case .catalogue(.subscribe):
            try await revalidate(state)
            let sessions = await source.sessions()
            try await revalidate(state)
            let records = try catalogueRecords(sessions)
            try await send(state, try RemoteMessage(
                requestID: message.requestID, connectionID: state.negotiatedConnectionID,
                generation: owner.generation, sequence: 1,
                payload: .catalogue(.update(records))))
        case .catalogue(.request(let cursor)):
            try await revalidate(state)
            let sessions = await source.sessions()
            try await revalidate(state)
            try await sendCataloguePage(state, requestID: message.requestID,
                                        sessions: sessions, cursor: cursor)
        case .history(.request(let cursor, let limit)):
            try await revalidate(state)
            let sessions = await source.sessions()
            try await revalidate(state)
            try await sendHistoryPage(state, requestID: message.requestID,
                                      sessions: sessions, cursor: cursor, limit: limit)
        case .preview(.request(let session, let lines)):
            try await preview(state, requestID: message.requestID, session: session, lines: lines)
        case .attach(.request(let session)):
            try await attach(state, requestID: message.requestID, session: session)
        case .detach(let reference):
            try await detach(state, requestID: message.requestID, reference: reference)
        case .requestControl(let request):
            try await requestControl(state, requestID: message.requestID, request: request)
        case .release(let grant):
            try await release(state, requestID: message.requestID, grant: grant)
        case .input(let value):
            try await submitInput(state, requestID: message.requestID, input: value)
        case .appliedSnapshot(let proof):
            try await appliedSnapshot(state, proof: proof)
        case .heartbeat(.pong(let challenge)):
            if state.outstandingPing == challenge {
                guard state.peer.refreshLiveness() else { close(state); return }
                state.outstandingPing = nil
                // Re-anchor the independent expiry at this exact response.
                startLivenessDeadline(state)
            }
        case .heartbeat(.ping(let challenge)):
            try await send(state, try RemoteMessage(
                requestID: message.requestID, connectionID: state.negotiatedConnectionID,
                generation: owner.generation, sequence: 1,
                payload: .heartbeat(.pong(challenge))))
        default:
            // Server-to-client tags, unknown shapes and omitted operations are never
            // dispatched as local work.
            throw LANGatewayError.invalidMessage
        }
    }

    private func catalogueRecords(_ sessions: [TerminalSession]) throws -> [RemoteSessionDescriptor] {
        var records: [RemoteSessionDescriptor] = []
        records.reserveCapacity(min(sessions.count, RemoteProtocolLimits.maximumHistoryRecords))
        for session in sessions.prefix(RemoteProtocolLimits.maximumHistoryRecords) {
            records.append(try descriptor(for: session))
        }
        return records
    }

    /// Display-only projection. A valid but oversized local label is clipped at a Character
    /// boundary with an ellipsis; the terminal ID and local metadata stay unchanged.
    private func descriptor(for session: TerminalSession) throws -> RemoteSessionDescriptor {
        let process: RemoteProcessState
        switch session.process {
        case .starting: process = .starting
        case .running: process = .running
        case .interrupted: process = .interrupted
        case .terminating: process = .terminating
        case .exited: process = .exited
        case .failedToStart: process = .failedToStart
        case .unavailable: process = .unavailable
        }
        let exitCode: Int32?
        if case .exited(let code) = session.process { exitCode = code } else { exitCode = nil }
        return try RemoteSessionDescriptor(
            reference: RemoteSessionReference(hostID: owner.hostID, terminalID: session.id),
            title: clipLabel(session.metadata?.customName ?? session.title),
            groupDisplay: nil,
            workingDirectoryDisplay: session.workingDirectory,
            activity: displayActivity(session.activity), process: process, exitCode: exitCode,
            createdAt: session.createdAt, lastActivityAt: session.lastActivityAt)
    }

    /// Approved catalogue projection: typed health signals only. The attention hint,
    /// provider/session IDs, evidence strings, outcomes and turn results stay on the
    /// Host. Extend this projection only with typed fields proven safe for remote viewing.
    private func displayActivity(_ activity: HarnessActivity?) -> HarnessActivity? {
        guard let activity else { return nil }
        return HarnessActivity(
            harness: activity.harness, capabilities: activity.capabilities,
            status: TerminalStatus(
                agent: activity.status.agent, monitoring: activity.status.monitoring,
                isStale: activity.status.isStale, since: activity.status.since),
            ended: activity.ended)
    }

    private func clipLabel(_ value: String) -> String {
        let limit = RemoteProtocolLimits.maximumLabelBytes
        guard value.utf8.count > limit else { return value }
        let ellipsis = "…"
        let budget = limit - ellipsis.utf8.count
        var result = ""
        result.reserveCapacity(budget)
        var used = 0
        for character in value {
            let size = String(character).utf8.count
            guard used + size <= budget else { break }
            result.append(character)
            used += size
        }
        return result + ellipsis
    }

    private func sendCataloguePage(_ state: ConnectionState, requestID: UUID,
                                   sessions: [TerminalSession], cursor: String) async throws {
        let records = try page(sessions: sessions, cursor: cursor)
        try await send(state, try RemoteMessage(
            requestID: requestID, connectionID: state.negotiatedConnectionID,
            generation: owner.generation, sequence: 1,
            payload: .catalogue(.page(revision: owner.generation, records: records.records,
                                      nextCursor: records.next))))
    }

    private func sendHistoryPage(_ state: ConnectionState, requestID: UUID,
                                 sessions: [TerminalSession],
                                 cursor: String?, limit: Int) async throws {
        let bounded = min(max(limit, 1), RemoteProtocolLimits.maximumHistoryRecords)
        let records = try page(sessions: sessions, cursor: cursor, limit: bounded)
        try await send(state, try RemoteMessage(
            requestID: requestID, connectionID: state.negotiatedConnectionID,
            generation: owner.generation, sequence: 1,
            payload: .history(.page(records: records.records, nextCursor: records.next))))
    }

    private func page(sessions: [TerminalSession], cursor: String?,
                      limit: Int = RemoteProtocolLimits.maximumHistoryRecords)
        throws -> (records: [RemoteSessionDescriptor], next: String?) {
        let offset = try parseCursor(cursor)
        guard offset <= sessions.count else { throw LANGatewayError.invalidMessage }
        let end = min(offset + limit, sessions.count)
        var records: [RemoteSessionDescriptor] = []
        for session in sessions[offset..<end] {
            records.append(try descriptor(for: session))
        }
        return (records, end < sessions.count ? String(end) : nil)
    }

    private func parseCursor(_ cursor: String?) throws -> Int {
        guard let cursor else { return 0 }
        guard !cursor.isEmpty, cursor.utf8.count <= 128, cursor.allSatisfy({ $0.isNumber }),
              let value = Int(cursor), value >= 0 else { throw LANGatewayError.invalidMessage }
        return value
    }

    private func preview(_ state: ConnectionState, requestID: UUID,
                         session: RemoteSessionReference, lines: Int) async throws {
        guard session.hostID == owner.hostID else { throw LANGatewayError.sessionUnavailable }
        // Catalogue membership is only a filter. The source must prove the same managed
        // attempt as attach before reading terminal content.
        try await revalidate(state)
        let sessions = await source.sessions()
        try await revalidate(state)
        guard sessions.contains(where: { $0.id == session.terminalID }) else {
            throw LANGatewayError.sessionUnavailable
        }
        let bounded = min(max(lines, 1), RemoteProtocolLimits.maximumPreviewLines)
        let text = try await source.previewRemote(session.terminalID, lines: bounded)
        try await revalidate(state)
        try await send(state, try RemoteMessage(
            requestID: requestID, connectionID: state.negotiatedConnectionID,
            generation: owner.generation, sequence: 1,
            payload: .preview(.lines(session: session, lines: text))))
    }

    private func attach(_ state: ConnectionState, requestID: UUID,
                        session: RemoteSessionReference) async throws {
        guard session.hostID == owner.hostID,
              state.attachments.count < RemoteProtocolLimits.maximumAttachmentsPerClient else {
            throw LANGatewayError.capacity
        }
        // Revalidate this exact owner generation, the local sharing switch and the durable
        // trust record before dispatch, after the source read and after the source attach,
        // so a sharing disable, revocation or generation change cannot be followed by a
        // catalogue, attachment or control surface.
        try await revalidate(state)
        let sessions = await source.sessions()
        try await revalidate(state)
        guard sessions.contains(where: { $0.id == session.terminalID }) else {
            throw LANGatewayError.sessionUnavailable
        }
        let observation = PassiveObservation()
        let sourceAttachment = try await source.attachRemote(session.terminalID) {
            [weak self, peer = state.peer, id = state.id] in
            guard observation.watching.exchange(false, ordering: .relaxed) else { return }
            // Fence final PTY and transport admission on the producer's queue. Retire
            // asynchronously: this queue must not join the gateway or its blocked writer.
            peer.closeAdmission()
            Task { await self?.transportFailed(id) }
        }
        do {
            try await revalidate(state)
            _ = try await coordinator.register(
                peer: state.peer, terminalID: session.terminalID,
                attachmentID: sourceAttachment.attachment.id,
                target: sourceAttachment.control)
            try await state.outbound.register(sourceAttachment.attachment.id)
            try await revalidate(state)
        } catch {
            await source.detachRemote(sourceAttachment.attachment.id)
            throw error
        }
        state.attachments[sourceAttachment.attachment.id] = AttachmentState(
            session: session, attachment: sourceAttachment.attachment, observation: observation)
        let pump = Task { await self.pump(state, attachmentID: sourceAttachment.attachment.id) }
        state.attachments[sourceAttachment.attachment.id]?.pump = pump
        state.pumpTasks[sourceAttachment.attachment.id] = pump
    }

    private func pump(_ state: ConnectionState, attachmentID: UUID) async {
        guard let attachment = state.attachments[attachmentID] else { return }
        for await update in attachment.attachment.updates {
            // Any authority loss closes admission in memory before its hook runs, so this
            // fence covers backpressure and suspension windows without a durable read per
            // presentation update.
            if Task.isCancelled || state.closed || !state.peer.admitsWork { return }
            do {
                try await handleUpdate(state, attachmentID: attachmentID, update: update)
            } catch {
                retireLostPresentation(state, attachmentID: attachmentID)
                return
            }
        }
        retireLostPresentation(state, attachmentID: attachmentID)
    }

    private func retireLostPresentation(_ state: ConnectionState, attachmentID: UUID) {
        guard !Task.isCancelled, state.attachments[attachmentID] != nil else { return }
        // A gap or unexpected EOF makes the view unusable. Close is the visible loss
        // signal; never wait for a diagnostic or drain queued frames. Reattach read-only.
        close(state)
    }

    /// Applies one passive event without ever pairing a grid with unrelated bytes.
    /// Continuity is exact: a reset replaces the whole screen but must still be the next
    /// producer event. A gap means an event was lost and the grid cannot be proven to pair
    /// with the bytes, so this attachment fails closed before any replacement data leaves
    /// the connection. Old framing must never be treated as proof to allow input during a
    /// reset.
    private func handleUpdate(_ state: ConnectionState, attachmentID: UUID,
                              update: PresentationUpdate) async throws {
        guard let attachment = state.attachments[attachmentID] else { return }
        switch update {
        case .passive(.reset(let sequence, let grid, let bytes)):
            // First event must be sequence 1 (passiveSequence starts at 0); any forward
            // jump is a lost event, not a permitted resync. Fail this attachment closed.
            guard sequence == attachment.passiveSequence + 1 else { throw LANGatewayError.invalidMessage }
            let snapshotID = UUID()
            let transition = try await recordContinuityReset(state, attachmentID: attachmentID,
                                                             session: attachment.session,
                                                             snapshotID: snapshotID,
                                                             position: sequence)
            try await snapshot(state, attachmentID: attachmentID,
                               session: attachment.session, bytes: bytes, grid: grid,
                               snapshotID: snapshotID, transition: transition)
            state.attachments[attachmentID]?.passiveSequence = sequence
            state.attachments[attachmentID]?.synchronized = true
        case .passive(.delta(let sequence, let bytes)):
            guard attachment.synchronized,
                  sequence == attachment.passiveSequence + 1 else {
                throw LANGatewayError.invalidMessage
            }
            // A delta cannot precede its lifetime's snapshot: recording it would name a
            // position no client could have paired with bytes. Fail the attachment closed
            // before sending rather than advancing a range on incomplete evidence.
            if let fence = attachment.continuity, !fence.lifetime.delivered {
                throw LANGatewayError.invalidMessage
            }
            // Declare the position in flight before it can be written. The client can hold
            // these bytes as soon as the transport write completes, which may beat this
            // pump's own continuation; without the marker such a proof would look like an
            // invented position and close an otherwise valid connection.
            if attachment.continuity != nil {
                state.attachments[attachmentID]?.inflightPosition = sequence
            }
            try await send(state, try RemoteMessage(
                requestID: UUID(), connectionID: state.negotiatedConnectionID,
                generation: owner.generation, sequence: 1,
                payload: .delta(RemotePresentationDelta(
                    session: attachment.session, attachmentID: attachmentID,
                    bytes: Data(bytes)))), attachmentID: attachmentID)
            // Deltas stay best-effort presentation, but the fence may only record a position
            // whose completed write a client could actually have observed. A queued delta is
            // not delivery, so this waits for the exact byte to drain before extending the
            // range a later proof may name.
            if attachment.continuity != nil {
                let drained = await state.outbound.waitForPresentationDrain(attachmentID)
                if drained {
                    guard var fence = state.attachments[attachmentID]?.continuity else {
                        throw LANGatewayError.invalidMessage
                    }
                    do { try fence.deliver(position: sequence) }
                    catch { throw LANGatewayError.invalidMessage }
                    state.attachments[attachmentID]?.continuity = fence
                }
                state.attachments[attachmentID]?.inflightPosition = nil
                // Anything still waiting for this position must resume only once delivery is
                // settled: settled success proves it, a stalled transport fails closed.
                resumeDeliveryWaiters(state, attachmentID: attachmentID)
            }
            state.attachments[attachmentID]?.passiveSequence = sequence
        case .bytes:
            // A passive attachment is typed. Untyped bytes cannot prove their grid was
            // captured with them, so fail this attachment closed rather than treating
            // them as a contiguous delta.
            throw LANGatewayError.invalidMessage
        default:
            // Passive streams carry only reset/delta events. Metadata delivered to local
            // attachments is not part of the LAN projection.
            break
        }
    }

    /// Records the producer lifetime boundary a reset implies. A production connection has no
    /// fence, so it emits no transition record and keeps the legacy reset behavior. Under the
    /// synthetic seam the first passive reset opens position 1 (already proven by the attach
    /// handshake) and every later reset cuts the current lifetime at its exact next position,
    /// fencing the exact current grant's terminal input lane so no predecessor effect inherits
    /// the successor snapshot.
    ///
    /// The cut and its generation advance happen synchronously in this actor turn, before the
    /// coordinator hop. The value returned by the coordinator must match: a lane that could
    /// not be cut for this exact attachment is not provable, so this fails closed instead of
    /// claiming the grant was preserved.
    private func recordContinuityReset(_ state: ConnectionState, attachmentID: UUID,
                                       session: RemoteSessionReference, snapshotID: UUID,
                                       position: UInt64) async throws -> SnapshotLifetimeTransition? {
        guard state.continuity == .synthetic else { return nil }
        guard let attachment = state.attachments[attachmentID] else { return nil }
        if var fence = attachment.continuity {
            let transition = try fence.cut(snapshotID: snapshotID, position: position)
            state.attachments[attachmentID]?.continuity = fence
            // Anything still waiting for the predecessor lifetime can never be delivered.
            resumeDeliveryWaiters(state, attachmentID: attachmentID, delivered: false)
            let generation = await coordinator.cutInputLane(peer: state.peer,
                                                            attachmentID: attachmentID)
            guard generation == fence.generation else { throw LANGatewayError.closed }
            return transition
        }
        guard position == 1 else { throw LANGatewayError.invalidMessage }
        state.attachments[attachmentID]?.continuity = RemoteSnapshotContinuityFence(
            session: session, attachmentID: attachmentID, snapshotID: snapshotID)
        return nil
    }

    /// Synthetic-seam only: records the client's proof that it applied an exact position of the
    /// current successor lifetime.
    ///
    /// A proof naming a retired lifetime, a foreign attachment or a position this Host never
    /// delivered fails closed and closes this connection; it never unfences another lifetime
    /// and never becomes an input or control acknowledgement. Snapshot application is also
    /// never proof that predecessor input acknowledgements were received: the coordinator's
    /// monotone sequence remains the only input seat evidence.
    private func appliedSnapshot(_ state: ConnectionState, proof: AppliedSnapshot) async throws {
        guard let attachment = state.attachments[proof.attachmentID],
              proof.session == attachment.session,
              proof.attachmentID == attachment.continuity?.attachmentID else {
            throw LANGatewayError.invalidMessage
        }
        guard await awaitContinuityDelivery(state, attachmentID: proof.attachmentID,
                                            applied: proof.applied) else {
            throw LANGatewayError.invalidMessage
        }
        guard var fence = state.attachments[proof.attachmentID]?.continuity else {
            throw LANGatewayError.invalidMessage
        }
        do { try fence.prove(proof.applied) }
        catch { throw LANGatewayError.invalidMessage }
        state.attachments[proof.attachmentID]?.continuity = fence
    }

    /// Waits until the exact position has completed transport delivery inside the current
    /// lifetime, or fails closed. A proof or input binding that names a frame which is only
    /// queued is never admitted; a retired lifetime, a position beyond what this Host enqueued
    /// or a failed transport returns false. Snapshot application is separate evidence from the
    /// coordinator's input sequence and is never transformed into an acknowledgement.
    private func awaitContinuityDelivery(_ state: ConnectionState, attachmentID: UUID,
                                         applied: PassiveStreamPosition) async -> Bool {
        guard let attachment = state.attachments[attachmentID],
              let fence = attachment.continuity else { return true }
        guard applied.attachmentID == attachmentID,
              applied.snapshotID == fence.lifetime.snapshotID,
              applied.position >= fence.lifetime.opening else { return true }
        if fence.lifetime.delivered && fence.lifetime.last >= applied.position { return true }
        // A proof may only wait for a position this attachment already produced or is
        // currently writing; anything beyond both is an invented position and must fail
        // closed rather than wait forever.
        let highestProduced = max(attachment.passiveSequence, fence.lifetime.opening)
        let inflight = attachment.inflightPosition ?? 0
        guard applied.position <= max(highestProduced, inflight) else { return false }
        // This closure runs synchronously inside the current actor turn, so the state cannot
        // change between the checks above and the registration. The re-read still answers
        // explicitly instead of assuming that, so a future suspension here cannot strand or
        // wrongly satisfy a waiter.
        return await withCheckedContinuation { continuation in
            guard let current = state.attachments[attachmentID]?.continuity,
                  current.lifetime.snapshotID == applied.snapshotID else {
                continuation.resume(returning: false)
                return
            }
            if current.lifetime.delivered, current.lifetime.last >= applied.position {
                continuation.resume(returning: true)
                return
            }
            state.attachments[attachmentID]?.deliveryWaiters.append(
                DeliveryWaiter(snapshotID: applied.snapshotID, position: applied.position,
                               continuation: continuation))
        }
    }

    /// Maps adapter failures to the small wire failure vocabulary. An incompatible hello is
    /// distinguishable from an authorization failure; transport errors remain access denied.
    private func failure(for error: any Error) -> RemoteConnectionFailure {
        if let failure = error as? RemoteConnectionFailure { return failure }
        if let value = error as? LANGatewayError, value == .unsupported { return .incompatible }
        return .accessDenied
    }

    private func snapshot(_ state: ConnectionState, attachmentID: UUID,
                          session: RemoteSessionReference,
                          bytes: [UInt8], grid: TerminalGrid,
                          snapshotID: UUID,
                          transition: SnapshotLifetimeTransition?) async throws {
        guard bytes.count <= RemoteProtocolLimits.maximumSnapshotBytes else {
            throw LANGatewayError.snapshotTooLarge
        }
        await state.gate.acquire()
        do {
            // The transition record names the exact retired and successor lifetimes and
            // precedes the new descriptor plus every chunk for this attachment. The control
            // lane cannot overtake an earlier frame that owns the same attachment, so a client
            // observes the cut before the successor snapshot and can never pair old bytes with
            // the new lifetime.
            if let transition {
                try await send(state, try RemoteMessage(
                    requestID: UUID(), connectionID: state.negotiatedConnectionID,
                    generation: owner.generation, sequence: 1,
                    payload: .continuityTransition(transition)), attachmentID: attachmentID)
            }
            try await send(state, try RemoteMessage(
                requestID: UUID(), connectionID: state.negotiatedConnectionID,
                generation: owner.generation, sequence: 1,
                payload: .attach(.attached(RemoteAttachment(
                    session: session, attachmentID: attachmentID, grid: grid,
                    snapshotID: snapshotID, baselineSequence: 1)))), attachmentID: attachmentID)
            let chunkSize = RemoteProtocolLimits.maximumSnapshotChunkBytes
            var offset = 0
            var index = 0
            repeat {
                let end = min(offset + chunkSize, bytes.count)
                let chunk = Data(bytes[offset..<end])
                let last = end == bytes.count
                try await send(state, try RemoteMessage(
                    requestID: UUID(), connectionID: state.negotiatedConnectionID,
                    generation: owner.generation, sequence: 1,
                    payload: .snapshot(RemoteSnapshotChunk(
                        session: session, attachmentID: attachmentID, snapshotID: snapshotID,
                        grid: grid, chunkIndex: index, totalBytes: bytes.count,
                        bytes: chunk, isLast: last))), attachmentID: attachmentID)
                offset = end
                index += 1
            } while offset < bytes.count
            try await send(state, try RemoteMessage(
                requestID: UUID(), connectionID: state.negotiatedConnectionID,
                generation: owner.generation, sequence: 1,
                payload: .ack(.synchronized(attachmentID: attachmentID, snapshotID: snapshotID))),
                attachmentID: attachmentID)
            // The snapshot is complete and the synchronization ACK is ordered after every
            // chunk for this attachment. Admit control requests from this point; the client
            // still cannot input without a separate current grant.
            state.attachments[attachmentID]?.synchronized = true
            // Keep the gate until the last chunk and synchronization ACK have left the
            // scheduler, so a second attachment's snapshot cannot collide with this one.
            // A fence records the position only after that completed delivery: a queued
            // frame or a declared transition is never proof of what the client received.
            if await state.outbound.waitForPresentationDrain(attachmentID),
               var fence = state.attachments[attachmentID]?.continuity,
               fence.markDelivered(snapshotID: snapshotID) {
                state.attachments[attachmentID]?.continuity = fence
            }
            resumeDeliveryWaiters(state, attachmentID: attachmentID)
        } catch {
            await state.gate.release()
            throw error
        }
        await state.gate.release()
    }

    /// Resumes proofs/inputs that named a position of the current lifetime after its snapshot
    /// drained, or answers false when this exact lifetime was retired or the transport failed.
    /// The verdict reads the fence's own `delivered` flag rather than trusting the caller's
    /// parameter, so a cut that retires the lifetime before the waiter resumes cannot be
    /// mistaken for delivery.
    private func resumeDeliveryWaiters(_ state: ConnectionState, attachmentID: UUID,
                                       delivered: Bool = true) {
        guard let attachment = state.attachments[attachmentID],
              !attachment.deliveryWaiters.isEmpty else { return }
        let waiters = attachment.deliveryWaiters
        state.attachments[attachmentID]?.deliveryWaiters.removeAll()
        for waiter in waiters {
            let sameLifetime = attachment.continuity?.lifetime.snapshotID == waiter.snapshotID
            let fenceDelivered = attachment.continuity?.lifetime.delivered ?? false
            let satisfied = delivered && fenceDelivered && sameLifetime
                && (attachment.continuity?.lifetime.last ?? 0) >= waiter.position
            waiter.continuation.resume(returning: satisfied)
        }
    }

    private func detach(_ state: ConnectionState, requestID: UUID,
                        reference: RemoteAttachmentReference) async throws {
        guard reference.session.hostID == owner.hostID,
              let attachment = state.attachments[reference.attachmentID],
              attachment.session == reference.session else {
            throw LANGatewayError.invalidMessage
        }
        await detach(state, attachmentID: reference.attachmentID)
        try await send(state, try RemoteMessage(
            requestID: requestID, connectionID: state.negotiatedConnectionID,
            generation: owner.generation, sequence: 1, payload: .ack(.accepted)))
    }

    private func detach(_ state: ConnectionState, attachmentID: UUID) async {
        guard let attachment = state.attachments[attachmentID] else { return }
        attachment.observation.watching.store(false, ordering: .relaxed)
        // No further presentation will be produced for this attachment, so a queued proof can
        // never be satisfied; answer it false before the state is dropped.
        resumeDeliveryWaiters(state, attachmentID: attachmentID, delivered: false)
        state.attachments.removeValue(forKey: attachmentID)
        attachment.pump?.cancel()
        state.pumpTasks.removeValue(forKey: attachmentID)?.cancel()
        await coordinator.detach(peer: state.peer, attachmentID: attachmentID,
                                 voluntary: true)
        // The coordinator's target detach is the canonical presentation owner in the
        // production source; this explicit source hook keeps cleanup symmetric for an
        // injected source and is idempotent for the persistent Host.
        await source.detachRemote(attachmentID)
        await state.outbound.remove(attachmentID)
    }

    private func requestControl(_ state: ConnectionState, requestID: UUID,
                                request: ControlRequest) async throws {
        guard request.session.hostID == owner.hostID,
              let attachment = state.attachments[request.attachmentID],
              attachment.session == request.session,
              attachment.synchronized else {
            throw LANGatewayError.invalidMessage
        }
        // Client-supplied device/connection/generation fields are descriptive only. The
        // coordinator mints the authoritative request from the authenticated peer and
        // records this exact ask envelope before publishing the pending approval.
        _ = try await coordinator.requestControl(peer: state.peer,
                                                 attachmentID: request.attachmentID,
                                                 requestEnvelopeID: requestID)
    }

    private func release(_ state: ConnectionState, requestID: UUID,
                         grant: ControlGrant) async throws {
        try await coordinator.release(peer: state.peer, grant: grant)
        try await send(state, try RemoteMessage(
            requestID: requestID, connectionID: state.negotiatedConnectionID,
            generation: owner.generation, sequence: 1, payload: .ack(.accepted)))
    }

    private func submitInput(_ state: ConnectionState, requestID: UUID,
                             input: RemoteInput) async throws {
        guard state.attachments[input.grant.attachmentID]?.synchronized == true else {
            throw LANGatewayError.invalidMessage
        }
        // Dormant fence: once a reset opened a successor lifetime, this attachment's input
        // lane stays closed until the client proves it applied that exact lifetime. The
        // control grant stays current; only input is fenced, and the proof can never stand in
        // for an input acknowledgement. A binding attached to input is that proof: it is
        // validated against the current fence before any coordinator sequence advance, and an
        // unbound input still needs an already-proven seat.
        var laneGeneration: UInt64?
        if let fence = state.attachments[input.grant.attachmentID]?.continuity {
            var updated = fence
            if let binding = input.appliedSnapshot {
                guard binding.session == fence.session,
                      binding.attachmentID == fence.attachmentID else {
                    throw LANGatewayError.invalidMessage
                }
                do { try updated.prove(binding.applied) }
                catch { throw LANGatewayError.invalidMessage }
            }
            guard updated.permitsInput else { throw LANGatewayError.invalidMessage }
            state.attachments[input.grant.attachmentID]?.continuity = updated
            // Capture the ticket synchronously before the coordinator hop so a cut that
            // advances it while this input is in flight fails closed here instead of being
            // admitted into the successor lane.
            laneGeneration = updated.generation
        }
        let accepted = try await coordinator.submit(
            peer: state.peer, grant: input.grant, sequence: input.inputSequence,
            event: input.event, laneGeneration: laneGeneration)
        try await send(state, try RemoteMessage(
            requestID: requestID, connectionID: state.negotiatedConnectionID,
            generation: owner.generation, sequence: 1,
            payload: .ack(.input(attachmentID: input.grant.attachmentID,
                                 epoch: input.grant.epoch,
                                 acceptedSequence: accepted))),
            attachmentID: input.grant.attachmentID)
    }

    private func send(_ state: ConnectionState, _ message: RemoteMessage,
                      attachmentID: UUID? = nil) async throws {
        try await state.outbound.enqueue(message, attachmentID: attachmentID)
    }

    private func sendTerminalError(_ state: ConnectionState, _ failure: RemoteConnectionFailure) async {
        guard !state.closed, state.peer.closeAdmission() else { return }
        // Best effort only. The independent deadline/close still owns teardown.
        try? await state.outbound.sendTerminalError(RemoteMessage(
            requestID: UUID(), connectionID: state.negotiatedConnectionID,
            generation: owner.generation, sequence: 1, payload: .error(failure)))
    }

    private func transportFailed(_ id: UUID) {
        if let state = connections[id] { close(state) }
    }

    @discardableResult
    private func close(_ state: ConnectionState) -> Task<Void, Never> {
        if let retirement = state.retirement { return retirement }
        let peer = state.peer
        peer.closeAdmission()
        state.closed = true
        state.outstandingPing = nil
        state.changeTask?.cancel(); state.changeTask = nil
        state.heartbeatTask?.cancel(); state.heartbeatTask = nil
        state.livenessTask?.cancel(); state.livenessTask = nil
        state.helloTimer?.cancel(); state.helloTimer = nil
        for task in state.pumpTasks.values { task.cancel() }
        state.pumpTasks.removeAll()
        let attachments = Array(state.attachments.keys)
        for attachment in state.attachments.values {
            attachment.observation.watching.store(false, ordering: .relaxed)
        }
        // No further presentation will be produced once the connection closes, so a queued
        // proof can never be satisfied; answer it false before the state is dropped to avoid
        // stranding the waiter or letting the reader hang on it.
        for id in attachments {
            resumeDeliveryWaiters(state, attachmentID: id, delivered: false)
        }
        state.attachments.removeAll()

        let id = state.id, outbound = state.outbound, channel = state.channel
        let reader = state.reader
        state.reader = nil
        // Socket close does not wait for the terminal queue. Lifecycle callers can still
        // join both paths; do not remove this retirement until they are both complete.
        let retirement = Task { [weak self, coordinator, source] in
            async let transport: Void = Self.closeTransport(outbound, channel)
            await coordinator.disconnect(peer: peer)
            for id in attachments { await source.detachRemote(id) }
            await transport
            await reader?.value
            await self?.finishRetirement(id)
        }
        state.retirement = retirement
        return retirement
    }

    private static func closeTransport(_ outbound: LANOutbound, _ channel: any LANGatewayChannel) async {
        await outbound.close()
        await channel.close()
    }

    private func finishRetirement(_ id: UUID) { connections.removeValue(forKey: id) }
}
#endif
