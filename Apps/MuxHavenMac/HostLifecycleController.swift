#if os(macOS)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenHost

/// The owned background-Host choice before the UI is wired to the eventual
/// multiplexed facade. `legacy` is display-only compatibility while waiting;
/// `adoptionReady` forbids automatic singleton registration; `managedBootstrap`
/// names a verified clean first managed directory that has not committed an
/// owner yet; `managed` names the exact verified support runtime.
enum HostLifecycleSelection: Sendable {
    case legacy(paths: HostServicePaths, catalogue: URL)
    case adoptionPending
    case managedBootstrap
    case managed(runtime: HostRuntimeRecord, paths: HostServicePaths, catalogue: URL)
    case blocked(HostLifecycleIssue)
}

/// Outcome of one normal bundled-candidate evaluation. Only a verified newer
/// production tuple activates automatically; every other uncertain provenance
/// or failure leaves the current selection in place and waits for an explicit
/// user choice.
enum HostCandidateActivation: Equatable, Sendable {
    case skipped
    case current(HostBuildKey)
    case activated(HostBuildKey)
    case approvalRequired(HostBuildKey?)
    case failed(HostBuildKey?, HostLifecycleIssue)
}

/// Narrow external boundary for the legacy singleton's own service lifecycle.
/// The controller owns ordering and never imports ServiceManagement; production
/// wiring stays in `BackgroundHostService`. Tests inject a controlled fake at
/// this boundary without replacing any controller logic.
struct LegacyHostServiceBoundary: Sendable {
    typealias ValidateBundle = @Sendable (String) async throws -> Void
    typealias Unregister = @Sendable () async throws -> HostServiceRegistration

    let validateBundle: ValidateBundle
    let unregister: Unregister
}

/// One bounded connection/reconnection reconciliation. `update` is the durable
/// result of the maintenance recovery performed by that pass; `retirements`
/// carries every guarded retirement outcome; `issues` names blocking storage or
/// authority failures that prevented the pass from being trusted.
struct HostLifecycleReconciliation: Equatable, Sendable {
    let update: HostUpdateResult?
    let retirements: [HostRetirementResult]
    let issues: [HostLifecycleIssue]
    /// Failures attributable to one owner. They stay visible in the report but
    /// do not become a global storage/authority verdict for every connection.
    let ownerIssues: [UUID: HostLifecycleIssue]

    init(update: HostUpdateResult?, retirements: [HostRetirementResult],
         issues: [HostLifecycleIssue], ownerIssues: [UUID: HostLifecycleIssue] = [:]) {
        self.update = update
        self.retirements = retirements
        self.issues = issues
        self.ownerIssues = ownerIssues
    }
}

