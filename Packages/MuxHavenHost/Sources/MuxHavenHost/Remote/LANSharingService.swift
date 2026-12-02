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

/// One managed generation's inbound resources. No listener, pairing invitation
/// or namespace inbound store is opened until a separate, authenticated owner
/// opt-in supplies `LANSharingAuthorization` for this exact Host generation.
actor LANSharingService {
    /// The opened store, published out of actor state so a committed Host stop can
    /// close LAN inbound admission synchronously, before any awaited teardown.
    /// Invariant: this mirror holds the store exactly while `trust` is opened and
    /// not yet shut down, and both are written together on the actor. It grants no
    /// authority by itself; a nil or closed store makes the fence a no-op.
    private nonisolated let admission = Mutex<RemoteAccessStore?>(nil)

    private weak var host: PersistentTerminalHost?
    private let policyOwner: ManagedHostPolicy?
    private let owner: HostReference
    private let access: HostAccessCoordinator
    private let ownership: HostServiceOwnership
    private let directory: URL
    private let authorization: LANSharingAuthorization?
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
        self.ownership = ownership
        self.directory = directory
        self.authorization = authorization
        self.policy = LANSharingPolicy(namespace: ownership.paths.namespace)
        self.identityProvider = identityProvider
    }

    func start() async {
        guard !started, stopTask == nil else { return }
        started = true
        do {
            // Eligibility is read-only: owner generation, original instance lock
            // and any existing policy file. A Host that is not explicitly opted in
            // must not create the namespace directory, inbound store or tenure.
            try await verifyExecutingOwner()
            guard stopTask == nil, let host else { return }
            try ownership.validateOriginalIdentity()
            policy = try LANSharingPolicyStore.readExisting(directory: directory,
                                                            namespace: policy.namespace)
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
            let reopened = try identityProvider(policy.namespace)
            let bound = try RemoteAccessStore(directory: directory, expectedHostID: owner.hostID)
            guard !bound.requiresRecovery else { throw RemoteAccessStoreError.recoveryRequired }
            try bound.verifyOwner(owner.hostID)
            trust = bound
            admission.withLock { $0 = bound }
            identity = reopened
            gateway = try LANHostGateway(host: host, trust: bound)
            pairing = PairingCoordinator(identity: reopened, hostID: owner.hostID,
                                         binding: binding, store: bound)
        } catch {
            problem = String(describing: error)
        }
    }

    /// Synchronous stop fence for a committed Host stop. Closes the coordinator's
    /// remote-view gate and the opened store's inbound admission without an await,
    /// so no peer can start a read, capture a screen or write a frame after the stop
    /// has committed. Safe to call more than once.
    nonisolated func fenceInboundAdmission() {
        admission.withLock { $0?.closeInboundAdmission() }
    }

    func stop() async {
        if let stopTask { await stopTask.value; return }
        await fenceAdmission()
        let task = Task { await self.finishStop() }
        stopTask = task
        await task.value
    }

    /// Actor-side fence: the synchronous store barrier plus the coordinator gate.
    private func fenceAdmission() async {
        fenceInboundAdmission()
        access.fenceRemoteAdmission()
    }

    private func finishStop() async {
        await access.disableRemoteSharing()
        await gateway?.stop()
        await pairing?.cancel()
        gateway = nil
        pairing = nil
        identity = nil
        defer {
            trust = nil
            admission.withLock { $0 = nil }
        }
        do {
            if let trust, !trust.isShutDown, !trust.requiresRecovery {
                // Sample the published generation first. The clean write then
                // revalidates the exact original instance lock while the store
                // lock is held: every managed owner must hold that same lock
                // before publishing a new executing generation, so no successor
                // can publish between this sample and the checkpoint commit. A
                // replaced or released lock fails the write and leaves tenure
                // dirty instead of claiming a clean shutdown.
                try await verifyExecutingOwner()
                try trust.cleanShutdown(hostID: owner.hostID) {
                    try ownership.validateOriginalIdentity()
                }
            }
        } catch {
            problem = String(describing: error)
        }
    }

    func status() -> LANSharingStatus {
        LANSharingStatus(enabled: false, interface: policy.interface, address: policy.address,
                         port: policy.port, boundEndpoint: nil, deviceID: identity?.deviceID,
                         availability: problem == nil ? .disabled : .unavailable,
                         problem: problem)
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
