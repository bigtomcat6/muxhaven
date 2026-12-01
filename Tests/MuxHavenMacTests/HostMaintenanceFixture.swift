#if os(macOS)
import Foundation
import CSQLite
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

/// Test-only model of the external mapping observation. It never represents
/// production proof by itself; `proofValid` must also be affirmatively supplied.
enum HostRuntimeMapping: Equatable, Sendable {
    case unmapped, mapped, unknown
}

/// Narrow test-only model of the external mapping authority for one runtime.
/// The deletion proof acquires an exclusive mapping exclusion that is held
/// across the whole action, so a competing admission is refused until the
/// action returns and the exclusion is cleared. This is modelled state for the
/// fixture only; it is not production proof or an inventory.
final class MaintenanceMappingModel: @unchecked Sendable {
    enum Admission: Equatable, Sendable {
        case admitted, rejected, alreadyMapped
    }

    private let lock = NSLock()
    private var mapped: Set<HostBuildKey> = []
    private var excluded: HostBuildKey?
    private var rejections = 0
    private var acquisitions = 0

    func observe(_ key: HostBuildKey, _ state: HostRuntimeMapping) {
        lock.lock()
        switch state {
        case .unmapped: mapped.remove(key)
        case .mapped, .unknown: mapped.insert(key)
        }
        lock.unlock()
    }

    func acquireExclusion(for key: HostBuildKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard excluded == nil, !mapped.contains(key) else { return false }
        excluded = key
        acquisitions += 1
        return true
    }

    func releaseExclusion(for key: HostBuildKey) {
        lock.lock()
        if excluded == key { excluded = nil }
        lock.unlock()
    }

    func admit(_ key: HostBuildKey) -> Admission {
        lock.lock(); defer { lock.unlock() }
        if excluded == key {
            rejections += 1
            return .rejected
        }
        if mapped.contains(key) { return .alreadyMapped }
        mapped.insert(key)
        return .admitted
    }

    func isExcluded(_ key: HostBuildKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return excluded == key
    }

    func rejectionCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return rejections
    }

    func acquisitionCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return acquisitions
    }
}

/// Action-specific probe of the exact original-lock acquisition outcome. Only
/// `originalLockHeld` means a live guard is held; a missing or unsafe identity
/// is reported separately instead of being folded into "held".
enum MaintenanceOwnershipProbe: String, Sendable {
    case held
    case free
    case missingOriginalLock
    case unsafeOriginalIdentity
    case unavailable

    static func observe(_ paths: HostServicePaths) -> MaintenanceOwnershipProbe {
        do {
            let ownership = try HostServiceOwnership.acquireExistingForRetirement(paths: paths)
            withExtendedLifetime(ownership) {}
            return .free
        } catch HostServiceOwnershipError.originalLockHeld {
            return .held
        } catch HostServiceOwnershipError.missingOriginalLock {
            return .missingOriginalLock
        } catch HostServiceOwnershipError.unsafeOriginalIdentity {
            return .unsafeOriginalIdentity
        } catch {
            return .unavailable
        }
    }
}

/// Injected fixture-assembly failures. Every case throws after the named owners
/// have already been created, so the catch path exercises immediate ownership
/// and joined cleanup rather than deleting a root that still has live owners.
enum MaintenanceFixtureFailure: Sendable, Equatable, CaseIterable {
    case afterFirstLocal
    case afterAllLocals
    case duringPersistent
    case afterHosts
    case afterGenerations
    case afterFirstBundle
    case afterLocks
}

/// Immediate ownership of every Local/Persistent owner created while a fixture
/// or replacement Host is assembled. A throwing setup step never strands an
/// owner: the catch path joins all owned teardown before the fixture path may be
/// deleted, and retains the actual owners when that join is inconclusive.
final class MaintenanceConstruction: @unchecked Sendable {
    private let lock = NSLock()
    private var locals: [LocalTerminalHost] = []
    private var hosts: [PersistentTerminalHost] = []
    private var shutdownBarrier: (@Sendable () async -> Void)?
    private var shutdownTask: Task<Void, Never>?
    private var shutdownComplete = false

    func makeLocal(configuration: HostConfiguration) -> LocalTerminalHost {
        let local = LocalTerminalHost(configuration: configuration)
        lock.lock(); locals.append(local); lock.unlock()
        return local
    }

    func makeHost(local: LocalTerminalHost, store: SessionStore, generation: UUID,
                  policy: ManagedHostPolicy?,
                  recoveryValidator: @escaping @Sendable (OpenCodeResumeContext,
                                                           OpenCodeConfigurationReference?) async throws -> Void)
        throws -> PersistentTerminalHost {
        let host = try PersistentTerminalHost(
            local: local, store: store, generation: generation, policy: policy,
            recoveryValidator: recoveryValidator)
        lock.lock()
        locals.removeAll { $0 === local }
        hosts.append(host)
        lock.unlock()
        return host
    }

    func setShutdownBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        lock.lock(); shutdownBarrier = barrier; lock.unlock()
    }

    func retainedOwnerCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return locals.count + hosts.count
    }

    /// Starts (or joins) the single teardown operation. A bounded wait that does
    /// not observe completion returns false while the actual owners remain held
    /// by the running task; callers must retain this construction and path.
    func shutdownJoined(timeout: Duration = .seconds(5)) async -> Bool {
        let task = shutdownTaskHandle()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if isShutdownComplete() { return true }
            do { try await Task.sleep(for: .milliseconds(10)) }
            catch { return isShutdownComplete() }
        }
        _ = task
        return isShutdownComplete()
    }

    private func shutdownTaskHandle() -> Task<Void, Never> {
        lock.lock(); defer { lock.unlock() }
        if let existing = shutdownTask { return existing }
        let created = Task { await self.performShutdown() }
        shutdownTask = created
        return created
    }

    func waitUntilShutdownCompleted() async {
        let task: Task<Void, Never>? = lock.withLock { shutdownTask }
        await task?.value
    }

    private func isShutdownComplete() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return shutdownComplete
    }

    private func performShutdown() async {
        let barrier = lock.withLock { shutdownBarrier }
        if let barrier { await barrier() }
        let (ownedLocals, ownedHosts) = lock.withLock { (locals, hosts) }
        for host in ownedHosts { await host.shutdown() }
        for local in ownedLocals { await local.shutdown() }
        lock.withLock {
            locals.removeAll()
            hosts.removeAll()
            shutdownComplete = true
        }
    }
}

/// Retains construction owners and their root path when the fixture catch could
/// not conclude the joined teardown. This is failure-only evidence, never a
/// success path or a cleanup substitute.
private final class MaintenanceConstructionRetention: @unchecked Sendable {
    private let lock = NSLock()
    private var retained: [(MaintenanceConstruction, URL)] = []

    func retain(_ construction: MaintenanceConstruction, root: URL) {
        lock.lock()
        if !retained.contains(where: { $0.1 == root }) {
            retained.append((construction, root))
        }
        lock.unlock()
    }
}

/// Controlled owner-status observation failures. These exercise the controller's
/// typed error classification without replacing the real directory projection.
enum MaintenanceObservationFailure: Error, Equatable, Sendable {
    case typed(HostLifecycleIssue)
    case wrapped(HostLifecycleIssue)
    case notRunning
    case genericStartFailure
    case unclassified
}

