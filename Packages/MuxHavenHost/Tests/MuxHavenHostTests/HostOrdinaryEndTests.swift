#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private enum OrdinaryEndFixtureError: Error {
    case timeout
}

/// Bounded asynchronous signal used to observe that the production owner
/// reached the intent seam.
private actor OrdinaryEndSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        fired = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        if fired { return true }
        let deadline = ContinuousClock.now + timeout
        while !fired, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return fired
    }
}

private actor OrdinaryEndGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private enum OwnedTestTaskFailure: Sendable, Equatable {
    case terminalHostError
    case fixtureTimeout
    case other(String)
}

private enum OwnedTestTaskOutcome: Sendable, Equatable {
    case completed
    case failed(OwnedTestTaskFailure)
}

/// Bounded, cancellation-independent completion observation for a test-owned
/// task. The owner still has to join the task handle after this reports.
private actor OwnedTestTaskCompletion {
    private var outcome: OwnedTestTaskOutcome?

    func store(_ outcome: OwnedTestTaskOutcome) {
        self.outcome = outcome
    }

    func wait(timeout: Duration) async -> OwnedTestTaskOutcome? {
        let deadline = ContinuousClock.now + timeout
        while outcome == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return outcome
    }
}

private struct OrdinaryEndCleanupError: Error, CustomStringConvertible {
    let detail: String
    let paths: [URL]

    var description: String {
        "Inconclusive owned test cleanup (\(detail)); retained: "
            + paths.map(\.path).joined(separator: ", ")
    }
}

/// Starts one owned test task and records its completion without making the
/// caller's cancellation or an unbounded `Task.value` part of the proof.
private func startOwnedTestTask(
    completion: OwnedTestTaskCompletion,
    _ body: @escaping @Sendable () async throws -> Void
) -> Task<Void, Never> {
    Task {
        let outcome: OwnedTestTaskOutcome
        do {
            try await body()
            outcome = .completed
        } catch is TerminalHostError {
            outcome = .failed(.terminalHostError)
        } catch is OrdinaryEndFixtureError {
            outcome = .failed(.fixtureTimeout)
        } catch {
            outcome = .failed(.other(String(describing: error)))
        }
        await completion.store(outcome)
    }
}

/// Joins the actual owned task only after a bounded, cancellation-independent
/// completion observation. A timeout is not completion: the caller retains its
/// fixtures and fails with the precise paths.
private func joinOwnedTestTask(
    _ task: Task<Void, Never>,
    completion: OwnedTestTaskCompletion,
    label: String,
    retainedPaths: [URL],
    timeout: Duration = .seconds(10)
) async throws -> OwnedTestTaskOutcome {
    guard let outcome = await completion.wait(timeout: timeout) else {
        throw OrdinaryEndCleanupError(
            detail: "\(label) task did not complete within \(timeout)",
            paths: retainedPaths)
    }
    await task.value
    return outcome
}

private actor OrdinaryEndDeletionProbe {
    private var observed: [String] = []

    func record(_ paths: [String]) {
        observed = paths
    }

    func snapshot() -> [String] {
        observed
    }
}

/// One controlled child that closes its PTY, ignores HUP/TERM, holds a real
/// file lock and is only reaped by the dependency handoff or its own alarm
/// failsafe. The test joins this lock before deleting any owned temporary
/// directory, independent of the task's cancellation state.
private final class ControlledHandoffChild {
    let directory: URL
    let marker: URL
    let gate: URL?
    let release: URL
    let lockPath: String
    private var lockFD: Int32
    private var acquisitionProven = false
    private var closed = false
    private var joined = false

    enum Failure: Error, CustomStringConvertible {
        case descriptor(String)
        case lockNotHeld(String)
        case acquisitionNotProven(String)
        case childStillHoldsLock(String)
        case cleanup(String, String)

        var description: String {
            switch self {
            case .descriptor(let path):
                return "The controlled child lock descriptor failed at \(path)"
            case .lockNotHeld(let path):
                return "The controlled child did not prove its lock at \(path)"
            case .acquisitionNotProven(let path):
                return "Cleanup is inconclusive before child lock acquisition at \(path); retained owned fixture"
            case .childStillHoldsLock(let path):
                return "The controlled child still holds its lock at \(path); retained owned fixture"
            case .cleanup(let path, let detail):
                return "Controlled child cleanup failed at \(path): \(detail)"
            }
        }
    }

    init(gated: Bool = false) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-forced-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        marker = directory.appendingPathComponent("ready")
        gate = gated ? directory.appendingPathComponent("go") : nil
        release = directory.appendingPathComponent("release")
        let lock = directory.appendingPathComponent("child.lock")
        lockPath = lock.path
        lockFD = open(lockPath, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw Failure.descriptor(directory.path)
        }
    }

    deinit {
        if lockFD >= 0 { close(lockFD) }
    }

    var script: String {
        """
        use Fcntl qw(:flock F_SETFD);
        $SIG{HUP} = 'IGNORE';
        $SIG{TERM} = 'IGNORE';
        # The startup failsafe must be armed before the gate or any lock wait.
        alarm 8;
        if (defined $ARGV[2] && $ARGV[2] ne '') {
            while (! -e $ARGV[2]) { select undef, undef, undef, 0.01; }
        }
        open(my $lock, '+<', $ARGV[1]) or die;
        flock($lock, LOCK_EX) or die;
        fcntl($lock, F_SETFD, 0) or die;
        open(STDIN, '<', '/dev/null') or die;
        open(STDOUT, '>', '/dev/null') or die;
        open(STDERR, '>', '/dev/null') or die;
        open(my $marker, '>', $ARGV[0]) or die;
        print $marker "ready\\n";
        close($marker);
        # Established children get a fresh last-resort bound without shortening
        # the startup bound above.
        alarm 20;
        while (! -e $ARGV[3]) { select undef, undef, undef, 0.05; }
        exit 0;
        """
    }

    var arguments: [String] {
        [marker.path, lockPath, gate?.path ?? "", release.path]
    }

    func openGate() throws {
        guard let gate else { return }
        try Data().write(to: gate, options: .atomic)
    }

    func openRelease() throws {
        try Data().write(to: release, options: .atomic)
    }

    /// Bounded, cancellation-independent observation that the real child
    /// reached its inherited `flock`. A marker without the live `EWOULDBLOCK`
    /// result is not acquisition proof.
    func awaitAcquisition(timeout: Duration = .seconds(3)) async throws {
        if joined { return }
        let deadline = ContinuousClock.now + timeout
        while !FileManager.default.fileExists(atPath: marker.path) {
            guard ContinuousClock.now < deadline else {
                throw Failure.acquisitionNotProven(directory.path)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        try expectHeld()
    }

    /// Exceptional and normal cleanup order: open a startup gate before any
    /// release, prove the actual child lock if acquisition was never observed,
    /// then release and join. A child already proven acquired may have been
    /// ended by the production reaper; its free lock is then the established
    /// join success, never a pre-acquisition shortcut. The host and every other
    /// owned fixture stay untouched by this helper, so a caller that sees a
    /// throw can retain them.
    func completeOwnedCleanup() async throws {
        if joined { return }
        try openGate()
        if !acquisitionProven {
            try await awaitAcquisition()
        }
        try openRelease()
        try await join()
    }

    func expectHeld() throws {
        let result = flock(lockFD, LOCK_EX | LOCK_NB)
        let failure = errno
        if result == 0 { _ = flock(lockFD, LOCK_UN) }
        #expect(result == -1 && failure == EWOULDBLOCK,
                "The controlled child must hold its own cleanup lock")
        guard result == -1 && failure == EWOULDBLOCK else {
            throw Failure.lockNotHeld(directory.path)
        }
        acquisitionProven = true
    }

    /// Bounded, cancellation-independent join of the owned child release. The
    /// lock becoming available is never enough by itself: the child must have
    /// proved acquisition first. Inconclusive cleanup retains the directory and
    /// descriptor instead of deleting evidence while the child may execute.
    func join(timeout: Duration = .seconds(12)) async throws {
        guard !joined else { return }
        guard acquisitionProven else {
            throw Failure.acquisitionNotProven(directory.path)
        }
        guard !closed else {
            throw Failure.cleanup(directory.path, "lock already closed")
        }
        let fd = lockFD
        let path = directory.path
        try await Task.detached {
            let deadline = ContinuousClock.now + timeout
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK else {
                    throw Failure.descriptor(path)
                }
                guard ContinuousClock.now < deadline else {
                    throw Failure.childStillHoldsLock(path)
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }.value
        guard close(fd) == 0 else {
            throw Failure.descriptor(directory.path)
        }
        closed = true
        lockFD = -1
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw Failure.cleanup(directory.path, "\(error)")
        }
        joined = true
    }
}

