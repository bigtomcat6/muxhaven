/// Synchronous connection proof. The effect must not reenter admission or suspend.
typealias RemoteEffectAdmission = @Sendable (_ effect: () throws -> Void) throws -> Void

#if canImport(Darwin)
import Foundation
import Synchronization
import MuxHavenCore

/// Non-wire capability. Only a verified Unix socket can mint local-owner authority.
struct LocalOwnerContext: Sendable {
    fileprivate let peer: HostPeer
    fileprivate init(peer: HostPeer) { self.peer = peer }
}

fileprivate final class HostPeerLifetime: Sendable {
    struct Liveness {
        let now: @Sendable () -> ContinuousClock.Instant
        var deadline: ContinuousClock.Instant
    }
    struct State {
        var closed = false
        var liveness: Liveness?

        var admitsWork: Bool { !closed && (liveness.map { $0.now() < $0.deadline } ?? true) }
    }
    let state = Mutex(State())

    func withOpenAdmission(_ effect: () throws -> Void) throws {
        try state.withLock { value in
            guard value.admitsWork else { throw RemoteControlAccessError.stale }
            try effect()
        }
    }
}

/// Authentication capability, never decoded from client role or identity fields.
struct HostPeer: Sendable {
    let connectionID: UUID
    /// `nil` identifies the authenticated local owner on the private Unix socket.
    let deviceID: DeviceID?
    fileprivate let trust: (any TLSCurrentTrust)?
    fileprivate let nonce = UUID()
    fileprivate let lifetime: HostPeerLifetime
    let remoteAdmission: RemoteEffectAdmission?

    private init(connectionID: UUID, deviceID: DeviceID?, trust: (any TLSCurrentTrust)?,
                 remote: (trust: RemoteEffectAdmission, coordinator: HostAccessCoordinator)? = nil) {
        self.connectionID = connectionID
        self.deviceID = deviceID
        self.trust = trust
        let lifetime = HostPeerLifetime()
        self.lifetime = lifetime
        if let (admitTrust, coordinator) = remote {
            remoteAdmission = { [weak coordinator] effect in
                guard let coordinator else { throw RemoteControlAccessError.stale }
                // One lock order for both outbound frames and terminal effects. The
                // durable lookup and actor-owned state are never queried under it.
                try admitTrust {
                    try coordinator.withRemoteSharingAdmission {
                        try lifetime.withOpenAdmission(effect)
                    }
                }
            }
        } else {
            remoteAdmission = nil
        }
    }

    static func verifiedUnix(descriptor: Int32, connectionID: UUID = UUID()) throws -> Self {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let family = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(descriptor, $0, &length)
            }
        }
        guard family == 0, address.ss_family == AF_UNIX, hostPeerIsOwner(descriptor) else {
            throw RemoteControlAccessError.denied
        }
        return Self(connectionID: connectionID, deviceID: nil, trust: nil)
    }

    static func authenticatedTLS(channel: TLSChannel,
                                 trust: any TLSCurrentTrust,
                                 admitTrust: @escaping RemoteEffectAdmission,
                                 coordinator: HostAccessCoordinator) throws -> Self {
        try authenticatedTLS(evidence: channel.peer, trust: trust,
                             admitTrust: admitTrust, coordinator: coordinator)
    }

    /// Transport-boundary entry for an injected channel abstraction. `evidence` must be the
    /// verifier-produced TLS 1.3 evidence, never a value decoded from an application frame;
    /// `TLSPeerEvidence` has no public initializer, so only this module and its tests can
    /// construct one. The trust lookup is repeated on every later admission.
    static func authenticatedTLS(evidence: TLSPeerEvidence,
                                 trust: any TLSCurrentTrust,
                                 admitTrust: @escaping RemoteEffectAdmission,
                                 coordinator: HostAccessCoordinator) throws -> Self {
        guard evidence.tlsVersion == 0x0304, !evidence.earlyDataAccepted,
              try trust.isCurrentlyTrusted(evidence.deviceID) else {
            throw RemoteControlAccessError.denied
        }
        return Self(connectionID: UUID(), deviceID: evidence.deviceID, trust: trust,
                    remote: (admitTrust, coordinator))
    }

    #if DEBUG
    /// Offline tests inject an already authenticated peer instead of creating a
    /// Keychain/TLS fixture. Internal and DEBUG-only; no wire decoder reaches it.
    static func injectedRemoteForTesting(
        deviceID: DeviceID, connectionID: UUID = UUID(),
        trust: any TLSCurrentTrust, admitTrust: @escaping RemoteEffectAdmission,
        coordinator: HostAccessCoordinator
    ) -> Self {
        Self(connectionID: connectionID, deviceID: deviceID, trust: trust,
             remote: (admitTrust, coordinator))
    }
    #endif

    func localOwner() throws -> LocalOwnerContext {
        guard deviceID == nil else { throw RemoteControlAccessError.denied }
        return LocalOwnerContext(peer: self)
    }

    var admitsWork: Bool {
        lifetime.state.withLock { $0.admitsWork }
    }

    @discardableResult
    func closeAdmission() -> Bool {
        lifetime.state.withLock { value in
            guard !value.closed else { return false }
            value.closed = true
            value.liveness = nil
            return true
        }
    }

    func startLiveness(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        lifetime.state.withLock { value in
            guard !value.closed else { return }
            value.liveness = .init(now: now, deadline: now() + Self.livenessWindow)
        }
    }

    var livenessDeadline: ContinuousClock.Instant? {
        lifetime.state.withLock { $0.liveness?.deadline }
    }

    func refreshLiveness() -> Bool {
        lifetime.state.withLock { value in
            guard var liveness = value.liveness else { return false }
            let instant = liveness.now()
            guard instant < liveness.deadline else { return false }
            liveness.deadline = instant + Self.livenessWindow
            value.liveness = liveness
            return true
        }
    }

    private static let livenessWindow = Duration.seconds(Int64(RemoteProtocolLimits.heartbeatTimeout))
}

