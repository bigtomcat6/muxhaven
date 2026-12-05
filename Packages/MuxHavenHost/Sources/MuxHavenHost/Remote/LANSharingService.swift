#if os(macOS)
import Foundation
import Synchronization
import MuxHavenCore

/// Exact local enablement for one managed owner generation. Only an
/// authenticated local-owner decision may produce this value. Managed startup
/// alone never opens the namespace inbound store.
struct LANSharingAuthorization: Sendable, Equatable {
    let owner: HostReference
    let namespace: String
    let build: HostBuildKey
}

/// Host-lifetime gate, including when no service or store has been opened yet.
/// The real store activation and the synchronous stop commit use the same lock.
final class LANSharingStopGate: Sendable {
    private struct State {
        var closed = false
        var store: RemoteAccessStore?
        var boundEndpoint: LANEndpoint?
    }

    private let state = Mutex(State())
    /// A stop/retirement attempt that has not resolved yet. It is raised before
    /// the attempt waits for `state`, so an admission that is already suspended
    /// cannot start a store write once the fence has
    /// been requested. A refused commit lowers it again.
    private let closing = Mutex(0)
    private let access: HostAccessCoordinator

    init(access: HostAccessCoordinator) { self.access = access }

    var isClosed: Bool { state.withLock { $0.closed } }
    /// A stop or retirement attempt has been requested. The exact commit may
    /// still be refused; until it resolves, new store writes are refused.
    var isClosing: Bool { closing.withLock { $0 > 0 } }

    /// Runs one owned admission and registers its store only on success, under
    /// the same mutex as the durable stop/retirement commit. `nil` means the
    /// gate refused before running the operation.
    func admitOwnedStore<T>(_ validate: () throws -> Void,
                            _ operation: () throws -> (value: T, store: RemoteAccessStore?)) rethrows -> T? {
        try state.withLock { state in
            guard !state.closed, state.store == nil, !isClosingLocked else { return nil }
            try validate()
            let result = try operation()
            if let store = result.store { state.store = store }
            return result.value
        }
    }

    /// Hold the existing peer-effect locks through the commit, in the same
    /// order as frame and input admission (store, then coordinator). Refusal
    /// leaves both gates unchanged; successful closure cannot be reversed.
    ///
    /// The `closing` count is raised before waiting for `state`, so an
    /// admission already suspended before its store mutation sees
    /// the requested fence. Lock order is always `state` then `closing`; this
    /// function never holds `closing` while waiting for `state`.
    func closeWhen(_ committed: () -> Bool) {
        closing.withLock { $0 += 1 }
        var didClose = false
        defer { if !didClose { closing.withLock { $0 -= 1 } } }
        state.withLock { state in
            let closed: Bool
            if let store = state.store {
                closed = store.closeInboundAdmission { access.fenceRemoteAdmission(when: committed) }
            } else {
                closed = access.fenceRemoteAdmission(when: committed)
            }
            if closed {
                state.closed = true
                state.store = nil
                state.boundEndpoint = nil
                didClose = true
            }
        }
    }

    /// The bounded factory itself, not a reservation before a suspension,
    /// initiates the bind under the same mutex as the stop commit.
    func initiateBind(for store: RemoteAccessStore,
                      _ bind: () throws -> any LANInboundListener) throws -> any LANInboundListener {
        try state.withLock { state in
            guard state.store === store, !state.closed, !isClosingLocked, !Task.isCancelled else {
                throw DeviceAdministrationError.unavailable
            }
            return try bind()
        }
    }

    /// Called under the directory's writer reservation, in directory → LAN
    /// order. Only the endpoint value is published; no store is called here.
    func publishBind(_ endpoint: LANEndpoint, for store: RemoteAccessStore) throws {
        try state.withLock { state in
            guard state.store === store, !state.closed, !isClosingLocked, !Task.isCancelled else {
                throw DeviceAdministrationError.unavailable
            }
            state.boundEndpoint = endpoint
        }
    }

