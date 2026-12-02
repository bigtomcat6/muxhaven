#if os(macOS)
import Darwin
import Foundation
import ServiceManagement
import MuxHavenCore
import MuxHavenHost

enum HostNamespaceBindingError: Error, Equatable, Sendable {
    /// Both namespaces are supported but the desktop and support app disagree.
    case mixed
    /// A missing or unsupported deployment identity. It is never treated as the
    /// production namespace by default.
    case unsupported
}

/// The production composition used by the app delegate. The host resolves the
/// durable selection lazily, but the controller and coordinator are the same
/// instances used by its facade so no second directory writer or service path
/// is invented by the UI.
struct BackgroundHostComposition {
    let host: any TerminalHost
    let lifecycle: HostLifecycleController?
    let upgrades: HostRecordUpgradeCoordinator?
    let preferences: PreferencesStore
}

/// Registration is owned by the GUI; launchd owns the independent PTY process.
@MainActor
enum BackgroundHostService {
    nonisolated static let plistName = "MuxHavenHost.plist"
    private(set) static var isRefreshing = false

    /// Installed only after the support candidate has been authenticated. A nil
    /// value means the app is still on its non-persistent placeholder model.
    private(set) static var sharedComposition: BackgroundHostComposition?

    static func install(_ composition: BackgroundHostComposition) {
        sharedComposition = composition
    }

    /// The authenticated namespace is the only authority for an owned
    /// preference location.
    static func preferencesStore(authenticatedNamespace: String,
                                 applicationSupport: URL) -> PreferencesStore {
        if authenticatedNamespace == HostDeploymentNamespace.production {
            return PreferencesStore.applicationStore(in: applicationSupport)
        }
        return PreferencesStore(directory: applicationSupport
            .appendingPathComponent("MuxHaven/Instances/\(authenticatedNamespace)",
                                    isDirectory: true))
    }