/// Real managed Host, real local PTY, private directory and managed catalogue.
/// Ordinary-end facts are produced by the actual owner path; no reducer or
/// hand-built cleanup receipt stands in for it.
private struct OrdinaryEndFixture {
    let base: URL
    let runtimeRoot: URL
    let directoryFixture: HostDirectoryFixture
    let build: HostBuildKey
    let directory: HostDirectoryStore
    let store: SessionStore
    let local: LocalTerminalHost
    let host: PersistentTerminalHost
    let catalogueURL: URL
    let targetBuild: HostBuildKey
    let targetRuntime: HostRuntimeRecord
    let targetHost: HostReference

    static func make() async throws -> Self {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-ordinary-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let runtimeRoot = URL(fileURLWithPath: "/private/tmp/mh-ord-"
                              + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(
            at: runtimeRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let directoryFixture = try HostDirectoryFixture(
            namespace: HostDeploymentNamespace.production)
        do {
            let build = try directoryFixture.key()
            let catalogueURL = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: build, base: base)
            let store = try SessionStore(
                directory: catalogueURL, managed: true,
                namespace: HostDeploymentNamespace.production)
            let runtime = directoryFixture.runtime(key: build, hostID: store.hostID)
            let directory = try directoryFixture.store()
            try await directory.register(runtime)
            try await directory.activate(
                build, order: directoryFixture.order(), expectedRevision: 0,
                explicit: true)

            let targetBuild = try directoryFixture.key()
            let targetRuntime = directoryFixture.runtime(key: targetBuild)
            try await directory.register(targetRuntime)
            let targetHost = HostReference(hostID: targetRuntime.hostID,
                                           generation: UUID())
            try await directory.publishExecutingGeneration(targetHost,
                                                           build: targetBuild)

            let generation = UUID()
            let policy = ManagedHostPolicy(
                directory: directory, build: build,
                reference: HostReference(hostID: store.hostID,
                                         generation: generation),
                catalogueBase: base)
            let local = LocalTerminalHost(
                configuration: HostConfiguration(runtimeBase: runtimeRoot))
            let host = try PersistentTerminalHost(
                local: local, store: store, generation: generation,
                policy: policy, recoveryValidator: { _, _ in })
            return Self(
                base: base, runtimeRoot: runtimeRoot,
                directoryFixture: directoryFixture, build: build,
                directory: directory, store: store, local: local, host: host,
                catalogueURL: catalogueURL, targetBuild: targetBuild,
                targetRuntime: targetRuntime, targetHost: targetHost)
        } catch {
            directoryFixture.remove()
            try? FileManager.default.removeItem(at: runtimeRoot)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    var spec: TerminalLaunchSpec {
        TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["30"],
                           workingDirectory: "/tmp", title: "ordinary end",
                           harness: .shell)
    }

    func create() async throws -> TerminalSession {
        try await host.create(spec)
    }

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        try await host.create(spec)
    }

    func waitForRetainedEnd(_ terminalID: TerminalSessionID) async throws
        -> RetainedSession {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let record = try store.record(terminalID: terminalID),
               !record.terminal.process.isLive {
                return record
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw OrdinaryEndFixtureError.timeout
    }

    func review() async throws -> HostUpdateReview {
        try await directory.reviewMaintenance(
            target: targetBuild, targetHost: targetHost,
            publication: try Self.publication(targetRuntime))
    }

    static func publication(_ runtime: HostRuntimeRecord) throws
        -> HostMaintenancePublicationIdentity {
        try HostMaintenancePublicationIdentity(
            build: runtime.key, namespace: runtime.namespace,
            bundleRelativePath: runtime.bundleRelativePath,
            entries: [
                try .init(path: "", device: 1, inode: 2, linkCount: 1,
                          mode: 0o40700, size: 0, modifiedSeconds: 1,
                          modifiedNanoseconds: 0),
            ])
    }

    func shutdown() async {
        await host.shutdown()
        directoryFixture.remove()
        try? FileManager.default.removeItem(at: runtimeRoot)
        try? FileManager.default.removeItem(at: base)
    }
}

/// Fixture construction failure must not orphan the other owned temporary
/// directory. The child has not been spawned yet at this point.
private func makeOrdinaryHandoffFixture(
    gated: Bool = false
) async throws -> (OrdinaryEndFixture, ControlledHandoffChild) {
    let fixture = try await OrdinaryEndFixture.make()
    do {
        return (fixture, try ControlledHandoffChild(gated: gated))
    } catch {
        await fixture.shutdown()
        throw error
    }
}

/// All owned paths that must survive an inconclusive cleanup report.
private func ordinaryEndRetainedPaths(
    _ fixture: OrdinaryEndFixture,
    child: ControlledHandoffChild? = nil
) -> [URL] {
    var paths = [fixture.base, fixture.runtimeRoot, fixture.directoryFixture.root]
    if let child { paths.append(child.directory) }
    return paths
}

private struct OrdinaryDirectoryFixture {
    let root: HostDirectoryFixture
    let store: HostDirectoryStore
    let targetRuntime: HostRuntimeRecord
    let targetBuild: HostBuildKey
    let targetHost: HostReference
    let route: HostRecordRoute
    let allocation: HostAllocation

    static func make() async throws -> Self {
        let root = try HostDirectoryFixture()
        do {
            let (store, sourceRuntime) = try await root.activeStore()
            let targetBuild = try root.key()
            let targetRuntime = root.runtime(key: targetBuild)
            try await store.register(targetRuntime)
            let targetHost = HostReference(hostID: targetRuntime.hostID,
                                           generation: UUID())
            try await store.publishExecutingGeneration(targetHost,
                                                       build: targetBuild)
            let started = try await root.startedRoute(store: store,
                                                      runtime: sourceRuntime)
            return Self(root: root, store: store,
                        targetRuntime: targetRuntime, targetBuild: targetBuild,
                        targetHost: targetHost, route: started.route,
                        allocation: started.allocation)
        } catch {
            root.remove()
            throw error
        }
    }

    func review() async throws -> HostUpdateReview {
        try await store.reviewMaintenance(
            target: targetBuild, targetHost: targetHost,
            publication: try OrdinaryEndFixture.publication(targetRuntime))
    }

}

private func ordinaryIssue(_ error: any Error) -> HostLifecycleIssue? {
    if let issue = error as? HostLifecycleIssue { return issue }
    guard case .launchFailed(let raw) = error as? TerminalHostError else {
        return nil
    }
    return HostLifecycleIssue(rawValue: raw)
}

private func throwsOrdinaryIssue(_ issue: HostLifecycleIssue,
                                 _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch {
        return ordinaryIssue(error) == issue
    }
}

private func ordinaryFact(_ fixture: OrdinaryDirectoryFixture) -> HostOrdinaryEndFact {
    HostOrdinaryEndFact(
        recordID: fixture.route.recordID,
        operationID: fixture.allocation.id,
        terminal: fixture.route.current)
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostOrdinaryEndTests {
    @Test func ordinarySingleEndIsCleanHistoryWithoutMaintenanceEffect() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            let recordID = try #require(try fixture.store.record(terminalID: terminal.id)?.id)
            let originalGeneration = try #require(
                try fixture.store.record(terminalID: terminal.id)?.generation)
            try await fixture.host.updateMetadata(
                terminal.id,
                metadata: SessionMetadata(customName: "retained", pinned: true))
            try await fixture.host.terminate(terminal.id)
            let retained = try await fixture.waitForRetainedEnd(terminal.id)
            #expect(retained.id == recordID)
            #expect(retained.generation == originalGeneration)
            #expect(retained.terminal.metadata?.customName == "retained")

            // A real ordinary End has positive PTY and canonical cleanup but no
            // maintenance invocation. The later review must classify it as
            // history from the exact owned facts, without a synthetic effect.
            let review = try await fixture.review()
            #expect(review.attempts.count == 1)
            #expect(review.attempts.first?.route.current
                    == HostedTerminalReference(
                        host: HostReference(hostID: fixture.store.hostID,
                                            generation: originalGeneration),
                        terminalID: terminal.id))
            #expect(review.attempts.first?.effectID == nil)
            let driverID = UUID()
            let claim = try await fixture.directory.claimMaintenance(
                review, driverID: driverID)
            guard case .driver = claim else {
                Issue.record("Clean ordinary history must not block the new driver")
                return
            }
            #expect(try await fixture.directory.maintenance()?.statuses.isEmpty == true)
            try await fixture.directory.activateMaintenanceTarget(
                review.id, driverID: driverID)
            #expect(try await fixture.directory.snapshot().active == fixture.targetBuild)
            try await fixture.directory.recordUpdateResult(HostUpdateResult(
                reviewID: review.id, target: fixture.targetBuild,
                ended: [], retired: [], targetActivated: true, unresolved: []))
            let finalized = try #require(
                try await fixture.directory.lastUpdateResult())
            #expect(finalized.ended.isEmpty)
            #expect(finalized.targetActivated)
            #expect(finalized.unresolved.isEmpty)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM operations WHERE counted = 1") == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ordinaryQuitEndIsCleanHistoryWithoutMaintenanceEffect() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let first = try await fixture.create()
            let second = try await fixture.create()
            try await fixture.host.terminateForQuit([first.id, second.id])
            _ = try await fixture.waitForRetainedEnd(first.id)
            _ = try await fixture.waitForRetainedEnd(second.id)