/// Mac-side coordinator for one-time legacy adoption. Registration and service
/// commands remain injected external boundaries; Host only receives typed
/// observed registration evidence and never imports ServiceManagement.
actor HostLifecycleController {
    typealias TargetProvider = @Sendable () async throws -> HostPublishedRuntime
    typealias LegacyEnsure = @Sendable () async throws -> Void
    typealias ManagedPaths = @Sendable (String, HostBuildKey) throws -> HostServicePaths
    /// Resolves both pre-upgrade locations for the legacy singleton. Every
    /// lifecycle operation calls this once and pins that endpoint generation
    /// for inspect, stop, wait, proof and adoption.
    typealias LegacyEndpoints = @Sendable () throws -> HostServiceEndpoints
    typealias ManagedEnsure = @Sendable (HostRuntimeRecord, URL) async throws -> Void

    private let directory: HostDirectoryStore
    private let adoption: LegacyHostAdoption
    private let legacyPaths: HostServicePaths
    private let legacyEndpoints: LegacyEndpoints
    private let managedPaths: ManagedPaths
    private let legacyCatalogue: URL
    private let baseDirectory: URL
    /// Protection from retirement only; publication and activation still authenticate afresh.
    private var authenticatedBundledKey: HostBuildKey?
    private let targetProvider: TargetProvider
    private let legacyEnsure: LegacyEnsure
    private let managedEnsure: ManagedEnsure
    private let legacyService: LegacyHostServiceBoundary?
    private let retirement: HostRetirementDependencies?
    /// Desktop distribution provenance for a normal candidate activation. A
    /// missing value deliberately has no automatic ordering authority.
    private let distributionOrder: HostDistributionOrder?
    private var lastReconciliationValue: HostLifecycleReconciliation?
    /// Endpoint-switch observers. The production background switch registers one
    /// for each catalogue subscriber so an adoption moves that subscriber to the
    /// managed endpoint and cancels the old one.
    typealias SelectionObserver = @Sendable (HostLifecycleSelection) -> Void
    var selectionObservers: [UUID: SelectionObserver] = [:]
    private var lastRetirementPass: (results: [HostRetirementResult],
                                     issues: [HostLifecycleIssue])?
    /// Set before the first await of the explicit adoption action and held
    /// through unregistration and the existing adoption transaction. Actor
    /// reentrancy therefore cannot start a new legacy singleton.
    private var adoptionInProgress = false
    /// Ensures already inside the injected registration/kickstart boundary when
    /// adoption starts. They must drain before the stop sequence begins.
    private var inFlightLegacyEnsures: Set<UUID> = []
    private let legacyExitWaitTimeout: Duration
    private static let legacyEnsureDrainTimeout: Duration = .seconds(10)

    init(directory: HostDirectoryStore,
         adoption: LegacyHostAdoption,
         legacyPaths: HostServicePaths,
         legacyCatalogue: URL,
         baseDirectory: URL,
         managedPaths: ManagedPaths? = nil,
         legacyEndpoints: LegacyEndpoints? = nil,
         legacyExitWaitTimeout: Duration = .seconds(10),
         authenticatedBundledKey: HostBuildKey? = nil,
         targetProvider: @escaping TargetProvider,
         legacyEnsure: @escaping LegacyEnsure,
         managedEnsure: @escaping ManagedEnsure,
         legacyService: LegacyHostServiceBoundary? = nil,
         retirement: HostRetirementDependencies? = nil,
         distributionOrder: HostDistributionOrder? = nil) {
        self.directory = directory
        self.adoption = adoption
        self.legacyPaths = legacyPaths
        self.legacyEndpoints = legacyEndpoints ?? {
            HostServiceEndpoints(primary: legacyPaths, companions: [])
        }
        self.legacyExitWaitTimeout = legacyExitWaitTimeout
        self.managedPaths = managedPaths ?? { namespace, key in
            try HostServicePaths.managed(
                namespace: namespace, build: key,
                base: FileManager.default.temporaryDirectory)
        }
        self.legacyCatalogue = legacyCatalogue
        self.baseDirectory = baseDirectory
        self.authenticatedBundledKey = authenticatedBundledKey
        self.targetProvider = targetProvider
        self.legacyEnsure = legacyEnsure
        self.managedEnsure = managedEnsure
        self.legacyService = legacyService
        self.retirement = retirement
        self.distributionOrder = distributionOrder
    }

    private func resolveLegacyEndpoints() throws -> HostServiceEndpoints {
        do { return try pinnedLegacySource(try legacyEndpoints()) }
        catch let issue as HostLifecycleIssue { throw issue }
        catch { throw HostLifecycleIssue.unavailable }
    }

    /// Pin the endpoint that is actually running a legacy writer for this whole
    /// operation. A held durable endpoint wins even before it listens; a held
    /// temporary Host is used only while the durable endpoint is idle; an
    /// unreadable endpoint is never idle. The other existing location becomes a
    /// companion that the same operation must also prove stopped and hold.
    private func pinnedLegacySource(_ endpoints: HostServiceEndpoints) throws
        -> HostServiceEndpoints {
        let active: HostServicePaths
        do { active = try HostServicePaths.active(endpoints) }
        catch { throw HostLifecycleIssue.unavailable }
        let companions = endpoints.all.filter { $0.directory != active.directory }
        return HostServiceEndpoints(primary: active, companions: companions)
    }

    func adoptionState() async -> LegacyAdoptionState {
        do { return await adoptionState(resolved: try resolveLegacyEndpoints()) }
        catch let issue as HostLifecycleIssue { return .blocked(issue) }
        catch { return .blocked(.unavailable) }
    }

    /// Inspect the endpoint that is actually running a legacy writer. A held
    /// durable endpoint wins even before it listens; an unreadable endpoint is
    /// never treated as idle and never falls back to the other location.
    private func adoptionState(resolved endpoints: HostServiceEndpoints) async
        -> LegacyAdoptionState {
        do {
            return try await adoption.inspect(paths: endpoints.primary,
                                              catalogue: legacyCatalogue)
        } catch let issue as HostLifecycleIssue { return .blocked(issue) }
        catch { return .blocked(.storageUnavailable) }
    }

    /// One explicit UI action: stop an idle legacy Host through the existing
    /// RPC, wait for its actual process/lock exit, then take the single source
    /// instance lock and hold it through bundle validation, the real service
    /// unregistration and the entire adoption transaction. The owned lock is
    /// the cross-GUI authority: another process cannot open the catalogue or
    /// acquire the lock between those effects. The in-progress fence is set
    /// before the first await and blocks every new legacy ensure/kickstart
    /// until the whole sequence ends.
    @discardableResult
    func adoptLegacyHostSafely() async throws -> LegacyAdoptionState {
        do {
            let result = try await performAdoptLegacyHostSafely()
            await publishSelectionChange()
            return result
        } catch {
            await publishSelectionChange()
            throw error
        }
    }

    private func performAdoptLegacyHostSafely() async throws -> LegacyAdoptionState {
        guard !adoptionInProgress else { throw Self.adoptionInProgressError() }
        adoptionInProgress = true
        defer { adoptionInProgress = false }
        try await waitForInFlightLegacyEnsures()
        guard let legacyService else { throw HostLifecycleIssue.unavailable }
        try Task.checkCancellation()

        // Resolve the actual source once and pin it: inspect, stop, exit proof
        // and the adoption transaction must all use this same generation.
        let endpoints = try resolveLegacyEndpoints()

        switch await adoptionState(resolved: endpoints) {
        case .adopted:
            return .adopted
        case .blocked(let issue):
            throw issue
        case .ready, .waitingForSafeStop:
            break
        }

        // Capture the exact inode/generation identities before stopping. Exit
        // evidence must be the same generation at every location; a replaced or
        // missing original lock refuses instead of being recreated or treated
        // as idle.
        let identities = try captureLegacyIdentities(endpoints)
        // Companions can be pure guards owned by this same Host, not RPC peers.
        // Stop only the pinned source; every companion still participates in
        // the original-identity wait and exclusive ownership proof below.
        switch HostServiceOwnership.executionState(paths: endpoints.primary) {
        case .idle:
            break
        case .held:
            try await stopLegacyIfIdle(paths: endpoints.primary)
        case .unknown:
            throw HostLifecycleIssue.unavailable
        }
        try await waitForLegacyExit(endpoints: endpoints, identities: identities)
        try Task.checkCancellation()

        // Acquire every original instance lock only after the legacy process
        // actually exited. From here this action owns both locations: an
        // observation-only idle check is never the authority for validation,
        // unregistration or the adoption transaction.
        let ownership = try acquireLegacySource(endpoints, identities: identities)
        defer { withExtendedLifetime(ownership) {} }

        return try await completeSafeStop(service: legacyService, endpoints: endpoints,
                                          ownership: ownership)
    }

    private func captureLegacyIdentities(_ endpoints: HostServiceEndpoints) throws
        -> [HostServiceOwnership.OriginalLockIdentity?] {
        do {
            return try endpoints.all.map {
                try HostServiceOwnership.originalIdentity(paths: $0)
            }
        } catch { throw HostLifecycleIssue.unavailable }
    }

    private func acquireLegacySource(
        _ endpoints: HostServiceEndpoints,
        identities: [HostServiceOwnership.OriginalLockIdentity?]
    ) throws -> HostServiceOwnership {
        do {
            let ownership = try HostServiceOwnership.acquireExistingForRetirement(
                endpoints: endpoints)
            // Close the wait-to-acquisition race: a newly substituted inode is
            // not proof for the source generation we stopped.
            for (path, identity) in zip(endpoints.all, identities) {
                guard try HostServiceOwnership.matchesOriginalIdentity(
                    paths: path, identity: identity) else {
                    throw HostLifecycleIssue.unavailable
                }
            }
            try ownership.validateOriginalIdentity()
            return ownership
        } catch { throw HostLifecycleIssue.unavailable }
    }

    /// Validate, unregister and adopt while the caller holds the source
    /// instance lock. Every exit — success, throw, requiresApproval or
    /// cancellation — releases the lock when `adoptLegacyHostSafely` leaves
    /// scope; the object is never retained by this actor afterwards.
    private func completeSafeStop(service: LegacyHostServiceBoundary,
                                  endpoints: HostServiceEndpoints,
                                  ownership: HostServiceOwnership) async throws
        -> LegacyAdoptionState {
        try validateOwnedSource(ownership)
        try await service.validateBundle(endpoints.primary.namespace)
        try Task.checkCancellation()
        try validateOwnedSource(ownership)

        let registration = try await service.unregister()
        switch registration {
        case .notRegistered:
            break
        case .requiresApproval:
            throw HostLifecycleIssue.approvalRequired
        case .enabled, .unavailable:
            throw HostLifecycleIssue.cleanupIncomplete
        }
        try Task.checkCancellation()
        try validateOwnedSource(ownership)
        return try await adoptLegacyAfterSafeStop(ownership: ownership,
                                                  endpoints: endpoints)
    }

    /// Recheck every owned descriptor, named lock entry and runtime directory
    /// before each destructive step. A replaced pathname is an unavailable
    /// source, never a reason to continue on observation-only evidence.
    private func validateOwnedSource(_ ownership: HostServiceOwnership) throws {
        do {
            try ownership.validateOriginalIdentity()
        } catch {
            throw HostLifecycleIssue.unavailable
        }
    }

    /// The only adoption entry point. It rechecks the exact stopped/unregistered
    /// source inside the Host actor after staging the verified target; a busy or
    /// changed source never exports its catalogue.
    @discardableResult
    func adoptLegacyAfterSafeStop() async throws -> LegacyAdoptionState {
        let endpoints = try resolveLegacyEndpoints()
        switch await adoptionState(resolved: endpoints) {
        case .adopted:
            return .adopted
        case .ready:
            break
        case .waitingForSafeStop:
            throw HostLifecycleIssue.approvalRequired
        case .blocked(let issue):
            throw issue
        }
        // The resume entry owns the same exclusion as the explicit safe stop;
        // it never adopts on observation-only evidence.
        let identities = try captureLegacyIdentities(endpoints)
        let ownership = try acquireLegacySource(endpoints, identities: identities)
        defer { withExtendedLifetime(ownership) {} }
        try validateOwnedSource(ownership)
        return try await adoptLegacyAfterSafeStop(ownership: ownership,
                                                  endpoints: endpoints)
    }

    /// Owned variant for the explicit safe-stop action. `adoptionState()` would
    /// report the source as waiting because this action itself holds the lock,
    /// so the owned path does not treat that observation as unlock evidence: it
    /// still surfaces a blocked source, then proceeds on the owned proof. The
    /// Host entry rechecks registration and original identity under that exact
    /// lock before any durable effect, and the success value is derived from the
    /// durable adopted row rather than re-inspecting while the action still owns
    /// the lock. External inspection stays unchanged.
    private func adoptLegacyAfterSafeStop(ownership: HostServiceOwnership,
                                          endpoints: HostServiceEndpoints) async throws
        -> LegacyAdoptionState {
        switch await adoptionState(resolved: endpoints) {
        case .adopted:
            return .adopted
        case .blocked(let issue):
            throw issue
        case .ready, .waitingForSafeStop:
            break
        }
        let target = try await preparedAdoptionTarget()
        try await adoption.adoptStopped(paths: endpoints.primary,
                                        catalogue: legacyCatalogue,
                                        target: target, borrowing: ownership)
        guard try await directory.legacyAdoption()?.phase == .adopted else {
            throw HostLifecycleIssue.staleReview
        }
        return .adopted
    }

    func hostSelection() async -> HostLifecycleSelection {
        if adoptionInProgress { return .adoptionPending }
        // Durable managed authority is decided before any pre-managed endpoint
        // is resolved. A damaged legacy lock is not evidence about a managed
        // owner, and a verified clean bootstrap never needs one.
        let origin: HostDirectoryStore.ManagedOrigin
        do { origin = try await directory.managedOrigin() }
        catch { return .blocked(mapIssue(error)) }
        if adoptionInProgress { return .adoptionPending }
        if let row = origin.adoption {
            guard row.phase == .adopted else { return .adoptionPending }
            // Validate immutable adoption provenance against its saved target
            // and archive, but pass the prospective source location so an
            // unreadable legacy endpoint cannot gate the managed owner.
            do {
                guard case .adopted = try await adoption.inspect(
                    paths: legacyPaths, catalogue: legacyCatalogue) else {
                    return .blocked(.invalidRuntime)
                }
            } catch let issue as HostLifecycleIssue {
                return .blocked(issue)
            } catch {
                return .blocked(mapIssue(error))
            }
            return await managedSelection(ownerless: .blocked(.invalidRuntime))
        }
        if origin.isCleanBootstrap {
            return await managedSelection(ownerless: .managedBootstrap)
        }
        return await legacySelection()
    }

    /// The exact active managed owner, or the caller's documented ownerless
    /// state. This never resolves, opens or registers a pre-managed endpoint.
    private func managedSelection(ownerless: HostLifecycleSelection) async
        -> HostLifecycleSelection {
        guard let snapshot = try? await directory.snapshot() else {
            return .blocked(.storageUnavailable)
        }
        guard let active = snapshot.active,
              let runtime = snapshot.runtimes.first(where: { $0.key == active }),
              runtime.phase != .retired else {
            return ownerless
        }
        guard let paths = try? managedPaths(runtime.namespace, runtime.key) else {
            return .blocked(.storageUnavailable)
        }
        guard let catalogue = try? targetCatalogue(runtime) else {
            return .blocked(.storageUnavailable)
        }
        return .managed(runtime: runtime, paths: paths, catalogue: catalogue)
    }

    private func legacySelection() async -> HostLifecycleSelection {
        let endpoints: HostServiceEndpoints
        do { endpoints = try resolveLegacyEndpoints() }
        catch { return .blocked(.unavailable) }
        let state = await adoptionState(resolved: endpoints)
        if adoptionInProgress { return .adoptionPending }
        if case .blocked(let issue) = state { return .blocked(issue) }
        if let row = try? await directory.legacyAdoption(), row.phase != .adopted {
            return .adoptionPending
        }
        switch state {
        case .waitingForSafeStop, .ready:
            // Before an adoption row exists the legacy singleton is still the
            // current owner. A stopped/unregistered source remains eligible for
            // its normal legacy start; only a durable adoption row closes that path.
            return .legacy(paths: endpoints.primary, catalogue: legacyCatalogue)
        case .adopted:
            return await managedSelection(ownerless: .blocked(.invalidRuntime))
        case .blocked(let issue):
            return .blocked(issue)
        }
    }

    /// Registered observers receive the selection after a durable transition
    /// that can change which endpoint owns new work. The current selection is
    /// not replayed; callers read it once through `hostSelection()`.
    func addSelectionObserver(_ observer: @escaping SelectionObserver) -> UUID {
        let id = UUID()
        selectionObservers[id] = observer
        return id
    }

    func removeSelectionObserver(_ id: UUID) {
        selectionObservers.removeValue(forKey: id)
    }

    /// Publish the selection after a durable transition that can change which
    /// endpoint owns new work. Only real adoption/activation paths call this.
    private func publishSelectionChange() async {
        guard !selectionObservers.isEmpty else { return }
        let selection = await hostSelection()
        for observer in selectionObservers.values { observer(selection) }
    }

    /// Evaluate the desktop's bundled support candidate before normal managed
    /// selection. Artifact publication, registration/start approval, handshake
    /// and required capabilities all complete before the directory CAS changes
    /// the active build. A same-key desktop release only advances distribution
    /// provenance; it never restarts or prompts for the running Host.
    func activateBundledCandidate(explicit: Bool = false) async -> HostCandidateActivation {
        guard !adoptionInProgress else { return .skipped }
        let origin: HostDirectoryStore.ManagedOrigin
        do { origin = try await directory.managedOrigin() }
        catch { return .failed(nil, mapIssue(error)) }
        if let row = origin.adoption {
            // Only a completed adoption closes the legacy path. A live or
            // pending legacy owner keeps its own selection; candidate recovery
            // never competes with the importer.
            guard row.phase == .adopted else { return .skipped }
            // The source catalogue proves immutable adoption provenance; the
            // legacy endpoint lock is deliberately not resolved here.
            do {
                guard case .adopted = try await adoption.inspect(
                    paths: legacyPaths, catalogue: legacyCatalogue) else {
                    return .failed(nil, .invalidRuntime)
                }
            } catch {
                return .failed(nil, mapIssue(error))
            }
        } else {
            // A managed directory created from positive clean discovery is its
            // own authority; a compatibility-layout directory still waits for
            // the explicit legacy adoption.
            guard origin.isCleanBootstrap else { return .skipped }
        }
        // Retirement protects this read-only selected-target set. A retained
        // review whose target is missing or retired is inconsistent authority
        // and must refuse activation before any publication, start or selection
        // change, including on callers that do not run connection reconciliation.
        do {
            _ = try await directory.selectedMaintenanceTarget()
        } catch {
            return .failed(nil, mapIssue(error))
        }
        guard let retirement else { return .failed(nil, .unsupported) }
        let activation = await activateCandidate(explicit: explicit, dependencies: retirement)
        switch activation {
        case .approvalRequired(let key), .failed(let key, _):
            // Only the saved adoption target is a recovery authority. A first
            // managed bootstrap has no earlier import to fall back to.
            if origin.adoption != nil {
                do {
                    try await selectOriginalAdoptionTarget(
                        failedCandidate: key, dependencies: retirement)
                } catch {
                    return .failed(key, mapIssue(error))
                }
            }
        case .skipped, .current, .activated:
            break
        }
        if case .current = activation {
            // Another driver may have committed this owner while this process
            // still observed the previous endpoint. Publish the authoritative
            // selection so endpoint subscribers move without a user action.
            await publishSelectionChange()
        }
        return activation
    }

    /// A different bundled Host can fail approval after the original import
    /// commits. Recover the original selection so the imported catalogue can
    /// open. Its publication and service must pass the normal readiness check.
    private func selectOriginalAdoptionTarget(failedCandidate candidate: HostBuildKey?,
                                              dependencies: HostRetirementDependencies) async throws {
        guard try await directory.snapshot().active == nil,
              let row = try await directory.legacyAdoption(), row.phase == .adopted,
              row.target != candidate else { return }
        let target = try await verifiedAdoptionTarget(row.target)
        _ = try await readyTarget(target, dependencies: dependencies, requireCapability: true)
        let snapshot = try await directory.snapshot()
        guard snapshot.active == nil else { return }
        // This is the user's original adoption target. No distribution order
        // for the currently bundled replacement applies to this publication.
        try await directory.activate(target.key, order: nil,
                                     expectedRevision: snapshot.revision, explicit: true)
        await publishSelectionChange()
    }

    private func activateCandidate(explicit: Bool,
                                   dependencies: HostRetirementDependencies) async -> HostCandidateActivation {
        var candidateKey: HostBuildKey?
        do {
            let target = try await preparedTarget()
            candidateKey = target.key
            let snapshot = try await directory.snapshot()
            if snapshot.active == target.key, target.phase == .active {
                if let order = distributionOrder {
                    try await directory.activate(
                        target.key, order: order,
                        expectedRevision: snapshot.revision, explicit: explicit)
                }
                return .current(target.key)
            }
            let origin = try await directory.managedOrigin()
            // A verified empty first managed directory may select its only
            // authenticated build without a user choice. This does not create
            // ordering authority for a later cross-channel or downgrade move.
            let firstBootstrap = snapshot.active == nil && origin.isCleanBootstrap
            guard explicit || firstBootstrap || distributionOrder != nil else {
                return .approvalRequired(target.key)
            }
            let ready = try await readyTarget(target, dependencies: dependencies,
                                              requireCapability: true)
            // The importer's durable row changes the directory revision and
            // makes this activation stale. Recheck the authority before the
            // CAS as well, so a candidate is not selected beside a transition
            // that started during readiness.
            let currentOrigin = try await directory.managedOrigin()
            let authorityUnchanged = origin.adoption == nil
                ? (currentOrigin.adoption == nil && currentOrigin.isCleanBootstrap)
                : currentOrigin.adoption == origin.adoption
            guard authorityUnchanged else {
                throw HostLifecycleIssue.staleReview
            }
            try await directory.activate(
                target.key, order: distributionOrder,
                expectedRevision: ready.revision,
                explicit: explicit || firstBootstrap)
            await publishSelectionChange()
            return .activated(target.key)
        } catch {
            // A concurrent driver may have committed this exact owner during
            // readiness. The loser reads and uses that winner; it never
            // restarts, retires or relabels it.
            if let key = candidateKey,
               let snapshot = try? await directory.snapshot(),
               snapshot.active == key,
               snapshot.runtimes.first(where: { $0.key == key })?.phase == .active {
                return .current(key)
            }
            if let issue = error as? HostLifecycleIssue {
                if issue == .approvalRequired {
                    return .approvalRequired(candidateKey)
                }
                return .failed(candidateKey, issue)
            }
            return .failed(candidateKey, mapIssue(error))
        }
    }

    /// Starts only the selected owner. The legacy registration closure is never
    /// invoked once the durable marker has selected a published runtime.
    func ensureSelectedHostRunning() async throws {
        guard !adoptionInProgress else { throw Self.adoptionInProgressError() }
        switch await hostSelection() {
        case .legacy:
            // The selection await is a reentrancy point: adoption may have
            // started while this caller was suspended. Recheck the fence before
            // entering the injected register/kickstart boundary.
            guard !adoptionInProgress else { throw Self.adoptionInProgressError() }
            let token = UUID()
            inFlightLegacyEnsures.insert(token)
            defer { inFlightLegacyEnsures.remove(token) }
            try await legacyEnsure()
        case .adoptionPending:
            throw HostLifecycleIssue.unavailable
        case .managedBootstrap:
            // The verified first bootstrap has no owner yet. Its candidate
            // activation is the only start authority; never register legacy.
            throw HostLifecycleIssue.unavailable
        case .managed(let runtime, _, _):
            guard runtime.phase == .active || runtime.phase == .draining else {
                throw HostLifecycleIssue.unavailable
            }
            try await managedEnsure(runtime, try runtimeBundle(runtime))
        case .blocked(let issue):
            throw issue
        }
    }

    private static func adoptionInProgressError() -> any Error {
        TerminalHostError.launchFailed(Strings.hostAdoptionPending)
    }

    private func waitForInFlightLegacyEnsures() async throws {
        let deadline = ContinuousClock.now + Self.legacyEnsureDrainTimeout
        while !inFlightLegacyEnsures.isEmpty {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw HostLifecycleIssue.unavailable
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func stopLegacyIfIdle(paths: HostServicePaths) async throws {
        let peer = RemoteTerminalHost(paths: paths)
        do {
            try await peer.stopIfIdle()
            await peer.disconnect()
        } catch {
            await peer.disconnect()
            throw error
        }
    }

    /// The v0.1.15 RPC replies `.ok` before its host teardown completes and
    /// before the original instance lock is released. Positive idle execution
    /// state is the only accepted exit evidence; held/unknown/timeout/cancel all
    /// stop the sequence before unregistration.
    private func waitForLegacyExit(
        endpoints: HostServiceEndpoints,
        identities: [HostServiceOwnership.OriginalLockIdentity?]
    ) async throws {
        do {
            try await HostServiceOwnership.waitForIdle(
                endpoints: endpoints, identities: identities, timeout: legacyExitWaitTimeout)
        } catch is CancellationError { throw CancellationError() }
        catch { throw HostLifecycleIssue.unavailable }
    }

    // MARK: - Retirement and reviewed full update

    /// Retire every idle non-active build, resuming a saved receipt on the next
    /// GUI connection. It never retires the active owner or the selected update
    /// target and never treats a candidate/old generation/discovery row as stop
    /// authority. The fixed convenience keeps its result-only shape; a storage
    /// failure is stored as a visible issue instead of becoming empty success.
    func retireEligibleRuntimes() async -> [HostRetirementResult] {
        let pass = await retirementPass()
        lastRetirementPass = pass
        lastReconciliationValue = HostLifecycleReconciliation(
            update: nil, retirements: pass.results, issues: pass.issues)
        return pass.results
    }

    /// Explicit reconnect reconciliation: commit maintenance revocation first,
    /// observe exact nonmutating evidence, refresh every retained review from
    /// directory evidence, then perform one bounded guarded retirement pass. Any
    /// blocking observation/storage/authority issue prevents retirement and
    /// selection/start; the typed report is retained before the connection error.
    func reconcileOnConnection() async -> HostLifecycleReconciliation {
        let report = await reconciliationBeforeRetirement()
        let completed = await retireAfterReconciliation(report)
        // Observation is authoritative for this pass. A competing driver may
        // have committed a different owner since the last notification, so
        // endpoint subscribers get the current selection without a user action.
        await publishSelectionChange()
        return completed
    }

    /// The connection phase that must complete before the bundled candidate is
    /// evaluated. It recovers/observes maintenance evidence but never retires a
    /// runtime: candidate activation may be the only step that restores an
    /// active owner after adoption, and a retirement pass here could delete the
    /// very target activation needs.
    func reconcileBeforeCandidateActivation() async -> HostLifecycleReconciliation {
        await reconciliationBeforeRetirement()
    }

    /// The guarded cleanup phase after bundled-candidate evaluation. It reads
    /// the same recovered/observed report and only retires when that report has
    /// no blocking storage/authority or owner issue.
    func retireAfterCandidateActivation(
        resuming report: HostLifecycleReconciliation
    ) async -> HostLifecycleReconciliation {
        await retireAfterReconciliation(report)
    }

    private func reconciliationBeforeRetirement() async -> HostLifecycleReconciliation {
        var issues: [HostLifecycleIssue] = []
        var ownerIssues: [UUID: HostLifecycleIssue] = [:]
        var observed: Set<UUID> = []
        let recovery: HostUpdateResult?
        do {
            recovery = try await recoverMaintenance(
                observed: &observed, issues: &issues, ownerIssues: &ownerIssues)
        } catch {
            // Recovery may already have observed exact owner evidence before a
            // later projection/persistence failure. Keep those specific
            // diagnostics alongside the blocking failure; do not replace them
            // with one generic storage issue.
            let report = HostLifecycleReconciliation(
                update: nil, retirements: [],
                issues: uniqueIssues(issues + [recoveryIssue(error)]),
                ownerIssues: ownerIssues)
            lastRetirementPass = nil
            lastReconciliationValue = report
            return report
        }

        var newest = recovery
        do {
            let history = try await directory.retainedMaintenanceReviews()
            let snapshot = try await directory.snapshot()
            var projected: [UUID: HostUpdateResult] = [:]
            for entry in history {
                await observeMaintenanceEvidence(entry, snapshot: snapshot,
                                                 observed: &observed,
                                                 ownerIssues: &ownerIssues)
                do {
                    guard let result = try await directory.maintenanceResult(
                        for: entry.review) else { continue }
                    try await directory.recordUpdateResult(result)
                    projected[entry.review.id] = result
                } catch {
                    issues.append(mapIssue(error))
                }
            }
            // The report names the newest review by insertion order, never the
            // review whose aggregate happened to be processed last.
            if let newestEntry = history.last {
                newest = projected[newestEntry.review.id]
                    ?? newestEntry.result ?? recovery
            } else {
                newest = recovery
            }
        } catch {
            issues.append(mapIssue(error))
        }

        // Retirement admission reads this protection set, and the same read can
        // fail on a retained review whose target is missing or retired. Validate
        // it in the pre-activation phase so such a review cannot first have its
        // active selection changed by candidate activation. The cleanup pass
        // still re-reads it for its own fresh admission guard.
        do {
            _ = try await directory.selectedMaintenanceTarget()
        } catch {
            issues.append(mapIssue(error))
        }

        let report = HostLifecycleReconciliation(
            update: newest, retirements: [],
            issues: uniqueIssues(issues), ownerIssues: ownerIssues)
        lastRetirementPass = nil
        lastReconciliationValue = report
        return report
    }

    private func retireAfterReconciliation(
        _ report: HostLifecycleReconciliation
    ) async -> HostLifecycleReconciliation {
        // Owner-scoped failures stay visible but do not become a process-wide
        // storage/authority verdict. Retirement still waits because observation
        // of admitted effects is incomplete for at least one owner.
        guard report.issues.isEmpty, report.ownerIssues.isEmpty else {
            lastRetirementPass = nil
            lastReconciliationValue = report
            return report
        }
        let pass = await retirementPass()
        lastRetirementPass = pass
        let completed = HostLifecycleReconciliation(
            update: report.update, retirements: pass.results,
            issues: uniqueIssues(pass.issues), ownerIssues: report.ownerIssues)
        lastReconciliationValue = completed
        return completed
    }

    func lastReconciliation() -> HostLifecycleReconciliation? {
        lastReconciliationValue
    }

    /// The selected active runtime's own unresolved observation. An unrelated
    /// owner's issue stays in the report without blocking this selection.
    func activeOwnerIssue() async -> HostLifecycleIssue? {
        guard let report = lastReconciliationValue,
              let snapshot = try? await directory.snapshot(),
              let active = snapshot.active,
              let runtime = snapshot.runtimes.first(where: { $0.key == active })
        else { return nil }
        return report.ownerIssues[runtime.hostID]
    }

    /// Prepare a review of the current bundled target. This is independent of
    /// immutable adoption provenance: only the verified current target may be
    /// updated to, and its durable executing generation must already exist.
    func reviewUpdateAll() async throws -> HostUpdateReview {
        guard let retirement else { throw HostLifecycleIssue.unsupported }
        // Before adoption, starting the managed target would compete with the
        // archive importer. A pending gate also owns the target start boundary.
        let snapshot = try await directory.snapshot()
        guard !adoptionInProgress, snapshot.active != nil, snapshot.maintenanceID == nil else {
            throw HostLifecycleIssue.unavailable
        }
        let target = try await preparedTarget()
        let ready = try await readyTarget(target, dependencies: retirement,
                                          requireCapability: false)
        return try await directory.reviewMaintenance(
            target: target.key, targetHost: ready.host,
            publication: ready.publication)
    }

    /// Preflight the entire reviewed target and every end-requiring owner,
    /// claim the single driver, submit each preassigned effect once, then
    /// activate only with affirmative PTY and cleanup evidence. A duplicate or
    /// recovered caller reads durable status and never submits a new effect.
    func updateAll(_ reviewed: HostUpdateReview) async throws -> HostUpdateResult {
        guard let retirement else { throw HostLifecycleIssue.unsupported }
        // Resolve the exact stored review before target preparation, owner
        // start, preflight or allocation comparison. A duplicate/completed/
        // recovered caller observes durable facts only and cannot be
        // invalidated by later selection, allocation or owner availability.
        if let retained = try await directory.maintenanceResult(for: reviewed) {
            return retained
        }
        let target = try await currentTarget(reviewed)

        do {
            try await managedEnsure(target, try runtimeBundle(target))
        } catch {
            return failureResult(reviewed, issue: mapIssue(error))
        }

        if let issue = await preflight(reviewed, target: target, dependencies: retirement) {
            switch issue {
            case .staleReview, .wrongOwner, .invalidRuntime:
                throw issue
            case .unsupported, .unavailable, .cleanupIncomplete, .targetOutcomeUnknown,
                 .storageUnavailable, .approvalRequired, .incompatibleSchema,
                 .recoveryUnavailable, .sourceEndUnconfirmed, .capacityExceeded:
                return failureResult(reviewed, issue: issue)
            }
        }

        let driverID = UUID()
        switch try await directory.claimMaintenance(reviewed, driverID: driverID) {
        case .observer:
            guard let retained = try await directory.maintenanceResult(for: reviewed) else {
                throw HostLifecycleIssue.staleReview
            }
            return retained
        case .driver:
            return try await drive(reviewed, driverID: driverID, target: target,
                                   dependencies: retirement)
        }
    }

    /// Explicit recovery revokes every unadmitted effect before releasing the
    /// allocation gate, then observes exact nonmutating owner status and
    /// aggregates durable owner evidence. It never submits an end, activates a
    /// target or invents cleanup. The standalone surface throws the first
    /// blocking observation issue; the connection pass keeps the same facts in
    /// its report instead.
    func recoverInterruptedUpdate() async throws -> HostUpdateResult? {
        var observed: Set<UUID> = []
        var issues: [HostLifecycleIssue] = []
        var ownerIssues: [UUID: HostLifecycleIssue] = [:]
        let result = try await recoverMaintenance(
            observed: &observed, issues: &issues, ownerIssues: &ownerIssues)
        if let issue = issues.first { throw issue }
        if let issue = ownerIssues.values.first { throw issue }
        return result
    }

    private func recoverMaintenance(
        observed: inout Set<UUID>,
        issues: inout [HostLifecycleIssue],
        ownerIssues: inout [UUID: HostLifecycleIssue]
    ) async throws -> HostUpdateResult? {
        guard let maintenance = try await directory.maintenance() else { return nil }
        let revoked = try await directory.revokeMaintenance(maintenance.review.id)
        // Status reads happen only after the revocation/gate release committed.
        // They are read-only and may improve the projection below; they never
        // resume an executor or start a retired owner.
        let snapshot = try await directory.snapshot()
        await observeMaintenanceEvidence(revoked, snapshot: snapshot,
                                         observed: &observed,
                                         ownerIssues: &ownerIssues)
        guard let result = try await directory.maintenanceResult(for: revoked.review) else {
            throw HostLifecycleIssue.staleReview
        }
        try await directory.recordUpdateResult(result)
        return result
    }

    // MARK: - Connection reconciliation internals

    /// One bounded candidate read and guarded pass. The selected update target
    /// and active owner are never candidates. A failed snapshot/lookup returns a
    /// typed issue instead of an indistinguishable empty candidate list.
    private func retirementPass() async
        -> (results: [HostRetirementResult], issues: [HostLifecycleIssue]) {
        guard let retirement else { return ([], []) }
        let snapshot: HostDirectorySnapshot
        let selectedTarget: HostBuildKey?
        do {
            snapshot = try await directory.snapshot()
            selectedTarget = try await directory.selectedMaintenanceTarget()
        } catch {
            let issue = (error as? HostLifecycleIssue) ?? .storageUnavailable
            return ([], [issue])
        }

        // No active owner means candidate activation has not committed yet, for
        // example immediately after legacy adoption. Retiring anything here
        // could delete the only verified target that activation still needs.
        guard let active = snapshot.active else { return ([], []) }

        var results: [HostRetirementResult] = []
        for runtime in snapshot.runtimes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard runtime.key != active, runtime.key != selectedTarget else { continue }
            // Reconnecting must not stage a replacement. Without an authenticated
            // key we can't rule out retiring the candidate, but we can still
            // continue an already-admitted `.retiring` row under its own guard.
            if runtime.phase != .retiring {
                guard let bundled = authenticatedBundledKey, runtime.key != bundled else { continue }
            }
            results.append(await retire(runtime, dependencies: retirement))
        }
        return (results, [])
    }

    /// Read-only owner observations for admitted effects. A runtime row missing
    /// from a successful directory snapshot, or a durably retired phase, is a
    /// positively proven absent historical owner and is skipped without starting
    /// it. Every other failure is retained as that owner's typed diagnostic, so
    /// only the affected owner's start/new work is blocked; only the exact full
    /// status identity is accepted.
    private func observeMaintenanceEvidence(
        _ maintenance: HostUpdateMaintenance,
        snapshot: HostDirectorySnapshot,
        observed: inout Set<UUID>,
        ownerIssues: inout [UUID: HostLifecycleIssue]
    ) async {
        guard let retirement else { return }
        for status in maintenance.statuses where status.admission == .admitted {
            let identity = status.identity
            guard observed.insert(identity.effectID).inserted else { continue }
            guard let runtime = snapshot.runtimes.first(where: {
                $0.hostID == identity.terminal.host.hostID
            }) else { continue }
            guard runtime.phase != .retired else { continue }
            do {
                let returned = try await retirement.maintenanceStatus(runtime, identity)
                guard returned.identity == identity else {
                    ownerIssues[runtime.hostID] = .wrongOwner
                    continue
                }
            } catch {
                ownerIssues[runtime.hostID] = observationIssue(error)
            }
        }
    }

    private func observationIssue(_ error: any Error) -> HostLifecycleIssue {
        if let issue = error as? HostLifecycleIssue { return issue }
        if case TerminalHostError.launchFailed(let raw) = error,
           let issue = HostLifecycleIssue(rawValue: raw) {
            return issue
        }
        // notRunning, an unsafe/refused local endpoint, malformed protocol data
        // and unclassified failures are not positive owner absence.
        return .unavailable
    }

    private func uniqueIssues(_ issues: [HostLifecycleIssue]) -> [HostLifecycleIssue] {
        var seen: Set<HostLifecycleIssue> = []
        var result: [HostLifecycleIssue] = []
        for issue in issues where seen.insert(issue).inserted {
            result.append(issue)
        }
        return result
    }

    private func recoveryIssue(_ error: any Error) -> HostLifecycleIssue {
        if let issue = error as? HostLifecycleIssue { return issue }
        if case TerminalHostError.launchFailed(let raw) = error,
           let issue = HostLifecycleIssue(rawValue: raw) {
            return issue
        }
        // Snapshot/revocation/projection are local storage transactions. A
        // non-typed failure there is a blocking storage failure, not success.
        return .storageUnavailable
    }

    // MARK: - Reviewed update internals

    private struct ReadyTarget {
        let runtime: HostRuntimeRecord
        let host: HostReference
        let publication: HostMaintenancePublicationIdentity
        /// Revision observed together with the exact executing generation.
        /// Activation compares-and-swaps against this value.
        let revision: UInt64
    }

    private func readyTarget(_ runtime: HostRuntimeRecord,
                             dependencies: HostRetirementDependencies,
                             requireCapability: Bool) async throws -> ReadyTarget {
        do {
            try await managedEnsure(runtime, try runtimeBundle(runtime))
        } catch { throw mapIssue(error) }
        guard let info = try await dependencies.peerInfo(runtime),
              let hostID = info.hostID,
              let generation = info.generation,
              hostID == runtime.hostID else {
            throw HostLifecycleIssue.unavailable
        }
        if requireCapability, !info.supportsMaintenance {
            throw HostLifecycleIssue.unsupported
        }
        let host = HostReference(hostID: hostID, generation: generation)
        let observed = try await directory.observedExecutingGeneration(build: runtime.key)
        guard observed.host == host else {
            throw HostLifecycleIssue.staleReview
        }
        guard let verified = try await dependencies.published(runtime),
              verified.published.key == runtime.key,
              verified.published.namespace == runtime.namespace,
              verified.published.bundleRelativePath == runtime.bundleRelativePath else {
            throw HostLifecycleIssue.invalidRuntime
        }
        return ReadyTarget(runtime: runtime, host: host,
                           publication: try verified.maintenanceIdentity(),
                           revision: observed.revision)
    }

    private func currentTarget(_ reviewed: HostUpdateReview) async throws
        -> HostRuntimeRecord {
        let bundled = try await verifiedBundledTarget()
        guard bundled.key == reviewed.target,
              bundled.namespace == reviewed.authority.publication.namespace,
              bundled.bundleRelativePath
                == reviewed.authority.publication.bundleRelativePath else {
            throw HostLifecycleIssue.staleReview
        }
        guard let target = try await directory.snapshot().runtimes.first(where: {
            $0.key == reviewed.target
        }), target.namespace == reviewed.authority.publication.namespace,
              target.bundleRelativePath
                == reviewed.authority.publication.bundleRelativePath,
              target.hostID == reviewed.authority.targetHost.hostID else {
            throw HostLifecycleIssue.invalidRuntime
        }
        return target
    }

    /// Verify the pinned target, complete route set and every required owner's
    /// exact generation/capability before a claim and before each end.
    private func preflight(_ reviewed: HostUpdateReview,
                           target: HostRuntimeRecord,
                           dependencies: HostRetirementDependencies) async
        -> HostLifecycleIssue? {
        do {
            try await validateTarget(reviewed, target: target, dependencies: dependencies)
            guard let info = try await dependencies.peerInfo(target),
                  info.hostID == reviewed.authority.targetHost.hostID,
                  info.generation == reviewed.authority.targetHost.generation else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard info.supportsMaintenance else {
                throw HostLifecycleIssue.unsupported
            }

            let snapshot = try await directory.snapshot()
            let terminals = try await directory.currentTerminals()
            guard terminals.count == reviewed.attempts.count,
                  Set(terminals) == Set(reviewed.attempts.map(\.route.current)) else {
                throw HostLifecycleIssue.staleReview
            }
            var requiresConversation = false
            for attempt in reviewed.attempts where attempt.effectID != nil {
                let terminal = attempt.route.current
                let conversation = try await directory.allocatedSurface(for: attempt.route) == .conversation
                requiresConversation = requiresConversation || conversation
                if conversation, !info.supportsSurfaceLifecycle
                    || info.openCodeConversationRevision != HostRuntimeInfo.currentOpenCodeConversationRevision {
                    throw HostLifecycleIssue.unsupported
                }
                guard let ownerRuntime = snapshot.runtimes.first(where: {
                    $0.hostID == terminal.host.hostID
                }) else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard ownerRuntime.phase != .retired,
                      ownerRuntime.phase != .retiring else {
                    throw HostLifecycleIssue.unavailable
                }
                guard let ownerInfo = try await dependencies.peerInfo(ownerRuntime),
                      ownerInfo.hostID == terminal.host.hostID,
                      ownerInfo.generation == terminal.host.generation else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard ownerInfo.supportsMaintenance else {
                    throw HostLifecycleIssue.unsupported
                }
                if conversation, !ownerInfo.supportsSurfaceLifecycle
                    || ownerInfo.openCodeConversationRevision != HostRuntimeInfo.currentOpenCodeConversationRevision {
                    throw HostLifecycleIssue.unsupported
                }
                _ = try await directory.allocatedSurface(for: attempt.route)
            }
            // Re-read the complete route set after owner awaits. A late
            // allocation must require a fresh review even though allocation
            // alone does not advance the directory revision.
            let afterOwners = try await directory.currentTerminals()
            guard afterOwners.count == reviewed.attempts.count,
                  Set(afterOwners) == Set(reviewed.attempts.map(\.route.current)) else {
                throw HostLifecycleIssue.staleReview
            }
            // Re-read the target after owner awaits so a changed generation,
            // publication or active selection is never laundered by a fresh CAS.
            try await validateTarget(reviewed, target: target, dependencies: dependencies)
            guard let afterInfo = try await dependencies.peerInfo(target),
                  afterInfo.hostID == reviewed.authority.targetHost.hostID,
                  afterInfo.generation == reviewed.authority.targetHost.generation else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard afterInfo.supportsMaintenance else {
                throw HostLifecycleIssue.unsupported
            }
            if requiresConversation, !afterInfo.supportsSurfaceLifecycle
                || afterInfo.openCodeConversationRevision != HostRuntimeInfo.currentOpenCodeConversationRevision {
                throw HostLifecycleIssue.unsupported
            }
            return nil
        } catch {
            return mapIssue(error)
        }
    }

    private func validateTarget(_ reviewed: HostUpdateReview,
                                target: HostRuntimeRecord,
                                dependencies: HostRetirementDependencies) async throws {
        let snapshot = try await directory.snapshot()
        guard snapshot.active == reviewed.authority.active,
              snapshot.maintenanceID == nil || snapshot.maintenanceID == reviewed.id,
              snapshot.runtimes.first(where: {
                  $0.key == reviewed.authority.active
              })?.phase == .active,
              target.phase != .retired, target.phase != .retiring else {
            throw HostLifecycleIssue.staleReview
        }
        guard try await directory.executingGeneration(build: target.key)
                == reviewed.authority.targetHost else {
            throw HostLifecycleIssue.staleReview
        }
        guard let verified = try await dependencies.published(target),
              verified.published.key == target.key,
              verified.published.namespace == target.namespace,
              verified.published.bundleRelativePath == target.bundleRelativePath else {
            throw HostLifecycleIssue.invalidRuntime
        }
        guard try verified.maintenanceIdentity() == reviewed.authority.publication else {
            throw HostLifecycleIssue.staleReview
        }
    }

    private func drive(_ reviewed: HostUpdateReview, driverID: UUID,
                       target: HostRuntimeRecord,
                       dependencies: HostRetirementDependencies) async throws
        -> HostUpdateResult {
        var cancelled = false
        var stopIssue: HostLifecycleIssue?

        for attempt in reviewed.attempts {
            guard let effectID = attempt.effectID else { continue }
            if Task.isCancelled { cancelled = true; break }
            let terminal = attempt.route.current
            do {
                if let issue = try await submissionPreflight(
                    reviewed, target: target, dependencies: dependencies) {
                    // Cancellation that arrived during the suspending preflight
                    // wins over its eventual refusal.
                    if Task.isCancelled {
                        cancelled = true
                        break
                    }
                    stopIssue = issue
                    break
                }
                // The preflight awaits may have completed after the caller was
                // cancelled. Recheck before any later authority/runtime read.
                if Task.isCancelled { cancelled = true; break }
                // The owner admission is the fence; this final read avoids even
                // transmitting a request after a recovery that completed while
                // preflight awaited.
                guard let current = try await directory.maintenance(),
                      current.review == reviewed,
                      current.authorityActive else {
                    throw HostLifecycleIssue.staleReview
                }
                guard let ownerRuntime = try await runtime(for: terminal) else {
                    throw HostLifecycleIssue.wrongOwner
                }
                // Cancellation after the final authority/runtime reads must not
                // transmit a previously unadmitted destructive request.
                if Task.isCancelled { cancelled = true; break }
                let identity = HostMaintenanceEffectIdentity(
                    reviewID: reviewed.id, effectID: effectID,
                    recordID: attempt.route.recordID, terminal: terminal)
                let request = HostMaintenanceEndRequest(
                    identity: identity, driverID: driverID)
                let status: HostMaintenanceEffectStatus
                do {
                    status = try await dependencies.endForMaintenance(ownerRuntime, request)
                } catch {
                    let issue = mapIssue(error)
                    // A lost reply is query-only uncertainty. The owner status
                    // may prove the admitted effect, but the caller never gets
                    // a second execution grant.
                    if let observed = await statusAfterError(
                        identity, owner: ownerRuntime, dependencies: dependencies),
                       observed.identity != identity {
                        stopIssue = .wrongOwner
                    } else {
                        stopIssue = stoppingIssue(issue)
                    }
                    if stopIssue != nil { break }
                    continue
                }
                guard status.identity == identity else {
                    stopIssue = .wrongOwner
                    break
                }
                // An already admitted execution is never relabelled: it runs to
                // its returned evidence, then cancellation stops new effects.
                if Task.isCancelled { cancelled = true; break }
            } catch {
                stopIssue = mapIssue(error)
                break
            }
        }

        // Activation uses only the directory's exact effect facts. No status
        // reported by a caller or a generic operation end can substitute.
        guard let maintenance = try await directory.maintenance(),
              maintenance.review == reviewed,
              maintenance.authorityActive else {
            stopIssue = .staleReview
            return try await finish(reviewed, stopIssue: stopIssue,
                                    cancelled: cancelled || Task.isCancelled)
        }
        let allComplete = reviewed.attempts.allSatisfy { attempt in
            guard let effectID = attempt.effectID else { return true }
            guard let status = maintenance.statuses.first(where: {
                $0.identity.effectID == effectID
            }) else { return false }
            return status.admission == .admitted
                && status.hasConfirmedOwnedExecution
        }
        if !cancelled, !Task.isCancelled, stopIssue == nil, allComplete {
            if let issue = try await submissionPreflight(
                reviewed, target: target, dependencies: dependencies) {
                if Task.isCancelled {
                    cancelled = true
                } else {
                    stopIssue = issue
                }
            } else if Task.isCancelled {
                // Cancellation during the final activation preflight completes
                // the gate/report path but must not select the target.
                cancelled = true
            } else {
                do {
                    try await directory.activateMaintenanceTarget(
                        reviewed.id, driverID: driverID)
                } catch {
                    stopIssue = mapIssue(error)
                }
            }
        }
        return try await finish(reviewed, stopIssue: stopIssue,
                                cancelled: cancelled || Task.isCancelled)
    }

    private func finish(_ reviewed: HostUpdateReview,
                        stopIssue: HostLifecycleIssue?,
                        cancelled: Bool) async throws -> HostUpdateResult {
        let revoked = try await directory.revokeMaintenance(reviewed.id)
        guard var result = try await directory.maintenanceResult(
            for: revoked.review, fallbackIssue: stopIssue) else {
            throw HostLifecycleIssue.staleReview
        }
        if let stopIssue,
           !result.unresolved.contains(where: { $0.issue == stopIssue }) {
            result = sorted(HostUpdateResult(
                reviewID: result.reviewID, target: result.target,
                ended: result.ended, retired: result.retired,
                targetActivated: result.targetActivated,
                unresolved: result.unresolved + [HostUpdateIssue(
                    owner: nil, build: reviewed.target, terminal: nil,
                    issue: stopIssue)]))
        }
        try await directory.recordUpdateResult(result)
        if cancelled || Task.isCancelled { throw CancellationError() }
        return result
    }

    private func submissionPreflight(
        _ reviewed: HostUpdateReview, target: HostRuntimeRecord,
        dependencies: HostRetirementDependencies
    ) async throws -> HostLifecycleIssue? {
        guard let maintenance = try await directory.maintenance(),
              maintenance.review == reviewed,
              maintenance.authorityActive,
              try await directory.snapshot().maintenanceID == reviewed.id else {
            throw HostLifecycleIssue.staleReview
        }
        return await preflight(reviewed, target: target, dependencies: dependencies)
    }

    private func runtime(for terminal: HostedTerminalReference) async throws
        -> HostRuntimeRecord? {
        try await directory.snapshot().runtimes.first {
            $0.hostID == terminal.host.hostID
        }
    }

    private func statusAfterError(
        _ identity: HostMaintenanceEffectIdentity,
        owner: HostRuntimeRecord,
        dependencies: HostRetirementDependencies
    ) async -> HostMaintenanceEffectStatus? {
        if let status = try? await dependencies.maintenanceStatus(owner, identity),
           status.identity == identity {
            return status
        }
        return try? await directory.maintenanceStatus(identity)
    }

    private func stoppingIssue(_ issue: HostLifecycleIssue) -> HostLifecycleIssue? {
        switch issue {
        case .staleReview, .wrongOwner, .invalidRuntime, .unsupported, .unavailable:
            return issue
        default:
            return nil
        }
    }

    private func failureResult(_ reviewed: HostUpdateReview,
                               issue: HostLifecycleIssue) -> HostUpdateResult {
        let terminalIssues = reviewed.attempts.compactMap { attempt -> HostUpdateIssue? in
            guard attempt.effectID != nil else { return nil }
            let terminal = attempt.route.current
            return HostUpdateIssue(owner: terminal.host, build: nil,
                                   terminal: terminal, issue: issue)
        }
        // An empty or authenticated-history-only review has no terminal issue
        // that can carry a target/build-level preflight refusal.
        let unresolved = terminalIssues.isEmpty
            ? [HostUpdateIssue(owner: nil, build: reviewed.target, terminal: nil,
                               issue: issue)]
            : terminalIssues
        return sorted(HostUpdateResult(
            reviewID: reviewed.id, target: reviewed.target,
            ended: [], retired: [], targetActivated: false,
            unresolved: unresolved))
    }

    private func sorted(_ result: HostUpdateResult) -> HostUpdateResult {
        HostUpdateResult(
            reviewID: result.reviewID, target: result.target,
            ended: result.ended.sorted {
                $0.terminalID.rawValue.uuidString < $1.terminalID.rawValue.uuidString
            },
            retired: result.retired.sorted { $0.rawValue < $1.rawValue },
            targetActivated: result.targetActivated,
            unresolved: result.unresolved.sorted {
                ($0.terminal?.terminalID.rawValue.uuidString ?? "", $0.issue.rawValue)
                    < ($1.terminal?.terminalID.rawValue.uuidString ?? "", $1.issue.rawValue)
            })
    }

    private func retire(_ runtime: HostRuntimeRecord,
                        dependencies: HostRetirementDependencies) async -> HostRetirementResult {
        let key = runtime.key
        let receipt: HostRetirementReceipt
        let savedReceipt: HostRetirementReceipt?
        if runtime.phase == .retired || runtime.phase == .retiring {
            do { savedReceipt = try await directory.retirement(hostID: runtime.hostID) }
            catch { return .deferred(key, mapIssue(error)) }
        } else {
            savedReceipt = nil
        }

        if let saved = savedReceipt, saved.host.hostID == runtime.hostID {
            // A saved receipt continues under the deployment guard without
            // starting the historical owner. A reachable peer must still match
            // the exact receipt generation; an absent/stopped peer alone never
            // authorizes anything and the guard remains the liveness proof.
            var continued = saved
            if let info = await peerInfo(runtime, dependencies: dependencies) {
                guard info.hostID == runtime.hostID,
                      info.generation == saved.host.generation else {
                    return .deferred(key, .wrongOwner)
                }
                // A reachable owner that still has the receipt but has not
                // published its retired phase completes that owner-side stop
                // through its exact receipt. A stopped owner is never started.
                if runtime.phase == .retiring {
                    do {
                        let resumed = try await dependencies.prepareRetirement(
                            runtime, saved.host)
                        guard resumed == saved else { return .deferred(key, .staleReview) }
                        continued = resumed
                    } catch {
                        return .deferred(key, mapIssue(error))
                    }
                }
            }
            receipt = continued
        } else {
            guard let info = await peerInfo(runtime, dependencies: dependencies),
                  let hostID = info.hostID,
                  hostID == runtime.hostID else {
                return .deferred(key, .unavailable)
            }
            guard info.supportsHostLifecycle else { return .deferred(key, .unsupported) }
            guard let generation = info.generation else { return .deferred(key, .unavailable) }
            let expected = HostReference(hostID: hostID, generation: generation)
            do {
                let returned = try await dependencies.prepareRetirement(runtime, expected)
                guard returned.host == expected else { return .deferred(key, .staleReview) }
                receipt = returned
            } catch {
                return .deferred(key, mapIssue(error))
            }
        }

        // The deployment actor owns the original instance lock, exact receipt/
        // generation/current-runtime checks, authenticated publication, service
        // sequence and proof-scoped deletion. The controller has no second
        // inspect/remove or mapping path.
        return await dependencies.retireRuntime(runtime, receipt)
    }

    private func peerInfo(_ runtime: HostRuntimeRecord,
                          dependencies: HostRetirementDependencies) async -> HostRuntimeInfo? {
        do { return try await dependencies.peerInfo(runtime) }
        catch { return nil }
    }

    private func mapIssue(_ error: any Error) -> HostLifecycleIssue {
        if let issue = error as? HostLifecycleIssue { return issue }
        if case TerminalHostError.launchFailed(let raw) = error,
           let issue = HostLifecycleIssue(rawValue: raw) {
            return issue
        }
        if let deployment = error as? HostRuntimeDeploymentError {
            switch deployment {
            case .invalidBundle, .invalidSignature, .invalidManifest,
                 .invalidDeploymentMetadata, .untrustedPublisher, .foreignRuntime,
                 .changedDuringStaging:
                return .invalidRuntime
            case .serviceFailed, .timedOut, .invalidServiceResponse:
                return .unavailable
            case .unsafeStorage, .stagingFailed, .publicationFailed:
                return .storageUnavailable
            }
        }
        return .unavailable
    }

    // MARK: - Target preparation

    private func verifiedBundledTarget() async throws -> HostPublishedRuntime {
        let published = try await targetProvider()
        authenticatedBundledKey = published.key
        return published
    }

    private func preparedAdoptionTarget() async throws -> HostRuntimeRecord {
        guard let adoption = try await directory.legacyAdoption() else {
            return try await preparedTarget()
        }
        return try await verifiedAdoptionTarget(adoption.target)
    }

    private func verifiedAdoptionTarget(_ key: HostBuildKey) async throws -> HostRuntimeRecord {
        guard let runtime = try await directory.snapshot().runtimes.first(where: {
            $0.key == key
        }), runtime.phase != .retiring, runtime.phase != .retired else {
            throw HostLifecycleIssue.invalidRuntime
        }
        // A newer desktop may ship a different build. Only the saved and
        // authenticated publication can receive the pending import.
        let published: HostPublishedRuntime
        if let retirement {
            guard let verified = try await retirement.published(runtime) else {
                throw HostLifecycleIssue.invalidRuntime
            }
            published = verified.published
        } else {
            published = try await verifiedBundledTarget()
        }
        guard published.key == runtime.key, published.namespace == runtime.namespace,
              published.bundleRelativePath == runtime.bundleRelativePath,
              try targetHostID(runtime, create: false) == runtime.hostID else {
            throw HostLifecycleIssue.wrongOwner
        }
        return runtime
    }

    /// Prepare the current bundled target from verified publication evidence.
    /// Immutable adoption provenance is deliberately not consulted: an adopted
    /// row names the original import, not the build this app currently ships.
    private func preparedTarget() async throws -> HostRuntimeRecord {
        let snapshot = try await directory.snapshot()
        let published = try await verifiedBundledTarget()
        if let existing = snapshot.runtimes.first(where: { $0.key == published.key }) {
            guard existing.namespace == published.namespace,
                  existing.bundleRelativePath == published.bundleRelativePath else {
                throw HostLifecycleIssue.wrongOwner
            }
            if existing.phase == .retired {
                return try await restoreRetiredBundledRuntime(
                    existing, published: published)
            }
            guard existing.phase != .retiring else {
                throw HostLifecycleIssue.invalidRuntime
            }
            guard try targetHostID(existing) == existing.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            return existing
        }
        let provisional = HostRuntimeRecord(
            key: published.key, hostID: UUID(), namespace: published.namespace,
            bundleRelativePath: published.bundleRelativePath, phase: .ready)
        let hostID = try targetHostID(provisional)
        let runtime = HostRuntimeRecord(
            key: published.key, hostID: hostID, namespace: published.namespace,
            bundleRelativePath: published.bundleRelativePath, phase: .ready)
        try await directory.register(runtime)
        return runtime
    }

    /// The app's own bundled runtime can be restored after an earlier reconnect
    /// prematurely retired it while no owner was active. It deliberately does
    /// not require the immutable adoption target to name this build: adoption
    /// only proves the legacy source was retired, while the current bundled
    /// publication may already be a newer build.
    ///
    /// The exact build must still authenticate as this catalogue's host, have a
    /// completed retirement record for its persisted executing generation, and
    /// be protected by the retired owner's original instance lock. Retirement
    /// acquires that same lock for its unregister/delete sequence, so an
    /// in-flight retirement refuses the restore instead of racing it. The store
    /// clears the stale generation; activation can only proceed after the
    /// restarted runtime publishes a fresh one.
    private func restoreRetiredBundledRuntime(
        _ runtime: HostRuntimeRecord,
        published: HostPublishedRuntime
    ) async throws -> HostRuntimeRecord {
        guard !adoptionInProgress,
              let retirement else { throw HostLifecycleIssue.invalidRuntime }
        // A live legacy owner or a pending adoption must finish its own path;
        // only a completed adoption closes the legacy selection.
        guard let adoption = try await directory.legacyAdoption(),
              adoption.phase == .adopted,
              published.key == runtime.key,
              published.namespace == runtime.namespace,
              published.bundleRelativePath == runtime.bundleRelativePath else {
            throw HostLifecycleIssue.invalidRuntime
        }
        let snapshot = try await directory.snapshot()
        guard snapshot.active == nil,
              let existing = snapshot.runtimes.first(where: { $0.key == runtime.key }),
              existing.hostID == runtime.hostID,
              existing.namespace == runtime.namespace,
              existing.bundleRelativePath == runtime.bundleRelativePath,
              existing.phase == .retired else {
            throw HostLifecycleIssue.invalidRuntime
        }
        guard try targetHostID(runtime, create: false) == runtime.hostID else {
            throw HostLifecycleIssue.invalidRuntime
        }
        let ownership: HostServiceOwnership
        do {
            ownership = try await retirement.acquireRestorationGuard(runtime)
        } catch HostServiceOwnershipError.originalLockHeld {
            // A retirement is still tearing this owner down. Never start or
            // resurrect it beside that operation.
            throw HostLifecycleIssue.unavailable
        } catch {
            throw HostLifecycleIssue.invalidRuntime
        }
        defer { withExtendedLifetime(ownership) {} }
        do {
            try ownership.validateOriginalIdentity()
            // Publication authentication suspends. The lock is held throughout,
            // so a retirement cannot acquire it before the directory CAS.
            guard let verified = try await retirement.published(runtime),
                  verified.published.key == runtime.key,
                  verified.published.namespace == runtime.namespace,
                  verified.published.bundleRelativePath == runtime.bundleRelativePath else {
                throw HostLifecycleIssue.invalidRuntime
            }
            try ownership.validateOriginalIdentity()
            guard let receipt = try await directory.retirement(hostID: runtime.hostID),
                  receipt.host.hostID == runtime.hostID,
                  try await directory.executingGeneration(build: runtime.key)
                    == receipt.host else {
                throw HostLifecycleIssue.invalidRuntime
            }
        } catch {
            throw mapIssue(error)
        }
        // A retirement or another restore may have advanced the directory while
        // authentication awaited. The store re-reads phase/adoption/active/
        // maintenance and requires this exact revision.
        let fresh = try await directory.snapshot()
        guard fresh.active == nil else { throw HostLifecycleIssue.invalidRuntime }
        do {
            return try await directory.restoreRetiredBundledRuntime(
                runtime, lock: ownership, expectedRevision: fresh.revision)
        } catch {
            throw mapIssue(error)
        }
    }

    /// A live target catalogue is only read. A missing one is opened for creation
    /// while holding its own instance lock, so this preparation cannot become a
    /// second writer beside a running published Host.
    private func targetHostID(_ runtime: HostRuntimeRecord, create: Bool = true) throws -> UUID {
        let catalogue = try targetCatalogue(runtime, create: create)
        let database = catalogue.appendingPathComponent("sessions.sqlite")
        if !create || FileManager.default.fileExists(atPath: database.path) {
            return try SessionStore(directory: catalogue, readOnly: true, managed: true,
                                    namespace: runtime.namespace, layout: directory.managedSessionLayout).hostID
        }
        let paths = try managedPaths(runtime.namespace, runtime.key)
        let ownership: HostServiceOwnership
        do { ownership = try HostServiceOwnership(paths: paths) }
        catch { throw HostLifecycleIssue.unavailable }
        defer { withExtendedLifetime(ownership) {} }
        return try SessionStore(directory: catalogue, managed: true,
                                namespace: runtime.namespace, layout: directory.managedSessionLayout).hostID
    }

    private func targetCatalogue(_ runtime: HostRuntimeRecord, create: Bool = true) throws -> URL {
        let keyed = directory.hostDirectoryURL
            .appendingPathComponent(runtime.key.rawValue, isDirectory: true)
        _ = try privateDirectory(keyed, create: create)
        return try privateDirectory(keyed.appendingPathComponent("Catalogue", isDirectory: true),
                                    create: create)
    }

    private func privateDirectory(_ url: URL, create: Bool) throws -> URL {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard create, errno == ENOENT else { throw HostLifecycleIssue.storageUnavailable }
            // `mkdir` reports an existing directory as EEXIST. A competing
            // driver may have created it after our absence check; validate the
            // node below instead of turning that first-bootstrap race into a
            // storage fault.
            let result = url.path.withCString { mkdir($0, 0o700) }
            guard result == 0 || errno == EEXIST else {
                throw HostLifecycleIssue.storageUnavailable
            }
        }
        guard lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o700 else {
            throw HostLifecycleIssue.storageUnavailable
        }
        return url
    }

    private func runtimeBundle(_ runtime: HostRuntimeRecord) throws -> URL {
        guard !runtime.bundleRelativePath.hasPrefix("/"),
              !runtime.bundleRelativePath.contains(".."),
              !runtime.bundleRelativePath.contains("\\") else {
            throw HostLifecycleIssue.invalidRuntime
        }
        return baseDirectory.appendingPathComponent(runtime.bundleRelativePath,
                                                    isDirectory: true)
    }
}