    static func demoPreferencesStore() -> PreferencesStore {
        PreferencesStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("MuxHavenDemo", isDirectory: true))
    }

    nonisolated static func validateNamespaceBinding(desktopBundleIdentifier: String,
                                                    candidateNamespace: String) throws -> String {
        guard HostDeploymentNamespace.isSupported(desktopBundleIdentifier),
              HostDeploymentNamespace.isSupported(candidateNamespace) else {
            throw HostNamespaceBindingError.unsupported
        }
        guard desktopBundleIdentifier == candidateNamespace else {
            throw HostNamespaceBindingError.mixed
        }
        return desktopBundleIdentifier
    }

    static func ensureRunning() async throws {
        guard !isRefreshing else { throw TerminalHostError.launchFailed("The background Host is being updated") }
        guard let controller = sharedComposition?.lifecycle else {
            throw TerminalHostError.launchFailed("The bundled background Host identity is unavailable")
        }
        try await ensureRunning(using: controller)
    }

    /// The tested production connection path. One bounded reconciliation pass
    /// runs before the existing selection/start policy; a storage or authority
    /// failure blocks both retirement continuation and service start.
    static func ensureRunning(using controller: HostLifecycleController) async throws {
        guard !isRefreshing else { throw TerminalHostError.launchFailed("The background Host is being updated") }
        try await ensureSelectedHost(using: controller)
    }

    nonisolated private static func ensureSelectedHost(
        using controller: HostLifecycleController
    ) async throws {
        // Recovery/observation must complete before the bundled candidate is
        // evaluated, but guarded cleanup runs after activation. A retirement
        // pass first could delete the only verified target while the adopted
        // directory still has no active owner.
        let reconciliation = await controller.reconcileBeforeCandidateActivation()
        try enforceReconciliation(reconciliation)
        // A durably adopted desktop evaluates its bundled candidate before the
        // ordinary selected-start switch. A failed candidate leaves the current
        // owner active; the connection/UI reports the required explicit choice.
        let activation = await controller.activateBundledCandidate()
        let completed = await controller.retireAfterCandidateActivation(
            resuming: reconciliation)
        try enforceReconciliation(completed)
        if let issue = await controller.activeOwnerIssue() { throw issue }
        switch await controller.hostSelection() {
        case .legacy:
            // Compatibility display only: RemoteTerminalHost independently refuses
            // lifecycle/transfer requests the old Host does not advertise.
            try await controller.ensureSelectedHostRunning()
        case .adoptionPending:
            throw TerminalHostError.launchFailed("Legacy Host adoption is in progress. The old singleton will not be restarted.")
        case .managedBootstrap:
            // The verified clean bootstrap has no active owner. Candidate
            // activation above is its only start authority, and its typed
            // fault is reported separately from namespace authentication.
            if case .failed(_, let issue) = activation {
                throw TerminalHostError.launchFailed(Strings.hostLifecycleIssue(issue))
            }
            if case .approvalRequired = activation {
                throw TerminalHostError.launchFailed(Strings.hostCandidateApproval)
            }
            throw TerminalHostError.launchFailed(Strings.hostLifecycleIssue(.unavailable))
        case .managed(let runtime, _, _):
            // The selected owner's own unresolved evidence blocks its start, but
            // an unrelated owner's issue does not. Global storage/authority
            // failures were already thrown by the reconciliation above.
            if let report = await controller.lastReconciliation(),
               let issue = report.ownerIssues[runtime.hostID] {
                throw issue
            }
            // The candidate readiness path already performed the exact
            // publication/service/handshake boundary before activation. A
            // same-key or ordinary selected start still uses the owning
            // registration boundary; the old singleton is never revived.
            if case .activated = activation { return }
            try await controller.ensureSelectedHostRunning()
        case .blocked(let issue):
            throw TerminalHostError.launchFailed(Strings.hostLifecycleIssue(issue))
        }
    }

    /// Reconciliation-only entry for an already-listening Host. It cannot
    /// invoke selection, registration or service-start policy. The typed report
    /// remains owned by the controller so two windows and two suites cannot
    /// overwrite one another through a process-wide mirror.
    static func reconcileConnection(using controller: HostLifecycleController) async throws {
        guard !isRefreshing else { throw TerminalHostError.launchFailed("The background Host is being updated") }
        try await reconcileConnectionOnly(using: controller)
    }

    /// Owner-qualified connection reconciliation. The owner identity is
    /// available before a healthy peer's channel is published, so a failure that
    /// belongs to another owner never closes this connection.
    static func reconcileConnection(using controller: HostLifecycleController,
                                    owner: UUID) async throws {
        guard !isRefreshing else { throw TerminalHostError.launchFailed("The background Host is being updated") }
        try await reconcileConnectionOnly(using: controller, owner: owner)
    }

    nonisolated private static func reconcileConnectionOnly(
        using controller: HostLifecycleController, owner: UUID? = nil
    ) async throws {
        let reconciliation = await controller.reconcileOnConnection()
        try enforceReconciliation(reconciliation, owner: owner)
    }

    /// A storage/authority failure blocks retirement continuation and every
    /// selection/start. An owner-scoped failure only blocks that owner's
    /// connection; callers without an owner keep the historical behavior.
    nonisolated private static func enforceReconciliation(
        _ reconciliation: HostLifecycleReconciliation, owner: UUID? = nil
    ) throws {
        let blocking = reconciliation.issues + (owner.flatMap {
            reconciliation.ownerIssues[$0].map { [$0] }
        } ?? [])
        guard blocking.isEmpty else {
            let reasons = blocking.map(Strings.hostLifecycleIssue).joined(separator: ",")
            throw TerminalHostError.launchFailed(
                "The background Host lifecycle is blocked: \(reasons)")
        }
    }

    // MARK: - Composition

    private static var supportBundleURL: URL? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Helpers/MuxHavenHostRuntime.app", isDirectory: true)
    }

    /// Production bootstrap. Nothing in the personal namespace is opened until
    /// the bundled support candidate has passed the existing authenticated,
    /// non-publishing inspection and namespace binding.
    static func prepareComposition() async throws -> BackgroundHostComposition {
        guard let desktopNamespace = Bundle.main.bundleIdentifier,
              HostDeploymentNamespace.isSupported(desktopNamespace),
              let supportBundle = supportBundleURL else {
            throw HostNamespaceBindingError.unsupported
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
        let cacheRoot = try HostServicePaths.cacheRoot()
        let deployment = HostRuntimeDeployment(
            baseDirectory: support.appendingPathComponent("MuxHaven", isDirectory: true),
            servicePaths: { runtime in
                // Retirement proof covers the durable endpoint and any
                // pre-upgrade temporary endpoint for this exact build, without
                // creating a missing original lock.
                guard let endpoints = try HostServicePaths.managedExistingEndpoints(
                    namespace: runtime.namespace, build: runtime.key,
                    cacheRoot: cacheRoot) else {
                    throw HostServiceOwnershipError.missingOriginalLock
                }
                return endpoints
            })
        return try await prepareComposition(
            desktopNamespace: desktopNamespace, supportBundle: supportBundle,
            applicationSupport: support, cacheRoot: cacheRoot, deployment: deployment)
    }

    /// Testable composition boundary. The injected deployment owns the external
    /// signature boundary; the access callback is inert in production. Discovery
    /// and registration evidence stay injectable so a disposable namespace can
    /// prove clean bootstrap and fail-closed behavior without the live service.
    /// The desktop namespace is authenticated independently of the bundled
    /// replacement: an unavailable or malformed candidate must not hide an
    /// existing managed or legacy owner. A positively mismatched candidate still
    /// fails closed before any namespace storage is opened.
    static func prepareComposition(
        desktopNamespace: String,
        supportBundle: URL,
        applicationSupport: URL,
        cacheRoot: URL,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        deployment: HostRuntimeDeployment,
        onNamespaceAccess: (@Sendable (String) -> Void)? = nil,
        registrationEvidence: @escaping @Sendable (String) async -> HostServiceRegistration
            = BackgroundHostService.observedLegacyRegistration
    ) async throws -> BackgroundHostComposition {
        guard HostDeploymentNamespace.isSupported(desktopNamespace) else {
            throw HostNamespaceBindingError.unsupported
        }
        let candidate: HostCandidateRuntime?
        let discovery: HostServiceDiscovery
        do {
            let inspected = try await deployment.inspectCandidate(supportBundle)
            // A positively mismatched support namespace is never accepted.
            _ = try validateNamespaceBinding(
                desktopBundleIdentifier: desktopNamespace,
                candidateNamespace: inspected.namespace)
            candidate = inspected
            discovery = await HostServiceDiscovery.inspect(
                namespace: desktopNamespace,
                applicationSupport: applicationSupport,
                cacheRoot: cacheRoot,
                temporaryBase: temporaryBase,
                registration: { await registrationEvidence(desktopNamespace) })
        } catch let binding as HostNamespaceBindingError {
            throw binding
        } catch {
            // Candidate authentication is a separate fault from the desktop's
            // own namespace and its incumbent. Read the namespace read-only and
            // continue only when evidence of an owner exists.
            let observed = await HostServiceDiscovery.inspect(
                namespace: desktopNamespace,
                applicationSupport: applicationSupport,
                cacheRoot: cacheRoot,
                temporaryBase: temporaryBase,
                registration: { await registrationEvidence(desktopNamespace) })
            switch observed {
            // Routing-only is positive evidence of an existing owner too: a
            // damaged companion or a WAL that only the owner can recover keeps
            // composition on that exact legacy route. It is never affirmative
            // absence, so it cannot authorize the clean bootstrap below.
            case .managed, .legacy, .legacyRoutingOnly:
                candidate = nil
                discovery = observed
            case .unresolved(let issue):
                throw issue
            case .clean:
                // A clean namespace has no owner to serve; do not create the
                // managed directory on an unauthenticated candidate.
                throw error
            }
        }
        onNamespaceAccess?(desktopNamespace)
        return try await makeComposition(
            candidate: candidate, desktopNamespace: desktopNamespace,
            discovery: discovery, supportBundle: supportBundle,
            applicationSupport: applicationSupport, cacheRoot: cacheRoot,
            temporaryBase: temporaryBase, deployment: deployment,
            registrationEvidence: registrationEvidence)
    }

    /// Production registration evidence is meaningful only for a plist that
    /// itself belongs to this desktop namespace.
    nonisolated static func observedLegacyRegistration(
        namespace: String
    ) async -> HostServiceRegistration {
        legacyRegistrationStatus(namespace: namespace)
    }

    private static func makeComposition(
        candidate: HostCandidateRuntime?,
        desktopNamespace: String,
        discovery: HostServiceDiscovery,
        supportBundle: URL,
        applicationSupport: URL,
        cacheRoot: URL,
        temporaryBase: URL,
        deployment: HostRuntimeDeployment,
        registrationEvidence: @escaping @Sendable (String) async -> HostServiceRegistration
    ) async throws -> BackgroundHostComposition {
        let base = applicationSupport.appendingPathComponent("MuxHaven", isDirectory: true)
        // Discovery already probed every pre-managed source read-only before
        // creating legacy or managed paths. A clean bootstrap is allowed only on
        // affirmative absence; damaged or contradictory evidence fails closed.
        let layout: (create: Bool, fresh: Bool)
        switch discovery {
        case .managed: layout = (false, false)
        case .clean: layout = (true, true)
        case .legacy, .legacyRoutingOnly: layout = (true, false)
        case .unresolved(let issue): throw issue
        }
        let directory = try HostDirectoryStore(
            directory: try HostServicePaths.managedHostDirectory(
                namespace: desktopNamespace, base: applicationSupport),
            create: layout.create, verifiedFreshNamespace: layout.fresh)
        // Describe the legacy singleton's canonical locations without
        // preparing them. `legacyEndpoints` resolves what actually exists on
        // every operation; a clean namespace must not gain a pre-upgrade
        // directory, lock or catalogue merely by composing the App.
        let legacyPaths = try HostServicePaths.prospective(
            namespace: desktopNamespace,
            base: try HostServicePaths.runtimeBaseURL(cacheRoot: cacheRoot))
        let legacyCatalogue = try HostServicePaths.cataloguePath(
            namespace: desktopNamespace, base: applicationSupport)
        let adoption = LegacyHostAdoption(
            directory: directory,
            registrationEvidence: { await registrationEvidence(desktopNamespace) },
            targetPaths: { target in
                try HostServicePaths.managedEndpoints(
                    namespace: target.namespace, build: target.key,
                    temporaryBase: temporaryBase, cacheRoot: cacheRoot)
            })
        let managedPaths: HostLifecycleController.ManagedPaths = { namespace, key in
            try HostServicePaths.currentManaged(
                namespace: namespace, build: key,
                temporaryBase: temporaryBase, cacheRoot: cacheRoot)
        }
        let legacyEndpoints: HostLifecycleController.LegacyEndpoints = {
            try HostServicePaths.existingEndpoints(
                namespace: desktopNamespace, temporaryBase: temporaryBase,
                cacheRoot: cacheRoot)
                ?? HostServiceEndpoints(primary: legacyPaths, companions: [])
        }
        let controller = HostLifecycleController(
            directory: directory,
            adoption: adoption,
            legacyPaths: legacyPaths,
            legacyCatalogue: legacyCatalogue,
            baseDirectory: base,
            managedPaths: managedPaths,
            legacyEndpoints: legacyEndpoints,
            authenticatedBundledKey: candidate?.key,
            targetProvider: {
                let published = try await deployment.stage(supportBundle)
                return try await deployment.inspectPublished(published)
            },
            legacyEnsure: { try await registerLegacyAndKickstart(namespace: desktopNamespace) },
            managedEnsure: { runtime, bundle in
                try await ensureManaged(runtime, bundle: bundle, deployment: deployment,
                                        paths: managedPaths)
            },
            legacyService: legacyServiceBoundary(namespace: desktopNamespace),
            retirement: .production(
                baseDirectory: base, directory: directory,
                deployment: deployment, managedPaths: managedPaths,
                restorationGuard: { runtime in
                    // Resolve the same existing endpoints the guarded
                    // retirement path uses, then take the stopped owner's
                    // original instance lock. Never create or replace either
                    // location to manufacture restore authority.
                    guard let endpoints = try HostServicePaths.managedExistingEndpoints(
                        namespace: runtime.namespace, build: runtime.key,
                        temporaryBase: temporaryBase, cacheRoot: cacheRoot) else {
                        throw HostServiceOwnershipError.missingOriginalLock
                    }
                    return try HostServiceOwnership.acquireExistingForRetirement(
                        endpoints: endpoints)
                }),
            distributionOrder: desktopDistributionOrder(namespace: desktopNamespace))
        let facade = MultiplexedTerminalHost(directory: directory) { runtime in
            let catalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: runtime.namespace, build: runtime.key)
            let bundle = base.appendingPathComponent(runtime.bundleRelativePath,
                                                     isDirectory: true)
            return RemoteTerminalHost(
                resolvePaths: { try managedPaths(runtime.namespace, runtime.key) },
                catalogueDirectory: catalogue,
                ensureService: {
                    try await ensureManagedRuntime(
                        runtime, using: controller
                    ) {
                        try await ensureManaged(runtime, bundle: bundle, deployment: deployment,
                                                paths: managedPaths)
                    }
                },
                connectionReconciliation: {
                    try await reconcileConnectionOnly(using: controller,
                                                      owner: runtime.hostID)
                })
        }
        let legacy = RemoteTerminalHost(
            resolvePaths: {
                try HostServicePaths.current(
                    namespace: desktopNamespace, temporaryBase: temporaryBase,
                    cacheRoot: cacheRoot)
            },
            catalogueDirectory: legacyCatalogue,
            ensureService: { try await ensureSelectedHost(using: controller) },
            connectionReconciliation: {
                try await reconcileConnectionOnly(using: controller)
            })
        let host = BackgroundHostSwitch(
            controller: controller, facade: facade, legacy: legacy)
        let upgrades = HostRecordUpgradeCoordinator(directory: directory, peers: facade)
        let preferences = preferencesStore(
            authenticatedNamespace: desktopNamespace,
            applicationSupport: applicationSupport)
        return BackgroundHostComposition(host: host, lifecycle: controller,
                                         upgrades: upgrades, preferences: preferences)
    }

    /// Automatic promotion is limited to the production channel and numeric
    /// desktop provenance. A development or unparseable release has no ordering
    /// authority and requires explicit selection.
    static func desktopDistributionOrder(namespace: String) -> HostDistributionOrder? {
        guard namespace == HostDeploymentNamespace.production else { return nil }
        let identity = RuntimeBuildIdentity.current
        let version = identity.version.split(separator: ".", omittingEmptySubsequences: false)
        guard version.count == 3,
              let major = UInt(version[0]),
              let minor = UInt(version[1]),
              let patch = UInt(version[2]),
              let build = UInt(identity.build) else { return nil }
        return HostDistributionOrder(channel: HostDeploymentNamespace.production,
                                     major: major, minor: minor, patch: patch,
                                     build: build)
    }

    /// The managed facade's cold-start boundary. Reconciliation is scoped to the
    /// owner being connected; only a global storage/authority failure blocks it.
    nonisolated static func ensureManagedRuntime(
        _ runtime: HostRuntimeRecord,
        using controller: HostLifecycleController,
        managedEnsure: @Sendable () async throws -> Void
    ) async throws {
        try await reconcileConnectionOnly(using: controller, owner: runtime.hostID)
        try await managedEnsure()
    }

    nonisolated private static func ensureManaged(_ runtime: HostRuntimeRecord, bundle: URL,
                                                  deployment: HostRuntimeDeployment,
                                                  paths: HostLifecycleController.ManagedPaths) async throws {
        guard FileManager.default.fileExists(atPath: bundle.path) else {
            throw TerminalHostError.launchFailed("The managed background Host is not published")
        }
        let registration = try await deployment.service(.register, bundle: bundle)
        guard registration == .enabled else {
            throw registration == .requiresApproval
                ? HostLifecycleIssue.approvalRequired : HostLifecycleIssue.unavailable
        }
        // The service stays registered after a successful idle stop. Launchd
        // will only restart it on demand, using the authenticated build label.
        switch HostServiceOwnership.executionState(paths: try paths(runtime.namespace, runtime.key)) {
        case .held:
            return
        case .idle:
            try await kickstart(label: "\(runtime.namespace).host.\(runtime.key.rawValue)")
        case .unknown:
            throw HostLifecycleIssue.unavailable
        }
    }

    // MARK: - Legacy registration

    nonisolated private static func registerLegacyAndKickstart(namespace: String) async throws {
        try validateBundle(namespace: namespace)
        let service = SMAppService.agent(plistName: plistName)
        switch service.status {
        // A bundled agent without a BTM registration record also reports notFound.
        // The files above are validated before asking the system to register it.
        case .notRegistered, .notFound: try service.register()
        case .requiresApproval:
            throw TerminalHostError.launchFailed("Allow MuxHaven in System Settings > General > Login Items & Extensions, then retry")
        case .enabled: break
        @unknown default: throw TerminalHostError.notRunning
        }
        guard service.status != .requiresApproval else {
            throw TerminalHostError.launchFailed("Allow MuxHaven in System Settings > General > Login Items & Extensions, then retry")
        }
        try await kickstart(label: "\(namespace).host")
    }

    nonisolated private static func legacyRegistrationStatus(
        namespace: String
    ) -> HostServiceRegistration {
        // Registration evidence is meaningful only for a plist that itself
        // belongs to this desktop namespace. A development desktop carrying the
        // production plist fails closed instead of reporting foreign evidence.
        guard (try? validateBundle(namespace: namespace)) != nil else { return .unavailable }
        switch SMAppService.agent(plistName: plistName).status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered, .notFound: return .notRegistered
        @unknown default: return .unavailable
        }
    }

    /// The legacy plist must itself belong to this desktop namespace. A local
    /// development desktop that still carries the production plist fails closed
    /// instead of asking ServiceManagement to register another namespace.
    nonisolated static func validateBundle(namespace: String) throws {
        let bundle = Bundle.main.bundleURL
        let executable = bundle.appendingPathComponent("Contents/MacOS/muxhaven-host")
        let plist = bundle.appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)")
        guard bundle.pathExtension == "app",
              FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.fileExists(atPath: plist.path),
              let data = try? Data(contentsOf: plist), data.count <= 65_536,
              let object = (try? PropertyListSerialization.propertyList(
                from: data, format: nil)) as? [String: Any],
              object["Label"] as? String == "\(namespace).host",
              object["BundleProgram"] as? String == "Contents/MacOS/muxhaven-host",
              object["ProgramArguments"] as? [String] == ["muxhaven-host", "--namespace", namespace] else {
            throw TerminalHostError.launchFailed(Strings.hostNamespaceUnavailable)
        }
    }

    /// The legacy singleton's own unregistration step. It is deliberately not
    /// routed through `refresh`, whose paired register phase would resurrect the
    /// source during first adoption.
    @MainActor
    static func unregisterLegacyService() throws -> HostServiceRegistration {
        let service = SMAppService.agent(plistName: plistName)
        switch service.status {
        case .notRegistered, .notFound:
            return .notRegistered
        case .enabled, .requiresApproval:
            try service.unregister()
            switch service.status {
            case .notRegistered, .notFound: return .notRegistered
            case .enabled: return .enabled
            case .requiresApproval: return .requiresApproval
            @unknown default: return .unavailable
            }
        @unknown default:
            return .unavailable
        }
    }

    /// Destructive maintenance: invoked only after the user confirms all terminals may end.
    static func refresh(
        unregister: @MainActor () async throws -> Void = {
            try validateBundle(namespace: Bundle.main.bundleIdentifier ?? "")
            try await SMAppService.agent(plistName: plistName).unregister()
        },
        register: @MainActor () throws -> Void = { try SMAppService.agent(plistName: plistName).register() }
    ) async throws {
        guard !isRefreshing else { throw TerminalHostError.launchFailed("The background Host is already being updated") }
        isRefreshing = true
        defer { isRefreshing = false }
        try await unregister()
        try register()
    }

    nonisolated private static func kickstart(label: String) async throws {
        // No -k: a healthy Host must never be killed to refresh its connection.
        let service = "gui/\(getuid())/\(label)"
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["kickstart", service]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            for _ in 0..<50 {
                if !process.isRunning { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning { process.terminate() }
            throw TerminalHostError.launchFailed("The background service did not respond")
        }.value
    }

    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    nonisolated static func legacyServiceBoundary(namespace: String)
        -> LegacyHostServiceBoundary {
        LegacyHostServiceBoundary(
            validateBundle: { try validateBundle(namespace: $0) },
            unregister: {
                try await MainActor.run { try unregisterLegacyService() }
            })
    }
}