    func boundEndpoint(for store: RemoteAccessStore) -> LANEndpoint? {
        state.withLock { state in
            guard state.store === store, !state.closed, !isClosingLocked else { return nil }
            return state.boundEndpoint
        }
    }

    /// Synchronously closes the inbound admission of the store this gate
    /// registered for the refused activation, before any awaited cleanup. A
    /// store handle retained by the factory, gateway or pairing coordinator
    /// then cannot admit trust, pairing or writes while teardown suspends. The
    /// tenure is not certified clean and stays dirty for explicit local
    /// recovery.
    @discardableResult
    func refuseStoreAdmission(_ store: RemoteAccessStore) -> Bool {
        state.withLock { state in
            guard state.store === store else { return false }
            state.boundEndpoint = nil
            return store.closeInboundAdmission { true }
        }
    }

    private var isClosingLocked: Bool { closing.withLock { $0 > 0 } }
}

/// One already-bound inbound channel source for the exact accepted activation.
/// Production still opens no listener in this checkpoint; an isolated lifecycle
/// test injects a deterministic in-memory listener through `listenerFactory`.
/// Every yielded channel carries verifier-produced peer evidence and is handed
/// only to the activation's owner-bound, view-only gateway.
protocol LANInboundListener: Sendable {
    var boundEndpoint: LANEndpoint { get }
    func acceptNext() async throws -> (any LANGatewayChannel)?
    func stop() async
}

/// Injected listener boundary. It receives only the already-proven exact live
/// numeric selection, this generation's current durable opt-in, the enrolled
/// identity (read-only), and the owner-bound trust/gateway admitted under the
/// stop gate. Runs synchronously under that gate: it must be bounded, must not
/// call the store, gateway or directory, and must not retain a listener on
/// throw. The returned handle is owned before any suspension, but grants no
/// authority to publish or accept. Production never supplies this seam.
typealias LANInboundListenerFactory = @Sendable (
    _ binding: LANListenerBinding,
    _ policy: LANSharingPolicy,
    _ identity: DeviceTLSIdentity,
    _ owner: HostReference,
    _ trust: RemoteAccessStore,
    _ gateway: LANHostGateway
) throws -> any LANInboundListener