/// Narrow external boundaries for retirement. Owner calls remain injected so
/// tests never touch a personal Host; service, publication and deletion stay
/// inside the guarded deployment actor rather than exposing a second removable
/// bundle boundary to the controller.
struct HostRetirementDependencies: Sendable {
    typealias PeerInfo = @Sendable (HostRuntimeRecord) async throws -> HostRuntimeInfo?
    typealias PrepareRetirement = @Sendable (HostRuntimeRecord,
                                             HostReference) async throws -> HostRetirementReceipt
    typealias EndForMaintenance = @Sendable (HostRuntimeRecord,
                                             HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus
    typealias MaintenanceStatus = @Sendable (HostRuntimeRecord,
                                             HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus
    typealias Published = @Sendable (HostRuntimeRecord) async throws -> HostVerifiedPublishedRuntime?
    typealias RetireRuntime = @Sendable (HostRuntimeRecord,
                                         HostRetirementReceipt) async -> HostRetirementResult
    typealias ReconcileRetirement = @Sendable (HostRuntimeRecord,
                                               HostRetirementReceipt) async -> HostRetirementResult
    /// Acquire the exact original instance lock a stopped retired owner left
    /// behind. The controller holds it across restore authentication and the
    /// directory transaction, so the shared retirement sequence cannot enter
    /// between those checks and its unregister/delete effects.
    typealias RestorationGuard = @Sendable (HostRuntimeRecord) async throws
        -> HostServiceOwnership

    let peerInfo: PeerInfo
    let prepareRetirement: PrepareRetirement
    let endForMaintenance: EndForMaintenance
    let maintenanceStatus: MaintenanceStatus
    let published: Published
    let retireRuntime: RetireRuntime
    let reconcileRetirement: ReconcileRetirement
    let acquireRestorationGuard: RestorationGuard

    static func production(baseDirectory: URL,
                           directory: HostDirectoryStore,
                           deployment: HostRuntimeDeployment,
                           managedPaths: @escaping @Sendable (String, HostBuildKey) throws -> HostServicePaths,
                           restorationGuard: @escaping RestorationGuard)
        -> HostRetirementDependencies {
        HostRetirementDependencies(
            peerInfo: { runtime in
                let peer = RemoteTerminalHost(
                    paths: try managedPaths(runtime.namespace, runtime.key))
                _ = await peer.sessions()
                let info = await peer.runtimeInfo()
                await peer.disconnect()
                return info
            },
            prepareRetirement: { runtime, expected in
                let peer = RemoteTerminalHost(
                    paths: try managedPaths(runtime.namespace, runtime.key))
                do {
                    let receipt = try await peer.prepareRetirement(expected: expected)
                    await peer.disconnect()
                    return receipt
                } catch {
                    await peer.disconnect()
                    throw error
                }
            },
            endForMaintenance: { runtime, request in
                let peer = RemoteTerminalHost(
                    paths: try managedPaths(runtime.namespace, runtime.key))
                do {
                    let status = try await peer.endForMaintenance(request)
                    await peer.disconnect()
                    return status
                } catch {
                    await peer.disconnect()
                    throw error
                }
            },
            maintenanceStatus: { runtime, identity in
                let peer = RemoteTerminalHost(
                    paths: try managedPaths(runtime.namespace, runtime.key))
                do {
                    let status = try await peer.maintenanceStatus(identity)
                    await peer.disconnect()
                    return status
                } catch {
                    await peer.disconnect()
                    throw error
                }
            },
            published: { runtime in
                let url = baseDirectory.appendingPathComponent(runtime.bundleRelativePath,
                                                               isDirectory: true)
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                return try await deployment.inspectForRetirement(url)
            },
            retireRuntime: { runtime, receipt in
                await deployment.retire(runtime, receipt: receipt, directory: directory)
            },
            reconcileRetirement: { runtime, receipt in
                await deployment.reconcileRetirement(runtime, receipt: receipt,
                                                     directory: directory)
            },
            acquireRestorationGuard: { runtime in
                try await restorationGuard(runtime)
            })
    }
}
#endif
