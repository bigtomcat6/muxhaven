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
                didClose = true
            }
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
/// stop gate. Returning a listener grants no authority; the service repeats the
/// owner, opt-in and live numeric proof after the await before publishing it.
/// A factory must not retain a listener when it throws; production never
/// supplies this seam, so no external listener is created there.
typealias LANInboundListenerFactory = @Sendable (
    _ binding: LANListenerBinding,
    _ policy: LANSharingPolicy,
    _ identity: DeviceTLSIdentity,
    _ owner: HostReference,
    _ trust: RemoteAccessStore,
    _ gateway: LANHostGateway
) async throws -> any LANInboundListener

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
    private var policy: LANSharingPolicy
    private var trust: RemoteAccessStore?
    private var identity: DeviceTLSIdentity?
    private(set) var gateway: LANHostGateway?
    private var pairing: PairingCoordinator?
    private var started = false
    private var stopTask: Task<Void, Never>?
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

    func start() async {
        guard !started, !stopGate.isClosed else { return }
        started = true
        // Dormant start has no administration caller to report a typed refusal to;
        // the visible `problem` already keeps the status honest.
        _ = await activate()
    }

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
                    await rollbackAdmission(admitted)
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

    /// Opens the one accepted activation's inbound source. This checkpoint still
    /// never opens a listener in production (`listenerFactory == nil`); only a test
    /// supplies a deterministic in-memory source. The factory runs after the
    /// owner-bound store and view-only gateway exist, and its result is published
    /// only if this exact activation is still live. Every accepted channel is
    /// handed to that same gateway; nothing else may serve a remote peer.
    private func bindInbound(policy: LANSharingPolicy, binding: LANListenerBinding,
                             identity: DeviceTLSIdentity, admitted: Admission,
                             factory: LANInboundListenerFactory) async throws {
        // Refuse before invoking any external bind if this activation was already
        // stopped or replaced in the await window preceding this call. No listener
        // is opened after the synchronous stop fence.
        guard !stopGate.isClosed, !stopGate.isClosing,
              let currentGateway = gateway, currentGateway === admitted.gateway else {
            throw DeviceAdministrationError.unavailable
        }
        let token = UUID()
        let created: any LANInboundListener
        do {
            created = try await factory(binding, policy, identity, owner,
                                        admitted.store, admitted.gateway)
        } catch {
            // No listener was handed back, so there is nothing to close.
            throw DeviceAdministrationError.unavailable
        }
        // A stop, replaced activation or vanished opt-in during the factory's await
        // owns the outcome: the just-created listener is closed before this attempt
        // reports refusal, so no unproven lane stays active. The listener must also
        // prove the same exact numeric selection it was handed; a different address,
        // missing port or unresolved link-local scope is a stale/broadened bind.
        guard !stopGate.isClosed, !stopGate.isClosing, listenerToken == nil,
              let gateway, gateway === admitted.gateway,
              created.boundEndpoint.address == binding.address,
              created.boundEndpoint.port > 0,
              binding.port.map({ created.boundEndpoint.port == $0 }) ?? true,
              !created.boundEndpoint.requiresScope || created.boundEndpoint.scope != nil else {
            await created.stop()
            throw stopGate.isClosed || stopGate.isClosing
                ? DeviceAdministrationError.unavailable
                : DeviceAdministrationError.invalidSelection
        }
        do {
            // The proof is repeated after the await, before any channel is accepted:
            // durable opt-in, original owner lock and the exact live numeric address.
            try requireFreshSelection(policy)
        } catch {
            await created.stop()
            throw error
        }
        listener = created
        listenerToken = token
        accepting = Task { [weak self] in
            while !Task.isCancelled {
                let channel: (any LANGatewayChannel)?
                do { channel = try await created.acceptNext() }
                catch { break }
                guard let channel else { break }
                guard let self else { await channel.close(); break }
                await self.accept(channel, token: token)
            }
        }
    }

    /// Admitted inbound work is allowed only for the exact live activation and only
    /// through its owner-bound gateway. A closed gate, replaced activation or absent
    /// gateway closes the channel instead of dispatching any remote message.
    private func accept(_ channel: any LANGatewayChannel, token: UUID) async {
        guard token == listenerToken, !stopGate.isClosed, !stopGate.isClosing,
              let gateway, self.gateway === gateway else {
            await channel.close()
            return
        }
        await gateway.accept(channel)
    }

    /// Closes the resources a refused bind opened while this attempt still owns
    /// them. A concurrent stop owns teardown and the guard leaves it untouched. The
    /// store handle is dropped fenced, never certified clean by a failed startup.
    private func rollbackAdmission(_ admitted: Admission) async {
        guard let gateway, gateway === admitted.gateway else { return }
        accepting?.cancel()
        accepting = nil
        listenerToken = nil
        let closing = listener
        listener = nil
        await access.disableRemoteSharing()
        await admitted.gateway.stop()
        await admitted.pairing.cancel()
        await closing?.stop()
        self.gateway = nil
        pairing = nil
        identity = nil
        trust = nil
        // Keep the accepted authorization and started mark: this exact activation
        // stays unbound until an explicit stop. A retry must not reopen a tenure
        // that was already admitted and dropped dirty.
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
        if let stopTask { await stopTask.value; return }
        fenceInboundAdmission()
        let task = Task { await self.finishStop() }
        stopTask = task
        await task.value
    }

    private func finishStop() async {
        // The synchronous fence already refuses new admission. A bind that is still
        // suspended at the injected factory cannot publish its listener: the bind
        // guard rechecks the fence and closes that late-created listener itself. Stop
        // never waits unboundedly for an external bind to hand back a handle.
        accepting?.cancel()
        accepting = nil
        listenerToken = nil
        let closing = listener
        listener = nil
        await access.disableRemoteSharing()
        await gateway?.stop()
        await pairing?.cancel()
        await closing?.stop()
        gateway = nil
        pairing = nil
        identity = nil
        // The runtime lock doesn't exclude directory publication through a
        // clean checkpoint. Drop this fenced handle without certifying a clean
        // handoff; a later owner would need explicit local recovery.
        trust = nil
    }

    func status() -> LANSharingStatus {
        // Production still opens no listener and reports that honestly. A bound
        // injected listener is the only source that may report an exact endpoint.
        let availability: DeviceAccessAvailability
        let detail: String?
        let boundEndpoint = listener?.boundEndpoint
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
