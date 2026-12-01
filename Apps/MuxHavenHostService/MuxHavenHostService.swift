import Foundation
import MuxHavenCore
import MuxHavenHost
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
#endif

@main struct MuxHavenHostService {
    static func main() async {
        #if canImport(Darwin)
        do {
            switch try HostServiceCommand.parse(Array(CommandLine.arguments.dropFirst())) {
            case .service(let action):
                let registration = try HostServiceCommand.performService(action)
                print(registration.rawValue)
            case .serve(let options):
                let managed = try ManagedServiceIdentity(options: options)
                if managed.build != nil {
                    try HostServiceCommand.validateManagedServe(options)
                }
                if options.stopIfIdle {
                    // Stop resolves existing endpoints, never prepares writer
                    // guards or manufactures a missing original lock.
                    let target: HostServicePaths
                    if let socketBase = options.socketBase {
                        guard let existing = try HostServicePaths.existing(
                            namespace: options.namespace,
                            base: URL(fileURLWithPath: socketBase)) else {
                            throw StatusIngressError.unsafeDirectory
                        }
                        target = existing
                    } else if let build = managed.build {
                        target = try HostServicePaths.currentManaged(
                            namespace: options.namespace, build: build)
                    } else {
                        target = try HostServicePaths.current(namespace: options.namespace)
                    }
                    let client = RemoteTerminalHost(paths: target)
                    try await client.stopIfIdle(); await client.disconnect(); return
                }
                let endpoints: HostServiceEndpoints
                let directory: URL
                let runtimeBase: URL
                if let build = managed.build {
                    // Reject overrides before claiming ownership, opening or
                    // migrating the catalogue. A managed build's canonical
                    // namespace/build pair is its only location.
                    runtimeBase = try HostServicePaths.runtimeBase()
                    endpoints = try HostServicePaths.managedEndpoints(
                        namespace: options.namespace, build: build)
                    directory = try HostServicePaths.managedCatalogueDirectory(
                        namespace: options.namespace, build: build)
                } else if let socketBase = options.socketBase {
                    runtimeBase = URL(fileURLWithPath: socketBase)
                    let paths = try HostServicePaths(namespace: options.namespace,
                                                     base: runtimeBase)
                    endpoints = HostServiceEndpoints(primary: paths, companions: [])
                    if let storage = options.storagePath {
                        directory = URL(fileURLWithPath: storage)
                    } else {
                        directory = try HostServicePaths.catalogueDirectory(namespace: options.namespace)
                    }
                } else {
                    runtimeBase = try HostServicePaths.runtimeBase()
                    endpoints = try HostServicePaths.endpoints(namespace: options.namespace)
                    if let storage = options.storagePath {
                        directory = URL(fileURLWithPath: storage)
                    } else {
                        directory = try HostServicePaths.catalogueDirectory(namespace: options.namespace)
                    }
                }
                // Claim the pre-upgrade guards first and then this build's
                // primary endpoint before opening or migrating its sole session
                // catalogue. A live old writer is joined, never raced by a
                // check-then-lock.
                let ownership: HostServiceOwnership
                do {
                    ownership = try HostServiceOwnership(
                        paths: endpoints.primary, companions: endpoints.companions)
                } catch StatusIngressError.socketExists {
                    return
                }
                let preferences = PreferencesStore(directory: try HostServiceCommand.preferencesDirectory(
                    namespace: options.namespace, storagePath: options.storagePath,
                    applicationSupport: {
                        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    }))
                // The opt-in belongs to this Host launch only. Consume it here so
                // it cannot be inherited by a PTY, a saved environment or a Host
                // started from one of this Host's terminals.
                var hostEnvironment = ProcessInfo.processInfo.environment
                let peerAnswers = AgentMessagingOperatorPolicy.consumePeerAnswers(
                    environment: &hostEnvironment)
                let hookExecutable = HookExecutableLocator.locate(for: Bundle.main.executableURL)
                let configuration = HostConfiguration(
                    hookExecutable: hookExecutable,
                    shellIntegration: true, agentMessaging: true,
                    // Default off. The operator opts a Host launch in; a restart
                    // is required because the policy is captured at startup.
                    agentMessagingPeerAnswers: peerAnswers,
                    runtimeBase: runtimeBase)
                let directoryStore: HostDirectoryStore? = if managed.build != nil {
                    try HostDirectoryStore(
                        directory: try HostServicePaths.managedHostDirectory(namespace: options.namespace),
                        create: false)
                } else { nil }
                let store = try SessionStore(directory: directory, managed: directoryStore != nil,
                                             namespace: managed.build == nil ? nil : options.namespace,
                                             layout: directoryStore?.managedSessionLayout)
                try store.claimNamespace(options.namespace)
                let generation = UUID()
                let policy: ManagedHostPolicy?
                if let build = managed.build, let directoryStore {
                    let created = ManagedHostPolicy(
                        directory: directoryStore, build: build,
                        reference: HostReference(hostID: store.hostID, generation: generation))
                    try await directoryStore.register(HostRuntimeRecord(
                        key: build, hostID: store.hostID, namespace: options.namespace,
                        bundleRelativePath: try managed.bundleRelativePath(build),
                        phase: .ready))
                    // The original ownership lock is still held here. Publish the
                    // actual execution generation before constructing the Host or
                    // serving any RPC owner; a review must never rely on an unknown
                    // or foreign generation.
                    try await created.publishExecutingGeneration()
                    policy = created
                } else {
                    policy = nil
                }
                let local = LocalTerminalHost(configuration: configuration,
                                              environment: hostEnvironment, generation: generation)
                let host = try makeHost(local: local, store: store, generation: generation,
                                        launchPreferences: preferences, policy: policy,
                                        allowsUnmanagedSurfaces: options.socketBase != nil && options.storagePath != nil,
                                        agentSocket: endpoints.primary.socket,
                                        agentHelper: locateAgentHelper(nextTo: hookExecutable))
                try await host.replayEndAndForget()
                // The Host owns the power assertion so it stays effective after
                // the GUI quits. It follows the same shared preference file the
                // app writes; an older Host ignores the new field.
                let keepAwake = KeepAwakeController(preferences: preferences,
                                                    sessions: { await local.ownedSessionSnapshots() },
                                                    reason: "MuxHaven: agents are working")
                let server = HostRPCServer(host: host, paths: endpoints.primary,
                                           ownership: ownership, onIdleStop: {
                    keepAwake.shutdown()
                    exit(0)
                })
                try server.start()
                let keepAwakeTask = Task { await keepAwake.run(await host.sessionUpdates()) }
                defer {
                    keepAwakeTask.cancel()
                    keepAwake.shutdown()
                }
                while !Task.isCancelled { try await Task.sleep(for: .seconds(3_600)) }
                withExtendedLifetime(server) {}
            }
        } catch {
            FileHandle.standardError.write(Data("MuxHaven Host could not start or complete the requested operation.\n".utf8))
            exit(1)
        }
        #else
        FileHandle.standardError.write(Data("MuxHaven background Host requires macOS.\n".utf8))
        #endif
    }

