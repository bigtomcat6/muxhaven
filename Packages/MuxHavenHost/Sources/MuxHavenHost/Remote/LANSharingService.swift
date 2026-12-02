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
    private let access: HostAccessCoordinator

    init(access: HostAccessCoordinator) { self.access = access }

    var isClosed: Bool { state.withLock { $0.closed } }

    func openStore(_ open: () throws -> RemoteAccessStore) rethrows -> RemoteAccessStore? {
        try state.withLock { state in
            guard !state.closed, state.store == nil else { return nil }
            let store = try open()
            state.store = store
            return store
        }
    }

    /// Hold the existing peer-effect locks through the commit, in the same
    /// order as frame and input admission (store, then coordinator). Refusal
    /// leaves both gates unchanged; successful closure cannot be reversed.
    func closeWhen(_ committed: () -> Bool) {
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
            }
        }
    }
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
    private let identityProvider: @Sendable (String) throws -> DeviceTLSIdentity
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

    /// Isolated lifecycle tests inject the external identity boundary; enrollment policy,
    /// owner binding and the disabled-by-default decision stay on the production path.
    init(host: PersistentTerminalHost, ownership: HostServiceOwnership, directory: URL,
         authorization: LANSharingAuthorization? = nil,
         identityProvider: @escaping @Sendable (String) throws -> DeviceTLSIdentity) {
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
    }

    func start() async {
        guard !started, !stopGate.isClosed else { return }
        started = true
        await activate()
    }

    /// The only durable reason a successful authorization leaves LAN access
    /// unavailable: this checkpoint never starts the external listener.
    private static let listenerOff = "LAN listener start is disabled in this build"

    /// Explicit local-owner authorization for this exact managed generation.
    ///
    /// Only the verified Unix owner route calls this. The selected numeric
    /// interface/address must match the durable enabled policy and the live
    /// interface table; the caller never supplies a stale endpoint, the
    /// directory's active pointer or an old singleton. The check is repeated
    /// before any namespace resource opens, and no listener is started here.
    func authorize(_ selection: LANSharingSelection,
                   owner: HostReference) async throws -> LANSharingStatus {
        guard !stopGate.isClosed, authorization == nil else {
            throw DeviceAdministrationError.unavailable
        }
        try await verifyExecutingOwner()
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
        _ = try LANListenerBinding(address: selection.address, port: current.port,
                                   interface: selection.interface)
        let reopened: DeviceTLSIdentity
        do { reopened = try identityProvider(policy.namespace) }
        catch {
            // Missing/untrusted identity is an availability failure, never a
            // fabricated or downgraded authorization. Report the typed refusal
            // and keep the reason visible in status without opening any store.
            problem = String(describing: error)
            throw DeviceAdministrationError.unavailable
        }
        policy = current
        authorization = LANSharingAuthorization(owner: self.owner,
                                                namespace: policy.namespace,
                                                build: policyOwner.build)
        started = true
        await activate(preflight: (current, reopened))
        guard problem == nil, trust != nil, gateway != nil else {
            throw DeviceAdministrationError.unavailable
        }
        return status()
    }

    private func activate(preflight: (policy: LANSharingPolicy,
                                      identity: DeviceTLSIdentity)? = nil) async {
        problem = nil
        do {
            // Eligibility is read-only: owner generation, original instance lock
            // and any existing policy file. A Host that is not explicitly opted in
            // must not create the namespace directory, inbound store or tenure.
            try await verifyExecutingOwner()
            guard !stopGate.isClosed, let host else { return }
            try ownership.validateOriginalIdentity()
            let resolved = try preflight?.policy ?? LANSharingPolicyStore.readExisting(
                directory: directory, namespace: policy.namespace)
            policy = resolved
            guard let authorization else {
                // No authenticated local enablement caller exists in this build.
                // Remain dormant instead of opening or transferring any existing
                // namespace binding.
                if policy.enabled { problem = Self.unauthorized }
                return
            }
            try validate(authorization)
            guard policy.enabled, let binding = try policy.selectedBinding() else { return }
            // Refuse Developer ID / unavailable enrollment before opening the
            // inbound store, so a refused identity leaves no dirty tenure behind.
            let reopened = try preflight?.identity ?? identityProvider(policy.namespace)
            guard let bound = try stopGate.openStore({
                try ownership.validateOriginalIdentity()
                let store = try RemoteAccessStore(directory: directory, expectedHostID: owner.hostID)
                guard !store.requiresRecovery else { throw RemoteAccessStoreError.recoveryRequired }
                try store.verifyOwner(owner.hostID)
                return store
            }) else { return }
            trust = bound
            identity = reopened
            gateway = try LANHostGateway(host: host, trust: bound)
            pairing = PairingCoordinator(identity: reopened, hostID: owner.hostID,
                                         binding: binding, store: bound)
        } catch {
            problem = String(describing: error)
        }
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
