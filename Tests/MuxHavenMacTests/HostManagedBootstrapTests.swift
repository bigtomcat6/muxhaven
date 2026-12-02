#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

/// A disposable managed directory created from positive clean discovery plus a
/// published build that no test starts as a real service. Controller readiness
/// boundaries are injected, so activation exercises the production ordering and
/// CAS without a live Host.
private struct ManagedBootstrapFixture: Sendable {
    let root: URL
    let hostDirectory: URL
    let baseDirectory: URL
    let runtimeBase: URL
    let legacyBase: URL
    let legacyCatalogue: URL
    let namespace: String
    let published: HostPublishedRuntime
    let directory: HostDirectoryStore

    init(namespace: String = HostDeploymentNamespace.development) async throws {
        root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("mh-boot-" + String(UUID().uuidString.prefix(12)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        hostDirectory = root.appendingPathComponent("Directory", isDirectory: true)
        baseDirectory = root.appendingPathComponent("AppSupport", isDirectory: true)
        runtimeBase = root.appendingPathComponent("RuntimeBase", isDirectory: true)
        legacyBase = root.appendingPathComponent("LegacyBase", isDirectory: true)
        legacyCatalogue = root.appendingPathComponent("LegacyCatalogue", isDirectory: true)
        for directory in [hostDirectory, baseDirectory, runtimeBase, legacyBase, legacyCatalogue] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        self.namespace = namespace
        directory = try HostDirectoryStore(directory: hostDirectory,
                                           verifiedFreshNamespace: true)
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let key = try HostBuildKey(rawValue: uuid + uuid)
        let relative = "Development/\(namespace)/Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app"
        published = HostPublishedRuntime(
            key: key, namespace: namespace, bundleRelativePath: relative,
            bundleURL: baseDirectory.appendingPathComponent(relative, isDirectory: true))
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    var legacyPaths: HostServicePaths {
        get throws { try HostServicePaths(namespace: namespace, base: legacyBase) }
    }

    func managedPaths(_ key: HostBuildKey? = nil) throws -> HostServicePaths {
        try HostServicePaths.managed(namespace: namespace, build: key ?? published.key,
                                     base: runtimeBase)
    }

    /// Register and select a managed runtime exactly as a previous bootstrap
    /// would: the per-build catalogue owns the Host ID and the directory stores
    /// the durable selection.
    func registerAndActivate() async throws -> HostRuntimeRecord {
        let keyed = hostDirectory.appendingPathComponent(published.key.rawValue, isDirectory: true)
        let catalogue = keyed.appendingPathComponent("Catalogue", isDirectory: true)
        try FileManager.default.createDirectory(at: keyed, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: catalogue, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let store = try SessionStore(directory: catalogue, managed: true,
                                     namespace: namespace,
                                     layout: directory.managedSessionLayout)
        let runtime = HostRuntimeRecord(
            key: published.key, hostID: store.hostID, namespace: namespace,
            bundleRelativePath: published.bundleRelativePath, phase: .ready)
        try await directory.register(runtime)
        let revision = try await directory.snapshot().revision
        try await directory.activate(published.key, order: nil,
                                     expectedRevision: revision, explicit: true)
        return runtime
    }

    func verified(_ runtime: HostRuntimeRecord) -> HostVerifiedPublishedRuntime? {
        guard runtime.key == published.key,
              runtime.bundleRelativePath == published.bundleRelativePath else { return nil }
        return HostVerifiedPublishedRuntime(
            published: published,
            identity: HostRuntimeTreeIdentity(entries: [
                .init(path: "", device: 1, inode: 1, mode: 0o40700, size: 0,
                      modifiedSeconds: 0, modifiedNanoseconds: 0, linkCount: 1)
            ]))
    }

    func info(_ runtime: HostRuntimeRecord, generation: UUID) -> HostRuntimeInfo {
        HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "test", build: "1",
                hostBuild: HostBuildIdentity(key: runtime.key, inputsSchema: 1)),
            hostID: runtime.hostID, generation: generation,
            openCodeLaunchRevision: 7, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1,
            maintenanceRevision: 1, surfaceLifecycleRevision: 1)
    }

    func retirement(
        published: @escaping @Sendable (HostRuntimeRecord) async throws
            -> HostVerifiedPublishedRuntime?,
        generation: @escaping @Sendable (HostRuntimeRecord) async throws -> UUID?
    ) -> HostRetirementDependencies {
        HostRetirementDependencies(
            peerInfo: { runtime in
                guard let generation = try await generation(runtime) else { return nil }
                return self.info(runtime, generation: generation)
            },
            prepareRetirement: { _, _ in throw HostLifecycleIssue.unsupported },
            endForMaintenance: { _, _ in throw HostLifecycleIssue.unsupported },
            maintenanceStatus: { _, _ in throw HostLifecycleIssue.unsupported },
            published: { runtime in try await published(runtime) },
            retireRuntime: { runtime, _ in .deferred(runtime.key, .unavailable) },
            reconcileRetirement: { runtime, _ in .deferred(runtime.key, .unavailable) },
            acquireRestorationGuard: { _ in throw HostLifecycleIssue.unavailable })
    }
}

private final class BootstrapCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class BootstrapGenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generations: [HostBuildKey: UUID] = [:]

    func set(_ generation: UUID, for key: HostBuildKey) {
        lock.withLock { generations[key] = generation }
    }

    func generation(for key: HostBuildKey) -> UUID? {
        lock.withLock { generations[key] }
    }
}

private enum BootstrapTestError: Error { case publishedTargetMissing }

/// Records the selection notifications a controller publishes to endpoint
/// subscribers. The review fix reads this authoritative source, so a competing
/// driver's committed owner must reach it.
private final class BootstrapSelectionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var selections: [String] = []