struct MaintenanceScript: Sendable {
    var unreachable: Set<HostBuildKey> = []
    var observationFailures: [HostBuildKey: MaintenanceObservationFailure] = [:]
    var mismatchedObservationIdentity: Set<HostBuildKey> = []
    var gatedStatus: Set<HostBuildKey> = []
    var statusGate: MaintenancePeerGate?
    /// Fails the owner-info revalidation only after that owner has affirmed one
    /// maintenance end. This distinguishes a preflight refusal from a truthful
    /// partial result after reachability loss.
    var unreachableAfterEnd: Set<HostBuildKey> = []
    /// The first accepted end for each listed owner still executes through the
    /// real owner. Later effects on the same owner observe a partial cleanup
    /// failure instead of a second destructive call.
    var partialTermination: Set<HostBuildKey> = []
    var serviceStatus: HostServiceRegistration = .notRegistered
    var unregisterResult: HostServiceRegistration = .notRegistered
    var mapping: HostRuntimeMapping = .unmapped
    /// Positive unmapping proof must be modelled separately from an idle lock or
    /// a mapping snapshot. A false value must keep the deletion action uninvoked.
    var proofValid = true
    var proofExpiresBeforeDelete = false
    var proofReplacesPublicationBeforeRemoval = false
    /// Replaces the authenticated publication while the status command is in
    /// flight, exercising the revalidation before any unregister.
    var serviceReplacesPublicationBeforeStatusReply = false
    /// Pauses the Nth signature verification (1-based) at the real deployment
    /// authentication boundary. The test can then replace the original lock or
    /// runtime directory before releasing the await.
    var gatedSignatureVerification: Int?
    var signatureGate: MaintenancePeerGate?
    var managedEnsureFails = false
    var hostOverrides: [HostBuildKey: PersistentTerminalHost] = [:]
    /// Pauses the controller's owner-info read for the listed builds. The
    /// final-contract regressions use this barrier to interleave recovery or a
    /// selection change while durable authority exists.
    var gatedPeerInfo: Set<HostBuildKey> = []
    var peerInfoGate: MaintenancePeerGate?
    /// When true the owner-info barrier is armed only after the review has won
    /// its driver claim, so the test exercises post-claim revalidation rather
    /// than the initial preflight.
    var gatePeerInfoOnlyAfterClaim = false
    /// Pauses an owner end after the real effect has been admitted and returned.
    /// A test can then change publication/selection before the next submission.
    var endGate: MaintenancePeerGate?
    /// Reports a reachable owner without the lifecycle capability so target
    /// preflight can be distinguished from publication verification.
    var unsupportedLifecycle: Set<HostBuildKey> = []
    /// Reports a reachable target without the maintenance capability. Review
    /// preparation does not require it, so confirmation preflight owns the
    /// refusal and its target/build-level diagnostic.
    var unsupportedMaintenance: Set<HostBuildKey> = []
    var surfaceRevisionOverrides: [HostBuildKey: Int] = [:]
    var conversationRevisionOverrides: [HostBuildKey: Int] = [:]
    /// Explicit processless owner boundary for controller tests. Local client and
    /// registry stop behavior is covered by the Host's controlled HTTP suite.
    var conversationTickets: [TerminalSessionID: OpenCodeServiceTicket] = [:]
    var conversationCleanupConfirmed = true
    /// Ends the owned PTY through the local owner but skips the durable
    /// attempt-cleanup acknowledgement. This is a fixture for the
    /// "ended operation is not cleanup success" finding.
    var endPTYWithoutCleanup = false
    /// Arms `peerInfoGate` only after every reviewed effect has affirmative
    /// PTY/cleanup evidence. This pauses the final activation preflight, not an
    /// earlier submission preflight.
    var gatePeerInfoAfterEffects = false
    /// Fires after a gated peer-info read resumes so cancellation lands after
    /// that production await returns, rather than making the wait itself throw.
    var cancelAfterPeerGate: MaintenanceCallerCancellation?
    /// Emits connection-reconciliation event markers only when the matching
    /// fake boundary is actually reached. The status boundary records the
    /// durable gate-cleared fact it observes before serving the read.
    var connectionEventOrder = false
}

enum MaintenancePeerGateError: Error, Equatable {
    case timedOut
    case releasedBeforeExpectedEntry
}

/// Deterministic test barrier for controller awaits. Waits are bounded and
/// cancellation-aware, and deliberately store no continuations: each wait polls
/// with a cancellation-aware sleep and a deadline. A missed release therefore
/// throws `timedOut`; cancellation propagates from `Task.sleep`; release before
/// the expected arrival makes `waitUntilEntered` throw instead of hanging. No
/// entry or release waiter can be left suspended.
actor MaintenancePeerGate {
    static let defaultTimeout: Duration = .seconds(10)

    private let expected: Int
    private var entered = 0
    private var released = false

    init(expected: Int = 1) {
        self.expected = expected
    }

    func arriveAndWait(timeout: Duration = defaultTimeout) async throws {
        entered += 1
        let deadline = ContinuousClock.now + timeout
        while !released {
            guard ContinuousClock.now < deadline else {
                throw MaintenancePeerGateError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitUntilEntered(timeout: Duration = defaultTimeout) async throws {
        let deadline = ContinuousClock.now + timeout
        while entered < expected {
            guard !released else {
                throw MaintenancePeerGateError.releasedBeforeExpectedEntry
            }
            guard ContinuousClock.now < deadline else {
                throw MaintenancePeerGateError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func release() {
        released = true
    }

    func entryCount() -> Int { entered }
    func isReleased() -> Bool { released }
}

/// Ordering evidence shared with synchronous external-boundary closures. Values
/// are only appended under `lock`, so a service/paths closure can record the
/// actual operation boundary without storing an async continuation.
final class MaintenanceEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock(); values.append(value); lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return values
    }

    func appendOnce(_ value: String) {
        lock.lock()
        if !values.contains(value) { values.append(value) }
        lock.unlock()
    }
}

actor MaintenanceProbe {
    nonisolated let eventLog = MaintenanceEventLog()
    nonisolated let mapping = MaintenanceMappingModel()
    private var services: [(HostServiceAction, HostBuildKey)] = []
    private var removed: [HostBuildKey] = []
    private var managed: [(HostBuildKey, URL)] = []
    private var ends: [(HostBuildKey, HostMaintenanceEndRequest)] = []
    private var endedOwners: Set<HostBuildKey> = []
    private var replacements: [HostBuildKey: HostVerifiedPublishedRuntime] = [:]
    private var signatureVerifications = 0
    private var retirementCalls = 0
    private var selectedStarts = 0
    private var statusAttempts: [(HostBuildKey, HostMaintenanceEffectIdentity)] = []
    private var ensureCalls = 0
    private var connectionPasses = 0

    nonisolated func recordEvent(_ value: String) { eventLog.append(value) }
    nonisolated func recordEventOnce(_ value: String) { eventLog.appendOnce(value) }

    func recordRetirementCall() { retirementCalls += 1 }
    func retirementCallCount() -> Int { retirementCalls }
    func recordStatusAttempt(_ key: HostBuildKey,
                             _ identity: HostMaintenanceEffectIdentity) {
        statusAttempts.append((key, identity))
    }
    func statusAttemptCount(for key: HostBuildKey) -> Int {
        statusAttempts.count { $0.0 == key }
    }
    func statusAttemptCount(identity: HostMaintenanceEffectIdentity) -> Int {
        statusAttempts.count { $0.1 == identity }
    }
    func recordEnsureCall() { ensureCalls += 1 }
    func ensureCallCount() -> Int { ensureCalls }
    func recordConnectionPass() { connectionPasses += 1 }
    func connectionPassCount() -> Int { connectionPasses }
    func recordSelectedStart() {
        selectedStarts += 1
        eventLog.append("selected-start")
    }
    func selectedStartCount() -> Int { selectedStarts }

    func recordSignatureVerification() -> Int {
        signatureVerifications += 1
        return signatureVerifications
    }

    func recordService(_ action: HostServiceAction, _ key: HostBuildKey) {
        services.append((action, key))
    }
    func recordRemoval(_ key: HostBuildKey) { removed.append(key) }
    func recordManaged(_ key: HostBuildKey, _ url: URL) { managed.append((key, url)) }
    func events() -> [String] { eventLog.snapshot() }
    func unregisterCount() -> Int { services.count { $0.0 == .unregister } }
    func unregisterCount(for key: HostBuildKey) -> Int {
        services.count { $0.0 == .unregister && $0.1 == key }
    }
    func removeCount() -> Int { removed.count }
    func removeCount(for key: HostBuildKey) -> Int { removed.count { $0 == key } }
    func serviceActions(for key: HostBuildKey) -> [(HostServiceAction, HostBuildKey)] {
        services.filter { $0.1 == key }
    }
    func recordEnd(_ key: HostBuildKey, _ request: HostMaintenanceEndRequest) {
        ends.append((key, request))
        endedOwners.insert(key)
    }
    func replacePublication(_ key: HostBuildKey, with value: HostVerifiedPublishedRuntime) {
        replacements[key] = value
    }
    func publicationReplacement(for key: HostBuildKey) -> HostVerifiedPublishedRuntime? {
        replacements[key]
    }

    func serviceActions() -> [(HostServiceAction, HostBuildKey)] { services }
    func removals() -> [HostBuildKey] { removed }
    func managedCalls() -> [(HostBuildKey, URL)] { managed }
    func endRequests() -> [HostMaintenanceEndRequest] { ends.map(\.1) }
    func endCount(for key: HostBuildKey) -> Int {
        ends.count { $0.0 == key }
    }
    func hasEnded(_ key: HostBuildKey) -> Bool { endedOwners.contains(key) }
}

private enum MaintenanceFixtureError: Error {
    case fixture
}

/// Failure-only retention for a fixture whose controlled children could not be
/// joined. Keeping the value alive retains the real Local/Host owners and every
/// affected path; it is never used as a success path.
private final class MaintenanceFixtureRetention: @unchecked Sendable {
    private let lock = NSLock()
    private var fixtures: [HostMaintenanceFixture] = []

    func retain(_ fixture: HostMaintenanceFixture) {
        lock.lock()
        if !fixtures.contains(where: { $0.root == fixture.root }) {
            fixtures.append(fixture)
        }
        lock.unlock()
    }

    func release(_ root: URL) {
        lock.lock(); fixtures.removeAll { $0.root == root }; lock.unlock()
    }
}

/// Lock-guarded completion marker for one registered controller caller.
private final class MaintenanceCallerFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.lock(); fired = true; lock.unlock()
    }

    var isFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }
}

/// Lock-guarded start marker. The caller body polls this before entering, so the
/// fixture can register it first without storing a suspension continuation.
private final class MaintenanceCallerStart: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false

    func open() {
        lock.lock(); opened = true; lock.unlock()
    }

    var isOpened: Bool {
        lock.lock(); defer { lock.unlock() }
        return opened
    }
}

