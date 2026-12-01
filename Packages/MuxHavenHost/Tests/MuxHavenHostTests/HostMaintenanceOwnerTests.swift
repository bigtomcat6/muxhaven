#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private enum MaintenanceOwnerFixtureError: Error {
    case missingValue(String)
    case unexpectedDecision
    case timedOut
    case inconclusiveOwnedChildJoin
    case inconclusiveOwnedCallJoin
}

private struct MaintenanceOwnerFixtureInconclusiveCleanup: Error, CustomStringConvertible {
    let original: any Error
    let paths: [String]
    let unresolved: [TerminalSessionID]

    var description: String {
        let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
        return "Owned child join was inconclusive after a failed create; retained paths: "
            + paths.joined(separator: ", ") + " unresolved: " + ids
            + "; original: \(original)"
    }
}

private func maintenanceOwnerIssue(_ error: any Error) -> HostLifecycleIssue? {
    if let issue = error as? HostLifecycleIssue { return issue }
    guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
    return HostLifecycleIssue(rawValue: raw)
}

private func ownerThrowsIssue(_ issue: HostLifecycleIssue,
                              _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch {
        return maintenanceOwnerIssue(error) == issue
    }
}

private func ownerPublication(_ runtime: HostRuntimeRecord)
    throws -> HostMaintenancePublicationIdentity {
    try HostMaintenancePublicationIdentity(
        build: runtime.key, namespace: runtime.namespace,
        bundleRelativePath: runtime.bundleRelativePath,
        entries: [
            try .init(path: "", device: 1, inode: 2, linkCount: 1,
                      mode: 0o40700, size: 0, modifiedSeconds: 1,
                      modifiedNanoseconds: 0),
        ])
}

private final class OwnerSignalFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.lock(); fired = true; lock.unlock()
    }

    func reset() {
        lock.lock(); fired = false; lock.unlock()
    }

    var isFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }
}

/// Fixture-owned barrier. It records that the production path reached the seam
/// and can always be released from both the success and the error cleanup path.
/// Waiting is independent of task cancellation so a cancelled caller can still
/// be held at a deterministic fixture boundary until its owner work completes.
private final class OwnerGate: @unchecked Sendable {
    let reached = OwnerSignalFlag()
    private let lock = NSLock()
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isReleased: Bool {
        lock.lock(); defer { lock.unlock() }
        return released
    }

    func wait() async {
        reached.fire()
        await withCheckedContinuation { continuation in
            addWaiter(continuation)
        }
    }

    private func addWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if released {
            lock.unlock()
            continuation.resume()
            return
        }
        waiters.append(continuation)
        lock.unlock()
    }

    func release() {
        lock.lock()
        let alreadyReleased = released
        released = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        guard !alreadyReleased else { return }
        for continuation in pending { continuation.resume() }
    }
}

/// Counts submissions at the external termination boundary. The counts are
/// intentionally not inferred from caller entry, task creation or catalogue rows.
private final class OwnerTerminationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var cleanups = 0
    private var ptys = 0

    func ownedCleanupSubmitted() {
        lock.lock(); cleanups += 1; lock.unlock()
    }

    func ptySubmitted() {
        lock.lock(); ptys += 1; lock.unlock()
    }

    var cleanupSubmissions: Int {
        lock.lock(); defer { lock.unlock() }
        return cleanups
    }

    var ptyEndSubmissions: Int {
        lock.lock(); defer { lock.unlock() }
        return ptys
    }
}

/// Exact durable end/provenance/cleanup facts for one admitted effect. A fixture
/// cleanup must not change any field: terminating a controlled child is not the
/// owner observing the admitted attempt's end.
private struct OwnerCanonicalEndSnapshot: Equatable {
    let status: HostMaintenanceEffectStatus
    let record: RetainedSession
    let observedEnd: Bool
    let cleanup: SessionStore.AttemptCleanupState?
}

/// One real managed owner over private temporary directory/catalogue roots. No
/// service, personal Host or foreign process is started or inspected. The
/// fixture belongs to one Swift Testing task; concurrent caller tasks receive
/// only Sendable Host/request values, and retained state is lock-owned.
private final class MaintenanceOwnerFixture: @unchecked Sendable {
    /// A failure-only retention that keeps the real Local/Host owners and every
    /// affected path alive when creation cleanup is inconclusive. The lock owns
    /// the arrays; retained values are never mutated.
    private final class PartialOwner: @unchecked Sendable {
        let local: LocalTerminalHost?
        let host: PersistentTerminalHost?
        let directoryRoot: HostDirectoryFixture
        let runtimeRoot: URL
        let base: URL

        init(local: LocalTerminalHost?, host: PersistentTerminalHost?,
             directoryRoot: HostDirectoryFixture, runtimeRoot: URL, base: URL) {
            self.local = local
            self.host = host
            self.directoryRoot = directoryRoot
            self.runtimeRoot = runtimeRoot
            self.base = base
        }
    }

    private final class Retention: @unchecked Sendable {
        private let lock = NSLock()
        private var fixtures: [MaintenanceOwnerFixture] = []
        private var partialOwners: [PartialOwner] = []

        func retain(_ fixture: MaintenanceOwnerFixture) {
            lock.lock(); fixtures.append(fixture); lock.unlock()
        }

        func retain(_ partial: PartialOwner) {
            lock.lock(); partialOwners.append(partial); lock.unlock()
        }

        func release(_ fixture: MaintenanceOwnerFixture) {
            lock.lock()
            fixtures.removeAll { $0 === fixture }
            lock.unlock()
        }
    }
    private static let failedRetention = Retention()

    let base: URL
    let runtimeRoot: URL
    let directoryRoot: HostDirectoryFixture
    let directory: HostDirectoryStore
    let sourceBuild: HostBuildKey
    let targetBuild: HostBuildKey
    let namespace = HostDeploymentNamespace.production
    let sourceRuntime: HostRuntimeRecord
    let targetRuntime: HostRuntimeRecord
    let store: SessionStore
    let generation: UUID
    let targetGeneration: UUID
    let policy: ManagedHostPolicy
    let local: LocalTerminalHost
    let host: PersistentTerminalHost

    private var gates: [OwnerGate] = []
    private var services: [OpenCodeServiceFixture] = []
    private var additionalOwners: [(local: LocalTerminalHost, host: PersistentTerminalHost)] = []
    private var ownedCalls: [(done: OwnerSignalFlag, join: @Sendable () async -> Void)] = []
    private var originalStopped = false
    private var finished = false
    private var retainPaths = false
    /// Bounded fixture-child join. A retention regression shortens this so the
    /// actual inconclusive join is observed without waiting the production
    /// twelve-second bound.
    var childJoinTimeout: Duration = .seconds(12)
    /// Test-only schedule point after controlled children are joined and before
    /// the owner/Local teardown. It lets one regression place a publication at a
    /// deterministic boundary; production paths never install it.
    var childrenJoinedForTesting: (@Sendable () async -> Void)?

    var sourceReference: HostReference {
        HostReference(hostID: sourceRuntime.hostID, generation: generation)
    }

    var targetReference: HostReference {
        HostReference(hostID: targetRuntime.hostID, generation: targetGeneration)
    }

    private init(base: URL, runtimeRoot: URL, directoryRoot: HostDirectoryFixture,
                 directory: HostDirectoryStore, sourceBuild: HostBuildKey,
                 targetBuild: HostBuildKey, sourceRuntime: HostRuntimeRecord,
                 targetRuntime: HostRuntimeRecord, store: SessionStore, generation: UUID,
                 targetGeneration: UUID, policy: ManagedHostPolicy,
                 local: LocalTerminalHost, host: PersistentTerminalHost) {
        self.base = base
        self.runtimeRoot = runtimeRoot
        self.directoryRoot = directoryRoot
        self.directory = directory
        self.sourceBuild = sourceBuild
        self.targetBuild = targetBuild
        self.sourceRuntime = sourceRuntime
        self.targetRuntime = targetRuntime
        self.store = store
        self.generation = generation
        self.targetGeneration = targetGeneration
        self.policy = policy
        self.local = local
        self.host = host
    }