    func append(_ selection: HostLifecycleSelection) {
        let value: String
        switch selection {
        case .managed(let runtime, _, _): value = "managed:\(runtime.key.rawValue)"
        case .legacy: value = "legacy"
        case .managedBootstrap: value = "bootstrap"
        case .adoptionPending: value = "adoptionPending"
        case .blocked(let issue): value = "blocked:\(issue.rawValue)"
        }
        lock.withLock { selections.append(value) }
    }

    func containsManaged(_ key: HostBuildKey) -> Bool {
        lock.withLock { selections.contains("managed:\(key.rawValue)") }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostManagedBootstrapTests {
    private func controller(_ fixture: ManagedBootstrapFixture,
                            target: @escaping @Sendable () async throws
                                -> HostPublishedRuntime,
                            legacyCalls: BootstrapCallCounter,
                            managedCalls: BootstrapCallCounter,
                            generations: BootstrapGenerationBox,
                            order: HostDistributionOrder? = nil) throws
        -> HostLifecycleController {
        let retirement = fixture.retirement(
            published: { runtime in fixture.verified(runtime) },
            generation: { runtime in generations.generation(for: runtime.key) })
        return HostLifecycleController(
            directory: fixture.directory,
            adoption: LegacyHostAdoption(directory: fixture.directory,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: try fixture.legacyPaths,
            legacyCatalogue: fixture.legacyCatalogue,
            baseDirectory: fixture.baseDirectory,
            managedPaths: { namespace, key in
                try HostServicePaths.managed(namespace: namespace, build: key,
                                             base: fixture.runtimeBase)
            },
            targetProvider: target,
            legacyEnsure: { legacyCalls.increment() },
            managedEnsure: { runtime, _ in
                managedCalls.increment()
                let generation = UUID()
                generations.set(generation, for: runtime.key)
                try await fixture.directory.publishExecutingGeneration(
                    HostReference(hostID: runtime.hostID, generation: generation),
                    build: runtime.key)
            },
            retirement: retirement,
            distributionOrder: order)
    }

    /// The verified first bootstrap selects its only authenticated build through
    /// the durable active-key transaction, and a restart selects that owner
    /// without staging, restarting or reviving the legacy singleton.
    @Test func cleanBootstrapActivatesQualifiedCandidateAndSurvivesRestart() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let legacy = BootstrapCallCounter(), managed = BootstrapCallCounter()
        let generations = BootstrapGenerationBox()
        let controller = try controller(fixture, target: { fixture.published },
                                        legacyCalls: legacy, managedCalls: managed,
                                        generations: generations,
                                        order: HostDistributionOrder(
                                        channel: HostDeploymentNamespace.production,
                                        major: 0, minor: 1, patch: 0, build: 1))

        let initial = await controller.hostSelection()
        if case .legacy = initial {
            Issue.record("A verified clean bootstrap must never select the legacy singleton")
        }

        let activation = await controller.activateBundledCandidate()
        #expect(activation == .activated(fixture.published.key))
        let snapshot = try await fixture.directory.snapshot()
        #expect(snapshot.active == fixture.published.key)
        #expect(snapshot.runtimes.first { $0.key == fixture.published.key }?.phase == .active)
        #expect(managed.count == 1)
        #expect(legacy.count == 0)

        let reopened = try HostDirectoryStore(directory: fixture.hostDirectory, create: false)
        let restartLegacy = BootstrapCallCounter(), restartManaged = BootstrapCallCounter()
        let restartRetirement = fixture.retirement(
            published: { runtime in fixture.verified(runtime) },
            generation: { runtime in generations.generation(for: runtime.key) })
        let restart = HostLifecycleController(
            directory: reopened,
            adoption: LegacyHostAdoption(directory: reopened,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: try fixture.legacyPaths,
            legacyCatalogue: fixture.legacyCatalogue,
            baseDirectory: fixture.baseDirectory,
            managedPaths: { namespace, key in
                try HostServicePaths.managed(namespace: namespace, build: key,
                                             base: fixture.runtimeBase)
            },
            targetProvider: { fixture.published },
            legacyEnsure: { restartLegacy.increment() },
            managedEnsure: { runtime, _ in
                restartManaged.increment()
                let generation = UUID()
                generations.set(generation, for: runtime.key)
                try await reopened.publishExecutingGeneration(
                    HostReference(hostID: runtime.hostID, generation: generation),
                    build: runtime.key)
            },
            retirement: restartRetirement,
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 1, build: 1))

        switch await restart.hostSelection() {
        case .managed(let runtime, _, _):
            #expect(runtime.key == fixture.published.key)
        case .legacy:
            Issue.record("A restart must select the durable managed owner")
        default:
            Issue.record("A restart with an active owner must select it")
        }
        #expect(await restart.activateBundledCandidate() == .current(fixture.published.key))
        #expect(restartManaged.count == 0,
                "A same-key launch must not stage or restart the incumbent")
        try await BackgroundHostService.ensureRunning(using: restart)
        #expect(restartLegacy.count == 0)
        #expect(try await reopened.snapshot().active == fixture.published.key)
    }

    /// A clean bootstrap whose bundled candidate cannot be authenticated fails
    /// closed. It must never create or register the legacy singleton, and the
    /// empty verified directory stays admitted for a later retry.
    @Test func cleanBootstrapNeverFallsBackToLegacyWhenCandidateFails() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let legacy = BootstrapCallCounter(), managed = BootstrapCallCounter()
        let generations = BootstrapGenerationBox()
        let controller = try controller(
            fixture,
            target: { throw HostRuntimeDeploymentError.invalidBundle },
            legacyCalls: legacy, managedCalls: managed,
            generations: generations,
            order: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 0, build: 1))