/// Resolves the durable selection once per app run. Before adoption it serves
/// the original legacy endpoint and catalogue; only durable managed authority
/// selects the multiplexed facade. The replacement candidate is never consulted
/// to resolve an already-authenticated owner.
actor BackgroundHostSwitch: TerminalHost, HostRuntimeSummariesProviding {
    private let controller: HostLifecycleController
    private let facade: MultiplexedTerminalHost
    private let legacy: any TerminalHost
    private var resolved: (any TerminalHost)?
    private var resolvedLegacy = false
    private var resolutionProblem: String?
    private var streamRegistrations: [UUID: StreamRegistration] = [:]

    private struct StreamRegistration {
        let owner: EndpointStreamOwner
        let observerID: UUID
    }

    init(controller: HostLifecycleController, facade: MultiplexedTerminalHost,
         legacy: any TerminalHost,
         initialLegacySelectionForTesting: Bool = false) {
        self.controller = controller
        self.facade = facade
        self.legacy = legacy
        if initialLegacySelectionForTesting {
            // Test-only initial state: model the pre-adoption legacy endpoint
            // without running a signed support-bundle inspection. It performs no
            // production behavior and never bypasses later selection reads.
            resolved = legacy
            resolvedLegacy = true
        }
    }

    private func target() async throws -> any TerminalHost {
        if let host = resolved {
            guard resolvedLegacy else { return host }
            // Adoption is an explicit transition after launch. A legacy choice
            // cached before adoption must not pin the app to the old endpoint.
            switch await controller.hostSelection() {
            case .managed, .managedBootstrap:
                resolved = nil
                resolvedLegacy = false
            case .legacy, .adoptionPending, .blocked:
                return host
            }
        }
        do {
            var selection = await controller.hostSelection()
            if case .managedBootstrap = selection {
                // A verified clean first launch has no incumbent. Its bounded
                // candidate attempt is the only start authority; a fault is
                // reported as the candidate's issue, never as namespace loss.
                let activation = await controller.activateBundledCandidate()
                switch activation {
                case .activated, .current:
                    break
                case .failed(_, let issue):
                    resolutionProblem = Strings.hostLifecycleIssue(issue)
                    throw TerminalHostError.launchFailed(Strings.hostLifecycleIssue(issue))
                case .approvalRequired:
                    resolutionProblem = Strings.hostCandidateApproval
                    throw TerminalHostError.launchFailed(Strings.hostCandidateApproval)
                case .skipped:
                    throw TerminalHostError.launchFailed(
                        Strings.hostLifecycleIssue(.unavailable))
                }
                selection = await controller.hostSelection()
            }
            switch selection {
            case .legacy:
                resolved = legacy
                resolvedLegacy = true
            case .managed:
                resolved = facade
            case .managedBootstrap:
                throw TerminalHostError.launchFailed(
                    Strings.hostLifecycleIssue(.unavailable))
            case .adoptionPending:
                throw TerminalHostError.launchFailed(Strings.hostAdoptionPending)
            case .blocked(let issue):
                throw TerminalHostError.launchFailed(issue.rawValue)
            }
            guard let host = resolved else { throw TerminalHostError.notRunning }
            resolutionProblem = nil
            return host
        } catch {
            let message = (error as? TerminalHostError).map(Self.describe) ?? Strings.hostNamespaceUnavailable
            resolutionProblem = message
            throw TerminalHostError.launchFailed(message)
        }
    }

    /// The production endpoint switch for one catalogue subscriber. It starts on
    /// the current selection, is moved by the controller's durable adoption
    /// notification and cancels the previous owner's stream. Events that arrive
    /// after the switch are never published from the old endpoint.
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        let streamID = UUID()
        let (stream, continuation) = AsyncStream<[TerminalSession]>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let owner = EndpointStreamOwner(continuation: continuation)
        // Register before resolving the endpoint: an adoption that completes
        // during the resolution await must move this subscriber, not leave it
        // pinned to the old Host.
        let observerID = await controller.addSelectionObserver { selection in
            Task {
                await owner.switchEndpoint(selection: selection, facade: self.facade,
                                           legacy: self.legacy)
            }
        }
        streamRegistrations[streamID] = StreamRegistration(owner: owner,
                                                           observerID: observerID)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.releaseStream(streamID) }
        }
        // Pending adoption has no endpoint yet. Keep this subscription so
        // activation can deliver the imported catalogue to the same window.
        if let host = try? await target() {
            await owner.start(host: host, endpoint: resolvedLegacy ? .legacy : .managed)
        }
        return stream
    }

    /// Subscriber identity for the production endpoint owner, used by a
    /// regression to prove the switch and cancellation actually happened.
    func streamOwnerForTesting(_ id: UUID) -> EndpointStreamOwner? {
        streamRegistrations[id]?.owner
    }

    private func releaseStream(_ id: UUID) async {
        guard let registration = streamRegistrations.removeValue(forKey: id) else { return }
        await registration.owner.cancel()
        await controller.removeSelectionObserver(registration.observerID)
    }

    func disconnect() async {
        let registrations = streamRegistrations.values
        streamRegistrations.removeAll()
        for registration in registrations {
            await registration.owner.cancel()
            await controller.removeSelectionObserver(registration.observerID)
        }
        await legacy.disconnect()
        await facade.disconnect()
        resolved = nil
        resolvedLegacy = false
        resolutionProblem = nil
    }

    func runtimeInfo() async -> HostRuntimeInfo? {
        guard let host = try? await target() else { return nil }
        return await host.runtimeInfo()
    }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? {
        guard let host = try? await target() else { return nil }
        return await host.runtimeInfo(for: terminal)
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        let host = try await target()
        return try await host.create(spec)
    }
    func sessions() async -> [TerminalSession] {
        guard let host = try? await target() else { return [] }
        return await host.sessions()
    }
    func availabilityProblem() async -> String? {
        if let resolutionProblem { return resolutionProblem }
        guard let host = try? await target() else { return resolutionProblem }
        return await host.availabilityProblem()
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        let host = try await target()
        return try await host.attach(id)
    }
    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        let host = try await target()
        return try await host.createConversation(request)
    }
    func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession {
        let host = try await target()
        return try await host.createConversation(request, operationID: operationID)
    }
    func createPinnedAutomationDraft(in directory: String, service: OpenCodeAutomationService,
                                     operationID: UUID) async throws -> TerminalSession {
        let host = try await target()
        return try await host.createPinnedAutomationDraft(in: directory, service: service, operationID: operationID)
    }
    func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        let host = try await target()
        return try await host.attachConversation(id)
    }
    func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID,
                                   requestSequence: UInt64, action: OpenCodeConversationAction) async throws {
        let host = try await target()
        try await host.performConversationAction(id, attachmentID: attachmentID,
                                                 requestSequence: requestSequence, action: action)
    }
    func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID,
                                messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        let host = try await target()
        return try await host.conversationToolDetail(id, session: session, messageID: messageID, toolID: toolID)
    }
    func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws {
        let host = try await target()
        try await host.loadOlderConversation(id, session: session)
    }
    func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] {
        let host = try await target()
        return try await host.conversationFiles(id, query: query)
    }
    func switchSurface(_ id: TerminalSessionID, to targetSurface: OpenCodeSurface,
                       operationID: UUID, draft: String?) async throws -> TerminalSession {
        let host = try await target()
        return try await host.switchSurface(id, to: targetSurface, operationID: operationID, draft: draft)
    }
    func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        guard let host = try? await target() else { return .failure(.unavailable) }
        return await host.openCodeAutomation(request)
    }
    func attach(_ id: TerminalSessionID,
                openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
        let host = try await target()
        return try await host.attach(id, openCodeNativeTabsRevision: openCodeNativeTabsRevision)
    }
    func detach(_ attachmentID: UUID) async {
        guard let host = try? await target() else { return }
        await host.detach(attachmentID)
    }
    func setFocus(_ attachmentID: UUID, focused: Bool) async {
        guard let host = try? await target() else { return }
        await host.setFocus(attachmentID, focused: focused)
    }
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        let host = try await target()
        try await host.sendInput(bytes, to: id)
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        let host = try await target()
        try await host.resize(id, columns: columns, rows: rows)
    }
    func terminate(_ id: TerminalSessionID) async throws {
        let host = try await target()
        try await host.terminate(id)
    }
    func terminateForQuit(_ ids: [TerminalSessionID]) async throws {
        let host = try await target()
        try await host.terminateForQuit(ids)
    }
    func forget(_ id: TerminalSessionID) async throws {
        let host = try await target()
        try await host.forget(id)
    }
    func reviewEndAndForget(_ id: TerminalSessionID) async throws -> HostEndAndForgetReview? {
        let host = try await target()
        return try await host.reviewEndAndForget(id)
    }
    func endAndForget(_ review: HostEndAndForgetReview) async throws {
        let host = try await target()
        try await host.endAndForget(review)
    }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        let host = try await target()
        return try await host.preview(id, lines: lines)
    }
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        let host = try await target()
        try await host.mutateMetadata(id, mutation: mutation)
    }
    func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws {
        let host = try await target()
        try await host.updateMetadata(id, metadata: metadata)
    }
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?,
                 operationID: UUID, target resume: OpenCodeResumeContext?,
                 newConversation: Bool) async throws -> TerminalSession {
        let host = try await target()
        return try await host.recover(id, configuration: configuration, operationID: operationID,
                                      target: resume, newConversation: newConversation)
    }
    func takeControl(_ id: TerminalSessionID) async throws {
        let host = try await target()
        try await host.takeControl(id)
    }
    func loadMoreHistory() async {
        guard let host = try? await target() else { return }
        await host.loadMoreHistory()
    }
    func moreHistoryAvailable() async -> Bool {
        guard let host = try? await target() else { return false }
        return await host.moreHistoryAvailable()
    }
    func setAppearance(_ appearance: TerminalAppearance) async {
        guard let host = try? await target() else { return }
        await host.setAppearance(appearance)
    }
    func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        let host = try await target()
        return try await host.createWorktree(request, operationID: operationID)
    }
    func worktrees(at directory: String) async throws -> [GitWorktree] {
        let host = try await target()
        return try await host.worktrees(at: directory)
    }
    func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        let host = try await target()
        return try await host.repositorySnapshot(at: directory)
    }
    func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        let host = try await target()
        return try await host.repositoryDiff(at: directory, path: path, side: side)
    }
    func performOpenCodeTabOperation(_ terminalID: TerminalSessionID, attachmentID: UUID,
                                     bridgeID: UUID, layoutGeneration: UInt64,
                                     operation: OpenCodeTabOperation) async throws {
        let host = try await target()
        try await host.performOpenCodeTabOperation(
            terminalID, attachmentID: attachmentID, bridgeID: bridgeID,
            layoutGeneration: layoutGeneration, operation: operation)
    }
    func setOpenCodeTabsPresentation(_ terminalID: TerminalSessionID, attachmentID: UUID,
                                     bridgeID: UUID, layoutGeneration: UInt64,
                                     reportSequence: UInt64, ready: Bool) async throws {
        let host = try await target()
        try await host.setOpenCodeTabsPresentation(
            terminalID, attachmentID: attachmentID, bridgeID: bridgeID,
            layoutGeneration: layoutGeneration, reportSequence: reportSequence, ready: ready)
    }
    func runtimeSummaries() async -> [HostRuntimeSummary] {
        guard let host = try? await target(),
              let summaries = host as? any HostRuntimeSummariesProviding else { return [] }
        return await summaries.runtimeSummaries()
    }
    func newWorkProblem() async -> String? {
        guard let host = try? await target(),
              let summaries = host as? any HostRuntimeSummariesProviding else { return nil }
        return await summaries.newWorkProblem()
    }
    func acceptSelectedRuntimeForNewWork() async {
        guard let host = try? await target(),
              let summaries = host as? any HostRuntimeSummariesProviding else { return }
        await summaries.acceptSelectedRuntimeForNewWork()
    }
    func sessionCatalogue() async -> SessionCatalogue? {
        guard let host = try? await target() else { return nil }
        if let managed = host as? MultiplexedTerminalHost { return await managed.sessionCatalogue() }
        return SessionCatalogue(sessions: await host.sessions())
    }
    func sessionCatalogue(forUpdate rows: [TerminalSession]?) async -> SessionCatalogue? {
        // A queued legacy event must not publish its rows after managed adoption.
        switch await controller.hostSelection() {
        case .managed: return await facade.latestSessionCatalogue()
        case .legacy: return rows.map { SessionCatalogue(sessions: $0) }
        case .managedBootstrap, .adoptionPending, .blocked: return nil
        }
    }
    func blockNewWorkForHostCandidate(_ reason: String) async {
        await facade.blockNewWorkForHostCandidate(reason)
    }

    private static func describe(_ error: TerminalHostError) -> String {
        switch error {
        case .launchFailed(let reason) where reason == Strings.hostAdoptionPending:
            return reason
        case .launchFailed(let reason):
            // Selection faults are thrown as HostLifecycleIssue raw tokens and
            // need the localized table. Candidate faults already carry their
            // own localized sentence and must be reported as such, never
            // collapsed into a generic namespace message.
            guard let issue = HostLifecycleIssue(rawValue: reason) else { return reason }
            return Strings.hostLifecycleIssue(issue)
        default: return Strings.hostNamespaceUnavailable
        }
    }
}