/// One-shot cancellation handle for a registered controller caller. All mutable
/// state is guarded by `lock`; `fire` copies the action before invoking it outside
/// the lock so the action cannot re-enter this class.
final class MaintenanceCallerCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    private var fired = false

    func arm(_ action: @escaping @Sendable () -> Void) {
        lock.lock(); self.action = action; lock.unlock()
    }

    func fire() {
        lock.lock()
        guard !fired else { lock.unlock(); return }
        fired = true
        let action = self.action
        lock.unlock()
        action?()
    }

    var hasFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }
}

/// Fixture-owned controller caller registry. `call` registers the task before
/// its body can enter; `joinAll` first waits for every completion flag with a
/// bounded, cancellation-aware sleep, then joins the actual tasks. Reuses the
/// narrow Task 2 done-flag/join pattern rather than a generic task framework.
private final class MaintenanceCallerRegistry: @unchecked Sendable {
    private typealias Call = (done: MaintenanceCallerFlag,
                              join: @Sendable () async -> Void)
    private let lock = NSLock()
    private var calls: [Call] = []

    func register(done: MaintenanceCallerFlag,
                  join: @escaping @Sendable () async -> Void) {
        lock.lock(); calls.append((done: done, join: join)); lock.unlock()
    }

    func joinAll(timeout: Duration = .seconds(10)) async -> Bool {
        let pending = snapshot()
        guard !pending.isEmpty else { return true }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline,
              !pending.allSatisfy({ $0.done.isFired }) {
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return false
            }
        }
        guard pending.allSatisfy({ $0.done.isFired }) else { return false }
        clear()
        for call in pending { await call.join() }
        return true
    }

    private func snapshot() -> [Call] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    private func clear() {
        lock.lock(); calls.removeAll(); lock.unlock()
    }
}

/// Real directory, real managed owners and real catalogues. Only service
/// registration, mapping observation and bundle deletion are scripted.
struct HostMaintenanceFixture: Sendable {
    private static let failedRetention = MaintenanceFixtureRetention()
    private static let failedConstruction = MaintenanceConstructionRetention()

    let root: URL
    let baseDirectory: URL
    let directoryRoot: URL
    let runtimeBase: URL
    let legacyCatalogue: URL
    let legacyPaths: HostServicePaths
    let directory: HostDirectoryStore
    let namespace = HostDeploymentNamespace.production
    private let callers = MaintenanceCallerRegistry()

    let formerKey: HostBuildKey
    let sourceKey: HostBuildKey
    let targetKey: HostBuildKey
    let formerPaths: HostServicePaths
    let sourcePaths: HostServicePaths
    let targetPaths: HostServicePaths
    let formerRuntime: HostRuntimeRecord
    let sourceRuntime: HostRuntimeRecord
    let targetRuntime: HostRuntimeRecord
    let formerStore: SessionStore
    let sourceStore: SessionStore
    let targetStore: SessionStore
    let formerGeneration: UUID
    let sourceGeneration: UUID
    let targetGeneration: UUID
    let formerPolicy: ManagedHostPolicy
    let sourcePolicy: ManagedHostPolicy
    let targetPolicy: ManagedHostPolicy
    let formerHost: PersistentTerminalHost
    let sourceHost: PersistentTerminalHost
    let targetHost: PersistentTerminalHost
    let formerVerified: HostVerifiedPublishedRuntime
    let sourceVerified: HostVerifiedPublishedRuntime
    let targetVerified: HostVerifiedPublishedRuntime

    static func make(failure: MaintenanceFixtureFailure? = nil,
                     root requestedRoot: URL? = nil,
                     surfaces: Bool = false) async throws -> Self {
        let root = requestedRoot ?? URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-maint-" + String(UUID().uuidString.prefix(12)),
                                    isDirectory: true)
        let construction = MaintenanceConstruction()
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try setMode(root, 0o700)
            let base = root.appendingPathComponent("AppSupport", isDirectory: true)
            let directoryRoot = root.appendingPathComponent("Directory", isDirectory: true)
            let runtimeBase = root.appendingPathComponent("RuntimeBase", isDirectory: true)
            let legacyCatalogue = root.appendingPathComponent("LegacyCatalogue", isDirectory: true)
            let legacyBase = root.appendingPathComponent("Legacy", isDirectory: true)
            for item in [base, directoryRoot, runtimeBase, legacyCatalogue, legacyBase] {
                try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                try setMode(item, 0o700)
            }
            let directory = try HostDirectoryStore(directory: directoryRoot, verifiedFreshNamespace: surfaces)
            let layout = directory.managedSessionLayout
            let formerKey = try key()
            let sourceKey = try key()
            let targetKey = try key()
            let formerStore = try store(directoryRoot: directoryRoot, key: formerKey, layout: layout)
            let sourceStore = try store(directoryRoot: directoryRoot, key: sourceKey, layout: layout)
            let targetStore = try store(directoryRoot: directoryRoot, key: targetKey, layout: layout)
            let formerRuntime = runtime(key: formerKey, hostID: formerStore.hostID)
            let sourceRuntime = runtime(key: sourceKey, hostID: sourceStore.hostID)
            let targetRuntime = runtime(key: targetKey, hostID: targetStore.hostID)
            for value in [formerRuntime, sourceRuntime, targetRuntime] {
                try await directory.register(value)
            }
            try await directory.activate(
                formerKey,
                order: HostDistributionOrder(channel: "production", major: 0, minor: 1,
                                             patch: 0, build: 1),
                expectedRevision: 0, explicit: true)