        let activation = await controller.activateBundledCandidate()
        guard case .failed(_, let issue) = activation else {
            Issue.record("A malformed bundled candidate must fail activation: \(activation)")
            return
        }
        #expect(issue == .invalidRuntime)
        switch await controller.hostSelection() {
        case .legacy:
            Issue.record("A bootstrap candidate fault is not legacy installation evidence")
        default:
            break
        }
        await #expect(throws: (any Error).self) {
            try await controller.ensureSelectedHostRunning()
        }
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
        #expect(try await fixture.directory.snapshot().active == nil)
    }

    /// A damaged legacy endpoint is not evidence about the managed owner. Once
    /// an owner is authenticated and selected, lifecycle selection and a
    /// same-key refresh must not inspect that legacy lock.
    @Test func damagedLegacyEndpointDoesNotBlockVerifiedManagedSelection() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let runtime = try await fixture.registerAndActivate()
        let generations = BootstrapGenerationBox()
        generations.set(UUID(), for: runtime.key)
        let legacyCalls = BootstrapCallCounter(), managedCalls = BootstrapCallCounter()
        let controller = try controller(fixture, target: { fixture.published },
                                        legacyCalls: legacyCalls, managedCalls: managedCalls,
                                        generations: generations,
                                        order: HostDistributionOrder(
                                            channel: HostDeploymentNamespace.production,
                                            major: 0, minor: 1, patch: 2, build: 1))

        // Replace the prospective pre-managed endpoint directory with an
        // unreadable node. Resolving it as the legacy source would now fail.
        let legacy = try fixture.legacyPaths
        try FileManager.default.removeItem(at: legacy.directory)
        try Data().write(to: legacy.directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: legacy.directory.path)

        switch await controller.hostSelection() {
        case .managed(let selected, _, _):
            #expect(selected.key == runtime.key)
        case .legacy:
            Issue.record("A damaged legacy lock must not select the legacy owner")
        default:
            Issue.record("The authenticated managed owner must remain selectable")
        }
        #expect(await controller.activateBundledCandidate() == .current(runtime.key))
        #expect(managedCalls.count == 0)
        #expect(legacyCalls.count == 0)
        try await controller.ensureSelectedHostRunning()
        #expect(legacyCalls.count == 0)
    }

    /// A concurrent driver that commits the same selection first must not make
    /// the loser restart, retire or replace it. The loser observes the winner
    /// and re-reads the durable selection.
    @Test func competingBootstrapDriversConvergeOnOneOwner() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let generations = BootstrapGenerationBox()
        let legacyA = BootstrapCallCounter(), legacyB = BootstrapCallCounter()
        let managedA = BootstrapCallCounter(), managedB = BootstrapCallCounter()

        func driver(_ managed: BootstrapCallCounter,
                    legacy: BootstrapCallCounter) -> HostLifecycleController {
            let retirement = fixture.retirement(
                published: { runtime in fixture.verified(runtime) },
                generation: { runtime in generations.generation(for: runtime.key) })
            return HostLifecycleController(
                directory: fixture.directory,
                adoption: LegacyHostAdoption(directory: fixture.directory,
                                              registrationEvidence: { .notRegistered }),
                legacyPaths: try! fixture.legacyPaths,
                legacyCatalogue: fixture.legacyCatalogue,
                baseDirectory: fixture.baseDirectory,
                managedPaths: { namespace, key in
                    try HostServicePaths.managed(namespace: namespace, build: key,
                                                 base: fixture.runtimeBase)
                },
                targetProvider: { fixture.published },
                legacyEnsure: { legacy.increment() },
                managedEnsure: { runtime, _ in
                    managed.increment()
                    let generation = UUID()
                    generations.set(generation, for: runtime.key)
                    try await fixture.directory.publishExecutingGeneration(
                        HostReference(hostID: runtime.hostID, generation: generation),
                        build: runtime.key)
                },
                retirement: retirement,
                distributionOrder: HostDistributionOrder(
                    channel: HostDeploymentNamespace.production,
                    major: 0, minor: 1, patch: 0, build: 1))
        }

        let first = driver(managedA, legacy: legacyA)
        let second = driver(managedB, legacy: legacyB)
        let observed = BootstrapSelectionLog()
        let observer = await second.addSelectionObserver { observed.append($0) }
        defer { Task { await second.removeSelectionObserver(observer) } }
        async let a = first.activateBundledCandidate()
        async let b = second.activateBundledCandidate()
        let outcomeA = await a, outcomeB = await b

        let snapshot = try await fixture.directory.snapshot()
        #expect(snapshot.active == fixture.published.key)
        #expect(snapshot.runtimes.filter { $0.phase == .active }.count == 1)
        #expect(legacyA.count == 0 && legacyB.count == 0)
        let activated = [outcomeA, outcomeB].filter { $0 == .activated(fixture.published.key) }
        #expect(activated.count <= 1, "Only one driver may commit the selection")
        for outcome in [outcomeA, outcomeB] {
            switch outcome {
            case .activated, .current:
                break
            case .failed(_, let issue):
                // The loser can observe the winner's generation publication
                // before that winner commits; it must not substitute a second
                // owner or restart anything. Later selection reads the winner.
                #expect(issue == .staleReview || issue == .unavailable)
            case .approvalRequired:
                Issue.record("A verified first bootstrap needs no approval")
            case .skipped:
                Issue.record("Every bootstrap driver must evaluate the candidate")
            }
        }
        switch await second.hostSelection() {
        case .managed(let runtime, _, _):
            #expect(runtime.key == fixture.published.key)
        default:
            Issue.record("The losing driver must read the durable winner")
        }
        // A connection pass republishes the authoritative selection so a
        // subscriber moves without an Upgrade click or a new runtime summary.
        _ = await second.reconcileOnConnection()
        #expect(observed.containsManaged(fixture.published.key))
        #expect(try await fixture.directory.snapshot().runtimes
            .filter { $0.phase == .ready }.isEmpty)
    }

    /// A published runtime with no durable managed origin is not a bootstrap.
    /// The legacy owner stays selected so an existing installation cannot lose
    /// its singleton merely because a managed row appeared.
    @Test func compatibilityBootstrapKeepsLegacySelection() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let compatRoot = fixture.root.appendingPathComponent("CompatDirectory", isDirectory: true)
        try FileManager.default.createDirectory(at: compatRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let compatibility = try HostDirectoryStore(directory: compatRoot,
                                                   verifiedFreshNamespace: false)
        let legacy = BootstrapCallCounter(), managed = BootstrapCallCounter()
        let generations = BootstrapGenerationBox()
        let retirement = fixture.retirement(
            published: { runtime in
                throw BootstrapTestError.publishedTargetMissing
            },
            generation: { runtime in generations.generation(for: runtime.key) })
        let controller = HostLifecycleController(
            directory: compatibility,
            adoption: LegacyHostAdoption(directory: compatibility,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: try fixture.legacyPaths,
            legacyCatalogue: fixture.legacyCatalogue,
            baseDirectory: fixture.baseDirectory,
            managedPaths: { namespace, key in
                try HostServicePaths.managed(namespace: namespace, build: key,
                                             base: fixture.runtimeBase)
            },
            targetProvider: { fixture.published },
            legacyEnsure: { legacy.increment() },
            managedEnsure: { runtime, _ in
                managed.increment()
                let generation = UUID()
                generations.set(generation, for: runtime.key)
                try await compatibility.publishExecutingGeneration(
                    HostReference(hostID: runtime.hostID, generation: generation),
                    build: runtime.key)
            },
            retirement: retirement,
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 0, build: 1))

        switch await controller.hostSelection() {
        case .legacy:
            break
        default:
            Issue.record("Only positive clean bootstrap evidence closes the legacy path")
        }
    }

    /// The first catalogue connection is resolved from durable selection before
    /// the replacement candidate is authenticated. A malformed bundled support
    /// app must not hide a healthy managed incumbent.
    @Test func firstEndpointResolutionKeepsManagedIncumbentOnCandidateFault() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let runtime = try await fixture.registerAndActivate()
        let generations = BootstrapGenerationBox()
        generations.set(UUID(), for: runtime.key)
        let legacy = BootstrapCallCounter(), managed = BootstrapCallCounter()
        let controller = try controller(
            fixture, target: { throw HostRuntimeDeploymentError.invalidBundle },
            legacyCalls: legacy, managedCalls: managed,
            generations: generations,
            order: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 3, build: 1))
        let peer = BootstrapPeer(record: runtime, generation: UUID())
        let facade = MultiplexedTerminalHost(directory: fixture.directory,
                                             catalogueBase: fixture.root,
                                             connect: { _ in peer })
        let legacyPeer = BootstrapLegacyHost()
        let switchHost = BackgroundHostSwitch(
            controller: controller, facade: facade, legacy: legacyPeer)

        let created = try await switchHost.create(BootstrapTestLaunch.spec)
        #expect(await peer.createdIDs == [created.id])
        #expect(await legacyPeer.createCount == 0,
                "A malformed candidate must not route new work to the legacy Host")
        #expect(legacy.count == 0)
        await switchHost.disconnect()
        await facade.disconnect()
    }

    /// A candidate fault on a clean bootstrap is reported as that fault. It is
    /// not collapsed into namespace loss and never falls back to legacy.
    @Test func firstEndpointResolutionReportsCandidateFaultWithoutLegacyFallback() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let generations = BootstrapGenerationBox()
        let legacy = BootstrapCallCounter(), managed = BootstrapCallCounter()
        let controller = try controller(
            fixture, target: { throw HostRuntimeDeploymentError.invalidBundle },
            legacyCalls: legacy, managedCalls: managed,
            generations: generations,
            order: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 5, build: 1))
        let facade = MultiplexedTerminalHost(
            directory: fixture.directory, catalogueBase: fixture.root,
            connect: { _ in throw TerminalHostError.notRunning })
        let legacyPeer = BootstrapLegacyHost()
        let switchHost = BackgroundHostSwitch(
            controller: controller, facade: facade, legacy: legacyPeer)

        await #expect(throws: (any Error).self) {
            _ = try await switchHost.create(BootstrapTestLaunch.spec)
        }
        #expect(await switchHost.availabilityProblem()
            == Strings.hostLifecycleIssue(.invalidRuntime))
        #expect(legacy.count == 0)
        #expect(await legacyPeer.createCount == 0)
        #expect(try await fixture.directory.snapshot().active == nil)
        await switchHost.disconnect()
        await facade.disconnect()
    }

    /// A clean first launch resolves through the managed bootstrap. The legacy
    /// singleton is never registered, connected or asked to create anything.
    @Test func cleanFirstEndpointResolutionNeverCreatesLegacySingleton() async throws {
        let fixture = try await ManagedBootstrapFixture()
        defer { fixture.remove() }
        let generations = BootstrapGenerationBox()
        let legacy = BootstrapCallCounter(), managed = BootstrapCallCounter()
        let controller = try controller(
            fixture, target: { fixture.published },
            legacyCalls: legacy, managedCalls: managed,
            generations: generations,
            order: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 4, build: 1))
        let facade = MultiplexedTerminalHost(
            directory: fixture.directory, catalogueBase: fixture.root,
            connect: { record in
                guard let generation = generations.generation(for: record.key) else {
                    throw BootstrapTestError.publishedTargetMissing
                }
                return BootstrapPeer(record: record, generation: generation)
            })
        let legacyPeer = BootstrapLegacyHost()
        let switchHost = BackgroundHostSwitch(
            controller: controller, facade: facade, legacy: legacyPeer)

        let created = try await switchHost.create(BootstrapTestLaunch.spec)
        #expect(created.harness == .shell)
        #expect(managed.count == 1, "The verified first bootstrap starts its only build")
        #expect(legacy.count == 0)
        #expect(await legacyPeer.createCount == 0,
                "A clean namespace must never create the legacy singleton")
        #expect(try await fixture.directory.snapshot().active == fixture.published.key)
        await switchHost.disconnect()
        await facade.disconnect()
    }
}