    static func make(publishGenerations: Bool = true) async throws
        -> MaintenanceOwnerFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-owner-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let runtimeRoot = URL(fileURLWithPath: "/private/tmp/mh-owner-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let directoryRoot = try HostDirectoryFixture(namespace: HostDeploymentNamespace.production)
        var startedLocal: LocalTerminalHost?
        var startedHost: PersistentTerminalHost?
        do {
            let sourceBuild = try directoryRoot.key()
            let targetBuild = try directoryRoot.key()
            let catalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: sourceBuild, base: base)
            let store = try SessionStore(directory: catalogue, managed: true,
                                         namespace: HostDeploymentNamespace.production)
            let sourceRuntime = directoryRoot.runtime(key: sourceBuild, hostID: store.hostID)
            let targetRuntime = directoryRoot.runtime(key: targetBuild, hostID: UUID())
            let directory = try directoryRoot.store()
            try await directory.register(sourceRuntime)
            try await directory.register(targetRuntime)
            try await directory.activate(sourceBuild, order: directoryRoot.order(),
                                          expectedRevision: 0, explicit: true)
            let generation = UUID()
            let targetGeneration = UUID()
            let policy = ManagedHostPolicy(
                directory: directory, build: sourceBuild,
                reference: HostReference(hostID: store.hostID, generation: generation),
                catalogueBase: base)
            if publishGenerations {
                try await policy.publishExecutingGeneration()
                try await directory.publishExecutingGeneration(
                    HostReference(hostID: targetRuntime.hostID, generation: targetGeneration),
                    build: targetBuild)
            }
            let local = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: runtimeRoot))
            startedLocal = local
            let host = try PersistentTerminalHost(
                local: local, store: store, generation: generation,
                policy: policy, recoveryValidator: { _, _ in })
            startedHost = host
            return MaintenanceOwnerFixture(
                base: base, runtimeRoot: runtimeRoot, directoryRoot: directoryRoot,
                directory: directory, sourceBuild: sourceBuild, targetBuild: targetBuild,
                sourceRuntime: sourceRuntime, targetRuntime: targetRuntime, store: store,
                generation: generation, targetGeneration: targetGeneration,
                policy: policy, local: local, host: host)
        } catch {
            var unresolved: [TerminalSessionID] = []
            if let startedHost {
                unresolved = await startedLocal?.terminateAndJoinOwnedChildrenForTesting() ?? []
                if unresolved.isEmpty { await startedHost.shutdown() }
            } else if let startedLocal {
                unresolved = await startedLocal.terminateAndJoinOwnedChildrenForTesting()
                if unresolved.isEmpty { await startedLocal.shutdown() }
            }
            guard unresolved.isEmpty else {
                // The real owners and every affected path are retained before the
                // construction error leaves this scope. A boolean or path string
                // would not keep Local (and its runtime) alive.
                Self.failedRetention.retain(PartialOwner(
                    local: startedLocal, host: startedHost,
                    directoryRoot: directoryRoot, runtimeRoot: runtimeRoot, base: base))
                let paths = [base.path, runtimeRoot.path, directoryRoot.root.path]
                    .joined(separator: ", ")
                let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
                Issue.record("Construction cleanup was inconclusive; retained \(paths) unresolved: \(ids)")
                throw error
            }
            directoryRoot.remove()
            try? FileManager.default.removeItem(at: runtimeRoot)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    func createTerminal(_ spec: TerminalLaunchSpec? = nil) async throws -> TerminalSession {
        let value = spec ?? TerminalLaunchSpec(
            executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
            title: "owner fixture", harness: .shell)
        do {
            return try await host.create(value, operationID: UUID())
        } catch {
            let unresolved = await local.terminateAndJoinOwnedChildrenForTesting(
                timeout: childJoinTimeout)
            if !unresolved.isEmpty {
                retainPaths = true
                // Retain the actual fixture before throwing. Its Local/Host
                // owners keep the runtime and catalogue paths alive; a flag or
                // path list alone would disappear with this instance.
                Self.failedRetention.retain(self)
                let paths = [base.path, runtimeRoot.path, directoryRoot.root.path]
                throw MaintenanceOwnerFixtureInconclusiveCleanup(
                    original: error, paths: paths, unresolved: unresolved)
            }
            throw error
        }
    }

    /// Registers a fixture-owned caller before it can enter an owner request.
    /// Teardown joins every registered caller before owner flights, children,
    /// Local shutdown or path deletion.
    func call<T: Sendable>(
        _ body: @escaping @Sendable () async throws -> T
    ) -> Task<T, any Error> {
        let ready = OwnerGate()
        let done = OwnerSignalFlag()
        let task = Task { () throws -> T in
            await ready.wait()
            defer { done.fire() }
            return try await body()
        }
        ownedCalls.append((done: done, join: { _ = try? await task.value }))
        ready.release()
        return task
    }

    func reviewAndClaim() async throws -> (review: HostUpdateReview, driverID: UUID) {
        let review = try await directory.reviewMaintenance(
            target: targetBuild, targetHost: targetReference,
            publication: try ownerPublication(targetRuntime))
        let driverID = UUID()
        guard case .driver(let granted) = try await directory.claimMaintenance(
            review, driverID: driverID), granted == driverID else {
            throw MaintenanceOwnerFixtureError.unexpectedDecision
        }
        return (review, driverID)
    }

    func request(_ review: HostUpdateReview, terminal: TerminalSession,
                 driverID: UUID) throws -> HostMaintenanceEndRequest {
        guard let attempt = review.attempts.first(where: {
            $0.route.current.terminalID == terminal.id
        }), let effectID = attempt.effectID else {
            throw MaintenanceOwnerFixtureError.missingValue("reviewed effect")
        }
        return HostMaintenanceEndRequest(
            identity: HostMaintenanceEffectIdentity(
                reviewID: review.id, effectID: effectID,
                recordID: attempt.route.recordID, terminal: attempt.route.current),
            driverID: driverID)
    }

    func status(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        try await directory.maintenanceStatus(request.identity)
    }

    func install(_ probe: OwnerTerminationProbe) async {
        await local.setTerminationSubmissionProbeForTesting(
            ownedCleanup: { probe.ownedCleanupSubmitted() },
            pty: { _ in probe.ptySubmitted() })
    }

    func holdTerminationSpec(name: String) throws -> TerminalLaunchSpec {
        let executable = base.appendingPathComponent("hold-owner-\(name).sh")
        try Data("#!/bin/sh\ntrap '' HUP TERM\nwhile :; do /bin/sleep 1; done\n".utf8)
            .write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: executable.path)
        return TerminalLaunchSpec(executable: executable.path, arguments: [],
                                  workingDirectory: "/tmp", title: "holding", harness: .shell)
    }

    /// Seed an owned OpenCode lease whose cleanup failure is independent of the
    /// PTY end. It reuses the existing test service boundary and never starts a
    /// personal provider or reads user configuration.
    func installUnconfirmedServiceCleanup(_ service: OpenCodeServiceFixture,
                                          terminal: TerminalSessionID) async throws {
        guard let registry = await local.openCodeServicesForTesting() else {
            throw MaintenanceOwnerFixtureError.missingValue("service registry")
        }
        let snapshot = try service.snapshot()
        let hostGeneration = await registry.hostGeneration
        func acquire(_ terminal: TerminalSessionID) -> OpenCodeServiceAcquire {
            OpenCodeServiceAcquire(
                hostGeneration: hostGeneration,
                launch: .init(terminalID: terminal, bridgeID: UUID()),
                authorization: UUID(), executablePath: snapshot.runtime.executable.path,
                reportedVersion: snapshot.runtime.version ?? "2.2.0",
                workingDirectory: snapshot.workingDirectory,
                environment: snapshot.serverEnvironment)
        }
        let ending = try await registry.reserve(
            requestID: UUID(), acquire: acquire(terminal), snapshot: snapshot, at: .now)
        let survivor = try await registry.reserve(
            requestID: UUID(), acquire: acquire(TerminalSessionID()),
            snapshot: snapshot, at: .now)
        _ = try await registry.bind(ending, process: .init(pid: 123, startedSeconds: 1,
                                                           startedMicroseconds: 1))
        _ = try await registry.bind(survivor, process: .init(pid: 124, startedSeconds: 1,
                                                             startedMicroseconds: 1))
        var report = OpenCodeBridgeSnapshot(
            bridgeID: ending.launch.bridgeID, sequence: 1, selectionGeneration: 1,
            selectedSessionID: "first", rootSessionID: "first", activity: .working,
            complete: true, sessions: [.init(id: "first")], activeSessionIDs: ["first"],
            sdk: "v2", revision: 3)
        report.providerVersion = "2.2.0"
        report.nativeTabs = .init(
            layoutGeneration: 1, enabled: true, route: .session(.init("first")),
            tabs: [.init(sessionID: .init("first"), title: "fixture", active: true,
                         busy: true, attention: false)],
            canCreate: true, canReopen: false, complete: true)
        report.tabAttention = .init(
            scopeGeneration: 1, rootSessionIDs: ["first"],
            sessions: [.init(id: "first")], requests: [], complete: true)
        await registry.observe(ticket: ending, report: report, at: .now)
    }

    func record(_ terminal: TerminalSessionID) throws -> RetainedSession {
        guard let record = try store.record(terminalID: terminal) else {
            throw MaintenanceOwnerFixtureError.missingValue("record")
        }
        return record
    }

    /// Every test seam is registered here so an early assertion failure can
    /// still release the production wait before joining its owned tasks.
    func gate() -> OwnerGate {
        let gate = OwnerGate()
        gates.append(gate)
        return gate
    }

    func releaseGates() {
        for gate in gates { gate.release() }
        gates.removeAll()
    }

    func makeService(mode: String = "ready") throws -> OpenCodeServiceFixture {
        let service = try OpenCodeServiceFixture.make(mode: mode)
        services.append(service)
        return service
    }

    /// A real owned service lease/process at the existing controlled fixture
    /// boundary. It stays unbound so cleanup exercises the actual lease removal
    /// and drain/stop path rather than a prepared interrupt.
    func installOwnedServiceLease(_ service: OpenCodeServiceFixture,
                                  terminal: TerminalSessionID,
                                  on owner: LocalTerminalHost? = nil) async throws {
        guard let registry = await (owner ?? local).openCodeServicesForTesting() else {
            throw MaintenanceOwnerFixtureError.missingValue("service registry")
        }
        let snapshot = try service.snapshot()
        let hostGeneration = await registry.hostGeneration
        let acquire = OpenCodeServiceAcquire(
            hostGeneration: hostGeneration,
            launch: .init(terminalID: terminal, bridgeID: UUID()),
            authorization: UUID(), executablePath: snapshot.runtime.executable.path,
            reportedVersion: snapshot.runtime.version ?? "2.2.0",
            workingDirectory: snapshot.workingDirectory,
            environment: snapshot.serverEnvironment)
        let ticket = try await registry.reserve(
            requestID: UUID(), acquire: acquire, snapshot: snapshot, at: .now)
        _ = try await registry.awaitReady(ticket)
    }

    func track(local: LocalTerminalHost, host: PersistentTerminalHost) {
        additionalOwners.append((local: local, host: host))
    }

    /// Joins every issued fixture caller. A caller that has not yet entered the
    /// owner request is still registered, so a duplicate/cancel cannot race
    /// path deletion. The wait is bounded; an unresolved caller keeps the real
    /// owners and resources alive and is reported instead of silently dropped.
    private func joinOwnedCalls() async -> Bool {
        let calls = ownedCalls
        guard !calls.isEmpty else { return true }
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline,
              !calls.allSatisfy({ $0.done.isFired }) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard calls.allSatisfy({ $0.done.isFired }) else { return false }
        ownedCalls.removeAll()
        for call in calls { await call.join() }
        return true
    }

    private func retainForInconclusiveCallJoin() {
        retainPaths = true
        Self.failedRetention.retain(self)
        let paths = [base.path, runtimeRoot.path, directoryRoot.root.path]
            .joined(separator: ", ")
        Issue.record("Owned caller join was inconclusive; retained fixture paths: \(paths)")
    }

    private func stopOwner(local: LocalTerminalHost,
                           host: PersistentTerminalHost) async -> [TerminalSessionID] {
        await host.setMaintenancePreAdmissionBarrierForTesting(nil)
        await host.setMaintenancePostAdmissionBarrierForTesting(nil)
        await host.setManagedTerminateIntentBarrierForTesting(nil)
        await host.joinMaintenanceFlightsForTesting()
        // No Persistent publication or already-scheduled process-end callback
        // may observe the fixture-only child termination. Local's real reap
        // observation remains the only proof used by the join poll below.
        await host.quiesceObservationWritersForTesting()
        let unresolved = await local.terminateAndJoinOwnedChildrenForTesting(
            timeout: childJoinTimeout)
        // A fixture join can only continue to owner shutdown when every
        // controlled child was joined. An inconclusive join retains the owner
        // and never follows a delete-shaped shutdown.
        if unresolved.isEmpty {
            if let hook = childrenJoinedForTesting { await hook() }
            await host.shutdown()
        }
        return unresolved
    }

    private func recordJoinFailure(_ unresolved: [TerminalSessionID]) {
        guard !unresolved.isEmpty else { return }
        retainPaths = true
        Self.failedRetention.retain(self)
        let retained = [base.path, runtimeRoot.path, directoryRoot.root.path]
            .joined(separator: ", ")
        let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
        let message = "Owned child join was inconclusive; retained fixture paths: \(retained) unresolved: \(ids)"
        Issue.record(Comment(rawValue: message))
    }

    /// Joins every owner invocation and controlled child of the original owner
    /// before a reopened owner is allowed to read the same catalogue.
    func stopOriginalOwnerForReopen() async throws {
        guard !originalStopped else { return }
        releaseGates()
        guard await joinOwnedCalls() else {
            retainForInconclusiveCallJoin()
            throw MaintenanceOwnerFixtureError.inconclusiveOwnedCallJoin
        }
        let unresolved = await stopOwner(local: local, host: host)
        originalStopped = true
        guard unresolved.isEmpty else {
            recordJoinFailure(unresolved)
            throw MaintenanceOwnerFixtureError.inconclusiveOwnedChildJoin
        }
    }

    /// Explicit cleanup for a retention regression after it has proved the
    /// actual fixtures stayed alive and its controlled child has really exited.
    func cleanupRetainedFixtureForTesting() async {
        guard retainPaths, !finished else { return }
        retainPaths = false
        await shutdown()
        // Keep the fixture retained if teardown could not actually resolve the
        // child join and remove its paths.
        if !FileManager.default.fileExists(atPath: base.path) {
            Self.failedRetention.release(self)
        }
    }

    func canonicalEndSnapshot(_ request: HostMaintenanceEndRequest,
                              terminal: TerminalSession) async throws
        -> OwnerCanonicalEndSnapshot {
        guard let record = try store.record(terminalID: terminal.id) else {
            throw MaintenanceOwnerFixtureError.missingValue("retained record")
        }
        let host = HostReference(hostID: sourceRuntime.hostID, generation: record.generation)
        let status = try await directory.maintenanceStatus(request.identity)
        let observed = try store.hasObservedProcessEnd(
            recordID: record.id, terminalID: terminal.id, host: host)
        let cleanup = try store.attemptCleanup(
            recordID: record.id, terminalID: terminal.id, host: host)
        return OwnerCanonicalEndSnapshot(status: status, record: record,
                                         observedEnd: observed, cleanup: cleanup)
    }

    func shutdown() async {
        guard !finished else { return }
        finished = true
        releaseGates()
        await directory.setMaintenanceFaultForTesting(nil)
        guard await joinOwnedCalls() else {
            retainForInconclusiveCallJoin()
            return
        }
        var unresolved: [TerminalSessionID] = []
        if !originalStopped {
            unresolved += await stopOwner(local: local, host: host)
            originalStopped = true
        }
        for owner in additionalOwners {
            unresolved += await stopOwner(local: owner.local, host: owner.host)
        }
        additionalOwners.removeAll()
        recordJoinFailure(unresolved)
        guard !retainPaths else { return }
        // `host.shutdown` above awaited Local's registry shutdown/drain and the
        // owned service process join. Only now may the service fixture root go.
        for service in services { try? await service.close() }
        services.removeAll()
        directoryRoot.remove()
        try? FileManager.default.removeItem(at: runtimeRoot)
        try? FileManager.default.removeItem(at: base)
    }
}

