#if os(macOS)
import Foundation
import Synchronization
import MuxHavenCore

/// Exact local enablement for one managed owner generation. Only an
/// authenticated local-owner decision may produce this value; this checkpoint
/// has no such caller, so the production service stays dormant and never opens
/// the namespace inbound store merely because a managed Host started.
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
    /// cannot start an identity write or store activation once the fence has
    /// been requested. A refused commit lowers it again.
    private let closing = Mutex(0)
    private let access: HostAccessCoordinator

    init(access: HostAccessCoordinator) { self.access = access }

    var isClosed: Bool { state.withLock { $0.closed } }
    /// A stop or retirement attempt has been requested. The exact commit may
    /// still be refused; until it resolves, new identity/store writes wait.
    var isClosing: Bool { closing.withLock { $0 > 0 } }

    /// Runs one owned identity/store admission and registers the resulting
    /// store, all under the same mutex a durable stop/retirement commit takes.
    /// The exact ownership proof runs immediately before the mutating closure; a
    /// requested or committed stop refuses before it. `closeWhen` therefore
    /// either wins entirely before this section or waits for it, so an identity
    /// renewal or store write can never persist after the commit. `nil` means
    /// the gate refused and nothing was written.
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
    /// admission already suspended before its identity/store mutation sees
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
            // The background Host only reopens an identity that already exists; it
            // never creates one. The enrollment-creation branch is therefore
            // unreachable here and the conservative closure only refuses to treat
            // an absent enrollment as fresh.
            try DeviceIdentityStore.loadHostEnrollment(directory: directory, namespace: namespace,
                                                       hasPairedRecords: { _ in true })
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
            = LANSharingService.productionValidateBinding) {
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
        // The identity load and its possible same-key renewal run only after the
        // fresh policy and live-binding proof inside `activate`, so a failed
        // authorization never persists key material or opens a trust tenure.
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
        let identity: DeviceTLSIdentity
        let binding: LANListenerBinding
        let store: RemoteAccessStore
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
                // No authenticated local enablement caller exists in this build.
                // Remain dormant instead of opening or transferring any existing
                // namespace binding.
                if policy.enabled { problem = Self.unauthorized }
                return nil
            }
            try validate(authorization)
            guard policy.enabled, (try policy.selectedBinding()) != nil else { return nil }
            try validateCurrentBinding(policy)
            // Refuse Developer ID / unavailable enrollment before opening the
            // inbound store, so a refused identity leaves no dirty tenure behind.
            // One held proof covers the identity reopen (including same-key
            // certificate renewal), the store activation and its stop-gate
            // registration: a durable stop or retirement commit either happens
            // entirely before this section or waits for it, so none of these
            // writes can land under stale ownership. The durable selection is
            // re-read before identity work and again after it returns,
            // immediately before the store writes.
            guard let admitted = try stopGate.admitOwnedStore({
                try ownership.validateOriginalIdentity()
                try requireFreshSelection()
            }, {
                let reopened = try identityProvider(policy.namespace)
                try requireFreshSelection()
                let store = try RemoteAccessStore(directory: directory,
                                                  expectedHostID: owner.hostID)
                guard !store.requiresRecovery else { throw RemoteAccessStoreError.recoveryRequired }
                try store.verifyOwner(owner.hostID)
                guard let binding = try policy.selectedBinding() else {
                    throw DeviceAdministrationError.invalidSelection
                }
                return (value: Admission(identity: reopened, binding: binding, store: store),
                        store: store)
            }) else { return .unavailable }
            let createdGateway = try LANHostGateway(host: host, trust: admitted.store)
            let createdPairing = PairingCoordinator(identity: admitted.identity,
                                                    hostID: owner.hostID,
                                                    binding: admitted.binding,
                                                    store: admitted.store)
            trust = admitted.store
            identity = admitted.identity
            gateway = createdGateway
            pairing = createdPairing
            self.authorization = authorization
            started = true
            return nil
        } catch let error as DeviceAdministrationError {
            problem = String(describing: error)
            return error
        } catch {
            problem = String(describing: error)
            return .unavailable
        }
    }

    /// Fresh durable enabled policy and exact live numeric binding, re-proved
    /// synchronously immediately before identity work and store admission. A
    /// changed, disabled or vanished selection is a typed refusal that writes
    /// no store or tenure.
    private func requireFreshSelection() throws {
        let current = try LANSharingPolicyStore.readExisting(directory: directory,
                                                            namespace: policy.namespace)
        guard current == policy, current.enabled,
              (try current.selectedBinding()) != nil else {
            throw DeviceAdministrationError.invalidSelection
        }
        try validateCurrentBinding(current)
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
        await access.disableRemoteSharing()
        await gateway?.stop()
        await pairing?.cancel()
        gateway = nil
        pairing = nil
        identity = nil
        // The runtime lock doesn't exclude directory publication through a
        // clean checkpoint. Drop this fenced handle without certifying a clean
        // handoff; a later owner would need explicit local recovery.
        trust = nil
    }

    func status() -> LANSharingStatus {
        // `enabled` stays false: this checkpoint opens no listener. A missing
        // durable opt-in remains disabled even when an authorization object is
        // present; only a completed authorization reports the listener-off
        // reason honestly instead of fabricating availability.
        let availability: DeviceAccessAvailability
        let detail: String?
        if let problem {
            availability = .unavailable
            detail = problem
        } else if authorization == nil || !policy.enabled {
            availability = .disabled
            detail = nil
        } else {
            availability = .unavailable
            detail = Self.listenerOff
        }
        return LANSharingStatus(enabled: false, interface: policy.interface, address: policy.address,
                                port: policy.port, boundEndpoint: nil, deviceID: identity?.deviceID,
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