private enum BootstrapTestLaunch {
    static let spec = TerminalLaunchSpec(
        executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
        title: "bootstrap", harness: .shell)
}

/// Minimal managed owner used by the switch regressions. It performs no PTY
/// work; it only answers identity/catalogue/create requests.
private actor BootstrapPeer: HostLifecyclePeer {
    private let record: HostRuntimeRecord
    private let info: HostRuntimeInfo
    private(set) var createdIDs: [TerminalSessionID] = []

    init(record: HostRuntimeRecord, generation: UUID) {
        self.record = record
        info = HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "test", build: "1",
                hostBuild: HostBuildIdentity(key: record.key, inputsSchema: 1)),
            hostID: record.hostID, generation: generation,
            openCodeLaunchRevision: 7, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1,
            maintenanceRevision: 1, surfaceLifecycleRevision: 1)
    }

    func runtimeInfo() async -> HostRuntimeInfo? { info }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? { info }
    func sessions() async -> [TerminalSession] { [] }
    func availabilityProblem() async -> String? { nil }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        AsyncStream { continuation in
            continuation.yield([])
            continuation.finish()
        }
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        let session = TerminalSession(id: TerminalSessionID(), title: spec.title,
                                      workingDirectory: spec.workingDirectory,
                                      harness: spec.harness, process: .running)
        createdIDs.append(session.id)
        return session
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.notRunning
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        throw TerminalHostError.notRunning
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        throw TerminalHostError.notRunning
    }
    func terminate(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func forget(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) async {}
    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
    }
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
}

/// Legacy stand-in that only records whether the switch ever called it.
private actor BootstrapLegacyHost: TerminalHost {
    private(set) var createCount = 0

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        createCount += 1
        throw TerminalHostError.notRunning
    }
    func sessions() async -> [TerminalSession] { [] }
    func availabilityProblem() async -> String? { nil }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        AsyncStream { continuation in
            continuation.yield([])
            continuation.finish()
        }
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.notRunning
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        throw TerminalHostError.notRunning
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        throw TerminalHostError.notRunning
    }
    func terminate(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func forget(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) async {}
}
#endif