    /// The executing process supplies one fresh generation, never a saved allocation's owner.
    static func makeHost(configuration: HostConfiguration, store: SessionStore, generation: UUID,
                         launchPreferences: PreferencesStore?, policy: ManagedHostPolicy?) throws -> PersistentTerminalHost {
        try makeHost(local: LocalTerminalHost(configuration: configuration, generation: generation),
                     store: store, generation: generation,
                     launchPreferences: launchPreferences, policy: policy)
    }

    /// The service keeps the same `LocalTerminalHost` it hands to the keep-awake observer.
    static func makeHost(local: LocalTerminalHost, store: SessionStore, generation: UUID,
                         launchPreferences: PreferencesStore?, policy: ManagedHostPolicy?,
                         allowsUnmanagedSurfaces: Bool = true, agentSocket: URL? = nil,
                         agentHelper: URL? = nil) throws -> PersistentTerminalHost {
        let configured = store.supportsAgentOrchestration && agentSocket != nil && agentHelper != nil
        let launch: AgentClaudeLaunchAdapter = { spec, id, orchestration in
            guard let orchestration else { throw AgentOrchestrationError.unsupported }
            return try await local.create(spec, id: id, claudeOrchestration: orchestration)
        }
        return try PersistentTerminalHost(local: local, store: store, generation: generation,
            launchPreferences: launchPreferences, policy: policy,
            allowsUnmanagedSurfaces: allowsUnmanagedSurfaces,
            agentLaunchAdapter: configured ? launch : nil,
            agentControlPerformer: configured ? local.agentControlPerformer(store: store, policy: policy) : nil,
            agentSocketURL: agentSocket, agentHelperExecutable: agentHelper)
    }

    #if canImport(Darwin)
    // Both helpers are siblings in Contents/Helpers (or in SwiftPM products).
    // The resolved hook already proved the containing path is binary-relative.
    private static func locateAgentHelper(nextTo hook: URL?) -> URL? {
        guard let helper = hook?.deletingLastPathComponent().appendingPathComponent("muxhaven-agent") else {
            return nil
        }
        var info = stat()
        guard lstat(helper.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid() || info.st_uid == 0, info.st_mode & 0o022 == 0,
              access(helper.path, X_OK) == 0 else { return nil }
        return helper
    }
    #endif
}

#if canImport(Darwin)
/// A top-level legacy desktop has no signed deployment namespace. A named support
/// app must prove its own namespace, manifest and staged location before it
/// registers a durable HostID or opens the managed catalogue.
private struct ManagedServiceIdentity {
    let build: HostBuildKey?
    private let relativePath: String?

    init(options: HostServiceCommand.ServeOptions) throws {
        guard let signedNamespace = try HostServiceCommand.deploymentNamespace(for: .main) else {
            build = nil; relativePath = nil
            return
        }
        guard signedNamespace == options.namespace else {
            throw TerminalHostError.launchFailed("The Host namespace does not match its signed deployment")
        }
        _ = try HostServiceCommand.deployment(for: .main)
        guard let identity = RuntimeBuildIdentity.current.hostBuild else {
            throw TerminalHostError.launchFailed("The Host support bundle has no build identity")
        }
        let relative = try Self.expectedRelativePath(namespace: signedNamespace, build: identity.key)
        let expected = try Self.applicationRoot().appendingPathComponent(relative).standardizedFileURL
        guard Bundle.main.bundleURL.standardizedFileURL == expected else {
            throw TerminalHostError.launchFailed("The Host support bundle is not running from its staged runtime")
        }
        build = identity.key; relativePath = relative
    }

    func bundleRelativePath(_ build: HostBuildKey) throws -> String {
        guard let relativePath, self.build == build else {
            throw TerminalHostError.launchFailed("The Host build identity changed while starting")
        }
        return relativePath
    }

    private static func applicationRoot() throws -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MuxHaven", isDirectory: true)
    }

    static func expectedRelativePath(namespace: String, build: HostBuildKey) throws -> String {
        guard HostDeploymentNamespace.isSupported(namespace) else {
            throw TerminalHostError.launchFailed("The Host support bundle has an invalid deployment namespace")
        }
        let root = namespace == HostDeploymentNamespace.production
            ? "Runtimes"
            : "Development/\(namespace)/Runtimes"
        return "\(root)/\(build.rawValue)/MuxHavenHostRuntime.app"
    }
}
#endif