            let review = try await fixture.review()
            #expect(review.attempts.count == 2)
            #expect(review.attempts.allSatisfy { $0.effectID == nil })
            let driverID = UUID()
            let claim = try await fixture.directory.claimMaintenance(
                review, driverID: driverID)
            guard case .driver = claim else {
                Issue.record("Clean ordinary quit history must not block the new driver")
                return
            }
            #expect(try await fixture.directory.maintenance()?.statuses.isEmpty == true)
            try await fixture.directory.activateMaintenanceTarget(
                review.id, driverID: driverID)
            #expect(try await fixture.directory.snapshot().active == fixture.targetBuild)
            try await fixture.directory.recordUpdateResult(HostUpdateResult(
                reviewID: review.id, target: fixture.targetBuild,
                ended: [], retired: [], targetActivated: true, unresolved: []))
            let finalized = try #require(
                try await fixture.directory.lastUpdateResult())
            #expect(finalized.ended.isEmpty)
            #expect(finalized.targetActivated)
            #expect(finalized.unresolved.isEmpty)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ordinaryEndFactRequiresExactEndedOperationAndRoute() async throws {
        let fixture = try await OrdinaryDirectoryFixture.make()
        defer { fixture.root.remove() }
        let fact = ordinaryFact(fixture)

        // A live operation, a missing operation or a different attempt binding
        // cannot publish. The fact table stays empty until the exact original
        // operation is ended.
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.recordOrdinaryEnd(fact)
        }
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 0)

        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)
        try await fixture.store.recordOrdinaryEnd(fact)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 1)

        let wrongRecord = HostOrdinaryEndFact(
            recordID: SessionRecordID(), operationID: fact.operationID,
            terminal: fact.terminal)
        let wrongTerminal = HostOrdinaryEndFact(
            recordID: fact.recordID, operationID: fact.operationID,
            terminal: HostedTerminalReference(
                host: fact.terminal.host, terminalID: TerminalSessionID()))
        let wrongHost = HostOrdinaryEndFact(
            recordID: fact.recordID, operationID: fact.operationID,
            terminal: HostedTerminalReference(
                host: HostReference(hostID: UUID(),
                                     generation: fact.terminal.host.generation),
                terminalID: fact.terminal.terminalID))
        let wrongGeneration = HostOrdinaryEndFact(
            recordID: fact.recordID, operationID: fact.operationID,
            terminal: HostedTerminalReference(
                host: HostReference(hostID: fact.terminal.host.hostID,
                                     generation: UUID()),
                terminalID: fact.terminal.terminalID))
        let wrongOperation = HostOrdinaryEndFact(
            recordID: fact.recordID, operationID: UUID(),
            terminal: fact.terminal)
        for variant in [wrongRecord, wrongTerminal, wrongHost,
                        wrongGeneration, wrongOperation] {
            await #expect(throws: HostLifecycleIssue.wrongOwner) {
                try await fixture.store.recordOrdinaryEnd(variant)
            }
        }
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 1)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM routes WHERE record_id = '\(fact.recordID.rawValue.uuidString)' AND terminal_id = '\(fact.terminal.terminalID.rawValue.uuidString)' AND generation = '\(fact.terminal.host.generation.uuidString)'") == 1)
    }

    @Test func managedPolicyRejectsForeignHostOrdinaryFacts() async throws {
        let root = try HostDirectoryFixture()
        defer { root.remove() }
        let store = try root.store()
        let runtimeA = root.runtime(key: try root.key())
        let runtimeB = root.runtime(key: try root.key())
        try await store.register(runtimeA)
        try await store.register(runtimeB)
        try await store.activate(
            runtimeA.key, order: root.order(minor: 1), expectedRevision: 0,
            explicit: true)
        let routeA = try await root.startedRoute(store: store, runtime: runtimeA)
        try await store.activate(
            runtimeB.key, order: root.order(minor: 2),
            expectedRevision: try await store.snapshot().revision,
            explicit: true)
        let routeB = try await root.startedRoute(store: store, runtime: runtimeB)
        try await store.recordAllocationOutcome(
            id: routeA.allocation.id, outcome: .ended)
        try await store.recordAllocationOutcome(
            id: routeB.allocation.id, outcome: .ended)

        let factA = HostOrdinaryEndFact(
            recordID: routeA.route.recordID,
            operationID: routeA.allocation.id,
            terminal: routeA.route.current)
        let factB = HostOrdinaryEndFact(
            recordID: routeB.route.recordID,
            operationID: routeB.allocation.id,
            terminal: routeB.route.current)
        let policyA = ManagedHostPolicy(
            directory: store, build: runtimeA.key,
            reference: HostReference(
                hostID: runtimeA.hostID,
                generation: routeA.route.current.host.generation))
        // A same-Host restart has a new executing generation; the original
        // attempt generation must remain the fact's binding.
        let policyARestart = ManagedHostPolicy(
            directory: store, build: runtimeA.key,
            reference: HostReference(hostID: runtimeA.hostID, generation: UUID()))
        let policyB = ManagedHostPolicy(
            directory: store, build: runtimeB.key,
            reference: HostReference(
                hostID: runtimeB.hostID,
                generation: routeB.route.current.host.generation))

        // Policy A has an exact fact shape for an operation B actually ended,
        // but it did not observe B's PTY or cleanup. The owning policy boundary
        // must reject it before the directory can accept the binding.
        #expect(await throwsOrdinaryIssue(.wrongOwner) {
            try await policyA.recordOrdinaryEnd(factB)
        })
        #expect(try root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 0)

        // The same HostID with a new generation can publish its original
        // attempt's retained proof; generation equality is not required.
        try await policyARestart.recordOrdinaryEnd(factA)
        #expect(try root.scalarSQL("""
            SELECT count(*) FROM ordinary_end_facts
            WHERE host_id = '\(runtimeA.hostID.uuidString)'
              AND generation = '\(routeA.route.current.host.generation.uuidString)'
              AND operation_id = '\(factA.operationID.uuidString)'
            """) == 1)

        try await policyB.recordOrdinaryEnd(factB)
        #expect(try root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 2)

        // An already-retained foreign fact is not an idempotent bypass: policy A
        // still owns only A, and the directory is unchanged by the refusal.
        let before = try await store.snapshot()
        #expect(await throwsOrdinaryIssue(.wrongOwner) {
            try await policyA.recordOrdinaryEnd(factB)
        })
        #expect(try await store.snapshot() == before)
        #expect(try root.scalarSQL("""
            SELECT count(*) FROM ordinary_end_facts
            WHERE host_id = '\(runtimeB.hostID.uuidString)'
              AND generation = '\(routeB.route.current.host.generation.uuidString)'
              AND operation_id = '\(factB.operationID.uuidString)'
            """) == 1)
        #expect(await throwsOrdinaryIssue(.wrongOwner) {
            try await policyB.recordOrdinaryEnd(factA)
        })
        #expect(try root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 2)
    }

    @Test func genericEndAloneRemainsUncleanAndDurableFactNeedsNoSource() async throws {
        let fixture = try await OrdinaryDirectoryFixture.make()
        defer { fixture.root.remove() }
        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)

        // A generic operation end is the only fact here. It must remain
        // unresolved rather than being promoted to clean history.
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            _ = try await fixture.review()
        }
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 0)

        // The durable owner fact is self-contained: the review reads the
        // directory only and does not need a reachable source catalogue.
        try await fixture.store.recordOrdinaryEnd(ordinaryFact(fixture))
        let review = try await fixture.review()
        #expect(review.attempts.count == 1)
        #expect(review.attempts.first?.effectID == nil)
        let driverID = UUID()
        let claim = try await fixture.store.claimMaintenance(
            review, driverID: driverID)
        guard case .driver = claim else {
            Issue.record("Durable ordinary history must grant one driver")
            return
        }
        try await fixture.store.activateMaintenanceTarget(
            review.id, driverID: driverID)
        #expect(try await fixture.store.snapshot().active == fixture.targetBuild)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM operations WHERE counted = 1") == 0)
    }

    @Test func unconfirmedOrdinaryCleanupNeverPublishesPositiveFact() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            let record = try #require(try fixture.store.record(terminalID: terminal.id))
            let host = HostReference(hostID: fixture.store.hostID,
                                     generation: record.generation)
            try fixture.store.recordAttemptCleanup(
                recordID: record.id, terminalID: terminal.id, host: host,
                state: .unconfirmed)

            #expect(await throwsOrdinaryIssue(.sourceEndUnconfirmed) {
                try await fixture.host.terminateForQuit([terminal.id])
            })
            _ = try await fixture.waitForRetainedEnd(terminal.id)
            #expect(try fixture.store.attemptCleanup(
                recordID: record.id, terminalID: terminal.id,
                host: host) == .unconfirmed)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                _ = try await fixture.review()
            }
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unobservedForcedHandoffKeepsChargedUncleanAttempt() async throws {
        let (fixture, child) = try await makeOrdinaryHandoffFixture()
        func finish() async throws {
            try await child.completeOwnedCleanup()
            await fixture.shutdown()
        }
        do {
            let terminal = try await fixture.create(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", child.script] + child.arguments,
                workingDirectory: child.directory.path,
                title: "forced handoff", harness: .shell))
            let record = try #require(
                try fixture.store.record(terminalID: terminal.id))
            let cleanupHost = HostReference(
                hostID: fixture.store.hostID, generation: record.generation)

            try await child.awaitAcquisition()
            // The child has closed its PTY descriptors and ignores HUP/TERM, so
            // only the dependency's detached reaper can end it. That handoff
            // reports no completion to the Host.
            await #expect(throws: TerminalHostError.self) {
                try await fixture.host.terminate(terminal.id)
            }
            let local = try #require(
                await fixture.local.sessions().first { $0.id == terminal.id })
            #expect(local.process == .terminating)
            #expect(local.process.isLive)

            var retained = try #require(
                try fixture.store.record(terminalID: terminal.id))
            let storedDeadline = ContinuousClock.now + .seconds(2)
            while retained.terminal.process != .terminating,
                  ContinuousClock.now < storedDeadline {
                try await Task.sleep(for: .milliseconds(10))
                retained = try #require(
                    try fixture.store.record(terminalID: terminal.id))
            }
            #expect(retained.terminal.process == .terminating)
            #expect(retained.terminal.process.isLive)
            #expect(try fixture.store.attemptCleanup(
                recordID: record.id, terminalID: terminal.id,
                host: cleanupHost) == .unconfirmed)
            let operationID = try #require(
                try fixture.store.operationID(terminalID: terminal.id))
            guard case .started = try await fixture.directory.attemptState(
                recordID: record.id, terminalID: terminal.id)?.outcome else {
                Issue.record("An unobserved PTY end must keep the original attempt charged")
                do { try await finish() }
                catch { Issue.record("Owned forced-handoff child cleanup was not verified: \(error)") }
                return
            }
            #expect(try fixture.store.operation(id: operationID)?.state == .started)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)
            #expect(await fixture.local.retirementObstruction() == .liveTerminals)
            // The attempt is still live, so review exposes a maintenance
            // effect rather than classifying it as clean ordinary history.
            let review = try await fixture.review()
            #expect(review.attempts.count == 1)
            #expect(review.attempts.first?.effectID != nil)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM maintenance_effects") == 0)
        } catch {
            do { try await finish() }
            catch { Issue.record("Owned forced-handoff child cleanup was not verified: \(error)") }
            throw error
        }
        try await finish()
    }

    @Test func unobservedTerminatingAttemptKeepsDirectoryRecoveryBlocked() async throws {
        let (fixture, child) = try await makeOrdinaryHandoffFixture()
        var restarted: PersistentTerminalHost?
        func finish() async throws {
            await restarted?.shutdown()
            try await child.completeOwnedCleanup()
            await fixture.shutdown()
        }
        do {
            let terminal = try await fixture.create(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", child.script] + child.arguments,
                workingDirectory: child.directory.path,
                title: "recovery fence", harness: .shell))
            let original = try #require(
                try fixture.store.record(terminalID: terminal.id))
            try await child.awaitAcquisition()
            await #expect(throws: TerminalHostError.self) {
                try await fixture.host.terminate(terminal.id)
            }
            let retained = try #require(
                try fixture.store.record(terminalID: terminal.id))
            #expect(retained.terminal.process == .terminating)
            #expect(retained.generation == original.generation)
            #expect(try fixture.store.attemptCleanup(
                recordID: original.id, terminalID: terminal.id,
                host: HostReference(hostID: fixture.store.hostID,
                                    generation: original.generation))
                    == .unconfirmed)

            // Simulate the owning Host disappearing without a reap callback.
            await fixture.host.shutdown()
            let newGeneration = UUID()
            let newLocal = LocalTerminalHost(
                configuration: HostConfiguration(runtimeBase: fixture.runtimeRoot))
            let newPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.build,
                reference: HostReference(hostID: fixture.store.hostID,
                                         generation: newGeneration),
                catalogueBase: fixture.base)
            let reopened = try PersistentTerminalHost(
                local: newLocal, store: fixture.store,
                generation: newGeneration, policy: newPolicy,
                recoveryValidator: { _, _ in })
            restarted = reopened
            let reconciled = try #require(
                try fixture.store.record(id: original.id))
            #expect(reconciled.terminal.process == .interrupted)
            #expect(reconciled.terminal.id == original.terminal.id)
            #expect(reconciled.generation == original.generation)
            let route = try #require(
                try await fixture.directory.route(original.id))
            #expect(route.current == HostedTerminalReference(
                host: HostReference(hostID: fixture.store.hostID,
                                    generation: original.generation),
                terminalID: terminal.id))
            let operationID = try #require(
                try fixture.store.operationID(terminalID: terminal.id))
            #expect(try fixture.store.operation(id: operationID)?.state == .started)
            guard case .started = try await fixture.directory.attemptState(
                recordID: original.id, terminalID: terminal.id)?.outcome else {
                Issue.record("The original attempt outcome must remain started/unresolved")
                do { try await finish() }
                catch { Issue.record("Owned forced-handoff child cleanup was not verified: \(error)") }
                return
            }
            #expect(try fixture.directoryFixture.scalarSQL("""
                SELECT counted FROM operations
                WHERE id = '\(operationID.uuidString)'
                """) == 1)
            let review = fixture.directoryFixture.review(
                route: route, reason: .interrupted)
            let operationsBefore = try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM operations")
            let reviewsBefore = try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM reviews")

            // The actual coordinator reads the source catalogue, and the shared
            // recovery transactions serialize the same owning attempt. Host
            // disappearance alone is neither cleanup nor an end observation.
            let peers = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.base) { _ in
                throw HostLifecycleIssue.unavailable
            }
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: peers,
                catalogueBase: fixture.base)
            #expect(await throwsOrdinaryIssue(.cleanupIncomplete) {
                _ = try await coordinator.prepareRecovery(
                    recordID: original.id,
                    restoration: .shell(directory: child.directory.path),
                    operationID: review.id)
            })
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                try await fixture.directory.reserveRecovery(review)
            }
            #expect(try fixture.store.operation(id: operationID)?.state == .started)
            #expect(try fixture.directoryFixture.scalarSQL("""
                SELECT counted FROM operations
                WHERE id = '\(operationID.uuidString)'
                """) == 1)
            #expect(try await fixture.directory.route(original.id) == route)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM operations") == operationsBefore)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM reviews") == reviewsBefore)
        } catch {
            do { try await finish() }
            catch { Issue.record("Owned forced-handoff child cleanup was not verified: \(error)") }
            throw error
        }
        try await finish()
    }

    @Test func controlledChildJoinRequiresProvenAcquisitionAndRetainsOnTimeout() async throws {
        let (fixture, child) = try await makeOrdinaryHandoffFixture(gated: true)
        func finish() async throws {
            try await child.completeOwnedCleanup()
            await fixture.shutdown()
        }
        do {
            _ = try await fixture.create(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", child.script] + child.arguments,
                workingDirectory: child.directory.path,
                title: "pre-lock join", harness: .shell))
            // The child is alive but has not acquired the lock yet. A free lock
            // is not release proof; cleanup must refuse and retain every owned
            // fixture path.
            await #expect(throws: ControlledHandoffChild.Failure.self) {
                try await child.join()
            }
            #expect(FileManager.default.fileExists(atPath: child.directory.path))
            #expect(FileManager.default.fileExists(atPath: child.lockPath))
            #expect(FileManager.default.fileExists(atPath: fixture.base.path))
            #expect(FileManager.default.fileExists(atPath: fixture.runtimeRoot.path))
            #expect(FileManager.default.fileExists(
                atPath: fixture.directoryFixture.root.path))

            try child.openGate()
            try await child.awaitAcquisition()
            // The child is established and executable. A bounded join that
            // expires must retain the directories, then the normal owned
            // release and join must still complete.
            await #expect(throws: ControlledHandoffChild.Failure.self) {
                try await child.join(timeout: .milliseconds(150))
            }
            #expect(FileManager.default.fileExists(atPath: child.directory.path))
            #expect(FileManager.default.fileExists(atPath: fixture.base.path))
            #expect(FileManager.default.fileExists(atPath: fixture.runtimeRoot.path))
            #expect(FileManager.default.fileExists(
                atPath: fixture.directoryFixture.root.path))
        } catch {
            do { try await finish() }
            catch { Issue.record("Owned pre-lock child cleanup was not verified: \(error)") }
            throw error
        }
        try await finish()
    }

    @Test func failedCreateAfterSpawnCleanupOpensStartupGate() async throws {
        let (fixture, child) = try await makeOrdinaryHandoffFixture(gated: true)
        let retained = ordinaryEndRetainedPaths(fixture, child: child)
        let publicationEntered = OrdinaryEndSignal()
        let publicationGate = OrdinaryEndGate()
        let completion = OwnedTestTaskCompletion()
        var creation: Task<Void, Never>?
        var cleanupAttempted = false
        var cleanupFailure: (any Error)?
        func releasePublicationSeams() async {
            await fixture.host.setManagedInitialPublicationBarrierForTesting(nil)
            await publicationGate.open()
        }
        func finish() async throws {
            if cleanupAttempted {
                if let cleanupFailure { throw cleanupFailure }
                return
            }
            cleanupAttempted = true
            do {
                await releasePublicationSeams()
                if let creation {
                    _ = try await joinOwnedTestTask(
                        creation, completion: completion, label: "create",
                        retainedPaths: retained)
                }
                try await child.completeOwnedCleanup()
                await fixture.shutdown()
            } catch {
                cleanupFailure = error
                throw error
            }
        }
        do {
            await fixture.host.setManagedInitialPublicationBarrierForTesting {
                await publicationEntered.fire()
                await publicationGate.wait()
            }
            let host = fixture.host
            let spec = TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", child.script] + child.arguments,
                workingDirectory: child.directory.path,
                title: "failed publication", harness: .shell)
            creation = startOwnedTestTask(completion: completion) {
                _ = try await host.create(spec)
            }
            guard await publicationEntered.wait() else {
                Issue.record("The managed create did not reach its post-spawn publication seam")
                try await finish()
                return
            }
            let blocker = try fixture.directoryFixture.beginInterruptedWrite()
            await publicationGate.open()
            let outcome: OwnedTestTaskOutcome
            do {
                outcome = try await joinOwnedTestTask(
                    try #require(creation), completion: completion,
                    label: "create", retainedPaths: retained)
            } catch {
                fixture.directoryFixture.rollbackAndClose(blocker)
                throw error
            }
            fixture.directoryFixture.rollbackAndClose(blocker)
            guard case .failed = outcome else {
                Issue.record("The create must fail after spawning but before publication")
                try await finish()
                return
            }
            #expect(!FileManager.default.fileExists(atPath: child.marker.path),
                    "The startup gate must still hold the child before cleanup")
            try await finish()
            #expect(!FileManager.default.fileExists(atPath: child.directory.path))
        } catch {
            do { try await finish() }
            catch { Issue.record("Owned startup-create cleanup was not verified: \(error)") }
            throw error
        }
    }

    @Test func endTaskTimeoutBeforeSeamJoinsBeforeFixtureDeletion() async throws {
        let (fixture, child) = try await makeOrdinaryHandoffFixture()
        let retained = ordinaryEndRetainedPaths(fixture, child: child)
        let entered = OrdinaryEndSignal()
        let preSeam = OrdinaryEndGate()
        let release = OrdinaryEndGate()
        let probe = OrdinaryEndDeletionProbe()
        let completion = OwnedTestTaskCompletion()
        var first: Task<Void, Never>?
        var cleanupAttempted = false
        var cleanupFailure: (any Error)?
        func clearSeams() async {
            await fixture.host.setManagedTerminateIntentBarrierForTesting(nil)
            fixture.store.setSaveFaultForTesting(nil)
            await preSeam.open()
            await release.open()
        }
        func finish() async throws {
            if cleanupAttempted {
                if let cleanupFailure { throw cleanupFailure }
                return
            }
            cleanupAttempted = true
            do {
                await clearSeams()
                if let first {
                    _ = try await joinOwnedTestTask(
                        first, completion: completion, label: "first",
                        retainedPaths: retained)
                }
                try await child.completeOwnedCleanup()
                await fixture.shutdown()
            } catch {
                cleanupFailure = error
                throw error
            }
        }
        do {
            let terminal = try await fixture.create(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", child.script] + child.arguments,
                workingDirectory: child.directory.path,
                title: "timeout before seam", harness: .shell))
            try await child.awaitAcquisition()
            let terminalID = terminal.id
            let host = fixture.host
            let basePath = fixture.base.path
            let directoryPath = fixture.directoryFixture.root.path
            await fixture.host.setManagedTerminateIntentBarrierForTesting {
                await preSeam.wait()
                await entered.fire()
                await release.wait()
            }
            fixture.store.setSaveFaultForTesting { throw OrdinaryEndFixtureError.timeout }
            first = startOwnedTestTask(completion: completion) {
                let failure: (any Error)?
                do {
                    try await host.terminate(terminalID)
                    failure = nil
                } catch {
                    failure = error
                }
                let existing = [basePath, directoryPath].filter {
                    FileManager.default.fileExists(atPath: $0)
                }
                await probe.record(existing)
                if let failure { throw failure }
            }
            #expect(await entered.wait(timeout: .milliseconds(50)) == false,
                    "The first End must be held before its seam signal")
            // The cleanup must release the pre-seam gate, join the owned End
            // task, and only then release the child and delete the fixtures.
            try await finish()
            let observed = await probe.snapshot()
            #expect(Set(observed) == Set([basePath, directoryPath]),
                    "The owned End task must finish before fixture deletion; observed \(observed)")
        } catch {
            do { try await finish() }
            catch { Issue.record("Owned timeout-ordering cleanup was not verified: \(error)") }
            throw error
        }
        try await finish()
    }

    @Test func cancelledCleanupOwnerStillObservesOwnedTaskCompletion() async throws {
        let completion = OwnedTestTaskCompletion()
        let gate = OrdinaryEndGate()
        let task = startOwnedTestTask(completion: completion) {
            await gate.wait()
        }
        let observer = Task {
            try await joinOwnedTestTask(
                task, completion: completion, label: "cancelled",
                retainedPaths: [])
        }
        observer.cancel()
        await gate.open()
        let outcome = try await observer.value
        #expect(outcome == .completed)
    }

    @Test func observedNilSignalEndStillRepairsPositiveOrdinaryFact() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            // The quit path ends the exact owned attempt without publishing its
            // ordinary fact, modelling a publication gap after a real positive
            // signal/nil-code observation.
            try await fixture.host.terminateForQuitAdmitted([terminal.id])
            let record = try await fixture.waitForRetainedEnd(terminal.id)
            guard case .exited(nil) = record.terminal.process else {
                Issue.record("A real signal-terminated child must retain a nil exit code")
                await fixture.shutdown()
                return
            }
            let peers = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.base) { _ in
                throw HostLifecycleIssue.unavailable
            }
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: peers,
                catalogueBase: fixture.base)
            let fact = try await coordinator.publishOrdinaryEndFact(
                recordID: record.id)
            #expect(fact.terminal.host.generation == record.generation)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func priorUnresolvedMaintenanceCannotBeLaunderedByOrdinaryFact() async throws {
        let fixture = try await OrdinaryDirectoryFixture.make()
        defer { fixture.root.remove() }
        let review = try await fixture.review()
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(review, driverID: driverID)
        let attempt = try #require(review.attempts.first)
        let effectID = try #require(attempt.effectID)
        let request = HostMaintenanceEndRequest(
            identity: HostMaintenanceEffectIdentity(
                reviewID: review.id, effectID: effectID,
                recordID: attempt.route.recordID,
                terminal: attempt.route.current),
            driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host,
            invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .failed(.cleanupIncomplete),
                issues: [.cleanupIncomplete]))
        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)
        _ = try await fixture.store.revokeMaintenance(review.id)

        // A later ordinary fact for the same attempt is not a laundering path:
        // the earlier failed admission remains unresolved and sticky.
        try await fixture.store.recordOrdinaryEnd(ordinaryFact(fixture))
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            _ = try await fixture.review()
        }
        let status = try await fixture.store.maintenanceStatus(
            request.identity)
        #expect(status.cleanup == .failed(.cleanupIncomplete))
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 1)
    }

    @Test func lateOldRouteOrSuccessorFactIsRefusedWithoutMutation() async throws {
        let fixture = try await OrdinaryDirectoryFixture.make()
        defer { fixture.root.remove() }
        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)
        try await fixture.store.recordOrdinaryEnd(ordinaryFact(fixture))
        let plan = fixture.root.upgradePlan(
            route: fixture.route, target: fixture.targetRuntime.key)
        try await fixture.store.reserveUpgrade(plan)
        let successor = try await fixture.root.completeUpgrade(
            store: fixture.store, plan: plan,
            targetRuntime: fixture.targetRuntime)
        #expect(try await fixture.store.route(fixture.route.recordID) == successor)
        let operations = try fixture.root.scalarSQL(
            "SELECT count(*) FROM operations")
        let facts = try fixture.root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts")

        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.recordOrdinaryEnd(ordinaryFact(fixture))
        }
        let successorFact = HostOrdinaryEndFact(
            recordID: successor.recordID,
            operationID: fixture.allocation.id,
            terminal: successor.current)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.recordOrdinaryEnd(successorFact)
        }
        #expect(try await fixture.store.route(fixture.route.recordID) == successor)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM operations") == operations)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == facts)
    }

    @Test func explicitReadOnlyRecoveryRestoresVerifiedFactIdempotently() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            // End the exact owned attempt without the public ordinary fact
            // publisher. This models a crash/publication gap after the real PTY
            // end and canonical confirmed cleanup.
            try await fixture.host.terminateForQuitAdmitted([terminal.id])
            let record = try await fixture.waitForRetainedEnd(terminal.id)
            let host = HostReference(hostID: fixture.store.hostID,
                                     generation: record.generation)
            let operationID = try #require(
                try fixture.store.operationID(terminalID: terminal.id))
            let fact = HostOrdinaryEndFact(
                recordID: record.id, operationID: operationID,
                terminal: HostedTerminalReference(host: host,
                                                  terminalID: terminal.id))
            let operations = try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM operations")
            let revision = try await fixture.directory.snapshot().revision

            // A real second connection holds the write lock. Publication must
            // fail visibly and commit no weaker fact.
            let blocker = try fixture.directoryFixture.beginInterruptedWrite()
            await #expect(throws: HostLifecycleIssue.storageUnavailable) {
                try await fixture.directory.recordOrdinaryEnd(fact)
            }
            fixture.directoryFixture.rollbackAndClose(blocker)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)

            let peers = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.base) { _ in
                throw HostLifecycleIssue.unavailable
            }
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: peers,
                catalogueBase: fixture.base)
            let recovered = try await coordinator.publishOrdinaryEndFact(
                recordID: record.id)
            #expect(recovered == fact)
            let repeated = try await coordinator.publishOrdinaryEndFact(
                recordID: record.id)
            #expect(repeated == fact)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 1)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM operations") == operations)
            #expect(try fixture.store.attemptCleanup(
                recordID: record.id, terminalID: terminal.id,
                host: host) == .confirmed)
            #expect(try await fixture.directory.snapshot().revision == revision)
            #expect(await fixture.local.sessions().first {
                $0.id == terminal.id
            }?.process.isLive == false)

            // Already durable facts remain reviewable after the source becomes
            // unreachable; review reads only the directory projection.
            await fixture.host.shutdown()
            try FileManager.default.removeItem(at: fixture.catalogueURL)
            let durableReview = try await fixture.review()
            #expect(durableReview.attempts.first?.effectID == nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ownerObservedCatalogueRowIsRequiredForCapacityRelease() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            let record = try #require(
                try fixture.store.record(terminalID: terminal.id))
            let operationID = try #require(
                try fixture.store.operationID(terminalID: terminal.id))
            var forged = record
            forged.terminal.process = .exited(code: nil)
            // A bare projection without the canonical observed row is not
            // owner qualification, even when the in-memory process is `.exited`.
            try fixture.store.save(forged)
            await fixture.host.endManagedAttempt(terminal.id, current: forged.terminal)
            guard case .started = try await fixture.directory.attemptState(
                recordID: record.id, terminalID: terminal.id)?.outcome else {
                Issue.record("A bare .exited projection must retain the original charge")
                await fixture.shutdown()
                return
            }
            #expect(try fixture.directoryFixture.scalarSQL("""
                SELECT counted FROM operations
                WHERE id = '\(operationID.uuidString)'
                """) == 1)

            try fixture.store.recordObservedProcessEnd(
                recordID: record.id, terminalID: terminal.id,
                host: HostReference(hostID: fixture.store.hostID,
                                    generation: record.generation))
            await fixture.host.endManagedAttempt(terminal.id, current: forged.terminal)
            #expect(try await fixture.directory.attemptState(
                recordID: record.id, terminalID: terminal.id)?.outcome == .ended)
            #expect(try fixture.directoryFixture.scalarSQL("""
                SELECT counted FROM operations
                WHERE id = '\(operationID.uuidString)'
                """) == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func confirmedCleanupReceiptAloneCannotReconstructMissingPTYObservation() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            let record = try #require(try fixture.store.record(terminalID: terminal.id))
            let host = HostReference(hostID: fixture.store.hostID,
                                     generation: record.generation)
            // A canonical cleanup receipt without the owner-observed PTY end is
            // not enough to publish history.
            try fixture.store.recordAttemptCleanup(
                recordID: record.id, terminalID: terminal.id, host: host,
                state: .confirmed)
            let peers = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.base) { _ in
                throw HostLifecycleIssue.unavailable
            }
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: peers,
                catalogueBase: fixture.base)
            #expect(await throwsOrdinaryIssue(.recoveryUnavailable) {
                _ = try await coordinator.publishOrdinaryEndFact(
                    recordID: record.id)
            })
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)

            // A same-catalogue restart reconciles the formerly live row to a
            // synthetic `.interrupted` projection. That is not a retained
            // observation of the actual PTY end, even after the directory
            // operation has also generically ended.
            try fixture.store.reconcile(generation: UUID())
            let reconciled = try #require(
                try fixture.store.record(id: record.id))
            #expect(reconciled.terminal.process == .interrupted)
            #expect(reconciled.terminal.retentionReason == .interrupted)
            let operationID = try #require(
                try fixture.store.operationID(terminalID: terminal.id))
            try await fixture.directory.recordAllocationOutcome(
                id: operationID, outcome: .ended)
            let route = try #require(
                try await fixture.directory.route(record.id))
            let before = try await fixture.directory.snapshot()

            #expect(await throwsOrdinaryIssue(.recoveryUnavailable) {
                _ = try await coordinator.publishOrdinaryEndFact(
                    recordID: record.id)
            })
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)

            // Every other non-affirmative non-live projection allowed by the
            // domain is likewise not owner-observed PTY proof.
            for projection in [TerminalProcessState.terminating,
                               .unavailable,
                               .failedToStart(reason: "synthetic launch failure")] {
                var forged = try #require(
                    try fixture.store.record(id: record.id))
                forged.terminal.process = projection
                try fixture.store.save(forged)
                #expect(await throwsOrdinaryIssue(.recoveryUnavailable) {
                    _ = try await coordinator.publishOrdinaryEndFact(
                        recordID: record.id)
                })
                #expect(try fixture.directoryFixture.scalarSQL(
                    "SELECT count(*) FROM ordinary_end_facts") == 0)
            }

            // A generic operation end plus a cleanup receipt still cannot unlock
            // review, produce an effect or mutate the directory.
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                _ = try await fixture.review()
            }
            let after = try await fixture.directory.snapshot()
            #expect(after == before)
            #expect(try await fixture.directory.route(record.id) == route)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM maintenance_effects") == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func producerSurfacesPublicationStorageFailure() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            let record = try #require(
                try fixture.store.record(terminalID: terminal.id))
            let blocker = try fixture.directoryFixture.beginInterruptedWrite()
            #expect(await throwsOrdinaryIssue(.storageUnavailable) {
                try await fixture.host.terminate(terminal.id)
            })
            fixture.directoryFixture.rollbackAndClose(blocker)
            // The exact destructive intent is persisted before the PTY call.
            // If that storage write fails, no end is submitted and the live
            // terminal remains owned rather than becoming a weaker history row.
            #expect(await fixture.local.sessions().first {
                $0.id == terminal.id
            }?.process.isLive == true)
            #expect(try fixture.store.attemptCleanup(
                recordID: record.id, terminalID: terminal.id,
                host: HostReference(hostID: fixture.store.hostID,
                                    generation: record.generation)) == nil)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM ordinary_end_facts") == 0)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM attempt_end_intents") == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func concurrentEndCatalogueFailureCannotClearSharedIntent() async throws {
        let (fixture, child) = try await makeOrdinaryHandoffFixture()
        let entered = OrdinaryEndSignal()
        let release = OrdinaryEndGate()
        let firstCompletion = OwnedTestTaskCompletion()
        let secondCompletion = OwnedTestTaskCompletion()
        let retained = ordinaryEndRetainedPaths(fixture, child: child)
        var first: Task<Void, Never>?
        var second: Task<Void, Never>?
        var firstJoined = false
        var secondJoined = false
        var firstJoinFailure: (any Error)?
        var secondJoinFailure: (any Error)?
        var firstOutcome: OwnedTestTaskOutcome?
        var secondOutcome: OwnedTestTaskOutcome?
        var cleanupAttempted = false
        var cleanupFailure: (any Error)?
        func clearSeams() async {
            await fixture.host.setManagedTerminateIntentBarrierForTesting(nil)
            fixture.store.setSaveFaultForTesting(nil)
            await release.open()
        }
        func joinFirst() async throws -> OwnedTestTaskOutcome {
            guard let first else {
                throw OrdinaryEndCleanupError(
                    detail: "first End task was not created", paths: retained)
            }
            if let firstJoinFailure { throw firstJoinFailure }
            if firstJoined, let firstOutcome { return firstOutcome }
            do {
                let outcome = try await joinOwnedTestTask(
                    first, completion: firstCompletion, label: "first",
                    retainedPaths: retained)
                firstOutcome = outcome
                firstJoined = true
                return outcome
            } catch {
                firstJoinFailure = error
                throw error
            }
        }
        func joinSecond() async throws -> OwnedTestTaskOutcome {
            guard let second else {
                throw OrdinaryEndCleanupError(
                    detail: "second End task was not created", paths: retained)
            }
            if let secondJoinFailure { throw secondJoinFailure }
            if secondJoined, let secondOutcome { return secondOutcome }
            do {
                let outcome = try await joinOwnedTestTask(
                    second, completion: secondCompletion, label: "second",
                    retainedPaths: retained)
                secondOutcome = outcome
                secondJoined = true
                return outcome
            } catch {
                secondJoinFailure = error
                throw error
            }
        }
        func finish() async throws {
            if cleanupAttempted {
                if let cleanupFailure { throw cleanupFailure }
                return
            }
            cleanupAttempted = true
            do {
                await clearSeams()
                var joinFailure: (any Error)?
                if first != nil {
                    do { _ = try await joinFirst() }
                    catch { joinFailure = error }
                }
                if second != nil {
                    do { _ = try await joinSecond() }
                    catch { joinFailure = joinFailure ?? error }
                }
                if let joinFailure { throw joinFailure }
                try await child.completeOwnedCleanup()
                await fixture.shutdown()
            } catch {
                cleanupFailure = error
                throw error
            }
        }
        do {
            let terminal = try await fixture.create(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", child.script] + child.arguments,
                workingDirectory: child.directory.path,
                title: "shared intent race", harness: .shell))
            let record = try #require(
                try fixture.store.record(terminalID: terminal.id))
            try await child.awaitAcquisition()
            let originalRoute = try #require(
                try await fixture.directory.route(record.id))
            // Reserve the successor before the destructive intent. Its commit
            // must keep failing closed while the shared intent is unresolved.
            let review = fixture.directoryFixture.review(
                route: originalRoute, reason: .interrupted)
            try await fixture.directory.reserveRecovery(review)

            let host = fixture.host
            let terminalID = terminal.id
            await fixture.host.setManagedTerminateIntentBarrierForTesting {
                await entered.fire()
                await release.wait()
            }
            first = startOwnedTestTask(completion: firstCompletion) {
                try await host.terminate(terminalID)
            }
            guard await entered.wait() else {
                Issue.record("The first End did not reach the durable intent seam")
                try await finish()
                return
            }
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM attempt_end_intents") == 1)
            // The record-scoped End admission rejects this duplicate even before
            // its failing catalogue save; it must not erase the first intent.
            await fixture.host.setManagedTerminateIntentBarrierForTesting(nil)
            fixture.store.setSaveFaultForTesting { throw OrdinaryEndFixtureError.timeout }
            second = startOwnedTestTask(completion: secondCompletion) {
                try await host.terminate(terminalID)
            }
            let secondResult = try await joinSecond()
            #expect(secondResult == .failed(.terminalHostError),
                    "The duplicate End must fail before its catalogue save; got \(secondResult)")
            fixture.store.setSaveFaultForTesting(nil)
            // A caller-local save failure must not erase the other caller's
            // durable uncertainty.
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM attempt_end_intents") == 1)
            await release.open()
            let firstResult = try await joinFirst()
            #expect(firstResult == .failed(.terminalHostError),
                    "The first End must retain an unobserved end error; got \(firstResult)")
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM attempt_end_intents") == 1)
            #expect(try fixture.directoryFixture.scalarSQL("""
                SELECT counted FROM operations
                WHERE id = '\(review.id.uuidString)'
                """) == 0)
            #expect(try fixture.directoryFixture.scalarSQL("""
                SELECT counted FROM operations
                WHERE terminal_id = '\(terminal.id.rawValue.uuidString)'
                """) == 1)

            let target = HostedTerminalReference(
                host: HostReference(hostID: fixture.store.hostID, generation: UUID()),
                terminalID: TerminalSessionID())
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                try await fixture.directory.beginTargetImport(
                    operationID: review.id,
                    authorization: .reviewedRecovery(review), target: target)
            }
            let successor = HostRecordRoute(
                recordID: record.id, current: target,
                revision: originalRoute.revision + 1)
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                try await fixture.directory.commitRoute(
                    successor, operationID: review.id)
            }
            let sourceOperationID = try #require(
                try fixture.store.operationID(terminalID: terminal.id))
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                try await fixture.directory.recordAllocationOutcome(
                    id: sourceOperationID, outcome: .ended)
            }
            let secondReview = fixture.directoryFixture.review(
                route: originalRoute, reason: .interrupted)
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                try await fixture.directory.reserveRecovery(secondReview)
            }
            let plan = fixture.directoryFixture.upgradePlan(
                route: originalRoute, target: fixture.targetBuild)
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                try await fixture.directory.reserveUpgrade(plan)
            }
            #expect(try await fixture.directory.route(record.id) == originalRoute)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM reviews") == 1)

            // A new generation's catalogue reconcile preserves the original
            // attempt identity and uncertainty.
            let newGeneration = UUID()
            try fixture.store.reconcile(generation: newGeneration)
            let reconciled = try #require(try fixture.store.record(id: record.id))
            #expect(reconciled.terminal.process == .interrupted)
            #expect(reconciled.generation == record.generation)
            #expect(try fixture.store.processEndRecord(
                recordID: record.id, terminalID: terminal.id,
                host: HostReference(hostID: fixture.store.hostID,
                                    generation: record.generation))?.state == .intent)
            #expect(try fixture.directoryFixture.scalarSQL(
                "SELECT count(*) FROM attempt_end_intents") == 1)
            await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
                try await fixture.directory.reserveRecovery(secondReview)
            }
        } catch {
            do { try await finish() }
            catch { Issue.record("Shared-intent End/child cleanup was not verified: \(error)") }
            throw error
        }
        try await finish()
    }

    @Test func sameHostRestartReadOnlyRecoveryKeepsOriginalGeneration() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            let original = try #require(
                try fixture.store.record(terminalID: terminal.id))
            try await fixture.host.updateMetadata(
                terminal.id,
                metadata: SessionMetadata(customName: "restart retained",
                                          pinned: true))
            try await fixture.host.terminateForQuitAdmitted([terminal.id])
            let retained = try await fixture.waitForRetainedEnd(terminal.id)
            #expect(retained.generation == original.generation)
            #expect(retained.terminal.metadata?.customName == "restart retained")
            await fixture.host.shutdown()

            // A same-Host restart has a new executing generation. The original
            // attempt generation in the route and canonical cleanup receipt is
            // untouched.
            let newGeneration = UUID()
            let newLocal = LocalTerminalHost(
                configuration: HostConfiguration(runtimeBase: fixture.runtimeRoot))
            let newPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.build,
                reference: HostReference(hostID: fixture.store.hostID,
                                         generation: newGeneration),
                catalogueBase: fixture.base)
            let restarted = try PersistentTerminalHost(
                local: newLocal, store: fixture.store,
                generation: newGeneration, policy: newPolicy,
                recoveryValidator: { _, _ in })
            do {
                let peers = MultiplexedTerminalHost(
                    directory: fixture.directory,
                    catalogueBase: fixture.base) { _ in
                    throw HostLifecycleIssue.unavailable
                }
                let coordinator = HostRecordUpgradeCoordinator(
                    directory: fixture.directory, peers: peers,
                    catalogueBase: fixture.base)
                let recovered = try await coordinator.publishOrdinaryEndFact(
                    recordID: retained.id)
                #expect(recovered.terminal.host.generation == original.generation)
                #expect(recovered.terminal.host.generation != newGeneration)
                let route = try #require(
                    try await fixture.directory.route(retained.id))
                #expect(route.current.host.generation == original.generation)
                let review = try await fixture.review()
                #expect(review.attempts.first?.route.current.host.generation
                        == original.generation)
                #expect(review.attempts.first?.effectID == nil)
            } catch {
                await restarted.shutdown()
                throw error
            }
            await restarted.shutdown()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func endAndForgetRemovesOnlyTheExactOriginalPTYAndPlainEndKeepsItsRecord() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let first = try await fixture.create()
            let second = try await fixture.create()
            let firstRecordID = try #require(first.recordID)
            let review = try #require(try await fixture.host.reviewEndAndForget(first.id))
            #expect(review.route.revision == 1)
            #expect(review.route.current.terminalID == first.id)

            try await fixture.host.endAndForget(review)

            #expect(try fixture.store.record(terminalID: first.id) == nil)
            #expect(try await fixture.directory.route(firstRecordID) == nil)
            let firstLocal = await fixture.local.sessions()
            #expect(!firstLocal.contains { $0.id == first.id })
            let other = try #require(try fixture.store.record(terminalID: second.id))
            #expect(other.terminal.process.isLive)
            let secondLocal = await fixture.local.sessions()
            #expect(secondLocal.contains { $0.id == second.id })

            try await fixture.host.terminate(second.id)
            #expect(try fixture.store.record(terminalID: second.id) != nil)
            #expect(try await fixture.directory.route(other.id) != nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func endAndForgetSkipsTerminateWhenTheOriginalPTYExitsDuringReview() async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "sleep 2; exit 0"],
                workingDirectory: "/tmp", title: "natural exit", harness: .shell))
            let recordID = try #require(terminal.recordID)
            let review = try #require(try await fixture.host.reviewEndAndForget(terminal.id))
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let current = try fixture.store.record(terminalID: terminal.id),
                   case .exited = current.terminal.process,
                   try fixture.store.hasObservedProcessEnd(
                    recordID: recordID, terminalID: terminal.id,
                    host: review.route.current.host) {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }

            try await fixture.host.endAndForget(review)

            #expect(try fixture.store.record(terminalID: terminal.id) == nil)
            let local = await fixture.local.sessions()
            #expect(!local.contains { $0.id == terminal.id })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test(arguments: [false, true])
    func endAndForgetReplaysAtCrossStoreCommitBoundary(failCatalogue: Bool) async throws {
        let fixture = try await OrdinaryEndFixture.make()
        do {
            let terminal = try await fixture.create()
            let review = try #require(try await fixture.host.reviewEndAndForget(terminal.id))
            let trigger = """
                CREATE TEMP TRIGGER fail_delete BEFORE DELETE ON \(failCatalogue ? "records" : "routes")
                BEGIN SELECT RAISE(ABORT, 'injected delete failure'); END
                """
            if failCatalogue {
                try fixture.store.lock.withLock { try fixture.store.execute(trigger) }
            } else {
                try await fixture.directory.execute(trigger)
            }
            await #expect(throws: TerminalHostError.endAndForget(.endedNotCleared)) {
                try await fixture.host.endAndForget(review)
            }
            #expect(try fixture.store.record(terminalID: terminal.id) != nil)
            #expect(try fixture.store.pendingEndAndForget() == [review])
            #expect(try await fixture.directory.route(review.route.recordID) == (failCatalogue ? nil : review.route))
            #expect(try await fixture.review().attempts.count == (failCatalogue ? 0 : 1))

            await fixture.host.shutdown()
            let reopened = try SessionStore(directory: fixture.catalogueURL, managed: true)
            let reopenedDirectory = try fixture.directoryFixture.store()
            let generation = UUID()
            let policy = ManagedHostPolicy(directory: reopenedDirectory, build: fixture.build,
                reference: HostReference(hostID: reopened.hostID, generation: generation),
                catalogueBase: fixture.base)
            let restarted = try PersistentTerminalHost(local: LocalTerminalHost(),
                store: reopened, generation: generation, policy: policy)
            do {
                try await restarted.replayEndAndForget()
                #expect((try reopened.record(terminalID: terminal.id) == nil) == failCatalogue)
                #expect(try reopened.pendingEndAndForget().isEmpty)
            } catch {
                await restarted.shutdown()
                throw error
            }
            await restarted.shutdown()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    private enum ExitTiming: Sendable { case beforeEnd, duringIntent, afterSubmission }

    @Test(arguments: [ExitTiming.beforeEnd, .duringIntent, .afterSubmission])
    private func endAndForgetUsesOwnerExitBeforeCatalogueCallback(timing: ExitTiming) async throws {
        let fixture = try await OrdinaryEndFixture.make()
        let finish = fixture.base.appendingPathComponent("exit-now")
        @Sendable func releaseAndWait(_ id: TerminalSessionID) async throws {
            try Data().write(to: finish)
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if await fixture.local.sourceEndLiveStateIfPresent(id)?.processEndObserved == true {
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw OrdinaryEndFixtureError.timeout
        }
        do {
            let terminal = try await fixture.create(TerminalLaunchSpec(executable: "/bin/sh",
                arguments: ["-c", "while [ ! -f \"$1\" ]; do /bin/sleep 0.02; done", "sh", finish.path],
                workingDirectory: "/tmp", title: "owner exit", harness: .shell))
            let review = try #require(try await fixture.host.reviewEndAndForget(terminal.id))
            await fixture.host.quiesceObservationWritersForTesting()
            if timing == .duringIntent {
                await fixture.host.setManagedTerminateIntentBarrierForTesting {
                    do { try await releaseAndWait(terminal.id) }
                    catch { Issue.record("The controlled child did not exit: \(error)") }
                }
            } else if timing == .beforeEnd {
                try await releaseAndWait(terminal.id)
            }
            #expect(try fixture.store.record(terminalID: terminal.id)?.terminal.process == .running)
            try await fixture.host.endAndForget(review)
            #expect(try fixture.store.record(terminalID: terminal.id) == nil)
            #expect(try await fixture.directory.route(review.route.recordID) == nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func endAndForgetUncertainExitKeepsTheRecordAndUnresolvedCleanup() async throws {
        let (fixture, child) = try await makeOrdinaryHandoffFixture()
        func finish() async throws {
            try await child.completeOwnedCleanup()
            await fixture.shutdown()
        }
        do {
            let terminal = try await fixture.create(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", child.script] + child.arguments,
                workingDirectory: child.directory.path,
                title: "uncertain end and forget", harness: .shell))
            let record = try #require(try fixture.store.record(terminalID: terminal.id))
            let cleanupHost = HostReference(
                hostID: fixture.store.hostID, generation: record.generation)
            try await child.awaitAcquisition()
            let review = try #require(try await fixture.host.reviewEndAndForget(terminal.id))

            await #expect(throws: TerminalHostError.endAndForget(.exitUnconfirmed)) {
                try await fixture.host.endAndForget(review)
            }

            let retained = try #require(try fixture.store.record(terminalID: terminal.id))
            #expect(retained.terminal.process == .terminating)
            #expect(retained.terminal.process.isLive)
            #expect(try fixture.store.attemptCleanup(
                recordID: record.id, terminalID: terminal.id,
                host: cleanupHost) == .unconfirmed)
            #expect(try await fixture.directory.route(record.id) == review.route)
        } catch {
            do { try await finish() }
            catch { Issue.record("Owned uncertain-exit cleanup was not verified: \(error)") }
            throw error
        }
        try await finish()
    }
}
#endif
