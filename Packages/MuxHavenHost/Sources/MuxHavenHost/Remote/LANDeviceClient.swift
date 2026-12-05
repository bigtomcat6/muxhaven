import Foundation
import Synchronization
import MuxHavenCore

#if os(macOS)
import Network
#endif

/// Verifier-produced peer evidence for one already-negotiated LAN channel.
///
/// This is deliberately a value copy of the TLS evidence rather than a Security/Network type:
/// the connection state machine, its bounds and its tests stay platform-independent. Production
/// adapters fill it from `TLSPeerEvidence` after the handshake has completed.
public struct LANDevicePeerEvidence: Equatable, Sendable {
    public let deviceID: DeviceID
    public let tlsVersion: UInt16
    public let earlyDataAccepted: Bool

    public init(deviceID: DeviceID, tlsVersion: UInt16, earlyDataAccepted: Bool) {
        self.deviceID = deviceID
        self.tlsVersion = tlsVersion
        self.earlyDataAccepted = earlyDataAccepted
    }

    /// TLS 1.3 is `0x0304`. Early data is rejected because 0-RTT replay could reorder pairing or
    /// session bytes before the pinned identity is proven for this connection.
    public var isPinnedTLS13: Bool { tlsVersion >= 0x0304 && !earlyDataAccepted }
}

/// The narrow transport consumed by `LANDeviceClient`.
///
/// One instance denotes exactly one connection lifetime: it is never reused after a read error,
/// EOF, timeout or explicit close. There is no reconnect, address fallback or plaintext mode in
/// this boundary; a caller that needs a new attempt must dial again.
public protocol LANDeviceChannel: Sendable {
    var peer: LANDevicePeerEvidence { get }
    func read(maxBytes: Int) async throws -> Data?
    func write(_ bytes: Data) async throws
    func close() async
}

/// Injected dialer so the client can be exercised against an in-memory peer without Keychain,
/// Network or a real listener. Production supplies `TLSLANDeviceDialer`.
public protocol LANDeviceDialer: Sendable {
    func connect(endpoint: LANEndpoint, expectedPeer: DeviceID) async throws -> any LANDeviceChannel
}

/// The outbound saved-trust record. `RemoteAccessStore` is the production implementation.
public protocol LANDeviceTrust: Sendable {
    func savedDevices() throws -> [SavedDevice]
    /// Promotes a pending pairing after the pinned peer proves possession of its key on the
    /// regular endpoint. It never creates a new trust record and never grants reverse access.
    func confirmPeer(_ id: DeviceID, hostID: UUID) throws
}

/// One-shot pairing operation. The saved record stays pending until both sides confirm.
public protocol LANDevicePairing: Sendable {
    func pair(invitation: PairingInvitation, label: String, localScope: String?) async throws
}

/// Monotonic time and sleeping, injected so timeout/heartbeat tests are deterministic and so no
/// peer wall clock is ever consulted.
public protocol LANDeviceClock: Sendable {
    func now() -> ContinuousClock.Instant
    func sleep(until deadline: ContinuousClock.Instant) async throws
}

public struct SystemLANDeviceClock: LANDeviceClock {
    public init() {}
    public func now() -> ContinuousClock.Instant { .now }
    public func sleep(until deadline: ContinuousClock.Instant) async throws {
        try await Task.sleep(until: deadline, clock: .continuous)
    }
}

/// Separate connection, synchronization and control state. The UI must not derive one from
/// silence or from the other two: a synchronized view can be read-only, and a grant can exist
/// only while its attachment is synchronized.
public struct RemoteClientState: Equatable, Sendable {
    public enum Connection: Equatable, Sendable {
        case disconnected
        case connecting
        case connected
        case failed(RemoteConnectionFailure)
    }

    public enum Synchronization: Equatable, Sendable {
        case synchronizing
        case synchronized
    }

    public enum Control: Equatable, Sendable {
        case readOnly
        case waiting(ControlRequest)
        case controlling(ControlGrant)
        case failed(RemoteConnectionFailure)

        public var grant: ControlGrant? {
            if case .controlling(let grant) = self { return grant }
            return nil
        }
    }

    public var connection: Connection = .disconnected
    /// Keyed by attachment ID, never by terminal ID: the same terminal can be reattached with a
    /// fresh attachment lifetime and must not inherit the old synchronization state.
    public var synchronization: [UUID: Synchronization] = [:]
    public var control: [UUID: Control] = [:]

    public init() {}
}