/// One managed generation's inbound resources. No listener, pairing invitation
/// or namespace inbound store is opened until a separate, authenticated owner
/// opt-in supplies `LANSharingAuthorization` for this exact Host generation.
actor LANSharingService {
    private nonisolated let stopGate: LANSharingStopGate
    private weak var host: PersistentTerminalHost?
    private let policyOwner: ManagedHostPolicy?
    private let owner: HostReference
    private let access: HostAccessCoordinator
    private let ownership: HostServiceOwnership
    private let directory: URL
    private var authorization: LANSharingAuthorization?
    /// One exact in-flight authorization attempt. Actor reentrancy would
    /// otherwise let a second request observe and report the first attempt's
    /// store as its own success.
    private var authorizationAttempt: UUID?
    private let identityProvider: @Sendable (String) throws -> DeviceTLSIdentity
    /// Live interface-table confirmation. Isolated tests inject a synthetic
    /// table; production always validates the exact numeric address via
    /// `LANListenerBinding(address:port:interface:)`.
    private let validateBinding: @Sendable (LANSharingPolicy) throws -> Void
    /// Opens the accepted activation's inbound source. Production is nil here:
    /// this checkpoint starts no external listener at all. Only an explicit
    /// isolated lifecycle test supplies an in-memory listener; it runs after the
    /// exact owner, policy and live numeric proof are repeated under the stop
    /// gate, so a listener can never precede that proof.
    private let listenerFactory: LANInboundListenerFactory?
    private var listener: (any LANInboundListener)?
    private var listenerToken: UUID?
    private var accepting: Task<Void, Never>?
    /// Controlled interleaving seam after the exact attempt reservation and
    /// before its first asynchronous owner check. Inert in production.
    private var authorizationBarrierForTesting: (@Sendable () async -> Void)?
    /// Inert in production. This may suspend but cannot initiate a bind.
    private var bindPreparationForTesting: (@Sendable () async -> Void)?
    private var policy: LANSharingPolicy
    private var trust: RemoteAccessStore?
    private var identity: DeviceTLSIdentity?
    private(set) var gateway: LANHostGateway?
    private var pairing: PairingCoordinator?
    private var started = false
    private var teardown: Task<Void, Never>?
    private var problem: String?

    private static let unauthorized = "LAN sharing enablement is not authorized in this build"

    init(host: PersistentTerminalHost, ownership: HostServiceOwnership, directory: URL,
         authorization: LANSharingAuthorization? = nil) {
        self.init(host: host, ownership: ownership, directory: directory,
                  authorization: authorization) { namespace in
            try DeviceIdentityStore.readHostEnrollment(directory: directory, namespace: namespace)
        }
    }

    /// The production live-binding proof: the exact numeric address must exist
    /// on the named interface right now. Durable `selectedBinding()` skips this
    /// because a restart may precede the interface; admission may not.
    static func productionValidateBinding(_ policy: LANSharingPolicy) throws {
        guard let interface = policy.interface, let address = policy.address else {
            throw LANTLSError.invalidBinding
        }
        _ = try LANListenerBinding(address: address, port: policy.port, interface: interface)
    }

    /// Isolated lifecycle tests inject the external identity boundary; enrollment policy,
    /// owner binding and the disabled-by-default decision stay on the production path.
    init(host: PersistentTerminalHost, ownership: HostServiceOwnership, directory: URL,
         authorization: LANSharingAuthorization? = nil,
         identityProvider: @escaping @Sendable (String) throws -> DeviceTLSIdentity,
         validateBinding: @escaping @Sendable (LANSharingPolicy) throws -> Void
            = LANSharingService.productionValidateBinding,
         listenerFactory: LANInboundListenerFactory? = nil) {
        self.host = host
        self.policyOwner = host.policy
        self.owner = HostReference(hostID: host.hostID, generation: host.generation)
        self.access = host.accessCoordinator
        self.stopGate = host.lanStopGate
        self.ownership = ownership
        self.directory = directory
        self.authorization = authorization
        self.policy = LANSharingPolicy(namespace: ownership.paths.namespace)
        self.identityProvider = identityProvider
        self.validateBinding = validateBinding
        self.listenerFactory = listenerFactory
    }

    /// Controlled interleaving seam after the exact attempt reservation. Inert in
    /// production; tests use it to hold one authorization before its first await.
    func setAuthorizationBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        authorizationBarrierForTesting = barrier
    }

    func setBindPreparationForTesting(_ prepare: (@Sendable () async -> Void)?) {
        bindPreparationForTesting = prepare
    }

    func start() async {
        guard !started, !stopGate.isClosed else { return }
        started = true
        // Dormant start has no administration caller to report a typed refusal to;
        // the visible `problem` already keeps the status honest.
        _ = await activate()
    }

    /// Trailing recovery detail for a lost inbound source, distinct from the
    /// disabled-by-default production listener reason.
    private static let listenerEnded = "LAN listener stopped accepting connections"

    /// The only durable reason a successful authorization leaves LAN access
    /// unavailable: this checkpoint never starts the external listener.
    private static let listenerOff = "LAN listener start is disabled in this build"

    /// Explicit local-owner authorization for this exact managed generation.
    ///
    /// Only the verified Unix owner route calls this. The selected numeric
    /// interface/address must match the durable enabled policy and the live
    /// interface table; the caller never supplies a stale endpoint, the
    /// directory's active pointer or an old singleton. The exact attempt is
    /// reserved before its first await, so an overlapping request cannot
    /// observe and report this attempt's store as its own success. The check
    /// is repeated before any namespace resource opens, and no listener is
    /// started here.
    func authorize(_ selection: LANSharingSelection,
                   owner: HostReference) async throws -> LANSharingStatus {
        guard !stopGate.isClosed, authorization == nil else {
            throw DeviceAdministrationError.unavailable
        }
        guard authorizationAttempt == nil else { throw DeviceAdministrationError.busy }
        let attempt = UUID()
        authorizationAttempt = attempt
        defer { if authorizationAttempt == attempt { authorizationAttempt = nil } }
        if let authorizationBarrierForTesting { await authorizationBarrierForTesting() }
        guard !stopGate.isClosed, authorizationAttempt == attempt else {
            throw DeviceAdministrationError.unavailable
        }
        try await verifyExecutingOwner()
        guard !stopGate.isClosed, authorizationAttempt == attempt else {
            throw DeviceAdministrationError.unavailable
        }
        guard let policyOwner, owner == self.owner else { throw RemoteControlAccessError.wrongOwner }
        let current = try LANSharingPolicyStore.readExisting(directory: directory,
                                                            namespace: policy.namespace)
        guard current.enabled, current.interface == selection.interface,
              current.address == selection.address else {
            throw DeviceAdministrationError.invalidSelection
        }
        // Validate the exact numeric selection against the live interface table.
        // Durable `selectedBinding()` intentionally skips this check because a
        // restart may precede the interface; an explicit authorization may not.
        try validateCurrentBinding(current)
        let candidate = LANSharingAuthorization(owner: self.owner,
                                                namespace: policy.namespace,
                                                build: policyOwner.build)
        if let failure = await activate(ActivationAttempt(authorization: candidate,
                                                          policy: current)) {
            throw failure
        }
        // Publish only this attempt's own completed admission. A stop or
        // superseding owner that resolved during the await leaves the attempt
        // reserved but unauthorized, and the deferred release keeps a later
        // explicit attempt possible.
        guard authorizationAttempt == attempt, !stopGate.isClosed,
              self.authorization == candidate, trust != nil, gateway != nil else {
            throw DeviceAdministrationError.unavailable
        }
        return status()
    }

    private struct ActivationAttempt {
        let authorization: LANSharingAuthorization
        let policy: LANSharingPolicy
    }

    private struct Admission {
        let store: RemoteAccessStore
        let gateway: LANHostGateway
        let pairing: PairingCoordinator
    }

    /// Runs one activation. Returns a typed refusal instead of publishing the
    /// attempt's authorization; dormant start ignores the result.
    private func activate(_ attempt: ActivationAttempt? = nil) async -> DeviceAdministrationError? {
        problem = nil
        do {
            // Eligibility is read-only: owner generation, original instance lock
            // and any existing policy file. A Host that is not explicitly opted in
            // must not create the namespace directory, inbound store or tenure.
            try await verifyExecutingOwner()
            guard !stopGate.isClosed, !stopGate.isClosing, let host else {
                return .unavailable
            }
            try ownership.validateOriginalIdentity()
            // A suspended authorization re-reads the durable policy and the live
            // numeric binding before store admission. A changed or vanished
            // selection never opens the namespace store or claims a tenure.
            let resolved: LANSharingPolicy
            if let attempt {
                let latest = try LANSharingPolicyStore.readExisting(
                    directory: directory, namespace: policy.namespace)
                guard latest == attempt.policy else { throw DeviceAdministrationError.invalidSelection }
                resolved = latest
            } else {
                resolved = try LANSharingPolicyStore.readExisting(
                    directory: directory, namespace: policy.namespace)
            }
            policy = resolved
            guard let authorization = attempt?.authorization ?? authorization else {
                // Startup without an authenticated local opt-in stays dormant.
                if policy.enabled { problem = Self.unauthorized }
                return nil
            }
            try validate(authorization)
            guard resolved.enabled, let binding = try resolved.selectedBinding() else { return nil }
            try requireFreshSelection(resolved)
            // A reopen may wait on Security I/O; it never renews or creates anything.
            let reopened = try identityProvider(resolved.namespace)
            try await verifyExecutingOwner()
            guard let admitted = try stopGate.admitOwnedStore({
                try ownership.validateOriginalIdentity()
            }, {
                let store = try RemoteAccessStore(directory: directory, expectedHostID: owner.hostID,
                                                  validateForLANWrite: {
                    try self.requireFreshSelection(resolved)
                })
                // This admission just bound the store to this Host under the gate.
                // Do not reopen that proof (and acquire a store lock) after registration.
                let gateway = LANHostGateway(owner: owner, trust: store, coordinator: access,
                                             source: host, allowsControl: false)
                let pairing = PairingCoordinator(identity: reopened, hostID: owner.hostID,
                                                 binding: binding, store: store)
                return (value: Admission(store: store, gateway: gateway, pairing: pairing), store: store)
            }) else { return .unavailable }
            trust = admitted.store
            identity = reopened
            gateway = admitted.gateway
            pairing = admitted.pairing
            self.authorization = authorization
            started = true
            if let listenerFactory {
                do {
                    try await bindInbound(policy: resolved, binding: binding,
                                          identity: reopened, admitted: admitted,
                                          factory: listenerFactory)
                } catch {
                    // Close what this attempt opened. The tenure is dropped fenced
                    // rather than certified clean, so a later open needs explicit
                    // local recovery; no admitted lane stays silently active.
                    await beginTeardown().value
                    throw error
                }
            }
            return nil
        } catch let error as DeviceAdministrationError {
            problem = String(describing: error)
            return error
        } catch {
            problem = String(describing: error)
            return .unavailable
        }
    }

    /// Preparation has no listener side effects. Once the synchronous bind
    /// returns, register the exact handle before awaiting publication so stop
    /// can close it even if the directory check is still pending.
    private func bindInbound(policy: LANSharingPolicy, binding: LANListenerBinding,
                             identity: DeviceTLSIdentity, admitted: Admission,
                             factory: LANInboundListenerFactory) async throws {
        if let bindPreparationForTesting { await bindPreparationForTesting() }
        try requireFreshSelection(policy)
        guard let policyOwner, gateway === admitted.gateway, listenerToken == nil else {
            throw DeviceAdministrationError.unavailable
        }
        let token = UUID()
        let created = try stopGate.initiateBind(for: admitted.store) {
            try factory(binding, policy, identity, owner, admitted.store, admitted.gateway)
        }
        listener = created
        listenerToken = token
        try requireFreshSelection(policy)
        let endpoint = created.boundEndpoint
        guard Self.isExactSelection(endpoint, binding) else {
            throw DeviceAdministrationError.invalidSelection
        }
        try await policyOwner.publishLANListener(endpoint, namespace: policy.namespace,
                                                 store: admitted.store, gate: stopGate)
        guard listenerToken == token, !stopGate.isClosed else {
            throw DeviceAdministrationError.unavailable
        }
        accepting = Task { [weak self] in
            while !Task.isCancelled {
                let channel: (any LANGatewayChannel)?
                do { channel = try await created.acceptNext() }
                catch { break }
                guard let channel else { break }
                guard let self else { await channel.close(); return }
                await self.accept(channel, token: token)
            }
            // A cancelled loop belongs to an intentional stop or rollback,
            // which already owns teardown. Any other end for this exact token
            // means the listener stopped accepting; retire it instead of
            // continuing to report an endpoint that can no longer admit.
            guard !Task.isCancelled, let self else { return }
            await self.listenerEnded(token: token)
        }
    }

    /// The listener's reported endpoint must be this exact local selection.
    /// For an IPv6 link-local address, `LANListenerBinding` fixes its local
    /// scope to the selected interface name, so that exact name is required.
    /// No numeric index translation is implemented or verified here; any other
    /// scope is refused rather than guessed at. Every non-link-local address has
    /// no scope, and address, kernel-allocated or durable port stay exact.
    private static func isExactSelection(_ endpoint: LANEndpoint,
                                         _ binding: LANListenerBinding) -> Bool {
        let expectedScope = endpoint.requiresScope ? binding.interface : nil
        return endpoint.address == binding.address
            && endpoint.port > 0
            && (binding.port.map { endpoint.port == $0 } ?? true)
            && endpoint.scope == expectedScope
    }

    /// Admitted inbound work is allowed only for the exact live activation and only
    /// through its owner-bound gateway. A closed gate, replaced activation or absent
    /// gateway closes the channel instead of dispatching any remote message.
    private func accept(_ channel: any LANGatewayChannel, token: UUID) async {
        guard token == listenerToken, let trust, stopGate.boundEndpoint(for: trust) != nil,
              let gateway else {
            await channel.close()
            return
        }
        await gateway.accept(channel)
    }

    /// EOF may retire only its own listener. Stop joins the same teardown.
    private func listenerEnded(token: UUID) {
        guard token == listenerToken, !stopGate.isClosed else { return }
        problem = Self.listenerEnded
        accepting = nil
        _ = beginTeardown()
    }

    /// Re-prove the original lock and selection inside admission, including
    /// after the enrollment lock and at the durable tenure replacement.
    private func requireFreshSelection(_ expected: LANSharingPolicy) throws {
        guard !stopGate.isClosing else { throw DeviceAdministrationError.unavailable }
        let current = try LANSharingPolicyStore.readExisting(directory: directory,
                                                            namespace: expected.namespace)
        guard current == expected, current.enabled else {
            throw DeviceAdministrationError.invalidSelection
        }
        try validateCurrentBinding(current)
        try ownership.validateOriginalIdentity()
        guard !stopGate.isClosing else { throw DeviceAdministrationError.unavailable }
    }

    /// Runs the live numeric-address proof, keeping a vanished interface a typed
    /// availability refusal rather than a stale selection.
    private func validateCurrentBinding(_ policy: LANSharingPolicy) throws {
        do { try validateBinding(policy) }
        catch { throw DeviceAdministrationError.unavailable }
    }

    nonisolated func fenceInboundAdmission() {
        stopGate.closeWhen { true }
    }

    func stop() async {
        if !stopGate.isClosed { fenceInboundAdmission() }
        await beginTeardown().value
    }

    /// Clear availability, fence the exact store and register cleanup without
    /// suspending. Do not certify the tenure clean or rebind after this teardown.
    private func beginTeardown() -> Task<Void, Never> {
        if let teardown { return teardown }
        accepting?.cancel()
        accepting = nil
        listenerToken = nil
        let closing = listener
        listener = nil
        let closingGateway = gateway
        gateway = nil
        let closingPairing = pairing
        pairing = nil
        identity = nil
        if let trust { stopGate.refuseStoreAdmission(trust) }
        trust = nil
        let task = Task { [access] in
            await access.disableRemoteSharing()
            await closingGateway?.stop()
            await closingPairing?.cancel()
            await closing?.stop()
        }
        teardown = task
        return task
    }

    func status() -> LANSharingStatus {
        // Production still opens no listener and reports that honestly. A bound
        // injected listener is the only source that may report an exact endpoint.
        let availability: DeviceAccessAvailability
        let detail: String?
        let boundEndpoint = trust.flatMap { stopGate.boundEndpoint(for: $0) }
        if let problem {
            availability = .unavailable
            detail = problem
        } else if authorization == nil || !policy.enabled {
            availability = .disabled
            detail = nil
        } else if boundEndpoint == nil {
            availability = .unavailable
            detail = Self.listenerOff
        } else {
            availability = .available
            detail = nil
        }
        return LANSharingStatus(enabled: boundEndpoint != nil, interface: policy.interface,
                                address: policy.address, port: policy.port,
                                boundEndpoint: boundEndpoint, deviceID: identity?.deviceID,
                                availability: availability, problem: detail)
    }

    /// The opened tenure, for isolated lifecycle tests that must seed synthetic
    /// trust after start. Never exposed outside the module.
    func trustForTesting() -> RemoteAccessStore? { trust }

    private func verifyExecutingOwner() async throws {
        guard let policyOwner, policyOwner.reference == owner,
              ownership.paths.managedBuild == policyOwner.build else {
            throw HostLifecycleIssue.wrongOwner
        }
        try await policyOwner.verifyExecutingGeneration(namespace: ownership.paths.namespace)
    }

    private func validate(_ authorization: LANSharingAuthorization) throws {
        guard let policyOwner, policyOwner.reference == owner,
              authorization.owner == owner,
              authorization.namespace == policy.namespace,
              authorization.build == policyOwner.build else {
            throw HostLifecycleIssue.wrongOwner
        }
    }
}
#endif
