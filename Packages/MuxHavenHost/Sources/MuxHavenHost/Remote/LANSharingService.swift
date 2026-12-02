#if os(macOS)
import Foundation
import MuxHavenCore

/// One managed generation's inbound resources. No listener or pairing invitation
/// is started until a separate, authenticated owner opt-in is wired.
actor LANSharingService {
    private weak var host: PersistentTerminalHost?
    private let policyOwner: ManagedHostPolicy?
    private let owner: HostReference
    private let access: HostAccessCoordinator
    private let ownership: HostServiceOwnership
    private let directory: URL
    private let identityProvider: @Sendable (String, RemoteAccessStore) throws -> DeviceTLSIdentity
    private var policy: LANSharingPolicy
    private var trust: RemoteAccessStore?
    private var identity: DeviceTLSIdentity?
    private(set) var gateway: LANHostGateway?
    private var pairing: PairingCoordinator?
    private var started = false
    private var stopTask: Task<Void, Never>?
    private var problem: String?

    init(host: PersistentTerminalHost, ownership: HostServiceOwnership, directory: URL) {
        self.init(host: host, ownership: ownership, directory: directory) { namespace, trust in
            try DeviceIdentityStore.loadHostEnrollment(directory: directory, namespace: namespace,
                hasPairedRecords: { _ in try trust.hasPairedRecords() })
        }
    }

    /// Isolated lifecycle tests inject the external identity boundary; enrollment policy,
    /// owner binding and the disabled-by-default decision stay on the production path.
    init(host: PersistentTerminalHost, ownership: HostServiceOwnership, directory: URL,
         identityProvider: @escaping @Sendable (String, RemoteAccessStore) throws -> DeviceTLSIdentity) {
        self.host = host
        self.policyOwner = host.policy
        self.owner = HostReference(hostID: host.hostID, generation: host.generation)
        self.access = host.accessCoordinator
        self.ownership = ownership
        self.directory = directory
        self.policy = LANSharingPolicy(namespace: ownership.paths.namespace)
        self.identityProvider = identityProvider
    }

    func start() async {
        guard !started, stopTask == nil else { return }
        started = true
        do {
            try await verifyExecutingOwner()
            guard stopTask == nil, let host else { return }
            try ownership.validateOriginalIdentity()
            let store = try LANSharingPolicyStore(directory: directory, namespace: policy.namespace)
            policy = try store.read()
            let bound = try RemoteAccessStore(directory: directory, expectedHostID: owner.hostID)
            guard !bound.requiresRecovery else { throw RemoteAccessStoreError.recoveryRequired }
            try bound.verifyOwner(owner.hostID)
            trust = bound
            let reopened = try identityProvider(policy.namespace, bound)
            identity = reopened
            gateway = try LANHostGateway(host: host, trust: bound)
            if policy.enabled, let binding = try policy.selectedBinding() {
                pairing = PairingCoordinator(identity: reopened, hostID: owner.hostID,
                                             binding: binding, store: bound)
                problem = "LAN sharing enablement is not authorized in this build"
            }
        } catch {
            problem = String(describing: error)
        }
    }

    func stop() async {
        if let stopTask { await stopTask.value; return }
        trust?.closeInboundAdmission()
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
        defer { trust = nil }
        do {
            if let trust, !trust.isShutDown, !trust.requiresRecovery {
                try await verifyExecutingOwner()
                try ownership.validateOriginalIdentity()
                try trust.cleanShutdown(hostID: owner.hostID)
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

    private func verifyExecutingOwner() async throws {
        guard let policyOwner, policyOwner.reference == owner,
              ownership.paths.managedBuild == policyOwner.build else {
            throw HostLifecycleIssue.wrongOwner
        }
        try await policyOwner.verifyExecutingGeneration(namespace: ownership.paths.namespace)
    }
}
#endif