/// One saved Host connection.
///
/// Security invariants enforced here (the Host enforces them again on its side):
/// - Every attempt is a fresh TLS connection to the saved endpoint with the saved SPKI pin.
/// - The Host's hello must match the saved Host namespace; a key or namespace change fails
///   closed and is never treated as a route change.
/// - Every inbound frame must belong to the negotiated `(connectionID, generation)` and the
///   next contiguous envelope sequence. A gap, duplicate or unknown shape closes the connection.
/// - A full snapshot is validated and assembled before any byte is delivered. Partial or
///   mismatched snapshots are discarded and reported, never applied.
/// - Input is admitted synchronously into `RemoteInputPipeline`, before any `await`, so a slow
///   writer cannot let a UI burst grow without bound. Queued input is discarded on epoch,
///   generation or connection change; it is never replayed after an uncertain write.
/// - Reconnection starts read-only with a new connection/generation and no restored attachments,
///   control grants, approvals or input.
public actor LANDeviceClient {
    public nonisolated let catalogue: AsyncStream<[RemoteSessionDescriptor]>
    public nonisolated let state: AsyncStream<RemoteClientState>

    private let catalogueSink: AsyncStream<[RemoteSessionDescriptor]>.Continuation
    private let stateSink: AsyncStream<RemoteClientState>.Continuation

    public private(set) var currentCatalogue: [RemoteSessionDescriptor] = []
    public private(set) var currentState = RemoteClientState()

    private let dialer: any LANDeviceDialer
    private let trust: any LANDeviceTrust
    private let pairing: (any LANDevicePairing)?
    private let localDeviceID: DeviceID
    private let label: String
    private let localScope: String?
    private let clock: any LANDeviceClock

    /// Every async callback captures the attempt it belongs to. A stale callback may finish its
    /// own awaited work but can never mutate a replacement connection.
    private var attempt = UUID()
    private var lastFailure: (attempt: UUID, failure: RemoteConnectionFailure)?
    private var connecting: Task<any LANDeviceChannel, any Error>?
    private var channel: (any LANDeviceChannel)?
    private var hello: RemoteHello?
    private var connectionID: UUID?
    private var generation: UUID?
    private var received: UInt64 = 0
    private var sent: UInt64 = 0
    /// Retained until the verified hello is dispatched so a late, superseded attempt can never
    /// mutate the current connection's decoder or publish a stale continuation.
    private var helloRequestID: UUID?
    private var decoder = RemoteWireDecoder(deferPresentationValidation: true)

    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    /// Exactly-once handshake completion. It is armed synchronously before any handshake IO, so
    /// the verified hello dispatched by the reader always finds a waiter; `acceptHello` finishes
    /// it successfully and `fail` finishes it with the terminal error. A one-shot stream makes
    /// double resolution a no-op instead of a crash or a lost wakeup.
    private var helloOutcome: AsyncThrowingStream<UUID, any Error>.Continuation?

    private var lastValidResponse = ContinuousClock.now
    private var challenges: [UUID: ContinuousClock.Instant] = [:]

    private var wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private struct Outbound: Sendable {
        let payload: RemoteMessage.Payload
        let requestID: UUID
    }
    private var outbound: [Outbound] = []
    private var requests: [UUID: CheckedContinuation<RemoteMessage.Payload, any Error>] = [:]

    private var pendingAttach: [UUID: TerminalSessionID] = [:]
    private struct PendingControl: Sendable {
        let attachmentID: UUID
        let request: ControlRequest
        /// The synchronization lifetime (snapshotID) this request was issued in. A grant issued
        /// for an older snapshot is obsolete and must not activate input.
        let snapshotID: UUID
    }
    private var controls: [UUID: PendingControl] = [:]
    private var detachRequests: [UUID: UUID] = [:]
    /// Release acknowledgements are advisory, but their envelope request IDs must still be
    /// recognized so an unrelated `.ack(.accepted)` cannot be mistaken for a detach receipt.
    /// The stored grant lets a correlated `.accepted` clear only the matching attachment/epoch
    /// `releasing` slot, so a fresh request can be made on the same attachment afterwards.
    private var releaseRequests: [UUID: ControlGrant] = [:]

    /// One queued presentation delivery. Snapshots were validated in full before admission and
    /// occupy a separate budget from deltas, but both keep wire order through this single queue.
    private struct Delivery: Sendable {
        let update: PresentationUpdate
        let isSnapshot: Bool
    }

    private struct Attachment {
        var descriptor: RemoteAttachment
        var synchronized = false
        var grant: ControlGrant?
        var releasing: ControlGrant?
        var updates: [Delivery] = []
        var queuedBytes = 0
        var snapshotBytes = 0
        var waiting: CheckedContinuation<PresentationUpdate?, Never>?
    }
    private var attachments: [UUID: Attachment] = [:]

    /// A detached lifetime retains only immutable correlation (session/attachment IDs and the
    /// grant being released). It never retains presentation or input payloads. Active, pending
    /// and draining attachments share the same two-slot budget.
    private struct DrainingAttachment: Sendable {
        let descriptor: RemoteAttachment
        var grant: ControlGrant?
    }
    private var draining: [UUID: DrainingAttachment] = [:]

    /// The only snapshot buffer for this connection. The protocol allows one in-progress
    /// snapshot; assembly bytes are released on completion, loss or detach.
    private var snapshot: (attachment: UUID, id: UUID, grid: TerminalGrid, total: Int, bytes: Data)?
    /// Decoded snapshot bytes already admitted into attachment delivery slots. Kept connection
    /// wide so two attachments cannot each hold a full-size undelivered snapshot and double the
    /// 64 MiB aggregate queued snapshot bound.
    private var pendingSnapshotBytes = 0

    private struct Ingress: Sendable {
        let grant: ControlGrant
        let pipeline: RemoteInputPipeline
    }
    /// The mutex is the synchronous UI admission boundary. A grant is resolved at enqueue time,
    /// never later in a Task, so a stale UI event cannot acquire a new epoch.
    private nonisolated let ingress = Mutex<[UUID: Ingress]>([:])

    private struct CatalogueRequest {
        /// The revision the request was issued against. Nil means a whole-catalogue subscribe.
        let revision: UUID?
    }
    private var catalogueRequests: [UUID: CatalogueRequest] = [:]
    private var catalogueResponseID: UUID?
    private var catalogueRevision: UUID?
    private var catalogueAssembly: [RemoteSessionDescriptor] = []
    private var catalogueAssemblyBytes = 0

    public init(
        dialer: any LANDeviceDialer,
        trust: any LANDeviceTrust,
        pairing: (any LANDevicePairing)? = nil,
        localDeviceID: DeviceID,
        label: String = "MuxHaven",
        localScope: String? = nil,
        clock: any LANDeviceClock = SystemLANDeviceClock()
    ) {
        self.dialer = dialer
        self.trust = trust
        self.pairing = pairing
        self.localDeviceID = localDeviceID
        self.label = label
        self.localScope = localScope
        self.clock = clock

        let catalogue = AsyncStream<[RemoteSessionDescriptor]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.catalogue = catalogue.stream
        catalogueSink = catalogue.continuation
        let state = AsyncStream<RemoteClientState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.state = state.stream
        stateSink = state.continuation
        state.continuation.yield(RemoteClientState())
    }

    deinit {
        reader?.cancel()
        writer?.cancel()
        timer?.cancel()
        connecting?.cancel()
        wake.continuation.finish()
        catalogueSink.finish()
        stateSink.finish()
    }

    // MARK: - Pairing and connection lifecycle

    /// Imports a trusted invitation through the injected pairing coordinator. No session access
    /// exists on the temporary pairing endpoint and no regular connection is opened here.
    public func pair(_ invitation: PairingInvitation) async throws {
        guard let pairing else { throw RemoteConnectionFailure.localUnavailable }
        try await pairing.pair(invitation: invitation, label: label, localScope: localScope)
    }

    /// One bounded attempt to the saved device's current endpoint.
    ///
    /// The attempt is bound to `saved.confirmedHostID` because the current gateway requires
    /// the connecting client to address the exact owning Host in its hello
    /// (`hello.hostID == owner.hostID`). A pending record (lost pairing acknowledgement) has
    /// no confirmed Host namespace yet and therefore fails closed here: the regular endpoint
    /// proves possession of the pinned key, but not which Host namespace owns it, so the
    /// client will not invent a Host ID or fall back to another authority.
    public func connect(deviceID: DeviceID) async throws {
        guard currentState.connection != .connecting, channel == nil else {
            throw RemoteConnectionFailure.localUnavailable
        }
        guard let saved = try trust.savedDevices().first(where: { $0.deviceID == deviceID }) else {
            throw RemoteConnectionFailure.accessDenied
        }
        guard let targetHostID = saved.confirmedHostID else {
            // Preserve the pending pairing; refuse to guess the Host namespace.
            throw RemoteConnectionFailure.accessDenied
        }
        let endpoint = try saved.endpoint.connectingEndpoint(localScope: localScope)

        let token = UUID()
        attempt = token
        currentState = RemoteClientState()
        currentState.connection = .connecting
        publish()
        decoder = RemoteWireDecoder(deferPresentationValidation: true)
        received = 0
        sent = 0
        wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        let dial = Task { [dialer = self.dialer, endpoint, deviceID] in
            try await dialer.connect(endpoint: endpoint, expectedPeer: deviceID)
        }
        connecting = dial
        timer = Task { [weak self, clock = self.clock] in
            do { try await clock.sleep(until: clock.now().advanced(by: .seconds(10))) }
            catch { return }
            await self?.fail(.timeout, token: token)
        }

        do {
            let transport = try await withTaskCancellationHandler {
                try await dial.value
            } onCancel: {
                dial.cancel()
            }
            guard !Task.isCancelled, attempt == token, currentState.connection == .connecting else {
                await transport.close()
                throw RemoteConnectionFailure.cancelled
            }
            guard transport.peer.deviceID == saved.deviceID else {
                await transport.close()
                throw RemoteConnectionFailure.identityChanged
            }
            guard transport.peer.isPinnedTLS13 else {
                await transport.close()
                throw RemoteConnectionFailure.incompatible
            }
            connecting = nil
            channel = transport

            // The gateway's decoder pins the first frame it sees. We therefore send hello first;
            // the Host replies with its negotiated connection/generation, which then binds every
            // subsequent frame in both directions. The handshake completion is armed before the
            // reader starts so the reply cannot outrun it and be lost.
            let (helloReply, helloSignal) = AsyncThrowingStream<UUID, any Error>.makeStream(
                bufferingPolicy: .bufferingNewest(1))
            helloOutcome = helloSignal
            reader = Task { [weak self] in
                await self?.readLoop(transport: transport, token: token, saved: saved)
            }
            try await sendHello(transport: transport, token: token, hostID: targetHostID)
            var reply = helloReply.makeAsyncIterator()
            // A cancelled iterator can return nil without throwing. Only acceptHello may
            // publish a success token, and it must still belong to the current attempt.
            guard try await reply.next() == token, attempt == token, !Task.isCancelled else {
                throw RemoteConnectionFailure.cancelled
            }
            writer = Task { [weak self] in
                await self?.writeLoop(transport: transport, token: token)
            }
        } catch {
            let mapped = Self.mapFailure(error)
            if attempt == token {
                await fail(mapped, token: token)
            } else if let recorded = lastFailure, recorded.attempt == token {
                throw recorded.failure
            }
            throw mapped
        }
    }

    /// Closes this connection and fails every pending request. Nothing is retried and no state is
    /// retained for a later attempt: reconnect is a new, read-only connection.
    public func disconnect() async {
        await fail(nil, token: attempt)
    }

    private func sendHello(transport: any LANDeviceChannel, token: UUID, hostID: UUID) async throws {
        guard attempt == token, channel != nil else { throw RemoteConnectionFailure.cancelled }
        let requestID = UUID()
        // Record the hello request ID before any IO so a superseded attempt can never reuse or
        // collide with the current connection's handshake correlation.
        helloRequestID = requestID
        let message = try RemoteMessage(
            requestID: requestID,
            connectionID: UUID(),
            generation: UUID(),
            sequence: 1,
            payload: .hello(RemoteHello(
                minimumVersion: RemoteProtocolLimits.version,
                maximumVersion: RemoteProtocolLimits.version,
                hostID: hostID,
                build: .current,
                capabilities: [.view, .requestControl])))
        try await transport.write(try RemoteWireCodec.encode(message))
        guard attempt == token else { throw RemoteConnectionFailure.cancelled }
        sent = 1
    }

    private func readLoop(transport: any LANDeviceChannel, token: UUID, saved: SavedDevice) async {
        do {
            while true {
                let bytes = try await transport.read(maxBytes: RemoteWireCodec.maximumReadBytes)
                // Recheck after every suspension point. A superseded attempt must not touch the
                // decoder or any connection state of its replacement, including at EOF: its
                // `finish()` would otherwise cancel the new attempt's decoder mid-stream.
                guard token == attempt else { return }
                guard let bytes else { break }
                let messages = try decoder.append(bytes)
                guard token == attempt else { return }
                for message in messages {
                    try await receive(message, token: token, saved: saved)
                }
                guard token == attempt else { return }
            }
            try decoder.finish()
            await fail(.unreachable, token: token)
        } catch {
            // `fail` is attempt-guarded, so an error from a superseded attempt cannot tear down
            // the connection that replaced it.
            await fail(Self.mapFailure(error), token: token)
        }
    }

    private func receive(_ message: RemoteMessage, token: UUID, saved: SavedDevice) async throws {
        guard token == attempt else { return }
        guard received < UInt64.max, message.sequence == received + 1 else {
            throw RemoteWireError.connectionChanged
        }
        received = message.sequence

        // Deferred validation must run for every decoded frame in wire order, after the
        // preceding frame's dispatch updated the active attachment set.
        let active = Set(attachments.keys)
        guard try decoder.validatePresentation(message, activeAttachmentIDs: active) else { return }

        if hello == nil {
            try await acceptHello(message, token: token, saved: saved)
            return
        }
        guard message.connectionID == connectionID, message.generation == generation else {
            throw RemoteWireError.connectionChanged
        }
        try dispatch(message)
    }

    private func acceptHello(_ message: RemoteMessage, token: UUID, saved: SavedDevice) async throws {
        guard token == attempt, message.requestID == helloRequestID else {
            // A stale attempt's hello, or a greeting that does not answer this attempt's own
            // request ID, can never complete this connection.
            throw RemoteWireError.connectionChanged
        }
        guard case .hello(let greeting) = message.payload else {
            throw RemoteWireError.connectionChanged
        }
        guard let channel else { throw RemoteConnectionFailure.unreachable }
        // Re-check the actual transport evidence rather than trusting a dialer's claim.
        guard channel.peer.deviceID == saved.deviceID else {
            throw RemoteConnectionFailure.identityChanged
        }
        guard channel.peer.isPinnedTLS13 else {
            throw RemoteConnectionFailure.incompatible
        }
        guard greeting.minimumVersion <= RemoteProtocolLimits.version,
              greeting.maximumVersion >= RemoteProtocolLimits.version,
              greeting.capabilities.contains(.view) else {
            throw RemoteConnectionFailure.incompatible
        }
        guard greeting.hostID == saved.confirmedHostID else {
            // Same pinned key but a different Host namespace is an ownership change requiring
            // explicit review; it is never repaired by retrying or by another endpoint.
            throw RemoteConnectionFailure.identityChanged
        }
        do {
            try trust.confirmPeer(saved.deviceID, hostID: greeting.hostID)
        } catch {
            // A store failure is local. It cannot be converted into trust or into a successful
            // connection; the saved record remains whatever it was.
            throw RemoteConnectionFailure.localUnavailable
        }

        hello = greeting
        connectionID = message.connectionID
        generation = message.generation
        helloRequestID = nil
        decoder.switchIdentity(connectionID: message.connectionID, generation: message.generation)
        timer?.cancel()
        timer = nil
        lastValidResponse = clock.now()
        currentState.connection = .connected
        publish()
        // Exactly-once handshake completion. The waiter was installed before any IO so this
        // resume is always observed; finishing the stream here cannot race with a second
        // resolution because `helloOutcome` is cleared immediately afterwards.
        helloOutcome?.yield(token)
        helloOutcome?.finish()
        helloOutcome = nil
        let heartbeatToken = attempt
        timer = Task { [weak self, heartbeatToken] in await self?.heartbeatLoop(token: heartbeatToken) }
        try requestCatalogue(.subscribe)
    }

    // MARK: - Attachment lifetime

    /// Starts one read-only attachment and returns its presentation stream. The Host's attached
    /// descriptor becomes authoritative; no input is possible until a snapshot completes and a
    /// separate control grant is issued.
    public func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        guard attachments.count + pendingAttach.count + draining.count
                < RemoteProtocolLimits.maximumAttachmentsPerClient,
              !attachments.values.contains(where: { $0.descriptor.session.terminalID == id }),
              !pendingAttach.values.contains(id),
              let hello, channel != nil else {
            throw RemoteConnectionFailure.localUnavailable
        }
        let requestID = UUID()
        pendingAttach[requestID] = id
        defer { pendingAttach.removeValue(forKey: requestID) }
        let response = try await request(
            .attach(.request(session: RemoteSessionReference(hostID: hello.hostID, terminalID: id))),
            id: requestID)
        guard case .attach(.attached(let descriptor)) = response,
              attachments[descriptor.attachmentID] != nil else {
            throw RemoteConnectionFailure.localUnavailable
        }
        let attachmentID = descriptor.attachmentID
        let updates = AsyncStream<PresentationUpdate>(unfolding: { [weak self] in
            await self?.nextPresentation(attachmentID)
        })
        return TerminalAttachment(
            id: attachmentID,
            terminalID: id,
            updates: updates,
            controlling: false)
    }

    /// Ends one attachment locally first, then waits for the Host's correlated detach
    /// acknowledgement. The draining receipt keeps the two-slot budget charged until that exact
    /// reply, so a new attach cannot silently reuse an unconfirmed lifetime.
    public func detach(_ attachmentID: UUID) async {
        let token = attempt
        guard let attachment = removeAttachment(attachmentID) else { return }
        draining[attachmentID] = DrainingAttachment(
            descriptor: attachment.descriptor,
            grant: attachment.grant ?? attachment.releasing)
        let requestID = UUID()
        detachRequests[requestID] = attachmentID
        do {
            _ = try await request(
                .detach(RemoteAttachmentReference(
                    session: attachment.descriptor.session,
                    attachmentID: attachmentID)),
                id: requestID)
        } catch {
            await fail(.localUnavailable, token: token)
        }
    }

    @discardableResult
    private func removeAttachment(_ id: UUID) -> Attachment? {
        invalidateInput(id)
        decoder.removeAttachment(id)
        if snapshot?.attachment == id { snapshot = nil }
        let old = attachments.removeValue(forKey: id)
        pendingSnapshotBytes -= old?.snapshotBytes ?? 0
        old?.waiting?.resume(returning: nil)
        currentState.synchronization.removeValue(forKey: id)
        currentState.control.removeValue(forKey: id)
        // A pending control request for this lifetime can never be approved after detach.
        for request in controls.filter({ $0.value.attachmentID == id }).keys {
            controls.removeValue(forKey: request)
            requests.removeValue(forKey: request)?.resume(throwing: RemoteConnectionFailure.cancelled)
        }
        publish()
        return old
    }

    /// The Host starts a fresh full snapshot for an existing attachment when its canonical grid
    /// changes. Protocol revision 1 has no separate reset/proof record: the gateway announces the
    /// replacement with a fresh `.attach(.attached)` descriptor and a new snapshot ID, and the
    /// canonical snapshot is self-contained (the Host's encoder begins with a VT reset). This is
    /// therefore treated as a safe re-synchronization rather than a usable in-place delta: input
    /// is dropped, the local grant is released, and control stays read-only until a new snapshot
    /// completes. A future explicit reset message must not be treated as proof that would
    /// re-enable input; only a completed snapshot plus a fresh, exact grant can do that.
    private func beginResync(_ descriptor: RemoteAttachment) throws {
        guard var attachment = attachments[descriptor.attachmentID],
              attachment.descriptor.session == descriptor.session else {
            throw RemoteWireError.connectionChanged
        }
        if let grant = attachment.grant {
            try sendRelease(grant)
        }
        let wasControlling = attachment.grant != nil || attachment.releasing != nil
        invalidateInput(descriptor.attachmentID)
        attachment.grant = nil
        attachment.releasing = nil
        attachment.descriptor = descriptor
        attachment.synchronized = false
        // A pending control request was issued against the superseded snapshot lifetime. Retire
        // it here so a late grant cannot activate input for the old screen; a fresh request must
        // be made after the new snapshot completes.
        for request in controls.filter({ $0.value.attachmentID == descriptor.attachmentID }).keys {
            controls.removeValue(forKey: request)
        }
        // Queued deltas describe the superseded screen; the incoming full snapshot replaces
        // them. Dropping them here cannot drop a middle VT update of the new screen.
        attachment.updates.removeAll()
        pendingSnapshotBytes -= attachment.snapshotBytes
        attachment.queuedBytes = 0
        attachment.snapshotBytes = 0
        attachments[descriptor.attachmentID] = attachment
        currentState.control[descriptor.attachmentID] = .readOnly
        currentState.synchronization[descriptor.attachmentID] = .synchronizing
        if wasControlling {
            try present(.control(false), to: descriptor.attachmentID)
        }
        try present(.synchronization(false), to: descriptor.attachmentID)
        publish()
    }

    // MARK: - Control

    /// Queues one control request and returns the local request object immediately. The pending
    /// consent is owned by the Host's local owner; no wire field here grants authority.
    public func requestControl(attachmentID: UUID) async throws -> ControlRequest {
        guard let attachment = attachments[attachmentID], let connectionID, let generation,
              attachment.synchronized, attachment.grant == nil, attachment.releasing == nil,
              !controls.values.contains(where: { $0.attachmentID == attachmentID }) else {
            throw RemoteConnectionFailure.accessDenied
        }
        let request = ControlRequest(
            id: UUID(),
            deviceID: localDeviceID,
            connectionID: connectionID,
            generation: generation,
            session: attachment.descriptor.session,
            attachmentID: attachmentID)
        let requestID = UUID()
        controls[requestID] = PendingControl(
            attachmentID: attachmentID,
            request: request,
            snapshotID: attachment.descriptor.snapshotID)
        let previous = currentState.control[attachmentID]
        currentState.control[attachmentID] = .waiting(request)
        publish()
        do {
            try enqueue(.requestControl(request), id: requestID)
            return request
        } catch {
            // Admission is synchronous, so no grant can have arrived between setting the
            // waiting state and this throw. Restore the previous read-only/control state.
            currentState.control[attachmentID] = previous ?? .readOnly
            controls.removeValue(forKey: requestID)
            throw error
        }
    }

    /// Voluntarily releases the current grant. The attachment stays open and read-only; the Host
    /// acknowledgement is advisory for state, while admission failure is treated as fatal because
    /// the Host may still consider this peer the controller.
    public func releaseControl(attachmentID: UUID) async throws {
        guard let grant = attachments[attachmentID]?.grant else { return }
        let token = attempt
        invalidateInput(attachmentID)
        attachments[attachmentID]?.grant = nil
        attachments[attachmentID]?.releasing = grant
        currentState.control[attachmentID] = .readOnly
        do {
            try present(.control(false), to: attachmentID)
            publish()
            try sendRelease(grant)
        } catch {
            // Once input is disabled, a release that never reached the transport must not leave
            // the Host controlling.
            await fail(Self.mapFailure(error), token: token)
            throw error
        }
    }

    // MARK: - Input

    /// Synchronous, bounded UI ingress. It resolves the current epoch under the same lock that
    /// protects the pipeline, then returns after reservation, not after application delivery.
    public nonisolated func enqueue(
        _ event: RemoteInputEvent,
        attachmentID: UUID,
        expectedEpoch: UUID? = nil
    ) throws {
        do {
            try ingress.withLock { values in
                guard let entry = values[attachmentID],
                      expectedEpoch == nil || expectedEpoch == entry.grant.epoch else {
                    throw RemoteInputPipeline.Failure.invalidated
                }
                try entry.pipeline.enqueue(event, grant: entry.grant)
            }
        } catch {
            // Overflow has already synchronously invalidated its reservoir. An uncertain input
            // path must be closed rather than silently dropping bytes or claiming success.
            if error as? RemoteInputPipeline.Failure == .overflow {
                Task { await self.inputFailed(attachmentID) }
            }
            throw error
        }
    }

    public nonisolated func outstandingInputEvents(attachmentID: UUID) -> Int {
        ingress.withLock { $0[attachmentID]?.pipeline.outstandingEvents ?? 0 }
    }

    /// Synchronous barrier used by window close and attachment teardown. It cannot wait for an
    /// actor hop, so it runs before any detach task can suspend.
    public nonisolated func invalidateInput(_ attachmentID: UUID) {
        ingress.withLock { _ = $0.removeValue(forKey: attachmentID)?.pipeline.invalidate() }
    }

    public func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        guard let attachment = attachments.values.first(where: {
            $0.descriptor.session.terminalID == id
        }) else { throw RemoteConnectionFailure.accessDenied }
        try enqueue(.input(Data(bytes)), attachmentID: attachment.descriptor.attachmentID)
    }

    public func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        guard let attachment = attachments.values.first(where: {
            $0.descriptor.session.terminalID == id
        }) else { throw RemoteConnectionFailure.accessDenied }
        try enqueue(
            .resize(try TerminalGrid(columns: columns, rows: rows)),
            attachmentID: attachment.descriptor.attachmentID)
    }

    public func setFocus(_ attachmentID: UUID, focused: Bool) async {
        do {
            try enqueue(.focus(focused), attachmentID: attachmentID)
        } catch {
            currentState.control[attachmentID] = .failed(.accessDenied)
            publish()
        }
    }

    private func activateInput(_ id: UUID) {
        guard let attachment = attachments[id],
              attachment.synchronized,
              let grant = attachment.grant,
              channel != nil else { return }
        let wake = wake.continuation
        ingress.withLock { values in
            guard values[id] == nil else { return }
            values[id] = Ingress(
                grant: grant,
                pipeline: RemoteInputPipeline(onReady: { _ = wake.yield(()) }))
        }
    }

    private func inputFailed(_ id: UUID) async {
        guard attachments[id] != nil else { return }
        await fail(.localUnavailable, token: attempt)
    }

    // MARK: - Outbound writer

    private func enqueue(_ payload: RemoteMessage.Payload, id: UUID = UUID()) throws {
        guard channel != nil, connectionID != nil, outbound.count < 32 else {
            throw RemoteConnectionFailure.localUnavailable
        }
        outbound.append(Outbound(payload: payload, requestID: id))
        wake.continuation.yield(())
    }

    /// Sends a release and remembers its exact grant so the Host's advisory `.ack(.accepted)`
    /// is not mistaken for an unrelated detach receipt and can clear only that release. No
    /// presentation or input payload is retained.
    private func sendRelease(_ grant: ControlGrant) throws {
        let requestID = UUID()
        releaseRequests[requestID] = grant
        do {
            try enqueue(.release(grant), id: requestID)
        } catch {
            releaseRequests.removeValue(forKey: requestID)
            throw error
        }
    }

    private func request(
        _ payload: RemoteMessage.Payload,
        id: UUID
    ) async throws -> RemoteMessage.Payload {
        guard requests.count < 16 else { throw RemoteConnectionFailure.localUnavailable }
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try enqueue(payload, id: id)
                requests[id] = continuation
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func writeLoop(transport: any LANDeviceChannel, token: UUID) async {
        do {
            for await _ in wake.stream {
                guard token == attempt else { return }
                while let frame = try nextFrame(token: token) {
                    try await transport.write(frame)
                }
                if token != attempt { return }
            }
        } catch {
            await fail(Self.mapFailure(error), token: token)
        }
    }

    private func nextFrame(token: UUID) throws -> Data? {
        guard token == attempt, let connectionID, let generation, channel != nil else { return nil }
        let item: Outbound
        if !outbound.isEmpty {
            item = outbound.removeFirst()
        } else {
            let input = ingress.withLock { values -> RemoteInput? in
                for entry in values.values {
                    if let input = try? entry.pipeline.next() { return input }
                }
                return nil
            }
            guard let input else { return nil }
            item = Outbound(payload: .input(input), requestID: UUID())
        }
        guard sent < UInt64.max else { throw RemoteWireError.closed }
        sent += 1
        return try RemoteWireCodec.encode(try RemoteMessage(
            requestID: item.requestID,
            connectionID: connectionID,
            generation: generation,
            sequence: sent,
            payload: item.payload))
    }

    // MARK: - Heartbeat

    private func heartbeatLoop(token: UUID) async {
        var next = clock.now().advanced(by: .seconds(Int64(RemoteProtocolLimits.heartbeatInterval)))
        do {
            while token == attempt, channel != nil {
                let timeout = lastValidResponse.advanced(by: .seconds(Int64(RemoteProtocolLimits.heartbeatTimeout)))
                try await clock.sleep(until: min(next, timeout))
                guard token == attempt else { return }
                let instant = clock.now()
                if instant >= timeout { throw RemoteConnectionFailure.timeout }
                guard instant >= next else { continue }
                challenges = challenges.filter {
                    $0.value.duration(to: instant) <= .seconds(Int64(RemoteProtocolLimits.heartbeatTimeout))
                }
                guard challenges.count < 5 else { throw RemoteConnectionFailure.timeout }
                let nonce = UUID()
                challenges[nonce] = instant
                try enqueue(.heartbeat(.ping(nonce)))
                next = instant.advanced(by: .seconds(Int64(RemoteProtocolLimits.heartbeatInterval)))
            }
        } catch is CancellationError {
        } catch {
            await fail(Self.mapFailure(error), token: token)
        }
    }

    // MARK: - Inbound dispatch

    private func dispatch(_ message: RemoteMessage) throws {
        switch message.payload {
        case .attach(.attached(let descriptor)):
            try attached(descriptor, requestID: message.requestID)
        case .snapshot(let chunk):
            try acceptSnapshot(chunk)
        case .delta(let delta):
            guard let attachment = attachments[delta.attachmentID],
                  attachment.synchronized,
                  delta.session == attachment.descriptor.session else {
                throw RemoteWireError.invalidSnapshot
            }
            try present(.bytes(Array(delta.bytes)), to: delta.attachmentID)
        case .ack(.synchronized(let attachmentID, let snapshotID)):
            guard let attachment = attachments[attachmentID],
                  attachment.synchronized,
                  attachment.descriptor.snapshotID == snapshotID else {
                throw RemoteWireError.invalidSnapshot
            }
        case .ack(.controlGranted(let value)):
            try grant(value, requestID: message.requestID)
        case .ack(.input(let attachmentID, let epoch, let sequence)):
            try acknowledgeInput(attachmentID: attachmentID, epoch: epoch, sequence: sequence)
        case .ack(.accepted):
            if let released = releaseRequests.removeValue(forKey: message.requestID) {
                // Advisory release acknowledgement: clear only the exact attachment/epoch that
                // this receipt names. A newer grant or pending request is never touched, so a
                // fresh request can be made on the same attachment afterwards.
                acknowledgeRelease(released)
                return
            }
            guard let attachmentID = detachRequests.removeValue(forKey: message.requestID),
                  draining.removeValue(forKey: attachmentID) != nil else {
                throw RemoteWireError.connectionChanged
            }
            requests.removeValue(forKey: message.requestID)?.resume(returning: message.payload)
        case .release(let grant):
            try hostReleased(grant)
        case .catalogue(.update(let records)):
            try catalogueUpdate(records, requestID: message.requestID)
        case .catalogue(.page(let revision, let records, let cursor)):
            try cataloguePage(revision: revision, records: records, cursor: cursor,
                              requestID: message.requestID)
        case .heartbeat(.ping(let nonce)):
            try enqueue(.heartbeat(.pong(nonce)))
        case .heartbeat(.pong(let nonce)):
            guard let issued = challenges.removeValue(forKey: nonce),
                  issued.duration(to: clock.now()) <= .seconds(Int64(RemoteProtocolLimits.heartbeatTimeout)) else {
                throw RemoteWireError.connectionChanged
            }
            lastValidResponse = clock.now()
        case .error(let failure):
            try handleError(failure, requestID: message.requestID)
        default:
            // Server-to-client tags, unknown shapes and operations not in this protocol
            // revision are never mapped to local work.
            throw RemoteWireError.connectionChanged
        }
    }

    private func attached(_ descriptor: RemoteAttachment, requestID: UUID) throws {
        if let terminal = pendingAttach[requestID] {
            guard terminal == descriptor.session.terminalID else {
                throw RemoteWireError.connectionChanged
            }
            try beginAttachment(descriptor)
            requests.removeValue(forKey: requestID)?.resume(returning: .attach(.attached(descriptor)))
            return
        }
        // The gateway announces an attachment together with its first snapshot instead of
        // echoing the attach request ID. Bind that uncorrelated descriptor to the one pending
        // attach for the announced terminal; a descriptor for an unknown terminal still fails.
        if attachments[descriptor.attachmentID] == nil,
           let pending = pendingAttach.first(where: { $0.value == descriptor.session.terminalID }) {
            try beginAttachment(descriptor)
            pendingAttach.removeValue(forKey: pending.key)
            requests.removeValue(forKey: pending.key)?.resume(returning: .attach(.attached(descriptor)))
            return
        }
        // A new snapshot for an already attached terminal is the Host's full re-sync signal.
        guard let existing = attachments[descriptor.attachmentID],
              existing.descriptor.session == descriptor.session,
              existing.descriptor.snapshotID != descriptor.snapshotID else {
            throw RemoteWireError.connectionChanged
        }
        try beginResync(descriptor)
    }

    private func beginAttachment(_ descriptor: RemoteAttachment) throws {
        guard descriptor.session.hostID == hello?.hostID,
              attachments[descriptor.attachmentID] == nil,
              snapshot == nil,
              attachments.count + pendingAttach.count + draining.count
                <= RemoteProtocolLimits.maximumAttachmentsPerClient else {
            throw RemoteWireError.connectionChanged
        }
        attachments[descriptor.attachmentID] = Attachment(descriptor: descriptor)
        currentState.synchronization[descriptor.attachmentID] = .synchronizing
        currentState.control[descriptor.attachmentID] = .readOnly
        publish()
    }

    private func acceptSnapshot(_ chunk: RemoteSnapshotChunk) throws {
        guard let attachment = attachments[chunk.attachmentID],
              attachment.descriptor.session == chunk.session else {
            throw RemoteWireError.invalidSnapshot
        }
        guard !attachment.synchronized,
              chunk.snapshotID == attachment.descriptor.snapshotID,
              chunk.grid == attachment.descriptor.grid else {
            throw RemoteWireError.invalidSnapshot
        }
        if chunk.chunkIndex == 0 {
            guard snapshot == nil else { throw RemoteWireError.invalidSnapshot }
            snapshot = (chunk.attachmentID, chunk.snapshotID, chunk.grid, chunk.totalBytes, Data())
        }
        guard var current = snapshot,
              current.attachment == chunk.attachmentID,
              current.id == chunk.snapshotID,
              current.grid == chunk.grid,
              current.total == chunk.totalBytes,
              current.bytes.count + chunk.bytes.count <= RemoteProtocolLimits.maximumSnapshotBytes,
              current.bytes.count + chunk.bytes.count <= chunk.totalBytes else {
            throw RemoteWireError.invalidSnapshot
        }
        current.bytes.append(chunk.bytes)
        snapshot = current
        guard chunk.isLast else { return }
        guard current.bytes.count == chunk.totalBytes else {
            throw RemoteWireError.invalidSnapshot
        }
        snapshot = nil
        // The canonical Host snapshot begins with a full VT reset and all rows, so it is safe
        // to deliver as the new attachment's first bytes (and as replacement bytes on re-sync).
        // Snapshots occupy their own capped delivery budget, separate from delta queueing, so a
        // large-but-valid snapshot is never rejected or made to wait on the renderer because of
        // queued deltas.
        try present(.bytes(Array(current.bytes)), to: chunk.attachmentID, snapshot: true)
        try present(.synchronization(true), to: chunk.attachmentID)
        attachments[chunk.attachmentID]?.synchronized = true
        currentState.synchronization[chunk.attachmentID] = .synchronized
        activateInput(chunk.attachmentID)
        publish()
    }

    private func grant(_ grant: ControlGrant, requestID: UUID) throws {
        guard let connectionID, let generation,
              grant.deviceID == localDeviceID,
              grant.connectionID == connectionID,
              grant.generation == generation,
              let session = attachments[grant.attachmentID]?.descriptor.session
                ?? draining[grant.attachmentID]?.descriptor.session,
              grant.session == session else {
            throw RemoteWireError.connectionChanged
        }
        // A grant for a lifetime that is already draining is a late, unusable reply. Keep the
        // receipt read-only; do not restore control after the local detach barrier.
        if draining[grant.attachmentID] != nil {
            draining[grant.attachmentID]?.grant = grant
            return
        }
        // A newer request on the same attachment is not consent for an older grant. The Host
        // must echo the original request envelope ID, not the grant epoch or a Host-minted ID.
        guard let attachment = attachments[grant.attachmentID],
              attachment.synchronized,
              let pending = controls[requestID],
              pending.attachmentID == grant.attachmentID,
              pending.request.session == grant.session,
              pending.request.connectionID == grant.connectionID,
              pending.request.generation == grant.generation,
              pending.snapshotID == attachment.descriptor.snapshotID else {
            // An uncorrelated grant never consumes a newer pending request.
            try sendRelease(grant)
            return
        }
        controls.removeValue(forKey: requestID)
        invalidateInput(grant.attachmentID)
        attachments[grant.attachmentID]?.grant = grant
        attachments[grant.attachmentID]?.releasing = nil
        currentState.control[grant.attachmentID] = .controlling(grant)
        activateInput(grant.attachmentID)
        try present(.control(true), to: grant.attachmentID)
        publish()
    }

    /// One correlated, advisory release receipt. Only the exact grant named by the receipt is
    /// cleared from its attachment's `releasing` slot: a newer grant, a fresh pending request or
    /// another attachment's release is never touched.
    private func acknowledgeRelease(_ grant: ControlGrant) {
        guard let attachment = attachments[grant.attachmentID],
              attachment.releasing == grant else { return }
        attachments[grant.attachmentID]?.releasing = nil
    }

    private func hostReleased(_ grant: ControlGrant) throws {
        if let receipt = draining[grant.attachmentID] {
            guard receipt.grant == grant || receipt.grant == nil else {
                throw RemoteWireError.connectionChanged
            }
            draining[grant.attachmentID]?.grant = nil
            return
        }
        guard let attachment = attachments[grant.attachmentID],
              attachment.grant == grant || attachment.releasing == grant else {
            throw RemoteWireError.connectionChanged
        }
        invalidateInput(grant.attachmentID)
        attachments[grant.attachmentID]?.grant = nil
        attachments[grant.attachmentID]?.releasing = nil
        currentState.control[grant.attachmentID] = .readOnly
        if attachment.grant != nil {
            try present(.control(false), to: grant.attachmentID)
        }
        publish()
    }

    private func acknowledgeInput(attachmentID: UUID, epoch: UUID, sequence: UInt64) throws {
        guard let grant = attachments[attachmentID]?.grant, grant.epoch == epoch else {
            // A stale epoch or a released lifetime may still have an ordered ACK in flight.
            // It must never be applied to a newer epoch.
            return
        }
        do {
            try ingress.withLock { values in
                guard let entry = values[attachmentID], entry.grant == grant else {
                    throw RemoteInputPipeline.Failure.unknownResult
                }
                try entry.pipeline.acknowledge(sequence: sequence)
            }
        } catch {
            // An unknown accepted sequence means this input path can no longer be proven
            // ordered. Disable it and make control read-only; never replay or keep sending.
            invalidateInput(attachmentID)
            attachments[attachmentID]?.grant = nil
            currentState.control[attachmentID] = .failed(.accessDenied)
            publish()
            try sendRelease(grant)
        }
    }

    private func handleError(_ failure: RemoteConnectionFailure, requestID: UUID) throws {
        if let pending = catalogueRequests.removeValue(forKey: requestID) {
            if failure == .cancelled {
                // An expired current cursor is refreshed in place; a superseded reply leaves
                // newer catalogue work untouched.
                if pending.revision == catalogueRevision {
                    try enqueue(.catalogue(.subscribe))
                }
                return
            }
            throw failure
        }
        if let pending = controls.removeValue(forKey: requestID) {
            if attachments[pending.attachmentID] != nil {
                currentState.control[pending.attachmentID] = .failed(failure)
                publish()
            }
            return
        }
        if releaseRequests.removeValue(forKey: requestID) != nil {
            throw failure
        }
        if detachRequests.removeValue(forKey: requestID) != nil {
            throw failure
        }
        throw failure
    }

    // MARK: - Catalogue

    private func requestCatalogue(_ request: RemoteCatalogue) throws {
        guard catalogueRequests.count < 16 else {
            throw RemoteConnectionFailure.localUnavailable
        }
        let id = UUID()
        try enqueue(.catalogue(request), id: id)
        catalogueRequests[id] = CatalogueRequest(revision: catalogueRevision)
    }

    private func catalogueUpdate(_ records: [RemoteSessionDescriptor], requestID: UUID) throws {
        guard catalogueRequests.removeValue(forKey: requestID) != nil
                || requestID == catalogueResponseID else {
            throw RemoteWireError.connectionChanged
        }
        catalogueResponseID = requestID
        catalogueRevision = nil
        catalogueAssembly.removeAll()
        catalogueAssemblyBytes = 0
        try appendCatalogue(records)
        currentCatalogue = catalogueAssembly
        catalogueAssembly.removeAll()
        catalogueAssemblyBytes = 0
        catalogueSink.yield(currentCatalogue)
    }

    private func cataloguePage(
        revision: UUID,
        records: [RemoteSessionDescriptor],
        cursor: String?,
        requestID: UUID
    ) throws {
        let pending = catalogueRequests.removeValue(forKey: requestID)
        guard pending != nil || requestID == catalogueResponseID else {
            throw RemoteWireError.connectionChanged
        }
        // A trailing response for an already superseded cursor may arrive after a newer
        // first page. It cannot replace that newer assembly or publish an old revision.
        if let expected = pending?.revision, expected == revision, revision != catalogueRevision {
            return
        }
        guard revision != catalogueRevision || pending != nil else {
            throw RemoteWireError.connectionChanged
        }
        catalogueResponseID = requestID
        if revision != catalogueRevision {
            catalogueRevision = revision
            catalogueAssembly.removeAll()
            catalogueAssemblyBytes = 0
            currentCatalogue = []
        }
        try appendCatalogue(records)
        if let cursor {
            try requestCatalogue(.request(cursor: cursor))
        } else {
            currentCatalogue = catalogueAssembly
            catalogueAssembly.removeAll()
            catalogueAssemblyBytes = 0
            catalogueSink.yield(currentCatalogue)
        }
    }

    private func appendCatalogue(_ records: [RemoteSessionDescriptor]) throws {
        for record in records {
            guard record.reference.hostID == hello?.hostID else {
                throw RemoteWireError.connectionChanged
            }
            let count = try JSONEncoder().encode(record).count
            guard count <= RemoteProtocolLimits.maximumSnapshotBytes - catalogueAssemblyBytes else {
                throw RemoteWireError.excessiveCollection
            }
            catalogueAssemblyBytes += count
            catalogueAssembly.append(record)
        }
    }

    // MARK: - Presentation delivery

    private func present(_ update: PresentationUpdate, to id: UUID, snapshot: Bool = false) throws {
        guard var attachment = attachments[id] else { return }
        if let waiting = attachment.waiting {
            attachment.waiting = nil
            attachments[id] = attachment
            waiting.resume(returning: update)
            return
        }
        var nextQueuedBytes = attachment.queuedBytes
        var nextSnapshotBytes = attachment.snapshotBytes
        var nextPendingSnapshotBytes = pendingSnapshotBytes
        if case .bytes(let bytes) = update {
            if snapshot {
                // Snapshots are validated in full before delivery and may exceed the delta
                // budget many times over; they occupy their own capped slot so a slow renderer
                // never blocks a valid synchronized screen.
                guard bytes.count <= RemoteProtocolLimits.maximumSnapshotBytes - nextSnapshotBytes,
                      bytes.count <= RemoteProtocolLimits.maximumSnapshotBytes - nextPendingSnapshotBytes else {
                    throw RemoteWireError.excessiveCollection
                }
                nextSnapshotBytes += bytes.count
                nextPendingSnapshotBytes += bytes.count
            } else {
                guard bytes.count <= RemoteProtocolLimits.maximumPresentationQueueBytes - nextQueuedBytes else {
                    throw RemoteWireError.excessiveCollection
                }
                nextQueuedBytes += bytes.count
            }
        }
        // The connection-wide queued byte bound is one shared snapshot budget plus one delta
        // budget per attachment. Keep the entry cap even for updates that carry no bytes.
        guard attachment.updates.count < 256 else {
            throw RemoteWireError.excessiveCollection
        }
        attachment.queuedBytes = nextQueuedBytes
        attachment.snapshotBytes = nextSnapshotBytes
        pendingSnapshotBytes = nextPendingSnapshotBytes
        attachment.updates.append(Delivery(update: update, isSnapshot: snapshot))
        attachments[id] = attachment
    }

    private func nextPresentation(_ id: UUID) async -> PresentationUpdate? {
        guard var attachment = attachments[id] else { return nil }
        if !attachment.updates.isEmpty {
            let delivery = attachment.updates.removeFirst()
            let next = delivery.update
            if case .bytes(let bytes) = next {
                if delivery.isSnapshot {
                    attachment.snapshotBytes -= bytes.count
                    pendingSnapshotBytes -= bytes.count
                } else {
                    attachment.queuedBytes -= bytes.count
                }
            }
            attachments[id] = attachment
            return next
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard attachments[id]?.waiting == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                attachments[id]?.waiting = continuation
            }
        } onCancel: {
            Task { [weak self] in await self?.detach(id) }
        }
    }

    // MARK: - Failure and teardown

    private func publish() {
        stateSink.yield(currentState)
    }

    /// The single fail-closed teardown. It invalidates the attempt first so callbacks that are
    /// already suspended cannot mutate a replacement connection, then releases every payload
    /// and correlation exactly once.
    private func fail(_ failure: RemoteConnectionFailure?, token: UUID) async {
        guard token == attempt else { return }
        lastFailure = failure.map { (token, $0) }
        attempt = UUID()
        connecting?.cancel()
        connecting = nil
        reader?.cancel()
        reader = nil
        writer?.cancel()
        writer = nil
        timer?.cancel()
        timer = nil
        wake.continuation.finish()
        ingress.withLock { values in
            for entry in values.values { entry.pipeline.invalidate() }
            values.removeAll()
        }
        for attachment in attachments.values {
            attachment.waiting?.resume(returning: nil)
        }
        attachments.removeAll()
        snapshot = nil
        pendingSnapshotBytes = 0
        decoder.cancel()
        outbound.removeAll()
        for request in requests.values {
            request.resume(throwing: failure ?? .cancelled)
        }
        requests.removeAll()
        controls.removeAll()
        pendingAttach.removeAll()
        draining.removeAll()
        detachRequests.removeAll()
        releaseRequests.removeAll()
        // Exactly-once handshake failure. Finishing with an error wakes any waiter that was
        // installed before IO; finishing an already-finished stream is a no-op, so a second
        // teardown cannot crash or resurrect a stale waiter.
        helloOutcome?.finish(throwing: failure ?? RemoteConnectionFailure.cancelled)
        helloOutcome = nil
        helloRequestID = nil
        let old = channel
        channel = nil
        hello = nil
        connectionID = nil
        generation = nil
        challenges.removeAll()
        catalogueRequests.removeAll()
        catalogueResponseID = nil
        catalogueRevision = nil
        catalogueAssembly.removeAll()
        catalogueAssemblyBytes = 0
        currentCatalogue = []
        catalogueSink.yield([])
        currentState = RemoteClientState()
        currentState.connection = failure.map { .failed($0) } ?? .disconnected
        publish()
        await old?.close()
    }

    private static func mapFailure(_ error: any Error) -> RemoteConnectionFailure {
        if let failure = error as? RemoteConnectionFailure { return failure }
        if error is CancellationError { return .cancelled }
        if error is RemoteWireError { return .incompatible }
        return .localUnavailable
    }
}