/// The narrow PTY boundary used for admitted input. The Host still owns the
/// canonical screen, process and attachment lifecycle.
protocol RemoteControlTerminal: Sendable {
    var terminalID: TerminalSessionID { get }
    var isLive: Bool { get }
    func detach(_ id: UUID)
    func controlInputBarrier(epoch: UUID?, attachment: UUID?, bounded: Bool,
                             remoteAdmission: RemoteEffectAdmission?)
    /// Discards queued input admitted before a presentation-lifetime cut while preserving the
    /// exact controller epoch, focus ownership and monotone sequence. The active kernel write
    /// still reports its own result and is never replayed. A nonmatching epoch/attachment is a
    /// no-op.
    func cutControlInput(epoch: UUID, attachment: UUID,
                         remoteAdmission: RemoteEffectAdmission?)
    func admitControlInput(epoch: UUID, attachment: UUID, event: RemoteInputEvent,
                           completion: (@Sendable (Result<Void, any Error>) -> Void)?) throws
}

extension HostedTerminal: RemoteControlTerminal {
    var terminalID: TerminalSessionID { initialSession.id }
    var isLive: Bool { snapshot().process.isLive }
}

/// One authority for local-owner and future network attachments of this exact
/// Host runtime. Owner identity is the Host generation, so a retained or
/// successor owner never inherits a controller, pending request or grant.
///
/// Synchronization: the actor owns every transition. PTY operations are the
/// only suspension points; a grant is advanced before its first await so a
/// duplicate sequence cannot be replayed while the terminal is busy.
actor HostAccessCoordinator {
    struct ControlChange: Sendable {
        let connectionID: UUID
        let attachmentID: UUID
        let controlling: Bool
        let grant: ControlGrant?
        var requestID: UUID?
        /// The peer's original request envelope captured with the pending approval. A grant
        /// or denial/expiry outcome answers exactly this ask, never a later request, the
        /// attachment, a grant epoch or a Host-minted ID.
        var requestEnvelopeID: UUID?
        var failure: RemoteConnectionFailure?
        var connectionClosed = false
        var voluntaryLoss = false
    }

    struct PendingApproval: Sendable, Equatable {
        let request: ControlRequest
        let currentController: DeviceControllerIdentity?
        let expiresInSeconds: TimeInterval
    }

    private struct OwnerSubscriber {
        let peer: HostPeer
        let continuation: AsyncStream<RemoteControlStatus>.Continuation
    }

    private struct Attachment {
        let peer: HostPeer
        let terminalID: TerminalSessionID
        let target: (any RemoteControlTerminal)?
        var supersededGrants: [ControlGrant] = []
        /// Attachment-local input-lane generation. It starts at zero and advances
        /// synchronously when this Host observes a presentation-lifetime cut for this exact
        /// attachment, before any successor snapshot can be produced. An input validated
        /// against a predecessor lifetime carries the older value and fails closed instead of
        /// being admitted after the cut.
        var laneGeneration: UInt64 = 0

        mutating func rememberSuperseded(_ grant: ControlGrant) {
            // Bound release history to this attachment lifetime; evicted grants fail closed.
            if supersededGrants.count == 8 { supersededGrants.removeFirst() }
            supersededGrants.append(grant)
        }
    }

    private struct Controller {
        let attachment: UUID
        let epoch: UUID
        let grant: ControlGrant?
        var sequence: UInt64
    }

    private struct Pending {
        let request: ControlRequest
        let deadline: ContinuousClock.Instant
        /// Captured before the approval is published, so an immediate local approval
        /// still answers the exact peer envelope instead of a later request.
        let requestEnvelopeID: UUID
    }

    let owner: HostReference
    private let now: @Sendable () -> ContinuousClock.Instant
    private var attachments: [UUID: Attachment] = [:]
    private var controllers: [TerminalSessionID: Controller] = [:]
    private var pending: [UUID: Pending] = [:]
    private var peers: [UUID: HostPeer] = [:]
    private var invalidated = false
    private let remoteViewEnabled = Mutex(false)
    private var sharing: Bool { remoteViewEnabled.withLock { $0 } }
    private var ownerSubscribers: [UUID: OwnerSubscriber] = [:]
    private var expiryTask: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<ControlChange>.Continuation] = [:]

    init(owner: HostReference,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.owner = owner
        self.now = now
    }

    deinit { expiryTask?.cancel() }

    // MARK: - Local owner administration

    /// Local explicit enable only. A future listener/gateway must gate this on
    /// the durable store constructed for this exact `owner.hostID` with local
    /// sharing enabled and neither recovery nor access disabled; this in-memory
    /// authority is not durable consent.
    func configureSharing(enabled: Bool, owner: LocalOwnerContext) throws {
        try validateOwner(owner)
        applySharing(enabled)
    }

    func disableRemoteSharing() { applySharing(false) }

    func status(owner: LocalOwnerContext) throws -> RemoteControlStatus {
        try validateOwner(owner)
        expirePending()
        pruneEnded()
        return statusSnapshot()
    }

    func updates(owner: LocalOwnerContext) throws -> AsyncStream<RemoteControlStatus> {
        try validateOwner(owner)
        expirePending()
        let id = UUID()
        let (stream, continuation) = AsyncStream<RemoteControlStatus>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        ownerSubscribers[id] = OwnerSubscriber(peer: owner.peer, continuation: continuation)
        continuation.yield(statusSnapshot())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeOwnerSubscriber(id) }
        }
        return stream
    }

    func changes() -> AsyncStream<ControlChange> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ControlChange>.makeStream(
            bufferingPolicy: .bufferingNewest(256))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeListener(id) }
        }
        return stream
    }

    // MARK: - Attachments and control

    /// Register the authenticated transport at hello, even if it never attaches.
    func registerRemotePeer(_ peer: HostPeer) throws -> AsyncStream<ControlChange> {
        guard peer.deviceID != nil else { throw RemoteControlAccessError.denied }
        try validate(peer)
        try rememberPeer(peer)
        return changes()
    }

    private func rememberPeer(_ peer: HostPeer) throws {
        guard peers[peer.nonce] == nil else { return }
        if peer.deviceID != nil {
            guard peers.values.filter({ $0.deviceID != nil }).count < RemoteProtocolLimits.maximumClients else {
                throw RemoteControlAccessError.capacity
            }
        }
        peers[peer.nonce] = peer
    }

    /// Registers an attachment created by the owner. The engine has already
    /// validated the managed owner route before this call.
    func register(peer: HostPeer, terminalID: TerminalSessionID, attachmentID: UUID,
                  target: (any RemoteControlTerminal)?) throws -> Bool {
        try validate(peer)
        guard let target else {
            guard peer.deviceID == nil else { throw RemoteControlAccessError.readOnly }
            return try register(peer: peer, terminalID: terminalID,
                                attachmentID: attachmentID, target: nil, live: true)
        }
        guard target.terminalID == terminalID else { throw RemoteControlAccessError.stale }
        return try register(peer: peer, terminalID: terminalID,
                            attachmentID: attachmentID, target: target, live: target.isLive)
    }

    private func register(peer: HostPeer, terminalID: TerminalSessionID,
                          attachmentID: UUID, target: (any RemoteControlTerminal)?,
                          live: Bool) throws -> Bool {
        try rememberPeer(peer)
        if peer.deviceID != nil {
            guard attachments.values.filter({ $0.peer.nonce == peer.nonce }).count
                    < RemoteProtocolLimits.maximumAttachmentsPerClient else {
                throw RemoteControlAccessError.capacity
            }
            guard sharing, live else { throw sharing ? RemoteControlAccessError.stale : RemoteControlAccessError.denied }
        }
        guard attachments[attachmentID] == nil else { throw RemoteControlAccessError.stale }
        attachments[attachmentID] = Attachment(peer: peer, terminalID: terminalID, target: target)
        if peer.deviceID == nil {
            let current = controllers[terminalID]
            if current == nil || current?.attachment == attachmentID
                || current.flatMap({ attachments[$0.attachment]?.peer.connectionID }) == peer.connectionID {
                try transfer(terminalID, to: attachmentID)
            }
        }
        publishStatus()
        return controllers[terminalID]?.attachment == attachmentID
    }

    func detach(peer: HostPeer, attachmentID: UUID, voluntary: Bool = false) {
        guard attachments[attachmentID]?.peer.nonce == peer.nonce else { return }
        removeAttachment(attachmentID, cancelTerminalRequests: peer.deviceID == nil,
                         voluntary: voluntary)
        publishStatus()
    }

    func isControlling(peer: HostPeer, attachmentID: UUID) -> Bool {
        guard !invalidated, peer.admitsWork,
              let attachment = attachments[attachmentID],
              attachment.peer.nonce == peer.nonce else { return false }
        return controllers[attachment.terminalID]?.attachment == attachmentID
    }

    func controllingAttachment(peer: HostPeer, terminalID: TerminalSessionID) -> UUID? {
        guard !invalidated, peer.admitsWork,
              let controller = controllers[terminalID],
              let attachment = attachments[controller.attachment],
              attachment.peer.nonce == peer.nonce,
              attachment.terminalID == terminalID else { return nil }
        return controller.attachment
    }

    /// The exact epoch a permission verdict must still match at its
    /// terminal-queue commit. A bool holder check alone would accept a watch
    /// opened before a reclaim and re-grant of the same attachment.
    func controlEpoch(peer: HostPeer, terminalID: TerminalSessionID,
                      attachmentID: UUID) -> UUID? {
        guard !invalidated, peer.admitsWork,
              let attachment = attachments[attachmentID],
              attachment.peer.nonce == peer.nonce,
              attachment.terminalID == terminalID,
              let controller = controllers[terminalID],
              controller.attachment == attachmentID else { return nil }
        return controller.epoch
    }

    /// `requestEnvelopeID` is the peer's original ask envelope on its authenticated
    /// connection. It is stored with the pending request before the local approval is
    /// published, so the eventual grant can echo exactly that ask. Correlation is never
    /// inferred from the attachment, a later request, the grant epoch or a Host-minted ID.
    func requestControl(peer: HostPeer, attachmentID: UUID,
                        requestEnvelopeID: UUID) throws -> ControlRequest {
        try validate(peer)
        guard let deviceID = peer.deviceID,
              let attachment = attachments[attachmentID],
              attachment.peer.nonce == peer.nonce,
              attachment.target?.isLive == true else {
            throw RemoteControlAccessError.readOnly
        }
        expirePending()
        guard !pending.values.contains(where: {
            $0.request.deviceID == deviceID
                && $0.request.session.terminalID == attachment.terminalID
        }) else { throw RemoteControlAccessError.pending }
        guard pending.count < RemoteProtocolLimits.maximumClients else {
            throw RemoteControlAccessError.capacity
        }
        let request = ControlRequest(
            id: UUID(), deviceID: deviceID, connectionID: peer.connectionID,
            generation: owner.generation,
            session: RemoteSessionReference(hostID: owner.hostID,
                                            terminalID: attachment.terminalID),
            attachmentID: attachmentID)
        pending[request.id] = Pending(
            request: request,
            deadline: now() + .seconds(RemoteProtocolLimits.controlRequestLifetime),
            requestEnvelopeID: requestEnvelopeID)
        publishStatus()
        return request
    }

    func approve(requestID: UUID, owner: LocalOwnerContext) throws -> ControlGrant {
        try validateOwner(owner)
        guard let value = pending[requestID] else {
            expirePending()
            throw RemoteControlAccessError.stale
        }
        guard now() < value.deadline else {
            pending.removeValue(forKey: requestID)
            publishStatus()
            throw RemoteControlAccessError.expired
        }
        expirePending()
        guard value.request.generation == self.owner.generation,
              value.request.session.hostID == self.owner.hostID,
              let attachment = attachments[value.request.attachmentID],
              attachment.peer.connectionID == value.request.connectionID,
              attachment.peer.deviceID == value.request.deviceID,
              attachment.terminalID == value.request.session.terminalID,
              attachment.target?.isLive == true else {
            pending.removeValue(forKey: requestID)
            publishStatus()
            throw RemoteControlAccessError.stale
        }
        try transfer(attachment.terminalID, to: value.request.attachmentID,
                     requestEnvelopeID: value.requestEnvelopeID)
        pending.removeValue(forKey: requestID)
        resolvePending(approving: value.request.attachmentID) {
            $0.session.terminalID == attachment.terminalID
        }
        publishStatus()
        guard let granted = controllers[attachment.terminalID]?.grant else {
            throw RemoteControlAccessError.stale
        }
        return granted
    }

    func deny(requestID: UUID, owner: LocalOwnerContext) throws {
        try validateOwner(owner)
        guard let value = pending.removeValue(forKey: requestID) else {
            throw RemoteControlAccessError.stale
        }
        let expired = now() >= value.deadline
        // Echo the exact peer ask envelope captured with the pending approval so the client
        // can mark only that consent request denied/expired. A missing envelope is a broken
        // invariant; the gateway closes the connection instead of borrowing another ID.
        emit(ControlChange(connectionID: value.request.connectionID,
                           attachmentID: value.request.attachmentID,
                           controlling: false, grant: nil, requestID: value.request.id,
                           requestEnvelopeID: value.requestEnvelopeID,
                           failure: expired ? .timeout : .accessDenied))
        publishStatus()
        if expired { throw RemoteControlAccessError.expired }
    }

    func reclaim(terminalID: TerminalSessionID, owner: LocalOwnerContext) throws {
        try validateOwner(owner)
        let local = attachments
            .filter { $0.value.terminalID == terminalID && $0.value.peer.nonce == owner.peer.nonce }
            .keys.sorted { $0.uuidString < $1.uuidString }.first
        try transfer(terminalID, to: local)
        publishStatus()
    }

    /// Local explicit control only. A network peer obtains control exclusively
    /// through requestControl plus local approve.
    func takeControl(peer: HostPeer, terminalID: TerminalSessionID,
                     attachmentID: UUID) throws {
        _ = try peer.localOwner()
        guard let attachment = attachments[attachmentID],
              attachment.peer.nonce == peer.nonce,
              attachment.terminalID == terminalID else {
            throw RemoteControlAccessError.stale
        }
        try transfer(terminalID, to: attachmentID)
        publishStatus()
    }

    // MARK: - Input admission

    /// One network input/focus/resize admission. Sequence advances before the
    /// PTY await, so a concurrent duplicate is refused rather than replayed.
    ///
    /// `laneGeneration` is the exact attachment-local input-lane ticket the caller captured
    /// while validating the fence, before any actor hop. A cut advances the coordinator's
    /// ticket synchronously, so an input from the predecessor lifetime that was captured
    /// earlier fails closed here even if it arrives after the cut. Callers that have no
    /// continuity fence pass `nil`; a fenced lane always passes its value.
    func submit(peer: HostPeer, grant: ControlGrant, sequence: UInt64,
                event: RemoteInputEvent,
                laneGeneration: UInt64? = nil) async throws -> UInt64 {
        let attachment = try validateGrant(peer: peer, grant: grant, sequence: sequence)
        guard laneGeneration == nil
                || laneGeneration == attachments[grant.attachmentID]?.laneGeneration else {
            throw RemoteControlAccessError.stale
        }
        let permission: RemoteControlPermissions
        switch event {
        case .input(let bytes):
            guard bytes.count <= RemoteProtocolLimits.maximumInputBytes else {
                throw RemoteControlAccessError.denied
            }
            permission = .input
        case .focus: permission = .focus
        case .resize: permission = .resize
        }
        guard grant.permissions.contains(permission),
              let controller = controllers[attachment.terminalID],
              controller.epoch == grant.epoch,
              controller.sequence == sequence,
              sequence < UInt64.max else {
            throw RemoteControlAccessError.denied
        }
        controllers[attachment.terminalID]?.sequence = sequence + 1
        do {
            guard let target = attachment.target else {
                throw RemoteControlAccessError.stale
            }
            // Admission only: the acknowledgement reports the highest accepted
            // sequence, never shell-command completion. Queue exhaustion fails
            // closed and discards this grant.
            try target.admitControlInput(epoch: grant.epoch,
                                         attachment: grant.attachmentID,
                                         event: event, completion: nil)
        } catch {
            // A reviewed publication fence rejects admission without revoking
            // the grant; the same control becomes writable when it finishes.
            if error is SourceEndAdmissionFailure { throw error }
            invalidate(terminalID: attachment.terminalID, epoch: grant.epoch, cancelRequests: false)
            throw error
        }
        return sequence
    }

    /// Fences the exact current grant's terminal input lane at a presentation-lifetime cut
    /// without revoking the controller, its epoch or its monotone sequence. Work admitted for
    /// the predecessor lane but not yet handed to the kernel is discarded, so no queued effect
    /// can inherit the successor snapshot. A caller that is no longer controlling this exact
    /// attachment is a no-op, never consent to cut another lane.
    ///
    /// The ticket advances here, synchronously, rather than when the terminal applies the cut.
    /// Revocation still checks the terminal's own exact epoch/attachment, so a cut for a lane
    /// another peer now controls never touches it. Callers never hold a lock across the cut.
    @discardableResult
    func cutInputLane(peer: HostPeer, attachmentID: UUID) -> UInt64? {
        guard !invalidated, peer.admitsWork,
              let attachment = attachments[attachmentID],
              attachment.peer.nonce == peer.nonce,
              attachment.target?.isLive == true,
              let controller = controllers[attachment.terminalID],
              controller.attachment == attachmentID,
              controller.grant != nil,
              let target = attachment.target else { return nil }
        let generation = (attachments[attachmentID]?.laneGeneration ?? 0) &+ 1
        attachments[attachmentID]?.laneGeneration = generation
        target.cutControlInput(epoch: controller.epoch, attachment: attachmentID,
                               remoteAdmission: attachment.peer.remoteAdmission)
        return generation
    }

    /// Local Unix RPC keeps completion-based input replies and no wire changes.
    /// It shares the controller slot with remote peers, so a remote controller
    /// makes local input read-only until local reclaim.
    func localEvent(peer: HostPeer, terminalID: TerminalSessionID,
                    attachmentID: UUID, event: RemoteInputEvent) async throws {
        _ = try peer.localOwner()
        try validate(peer)
        guard let attachment = attachments[attachmentID],
              attachment.peer.nonce == peer.nonce,
              attachment.terminalID == terminalID,
              let controller = controllers[terminalID],
              controller.attachment == attachmentID else {
            throw RemoteControlAccessError.readOnly
        }
        if case .input(let bytes) = event {
            guard bytes.count <= RemoteProtocolLimits.maximumInputBytes else {
                throw RemoteControlAccessError.denied
            }
        }
        guard let target = attachment.target, target.isLive else {
            throw RemoteControlAccessError.stale
        }
        do {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    try target.admitControlInput(
                        epoch: controller.epoch, attachment: attachmentID,
                        event: event) { continuation.resume(with: $0) }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            if error is SourceEndAdmissionFailure { throw error }
            invalidate(terminalID: terminalID, epoch: controller.epoch)
            throw error
        }
    }

    /// Release only the exact current grant. An exact grant replaced by reapproval
    /// on this live attachment can be acknowledged without releasing anything.
    func release(peer: HostPeer, grant: ControlGrant) throws {
        try validateRemoteView(peer)
        guard let deviceID = peer.deviceID,
              deviceID == grant.deviceID,
              peer.connectionID == grant.connectionID,
              grant.generation == owner.generation,
              grant.session.hostID == owner.hostID,
              let attachment = attachments[grant.attachmentID],
              attachment.peer.nonce == peer.nonce,
              attachment.terminalID == grant.session.terminalID else {
            throw RemoteControlAccessError.stale
        }
        guard controllers[attachment.terminalID]?.grant == grant else {
            guard attachment.supersededGrants.contains(grant),
                  attachment.target?.isLive == true else {
                throw RemoteControlAccessError.stale
            }
            return
        }
        clear(attachment.terminalID, cancelRequests: false, voluntary: true)
        publishStatus()
    }

    private func validateGrant(peer: HostPeer, grant: ControlGrant,
                               sequence: UInt64) throws -> Attachment {
        try validate(peer)
        guard let deviceID = peer.deviceID,
              deviceID == grant.deviceID,
              peer.connectionID == grant.connectionID,
              grant.generation == owner.generation,
              grant.session.hostID == owner.hostID,
              grant.permissions.rawValue & ~RemoteControlPermissions.all.rawValue == 0,
              let attachment = attachments[grant.attachmentID],
              attachment.peer.nonce == peer.nonce,
              attachment.terminalID == grant.session.terminalID,
              attachment.target?.isLive == true,
              let controller = controllers[attachment.terminalID],
              controller.attachment == grant.attachmentID,
              controller.epoch == grant.epoch,
              controller.grant == grant,
              controller.sequence == sequence else {
            throw RemoteControlAccessError.stale
        }
        return attachment
    }

    // MARK: - Revocation and lifecycle

    func disconnect(peer: HostPeer) {
        if peer.closeAdmission(), peer.deviceID != nil {
            emit(ControlChange(connectionID: peer.connectionID, attachmentID: UUID(),
                               controlling: false, grant: nil, connectionClosed: true))
        }
        peers.removeValue(forKey: peer.nonce)
        for (id, subscriber) in ownerSubscribers where subscriber.peer.nonce == peer.nonce {
            subscriber.continuation.finish()
            ownerSubscribers.removeValue(forKey: id)
        }
        for id in attachments.filter({ $0.value.peer.nonce == peer.nonce }).map(\.key) {
            removeAttachment(id, cancelTerminalRequests: peer.deviceID == nil)
        }
        publishStatus()
    }

    func revoke(deviceID: DeviceID) {
        for peer in Array(peers.values) where peer.deviceID == deviceID {
            disconnect(peer: peer)
        }
    }

    func invalidateGeneration() {
        remoteViewEnabled.withLock { $0 = false }
        invalidated = true
        for peer in Array(peers.values) { disconnect(peer: peer) }
        for id in Array(attachments.keys) { removeAttachment(id) }
        pending.removeAll()
        expiryTask?.cancel(); expiryTask = nil
        publishStatus()
        for subscriber in ownerSubscribers.values { subscriber.continuation.finish() }
        ownerSubscribers.removeAll()
        // Control listeners stay open: the RPC server still has to deliver a
        // pending stopIfIdle reply. Every operation fails closed through
        // `invalidated`; process/service teardown closes the sockets.
    }

    // MARK: - Validation helpers

    func validateRemoteView(_ peer: HostPeer) throws {
        guard peer.deviceID != nil, peers[peer.nonce] != nil else { throw RemoteControlAccessError.stale }
        try validate(peer)
    }

    /// A retired peer's admission is closed before removal, so re-enable cannot revive it.
    fileprivate nonisolated func withRemoteSharingAdmission(_ effect: () throws -> Void) throws {
        try remoteViewEnabled.withLock { enabled in
            guard enabled else { throw RemoteControlAccessError.denied }
            try effect()
        }
    }

    func validate(_ peer: HostPeer) throws {
        guard !invalidated, peer.admitsWork else { throw RemoteControlAccessError.stale }
        if let device = peer.deviceID {
            guard sharing, let trust = peer.trust,
                  try trust.isCurrentlyTrusted(device) else {
                throw RemoteControlAccessError.denied
            }
        }
    }

    private func validateOwner(_ owner: LocalOwnerContext) throws {
        _ = try owner.peer.localOwner()
        try validate(owner.peer)
    }

    private func removeAttachment(_ id: UUID, cancelTerminalRequests: Bool = true,
                                  voluntary: Bool = false) {
        guard let attachment = attachments[id] else { return }
        if controllers[attachment.terminalID]?.attachment == id {
            clear(attachment.terminalID, cancelRequests: cancelTerminalRequests,
                  voluntary: voluntary)
        }
        attachments.removeValue(forKey: id)
        attachment.target?.detach(id)
        resolvePending { $0.attachmentID == id }
    }

    private func clear(_ terminalID: TerminalSessionID,
                       cancelRequests: Bool = true, voluntary: Bool = false) {
        guard let previous = controllers.removeValue(forKey: terminalID) else {
            if cancelRequests { resolvePending { $0.session.terminalID == terminalID } }
            return
        }
        if let attachment = attachments[previous.attachment] {
            // The final admission fence precedes focus loss. Queued bytes for
            // the revoked epoch are discarded; an active kernel write reports
            // its own result and is never replayed.
            attachment.target?.controlInputBarrier(
                epoch: nil, attachment: nil, bounded: true, remoteAdmission: nil)
            emit(ControlChange(connectionID: attachment.peer.connectionID,
                               attachmentID: previous.attachment,
                               controlling: false, grant: nil, voluntaryLoss: voluntary))
        }
        if cancelRequests { resolvePending { $0.session.terminalID == terminalID } }
    }

    private func transfer(_ terminalID: TerminalSessionID, to targetID: UUID?,
                          requestEnvelopeID: UUID? = nil) throws {
        // A local takeover or reclaim of the attachment that already controls keeps its
        // epoch. Every remotely requested approval mints a fresh epoch, even on the same
        // attachment, so a delayed release of the superseded grant cannot match the
        // controller that replaced it.
        let reapproving = requestEnvelopeID != nil
            && targetID != nil
            && controllers[terminalID]?.attachment == targetID
        if !reapproving, let targetID, controllers[terminalID]?.attachment == targetID {
            resolvePending(approving: targetID) { $0.session.terminalID == terminalID }
            publishStatus()
            return
        }
        if let targetID, let attachment = attachments[targetID],
           attachment.peer.deviceID != nil {
            try validate(attachment.peer)
            guard attachment.target?.isLive == true,
                  let admission = attachment.peer.remoteAdmission else {
                throw RemoteControlAccessError.stale
            }
            // Commit consent against the same proof as terminal and outbound effects
            // after the terminal liveness read. Never hold it across a terminal barrier.
            try admission {}
        }
        if !reapproving {
            clear(terminalID, cancelRequests: false)
        }
        resolvePending(approving: targetID) { $0.session.terminalID == terminalID }
        guard let targetID, let attachment = attachments[targetID] else {
            publishStatus()
            return
        }
        let epoch = UUID()
        let grant = attachment.peer.deviceID.map {
            ControlGrant(deviceID: $0, connectionID: attachment.peer.connectionID,
                         generation: owner.generation,
                         session: RemoteSessionReference(hostID: owner.hostID,
                                                         terminalID: terminalID),
                         attachmentID: targetID, epoch: epoch,
                         permissions: .all, nextInputSequence: 1)
        }
        attachment.target?.controlInputBarrier(
            epoch: epoch, attachment: targetID,
            bounded: grant != nil, remoteAdmission: attachment.peer.remoteAdmission)
        if reapproving, let previous = controllers[terminalID]?.grant {
            attachments[targetID]?.rememberSuperseded(previous)
        }
        controllers[terminalID] = Controller(
            attachment: targetID, epoch: epoch, grant: grant,
            sequence: grant == nil ? 0 : 1)
        emit(ControlChange(connectionID: attachment.peer.connectionID,
                           attachmentID: targetID, controlling: true, grant: grant,
                           requestEnvelopeID: requestEnvelopeID))
        publishStatus()
    }

    private func invalidate(terminalID: TerminalSessionID, epoch: UUID, cancelRequests: Bool = true) {
        guard controllers[terminalID]?.epoch == epoch else { return }
        clear(terminalID, cancelRequests: cancelRequests)
        publishStatus()
    }

    // MARK: - Pending requests and status

    private func expirePending() {
        for (id, value) in pending {
            let live: Bool
            if let attachment = attachments[value.request.attachmentID],
               attachment.peer.connectionID == value.request.connectionID,
               attachment.terminalID == value.request.session.terminalID {
                live = attachment.target?.isLive == true
                    && (try? validate(attachment.peer)) != nil
            } else {
                live = false
            }
            guard now() >= value.deadline || !live else { continue }
            pending.removeValue(forKey: id)
            // A timed-out consent answers its exact retained peer envelope; the client marks
            // only that request denied/expired instead of discarding unrelated grants and its
            // live read-only view. A missing envelope is a broken invariant that closes the
            // connection rather than borrowing another request or ID.
            let expired = now() >= value.deadline
            emit(ControlChange(connectionID: value.request.connectionID,
                               attachmentID: value.request.attachmentID,
                               controlling: false, grant: nil, requestID: value.request.id,
                               requestEnvelopeID: expired ? value.requestEnvelopeID : nil,
                               failure: expired ? .timeout : .cancelled))
        }
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let deadline = pending.values.map(\.deadline).min() else { return }
        let duration = now().duration(to: deadline)
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            await self?.publishStatus()
        }
    }

    private func pruneEnded() {
        for (terminalID, controller) in controllers {
            guard let attachment = attachments[controller.attachment] else {
                clear(terminalID)
                continue
            }
            // Only a PTY attachment has an independent liveness probe. A native
            // conversation attachment has no RemoteControlTerminal; its detach
            // lifecycle removes it. Reading status must not clear a live
            // conversation controller because `target` is nil.
            guard attachment.target == nil || attachment.target?.isLive == true else {
                clear(terminalID)
                continue
            }
        }
        for id in attachments.keys {
            guard let attachment = attachments[id] else { continue }
            // A nil target is a native conversation attachment, which has no
            // independent PTY liveness probe and is removed by its own detach
            // lifecycle. Only prune a remote attachment whose real PTY ended.
            if attachment.peer.deviceID != nil, let target = attachment.target,
               !target.isLive {
                removeAttachment(id)
            }
        }
    }

    private func publishStatus() {
        expirePending()
        let snapshot = statusSnapshot()
        for subscriber in ownerSubscribers.values {
            subscriber.continuation.yield(snapshot)
        }
    }

    private func statusSnapshot() -> RemoteControlStatus {
        let values = controllers.compactMap { terminalID, controller -> ActiveDeviceController? in
            guard let grant = controller.grant,
                  attachments[controller.attachment]?.peer.admitsWork == true else { return nil }
            return ActiveDeviceController(
                session: RemoteSessionReference(hostID: owner.hostID, terminalID: terminalID),
                identity: DeviceControllerIdentity(deviceID: grant.deviceID,
                                                   connectionID: grant.connectionID,
                                                   attachmentID: controller.attachment,
                                                   epoch: controller.epoch))
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        let pendingValues = pending.values.map { value -> PendingApproval in
            let controller = controllers[value.request.session.terminalID].flatMap {
                controller -> DeviceControllerIdentity? in
                guard let attachment = attachments[controller.attachment],
                      attachment.peer.deviceID == nil || attachment.peer.admitsWork else { return nil }
                return DeviceControllerIdentity(deviceID: attachment.peer.deviceID,
                                          connectionID: attachment.peer.connectionID,
                                          attachmentID: controller.attachment,
                                          epoch: controller.epoch)
            }
            let remaining = now().duration(to: value.deadline).components
            return PendingApproval(
                request: value.request, currentController: controller,
                expiresInSeconds: max(0, Double(remaining.seconds)
                    + Double(remaining.attoseconds) / 1e18))
        }.sorted { $0.request.id.uuidString < $1.request.id.uuidString }
        return RemoteControlStatus(
            owner: owner, sharingEnabled: sharing,
            pendingControl: pendingValues.map {
                DeviceControlApproval(request: $0.request,
                                      currentController: $0.currentController,
                                      expiresInSeconds: $0.expiresInSeconds)
            },
            activeControllers: values)
    }

    private func resolvePending(approving attachmentID: UUID? = nil,
                                where matches: (ControlRequest) -> Bool) {
        for (id, value) in pending where matches(value.request) {
            pending.removeValue(forKey: id)
            if value.request.attachmentID != attachmentID {
                emit(ControlChange(connectionID: value.request.connectionID,
                                   attachmentID: value.request.attachmentID,
                                   controlling: false, grant: nil,
                                   requestID: id, failure: .cancelled))
            }
        }
        scheduleExpiry()
    }

    private func applySharing(_ enabled: Bool) {
        remoteViewEnabled.withLock { $0 = enabled }
        if !enabled {
            for peer in Array(peers.values) where peer.deviceID != nil {
                disconnect(peer: peer)
            }
            pending.removeAll()
            scheduleExpiry()
        }
        publishStatus()
    }

    private func emit(_ change: ControlChange) {
        for (id, continuation) in listeners {
            if case .dropped = continuation.yield(change) {
                continuation.finish()
                listeners.removeValue(forKey: id)
            }
        }
    }

    private func removeOwnerSubscriber(_ id: UUID) {
        ownerSubscribers.removeValue(forKey: id)
    }

    private func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }
}

/// Optional owner-qualified administration boundary. Hosts that predate device
/// access do not implement it, and callers must not fall back to another owner.
public protocol RemoteControlAdministrationHost: Sendable {
    func remoteControlStatus(for owner: HostReference) async throws -> RemoteControlStatus
    func approveRemoteControl(_ request: ControlRequest) async throws
    func denyRemoteControl(_ request: ControlRequest) async throws
    func reclaimRemoteControl(_ terminal: HostedTerminalReference) async throws
}
#endif