            let formerGeneration = UUID()
            let sourceGeneration = UUID()
            let targetGeneration = UUID()
            let formerPolicy = ManagedHostPolicy(
                directory: directory, build: formerKey,
                reference: HostReference(hostID: formerStore.hostID,
                                         generation: formerGeneration),
                catalogueBase: root)
            let sourcePolicy = ManagedHostPolicy(
                directory: directory, build: sourceKey,
                reference: HostReference(hostID: sourceStore.hostID,
                                         generation: sourceGeneration),
                catalogueBase: root)
            let targetPolicy = ManagedHostPolicy(
                directory: directory, build: targetKey,
                reference: HostReference(hostID: targetStore.hostID,
                                         generation: targetGeneration),
                catalogueBase: root)
            let validator: @Sendable (OpenCodeResumeContext,
                                      OpenCodeConfigurationReference?) async throws -> Void = { _, _ in }
            // Every Local is tracked at creation, before any throwing Host or
            // publication step. A failure below must shut these actual owners
            // down before the fixture path is removed.
            let formerLocal = construction.makeLocal(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            if failure == .afterFirstLocal { throw MaintenanceFixtureError.fixture }
            let sourceLocal = construction.makeLocal(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let targetLocal = construction.makeLocal(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            if failure == .afterAllLocals { throw MaintenanceFixtureError.fixture }
            if failure == .duringPersistent {
                let badKey = try key()
                let badStore = try store(directoryRoot: directoryRoot, key: badKey, layout: layout)
                // A damaged catalogue makes PersistentTerminalHost.init throw
                // after its Local exists; the tracked Local must still be joined.
                try badStore.execute("DROP TABLE records")
                let badLocal = construction.makeLocal(configuration: HostConfiguration(
                    runtimeBase: URL(fileURLWithPath: "/private/tmp")))
                _ = try construction.makeHost(
                    local: badLocal, store: badStore, generation: UUID(), policy: nil,
                    recoveryValidator: validator)
                throw MaintenanceFixtureError.fixture
            }
            let formerHost = try construction.makeHost(
                local: formerLocal, store: formerStore, generation: formerGeneration,
                policy: formerPolicy, recoveryValidator: validator)
            let sourceHost = try construction.makeHost(
                local: sourceLocal, store: sourceStore, generation: sourceGeneration,
                policy: sourcePolicy, recoveryValidator: validator)
            let targetHost = try construction.makeHost(
                local: targetLocal, store: targetStore, generation: targetGeneration,
                policy: targetPolicy, recoveryValidator: validator)
            if failure == .afterHosts { throw MaintenanceFixtureError.fixture }
            try await formerPolicy.publishExecutingGeneration()
            try await sourcePolicy.publishExecutingGeneration()
            try await targetPolicy.publishExecutingGeneration()
            if failure == .afterGenerations { throw MaintenanceFixtureError.fixture }
            let formerVerified = try makeBundle(base: base, namespace: HostDeploymentNamespace.production,
                                                key: formerKey)
            if failure == .afterFirstBundle { throw MaintenanceFixtureError.fixture }
            let sourceVerified = try makeBundle(base: base, namespace: HostDeploymentNamespace.production,
                                                key: sourceKey)
            let targetVerified = try makeBundle(base: base, namespace: HostDeploymentNamespace.production,
                                                key: targetKey)
            let formerPaths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: formerKey,
                base: runtimeBase)
            let sourcePaths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: sourceKey,
                base: runtimeBase)
            let targetPaths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: targetKey,
                base: runtimeBase)
            // Controlled disposable original locks exist before any retirement
            // call, matching a Host that created its lock during startup. They
            // are unheld here; a test that models a live owner retains its own
            // ownership value explicitly.
            for paths in [formerPaths, sourcePaths, targetPaths] {
                let ownership = try HostServiceOwnership(paths: paths)
                withExtendedLifetime(ownership) {}
            }
            if failure == .afterLocks { throw MaintenanceFixtureError.fixture }
            let legacyPaths = try HostServicePaths(namespace: "test", base: legacyBase)
            return Self(root: root, baseDirectory: base, directoryRoot: directoryRoot,
                        runtimeBase: runtimeBase,
                        legacyCatalogue: legacyCatalogue, legacyPaths: legacyPaths,
                        directory: directory, formerKey: formerKey, sourceKey: sourceKey,
                        targetKey: targetKey,
                        formerPaths: formerPaths, sourcePaths: sourcePaths, targetPaths: targetPaths,
                        formerRuntime: formerRuntime,
                        sourceRuntime: sourceRuntime, targetRuntime: targetRuntime,
                        formerStore: formerStore, sourceStore: sourceStore,
                        targetStore: targetStore, formerGeneration: formerGeneration,
                        sourceGeneration: sourceGeneration, targetGeneration: targetGeneration,
                        formerPolicy: formerPolicy, sourcePolicy: sourcePolicy,
                        targetPolicy: targetPolicy, formerHost: formerHost,
                        sourceHost: sourceHost, targetHost: targetHost,
                        formerVerified: formerVerified, sourceVerified: sourceVerified,
                        targetVerified: targetVerified)
        } catch {
            // Joined teardown precedes path deletion. If the join cannot be
            // concluded, retain the actual owners and path instead of deleting.
            let joined = await construction.shutdownJoined()
            if joined {
                try? FileManager.default.removeItem(at: root)
            } else {
                Self.failedConstruction.retain(construction, root: root)
            }
            throw error
        }
    }

    func store() throws -> HostDirectoryStore {
        try HostDirectoryStore(directory: directoryRoot)
    }

    /// Replacement-host assembly for generation tests. The Local is tracked by
    /// the construction before the potentially throwing Persistent initializer,
    /// so a failure never leaves it outside the test's cleanup.
    func makeReplacementHost(for key: HostBuildKey,
                             store: SessionStore,
                             generation: UUID,
                             construction: MaintenanceConstruction) throws
        -> PersistentTerminalHost {
        let local = construction.makeLocal(configuration: HostConfiguration(
            runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let policy: ManagedHostPolicy?
        switch key {
        case formerKey, sourceKey, targetKey:
            policy = ManagedHostPolicy(
                directory: directory, build: key,
                reference: HostReference(hostID: store.hostID, generation: generation),
                catalogueBase: root)
        default:
            policy = nil
        }
        return try construction.makeHost(
            local: local, store: store, generation: generation, policy: policy,
            recoveryValidator: { _, _ in })
    }

    func activateSource() async throws {
        let revision = try await directory.snapshot().revision
        try await directory.activate(
            sourceKey,
            order: HostDistributionOrder(channel: "production", major: 0, minor: 2,
                                         patch: 0, build: 1),
            expectedRevision: revision, explicit: true)
    }

    func activateTarget() async throws {
        let revision = try await directory.snapshot().revision
        try await directory.activate(
            targetKey,
            order: HostDistributionOrder(channel: "production", major: 0, minor: 3,
                                         patch: 0, build: 1),
            expectedRevision: revision, explicit: true)
    }

    func createFormerTerminal() async throws -> TerminalSession {
        try await formerHost.create(spec)
    }

    func createSourceTerminal() async throws -> TerminalSession {
        try await sourceHost.create(spec)
    }

    func conversationOwnerBoundary() async throws -> (TerminalSession, OpenCodeServiceTicket) {
        let recordID = SessionRecordID(), terminalID = TerminalSessionID(), operationID = UUID()
        let owner = HostReference(hostID: sourceStore.hostID, generation: sourceGeneration)
        let allocation = HostAllocation(id: operationID, recordID: recordID, terminalID: terminalID,
            build: sourceKey, activationRevision: try await directory.snapshot().revision)
        try await directory.reserveCreate(allocation, surface: .conversation)
        let terminal = HostedTerminalReference(host: owner, terminalID: terminalID)
        try await directory.recordAllocationOutcome(id: operationID, outcome: .unknown)
        try await directory.recordAllocationOutcome(id: operationID, outcome: .started(terminal))
        try await directory.commitRoute(HostRecordRoute(recordID: recordID, current: terminal, revision: 1),
            operationID: operationID)
        let session = TerminalSession(id: terminalID, title: "Conversation boundary", workingDirectory: root.path,
            harness: .opencode, process: .running, recordID: recordID, surface: .conversation)
        let ticket = OpenCodeServiceTicket(hostGeneration: sourceGeneration, serviceGeneration: UUID(), leaseID: UUID(),
            launch: OpenCodeServiceLaunch(terminalID: terminalID, bridgeID: UUID()))
        return (session, ticket)
    }

    func createTargetTerminal() async throws -> TerminalSession {
        try await targetHost.create(spec)
    }

    var spec: TerminalLaunchSpec {
        TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                           workingDirectory: "/tmp", title: "maintenance fixture",
                           harness: .shell)
    }

    func host(_ key: HostBuildKey,
              overrides: [HostBuildKey: PersistentTerminalHost] = [:]) throws
        -> PersistentTerminalHost {
        if let override = overrides[key] { return override }
        switch key {
        case formerKey: return formerHost
        case sourceKey: return sourceHost
        case targetKey: return targetHost
        default: throw MaintenanceFixtureError.fixture
        }
    }

    func verified(_ key: HostBuildKey) -> HostVerifiedPublishedRuntime? {
        switch key {
        case formerKey: return formerVerified
        case sourceKey: return sourceVerified
        case targetKey: return targetVerified
        default: return nil
        }
    }

    /// Replace the published bundle with a same-path copy after the test has
    /// captured the original authenticated tree. The new inode/tree is not the
    /// pinned publication and must never authorize deletion.
    func replacePublishedBundleCopy(for key: HostBuildKey) throws {
        guard let verified = verified(key) else { throw MaintenanceFixtureError.fixture }
        Self.replaceBundleWithCopy(at: verified.published.bundleURL)
    }

    func paths(for key: HostBuildKey) throws -> HostServicePaths {
        switch key {
        case formerKey: return formerPaths
        case sourceKey: return sourcePaths
        case targetKey: return targetPaths
        default: throw MaintenanceFixtureError.fixture
        }
    }

    /// Replace only the named `l` entry while the old descriptor is held. The
    /// original guard must reject this identity change at the next boundary.
    func replaceNamedOriginalLock(for key: HostBuildKey) throws {
        let url = try paths(for: key).directory.appendingPathComponent("l")
        try FileManager.default.removeItem(at: url)
        try Data().write(to: url)
        try Self.setMode(url, 0o600)
    }

    /// Replace the whole runtime directory at the original pathname. The held
    /// descriptor still names the old directory, so the guard must reject the
    /// pathname identity before any destructive service effect.
    func replaceRuntimeDirectory(for key: HostBuildKey) throws {
        let original = try paths(for: key).directory
        let moved = original.deletingLastPathComponent()
            .appendingPathComponent(original.lastPathComponent + ".replaced-"
                                    + String(UUID().uuidString.prefix(8)),
                                    isDirectory: true)
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createDirectory(
            at: original, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try Self.setMode(original, 0o700)
        let lock = original.appendingPathComponent("l")
        try Data().write(to: lock)
        try Self.setMode(lock, 0o600)
    }

    func dependencies(_ script: MaintenanceScript,
                      probe: MaintenanceProbe) -> HostRetirementDependencies {
        HostRetirementDependencies(
            peerInfo: { runtime in
                if script.unreachable.contains(runtime.key) {
                    throw TerminalHostError.notRunning
                }
                if script.unreachableAfterEnd.contains(runtime.key),
                   await probe.hasEnded(runtime.key) {
                    throw TerminalHostError.notRunning
                }
                let host = try self.host(runtime.key, overrides: script.hostOverrides)
                _ = await host.sessions()
                let info = await host.runtimeInfo()
                if let gate = script.peerInfoGate, script.gatedPeerInfo.contains(runtime.key) {
                    let shouldGate: Bool
                    if script.gatePeerInfoAfterEffects {
                        shouldGate = await self.effectsAreComplete()
                    } else if script.gatePeerInfoOnlyAfterClaim {
                        shouldGate = (try? await self.directory.maintenance()) != nil
                    } else {
                        shouldGate = true
                    }
                    if shouldGate {
                        try await gate.arriveAndWait()
                        script.cancelAfterPeerGate?.fire()
                    }
                }
                if let info,
                   script.unsupportedLifecycle.contains(runtime.key)
                     || script.unsupportedMaintenance.contains(runtime.key)
                     || script.surfaceRevisionOverrides[runtime.key] != nil
                     || script.conversationRevisionOverrides[runtime.key] != nil {
                    return HostRuntimeInfo(
                        buildIdentity: info.buildIdentity, hostID: info.hostID,
                        generation: info.generation,
                        openCodeLaunchRevision: info.openCodeLaunchRevision,
                        openCodeTabAttentionRevision: info.openCodeTabAttentionRevision,
                        openCodeNativeTabsRevision: info.openCodeNativeTabsRevision,
                        openCodeSharedServiceRevision: info.openCodeSharedServiceRevision,
                        repositoryRevision: info.repositoryRevision,
                        worktreeRevision: info.worktreeRevision,
                        openCodeConversationRevision: script.conversationRevisionOverrides[runtime.key].map { $0 == -1 ? nil : $0 }
                            ?? info.openCodeConversationRevision,
                        hostLifecycleRevision: script.unsupportedLifecycle.contains(runtime.key)
                            ? nil : info.hostLifecycleRevision,
                        recordTransferRevision: info.recordTransferRevision,
                        maintenanceRevision: script.unsupportedMaintenance.contains(runtime.key)
                            ? nil : info.maintenanceRevision,
                        surfaceLifecycleRevision: script.surfaceRevisionOverrides[runtime.key].map { $0 == -1 ? nil : $0 }
                            ?? info.surfaceLifecycleRevision)
                }
                return info
            },
            prepareRetirement: { runtime, expected in
                if script.unreachable.contains(runtime.key) {
                    throw TerminalHostError.notRunning
                }
                let receipt = try await self.host(runtime.key, overrides: script.hostOverrides)
                    .prepareRetirement(expected: expected)
                probe.recordEvent("receipt")
                return receipt
            },
            endForMaintenance: { runtime, request in
                await probe.recordEnd(runtime.key, request)
                if script.unreachable.contains(runtime.key) {
                    throw TerminalHostError.notRunning
                }
                let host = try self.host(runtime.key, overrides: script.hostOverrides)
                let terminalID = request.identity.terminal.terminalID
                if let ticket = script.conversationTickets[terminalID] {
                    let invocation = UUID()
                    let admitted = try await self.directory.admitMaintenance(request,
                        executor: request.identity.terminal.host, invocationID: invocation)
                    if case .observe(let status) = admitted { return status }
                    let attempt = try #require(try await self.directory.attemptState(
                        recordID: request.identity.recordID, terminalID: terminalID))
                    let identity = HostConversationStopIdentity(recordID: request.identity.recordID,
                        allocationID: attempt.operationID, operationID: request.identity.effectID,
                        terminal: request.identity.terminal, ticket: ticket, purpose: .maintenance)
                    let stop = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: true,
                        ownedWorkQuiesced: true, callbacksFenced: true)
                    try await self.directory.recordConversationStop(stop,
                        cleanupConfirmed: script.conversationCleanupConfirmed)
                    return try await self.directory.recordMaintenanceOwnedEvidence(request.identity,
                        invocationID: invocation, evidence: .conversation(HostMaintenanceConversationEvidence(stop: stop,
                            cleanup: script.conversationCleanupConfirmed ? .confirmed : .unconfirmed, issues: [])))
                }
                if script.endPTYWithoutCleanup {
                    try await host.local.terminateForQuit([terminalID])
                    for _ in 0..<100 {
                        if try await self.directory.terminalEndState(
                            request.identity.terminal) == .ended { break }
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
                if script.partialTermination.contains(runtime.key),
                   await probe.endCount(for: runtime.key) > 1 {
                    throw TerminalHostError.launchFailed(
                        HostLifecycleIssue.cleanupIncomplete.rawValue)
                }
                let status = try await host.endForMaintenance(request)
                if let gate = script.endGate { try await gate.arriveAndWait() }
                return status
            },
            maintenanceStatus: { runtime, identity in
                await probe.recordStatusAttempt(runtime.key, identity)
                if script.gatedStatus.contains(runtime.key),
                   let gate = script.statusGate {
                    try await gate.arriveAndWait()
                }
                if script.connectionEventOrder {
                    // The fake status boundary is only reached after recovery.
                    // Record the gate-cleared fact from a successful durable
                    // read, then the actual read operation.
                    if let snapshot = try? await self.directory.snapshot(),
                       snapshot.maintenanceID == nil {
                        probe.recordEventOnce("revocation-committed")
                    }
                    probe.recordEvent("maintenance-status")
                }
                if let failure = script.observationFailures[runtime.key] {
                    switch failure {
                    case .typed(let issue): throw issue
                    case .wrapped(let issue):
                        throw TerminalHostError.launchFailed(issue.rawValue)
                    case .notRunning: throw TerminalHostError.notRunning
                    case .genericStartFailure:
                        throw TerminalHostError.launchFailed(
                            "The background Host did not start")
                    case .unclassified: throw failure
                    }
                }
                if script.unreachable.contains(runtime.key) {
                    throw TerminalHostError.notRunning
                }
                let status = try await self.host(runtime.key, overrides: script.hostOverrides)
                    .maintenanceStatus(identity)
                guard script.mismatchedObservationIdentity.contains(runtime.key) else {
                    return status
                }
                return HostMaintenanceEffectStatus(
                    identity: HostMaintenanceEffectIdentity(
                        reviewID: status.identity.reviewID,
                        effectID: status.identity.effectID,
                        recordID: status.identity.recordID,
                        terminal: HostedTerminalReference(
                            host: status.identity.terminal.host,
                            terminalID: TerminalSessionID())),
                    admission: status.admission, pty: status.pty,
                    cleanup: status.cleanup, issues: status.issues,
                    evidenceRevision: status.evidenceRevision)
            },
            published: { runtime in
                if let replacement = await probe.publicationReplacement(for: runtime.key) {
                    return replacement
                }
                guard let value = self.verified(runtime.key),
                      FileManager.default.fileExists(atPath: value.published.bundleURL.path) else {
                    return nil
                }
                return value
            },
            retireRuntime: { runtime, receipt in
                await probe.recordRetirementCall()
                return await self.deployment(script, probe: probe)
                    .retire(runtime, receipt: receipt, directory: self.directory)
            },
            reconcileRetirement: { runtime, receipt in
                await self.deployment(script, probe: probe)
                    .reconcileRetirement(runtime, receipt: receipt, directory: self.directory)
            },
            acquireRestorationGuard: { runtime in
                try HostServiceOwnership.acquireExistingForRetirement(
                    endpoints: HostServiceEndpoints(
                        primary: try self.paths(for: runtime.key), companions: []))
            })
    }

    /// The real deployment actor with only external service/signature/proof
    /// boundaries scripted. The service paths are disposable original locks
    /// under this fixture's runtime root, never a personal Host namespace.
    func deployment(_ script: MaintenanceScript,
                    probe: MaintenanceProbe) -> HostRuntimeDeployment {
        HostRuntimeDeployment(
            baseDirectory: baseDirectory,
            signatureVerifier: fixtureSignatureVerifier(script, probe: probe),
            publisherProvider: { "TEAMID1234" },
            serviceRunner: fixtureServiceRunner(script, probe: probe),
            servicePaths: fixtureServicePaths(probe: probe),
            withUnmappedResources: fixtureProof(script, probe: probe))
    }

    /// Same real deployment actor with its production default unmapping policy
    /// (false without invoking the deletion action). Used to pin the supported
    /// conservative production deferral rather than a test fake.
    func deploymentWithProductionProof(_ script: MaintenanceScript,
                                       probe: MaintenanceProbe) -> HostRuntimeDeployment {
        HostRuntimeDeployment(
            baseDirectory: baseDirectory,
            signatureVerifier: fixtureSignatureVerifier(script, probe: probe),
            publisherProvider: { "TEAMID1234" },
            serviceRunner: fixtureServiceRunner(script, probe: probe),
            servicePaths: fixtureServicePaths(probe: probe))
    }

    private func fixtureSignatureVerifier(
        _ script: MaintenanceScript, probe: MaintenanceProbe
    ) -> HostRuntimeDeployment.SignatureVerifier {
        let identity = HostExecutableCodeIdentity(
            architecture: .arm64, codeDirectoryHash: String(repeating: "a", count: 40))
        return { _, expectation in
            let count = await probe.recordSignatureVerification()
            if let target = script.gatedSignatureVerification,
               count == target, let gate = script.signatureGate {
                try await gate.arriveAndWait()
            }
            return HostSupportBundleTrust(
                main: HostCodeSignatureTrust(
                    kind: expectation.kind,
                    identifier: expectation.identifier ?? "",
                    teamIdentifier: expectation.teamIdentifier),
                hostExecutable: HostCodeSignatureTrust(
                    kind: expectation.kind, identifier: "muxhaven-host",
                    teamIdentifier: expectation.teamIdentifier),
                hookExecutable: HostCodeSignatureTrust(
                    kind: expectation.kind, identifier: "muxhaven-hook",
                    teamIdentifier: expectation.teamIdentifier),
                hostExecutableIdentity: identity)
        }
    }

    private func fixtureServiceRunner(
        _ script: MaintenanceScript, probe: MaintenanceProbe
    ) -> HostRuntimeDeployment.ServiceRunner {
        { executable, action, _, _ in
            let key = try Self.key(fromExecutable: executable)
            await probe.recordService(action, key)
            if action == .unregister { probe.recordEvent("unregister") }
            probe.recordEvent(
                "\(action.rawValue)-original-lock-"
                    + MaintenanceOwnershipProbe.observe(try self.paths(for: key)).rawValue)
            if action == .status && script.serviceReplacesPublicationBeforeStatusReply,
               let bundle = self.verified(key)?.published.bundleURL {
                Self.replaceBundleWithCopy(at: bundle)
            }
            let registration: HostServiceRegistration
            switch action {
            case .status: registration = script.serviceStatus
            case .unregister: registration = script.unregisterResult
            case .register: registration = .enabled
            }
            return HostServiceProcessResult(
                status: 0, standardOutput: registration.rawValue + "\n",
                standardError: "")
        }
    }

    private func fixtureServicePaths(probe: MaintenanceProbe)
        -> HostRuntimeDeployment.ServicePaths {
        { runtime in
            probe.recordEvent("retirement-guard")
            return HostServiceEndpoints(
                primary: try self.paths(for: runtime.key), companions: [])
        }
    }

    private func fixtureProof(_ script: MaintenanceScript,
                              probe: MaintenanceProbe)
        -> HostRuntimeDeployment.WithUnmappedResources {
        { verified, action in
            let key = verified.published.key
            probe.recordEvent("proof")
            let mapping = probe.mapping
            mapping.observe(key, script.proofValid ? script.mapping : .unknown)
            guard mapping.acquireExclusion(for: key) else { return false }
            defer { mapping.releaseExclusion(for: key) }
            probe.recordEvent(
                "proof-original-lock-"
                    + MaintenanceOwnershipProbe.observe(try self.paths(for: key)).rawValue)
            if script.proofExpiresBeforeDelete {
                mapping.observe(key, .mapped)
                return false
            }
            if script.proofReplacesPublicationBeforeRemoval {
                Self.replaceBundleWithCopy(at: verified.published.bundleURL)
            }
            let existed = FileManager.default.fileExists(
                atPath: verified.published.bundleURL.path)
            try await action()
            if existed && !FileManager.default.fileExists(
                atPath: verified.published.bundleURL.path) {
                await probe.recordRemoval(key)
                probe.recordEvent("remove")
            }
            return true
        }
    }

    private static func key(fromExecutable executable: URL) throws -> HostBuildKey {
        let parts = executable.pathComponents
        guard let index = parts.lastIndex(of: "Runtimes"), index + 1 < parts.count else {
            throw MaintenanceFixtureError.fixture
        }
        return try HostBuildKey(rawValue: parts[index + 1])
    }

    private static func replaceBundleWithCopy(at url: URL) {
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent(".replacement-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.copyItem(at: url, to: backup)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: backup, to: url)
        } catch {
            // The subsequent deletion leaf observes whatever tree remains and
            // refuses deletion instead of treating the mutation as success.
        }
    }

    func controller(_ script: MaintenanceScript = MaintenanceScript(),
                    probe: MaintenanceProbe,
                    distributionOrder: HostDistributionOrder? = nil,
                    bundledIdentityAvailable: Bool = true,
                    targetFailure: HostRuntimeDeploymentError? = nil) -> HostLifecycleController {
        let adoption = LegacyHostAdoption(
            directory: directory,
            registrationEvidence: { .notRegistered })
        return HostLifecycleController(
            directory: directory, adoption: adoption,
            legacyPaths: legacyPaths, legacyCatalogue: legacyCatalogue,
            baseDirectory: baseDirectory,
            authenticatedBundledKey: bundledIdentityAvailable ? targetKey : nil,
            targetProvider: {
                if let targetFailure {
                    probe.recordEvent("bundled-stage")
                    throw targetFailure
                }
                return targetVerified.published
            },
            legacyEnsure: {
                await probe.recordSelectedStart()
            },
            managedEnsure: { runtime, url in
                await probe.recordSelectedStart()
                await probe.recordManaged(runtime.key, url)
                if script.managedEnsureFails {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
                }
                // A freshly managed startup publishes its exact executing
                // generation through the same owning boundary used in production.
                if runtime.key == targetKey {
                    try await targetPolicy.publishExecutingGeneration()
                }
            },
            retirement: dependencies(script, probe: probe),
            distributionOrder: distributionOrder)
    }

    /// Registers a controller caller before its body can enter. The task waits
    /// on a lock-guarded start marker while the fixture arms the optional
    /// one-shot cancellation and records the bounded done/join entry. Shutdown
    /// joins every registered caller before owner flights, quiescence, child
    /// teardown or path deletion.
    func call<T: Sendable>(
        cancellation: MaintenanceCallerCancellation? = nil,
        _ body: @escaping @Sendable () async throws -> T
    ) -> Task<T, any Error> {
        let start = MaintenanceCallerStart()
        let done = MaintenanceCallerFlag()
        let task = Task { () throws -> T in
            defer { done.fire() }
            while !start.isOpened {
                try await Task.sleep(for: .milliseconds(1))
            }
            return try await body()
        }
        cancellation?.arm { task.cancel() }
        callers.register(done: done, join: { _ = try? await task.value })
        start.open()
        return task
    }

    /// Test-only preparation through the real directory review API. Task 4
    /// replaces the controller's withdrawn preparation with this strong data.
    func maintenanceReview(target: HostBuildKey? = nil) async throws
        -> HostUpdateReview {
        let key = target ?? targetKey
        guard let verified = verified(key),
              let runtime = [formerRuntime, sourceRuntime, targetRuntime]
                .first(where: { $0.key == key }) else {
            throw MaintenanceFixtureError.fixture
        }
        let reference = HostReference(
            hostID: runtime.hostID,
            generation: try generation(for: key))
        // The review fence only accepts an affirmatively persisted owner
        // generation; the fixture uses the same owning API as the Host startup
        // path rather than a default fake approval.
        try await directory.publishExecutingGeneration(reference, build: key)
        return try await directory.reviewMaintenance(
            target: key,
            targetHost: reference,
            publication: try Self.publicationIdentity(verified))
    }

    private func generation(for key: HostBuildKey) throws -> UUID {
        switch key {
        case formerKey: return formerGeneration
        case sourceKey: return sourceGeneration
        case targetKey: return targetGeneration
        default: throw MaintenanceFixtureError.fixture
        }
    }

    private static func publicationIdentity(
        _ verified: HostVerifiedPublishedRuntime
    ) throws -> HostMaintenancePublicationIdentity {
        let entries = try verified.identity.entries.map { entry in
            guard entry.device >= 0, entry.size >= 0 else {
                throw MaintenanceFixtureError.fixture
            }
            return try HostMaintenancePublicationIdentity.Entry(
                path: entry.path,
                device: UInt64(entry.device),
                inode: UInt64(entry.inode),
                linkCount: UInt64(entry.linkCount),
                mode: UInt32(entry.mode),
                size: Int64(entry.size),
                modifiedSeconds: entry.modifiedSeconds,
                modifiedNanoseconds: entry.modifiedNanoseconds)
        }
        return try HostMaintenancePublicationIdentity(
            build: verified.published.key,
            namespace: verified.published.namespace,
            bundleRelativePath: verified.published.bundleRelativePath,
            entries: entries)
    }

    func request(_ review: HostUpdateReview, terminalID: TerminalSessionID,
                 driverID: UUID) throws -> HostMaintenanceEndRequest {
        guard let attempt = review.attempts.first(where: {
            $0.route.current.terminalID == terminalID
        }), let effectID = attempt.effectID else {
            throw MaintenanceFixtureError.fixture
        }
        return HostMaintenanceEndRequest(
            identity: HostMaintenanceEffectIdentity(
                reviewID: review.id, effectID: effectID,
                recordID: attempt.route.recordID,
                terminal: attempt.route.current),
            driverID: driverID)
    }

    /// True only when the active durable review has at least one effect and
    /// every effect has affirmative PTY and cleanup evidence. The final
    /// activation preflight is the only controller phase that satisfies this.
    private func effectsAreComplete() async -> Bool {
        guard let maintenance = try? await directory.maintenance(),
              !maintenance.statuses.isEmpty else {
            return false
        }
        return maintenance.statuses.allSatisfy {
            $0.admission == .admitted && $0.pty == .ended && $0.cleanup == .confirmed
        }
    }

    func alteredPublication(_ key: HostBuildKey) throws
        -> HostVerifiedPublishedRuntime {
        guard let value = verified(key), let first = value.identity.entries.first else {
            throw MaintenanceFixtureError.fixture
        }
        var entries = value.identity.entries
        entries[0] = HostRuntimeTreeIdentity.Entry(
            path: first.path, device: first.device, inode: first.inode,
            mode: first.mode, size: first.size + 1,
            modifiedSeconds: first.modifiedSeconds,
            modifiedNanoseconds: first.modifiedNanoseconds,
            linkCount: first.linkCount)
        return HostVerifiedPublishedRuntime(
            published: value.published,
            identity: HostRuntimeTreeIdentity(entries: entries))
    }

    /// Controlled fixture-only SQL for a durable operation state that the
    /// production owner never publishes. It never creates authority or history.
    func executeDirectorySQL(_ sql: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(directoryRoot.appendingPathComponent("directory.sqlite").path,
                              &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK else {
            throw MaintenanceFixtureError.fixture
        }
        defer { sqlite3_close(database) }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
            if let message { sqlite3_free(message) }
            throw MaintenanceFixtureError.fixture
        }
    }

    /// Read only the persisted aggregate column for one review. A canonical
    /// projection can synthesize evidence from effect rows, so a connection
    /// regression must prove the hook actually wrote this stored value.
    func storedUpdateResult(for reviewID: UUID) throws -> HostUpdateResult? {
        var database: OpaquePointer?
        guard sqlite3_open_v2(directoryRoot.appendingPathComponent("directory.sqlite").path,
                              &database,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw MaintenanceFixtureError.fixture
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT result FROM update_reviews WHERE id = ?", -1,
            &statement, nil) == SQLITE_OK, let statement else {
            throw MaintenanceFixtureError.fixture
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, reviewID.uuidString, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }
        guard sqlite3_column_type(statement, 0) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(statement, 0) else {
            return nil
        }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        return try JSONDecoder().decode(HostUpdateResult.self, from: data)
    }

    func shutdown() async {
        // Caller join is bounded at 10s and happens before owner flights,
        // observation quiescence, child teardown or path deletion. An
        // inconclusive join retains the actual fixture, callers, owners and
        // paths instead of taking a delete-shaped shutdown.
        guard await callers.joinAll(timeout: .seconds(10)) else {
            retainForUnresolvedOwnership()
            Issue.record("Maintenance fixture controller caller join was inconclusive; retained \(root.path)")
            return
        }
        for host in [formerHost, sourceHost, targetHost] {
            await host.joinMaintenanceFlightsForTesting()
        }
        for host in [formerHost, sourceHost, targetHost] {
            await host.quiesceObservationWritersForTesting()
        }
        var unresolved: [TerminalSessionID] = []
        for host in [formerHost, sourceHost, targetHost] {
            unresolved += await host.local.terminateAndJoinOwnedChildrenForTesting()
        }
        guard unresolved.isEmpty else {
            retainForUnresolvedOwnership()
            let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
            Issue.record("Maintenance fixture child join was inconclusive; retained \(root.path) unresolved: \(ids)")
            return
        }
        await formerHost.shutdown()
        await sourceHost.shutdown()
        await targetHost.shutdown()
        Self.failedRetention.release(root)
        try? FileManager.default.removeItem(at: root)
    }

    /// Failure-only retention of the actual fixture, optional replacement
    /// construction owners and the root path. A caller that cannot conclude a
    /// join must not turn a path string into cleanup evidence.
    func retainForUnresolvedOwnership(_ construction: MaintenanceConstruction? = nil) {
        if let construction {
            Self.failedConstruction.retain(construction, root: root)
        }
        Self.failedRetention.retain(self)
    }

    private static func key() throws -> HostBuildKey {
        let value = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return try HostBuildKey(rawValue: value + value)
    }

    private static func store(directoryRoot: URL, key: HostBuildKey, layout: SessionStore.ManagedLayout) throws -> SessionStore {
        let keyed = directoryRoot.appendingPathComponent(key.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: keyed, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try setMode(keyed, 0o700)
        return try SessionStore(directory: keyed.appendingPathComponent("Catalogue",
                                                                        isDirectory: true),
                                managed: true, namespace: HostDeploymentNamespace.production,
                                layout: layout)
    }

    private static func runtime(key: HostBuildKey, hostID: UUID) -> HostRuntimeRecord {
        HostRuntimeRecord(key: key, hostID: hostID,
                          namespace: HostDeploymentNamespace.production,
                          bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
                          phase: .ready)
    }

    private static func makeBundle(base: URL, namespace: String, key: HostBuildKey) throws
        -> HostVerifiedPublishedRuntime {
        let relative = "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app"
        let app = base.appendingPathComponent(relative, isDirectory: true)
        let directories = [
            base.appendingPathComponent("Runtimes", isDirectory: true),
            base.appendingPathComponent("Runtimes/\(key.rawValue)", isDirectory: true),
            app,
            app.appendingPathComponent("Contents", isDirectory: true),
            app.appendingPathComponent("Contents/MacOS", isDirectory: true),
            app.appendingPathComponent("Contents/Helpers", isDirectory: true),
            app.appendingPathComponent("Contents/Resources", isDirectory: true),
            app.appendingPathComponent("Contents/Library", isDirectory: true),
            app.appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true),
        ]
        for directory in directories {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory,
                                                        withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            try setMode(directory, 0o700)
        }

        let label = "\(namespace).host.\(key.rawValue)"
        let identifier = "\(namespace).hostruntime.\(key.rawValue)"
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "CFBundleExecutable": "muxhaven-host",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "MuxHavenDeploymentNamespace": namespace,
        ]
        try write(PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0),
                  to: app.appendingPathComponent("Contents/Info.plist"), mode: 0o600)
        try write(JSONEncoder().encode(HostBuildIdentity(key: key, inputsSchema: 1)),
                  to: app.appendingPathComponent("Contents/Resources/host-build.json"), mode: 0o600)
        try write(Data("synthetic Host executable; never run".utf8),
                  to: app.appendingPathComponent("Contents/MacOS/muxhaven-host"), mode: 0o700)
        try write(Data("synthetic hook; never run".utf8),
                  to: app.appendingPathComponent("Contents/Helpers/muxhaven-hook"), mode: 0o700)
        let agent: [String: Any] = [
            "Label": label,
            "BundleProgram": "Contents/MacOS/muxhaven-host",
            "ProgramArguments": ["muxhaven-host", "--namespace", namespace],
            "RunAtLoad": true,
        ]
        try write(PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0),
                  to: app.appendingPathComponent("Contents/Library/LaunchAgents/\(label).plist"),
                  mode: 0o600)

        let published = HostPublishedRuntime(
            key: key, namespace: namespace,
            bundleRelativePath: relative, bundleURL: app)
        return HostVerifiedPublishedRuntime(
            published: published,
            identity: try HostRuntimeTreeIdentity.capture(app))
    }

    private static func write(_ data: Data, to url: URL, mode: Int) throws {
        try data.write(to: url)
        try setMode(url, mode)
    }

    private static func setMode(_ url: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode],
                                              ofItemAtPath: url.path)
    }
}

#endif