/// One catalogue subscriber whose endpoint may move from the legacy singleton
/// to the managed facade after adoption. The generation guard makes a late
/// old-Host snapshot unable to reach the subscriber after the switch; the old
/// stream is cancelled first, releasing its Host-side subscription.
actor EndpointStreamOwner {
    enum Endpoint: Equatable, Sendable {
        case legacy, managed
    }

    private let continuation: AsyncStream<[TerminalSession]>.Continuation
    private var consumer: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var endpoint: Endpoint?
    private var ended = false

    init(continuation: AsyncStream<[TerminalSession]>.Continuation) {
        self.continuation = continuation
    }

    func start(host: any TerminalHost, endpoint: Endpoint) async {
        guard self.endpoint == nil, !ended else { return }
        self.endpoint = endpoint
        beginConsuming(host)
    }

    func switchEndpoint(selection: HostLifecycleSelection,
                        facade: MultiplexedTerminalHost,
                        legacy: any TerminalHost) async {
        guard !ended else { return }
        let next: Endpoint
        let host: any TerminalHost
        switch selection {
        case .managed:
            next = .managed
            host = facade
        case .legacy:
            next = .legacy
            host = legacy
        case .managedBootstrap, .adoptionPending, .blocked:
            return
        }
        guard next != endpoint else { return }
        endpoint = next
        beginConsuming(host)
    }

    /// Cancels the previous owner's stream before the next one starts. A
    /// snapshot already dequeued by the old consumer is fenced by the generation
    /// check before it can be yielded.
    private func beginConsuming(_ host: any TerminalHost) {
        generation &+= 1
        let token = generation
        consumer?.cancel()
        consumer = Task { [weak self, continuation] in
            for await snapshot in await host.sessionUpdates() {
                guard !Task.isCancelled else { break }
                guard let self, await self.admits(token) else { break }
                continuation.yield(snapshot)
            }
            guard let self, await self.admits(token) else { return }
            await self.finish(token)
        }
    }

    private func admits(_ token: UInt64) -> Bool {
        !ended && token == generation
    }

    private func finish(_ token: UInt64) {
        guard token == generation, !ended else { return }
        ended = true
        continuation.finish()
    }

    func cancel() {
        ended = true
        generation &+= 1
        consumer?.cancel()
        consumer = nil
        continuation.finish()
    }
}

/// Fail closed; a registration/storage error must never create an in-process replacement PTY.
actor UnavailableTerminalHost: TerminalHost {
    private let reason: String

    init(reason: String = "The saved catalogue or background service is unavailable. Existing records have not been replaced.") {
        self.reason = reason
    }

    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { throw TerminalHostError.launchFailed(reason) }
    func sessions() -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) throws { throw TerminalHostError.notRunning }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) throws { throw TerminalHostError.notRunning }
    func terminate(_ id: TerminalSessionID) throws { throw TerminalHostError.notRunning }
    func forget(_ id: TerminalSessionID) throws { throw TerminalHostError.notRunning }
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.yield([]); $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func availabilityProblem() -> String? { reason }
}
#endif