// MARK: - Production adapters

#if os(macOS)
public extension LANDeviceClient {
    /// Production client for one saved device. The private key never leaves the Keychain-backed
    /// `DeviceTLSIdentity`; this factory only wraps it in the TLS dialer.
    static func savedDevice(
        identity: DeviceTLSIdentity,
        store: RemoteAccessStore,
        pairing: PairingCoordinator? = nil,
        label: String = "MuxHaven",
        localScope: String? = nil,
        clock: any LANDeviceClock = SystemLANDeviceClock()
    ) -> LANDeviceClient {
        LANDeviceClient(
            dialer: TLSLANDeviceDialer(identity: identity),
            trust: store,
            pairing: pairing,
            localDeviceID: identity.deviceID,
            label: label,
            localScope: localScope,
            clock: clock)
    }
}

extension RemoteAccessStore: LANDeviceTrust {}
extension PairingCoordinator: LANDevicePairing {}

/// Production dialer. `LANTLS.connect` already enforces TLS 1.3 minimum, no early data and the
/// pinned SPKI during the handshake; this adapter repeats the checks as evidence and maps
/// transport failures to the client's small, actionable failure vocabulary.
public struct TLSLANDeviceDialer: LANDeviceDialer {
    private let identity: DeviceTLSIdentity