private func waitForOwnerFlag(_ flag: OwnerSignalFlag,
                              timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if flag.isFired { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return flag.isFired
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostMaintenanceOwnerTests {
    @Test func endedOperationIsNotMaintenanceCleanupSuccess() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let invocation = UUID()
            guard case .execute(let inserted) = try await fixture.directory.admitMaintenance(
                request, executor: fixture.sourceReference, invocationID: invocation),
                  inserted == invocation else {
                Issue.record("The exact owner invocation was not admitted")
                await fixture.shutdown()
                return
            }
            // The operation ends generically. That end is not owned-cleanup proof.
            let operationID = try #require(
                try fixture.store.operationID(terminalID: terminal.id))
            try await fixture.directory.recordAllocationOutcome(
                id: operationID, outcome: .ended)
            _ = try await fixture.directory.recordMaintenanceEvidence(
                request.identity, invocationID: invocation,
                evidence: .init(pty: .ended, cleanup: .unconfirmed, issues: []))
            let status = try await fixture.directory.maintenanceStatus(request.identity)
            #expect(status.pty == .ended && status.cleanup != .confirmed)
            #expect(status.admission == .admitted)

            // Actual evidence aggregation rejects a successful ended claim even
            // though the generic catalogue operation is `.ended`.
            #expect(await ownerThrowsIssue(.cleanupIncomplete) {
                try await fixture.directory.recordUpdateResult(HostUpdateResult(
                    reviewID: review.id, target: review.target,
                    ended: [request.identity.terminal], retired: [],
                    targetActivated: false, unresolved: []))
            })
            #expect(await ownerThrowsIssue(.cleanupIncomplete) {
                try await fixture.directory.activateMaintenanceTarget(
                    review.id, driverID: driverID)
            })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func recoveryBeforeOwnerAdmissionEndsNothing() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            let gate = fixture.gate()
            await fixture.host.setMaintenancePreAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let ended = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))
            _ = try await fixture.directory.revokeMaintenance(review.id)
            gate.release()
            let status = try await ended.value
            #expect(status.admission == .revokedBeforeAdmission)
            #expect(probe.cleanupSubmissions == 0)
            #expect(probe.ptyEndSubmissions == 0)
            #expect(await fixture.host.sessions().first {
                $0.id == terminal.id
            }?.process.isLive == true)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func recoveryAfterAdmissionDoesNotCancelExecution() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            let gate = fixture.gate()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let ended = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))
            _ = try await fixture.directory.revokeMaintenance(review.id)
            gate.release()
            let status = try await ended.value
            #expect(status.admission == .admitted)
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            #expect(probe.cleanupSubmissions == 1)
            #expect(probe.ptyEndSubmissions == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func transportCancellationDoesNotCancelAdmittedExecution() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            let gate = fixture.gate()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let ended = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))
            ended.cancel()
            gate.release()
            let status = try await ended.value
            #expect(status.admission == .admitted)
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            #expect(probe.cleanupSubmissions == 1)
            #expect(probe.ptyEndSubmissions == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func duplicateOwnerRequestsJoinOneInvocation() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            let gate = fixture.gate()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let first = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))
            let secondCompleted = OwnerSignalFlag()
            let second = fixture.call {
                let status = try await owner.endForMaintenance(request)
                secondCompleted.fire()
                return status
            }
            let joinDeadline = ContinuousClock.now + .seconds(1)
            while ContinuousClock.now < joinDeadline {
                // The second caller must observe the already-installed effect
                // flight rather than installing another executor.
                await Task.yield()
                if await owner.maintenanceFlightCountForTesting() != 1 {
                    Issue.record("A duplicate request installed a second effect flight")
                    break
                }
                if secondCompleted.isFired { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(secondCompleted.isFired == false)
            gate.release()
            let firstStatus = try await first.value
            let secondStatus = try await second.value
            #expect(firstStatus == secondStatus)
            #expect(firstStatus.admission == .admitted)
            #expect(firstStatus.pty == .ended)
            #expect(firstStatus.cleanup == .confirmed)
            #expect(probe.cleanupSubmissions == 1)
            #expect(probe.ptyEndSubmissions == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ambiguousAdmissionCommitNeverStartsOrReplays() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            await fixture.directory.setMaintenanceFaultForTesting { point in
                if point == .admissionAfterCommit { throw MaintenanceOwnerFault.admission }
            }
            let first = try await fixture.host.endForMaintenance(request)
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            #expect(first.admission == .admitted)
            #expect(first.pty == .unconfirmed)
            #expect(first.cleanup == .unconfirmed)
            #expect(probe.cleanupSubmissions == 0)
            #expect(probe.ptyEndSubmissions == 0)

            let retry = try await fixture.host.endForMaintenance(request)
            #expect(retry.admission == .admitted)
            #expect(probe.cleanupSubmissions == 0)
            #expect(probe.ptyEndSubmissions == 0)
            #expect(await fixture.host.sessions().first {
                $0.id == terminal.id
            }?.process.isLive == true)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func reopenedOwnerCannotReplayAdmission() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let invocation = UUID()
            guard case .execute = try await fixture.directory.admitMaintenance(
                request, executor: fixture.sourceReference, invocationID: invocation) else {
                Issue.record("The first owner did not receive the durable admission")
                await fixture.shutdown()
                return
            }
            let originalProbe = OwnerTerminationProbe()
            await fixture.install(originalProbe)
            #expect(originalProbe.cleanupSubmissions == 0)
            #expect(originalProbe.ptyEndSubmissions == 0)
            // The original owner process is gone. Its exact owner flights and
            // controlled children are joined before a reopened owner reads the
            // same catalogue. A reopened owner with the same durable admission
            // can only observe it.
            try await fixture.stopOriginalOwnerForReopen()
            let reopenedLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: fixture.runtimeRoot))
            let reopened = try PersistentTerminalHost(
                local: reopenedLocal, store: fixture.store, generation: fixture.generation,
                policy: fixture.policy, recoveryValidator: { _, _ in })
            fixture.track(local: reopenedLocal, host: reopened)
            // The replacement Local is the resource owner actually being probed.
            // The original owner's drained lease is not evidence for this
            // registry: install a controlled owned lease in the reopened Local
            // before the observe/status calls.
            let reopenedService = try fixture.makeService()
            try await fixture.installOwnedServiceLease(
                reopenedService, terminal: terminal.id, on: reopenedLocal)
            let reopenedRegistry = try #require(
                await reopenedLocal.openCodeServicesForTesting())
            #expect(await reopenedRegistry.hasLeaseForTesting(terminalID: terminal.id))
            let reopenedProbe = OwnerTerminationProbe()
            await reopenedLocal.setTerminationSubmissionProbeForTesting(
                ownedCleanup: { reopenedProbe.ownedCleanupSubmitted() },
                pty: { _ in reopenedProbe.ptySubmitted() })
            let status = try await reopened.endForMaintenance(request)
            #expect(status.admission == .admitted)
            #expect(status.pty == .unconfirmed)
            #expect(status.cleanup == .unconfirmed)
            #expect(try await reopened.maintenanceStatus(request.identity) == status)
            #expect(reopenedProbe.cleanupSubmissions == 0)
            #expect(reopenedProbe.ptyEndSubmissions == 0)
            #expect(await reopenedRegistry.hasLeaseForTesting(terminalID: terminal.id),
                    "The replacement owner's controlled resource must survive observe/status")
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func newGenerationCannotExecuteOriginalEffect() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            guard case .execute = try await fixture.directory.admitMaintenance(
                request, executor: fixture.sourceReference, invocationID: UUID()) else {
                Issue.record("The original owner was not admitted")
                await fixture.shutdown()
                return
            }
            let originalProbe = OwnerTerminationProbe()
            await fixture.install(originalProbe)
            #expect(originalProbe.cleanupSubmissions == 0)
            #expect(originalProbe.ptyEndSubmissions == 0)
            try await fixture.stopOriginalOwnerForReopen()
            let nextGeneration = UUID()
            let nextPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.store.hostID,
                                         generation: nextGeneration),
                catalogueBase: fixture.base)
            let nextLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: fixture.runtimeRoot))
            let nextHost = try PersistentTerminalHost(
                local: nextLocal, store: fixture.store,
                generation: nextGeneration, policy: nextPolicy,
                recoveryValidator: { _, _ in })
            fixture.track(local: nextLocal, host: nextHost)
            // Model a correctly published next executing generation. The
            // original effect still belongs to the earlier terminal generation,
            // so the refusal is owner/effect identity, not a missing fixture
            // publication. A controlled owned lease exists in this exact Local
            // before the refusal and must survive it.
            try await fixture.directory.publishExecutingGeneration(
                HostReference(hostID: fixture.store.hostID, generation: nextGeneration),
                build: fixture.sourceBuild)
            let nextService = try fixture.makeService()
            try await fixture.installOwnedServiceLease(
                nextService, terminal: terminal.id, on: nextLocal)
            let nextRegistry = try #require(
                await nextLocal.openCodeServicesForTesting())
            #expect(await nextRegistry.hasLeaseForTesting(terminalID: terminal.id))
            let probe = OwnerTerminationProbe()
            await nextLocal.setTerminationSubmissionProbeForTesting(
                ownedCleanup: { probe.ownedCleanupSubmitted() },
                pty: { _ in probe.ptySubmitted() })
            #expect(await ownerThrowsIssue(.wrongOwner) {
                _ = try await nextHost.endForMaintenance(request)
            })
            let status = try await nextHost.maintenanceStatus(request.identity)
            #expect(status.admission == .admitted)
            #expect(status.pty == .unconfirmed)
            #expect(probe.cleanupSubmissions == 0)
            #expect(probe.ptyEndSubmissions == 0)
            #expect(await nextRegistry.hasLeaseForTesting(terminalID: terminal.id),
                    "The next owner's controlled resource must survive the refusal")
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ordinaryEndDoesNotRequireMaintenanceDriver() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let maintained = try await fixture.createTerminal()
            let ordinary = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: maintained, driverID: driverID)
            let gate = fixture.gate()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let ended = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))

            // Ordinary End of an unrelated attempt is independent of the
            // maintenance driver and does not consume its authorization.
            try await fixture.host.terminate(ordinary.id)
            #expect(await fixture.host.sessions().first {
                $0.id == ordinary.id
            }?.process.isLive == false)
            let ordinaryRecord = try fixture.record(ordinary.id)
            #expect(try fixture.store.attemptCleanup(
                recordID: ordinaryRecord.id, terminalID: ordinary.id,
                host: HostReference(hostID: fixture.sourceRuntime.hostID,
                                    generation: ordinaryRecord.generation)) == .confirmed)
            #expect(try await fixture.directory.maintenanceStatus(
                request.identity).admission == .admitted)

            gate.release()
            let status = try await ended.value
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ordinaryEndOfMaintainedAttemptIsRefusedAlongsideOwnerExecution() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            let gate = fixture.gate()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let ended = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))
            #expect(await ownerThrowsIssue(.cleanupIncomplete) {
                try await fixture.host.terminate(terminal.id)
            })
            #expect(probe.cleanupSubmissions == 0)
            #expect(probe.ptyEndSubmissions == 0)
            gate.release()
            let status = try await ended.value
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            #expect(probe.cleanupSubmissions == 1)
            #expect(probe.ptyEndSubmissions == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func mutationDuringAdmissionAwaitCannotReplaceAttempt() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let before = try fixture.record(terminal.id).terminal.metadata
            let gate = fixture.gate()
            await fixture.host.setMaintenancePreAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let ended = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))
            #expect(await ownerThrowsIssue(.cleanupIncomplete) {
                try await fixture.host.mutateMetadata(
                    terminal.id, mutation: .rename("replacement"))
            })
            let afterMutation = try fixture.record(terminal.id).terminal.metadata
            #expect(afterMutation == before)
            gate.release()
            let status = try await ended.value
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            #expect(try fixture.record(terminal.id).terminal.metadata == before)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unknownAdmittedAttemptKeepsCapacity() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let capacityBefore = try await fixture.directory.capacityCount()
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            await fixture.directory.setMaintenanceFaultForTesting { point in
                if point == .admissionAfterCommit { throw MaintenanceOwnerFault.admission }
            }
            let admitted = try await fixture.host.endForMaintenance(request)
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            #expect(admitted.admission == .admitted)
            #expect(probe.cleanupSubmissions == 0)
            #expect(probe.ptyEndSubmissions == 0)

            // Recovery releases the gate but cannot release an unknown admitted
            // execution's existing charge.
            _ = try await fixture.directory.revokeMaintenance(review.id)
            let capacityAfterRecovery = try await fixture.directory.capacityCount()
            #expect(capacityAfterRecovery == capacityBefore)
            let status = try await fixture.directory.maintenanceStatus(request.identity)
            #expect(status.admission == .admitted)
            #expect(status.pty == .unconfirmed)
            #expect(status.cleanup == .unconfirmed)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A maintenance admission can commit before any catalogue destructive
    /// intent exists. If the owner then disappears, startup reconciliation
    /// turns the still-running projection into ordinary `.interrupted` history.
    /// Releasing the gate must not let recovery reserve a successor for that
    /// exact attempt while the original PTY outcome is unconfirmed.
    @Test func retainedAdmissionBlocksRecoveryAfterStartupInterruption() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let invocation = UUID()
            guard case .execute(let owner) = try await fixture.directory.admitMaintenance(
                request, executor: fixture.sourceReference, invocationID: invocation),
                  owner == invocation else {
                Issue.record("The exact owner invocation was not admitted")
                await fixture.shutdown()
                return
            }
            let routeBefore = try #require(try await fixture.directory.route(
                request.identity.recordID))
            let capacityBefore = try await fixture.directory.capacityCount()
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)

            // No destructive catalogue intent ever committed; reconciliation
            // classifies the running attempt as ordinary interruption.
            try fixture.store.reconcile(generation: UUID())
            let interrupted = try #require(try fixture.store.record(id: request.identity.recordID))
            #expect(interrupted.terminal.process == .interrupted)
            #expect(interrupted.terminal.retentionReason == .interrupted)
            #expect(try fixture.store.processEndRecord(
                recordID: request.identity.recordID,
                terminalID: request.identity.terminal.terminalID,
                host: request.identity.terminal.host) == nil)
            _ = try await fixture.directory.revokeMaintenance(review.id)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)

            let recoveryReview = HostRecoveryReview(
                id: UUID(), route: routeBefore,
                context: HostRecreateContext(
                    recordID: request.identity.recordID,
                    metadata: SessionMetadata(customName: terminal.title, pinned: false),
                    restoration: .shell(directory: terminal.workingDirectory),
                    sourceRevision: try fixture.store.upgradeContextRevision(
                        recordID: request.identity.recordID)),
                observedOwner: routeBefore.current.host, reason: .interrupted)

            #expect(await ownerThrowsIssue(.cleanupIncomplete) {
                try await fixture.directory.reserveRecovery(recoveryReview)
            })
            // The original attempt, its admission and its charge are untouched.
            #expect(try await fixture.directory.route(request.identity.recordID) == routeBefore)
            #expect(try await fixture.directory.capacityCount() == capacityBefore)
            #expect(try await fixture.directory.maintenanceStatus(request.identity)
                == HostMaintenanceEffectStatus(
                    identity: request.identity, admission: .admitted,
                    pty: .unconfirmed, cleanup: .unconfirmed, issues: [],
                    evidenceRevision: 0))
            #expect(try await fixture.directory.recoveryReview(recoveryReview.id) == nil)
            #expect(try await fixture.directory.lifecycleStatus(recoveryReview.id) == nil)
            // No recovery reservation, target pin or replay reached the owner.
            #expect(probe.cleanupSubmissions == 0)
            #expect(probe.ptyEndSubmissions == 0)
            #expect(try fixture.store.hasObservedProcessEnd(
                recordID: request.identity.recordID,
                terminalID: request.identity.terminal.terminalID,
                host: request.identity.terminal.host) == false)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func maintenanceDoesNotRevokeTask8SourceEnd() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let maintained = try await fixture.createTerminal()
            let task8 = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: maintained.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: maintained,
                                              driverID: driverID)
            let gate = fixture.gate()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.host
            let ended = fixture.call { try await owner.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(gate.reached))
            // Release the maintenance gate first. The already-admitted original
            // execution remains authorized; an unrelated Task 8 source-end
            // admission is a separate authority domain.
            _ = try await fixture.directory.revokeMaintenance(review.id)
            let task8RecordID = try #require(task8.recordID)
            let context = try await fixture.host.reviewForUpgrade(
                recordID: task8RecordID, restoration: .shell(directory: "/tmp"))
            let task8Route = try #require(
                try await fixture.directory.route(task8RecordID))
            let plan = HostUpgradePlan(
                id: UUID(), route: task8Route,
                target: fixture.targetBuild, context: context)
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .prepared)
            let sourceAdmission = try await fixture.directory.admitSourceEnd(plan)
            #expect(try await fixture.directory.sourceEndAdmission(plan.id) != nil)

            gate.release()
            let status = try await ended.value
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            #expect(try await fixture.directory.sourceEndAdmission(plan.id) == sourceAdmission)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try await fixture.directory.maintenance() == nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func maintenanceCleanupFailureKeepsPTYEndSeparateFromConfirmedCleanup()
        async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        let service = try fixture.makeService(mode: "slow-interrupt-failure")
        do {
            let terminal = try await fixture.createTerminal(
                try fixture.holdTerminationSpec(name: "failed"))
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            try await fixture.installUnconfirmedServiceCleanup(service, terminal: terminal.id)
            let status = try await fixture.host.endForMaintenance(request)
            #expect(status.admission == .admitted)
            #expect(status.pty == .ended && status.cleanup != .confirmed)
            #expect(try fixture.store.attemptCleanup(
                recordID: try fixture.record(terminal.id).id, terminalID: terminal.id,
                host: HostReference(hostID: fixture.sourceRuntime.hostID,
                                    generation: fixture.record(terminal.id).generation))
                == .unconfirmed)
            let repeated = try await fixture.host.endForMaintenance(request)
            #expect(repeated == status)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func executingGenerationPublishedBeforeMaintenanceService() async throws {
        let fixture = try await MaintenanceOwnerFixture.make(publishGenerations: false)
        do {
            // A target with no executing-generation publication is unknown, never
            // a weaker approval. Review and claim fail before any maintenance
            // service can be constructed or serve requests.
            #expect(await ownerThrowsIssue(.unavailable) {
                _ = try await fixture.directory.reviewMaintenance(
                    target: fixture.targetBuild, targetHost: fixture.targetReference,
                    publication: try ownerPublication(fixture.targetRuntime))
            })
            // The managed startup path publishes the exact executing generation
            // under its existing ownership lock before the owner/RPC is served.
            try await fixture.policy.publishExecutingGeneration()
            try await fixture.directory.publishExecutingGeneration(
                fixture.targetReference, build: fixture.targetBuild)
            #expect(try await fixture.directory.executingGeneration(
                build: fixture.sourceBuild) == fixture.sourceReference)
            #expect(try await fixture.directory.executingGeneration(
                build: fixture.targetBuild) == fixture.targetReference)
            let terminal = try await fixture.createTerminal()
            let (review, _) = try await fixture.reviewAndClaim()
            #expect(review.authority.targetHost == fixture.targetReference)
            #expect(review.attempts.contains { $0.route.current.terminalID == terminal.id })

            // Source-call-site order: the managed service must register, publish
            // the exact executing generation while the original ownership is
            // held, and only then construct/serve the Host RPC owner. This does
            // not start the service.
            var repository = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { repository.deleteLastPathComponent() }
            let source = try String(contentsOf: repository.appendingPathComponent(
                "Apps/MuxHavenHostService/MuxHavenHostService.swift"), encoding: .utf8)
            let registration = try #require(source.range(
                of: "try await directoryStore.register(HostRuntimeRecord("))
            let publication = try #require(source.range(
                of: "try await created.publishExecutingGeneration()"))
            // Match the construction statement, not its argument labels. The
            // service may wrap Local construction or call the Host initializer
            // directly; both must happen after publication and before serving.
            let constructed = try #require(
                ["let host = try makeHost(",
                 "let host = try PersistentTerminalHost("]
                    .compactMap { source.range(of: $0) }
                    .min { $0.lowerBound < $1.lowerBound })
            let served = try #require(source.range(
                of: "let server = HostRPCServer(host: host"))
            #expect(registration.lowerBound < publication.lowerBound)
            #expect(publication.lowerBound < constructed.lowerBound)
            #expect(constructed.lowerBound < served.lowerBound)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func fixtureShutdownWaitsForOwnedChildCompletionBeforeDeletingPaths() async throws {
        let controlRoot = URL(fileURLWithPath: "/private/tmp/mh-owner-join-"
            + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(
            at: controlRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let marker = controlRoot.appendingPathComponent("completed")
        let ready = controlRoot.appendingPathComponent("ready")
        let script = """
        use Time::HiRes qw(sleep);
        $SIG{HUP} = 'IGNORE';
        $SIG{TERM} = sub {
            sleep(0.6);
            open(my $m, '>', $ARGV[0]) or exit 1;
            print $m "completed\\n";
            close($m);
            exit 0;
        };
        $SIG{ALRM} = sub { exit 1 };
        alarm 12;
        open(my $s, '>', $ARGV[1]) or exit 1;
        print $s "ready\\n";
        close($s);
        while (1) { sleep(0.1); }
        """
        var fixture: MaintenanceOwnerFixture?
        do {
            let made = try await MaintenanceOwnerFixture.make()
            fixture = made
            _ = try await made.createTerminal(TerminalLaunchSpec(
                executable: "/usr/bin/perl", arguments: ["-e", script] + [marker.path, ready.path],
                workingDirectory: "/tmp", title: "delayed fixture child", harness: .shell))
            let readyDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: ready.path),
                  ContinuousClock.now < readyDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(FileManager.default.fileExists(atPath: ready.path),
                    "The controlled child never reached its readiness marker")
            await made.shutdown()
            fixture = nil
            #expect(FileManager.default.fileExists(atPath: marker.path),
                    "Fixture teardown must join the controlled child before deleting its paths")
        } catch {
            // Construction, create, readiness or cancellation failures all use
            // the same teardown; an assertion failure does not skip it either.
            if let fixture { await fixture.shutdown() }
            try? FileManager.default.removeItem(at: controlRoot)
            throw error
        }
        // Whether the teardown contract held or the pre-fix fixture returned
        // early, bound this controlled child's lifetime and remove only its own
        // control directory.
        let deadline = ContinuousClock.now + .seconds(12)
        while !FileManager.default.fileExists(atPath: marker.path),
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? FileManager.default.removeItem(at: controlRoot)
    }

    @Test func emptyOwnedCleanupCallIsNotActualCleanupSubmission() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            let status = try await fixture.host.endForMaintenance(request)
            #expect(status.admission == .admitted)
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            #expect(probe.ptyEndSubmissions == 1)
            #expect(probe.cleanupSubmissions == 0,
                    "An empty endTerminals call is not an owned cleanup submission")
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ordinaryQuitFirstCannotCrossInstalledMaintenancePermit() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        let intentGate = fixture.gate()
        let admissionGate = fixture.gate()
        var quit: Task<Void, any Error>?
        var ended: Task<HostMaintenanceEffectStatus, any Error>?
        do {
            let maintained = try await fixture.createTerminal()
            let unrelated = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: maintained.id)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: maintained, driverID: driverID)
            let probe = OwnerTerminationProbe()
            await fixture.install(probe)
            let host = fixture.host
            await fixture.host.setManagedTerminateIntentBarrierForTesting {
                await intentGate.wait()
            }
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await admissionGate.wait()
            }

            quit = fixture.call {
                try await host.terminateForQuit([maintained.id, unrelated.id])
            }
            #expect(await waitForOwnerFlag(intentGate.reached))
            ended = fixture.call { try await host.endForMaintenance(request) }
            #expect(await waitForOwnerFlag(admissionGate.reached))

            // Ordinary Quit reached its durable intent first and is suspended.
            // Maintenance now owns the exact admitted attempt. Resuming Quit
            // must revalidate every selected attempt and refuse the whole batch
            // before markEnding, cleanup intent or the PTY submission.
            intentGate.release()
            let quitTask = try #require(quit)
            #expect(await ownerThrowsIssue(.cleanupIncomplete) {
                try await quitTask.value
            })
            #expect(probe.ptyEndSubmissions == 0)
            #expect(probe.cleanupSubmissions == 0)
            let afterQuit = await fixture.host.sessions()
            #expect(afterQuit.first { $0.id == maintained.id }?.process.isLive == true)
            #expect(afterQuit.first { $0.id == unrelated.id }?.process.isLive == true)

            // The admitted original execution still owns its one invocation.
            admissionGate.release()
            let endedTask = try #require(ended)
            let status = try await endedTask.value
            #expect(status.admission == .admitted)
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            #expect(probe.ptyEndSubmissions == 1)
            #expect(probe.cleanupSubmissions == 1)
            let afterMaintenance = await fixture.host.sessions()
            #expect(afterMaintenance.first { $0.id == maintained.id }?.process.isLive == false)
            #expect(afterMaintenance.first { $0.id == unrelated.id }?.process.isLive == true)

            // An ordinary Quit batch that does not select the maintained
            // attempt remains independent and still works.
            try await fixture.host.terminateForQuit([unrelated.id])
            let afterOrdinaryQuit = await fixture.host.sessions()
            #expect(afterOrdinaryQuit.first { $0.id == unrelated.id }?.process.isLive == false)
            quit = nil
            ended = nil
        } catch {
            intentGate.release()
            admissionGate.release()
            if let quit { _ = try? await quit.value }
            if let ended { _ = try? await ended.value }
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// One cancellation phase of `cancelledCallersCannotOutliveFixtureCleanup`.
    /// `cancelBeforeShutdownStart` exercises the setup-phase cleanup where the
    /// registered post-admission gate is still held; otherwise the started
    /// shutdown task is already joining the held callers when cancellation
    /// arrives.
    private func exerciseCancelledCallerCleanup(
        cancelBeforeShutdownStart: Bool
    ) async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        let admissionGate = fixture.gate()
        let beforeFlight = OwnerGate()
        let postFlight = OwnerGate()
        let readyToCancel = OwnerSignalFlag()
        let cancellationCleanupRan = OwnerSignalFlag()
        let firstSawPaths = OwnerSignalFlag()
        let duplicateSawPaths = OwnerSignalFlag()
        let earlySawPaths = OwnerSignalFlag()
        let duplicateCompleted = OwnerSignalFlag()
        let teardownDone = OwnerSignalFlag()

        // The scenario runs in a child task so this regression exercises an
        // actual cancellation of a surrounding test task. The child is a plain
        // task-group member, never a fixture-owned caller: the fixture's caller
        // join must not wait on its own teardown driver.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                let owner = fixture.host
                let base = fixture.base
                var duplicate: Task<HostMaintenanceEffectStatus, any Error>?
                var early: Task<HostMaintenanceEffectStatus, any Error>?
                var shutdown: Task<Void, Never>?
                func releaseEveryGate() {
                    admissionGate.release()
                    beforeFlight.release()
                    postFlight.release()
                }
                do {
                    let terminal = try await fixture.createTerminal()
                    let (review, driverID) = try await fixture.reviewAndClaim()
                    let request = try fixture.request(review, terminal: terminal,
                                                      driverID: driverID)
                    await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                        await admissionGate.wait()
                    }
                    _ = fixture.call {
                        let status = try await owner.endForMaintenance(request)
                        if FileManager.default.fileExists(atPath: base.path) {
                            firstSawPaths.fire()
                        }
                        return status
                    }
                    #expect(await waitForOwnerFlag(admissionGate.reached))

                    let duplicateStarted = OwnerSignalFlag()
                    duplicate = fixture.call {
                        duplicateStarted.fire()
                        let status = try await owner.endForMaintenance(request)
                        await postFlight.wait()
                        if FileManager.default.fileExists(atPath: base.path) {
                            duplicateSawPaths.fire()
                        }
                        duplicateCompleted.fire()
                        return status
                    }
                    #expect(await waitForOwnerFlag(duplicateStarted))
                    try await Task.sleep(for: .milliseconds(50))
                    duplicate?.cancel()
                    try await Task.sleep(for: .milliseconds(50))
                    // Cancelling the duplicate waiter does not complete the
                    // admitted invocation or the caller itself.
                    #expect(duplicateCompleted.isFired == false)

                    let earlyWaiting = OwnerSignalFlag()
                    early = fixture.call {
                        earlyWaiting.fire()
                        await beforeFlight.wait()
                        let status = try await owner.endForMaintenance(request)
                        if FileManager.default.fileExists(atPath: base.path) {
                            earlySawPaths.fire()
                        }
                        return status
                    }
                    #expect(await waitForOwnerFlag(earlyWaiting))
                    early?.cancel()
                    #expect(await fixture.host.maintenanceFlightCountForTesting() == 1)

                    if cancelBeforeShutdownStart {
                        readyToCancel.fire()
                    } else {
                        shutdown = Task {
                            await fixture.shutdown()
                            teardownDone.fire()
                        }
                        readyToCancel.fire()
                    }
                    // A cancellation-aware suspension while the held callers
                    // and (in the second phase) teardown are live. The outer
                    // test cancels this task here; cleanup must release every
                    // gate before the bounded caller join, then join any
                    // already-started shutdown task.
                    try await Task.sleep(for: .seconds(30))

                    // Not cancelled: prove teardown remained held, then run the
                    // successful path.
                    #expect(teardownDone.isFired == false)
                    #expect(FileManager.default.fileExists(atPath: base.path))
                    beforeFlight.release()
                    postFlight.release()
                    if let shutdown {
                        await shutdown.value
                    } else {
                        await fixture.shutdown()
                        teardownDone.fire()
                    }
                } catch {
                    // Exception-safe cleanup for every phase: release every
                    // gate before the bounded caller join, and join the
                    // already-started shutdown task instead of leaving it
                    // detached or starting a second one.
                    releaseEveryGate()
                    if let shutdown {
                        await shutdown.value
                    } else {
                        // Run teardown in an uncancelled task so the fixture's
                        // bounded caller join keeps its normal suspension even
                        // though this scenario task is cancelled.
                        await Task { await fixture.shutdown() }.value
                    }
                    teardownDone.fire()
                    if error is CancellationError {
                        cancellationCleanupRan.fire()
                        return
                    }
                    throw error
                }
            }
            #expect(await waitForOwnerFlag(readyToCancel))
            if !cancelBeforeShutdownStart {
                try await Task.sleep(for: .milliseconds(200))
                // The started teardown remains blocked on the held callers
                // until cancellation cleanup releases them.
                #expect(teardownDone.isFired == false)
                #expect(FileManager.default.fileExists(atPath: fixture.base.path))
            }
            group.cancelAll()
        }

        #expect(cancellationCleanupRan.isFired)
        #expect(teardownDone.isFired)
        #expect(firstSawPaths.isFired)
        #expect(duplicateSawPaths.isFired)
        #expect(earlySawPaths.isFired)
        #expect(duplicateCompleted.isFired)
        #expect(!FileManager.default.fileExists(atPath: fixture.base.path))
    }

    @Test func cancelledCallersCannotOutliveFixtureCleanup() async throws {
        try await exerciseCancelledCallerCleanup(cancelBeforeShutdownStart: true)
        try await exerciseCancelledCallerCleanup(cancelBeforeShutdownStart: false)
    }

    @Test func inconclusiveFailedCreateRetainsActualOwnerResources() async throws {
        let controlRoot = URL(fileURLWithPath: "/private/tmp/mh-owner-retain-"
            + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(
            at: controlRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let ready = controlRoot.appendingPathComponent("ready")
        let release = controlRoot.appendingPathComponent("release")
        let released = controlRoot.appendingPathComponent("released")
        let script = """
        use Time::HiRes qw(sleep);
        $SIG{HUP} = 'IGNORE';
        $SIG{TERM} = 'IGNORE';
        $SIG{ALRM} = sub { exit 1 };
        alarm 30;
        open(my $s, '>', $ARGV[0]) or exit 1;
        print $s "ready\\n";
        close($s);
        while (! -e $ARGV[1]) { sleep(0.05) }
        open(my $d, '>', $ARGV[2]) or exit 1;
        print $d "released\\n";
        close($d);
        exit 0;
        """
        var fixture: MaintenanceOwnerFixture? = try await MaintenanceOwnerFixture.make()
        weak let weakFixture: MaintenanceOwnerFixture? = fixture
        do {
            var active = fixture
            guard active != nil else { throw MaintenanceOwnerFixtureError.missingValue("fixture") }
            _ = try await active!.createTerminal(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", script] + [ready.path, release.path, released.path],
                workingDirectory: "/tmp", title: "retained child", harness: .shell))
            let readyDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: ready.path),
                  ContinuousClock.now < readyDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(FileManager.default.fileExists(atPath: ready.path))
            active!.childJoinTimeout = .milliseconds(200)
            do {
                _ = try await active!.createTerminal(TerminalLaunchSpec(
                    executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
                    title: "invalid create", harness: .shell, columns: 0, rows: 0))
                Issue.record("The invalid create unexpectedly succeeded")
            } catch {
                // The failed create's catch joins the still-stubborn controlled
                // child, observes the bounded timeout, and must retain this
                // actual fixture before rethrowing.
            }
            active!.childJoinTimeout = .seconds(12)
            FileManager.default.createFile(atPath: release.path, contents: Data())
            let releasedDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: released.path),
                  ContinuousClock.now < releasedDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(FileManager.default.fileExists(atPath: released.path))
            let runtimeRoot = active!.runtimeRoot
            let base = active!.base
            active = nil
            fixture = nil
            #expect(weakFixture != nil,
                    "An inconclusive failed create must retain the actual fixture locally")
            if let retained = weakFixture {
                #expect(FileManager.default.fileExists(atPath: runtimeRoot.path),
                        "The retained Local runtime ownership must remain on disk")
                await retained.cleanupRetainedFixtureForTesting()
                #expect(!FileManager.default.fileExists(atPath: base.path))
            } else {
                try? FileManager.default.removeItem(at: base)
            }
        } catch {
            if let fixture { await fixture.shutdown() }
            try? FileManager.default.removeItem(at: controlRoot)
            throw error
        }
        try? FileManager.default.removeItem(at: controlRoot)
    }

    @Test func queuedFinalizationDuringQuiescenceCannotRestartCanonicalConsumer() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        let finalizationGate = fixture.gate()
        let drainGate = fixture.gate()
        let publicationCommitted = OwnerSignalFlag()
        var quiesce: Task<Void, Never>?
        do {
            let target = try await fixture.createTerminal()
            let control = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: target, driverID: driverID)
            guard case .execute = try await fixture.directory.admitMaintenance(
                request, executor: fixture.sourceReference, invocationID: UUID()) else {
                Issue.record("The unresolved attempt was not admitted")
                await fixture.shutdown()
                return
            }
            let before = try await fixture.canonicalEndSnapshot(request, terminal: target)
            #expect(before.observedEnd == false)

            await fixture.host.setManagedFinalizationBarrierForTesting { id in
                if id == control.id { await finalizationGate.wait() }
            }
            try await fixture.local.terminate(control.id)
            #expect(await waitForOwnerFlag(finalizationGate.reached))
            // The target child remains live while the queued finalization
            // callback drains; this is the schedule that used to restart the
            // cancelled observation consumer through publish -> sessions.
            #expect(try fixture.record(target.id).terminal.process.isLive)

            await fixture.host.setProcessEndObservationDrainBarrierForTesting {
                await drainGate.wait()
            }
            let quiescing = Task { await fixture.host.quiesceObservationWritersForTesting() }
            quiesce = quiescing
            #expect(await waitForOwnerFlag(drainGate.reached))
            // Let quiescence enter joinAll first, then resume the queued
            // finalization while the join is actually waiting. Releasing only
            // the finalization gate here would leave the drain gate held and
            // deadlock the quiesce task.
            drainGate.release()
            try await Task.sleep(for: .milliseconds(50))
            finalizationGate.release()
            await quiescing.value
            quiesce = nil
            await fixture.host.setProcessEndObservationDrainBarrierForTesting(nil)
            #expect(try fixture.record(target.id).terminal.process.isLive)
            let afterQuiescence = try await fixture.canonicalEndSnapshot(
                request, terminal: target)
            #expect(afterQuiescence == before,
                    "Queued finalization during quiescence changed canonical end/provenance/cleanup facts")

            // Give a consumer restarted by the drained callback one real Local
            // publication to process before the target child is terminated.
            await fixture.host.setManagedPublicationCompletionBarrierForTesting {
                publicationCommitted.fire()
            }
            await fixture.local.flushSessionPublicationsForTesting()
            _ = await waitForOwnerFlag(publicationCommitted, timeout: .seconds(1))
            #expect(publicationCommitted.isFired == false,
                    "Quiescence must not restart the canonical observation consumer")
            publicationCommitted.reset()

            try await fixture.local.terminate(target.id)
            await fixture.local.flushSessionPublicationsForTesting()
            _ = await waitForOwnerFlag(publicationCommitted, timeout: .seconds(1))
            let after = try await fixture.canonicalEndSnapshot(request, terminal: target)
            #expect(publicationCommitted.isFired == false,
                    "The fixture child termination must not reach a Persistent consumer")
            #expect(after == before,
                    "Fixture-only child termination changed canonical end/provenance/cleanup facts")
        } catch {
            finalizationGate.release()
            drainGate.release()
            await fixture.host.setProcessEndObservationDrainBarrierForTesting(nil)
            await fixture.host.setManagedFinalizationBarrierForTesting(nil)
            await fixture.host.setManagedPublicationCompletionBarrierForTesting(nil)
            if let quiesce { await quiesce.value }
            await fixture.shutdown()
            throw error
        }
        await fixture.host.setManagedFinalizationBarrierForTesting(nil)
        await fixture.host.setManagedPublicationCompletionBarrierForTesting(nil)
        await fixture.shutdown()
    }

    @Test func fixtureChildJoinCannotPublishCanonicalObservedEnd() async throws {
        let fixture = try await MaintenanceOwnerFixture.make()
        let publicationGate = fixture.gate()
        do {
            let terminal = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            guard case .execute = try await fixture.directory.admitMaintenance(
                request, executor: fixture.sourceReference, invocationID: UUID()) else {
                Issue.record("The unresolved attempt was not admitted")
                await fixture.shutdown()
                return
            }
            let before = try await fixture.canonicalEndSnapshot(request, terminal: terminal)
            #expect(before.status.admission == .admitted)
            #expect(before.status.pty == .unconfirmed)
            #expect(before.status.cleanup == .unconfirmed)
            #expect(before.observedEnd == false)
            #expect(before.cleanup == nil)

            let publicationReached = OwnerSignalFlag()
            let publicationCommitted = OwnerSignalFlag()
            let local = fixture.local
            await fixture.host.setManagedPublicationBarrierForTesting {
                publicationReached.fire()
                await publicationGate.wait()
            }
            await fixture.host.setManagedPublicationCompletionBarrierForTesting {
                publicationCommitted.fire()
            }
            fixture.childrenJoinedForTesting = {
                await local.flushSessionPublicationsForTesting()
                _ = await waitForOwnerFlag(publicationReached, timeout: .seconds(1))
            }
            try await fixture.stopOriginalOwnerForReopen()
            fixture.childrenJoinedForTesting = nil
            await fixture.host.setManagedPublicationBarrierForTesting(nil)
            await fixture.host.setManagedPublicationCompletionBarrierForTesting(nil)
            if publicationReached.isFired {
                #expect(await waitForOwnerFlag(publicationCommitted, timeout: .seconds(2)))
            }
            let after = try await fixture.canonicalEndSnapshot(request, terminal: terminal)
            #expect(after == before,
                    "Fixture-only child termination changed canonical end/provenance/cleanup facts")
            #expect(publicationReached.isFired == false,
                    "A Persistent observation writer was still live during fixture child termination")
        } catch {
            publicationGate.release()
            fixture.childrenJoinedForTesting = nil
            await fixture.host.setManagedPublicationBarrierForTesting(nil)
            await fixture.host.setManagedPublicationCompletionBarrierForTesting(nil)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }
}

private enum MaintenanceOwnerFault: Error {
    case admission
}
#endif