    public init(identity: DeviceTLSIdentity) {
        self.identity = identity
    }

    public func connect(endpoint: LANEndpoint, expectedPeer: DeviceID) async throws -> any LANDeviceChannel {
        do {
            let channel = try await LANTLS.connect(
                endpoint: endpoint,
                identity: identity,
                expectedPeer: expectedPeer)
            return TLSClientChannel(channel: channel)
        } catch {
            throw Self.failure(error)
        }
    }

    private static func failure(_ error: any Error) -> RemoteConnectionFailure {
        if let failure = error as? RemoteConnectionFailure { return failure }
        if error is CancellationError { return .cancelled }
        if let tls = error as? LANTLSError {
            switch tls {
            case .handshakeTimedOut:
                return .timeout
            case .pinMismatch:
                return .identityChanged
            case .untrustedPeer, .invalidCertificate:
                return .accessDenied
            case .closed, .busy:
                return .localUnavailable
            case .invalidBinding, .interfaceUnavailable, .invalidSize, .capacityExceeded:
                return .unreachable
            }
        }
        if let network = error as? NWError {
            switch network {
            case .tls:
                return .accessDenied
            case .posix(let code):
                return code == .ETIMEDOUT ? .timeout : .unreachable
            case .dns, .wifiAware:
                return .unreachable
            @unknown default:
                return .unreachable
            }
        }
        return .unreachable
    }
}

private struct TLSClientChannel: LANDeviceChannel {
    let channel: TLSChannel

    var peer: LANDevicePeerEvidence {
        LANDevicePeerEvidence(
            deviceID: channel.peer.deviceID,
            tlsVersion: channel.peer.tlsVersion,
            earlyDataAccepted: channel.peer.earlyDataAccepted)
    }

    func read(maxBytes: Int) async throws -> Data? {
        try await channel.read(maxBytes: maxBytes)
    }

    func write(_ bytes: Data) async throws {
        try await channel.write(bytes)
    }

    func close() async {
        await channel.close()
    }
}
#endif
