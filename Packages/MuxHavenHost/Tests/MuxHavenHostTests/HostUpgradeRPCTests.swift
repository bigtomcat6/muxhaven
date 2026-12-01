#if canImport(Darwin)
import Foundation
import Testing
import CSQLite
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

private enum UpgradeFixtureError: Error {
    case missingValue(String)
    case unexpectedResponse
    case timedOut
    case inconclusiveOwnedCleanup(String)
}

private func lifecycleIssue(_ error: any Error) -> HostLifecycleIssue? {
    if let issue = error as? HostLifecycleIssue { return issue }
    guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
    return HostLifecycleIssue(rawValue: raw)
}

private func throwsIssue(_ issue: HostLifecycleIssue,
                         _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch {
        return lifecycleIssue(error) == issue
    }
}

private func upgradeMaintenancePublication(
    _ runtime: HostRuntimeRecord
) throws -> HostMaintenancePublicationIdentity {
    try HostMaintenancePublicationIdentity(
        build: runtime.key, namespace: runtime.namespace,
        bundleRelativePath: runtime.bundleRelativePath,
        entries: [
            try .init(path: "", device: 1, inode: 2, linkCount: 1,
                      mode: 0o40700, size: 0, modifiedSeconds: 1,
                      modifiedNanoseconds: 0),
        ])
}

/// Bounded test signal used by the controlled Host-service exit callback. It is
/// a lock-protected flag so the callback never blocks the server reply path.
private final class SignalFlag: @unchecked Sendable {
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

/// Counts real destruction submissions at the Local boundary. A test that
/// launches two owner callers asserts exactly one PTY/cleanup submission rather
/// than inferring one from equal return values.
private final class UpgradeSubmissionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var ptys = 0
    private var cleanups = 0

    func ptySubmitted() {
        lock.lock(); ptys += 1; lock.unlock()
    }

    func cleanupSubmitted() {
        lock.lock(); cleanups += 1; lock.unlock()
    }

    var ptyCount: Int {
        lock.lock(); defer { lock.unlock() }
        return ptys
    }

    var cleanupCount: Int {
        lock.lock(); defer { lock.unlock() }
        return cleanups
    }
}

private func waitForUpgradeJoin(
    _ host: PersistentTerminalHost,
    endJoins: Int? = nil,
    importJoins: Int? = nil,
    timeout: Duration = .seconds(3)
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        let counts = await host.upgradeFlightCountsForTesting()
        if (endJoins == nil || counts.endJoins >= endJoins!),
           (importJoins == nil || counts.importJoins >= importJoins!) {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    let counts = await host.upgradeFlightCountsForTesting()
    return (endJoins == nil || counts.endJoins >= endJoins!)
        && (importJoins == nil || counts.importJoins >= importJoins!)
}

private func waitForSignal(_ flag: SignalFlag,
                           timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if flag.isFired { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return flag.isFired
}

/// Advance the durable reviewed-context counter without altering metadata or
/// restoration. This models a root/session/configuration change that happens
/// after a review but before its destructive admission.
private func bumpSourceContextRevision(_ fixture: UpgradeFixture,
                                       recordID: SessionRecordID) throws {
    let directory = try HostServicePaths.managedCatalogueDirectory(
        namespace: HostDeploymentNamespace.production, build: fixture.sourceBuild,
        base: fixture.base)
    let url = directory.appendingPathComponent("sessions.sqlite")
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else {
        throw UpgradeFixtureError.missingValue("source catalogue")
    }
    defer { sqlite3_close(database) }
    let sql = "UPDATE records SET context_revision = context_revision + 1 WHERE id = ?"
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else {
        throw UpgradeFixtureError.missingValue("context revision statement")
    }
    defer { sqlite3_finalize(statement) }
    guard recordID.rawValue.uuidString.withCString({
        sqlite3_bind_text(statement, 1, $0, -1,
                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }) == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else {
        throw UpgradeFixtureError.missingValue("context revision update")
    }
}

/// Execute controlled SQL against the source catalogue through a separate
/// SQLite connection. It models a real storage fault without a production test
/// hook. Callers must restore any structural change before shutting the fixture
/// down.
private func executeSourceSQL(_ fixture: UpgradeFixture, _ sql: String) throws {
    let directory = try HostServicePaths.managedCatalogueDirectory(
        namespace: HostDeploymentNamespace.production, build: fixture.sourceBuild,
        base: fixture.base)
    let url = directory.appendingPathComponent("sessions.sqlite")
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else {
        throw UpgradeFixtureError.missingValue("source catalogue")
    }
    defer { sqlite3_close(database) }
    sqlite3_busy_timeout(database, 1_000)
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw UpgradeFixtureError.missingValue("source catalogue SQL")
    }
}

/// Write one valid-layout owner-provenance row. The identity fields are explicit
/// so a matrix cell can name exactly one wrong record, Host or generation.
private func writeProcessEndProvenance(
    _ fixture: UpgradeFixture,
    terminalID: TerminalSessionID,
    recordID: SessionRecordID,
    hostID: UUID,
    generation: UUID,
    state: String = "observed"
) throws {
    try executeSourceSQL(fixture, """
        INSERT OR REPLACE INTO process_end_records(
            terminal_id, record_id, host_id, generation, state, updated)
        VALUES('\(terminalID.rawValue.uuidString)',
               '\(recordID.rawValue.uuidString)',
               '\(hostID.uuidString)',
               '\(generation.uuidString)', '\(state)', 0);
        """)
}

/// Send the real HostedTerminal status path a v2 launch and validated bridge
/// snapshot. The terminal queue accepts the binding before the throttled Local
/// publication can reach the catalogue, which is the production gap under test.
private func sendVerifiedOpenCodeBinding(_ fixture: UpgradeFixture,
                                         terminalID: TerminalSessionID,
                                         sessionID: HarnessSessionID,
                                         launchDirectory: String? = nil,
                                         dataHome: String? = nil,
                                         bridgeID: UUID = UUID()) async throws {
    guard let socket = await fixture.sourceLocal.statusIngressSocketForTesting() else {
        throw UpgradeFixtureError.missingValue("status ingress socket")
    }
    let live = try await fixture.sourceLocal.liveSessionForTesting(terminalID)
    var context = OpenCodeLaunchContext(
        workingDirectory: launchDirectory ?? live.workingDirectory,
        home: "/private/tmp",
        dataHome: dataHome ?? "/private/tmp/data",
        configHome: "/private/tmp/config")
    context.profile = .v2_1_4
    context.reportedVersion = "2.2.0"
    context.bridgeID = bridgeID
    try StatusIngressClient.send(.init(
        terminalID: terminalID, source: .shellIntegration,
        payload: JSONEncoder().encode(ShellIntegrationEvent.openCodeStartV2(context: context))),
        to: socket, timeout: .milliseconds(250))
    var report = OpenCodeBridgeSnapshot(
        bridgeID: bridgeID, sequence: 1, selectionGeneration: 1,
        selectedSessionID: sessionID.rawValue, rootSessionID: sessionID.rawValue,
        activity: .working, complete: true,
        sessions: [.init(id: sessionID.rawValue)], sdk: "v2", revision: 2)
    report.providerVersion = "2.2.0"
    try StatusIngressClient.send(.init(
        terminalID: terminalID, source: .openCodePlugin,
        payload: JSONEncoder().encode(report)),
        to: socket, timeout: .milliseconds(250))
}

private func waitForLiveBinding(_ fixture: UpgradeFixture,
                                terminalID: TerminalSessionID,
                                sessionID: HarnessSessionID,
                                timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let live = try? await fixture.sourceLocal.liveSessionForTesting(terminalID),
           live.harnessSessionID == sessionID,
           live.openCodeResume?.sessionID == sessionID {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// A production status snapshot that binds a newly verified OpenCode session.
/// The complete binding is written together, as `HostedTerminal.statusChanged`
/// does, so the recovery target and the current harness identity agree.
private func applyVerifiedOpenCodeBinding(_ fixture: UpgradeFixture,
                                          terminalID: TerminalSessionID,
                                          sessionID: HarnessSessionID) async throws {
    try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminalID,
                                          sessionID: sessionID)
    guard await waitForLiveBinding(fixture, terminalID: terminalID, sessionID: sessionID) else {
        throw UpgradeFixtureError.timedOut
    }
}

/// Deliver a real shell-integration exit and wait for both the terminal owner
/// and the persistent publication consumer, without assuming a throttle delay.
private func publishOpenCodeExit(_ fixture: UpgradeFixture,
                                 terminalID: TerminalSessionID,
                                 recordID: SessionRecordID) async throws {
    let socket = try #require(await fixture.sourceLocal.statusIngressSocketForTesting())
    try StatusIngressClient.send(.init(
        terminalID: terminalID, source: .shellIntegration,
        payload: JSONEncoder().encode(ShellIntegrationEvent.end(.opencode, exitStatus: 0))),
        to: socket, timeout: .milliseconds(250))
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
        let live = try await fixture.sourceLocal.liveSessionForTesting(terminalID)
        if live.recoveryHarness == .shell, live.activity?.ended == true,
           try fixture.sourceStore.record(id: recordID)?.terminal.activity?.ended == true {
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw UpgradeFixtureError.timedOut
}

/// The legacy monitor has no ephemeral bridge attribution, so its live and
/// durable resume descriptors match at the projection boundary under test.
private func applyVerifiedLegacyOpenCodeBinding(_ fixture: UpgradeFixture,
                                                terminalID: TerminalSessionID) async throws {
    let socket = try #require(await fixture.sourceLocal.statusIngressSocketForTesting())
    let context = OpenCodeLaunchContext(workingDirectory: OpenCodeProtocolFixture.directory,
                                        home: fixture.base.path)
    try StatusIngressClient.send(.init(
        terminalID: terminalID, source: .shellIntegration,
        payload: JSONEncoder().encode(ShellIntegrationEvent.openCodeStart(port: 12130,
                                                                          context: context))),
        to: socket, timeout: .milliseconds(250))
    guard await waitForLiveBinding(fixture, terminalID: terminalID,
                                   sessionID: HarnessSessionID("ses-fixture-1")) else {
        throw UpgradeFixtureError.timedOut
    }
}

private func waitForStoredBinding(_ fixture: UpgradeFixture,
                                  recordID: SessionRecordID,
                                  above revision: UInt64,
                                  sessionID: HarnessSessionID,
                                  timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let stored = try? fixture.sourceStore.record(id: recordID),
           let current = try? fixture.sourceStore.upgradeContextRevision(recordID: recordID),
           current > revision,
           stored.terminal.harnessSessionID == sessionID,
           stored.terminal.openCodeResume?.sessionID == sessionID {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// Install an owned OpenCode lease whose cleanup is admitted by the source-end
/// permit. The synthetic server is a real local process; its endpoint readiness
/// or interrupt response can be held to open the exact registry submission gap.
private func installOpenCodeCleanupLease(_ service: OpenCodeServiceFixture,
                                         fixture: UpgradeFixture,
                                         terminal: TerminalSessionID,
                                         survivor: Bool,
                                         bindLease: Bool = true) async throws {
    let registry = try #require(await fixture.sourceLocal.openCodeServicesForTesting())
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
    func bind(_ ticket: OpenCodeServiceTicket, pid: Int32) async throws {
        _ = try await registry.bind(ticket, process: .init(pid: pid, startedSeconds: 1,
                                                          startedMicroseconds: 1))
    }
    func observe(_ ticket: OpenCodeServiceTicket, root: String) async {
        var report = OpenCodeBridgeSnapshot(
            bridgeID: ticket.launch.bridgeID, sequence: 1, selectionGeneration: 1,
            selectedSessionID: root, rootSessionID: root, activity: .working,
            complete: true, sessions: [.init(id: root)], activeSessionIDs: [root],
            sdk: "v2", revision: 3)
        report.providerVersion = "2.2.0"
        report.nativeTabs = .init(
            layoutGeneration: 1, enabled: true, route: .session(.init(root)),
            tabs: [.init(sessionID: .init(root), title: "fixture", active: true,
                         busy: true, attention: false)],
            canCreate: true, canReopen: false, complete: true)
        report.tabAttention = .init(
            scopeGeneration: 1, rootSessionIDs: [root],
            sessions: [.init(id: root)], requests: [], complete: true)
        await registry.observe(ticket: ticket, report: report, at: .now)
    }
    let ending = try await registry.reserve(
        requestID: UUID(), acquire: acquire(terminal), snapshot: snapshot, at: .now)
    if bindLease {
        try await bind(ending, pid: 125)
        await observe(ending, root: "source-work")
    }
    if survivor {
        let other = try await registry.reserve(
            requestID: UUID(), acquire: acquire(TerminalSessionID()), snapshot: snapshot, at: .now)
        try await bind(other, pid: 126)
        await observe(other, root: "survivor-work")
    }
}

private func waitForServiceEvent(_ service: OpenCodeServiceFixture, prefix: String,
                                 timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if (try? service.events().contains(where: { $0.hasPrefix(prefix) })) == true {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private func waitForEndingOperation(_ registry: OpenCodeServiceRegistry,
                                    timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await registry.hasEndingOperationForTesting() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private func releaseServiceHold(_ service: OpenCodeServiceFixture, named name: String) throws {
    try Data().write(to: service.root.appendingPathComponent(name))
}

/// Drive the real bounded Local ended-record cache past the retained limit while
/// leaving the durable catalogue intact. Fixture-owned because each pressure
/// child needs exact observation/completion before eviction; see
/// `UpgradeFixture.evictEndedTerminalFromRuntimeCache`.
private func holdTerminationSpec(_ fixture: UpgradeFixture,
                                 name: String) throws -> TerminalLaunchSpec {
    let executable = fixture.base.appendingPathComponent("hold-\(name).sh")
    try Data("#!/bin/sh\ntrap '' HUP TERM\nwhile :; do /bin/sleep 1; done\n".utf8)
        .write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                          ofItemAtPath: executable.path)
    return TerminalLaunchSpec(executable: executable.path, arguments: [],
                              workingDirectory: "/tmp", title: "holding", harness: .shell)
}

private struct HoldingChildControl {
    let root: URL
    let ready: URL
    let release: URL
    let released: URL
    let spec: TerminalLaunchSpec
}

/// A controlled child that ignores HUP/TERM, reports readiness, and exits only
/// when its release file appears. The signal-ignoring window is bounded by an
/// internal alarm, and the test releases it before retained cleanup completes.
private func makeHoldingChild(named name: String) throws -> HoldingChildControl {
    let root = URL(fileURLWithPath: "/private/tmp/mh-up-fix3-" + name + "-"
        + UUID().uuidString.prefix(8))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let ready = root.appendingPathComponent("ready")
    let release = root.appendingPathComponent("release")
    let released = root.appendingPathComponent("released")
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
    let spec = TerminalLaunchSpec(
        executable: "/usr/bin/perl",
        arguments: ["-e", script, ready.path, release.path, released.path],
        workingDirectory: "/tmp", title: name, harness: .shell)
    return HoldingChildControl(root: root, ready: ready, release: release,
                               released: released, spec: spec)
}

private func waitForHoldingChildFile(_ url: URL,
                                     timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !FileManager.default.fileExists(atPath: url.path), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
    return FileManager.default.fileExists(atPath: url.path)
}

private func releaseHoldingChild(_ child: HoldingChildControl) async -> Bool {
    FileManager.default.createFile(atPath: child.release.path, contents: Data())
    return await waitForHoldingChildFile(child.released)
}

private func installUnconfirmedOpenCodeCleanup(_ service: OpenCodeServiceFixture,
                                               fixture: UpgradeFixture,
                                               terminal: TerminalSessionID) async throws {
    let registry = try #require(await fixture.sourceLocal.openCodeServicesForTesting())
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
        requestID: UUID(), acquire: acquire(TerminalSessionID()), snapshot: snapshot, at: .now)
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
    report.tabAttention = .init(scopeGeneration: 1, rootSessionIDs: ["first"],
                                sessions: [.init(id: "first")], requests: [],
                                complete: true)
    await registry.observe(ticket: ending, report: report, at: .now)
}

/// Two real managed Hosts over one temporary Host directory. The source and
/// target catalogues live below a private temporary root so a reviewed recovery
/// can be corroborated by a read-only source catalogue without personal paths.
/// The unchecked conformance is the fixture boundary: mutable fixture state
/// belongs to the single serialized test task; child tasks receive only Sendable
/// owner references, and the failure-only retention list is lock-owned.
private final class UpgradeFixture: @unchecked Sendable {
    /// Fixture-owned barrier. It records that the production path reached the
    /// seam and is always releasable from teardown, including after an early
    /// assertion failure. Waiting is independent of task cancellation so a
    /// cancelled caller can still be held at a deterministic boundary.
    final class Gate: @unchecked Sendable {
        let reached = SignalFlag()
        private let lock = NSLock()
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            reached.fire()
            await withCheckedContinuation { continuation in
                lock.lock()
                if released {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(continuation)
                lock.unlock()
            }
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

    /// A controlled, independently owned import submission used only to model
    /// the RPC dispatch gap before the Host import flight exists. It is NOT a
    /// production socket-scheduler reproduction: the real owner call is held at
    /// a fixture gate before entry, then released to run the actual Host import.
    /// The task remains in fixture ownership in every retention path.
    final class ControlledImportHandoff: @unchecked Sendable {
        let submitted = SignalFlag()
        let completed = SignalFlag()
        private let gate: Gate
        private let lock = NSLock()
        private var status: HostUpgradeStatus?
        private var task: Task<HostUpgradeStatus, any Error>?
        init(gate: Gate) { self.gate = gate }

        func install(_ task: Task<HostUpgradeStatus, any Error>) { self.task = task }

        func record(_ status: HostUpgradeStatus) {
            lock.lock(); self.status = status; lock.unlock()
        }

        var recordedStatusForTesting: HostUpgradeStatus? {
            lock.lock(); defer { lock.unlock() }; return status
        }

        func release() { gate.release() }

        func cancel() { task?.cancel() }

        func waitForResult() async throws -> HostUpgradeStatus {
            guard let task else { throw UpgradeFixtureError.unexpectedResponse }
            return try await task.value
        }
    }

    /// Retains the actual fixture (owners and paths) when a positive child join
    /// cannot be concluded. A Boolean or path string would not keep Local alive.
    private final class Retention: @unchecked Sendable {
        private let lock = NSLock()
        private var fixtures: [UpgradeFixture] = []

        func retain(_ fixture: UpgradeFixture) {
            lock.lock(); fixtures.append(fixture); lock.unlock()
        }

        func release(_ fixture: UpgradeFixture) {
            lock.lock(); fixtures.removeAll { $0 === fixture }; lock.unlock()
        }
    }
    private static let failedRetention = Retention()

    let base: URL
    let runtimeRoot: URL
    let directoryRoot: HostDirectoryFixture
    let namespace = HostDeploymentNamespace.production
    let directory: HostDirectoryStore
    let sourceBuild: HostBuildKey
    let targetBuild: HostBuildKey
    let sourceRuntime: HostRuntimeRecord
    let targetRuntime: HostRuntimeRecord
    let sourceStore: SessionStore
    let targetStore: SessionStore
    let sourceGeneration: UUID
    let targetGeneration: UUID
    let sourcePolicy: ManagedHostPolicy
    let targetPolicy: ManagedHostPolicy
    var sourceLocal: LocalTerminalHost
    var targetLocal: LocalTerminalHost
    let sourceHost: PersistentTerminalHost
    var targetHost: PersistentTerminalHost
    let sourcePaths: HostServicePaths
    let targetPaths: HostServicePaths
    private var sourceServer: HostRPCServer?
    private var targetServer: HostRPCServer?
    private(set) var sourceClient: RemoteTerminalHost?
    private(set) var targetClient: RemoteTerminalHost?
    /// Fixture-owned gates and registered owner callers. Teardown releases every
    /// gate, joins every registered caller, then joins owner flights before it
    /// touches a controlled child or a path.
    private var gates: [Gate] = []
    private var ownedCalls: [(done: SignalFlag, join: @Sendable () async -> Void)] = []
    private var finished = false
    private var retainPaths = false
    /// Bounded fixture-child join. A retention regression shortens this so the
    /// actual inconclusive join is observed without waiting the production
    /// twelve-second bound.
    var childJoinTimeout: Duration = .seconds(12)
    /// A regression that intentionally exercises the retention path records the
    /// inconclusive join itself; it must not add a second synthetic issue.
    var allowsInconclusiveTeardownForTesting = false
    /// Evidence from the last teardown: the real unresolved ids returned by the
    /// Local child join. Paths are deleted only when this is empty.
    private(set) var teardownUnresolvedChildren: [TerminalSessionID] = []
    private(set) var teardownChildJoinConclusive = false
    /// Every controlled child id observed for a Local, and the subset for which
    /// a positive owner-observed reap join was actually concluded. Teardown may
    /// accept a Local that already released its handle table only when the exact
    /// observed set is contained in that positive join record. A receipt, phase,
    /// empty table, or a bare unresolved count is not a substitute.
    private var observedLocalChildren: [ObjectIdentifier: Set<TerminalSessionID>] = [:]
    private var completedLocalChildren: [ObjectIdentifier: Set<TerminalSessionID>] = [:]
    /// Set when an RPC create request fails or its connection drops before the
    /// fixture can prove the Host's independent create task completed. Server
    /// stop does not join that task, so teardown must retain the actual
    /// Host/Local/child owners and paths rather than release a handle table
    /// beneath a possible late admission.
    private var hasUnprovenRPCProducer = false
    /// RPC import failures that did not produce a typed server result are
    /// ambiguous: the request may still be scheduled in server dispatch before
    /// `PersistentTerminalHost.importForUpgrade` registers its import flight.
    /// The operation is removed only by an affirmative controlled completion
    /// with its exact target child positively reaped; empty flight/child tables
    /// never clear it.
    private var unprovenRPCImportOperations: Set<UUID> = []
    /// Controlled fixture submissions held before their real Host import entry.
    /// They remain strongly owned here until completion, including across a
    /// retained teardown and retry.
    private var controlledImportHandoffs: [ControlledImportHandoff] = []
    /// Exact terminal ids observed immediately before a positive child join. This
    /// is fixture evidence, not a substitute for the reap acknowledgement.
    private(set) var preShutdownJoinedChildren: [TerminalSessionID] = []
    /// Strong ownership for a standalone or restart Host whose pre-shutdown
    /// child join was inconclusive. Keeping the Host keeps its Local and handles
    /// alive. Normal and retained teardown visit this list, never merely retain
    /// it as an unvisited stash.
    private var retainedLossHosts: [PersistentTerminalHost] = []
    /// Every standalone Host is registered immediately after construction so the
    /// outer fixture error path owns it before any suspension, throwing read or
    /// child spawn can abort the test body.
    private var standaloneHosts: [PersistentTerminalHost] = []
    /// Set only by the explicit retained-fixture retry. Normal teardown never
    /// converts a retained failure into path deletion merely because a later
    /// attempt happened to find empty tables.
    private var allowsRetentionRelease = false

    private static let recoveryValidator: @Sendable (OpenCodeResumeContext, OpenCodeConfigurationReference?) async throws -> Void = { _, _ in }

    private init(base: URL, runtimeRoot: URL, directoryRoot: HostDirectoryFixture, directory: HostDirectoryStore,
                 sourceBuild: HostBuildKey, targetBuild: HostBuildKey,
                 sourceRuntime: HostRuntimeRecord, targetRuntime: HostRuntimeRecord,
                 sourceStore: SessionStore, targetStore: SessionStore,
                 sourceGeneration: UUID, targetGeneration: UUID,
                 sourcePolicy: ManagedHostPolicy, targetPolicy: ManagedHostPolicy,
                 sourceLocal: LocalTerminalHost, targetLocal: LocalTerminalHost,
                 sourceHost: PersistentTerminalHost, targetHost: PersistentTerminalHost,
                 sourcePaths: HostServicePaths, targetPaths: HostServicePaths) {
        self.base = base
        self.runtimeRoot = runtimeRoot
        self.directoryRoot = directoryRoot
        self.directory = directory
        self.sourceBuild = sourceBuild
        self.targetBuild = targetBuild
        self.sourceRuntime = sourceRuntime
        self.targetRuntime = targetRuntime
        self.sourceStore = sourceStore
        self.targetStore = targetStore
        self.sourceGeneration = sourceGeneration
        self.targetGeneration = targetGeneration
        self.sourcePolicy = sourcePolicy
        self.targetPolicy = targetPolicy
        self.sourceLocal = sourceLocal
        self.targetLocal = targetLocal
        self.sourceHost = sourceHost
        self.targetHost = targetHost
        self.sourcePaths = sourcePaths
        self.targetPaths = targetPaths
    }

    static func make(monitorSession: URLSession = .shared) async throws -> UpgradeFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-upgrade-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // The private Host runtime socket path must stay below `sun_path`. Use a
        // short local root; the catalogue fixture keeps its longer temporary path.
        let runtimeRoot = URL(fileURLWithPath: "/private/tmp/mh-up-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let directoryRoot = try HostDirectoryFixture(namespace: HostDeploymentNamespace.production)
        do {
            let sourceBuild = try directoryRoot.key()
            let targetBuild = try directoryRoot.key()
            let sourceCatalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: sourceBuild, base: base)
            let targetCatalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: targetBuild, base: base)
            let sourceStore = try SessionStore(directory: sourceCatalogue, managed: true,
                                               namespace: HostDeploymentNamespace.production)
            let targetStore = try SessionStore(directory: targetCatalogue, managed: true,
                                               namespace: HostDeploymentNamespace.production)
            let sourceRuntime = directoryRoot.runtime(key: sourceBuild, hostID: sourceStore.hostID)
            let targetRuntime = directoryRoot.runtime(key: targetBuild, hostID: targetStore.hostID)
            let directory = try directoryRoot.store()
            try await directory.register(sourceRuntime)
            try await directory.register(targetRuntime)
            try await directory.activate(sourceBuild, order: directoryRoot.order(),
                                          expectedRevision: 0, explicit: true)
            let sourceGeneration = UUID()
            let targetGeneration = UUID()
            let sourcePolicy = ManagedHostPolicy(directory: directory, build: sourceBuild,
                                                 reference: HostReference(hostID: sourceStore.hostID,
                                                                          generation: sourceGeneration),
                                                 catalogueBase: base)
            let targetPolicy = ManagedHostPolicy(directory: directory, build: targetBuild,
                                                 reference: HostReference(hostID: targetStore.hostID,
                                                                          generation: targetGeneration),
                                                 catalogueBase: base)
            let sourceLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: runtimeRoot), monitorSession: monitorSession)
            let targetLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: runtimeRoot))
            let sourceHost = try PersistentTerminalHost(
                local: sourceLocal, store: sourceStore, generation: sourceGeneration,
                policy: sourcePolicy, recoveryValidator: recoveryValidator)
            let targetHost = try PersistentTerminalHost(
                local: targetLocal, store: targetStore, generation: targetGeneration,
                policy: targetPolicy, recoveryValidator: recoveryValidator)
            let sourcePaths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: sourceBuild,
                base: URL(fileURLWithPath: "/private/tmp"))
            let targetPaths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: targetBuild,
                base: URL(fileURLWithPath: "/private/tmp"))
            return UpgradeFixture(
                base: base, runtimeRoot: runtimeRoot, directoryRoot: directoryRoot, directory: directory,
                sourceBuild: sourceBuild, targetBuild: targetBuild,
                sourceRuntime: sourceRuntime, targetRuntime: targetRuntime,
                sourceStore: sourceStore, targetStore: targetStore,
                sourceGeneration: sourceGeneration, targetGeneration: targetGeneration,
                sourcePolicy: sourcePolicy, targetPolicy: targetPolicy,
                sourceLocal: sourceLocal, targetLocal: targetLocal,
                sourceHost: sourceHost, targetHost: targetHost,
                sourcePaths: sourcePaths, targetPaths: targetPaths)
        } catch {
            directoryRoot.remove()
            try? FileManager.default.removeItem(at: runtimeRoot)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    var sourceReference: HostReference {
        HostReference(hostID: sourceRuntime.hostID, generation: sourceGeneration)
    }

    var targetReference: HostReference {
        HostReference(hostID: targetRuntime.hostID, generation: targetGeneration)
    }

    func createSourceTerminal(_ spec: TerminalLaunchSpec? = nil) async throws -> TerminalSession {
        let value = spec ?? TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
                                               title: "source fixture", harness: .shell)
        do {
            let terminal = try await sourceHost.create(value, operationID: UUID())
            await observeLocalChildren(sourceLocal)
            return terminal
        } catch {
            await observeLocalChildren(sourceLocal)
            throw error
        }
    }

    /// Extend exact child ownership coverage at a fixture-controlled admission
    /// point. Ids are observed while the Local still owns its handle table; the
    /// per-child completion record is deliberately separate.
    private func observeLocalChildren(_ local: LocalTerminalHost) async {
        let ids = Set(await local.sessions().map(\.id))
        observedLocalChildren[ObjectIdentifier(local), default: []].formUnion(ids)
    }

    /// Controlled create through an owning Host. The new exact id is observed
    /// before the caller can throw, suspend or release Local handles.
    @discardableResult
    func create(_ host: PersistentTerminalHost,
                _ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        do {
            let terminal = try await host.create(spec, operationID: UUID())
            await observeLocalChildren(await host.local)
            return terminal
        } catch {
            await observeLocalChildren(await host.local)
            throw error
        }
    }

    /// Direct Local creation with no owning Host catalogue record. The stale
    /// coverage regression uses this to prove a later child is observed before
    /// an unrecorded handle-table release.
    @discardableResult
    func createDirectly(_ local: LocalTerminalHost,
                        _ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        do {
            let terminal = try await local.create(spec)
            await observeLocalChildren(local)
            return terminal
        } catch {
            await observeLocalChildren(local)
            throw error
        }
    }

    /// Import into an owning target Host with observation on both the committed
    /// and post-admission error paths, so a spawn cannot disappear unobserved.
    @discardableResult
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          on host: PersistentTerminalHost,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        do {
            let status = try await host.importForUpgrade(authorization,
                                                         operationID: operationID)
            await observeLocalChildren(await host.local)
            return status
        } catch {
            await observeLocalChildren(await host.local)
            throw error
        }
    }

    /// RPC create passes through the same fixture observation boundary as a
    /// direct create. The Host owns an independent create task and server stop
    /// does not join it, so a failed/disconnected request marks the producer
    /// unproven; teardown then retains the actual owners and paths.
    @discardableResult
    func createThroughRPC(_ client: RemoteTerminalHost,
                          on host: PersistentTerminalHost,
                          _ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        do {
            let terminal = try await client.create(spec)
            await observeLocalChildren(await host.local)
            return terminal
        } catch {
            await observeLocalChildren(await host.local)
            hasUnprovenRPCProducer = true
            throw error
        }
    }

    /// RPC import is an owner-tracked flight that teardown joins. Observe the
    /// target Local on committed and error exits so a successful spawn does not
    /// disappear from exact child coverage. A non-lifecycle failure may be a
    /// transport/dispatch error before the Host flight exists, so the exact
    /// operation stays ambiguous until a controlled completion proves otherwise.
    @discardableResult
    func importThroughRPC(_ client: RemoteTerminalHost,
                          on host: PersistentTerminalHost,
                          _ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        do {
            let status = try await client.importForUpgrade(authorization,
                                                           operationID: operationID)
            await observeLocalChildren(await host.local)
            return status
        } catch {
            if lifecycleIssue(error) == nil {
                unprovenRPCImportOperations.insert(operationID)
            }
            await observeLocalChildren(await host.local)
            throw error
        }
    }

    /// Submit a controlled import handoff that is independently owned here and
    /// cannot enter the real Host until the test releases its gate. The
    /// post-gate call is the actual `PersistentTerminalHost.importForUpgrade`,
    /// not a stub: the only controlled part is the pre-entry dispatch delay.
    func submitControlledImportHandoff(
        on host: PersistentTerminalHost,
        authorization: HostRecreateAuthorization,
        operationID: UUID
    ) -> ControlledImportHandoff {
        let gate = Gate()
        gates.append(gate)
        let handoff = ControlledImportHandoff(gate: gate)
        let task = Task { () throws -> HostUpgradeStatus in
            defer { handoff.completed.fire() }
            handoff.submitted.fire()
            await gate.wait()
            try Task.checkCancellation()
            let status = try await host.importForUpgrade(authorization,
                                                         operationID: operationID)
            handoff.record(status)
            return status
        }
        handoff.install(task)
        controlledImportHandoffs.append(handoff)
        return handoff
    }

    /// Resolve the exact ambiguous RPC-import operation only after the
    /// controlled handoff returned a committed import, its target is still in
    /// the Local table, and that exact child has a positive owner-observed reap.
    /// This is not a flag reset from empty tables or zero flights.
    @discardableResult
    func resolveControlledImportSubmission(
        _ handoff: ControlledImportHandoff,
        operationID: UUID,
        expectedTarget: TerminalSessionID,
        on local: LocalTerminalHost
    ) async throws -> HostUpgradeStatus {
        let status = try await handoff.waitForResult()
        guard status.phase == .committed,
              let target = status.target,
              target.terminalID == expectedTarget else {
            throw UpgradeFixtureError.unexpectedResponse
        }
        guard await local.sessions().contains(where: { $0.id == expectedTarget }) else {
            throw UpgradeFixtureError.missingValue("controlled imported child")
        }
        let unresolved = await recordPositiveChildCompletion(local)
        guard unresolved.isEmpty,
              completedLocalChildren[ObjectIdentifier(local), default: []]
                .contains(expectedTarget) else {
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "controlled imported child completion")
        }
        guard unprovenRPCImportOperations.remove(operationID) != nil else {
            throw UpgradeFixtureError.unexpectedResponse
        }
        return status
    }

    /// True while any RPC producer/handoff is ambiguous. Empty Host flight
    /// tables and empty Local child tables do not make this false.
    var hasUnprovenRPCWorkForTesting: Bool { hasAmbiguousRPCWork }

    func hasUnprovenRPCImportForTesting(_ operationID: UUID) -> Bool {
        unprovenRPCImportOperations.contains(operationID)
    }

    /// The actual transport/server owners are still referenced. A failed
    /// connection need not be resurrected, but the original graph is not
    /// discarded by teardown while RPC work is ambiguous.
    var retainedRPCTransportsForTesting: Bool {
        sourceServer != nil && targetServer != nil
            && sourceClient != nil && targetClient != nil
    }

    private var hasAmbiguousRPCWork: Bool {
        hasUnprovenRPCProducer
            || !unprovenRPCImportOperations.isEmpty
            || controlledImportHandoffs.contains { !$0.completed.isFired }
    }

    func installSubmissionProbe(_ probe: UpgradeSubmissionProbe) async {
        await sourceLocal.setTerminationSubmissionProbeForTesting(
            ownedCleanup: { probe.cleanupSubmitted() },
            pty: { _ in probe.ptySubmitted() })
    }

    /// A fixture-owned gate, always released by teardown so an early failure
    /// cannot leave an owner call suspended.
    func gate() -> Gate {
        let gate = Gate()
        gates.append(gate)
        return gate
    }

    func releaseGates() {
        for gate in gates { gate.release() }
        gates.removeAll()
    }

    /// Registers a fixture-owned caller before it can enter an owner request, so
    /// teardown joins it even when the test's own scope unwinds early.
    func call<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) -> Task<T, any Error> {
        let done = SignalFlag()
        let task = Task { () throws -> T in
            defer { done.fire() }
            return try await body()
        }
        ownedCalls.append((done: done, join: { _ = try? await task.value }))
        return task
    }

    /// Construct a standalone restart/foreign/replacement Host and register it
    /// synchronously before the test can suspend or throw. The outer fixture
    /// error path therefore owns the Host even when the throw happens before the
    /// test's own local cleanup block.
    func makeStandaloneHost(local: LocalTerminalHost,
                            store: SessionStore,
                            generation: UUID,
                            policy: ManagedHostPolicy,
                            launchPreferences: PreferencesStore? = nil) throws
        -> PersistentTerminalHost {
        let host = try PersistentTerminalHost(
            local: local, store: store, generation: generation,
            launchPreferences: launchPreferences,
            policy: policy,
            recoveryValidator: { _, _ in })
        standaloneHosts.append(host)
        return host
    }

    var standaloneHostCountForTesting: Int { standaloneHosts.count }

    var isRetainingPathsForTesting: Bool { retainPaths }

    /// Exact ids observed for a Local and the subset with a recorded positive
    /// completion. The negative regressions use these to show that a later child
    /// was covered before release and was not retroactively completed.
    func observedChildrenForTesting(_ local: LocalTerminalHost) -> Set<TerminalSessionID> {
        observedLocalChildren[ObjectIdentifier(local), default: []]
    }

    func completedChildrenForTesting(_ local: LocalTerminalHost) -> Set<TerminalSessionID> {
        completedLocalChildren[ObjectIdentifier(local), default: []]
    }

    func hasCompletionRecordForTesting(_ local: LocalTerminalHost) -> Bool {
        completedLocalChildren[ObjectIdentifier(local)] != nil
    }

    /// Capture exact controlled-child completion through the existing Local
    /// owner-observed process-end state, without submitting a second termination
    /// or detaching the canonical process-end writer. Callers use this only
    /// while the Local still owns its handle table, after the ordinary end has
    /// been requested and before a production retirement local stop releases it.
    /// The exact snapshot and positive owner observation are stored separately,
    /// so an empty Local after an unrecorded shutdown can never be inferred as
    /// complete.
    @discardableResult
    func recordPositiveChildCompletion(_ local: LocalTerminalHost) async -> [TerminalSessionID] {
        let ownedChildren = await local.sessions().map(\.id)
        let identifier = ObjectIdentifier(local)
        observedLocalChildren[identifier, default: []].formUnion(ownedChildren)
        guard await local.shutdownAttemptCountForTesting() == 0 else {
            Issue.record(Comment(rawValue:
                "Positive child completion requested after the Local handle table was released"))
            return ownedChildren
        }
        let deadline = ContinuousClock.now + childJoinTimeout
        var unresolved = ownedChildren
        while ContinuousClock.now < deadline {
            var pending: [TerminalSessionID] = []
            for id in ownedChildren {
                let observed = (try? await local.sourceEndLiveState(id))?.processEndObserved == true
                if !observed { pending.append(id) }
            }
            if pending.isEmpty {
                completedLocalChildren[identifier, default: []].formUnion(ownedChildren)
                preShutdownJoinedChildren.append(contentsOf: ownedChildren)
                return []
            }
            unresolved = pending
            try? await Task.sleep(for: .milliseconds(20))
        }
        return unresolved
    }

    /// Positively observe one exact child's owner-checked reap without adding
    /// it to the completion record. A negative lifetime regression uses this to
    /// make its deliberate unrecorded stop safe without minting the very proof
    /// that teardown is supposed to lack.
    func waitForExactChildReap(_ id: TerminalSessionID,
                               on local: LocalTerminalHost,
                               timeout: Duration? = nil) async -> Bool {
        observedLocalChildren[ObjectIdentifier(local), default: []].insert(id)
        let deadline = ContinuousClock.now + (timeout ?? childJoinTimeout)
        while ContinuousClock.now < deadline {
            if (try? await local.sourceEndLiveState(id))?.processEndObserved == true {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return (try? await local.sourceEndLiveState(id))?.processEndObserved == true
    }

    /// Failure-only safety branch for a negative regression whose exact-reap
    /// prerequisite was not observed. The actual live owners and paths stay
    /// retained; no Local handle table is released and no completion is minted.
    func retainUnprovenNegativePreconditionForTesting(_ reason: String) {
        allowsInconclusiveTeardownForTesting = true
        retainForInconclusiveCleanup(reason)
    }

    /// Record completion only for exact ids with a current positive
    /// identity-checked reap fact. This never samples a later session table and
    /// therefore cannot infer completion for an id admitted after a join.
    @discardableResult
    func recordExactChildCompletions(_ ids: Set<TerminalSessionID>,
                                     on local: LocalTerminalHost) async -> Set<TerminalSessionID> {
        let identifier = ObjectIdentifier(local)
        observedLocalChildren[identifier, default: []].formUnion(ids)
        guard await local.shutdownAttemptCountForTesting() == 0 else {
            Issue.record(Comment(rawValue:
                "Exact child completion requested after the Local handle table was released"))
            return ids
        }
        var unproven: Set<TerminalSessionID> = []
        for id in ids.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
            guard (try? await local.sourceEndLiveState(id))?.processEndObserved == true else {
                unproven.insert(id)
                continue
            }
            completedLocalChildren[identifier, default: []].insert(id)
            if !preShutdownJoinedChildren.contains(id) {
                preShutdownJoinedChildren.append(id)
            }
        }
        return unproven
    }

    /// Join the exact current child table and record only the ids captured for
    /// that join. A child admitted while the join is suspended is not inferred
    /// complete from the later session list: it is captured and joined by a
    /// later pass. If admissions do not stabilize, the unjoined ids are returned
    /// so the caller retains the actual Local/Host instead of deleting paths.
    private func joinAndRecordExactChildren(
        _ local: LocalTerminalHost
    ) async -> [TerminalSessionID] {
        let identifier = ObjectIdentifier(local)
        for _ in 0..<4 {
            let captured = Set(await local.sessions().map(\.id))
            observedLocalChildren[identifier, default: []].formUnion(captured)
            let unresolved = await local.terminateAndJoinOwnedChildrenForTesting(
                timeout: childJoinTimeout)
            guard unresolved.isEmpty else { return unresolved }
            let unproven = await recordExactChildCompletions(captured, on: local)
            guard unproven.isEmpty else {
                return unproven.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
            }
            // Establish that this join covered the exact captured table while
            // handles are present. An empty captured table is a validated
            // childless lifetime only because the join ran live, never because
            // a later stopped Local reports an empty table.
            completedLocalChildren[identifier, default: []] =
                completedLocalChildren[identifier, default: []]
            let current = Set(await local.sessions().map(\.id))
            observedLocalChildren[identifier, default: []].formUnion(current)
            if current == captured { return [] }
        }
        let current = Set(await local.sessions().map(\.id))
        observedLocalChildren[identifier, default: []].formUnion(current)
        let completed = completedLocalChildren[identifier, default: []]
        return current.subtracting(completed)
            .sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
    }

    /// Drive the real bounded Local ended-record cache past the retained limit.
    /// Each pressure child is observed and has its exact owner-observed reap
    /// recorded before the next create can evict it, so coverage remains valid
    /// through the actual eviction rather than being reconstructed later.
    func evictEndedTerminalFromRuntimeCache(_ target: TerminalSessionID,
                                            on local: LocalTerminalHost) async -> Bool {
        let spec = TerminalLaunchSpec(executable: "/usr/bin/true", workingDirectory: "/tmp",
                                      title: "retention pressure", harness: .shell)
        for _ in 0..<(TerminalLimits.retainedEndedRecords + 1) {
            let id = TerminalSessionID()
            do {
                _ = try await local.create(spec, id: id)
            } catch {
                // The explicit id may have reached the handle table before the
                // error. Confirm its exact reap if present; otherwise the
                // producer is unproven and teardown must retain.
                _ = await recordExactChildCompletions([id], on: local)
                return false
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if await local.sessions().first(where: { $0.id == id })?.process.isLive == false {
                    break
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let unproven = await recordExactChildCompletions([id], on: local)
            guard unproven.isEmpty else { return false }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if !(await local.sessions().contains { $0.id == target }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func activateTarget() async throws {
        let revision = try await directory.snapshot().revision
        try await directory.activate(targetBuild,
                                     order: directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                                     expectedRevision: revision, explicit: true)
    }

    /// Review, reserve and enter the source-end phase. The returned plan is the
    /// exact reviewed plan persisted in the directory.
    func reserveReviewedUpgrade(recordID: SessionRecordID,
                                restoration: HostRestoration? = .shell(directory: "/tmp"),
                                reviewHost: PersistentTerminalHost? = nil)
        async throws -> HostUpgradePlan {
        let reviewer = reviewHost ?? sourceHost
        let context = try await reviewer.reviewForUpgrade(recordID: recordID,
                                                          restoration: restoration)
        guard let route = try await directory.route(recordID) else {
            throw UpgradeFixtureError.missingValue("route")
        }
        let plan = HostUpgradePlan(id: UUID(), route: route, target: targetBuild, context: context)
        try await directory.reserveUpgrade(plan)
        try await directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .endingSource,
                              source: plan.route.current, target: nil, issue: nil),
            expected: .prepared)
        // The coordinator persists this exact non-revocable admission before any
        // possible owner submission; this helper models that reviewed boundary
        // explicitly instead of relying on the phase alone.
        _ = try await directory.admitSourceEnd(plan)
        return plan
    }

    func endSource(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        let receipt = try await sourceHost.endForUpgrade(plan)
        try await directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                              source: plan.route.current, target: nil, issue: nil),
            expected: .endingSource)
        return receipt
    }

    func startRPC() throws {
        guard sourceServer == nil, targetServer == nil else { return }
        let source = HostRPCServer(host: sourceHost, paths: sourcePaths)
        let target = HostRPCServer(host: targetHost, paths: targetPaths)
        try source.start()
        do { try target.start() }
        catch { source.stop(); throw error }
        sourceServer = source
        targetServer = target
        sourceClient = RemoteTerminalHost(paths: sourcePaths)
        targetClient = RemoteTerminalHost(paths: targetPaths)
    }

    /// The controlled Host-service exit callback belongs to the existing RPC
    /// server. It is a plain closure here; no OS service registration is used.
    func startSourceRPC(onIdleStop: @escaping @Sendable () -> Void) throws {
        guard sourceServer == nil else { throw UpgradeFixtureError.unexpectedResponse }
        let server = HostRPCServer(host: sourceHost, paths: sourcePaths,
                                   onIdleStop: onIdleStop)
        try server.start()
        sourceServer = server
        sourceClient = RemoteTerminalHost(paths: sourcePaths)
    }

    /// Seed a source catalogue record and its started route, then commit a
    /// production interruption by reconciling it through a different generation.
    func seedInterruptedSource() async throws
        -> (record: RetainedSession, route: HostRecordRoute, review: HostRecoveryReview) {
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let attemptGeneration = UUID()
        let record = RetainedSession(
            id: recordID, generation: attemptGeneration,
            terminal: TerminalSession(id: terminalID, title: "interrupted",
                                      workingDirectory: "/tmp", harness: .shell,
                                      process: .running,
                                      metadata: SessionMetadata(customName: "Recovered", pinned: true)))
        try sourceStore.save(record)
        let revision = try await directory.snapshot().revision
        let allocation = HostAllocation(id: UUID(), recordID: recordID, terminalID: terminalID,
                                        build: sourceBuild, activationRevision: revision)
        try await directory.reserveCreate(allocation)
        let reference = HostedTerminalReference(
            host: HostReference(hostID: sourceRuntime.hostID, generation: attemptGeneration),
            terminalID: terminalID)
        try await directory.recordAllocationOutcome(id: allocation.id, outcome: .started(reference))
        let route = HostRecordRoute(recordID: recordID, current: reference, revision: 1)
        try await directory.commitRoute(route, operationID: allocation.id)
        let review = HostRecoveryReview(
            id: UUID(), route: route,
            context: HostRecreateContext(
                recordID: recordID,
                metadata: SessionMetadata(customName: "Recovered", pinned: true),
                restoration: .shell(directory: "/tmp"),
                sourceRevision: try sourceStore.upgradeContextRevision(recordID: recordID)),
            observedOwner: reference.host, reason: .interrupted)
        return (record, route, review)
    }

    /// Seed an ended source attempt with a generic catalogue `.ended` row and a
    /// confirmed cleanup acknowledgement, but no owner-observed process-end row.
    /// This is the weaker input an old/foreign writer could leave behind.
    func seedWeakEndedSource() async throws
        -> (record: RetainedSession, route: HostRecordRoute) {
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let operationID = UUID()
        let attemptGeneration = UUID()
        let host = HostReference(hostID: sourceRuntime.hostID, generation: attemptGeneration)
        let record = RetainedSession(
            id: recordID, generation: attemptGeneration,
            terminal: TerminalSession(
                id: terminalID, title: "weak ended", workingDirectory: "/tmp",
                harness: .shell, process: .exited(code: nil), recordID: recordID,
                metadata: SessionMetadata(customName: "Weak", pinned: true),
                retentionReason: .naturalExit))
        try sourceStore.save(record)
        try sourceStore.recordAttemptCleanup(
            recordID: recordID, terminalID: terminalID, host: host, state: .confirmed)
        _ = try sourceStore.beginOperation(id: operationID, recordID: recordID,
                                           terminalID: terminalID, intent: "weak-import")
        let revision = try await directory.snapshot().revision
        let allocation = HostAllocation(
            id: operationID, recordID: recordID, terminalID: terminalID,
            build: sourceBuild, activationRevision: revision)
        try await directory.reserveCreate(allocation)
        let reference = HostedTerminalReference(host: host, terminalID: terminalID)
        try await directory.recordAllocationOutcome(id: allocation.id, outcome: .started(reference))
        let route = HostRecordRoute(recordID: recordID, current: reference, revision: 1)
        try await directory.commitRoute(route, operationID: allocation.id)
        try sourceStore.recordOperationOutcome(id: allocation.id, state: .ended, session: nil)
        try await directory.recordAllocationOutcome(id: allocation.id, outcome: .ended)
        return (record, route)
    }

    /// Joins every registered fixture caller with a bounded wait. A caller that
    /// has not returned is never treated as complete: the actual fixture and its
    /// paths are retained so outstanding cleanup keeps real owners.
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

    private func retainForInconclusiveCleanup(_ reason: String) {
        retainPaths = true
        Self.failedRetention.retain(self)
        guard !allowsInconclusiveTeardownForTesting else { return }
        let paths = [base.path, runtimeRoot.path, directoryRoot.root.path]
            .joined(separator: ", ")
        Issue.record(Comment(rawValue:
            "Owned child join was inconclusive (\(reason)); retained fixture paths: \(paths)"))
    }

    /// Explicit retry for the retention regression after the controlled child
    /// has really exited, or to prove that an earlier retry (for example one
    /// invoked before the child exits) still cannot delete. Keeps `retainPaths`
    /// and the static retention until every registered owner and exact child
    /// join is conclusive. `timeout` lets a regression prove the still-retained
    /// state without waiting the production bound.
    func cleanupRetainedFixtureForTesting(timeout: Duration? = nil) async {
        guard retainPaths else { return }
        if let timeout { childJoinTimeout = timeout } else { childJoinTimeout = .seconds(12) }
        finished = false
        allowsRetentionRelease = true
        await shutdown()
        allowsRetentionRelease = false
    }

    /// Joins every already-started owner flight with a bounded wait. A flight
    /// that stays in flight is returned as inconclusive rather than awaited
    /// forever, so an early test failure can never delete paths under an owner.
    private func joinOwnerFlights(_ host: PersistentTerminalHost) async -> Bool {
        let deadline = ContinuousClock.now + childJoinTimeout
        while ContinuousClock.now < deadline {
            let counts = await host.upgradeFlightCountsForTesting()
            if counts.end == 0, counts.import == 0,
               await host.maintenanceFlightCountForTesting() == 0 {
                await host.joinUpgradeFlightsForTesting()
                await host.joinMaintenanceFlightsForTesting()
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let counts = await host.upgradeFlightCountsForTesting()
        guard counts.end == 0, counts.import == 0,
              await host.maintenanceFlightCountForTesting() == 0 else { return false }
        await host.joinUpgradeFlightsForTesting()
        await host.joinMaintenanceFlightsForTesting()
        return true
    }

    /// Every Host this fixture can own: the fixed source/target pair, each
    /// immediately-registered standalone Host, and every Host retained after an
    /// inconclusive simulated-loss join. Deduplicated by object identity.
    private func ownedHosts() -> [PersistentTerminalHost] {
        var hosts: [PersistentTerminalHost] = [sourceHost, targetHost]
        hosts.append(contentsOf: standaloneHosts)
        hosts.append(contentsOf: retainedLossHosts)
        var seen = Set<ObjectIdentifier>()
        return hosts.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Each owned Host's Local plus the two fixed Hosts, deduplicated by Local
    /// identity. Retained and standalone Hosts contribute their actual Local so
    /// their exact handles remain in the normal and retained teardown graph.
    private func ownedLocals() async -> [LocalTerminalHost] {
        var locals: [LocalTerminalHost] = [sourceLocal, targetLocal]
        for host in ownedHosts()
        where ObjectIdentifier(host) != ObjectIdentifier(sourceHost)
            && ObjectIdentifier(host) != ObjectIdentifier(targetHost) {
            locals.append(await host.local)
        }
        var seen = Set<ObjectIdentifier>()
        return locals.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// A test that stops a Host to model a crash/restart must not let
    /// `LocalTerminalHost.shutdown` discard the only handles to a live controlled
    /// child. Join the owning Host's already-started flights first, then require
    /// the Local handle table to still be available: an already-stopped Local may
    /// only validate a completion record established during its lifetime, never
    /// create one from an empty table or a zero-unresolved result. Quiescing the
    /// observation writers is not an admission fence. Positively join the actual
    /// Local children, record their exact owner-observed completion, and only
    /// then let the Host release its handles. A join that cannot be concluded
    /// retains the actual Host/fixture/paths and throws.
    func shutdownHostForSimulatedLoss(_ host: PersistentTerminalHost) async throws {
        guard !hasAmbiguousRPCWork else {
            if !retainedLossHosts.contains(where: { $0 === host }) {
                retainedLossHosts.append(host)
            }
            retainForInconclusiveCleanup(
                "simulated loss with unproven RPC work")
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "simulated loss with unproven RPC work")
        }
        guard await joinOwnedCalls() else {
            retainForInconclusiveCleanup("simulated loss with an outstanding fixture caller")
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "simulated loss with an outstanding fixture caller")
        }
        // A registered caller can expose its RPC transport failure while this
        // join is suspended. Recheck before any owner flight or Local release;
        // the precheck alone cannot cover that admission window.
        guard !hasAmbiguousRPCWork else {
            if !retainedLossHosts.contains(where: { $0 === host }) {
                retainedLossHosts.append(host)
            }
            retainForInconclusiveCleanup(
                "simulated loss with RPC work exposed during caller join")
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "simulated loss with RPC work exposed during caller join")
        }
        guard await joinOwnerFlights(host) else {
            retainForInconclusiveCleanup("simulated loss with an outstanding owner flight")
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "simulated loss with an outstanding owner flight")
        }
        let local = await host.local
        guard await local.shutdownAttemptCountForTesting() == 0 else {
            if !retainedLossHosts.contains(where: { $0 === host }) {
                retainedLossHosts.append(host)
            }
            retainForInconclusiveCleanup(
                "simulated loss requested after Local handle release")
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "simulated loss requested after Local handle release")
        }
        await host.quiesceObservationWritersForTesting()
        let unresolved = await joinAndRecordExactChildren(local)
        guard unresolved.isEmpty else {
            if !retainedLossHosts.contains(where: { $0 === host }) {
                retainedLossHosts.append(host)
            }
            let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
            retainForInconclusiveCleanup("pre-shutdown child join unresolved: " + ids)
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "pre-shutdown child join unresolved: " + ids)
        }
        // The exact join recorded only the captured table. Recheck immediately
        // before releasing handles so an admission after that pass is retained
        // rather than silently discarded by Local.shutdown.
        let identifier = ObjectIdentifier(local)
        let current = Set(await local.sessions().map(\.id))
        observedLocalChildren[identifier, default: []].formUnion(current)
        guard current.isSubset(of: completedLocalChildren[identifier, default: []]) else {
            if !retainedLossHosts.contains(where: { $0 === host }) {
                retainedLossHosts.append(host)
            }
            retainForInconclusiveCleanup(
                "Local child admitted after simulated-loss exact completion join")
            throw UpgradeFixtureError.inconclusiveOwnedCleanup(
                "Local child admitted after simulated-loss exact completion join")
        }
        await host.shutdown()
    }

    /// Fixture teardown: release every fixture-owned gate first, join every
    /// registered caller, disconnect existing transports, quiesce the owner
    /// writers and join every already-started maintenance/upgrade flight on
    /// every owned Host, then submit a real termination for each controlled
    /// Local child and positively join its reap. Only a conclusive exact-child
    /// join allows Local/Host shutdown and path deletion.
    func shutdown() async {
        guard !finished else { return }
        finished = true
        // Ambiguous RPC work owns a real server/client/host graph and possibly a
        // pending import submission that can enter the Host after the current
        // tables look empty. Do this BEFORE releasing gates/transports or any
        // Local handle table.
        guard !hasAmbiguousRPCWork else {
            retainForInconclusiveCleanup("unjoined RPC work before transport release")
            return
        }
        releaseGates()
        guard await joinOwnedCalls() else {
            retainForInconclusiveCleanup("caller join")
            return
        }
        // A registered caller may fail its RPC operation while this join is
        // suspended. Recheck before disconnect/stop/reference release; the
        // precheck above is insufficient.
        guard !hasAmbiguousRPCWork else {
            retainForInconclusiveCleanup("unjoined RPC work exposed during caller join")
            return
        }
        await sourceClient?.disconnect()
        await targetClient?.disconnect()
        sourceClient = nil; targetClient = nil
        sourceServer?.stop(); targetServer?.stop()
        sourceServer = nil; targetServer = nil

        // Include fixed, standalone and retained Hosts. A retained Host cannot
        // be an unvisited stash: its gates, callers and flights are joined before
        // any Local handle table is released below.
        let hosts = ownedHosts()
        for host in hosts {
            guard await joinOwnerFlights(host) else {
                retainForInconclusiveCleanup("owner flight join")
                return
            }
        }
        // Quiesce writers before submitting the fixture-only child termination:
        // a synthetic canonical end must not be produced by teardown.
        for host in hosts {
            await host.quiesceObservationWritersForTesting()
        }

        var unresolved: [TerminalSessionID] = []
        var unprovenPreShutdownJoin = false
        for local in await ownedLocals() {
            let identifier = ObjectIdentifier(local)
            let currentChildren = Set(await local.sessions().map(\.id))
            observedLocalChildren[identifier, default: []].formUnion(currentChildren)
            if await local.shutdownAttemptCountForTesting() > 0 {
                // An already-shutdown Local reports no unresolved children simply
                // because its handle table is gone. Accept that only for the
                // exact observed ids covered by a positive owner-observed join
                // recorded before the release. A retirement receipt, phase,
                // obstruction check, empty table or bare zero-unresolved count
                // is never completion proof.
                guard let completed = completedLocalChildren[identifier],
                      observedLocalChildren[identifier, default: []].isSubset(of: completed) else {
                    unprovenPreShutdownJoin = true
                    continue
                }
                continue
            }
            let localUnresolved = await joinAndRecordExactChildren(local)
            guard localUnresolved.isEmpty else {
                unresolved += localUnresolved
                continue
            }
        }
        guard !unprovenPreShutdownJoin else {
            retainForInconclusiveCleanup(
                "Local handles released without exact recorded child completion")
            return
        }
        teardownUnresolvedChildren = unresolved
        teardownChildJoinConclusive = teardownUnresolvedChildren.isEmpty
        guard teardownChildJoinConclusive else {
            let ids = teardownUnresolvedChildren
                .map(\.rawValue.uuidString).joined(separator: ", ")
            retainForInconclusiveCleanup("child join unresolved: " + ids)
            return
        }
        // Recheck exact coverage immediately before releasing any Local handle
        // table. The pass above already recorded only captured-and-reaped ids;
        // this second check makes a child admitted after that join visible as
        // missing coverage instead of being silently discarded by shutdown.
        for local in await ownedLocals() {
            guard await local.shutdownAttemptCountForTesting() == 0 else { continue }
            let identifier = ObjectIdentifier(local)
            let current = Set(await local.sessions().map(\.id))
            observedLocalChildren[identifier, default: []].formUnion(current)
            guard current.isSubset(of: completedLocalChildren[identifier, default: []]) else {
                retainForInconclusiveCleanup(
                    "Local child admitted after exact completion join")
                return
            }
        }
        for host in hosts {
            // A Local already stopped by the validated explicit helper or by
            // production retirement is not stopped a second time by fixture
            // teardown; its recorded completion above is the only proof used.
            let local = await host.local
            if await local.shutdownAttemptCountForTesting() == 0 {
                await host.shutdown()
            }
        }
        // Retention is cleared only after every registered caller, flight and
        // exact child join above is conclusive. The explicit retained retry is
        // the only path allowed to convert that evidence into deletion.
        guard !retainPaths || allowsRetentionRelease else { return }
        retainPaths = false
        Self.failedRetention.release(self)
        directoryRoot.remove()
        try? FileManager.default.removeItem(at: runtimeRoot)
        try? FileManager.default.removeItem(at: base)
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostUpgradeRPCTests {
    @Test func endReceiptWaitsForPTYAndOwnedExecutionCleanup() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let ended = try await fixture.createSourceTerminal()
            let other = try await fixture.createSourceTerminal()
            let recordID = try #require(ended.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)

            #expect(receipt.operationID == plan.id)
            #expect(receipt.source == plan.route.current)
            #expect(receipt.context == plan.context)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: ended.id))
            let sessions = await fixture.sourceHost.sessions()
            #expect(sessions.first { $0.id == ended.id }?.process.isLive == false)
            #expect(sessions.first { $0.id == other.id }?.process.isLive == true)
            #expect(try await fixture.directory.route(recordID) == plan.route)
            try await fixture.sourceHost.terminateForQuit([other.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ordinaryTerminateKeepsUnconfirmedCleanupStickyAndConfirmsOnlyAfterActualEnd() async throws {
        let service = try OpenCodeServiceFixture.make(mode: "slow-interrupt-failure")
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal(
                try holdTerminationSpec(fixture, name: "failed"))
            let stored = try #require(try fixture.sourceStore.record(terminalID: terminal.id))
            let host = HostReference(hostID: fixture.sourceRuntime.hostID,
                                     generation: stored.generation)
            try await installUnconfirmedOpenCodeCleanup(service, fixture: fixture,
                                                        terminal: terminal.id)

            // The owned execution cleanup fails while the PTY is still only
            // terminating. The ordinary producer must retain that exact
            // attempt-qualified failure rather than a generic ended row.
            var firstFailure: (any Error)?
            do { try await fixture.sourceHost.terminate(terminal.id) }
            catch { firstFailure = error }
            #expect(firstFailure != nil)
            #expect(await fixture.sourceLocal.sessions()
                .first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: stored.id, terminalID: terminal.id, host: host) == .unconfirmed)

            // An immediate ordinary retry has no lease left to end. Lease
            // absence is not affirmative cleanup proof and must never write
            // `.confirmed`.
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                try await fixture.sourceHost.terminate(terminal.id)
            })
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: stored.id, terminalID: terminal.id, host: host) == .unconfirmed)
            #expect(await fixture.sourceLocal.sessions()
                .first { $0.id == terminal.id }?.process.isLive == true)

            // The explicit quit sibling still ends the selected TUI, reports the
            // retained failure and does not launder the same attempt.
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                try await fixture.sourceHost.terminateForQuit([terminal.id])
            })
            #expect(await fixture.sourceLocal.sessions()
                .first { $0.id == terminal.id }?.process.isLive == false)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: stored.id, terminalID: terminal.id, host: host) == .unconfirmed)
            // The same cleanup proof gates historical replacement and retirement:
            // the general `.ended` row is not enough.
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.sourceHost.reviewForUpgrade(
                    recordID: stored.id, restoration: .shell(directory: "/tmp"))
            })
            #expect(try fixture.sourceStore.hasUnresolvedAttemptCleanups(
                hostID: fixture.sourceRuntime.hostID))

            // An unchanged clean end writes confirmation only after the actual
            // PTY end acknowledgement, not when termination is merely submitted.
            let clean = try await fixture.createSourceTerminal(
                try holdTerminationSpec(fixture, name: "clean"))
            let cleanRecord = try #require(try fixture.sourceStore.record(terminalID: clean.id))
            let cleanHost = HostReference(hostID: fixture.sourceRuntime.hostID,
                                          generation: cleanRecord.generation)
            try await fixture.sourceHost.terminate(clean.id)
            #expect(await fixture.sourceLocal.sessions()
                .first { $0.id == clean.id }?.process.isLive == false)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: cleanRecord.id, terminalID: clean.id,
                host: cleanHost) == .confirmed)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unconfirmedOpenCodeCleanupCannotAuthorizeRecreate() async throws {
        let service = try OpenCodeServiceFixture.make()
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)

            let registry = try #require(await fixture.sourceLocal.openCodeServicesForTesting())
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
                requestID: UUID(), acquire: acquire(terminal.id), snapshot: snapshot, at: .now)
            let survivor = try await registry.reserve(
                requestID: UUID(), acquire: acquire(TerminalSessionID()), snapshot: snapshot, at: .now)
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
            report.tabAttention = .init(scopeGeneration: 1, rootSessionIDs: ["first"],
                                        sessions: [.init(id: "first")], requests: [],
                                        complete: true)
            await registry.observe(ticket: ending, report: report, at: .now)

            let failed = await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.sourceHost.endForUpgrade(plan)
            }
            #expect(failed)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == false)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .cleanupUnconfirmed)
            // The admitted destructive call may still have produced cleanup
            // intent, so the durable operation stays pending rather than becoming
            // a failed/reopenable successor.
            let pending = try await fixture.sourceHost.upgradeStatus(plan.id)
            #expect(pending.phase == .endingSource)
            #expect(pending.issue == nil)

            let repeated = await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.sourceHost.endForUpgrade(plan)
            }
            #expect(repeated)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)

            try await fixture.activateTarget()
            let retirement = await throwsIssue(.cleanupIncomplete) {
                _ = try await fixture.sourceHost.prepareRetirement(expected: fixture.sourceReference)
            }
            #expect(retirement)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == nil)
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.importForUpgrade(
                    .ended(HostSourceEndReceipt(operationID: plan.id, source: plan.route.current,
                                                context: plan.context)),
                    on: fixture.targetHost, operationID: plan.id)
            })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func importRejectsForeignSourceOrReservation() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            _ = try await fixture.endSource(plan)

            let foreignReceipt = HostSourceEndReceipt(
                operationID: UUID(), source: plan.route.current, context: plan.context)
            #expect(await throwsIssue(.wrongOwner) {
                _ = try await fixture.importForUpgrade(.ended(foreignReceipt),
                                                                  on: fixture.targetHost, operationID: foreignReceipt.operationID)
            })
            let wrongGeneration = HostSourceEndReceipt(
                operationID: plan.id,
                source: HostedTerminalReference(
                    host: HostReference(hostID: plan.route.current.host.hostID, generation: UUID()),
                    terminalID: plan.route.current.terminalID),
                context: plan.context)
            #expect(await throwsIssue(.staleReview) {
                _ = try await fixture.importForUpgrade(
                    .ended(wrongGeneration), on: fixture.targetHost, operationID: plan.id)
            })
            let foreignReview = HostRecoveryReview(
                id: UUID(), route: plan.route, context: plan.context,
                observedOwner: plan.route.current.host, reason: .interrupted)
            #expect(await throwsIssue(.wrongOwner) {
                _ = try await fixture.importForUpgrade(.reviewedRecovery(foreignReview),
                                                                  on: fixture.targetHost, operationID: foreignReview.id)
            })
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try fixture.targetStore.count() == 0)
            #expect(try await fixture.directory.route(recordID) == plan.route)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func importRejectsAForeignTargetWithoutLocalEffects() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)

            let foreignBuild = try fixture.directoryRoot.key()
            let foreignCatalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: foreignBuild,
                base: fixture.base)
            let foreignStore = try SessionStore(directory: foreignCatalogue, managed: true,
                                                namespace: HostDeploymentNamespace.production)
            let foreignRuntime = fixture.directoryRoot.runtime(key: foreignBuild,
                                                               hostID: foreignStore.hostID)
            try await fixture.directory.register(foreignRuntime)
            let generation = UUID()
            let policy = ManagedHostPolicy(
                directory: fixture.directory, build: foreignBuild,
                reference: HostReference(hostID: foreignStore.hostID, generation: generation),
                catalogueBase: fixture.base)
            let local = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let host = try fixture.makeStandaloneHost(
                local: local, store: foreignStore, generation: generation, policy: policy)
            do {
                #expect(await throwsIssue(.wrongOwner) {
                    _ = try await fixture.importForUpgrade(.ended(receipt), on: host, operationID: plan.id)
                })
                #expect(await host.sessions().isEmpty)
                #expect(try foreignStore.count() == 0)
                #expect(await fixture.targetHost.sessions().isEmpty)
                #expect(try await fixture.directory.route(recordID) == plan.route)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(host)
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(host)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func repeatedImportReturnsSameAttempt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()

            let first = try await fixture.importForUpgrade(.ended(receipt),
                                                                      on: fixture.targetHost, operationID: plan.id)
            let second = try await fixture.importForUpgrade(.ended(receipt),
                                                                       on: fixture.targetHost, operationID: plan.id)
            let firstTarget = try #require(first.target)
            #expect(first.phase == .committed)
            #expect(second == first)
            #expect(firstTarget.host.hostID == fixture.targetRuntime.hostID)
            #expect(firstTarget.terminalID != terminal.id)
            let targetSessions = await fixture.targetHost.sessions()
            #expect(targetSessions.count == 1)
            #expect(targetSessions.first?.id == firstTarget.terminalID)
            let route = try #require(try await fixture.directory.route(recordID))
            #expect(route.current == firstTarget)
            #expect(route.revision == plan.route.revision + 1)

            // A Host restart must answer from the durable target/operation state,
            // never spawn a second replacement attempt. The exact controlled
            // target child is positively reaped before Local discards its handle
            // table, so final fixture cleanup cannot inherit an unreaped child.
            let targetSpawnBeforeRestart = await fixture.targetHost
                .upgradeSubmissionCountsForTesting().importSpawn
            try await fixture.shutdownHostForSimulatedLoss(fixture.targetHost)
            #expect(fixture.preShutdownJoinedChildren.contains(firstTarget.terminalID))
            let replacementLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let replacement = try fixture.makeStandaloneHost(
                local: replacementLocal, store: fixture.targetStore,
                generation: UUID(), policy: fixture.targetPolicy)
            do {
                let restarted = try await fixture.importForUpgrade(.ended(receipt),
                                                                       on: replacement, operationID: plan.id)
                #expect(restarted == first)
                #expect(await replacementLocal.sessions().isEmpty)
                #expect(await replacement.sessions().count == 1)
                #expect(await replacement.upgradeSubmissionCountsForTesting().importSpawn == 0)
                #expect(await fixture.targetHost
                    .upgradeSubmissionCountsForTesting().importSpawn == targetSpawnBeforeRestart)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(replacement)
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(replacement)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementRefusesAttachedEndedScreen() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()

            let attachment = try await fixture.sourceHost.attach(terminal.id)
            let refused = await throwsIssue(.cleanupIncomplete) {
                _ = try await fixture.sourceHost.prepareRetirement(expected: fixture.sourceReference)
            }
            #expect(refused)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == nil)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retiring)

            await fixture.sourceHost.detach(attachment.id)
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            let receipt = try await fixture.sourceHost.prepareRetirement(
                expected: fixture.sourceReference)
            #expect(receipt.host == fixture.sourceReference)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == receipt)
            let repeated = try await fixture.sourceHost.prepareRetirement(
                expected: fixture.sourceReference)
            #expect(repeated == receipt)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retired)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementRefusesLiveWorkAndSucceedsAfterItEnds() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.activateTarget()
            let refused = await throwsIssue(.cleanupIncomplete) {
                _ = try await fixture.sourceHost.prepareRetirement(expected: fixture.sourceReference)
            }
            #expect(refused)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == nil)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .draining)

            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            let receipt = try await fixture.sourceHost.prepareRetirement(
                expected: fixture.sourceReference)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == receipt)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func reviewedMaintenanceRefusesTask8AuthorityWithoutRevokingIt() async throws {
        do {
            let fixture = try await UpgradeFixture.make()
            do {
                let terminal = try await fixture.createSourceTerminal()
                let recordID = try #require(terminal.recordID)
                let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
                try await fixture.directory.publishExecutingGeneration(
                    fixture.targetReference, build: fixture.targetBuild)
                let review = try await fixture.directory.reviewMaintenance(
                    target: fixture.targetBuild,
                    targetHost: fixture.targetReference,
                    publication: try upgradeMaintenancePublication(fixture.targetRuntime))

                // An admitted source-end is still a pending destructive authority.
                #expect(await throwsIssue(.cleanupIncomplete) {
                    _ = try await fixture.directory.claimMaintenance(review,
                                                                    driverID: UUID())
                })
                #expect(try await fixture.directory.snapshot().maintenanceID == nil)
                #expect(try await fixture.directory.sourceEndAdmission(plan.id) != nil)
                #expect(try await fixture.directory.lifecycleStatus(plan.id)?.phase == .endingSource)
                #expect(try await fixture.directory.terminalEndState(plan.route.current) == .active)
                try await fixture.sourceHost.terminateForQuit([terminal.id])
            } catch {
                await fixture.shutdown()
                throw error
            }
            await fixture.shutdown()
        }

        let fixture = try await UpgradeFixture.make()
        do {
            try await fixture.directory.publishExecutingGeneration(
                fixture.targetReference, build: fixture.targetBuild)
            let revision = try await fixture.directory.snapshot().revision
            let unknownRecord = SessionRecordID()
            let unknownTerminal = TerminalSessionID()
            let allocation = HostAllocation(
                id: UUID(), recordID: unknownRecord, terminalID: unknownTerminal,
                build: fixture.sourceBuild, activationRevision: revision)
            try await fixture.directory.reserveCreate(allocation)
            try await fixture.directory.recordAllocationOutcome(id: allocation.id,
                                                                 outcome: .unknown)
            let unknownReview = try await fixture.directory.reviewMaintenance(
                target: fixture.targetBuild,
                targetHost: fixture.targetReference,
                publication: try upgradeMaintenancePublication(fixture.targetRuntime))
            #expect(await throwsIssue(.targetOutcomeUnknown) {
                _ = try await fixture.directory.claimMaintenance(unknownReview,
                                                                driverID: UUID())
            })
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(
                HostedTerminalReference(
                    host: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                    terminalID: unknownTerminal)) == .unresolved)
            #expect(await throwsIssue(.wrongOwner) {
                try await fixture.directory.reserveCreate(HostAllocation(
                    id: UUID(), recordID: unknownRecord, terminalID: TerminalSessionID(),
                    build: fixture.sourceBuild, activationRevision: revision))
            })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func hostRestartWithoutAcknowledgedEndCannotAuthorizeReplacement() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)
            // The live source child was positively reaped before the Local handle
            // table was released. Quiescence kept that fixture cleanup from
            // minting an observed end or receipt for the unacknowledged attempt.
            #expect(fixture.preShutdownJoinedChildren.contains(terminal.id))
            #expect(await fixture.sourceLocal.sessions().isEmpty)
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == false)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)

            let fabricated = HostSourceEndReceipt(
                operationID: plan.id, source: plan.route.current, context: plan.context)
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.importForUpgrade(.ended(fabricated),
                                                                  on: fixture.targetHost, operationID: plan.id)
            })
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try await fixture.directory.route(recordID) == plan.route)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func staleContextRejectsEndBeforeTermination() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            try await fixture.sourceHost.mutateMetadata(terminal.id, mutation: .rename("changed"))

            #expect(await throwsIssue(.staleReview) {
                _ = try await fixture.sourceHost.endForUpgrade(plan)
            })
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A phase-only `.endingSource` row is not source-end authority. The owner
    /// must require the durable per-operation admission before it can persist a
    /// cleanup intent, submit owned cleanup or terminate the PTY.
    @Test func sourceEndRequiresDurableAdmissionBeforeDestructiveWork() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let context = try await fixture.sourceHost.reviewForUpgrade(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            let route = try #require(try await fixture.directory.route(recordID))
            let plan = HostUpgradePlan(id: UUID(), route: route,
                                       target: fixture.targetBuild, context: context)
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .prepared)
            #expect(await throwsIssue(.staleReview) {
                _ = try await fixture.sourceHost.endForUpgrade(plan)
            })
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == nil)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(await fixture.targetHost.sessions().isEmpty)

            // The same exact owner path succeeds once the reviewed operation has
            // persisted its explicit durable admission.
            _ = try await fixture.directory.admitSourceEnd(plan)
            let receipt = try await fixture.sourceHost.endForUpgrade(plan)
            #expect(receipt.operationID == plan.id)
            #expect(receipt.source == plan.route.current)
            #expect(receipt.context == plan.context)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == false)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func lateDifferentGenerationChangesNoTerminal() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            try fixture.startRPC()
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let channel = try HostRPCChannel(paths: fixture.sourcePaths)
            defer { channel.close() }
            _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
            let stale = try await channel.request(HostRequest(
                generation: UUID(), operation: .endForUpgrade(plan)))
            guard case .failure = stale.body else {
                Issue.record("A stale source-end generation was accepted")
                await fixture.shutdown()
                return
            }
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func reviewContextIsMinimalAndRejectsUnsupportedRestorationBeforeEnd() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            try await fixture.sourceHost.mutateMetadata(terminal.id, mutation: .rename("Saved"))
            try await fixture.sourceHost.mutateMetadata(terminal.id, mutation: .pin(true))
            let priorRevision = try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
            try await applyVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                   sessionID: HarnessSessionID("ses_fixture"))
            #expect(await waitForStoredBinding(fixture, recordID: recordID,
                                               above: priorRevision,
                                               sessionID: HarnessSessionID("ses_fixture")))

            let context = try await fixture.sourceHost.reviewForUpgrade(
                recordID: recordID, restoration: nil)
            guard case .openCode(let resume) = context.restoration else {
                Issue.record("The confirmed OpenCode recovery was not selected")
                await fixture.shutdown()
                return
            }
            #expect(resume.sessionID == HarnessSessionID("ses_fixture"))
            #expect(resume.launch.bridgeID == nil)
            #expect(context.recordID == recordID)
            #expect(context.metadata.customName == "Saved")
            #expect(context.metadata.pinned)
            #expect(context.metadata.read == ReadState())
            #expect(context.sourceRevision
                == (try fixture.sourceStore.upgradeContextRevision(recordID: recordID)))

            #expect(await throwsIssue(.recoveryUnavailable) {
                _ = try await fixture.sourceHost.reviewForUpgrade(
                    recordID: recordID,
                    restoration: .freshHarness(.opencode, directory: "relative", configuration: nil))
            })
            #expect(await throwsIssue(.recoveryUnavailable) {
                _ = try await fixture.sourceHost.reviewForUpgrade(
                    recordID: recordID,
                    restoration: .openCode(OpenCodeResumeContext(
                        sessionID: HarnessSessionID("not-a-session"),
                        launch: .init(workingDirectory: "/tmp", home: "/tmp"))))
            })
            #expect(try await fixture.directory.route(recordID)?.revision == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A weaker local durable receipt whose directory publication was lost must
    /// not be republished on reopen. Both publication paths now share the same
    /// exact ORIGINAL attempt observation check; a legitimate exact observation
    /// still republishes the one retained receipt without re-ending anything.
    @Test func retainedLocalReceiptReplayRequiresExactObservedProvenance() async throws {
        let fixture = try await UpgradeFixture.make()
        var reopened: PersistentTerminalHost?
        var reopenedLocal: LocalTerminalHost?
        do {
            // Model an owner restart before the retained receipt is read.
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)
            let local = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let host = try fixture.makeStandaloneHost(
                local: local, store: fixture.sourceStore,
                generation: fixture.sourceGeneration, policy: fixture.sourcePolicy)
            reopened = host
            reopenedLocal = local

            let seeded = try await fixture.seedWeakEndedSource()
            let context = HostRecreateContext(
                recordID: seeded.record.id,
                metadata: seeded.record.terminal.metadata ?? SessionMetadata(),
                restoration: .shell(directory: seeded.record.terminal.workingDirectory),
                sourceRevision: try fixture.sourceStore.upgradeContextRevision(
                    recordID: seeded.record.id))
            let plan = HostUpgradePlan(id: UUID(), route: seeded.route,
                                       target: fixture.targetBuild, context: context)
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(plan)
            let retained = HostSourceEndReceipt(operationID: plan.id,
                                                source: seeded.route.current,
                                                context: context)
            // The pre-fix owner wrote the local ended row before its directory
            // publication failed.
            _ = try fixture.sourceStore.beginTransferEnd(
                operationID: plan.id, recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host)
            try fixture.sourceStore.recordTransferEndOutcome(
                operationID: plan.id, state: .ended, receipt: retained)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)

            // Absent observation: the retained receipt is not authority.
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await host.endForUpgrade(plan)
            })
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            #expect(try fixture.sourceStore.isAttemptTransferred(
                terminalID: seeded.route.current.terminalID) == false)
            #expect(try await fixture.directory.route(seeded.record.id) == seeded.route)

            // Intent-only provenance is still not observation.
            try executeSourceSQL(fixture, """
                INSERT OR REPLACE INTO process_end_records(
                    terminal_id, record_id, host_id, generation, state, updated)
                VALUES('\(seeded.route.current.terminalID.rawValue.uuidString)',
                       '\(seeded.record.id.rawValue.uuidString)',
                       '\(seeded.route.current.host.hostID.uuidString)',
                       '\(seeded.route.current.host.generation.uuidString)', 'intent', 0)
                """)
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await host.endForUpgrade(plan)
            })
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)

            // A valid-layout row naming another generation, record or Host is a
            // typed storage failure and never becomes absent proof.
            let observedTerminal = seeded.route.current.terminalID.rawValue.uuidString
            let observedRecord = seeded.record.id.rawValue.uuidString
            let observedHost = seeded.route.current.host.hostID.uuidString
            try executeSourceSQL(fixture, """
                INSERT OR REPLACE INTO process_end_records(
                    terminal_id, record_id, host_id, generation, state, updated)
                VALUES('\(observedTerminal)', '\(observedRecord)', '\(observedHost)',
                       '\(UUID().uuidString)', 'observed', 0)
                """)
            #expect(await throwsIssue(.storageUnavailable) {
                _ = try await host.endForUpgrade(plan)
            })
            try executeSourceSQL(fixture, """
                UPDATE process_end_records SET record_id = '\(UUID().uuidString)',
                    generation = '\(seeded.route.current.host.generation.uuidString)'
                WHERE terminal_id = '\(observedTerminal)'
                """)
            #expect(await throwsIssue(.storageUnavailable) {
                _ = try await host.endForUpgrade(plan)
            })
            try executeSourceSQL(fixture, """
                UPDATE process_end_records SET record_id = '\(observedRecord)',
                    host_id = '\(UUID().uuidString)',
                    generation = '\(seeded.route.current.host.generation.uuidString)'
                WHERE terminal_id = '\(observedTerminal)'
                """)
            #expect(await throwsIssue(.storageUnavailable) {
                _ = try await host.endForUpgrade(plan)
            })
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            #expect(try fixture.sourceStore.isAttemptTransferred(
                terminalID: seeded.route.current.terminalID) == false)

            // A row for another terminal is not observation for this exact one.
            try executeSourceSQL(fixture, """
                DELETE FROM process_end_records WHERE terminal_id = '\(observedTerminal)';
                INSERT OR REPLACE INTO process_end_records(
                    terminal_id, record_id, host_id, generation, state, updated)
                VALUES('\(TerminalSessionID().rawValue.uuidString)', '\(observedRecord)',
                       '\(observedHost)',
                       '\(seeded.route.current.host.generation.uuidString)', 'observed', 0)
                """)
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await host.endForUpgrade(plan)
            })

            // Exact ORIGINAL observation republishes the one retained receipt and
            // does not submit another end or mint an alternate receipt.
            let probe = UpgradeSubmissionProbe()
            await fixture.installSubmissionProbe(probe)
            try executeSourceSQL(fixture, """
                DELETE FROM process_end_records WHERE terminal_id = '\(observedTerminal)'
                """)
            try fixture.sourceStore.recordObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host)
            let replayed = try await host.endForUpgrade(plan)
            #expect(replayed == retained)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == retained)
            #expect(probe.ptyCount == 0)
            #expect(probe.cleanupCount == 0)
            // The already-published directory receipt remains separate authority.
            let second = try await host.endForUpgrade(plan)
            #expect(second == retained)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            #expect(await local.sessions().isEmpty)
        } catch {
            if let reopened {
                try? await fixture.shutdownHostForSimulatedLoss(reopened)
            }
            await fixture.shutdown()
            throw error
        }
        if let reopened {
            try await fixture.shutdownHostForSimulatedLoss(reopened)
        }
        _ = reopenedLocal
        await fixture.shutdown()
    }

    @Test func endedHistoricalEntryUsesCommittedEvidenceWithoutSourceRestart() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)
            #expect(await fixture.sourceLocal.sessions().isEmpty)
            try await fixture.activateTarget()

            let imported = try await fixture.importForUpgrade(
                .ended(receipt), on: fixture.targetHost, operationID: plan.id)
            #expect(imported.phase == .committed)
            #expect(await fixture.sourceLocal.sessions().isEmpty)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func reviewedRecoveryNeedsCommittedInterruptionEvidence() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let seeded = try await fixture.seedInterruptedSource()
            let second = try await fixture.seedInterruptedSource()
            try await fixture.activateTarget()
            try await fixture.directory.reserveRecovery(seeded.review)

            // The source record is still live: unreachability or a review alone is
            // not committed interruption evidence.
            #expect(await throwsIssue(.recoveryUnavailable) {
                _ = try await fixture.importForUpgrade(
                    .reviewedRecovery(seeded.review), on: fixture.targetHost, operationID: seeded.review.id)
            })
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try await fixture.directory.route(seeded.record.id) == seeded.route)

            try fixture.sourceStore.reconcile(generation: UUID())
            let interrupted = try #require(try fixture.sourceStore.record(id: seeded.record.id))
            #expect(interrupted.terminal.process.isLive == false)
            #expect(interrupted.terminal.retentionReason == .interrupted)

            let imported = try await fixture.importForUpgrade(
                .reviewedRecovery(seeded.review), on: fixture.targetHost, operationID: seeded.review.id)
            let target = try #require(imported.target)
            #expect(imported.phase == .committed)
            #expect(target.terminalID != seeded.route.current.terminalID)
            let targetRecord = try #require(try fixture.targetStore.record(id: seeded.record.id))
            #expect(targetRecord.terminal.id == target.terminalID)
            #expect(targetRecord.terminal.metadata?.customName == "Recovered")
            #expect(targetRecord.terminal.process.isLive)
            #expect(await fixture.sourceLocal.sessions().isEmpty)

            let repeated = try await fixture.importForUpgrade(
                .reviewedRecovery(seeded.review), on: fixture.targetHost, operationID: seeded.review.id)
            #expect(repeated == imported)
            #expect(await fixture.targetHost.sessions().count == 1)

            // A different review reason cannot be substituted for interruption.
            try fixture.sourceStore.reconcile(generation: UUID())
            let natural = HostRecoveryReview(
                id: second.review.id, route: second.review.route,
                context: second.review.context, observedOwner: second.review.observedOwner,
                reason: .naturalExit)
            try await fixture.directory.reserveRecovery(natural)
            #expect(await throwsIssue(.recoveryUnavailable) {
                _ = try await fixture.importForUpgrade(
                    .reviewedRecovery(natural), on: fixture.targetHost, operationID: natural.id)
            })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A supported catalogue that has a generic `.ended` operation and confirmed
    /// cleanup but no owner-observed process-end row is not proof of an ended
    /// source. The owning receipt path must refuse it rather than mint transfer
    /// authority. The input mirrors
    /// `ProcessEndProvenanceTests/weakExitWithCleanupAndGenericEndCannotPublishOrdinaryFact`.
    @Test func weakEndedSourceCannotIssueReceipt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let seeded = try await fixture.seedWeakEndedSource()
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host) == false)

            let context = HostRecreateContext(
                recordID: seeded.record.id,
                metadata: seeded.record.terminal.metadata ?? SessionMetadata(),
                restoration: .shell(directory: seeded.record.terminal.workingDirectory),
                sourceRevision: try fixture.sourceStore.upgradeContextRevision(
                    recordID: seeded.record.id))
            let plan = HostUpgradePlan(id: UUID(), route: seeded.route,
                                       target: fixture.targetBuild, context: context)
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(plan)

            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.sourceHost.endForUpgrade(plan)
            })
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try await fixture.directory.route(seeded.record.id) == seeded.route)
            #expect(try fixture.sourceStore.isAttemptTransferred(
                terminalID: seeded.route.current.terminalID) == false)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state
                != .ended)
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host) == false)
            #expect(await fixture.sourceLocal.sessions().isEmpty)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The same weak evidence must not authorize a reviewed-recovery target pin
    /// or spawn. Any baseline spawn is an owned target child and is terminated
    /// and observed non-live before the fixture paths are removed.
    @Test func weakEndedRecoveryCannotPinOrSpawn() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let seeded = try await fixture.seedWeakEndedSource()
            try await fixture.activateTarget()
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host) == false)
            let context = HostRecreateContext(
                recordID: seeded.record.id,
                metadata: seeded.record.terminal.metadata ?? SessionMetadata(),
                restoration: .shell(directory: seeded.record.terminal.workingDirectory),
                sourceRevision: try fixture.sourceStore.upgradeContextRevision(
                    recordID: seeded.record.id))
            let review = HostRecoveryReview(
                id: UUID(), route: seeded.route, context: context,
                observedOwner: seeded.route.current.host, reason: .naturalExit)
            try await fixture.directory.reserveRecovery(review)
            #expect(try await fixture.directory.targetOperation(review.id)?.terminalID == nil)

            #expect(await throwsIssue(.recoveryUnavailable) {
                _ = try await fixture.importForUpgrade(
                    .reviewedRecovery(review), on: fixture.targetHost, operationID: review.id)
            })
            let operation = try await fixture.directory.targetOperation(review.id)
            #expect(operation?.terminalID == nil)
            #expect(operation?.started == false)
            #expect(try await fixture.directory.route(seeded.record.id) == seeded.route)
            #expect(try await fixture.directory.lifecycleStatus(review.id)?.phase
                == .authorizedRecovery)
            #expect(try fixture.sourceStore.isAttemptTransferred(
                terminalID: seeded.route.current.terminalID) == false)

            // A regressed pin may already have started a controlled target child.
            // Teardown performs the real child join and retains the fixture when
            // that join is inconclusive; never discard the join result and delete.
            if let pinned = operation?.terminalID {
                try? await fixture.targetHost.terminateForQuit([pinned])
            }
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A positive controlled end plus the exact original attempt authorizes one
    /// receipt and one import. Wrong record, terminal, Host or generation and an
    /// `.intent`-only provenance row all refuse.
    @Test func observedEndedSourceAndRecoveryUseExactOriginalAttempt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: terminal.id))
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host))

            // A wrong generation, Host, terminal or record is not proof, even
            // though an observed row exists for the true original attempt.
            let wrongGeneration = HostReference(hostID: plan.route.current.host.hostID,
                                                generation: UUID())
            #expect(throws: SessionStoreError.self) {
                _ = try fixture.sourceStore.hasObservedProcessEnd(
                    recordID: recordID, terminalID: terminal.id,
                    host: wrongGeneration)
            }
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: recordID,
                terminalID: TerminalSessionID(),
                host: plan.route.current.host) == false)
            // A row that names another generation fails closed rather than
            // reporting "absent".
            #expect(throws: SessionStoreError.self) {
                _ = try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: terminal.id,
                    host: wrongGeneration)
            }

            // A wrong record identity against the same terminal must fail closed.
            #expect(throws: SessionStoreError.self) {
                _ = try fixture.sourceStore.processEndRecord(
                    recordID: SessionRecordID(),
                    terminalID: terminal.id,
                    host: plan.route.current.host)
            }

            try await fixture.activateTarget()
            let imported = try await fixture.importForUpgrade(
                .ended(receipt), on: fixture.targetHost, operationID: plan.id)
            #expect(imported.phase == .committed)
            let repeated = try await fixture.importForUpgrade(
                .ended(receipt), on: fixture.targetHost, operationID: plan.id)
            #expect(repeated == imported)
            #expect(await fixture.targetLocal.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// An `.intent`-only provenance row (a durable destructive intent, no owner
    /// observation) cannot issue a receipt or authorize recovery.
    @Test func intentOnlyProvenanceCannotIssueReceipt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let seeded = try await fixture.seedWeakEndedSource()
            let host = seeded.route.current.host
            // Replace absence with a durable intent-only row.
            try executeSourceSQL(fixture, """
                INSERT OR REPLACE INTO process_end_records(
                    terminal_id, record_id, host_id, generation, state, updated)
                VALUES('\(seeded.route.current.terminalID.rawValue.uuidString)',
                       '\(seeded.record.id.rawValue.uuidString)',
                       '\(host.hostID.uuidString)',
                       '\(host.generation.uuidString)', 'intent', 0)
                """)
            #expect(try fixture.sourceStore.processEndRecord(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID, host: host)?.state == .intent)
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID, host: host) == false)

            let plan = HostUpgradePlan(
                id: UUID(), route: seeded.route,
                target: fixture.targetBuild,
                context: HostRecreateContext(
                    recordID: seeded.record.id,
                    metadata: seeded.record.terminal.metadata ?? SessionMetadata(),
                    restoration: .shell(directory: seeded.record.terminal.workingDirectory),
                    sourceRevision: try fixture.sourceStore.upgradeContextRevision(
                        recordID: seeded.record.id)))
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(plan)
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.sourceHost.endForUpgrade(plan)
            })
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.isAttemptTransferred(
                terminalID: seeded.route.current.terminalID) == false)
            #expect(try await fixture.directory.route(seeded.record.id) == seeded.route)
            #expect(try fixture.sourceStore.processEndRecord(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID, host: host)?.state == .intent)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Legitimate ordinary interruption still recovers without fabricating an
    /// observed end: no maintenance admission exists, so the fence is inert.
    @Test func ordinaryInterruptedRecoveryNeedsNoFabricatedObservedEnd() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let seeded = try await fixture.seedInterruptedSource()
            #expect(try fixture.sourceStore.processEndRecord(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host) == nil)
            try fixture.sourceStore.reconcile(generation: UUID())
            let interrupted = try #require(try fixture.sourceStore.record(id: seeded.record.id))
            #expect(interrupted.terminal.process == .interrupted)
            #expect(interrupted.terminal.retentionReason == .interrupted)
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host) == false)
            try await fixture.activateTarget()
            try await fixture.directory.reserveRecovery(seeded.review)
            let imported = try await fixture.importForUpgrade(
                .reviewedRecovery(seeded.review), on: fixture.targetHost, operationID: seeded.review.id)
            #expect(imported.phase == .committed)
            #expect(try fixture.sourceStore.hasObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host) == false)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(await fixture.targetLocal.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Valid-layout identity matrix at the two consumers that consume a fresh
    /// source-end decision: the owner receipt and non-interrupted reviewed
    /// recovery. The retained-receipt replay path is separate coverage and is not
    /// a substitute. A row that names another record, Host or generation is a
    /// typed storage fault; an intent-only, another-terminal or absent row is
    /// unconfirmed/recovery-unavailable evidence, never a positive. Every case
    /// keeps the other authority valid so it reaches the intended provenance read.
    @Test func mismatchedProvenanceRowsAreTypedStorageFailuresAtOwnerBoundaries() async throws {
        // Fresh source-end RECEIPT consumer: no retained transfer row is read.
        do {
            let fixture = try await UpgradeFixture.make()
            do {
                let seeded = try await fixture.seedWeakEndedSource()
                let recordID = seeded.record.id
                let terminalID = seeded.route.current.terminalID
                let host = seeded.route.current.host
                let context = HostRecreateContext(
                    recordID: recordID,
                    metadata: seeded.record.terminal.metadata ?? SessionMetadata(),
                    restoration: .shell(directory: seeded.record.terminal.workingDirectory),
                    sourceRevision: try fixture.sourceStore.upgradeContextRevision(
                        recordID: recordID))
                let plan = HostUpgradePlan(id: UUID(), route: seeded.route,
                                           target: fixture.targetBuild, context: context)
                try await fixture.directory.reserveUpgrade(plan)
                try await fixture.directory.advance(
                    HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                      source: plan.route.current, target: nil, issue: nil),
                    expected: .prepared)
                _ = try await fixture.directory.admitSourceEnd(plan)
                let operationID = try #require(
                    try fixture.sourceStore.operationID(terminalID: terminalID))
                let operation = try #require(try fixture.sourceStore.operation(id: operationID))
                let probe = UpgradeSubmissionProbe()
                await fixture.installSubmissionProbe(probe)
                let submissionsBefore = await fixture.sourceHost.upgradeSubmissionCountsForTesting()
                let revisionBefore = try await fixture.directory.snapshot().revision
                func expectReceiptRefused(_ issue: HostLifecycleIssue) async throws {
                    #expect(await throwsIssue(issue) {
                        _ = try await fixture.sourceHost.endForUpgrade(plan)
                    })
                    #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
                    #expect(try fixture.sourceStore.isAttemptTransferred(
                        terminalID: terminalID) == false)
                    #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
                    #expect(try await fixture.directory.route(recordID) == seeded.route)
                    #expect(try await fixture.directory.lifecycleStatus(plan.id)?.phase
                        == .endingSource)
                    #expect(try await fixture.directory.lifecycleStatus(plan.id)?.target == nil)
                    #expect(try fixture.sourceStore.attemptCleanup(
                        recordID: recordID, terminalID: terminalID,
                        host: host) == .confirmed)
                    #expect(try fixture.sourceStore.operation(id: operationID) == operation)
                    #expect(try await fixture.directory.snapshot().revision == revisionBefore)
                    #expect(await fixture.sourceLocal.sessions().isEmpty)
                    #expect(probe.ptyCount == 0)
                    #expect(probe.cleanupCount == 0)
                    #expect(await fixture.sourceHost.upgradeSubmissionCountsForTesting().end
                        == submissionsBefore.end)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: recordID,
                    hostID: host.hostID, generation: UUID())
                try await expectReceiptRefused(.storageUnavailable)
                #expect(throws: SessionStoreError.self) {
                    _ = try fixture.sourceStore.processEndRecord(
                        recordID: recordID, terminalID: terminalID, host: host)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: SessionRecordID(),
                    hostID: host.hostID, generation: host.generation)
                try await expectReceiptRefused(.storageUnavailable)
                #expect(throws: SessionStoreError.self) {
                    _ = try fixture.sourceStore.processEndRecord(
                        recordID: recordID, terminalID: terminalID, host: host)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: recordID,
                    hostID: UUID(), generation: host.generation)
                try await expectReceiptRefused(.storageUnavailable)
                #expect(throws: SessionStoreError.self) {
                    _ = try fixture.sourceStore.processEndRecord(
                        recordID: recordID, terminalID: terminalID, host: host)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: recordID,
                    hostID: host.hostID, generation: host.generation, state: "intent")
                try await expectReceiptRefused(.sourceEndUnconfirmed)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: terminalID, host: host)?.state == .intent)

                try executeSourceSQL(fixture, """
                    DELETE FROM process_end_records
                    WHERE terminal_id = '\(terminalID.rawValue.uuidString)';
                    """)
                let otherTerminal = TerminalSessionID()
                try writeProcessEndProvenance(
                    fixture, terminalID: otherTerminal, recordID: recordID,
                    hostID: host.hostID, generation: host.generation)
                try await expectReceiptRefused(.sourceEndUnconfirmed)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: terminalID, host: host) == nil)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: otherTerminal,
                    host: host)?.state == .observed)

                try executeSourceSQL(fixture, "DELETE FROM process_end_records;")
                try await expectReceiptRefused(.sourceEndUnconfirmed)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: terminalID, host: host) == nil)

                // Exact positive control: the fresh receipt path still returns
                // the one durable receipt without a destructive submission.
                try fixture.sourceStore.recordObservedProcessEnd(
                    recordID: recordID, terminalID: terminalID, host: host)
                let receipt = try await fixture.sourceHost.endForUpgrade(plan)
                #expect(receipt.operationID == plan.id)
                #expect(receipt.source == plan.route.current)
                #expect(receipt.context == plan.context)
                #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
                #expect(try fixture.sourceStore.isAttemptTransferred(
                    terminalID: terminalID))
                #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state
                    == .ended)
                #expect(probe.ptyCount == 0)
                #expect(probe.cleanupCount == 0)
                #expect(await fixture.sourceHost.upgradeSubmissionCountsForTesting().end
                    == submissionsBefore.end)
                #expect(await fixture.sourceLocal.sessions().isEmpty)
            } catch {
                await fixture.shutdown()
                throw error
            }
            await fixture.shutdown()
        }

        // Non-interrupted reviewed-recovery consumer, including the owning RPC
        // surface and the exact positive commit.
        do {
            let fixture = try await UpgradeFixture.make()
            do {
                let seeded = try await fixture.seedWeakEndedSource()
                try await fixture.activateTarget()
                let recordID = seeded.record.id
                let terminalID = seeded.route.current.terminalID
                let host = seeded.route.current.host
                let review = HostRecoveryReview(
                    id: UUID(), route: seeded.route,
                    context: HostRecreateContext(
                        recordID: recordID,
                        metadata: seeded.record.terminal.metadata ?? SessionMetadata(),
                        restoration: .shell(directory: seeded.record.terminal.workingDirectory),
                        sourceRevision: try fixture.sourceStore.upgradeContextRevision(
                            recordID: recordID)),
                    observedOwner: host, reason: .naturalExit)
                try await fixture.directory.reserveRecovery(review)
                try fixture.startRPC()
                let targetClient = try #require(fixture.targetClient)
                let revisionBefore = try await fixture.directory.snapshot().revision
                let spawnsBefore = await fixture.targetHost
                    .upgradeSubmissionCountsForTesting().importSpawn
                func expectRecoveryRefused(_ issue: HostLifecycleIssue) async throws {
                    #expect(await throwsIssue(issue) {
                        _ = try await fixture.importForUpgrade(
                            .reviewedRecovery(review), on: fixture.targetHost, operationID: review.id)
                    })
                    #expect(await throwsIssue(issue) {
                        _ = try await fixture.importThroughRPC(
                            targetClient, on: fixture.targetHost,
                            .reviewedRecovery(review), operationID: review.id)
                    })
                    let operation = try await fixture.directory.targetOperation(review.id)
                    #expect(operation?.terminalID == nil)
                    #expect(operation?.started == false)
                    #expect(operation?.committed == false)
                    #expect(try await fixture.directory.route(recordID) == seeded.route)
                    #expect(try await fixture.directory.lifecycleStatus(review.id)?.phase
                        == .authorizedRecovery)
                    #expect(try await fixture.directory.lifecycleStatus(review.id)?.target == nil)
                    #expect(try fixture.sourceStore.isAttemptTransferred(
                        terminalID: terminalID) == false)
                    #expect(try fixture.sourceStore.attemptCleanup(
                        recordID: recordID, terminalID: terminalID,
                        host: host) == .confirmed)
                    #expect(try await fixture.directory.snapshot().revision == revisionBefore)
                    #expect(await fixture.targetLocal.sessions().isEmpty)
                    #expect(await fixture.targetHost
                        .upgradeSubmissionCountsForTesting().importSpawn == spawnsBefore)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: recordID,
                    hostID: host.hostID, generation: UUID())
                try await expectRecoveryRefused(.storageUnavailable)
                #expect(throws: SessionStoreError.self) {
                    _ = try fixture.sourceStore.processEndRecord(
                        recordID: recordID, terminalID: terminalID, host: host)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: SessionRecordID(),
                    hostID: host.hostID, generation: host.generation)
                try await expectRecoveryRefused(.storageUnavailable)
                #expect(throws: SessionStoreError.self) {
                    _ = try fixture.sourceStore.processEndRecord(
                        recordID: recordID, terminalID: terminalID, host: host)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: recordID,
                    hostID: UUID(), generation: host.generation)
                try await expectRecoveryRefused(.storageUnavailable)
                #expect(throws: SessionStoreError.self) {
                    _ = try fixture.sourceStore.processEndRecord(
                        recordID: recordID, terminalID: terminalID, host: host)
                }

                try writeProcessEndProvenance(
                    fixture, terminalID: terminalID, recordID: recordID,
                    hostID: host.hostID, generation: host.generation, state: "intent")
                try await expectRecoveryRefused(.recoveryUnavailable)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: terminalID, host: host)?.state == .intent)

                try executeSourceSQL(fixture, """
                    DELETE FROM process_end_records
                    WHERE terminal_id = '\(terminalID.rawValue.uuidString)';
                    """)
                let otherTerminal = TerminalSessionID()
                try writeProcessEndProvenance(
                    fixture, terminalID: otherTerminal, recordID: recordID,
                    hostID: host.hostID, generation: host.generation)
                try await expectRecoveryRefused(.recoveryUnavailable)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: terminalID, host: host) == nil)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: otherTerminal,
                    host: host)?.state == .observed)

                try executeSourceSQL(fixture, "DELETE FROM process_end_records;")
                try await expectRecoveryRefused(.recoveryUnavailable)
                #expect(try fixture.sourceStore.processEndRecord(
                    recordID: recordID, terminalID: terminalID, host: host) == nil)

                // Exact positive control: one target attempt is pinned and
                // spawned; the owning RPC repeat returns it without another spawn.
                try fixture.sourceStore.recordObservedProcessEnd(
                    recordID: recordID, terminalID: terminalID, host: host)
                let imported = try await fixture.importForUpgrade(
                    .reviewedRecovery(review), on: fixture.targetHost, operationID: review.id)
                let target = try #require(imported.target)
                #expect(imported.phase == .committed)
                #expect(target.host.hostID == fixture.targetRuntime.hostID)
                #expect(target.terminalID != terminalID)
                #expect(try await fixture.directory.route(recordID)?.current == target)
                #expect(await fixture.targetLocal.sessions().count == 1)
                #expect(await fixture.targetHost
                    .upgradeSubmissionCountsForTesting().importSpawn == spawnsBefore + 1)
                let repeated = try await fixture.importThroughRPC(
                    targetClient, on: fixture.targetHost,
                    .reviewedRecovery(review), operationID: review.id)
                #expect(repeated == imported)
                #expect(await fixture.targetHost
                    .upgradeSubmissionCountsForTesting().importSpawn == spawnsBefore + 1)
            } catch {
                await fixture.shutdown()
                throw error
            }
            await fixture.shutdown()
        }
    }

    /// The positive non-interrupted reviewed-recovery branch needs the exact
    /// owner-observed row: absent observation is recoveryUnavailable, and the
    /// exact original row commits one target attempt.
    @Test func reviewedRecoveryUsesExactObservedEndWithoutInterruption() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let seeded = try await fixture.seedWeakEndedSource()
            try await fixture.activateTarget()
            let review = HostRecoveryReview(
                id: UUID(), route: seeded.route,
                context: HostRecreateContext(
                    recordID: seeded.record.id,
                    metadata: seeded.record.terminal.metadata ?? SessionMetadata(),
                    restoration: .shell(directory: seeded.record.terminal.workingDirectory),
                    sourceRevision: try fixture.sourceStore.upgradeContextRevision(
                        recordID: seeded.record.id)),
                observedOwner: seeded.route.current.host, reason: .naturalExit)
            try await fixture.directory.reserveRecovery(review)
            // Missing observation is still an unavailable recovery, not a
            // storage error.
            #expect(await throwsIssue(.recoveryUnavailable) {
                _ = try await fixture.importForUpgrade(
                    .reviewedRecovery(review), on: fixture.targetHost, operationID: review.id)
            })
            #expect(try await fixture.directory.targetOperation(review.id)?.terminalID == nil)

            try fixture.sourceStore.recordObservedProcessEnd(
                recordID: seeded.record.id,
                terminalID: seeded.route.current.terminalID,
                host: seeded.route.current.host)
            let imported = try await fixture.importForUpgrade(
                .reviewedRecovery(review), on: fixture.targetHost, operationID: review.id)
            #expect(imported.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(try await fixture.directory.route(seeded.record.id)?.current
                == imported.target)
            #expect(try fixture.sourceStore.isAttemptTransferred(
                terminalID: seeded.route.current.terminalID) == false)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(await fixture.targetLocal.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Two end callers join one held owner flight and produce exactly one
    /// original end submission. Two import callers then join one held import and
    /// produce exactly one target spawn. Evidence is explicit gates, join
    /// counters and owner submission counters, not receipt equality alone.
    @Test func concurrentObservedEndAndImportJoinOneAttempt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let endGate = fixture.gate()
            await sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                await endGate.wait()
            }
            let first = fixture.call { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(endGate.reached))
            let second = fixture.call { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForUpgradeJoin(sourceHost, endJoins: 1))
            let endFlights = await sourceHost.upgradeFlightCountsForTesting()
            #expect(endFlights.end == 1)
            endGate.release()
            let receipts = try await [first.value, second.value]
            #expect(receipts[0] == receipts[1])
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipts[0])
            let endCounts = await sourceHost.upgradeSubmissionCountsForTesting()
            #expect(endCounts.end == 1)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                  source: plan.route.current, target: nil, issue: nil),
                expected: .endingSource)
            try await fixture.activateTarget()

            let targetHost = fixture.targetHost
            let importGate = fixture.gate()
            await targetHost.setManagedImportStartBarrierForTesting { _ in
                await importGate.wait()
            }
            // Direct owner calls inside registered fixture callers: fixture
            // observation state is serialized to the test task, so teardown's
            // joined-flight snapshot covers these exact import children.
            let firstImport = fixture.call {
                try await targetHost.importForUpgrade(.ended(receipts[0]),
                                                      operationID: plan.id)
            }
            #expect(await waitForSignal(importGate.reached))
            let secondImport = fixture.call {
                try await targetHost.importForUpgrade(.ended(receipts[0]),
                                                      operationID: plan.id)
            }
            #expect(await waitForUpgradeJoin(targetHost, importJoins: 1))
            let importFlights = await targetHost.upgradeFlightCountsForTesting()
            #expect(importFlights.import == 1)
            #expect(await fixture.targetLocal.sessions().count == 1)
            importGate.release()
            let imports = try await [firstImport.value, secondImport.value]
            #expect(imports[0] == imports[1])
            #expect(imports[0].phase == .committed)
            #expect(await fixture.targetLocal.sessions().count == 1)
            let importCounts = await targetHost.upgradeSubmissionCountsForTesting()
            #expect(importCounts.importSpawn == 1)
            #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: terminal.id))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A cancelled waiter joins the held owner flight without cancelling it or
    /// causing a second destructive submission or receipt.
    @Test func cancelledObservedEndWaiterStillJoinsOwnedResult() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let gate = fixture.gate()
            await sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let owner = fixture.call { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(gate.reached))
            let cancelled = fixture.call { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForUpgradeJoin(sourceHost, endJoins: 1))
            cancelled.cancel()
            gate.release()
            let receipt = try await owner.value
            // The cancelled joiner may surface cancellation, but it must not
            // cancel the owned operation or authorize another submission.
            _ = await cancelled.result
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: terminal.id))
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            let counts = await sourceHost.upgradeSubmissionCountsForTesting()
            #expect(counts.end == 1)
            // Exactly one durable receipt row exists.
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func failedCleanupCannotBeLaunderedByANewOperation() async throws {
        let service = try OpenCodeServiceFixture.make(mode: "slow-interrupt-failure")
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let context = try await fixture.sourceHost.reviewForUpgrade(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            let route = try #require(try await fixture.directory.route(recordID))

            // The process ends but its owned execution cleanup is explicitly
            // unconfirmed. The catalogue operation is generically `.ended`; that
            // is not a cleanup receipt.
            try await installUnconfirmedOpenCodeCleanup(service, fixture: fixture,
                                                        terminal: terminal.id)
            let cleanupFailed: Bool
            do {
                try await fixture.sourceHost.terminateForQuit([terminal.id])
                cleanupFailed = false
            } catch { cleanupFailed = true }
            #expect(cleanupFailed)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == false)

            // A fresh review must not treat the generic catalogue `.ended` row as
            // proof that the owned execution cleanup was confirmed.
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.sourceHost.reviewForUpgrade(
                    recordID: recordID, restoration: .shell(directory: "/tmp"))
            })

            // Even a fabricated/new operation for the same historical attempt can
            // only reuse that attempt's unresolved cleanup state.
            let second = HostUpgradePlan(id: UUID(), route: route,
                                         target: fixture.targetBuild, context: context)
            try await fixture.directory.reserveUpgrade(second)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: second.id, phase: .endingSource,
                                  source: second.route.current, target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(second)
            #expect(await throwsIssue(.sourceEndUnconfirmed) {
                _ = try await fixture.sourceHost.endForUpgrade(second)
            })
            #expect(try await fixture.directory.sourceEnd(operationID: second.id) == nil)
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try await fixture.directory.route(recordID) == second.route)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sourceContextChangeBeforeAdmissionHasZeroEffect() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedSourceEndPreAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            try bumpSourceContextRevision(fixture, recordID: recordID)
            releaseContinuation.yield(())
            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A changed source context was admitted")
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(await fixture.sourceHost.hasSourceEndFenceForTesting() == false)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sourceContextCounterChangeAfterAdmissionRejectsReceipt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            try bumpSourceContextRevision(fixture, recordID: recordID)
            releaseContinuation.yield(())
            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A context counter change after admission produced a receipt")
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            // The last destructive admission rechecks the exact context. A stale
            // review must not terminate the source under the old one.
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The mutation ownership check suspends on the directory actor. A mutation
    /// that starts before the source-end admission must be refused when it resumes
    /// after the record fence is set, instead of writing a new context that the
    /// already-admitted termination cannot observe.
    @Test func inflightMetadataMutationCannotCrossSourceEndAdmission() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            try await fixture.sourceHost.mutateMetadata(terminal.id, mutation: .rename("Reviewed"))
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost

            let mutationReached = SignalFlag()
            let (releaseMutation, mutationContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedMutationValidationBarrierForTesting {
                mutationReached.fire()
                var iterator = releaseMutation.makeAsyncIterator()
                _ = await iterator.next()
            }
            let mutation = Task {
                try await sourceHost.mutateMetadata(terminal.id, mutation: .rename("Inflight"))
            }
            #expect(await waitForSignal(mutationReached))

            let admitted = SignalFlag()
            let (releaseEnd, endContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                admitted.fire()
                var iterator = releaseEnd.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(admitted))

            // The fence now covers this record. Releasing the already-inflight
            // mutation must fail rather than replace the admitted context.
            mutationContinuation.yield(())
            let mutationResult = await mutation.result
            guard case .failure(let mutationError) = mutationResult else {
                Issue.record("An inflight metadata mutation crossed the source-end fence")
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(mutationError) == .wrongOwner)

            endContinuation.yield(())
            let receipt = try await ended.value
            #expect(receipt.context == plan.context)
            #expect(receipt.source == plan.route.current)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.metadata?.customName == "Reviewed")
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == false)
            #expect(await fixture.sourceHost.hasSourceEndFenceForTesting() == false)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Status snapshots are a production writer of the reviewed harness/root/
    /// configuration context. A genuinely new verified binding must be committed
    /// and force a fresh review instead of being frozen into the old receipt.
    @Test func verifiedRecoveryTargetChangesAfterAdmissionRequireFreshReview() async throws {
        try await exerciseTargetChangeAfterAdmission(
            sessionID: HarnessSessionID("ses_root_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")),
            launchDirectory: "/private/tmp/received-root-change",
            isStored: { $0.openCodeResume?.launch.workingDirectory == "/private/tmp/received-root-change" })
        try await exerciseTargetChangeAfterAdmission(
            sessionID: HarnessSessionID("ses_storage_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")),
            dataHome: "/private/tmp/received-data-home",
            isStored: { $0.openCodeResume?.launch.dataHome == "/private/tmp/received-data-home" })
        let sessionID = HarnessSessionID("ses_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
        try await exerciseTargetChangeAfterAdmission(
            sessionID: sessionID,
            isStored: {
                $0.harnessSessionID == sessionID && $0.openCodeResume?.sessionID == sessionID
            })
    }

    private func exerciseTargetChangeAfterAdmission(
        sessionID: HarnessSessionID,
        launchDirectory: String? = nil,
        dataHome: String? = nil,
        isStored: @escaping @Sendable (TerminalSession) -> Bool
    ) async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))

            try await sendVerifiedOpenCodeBinding(
                fixture, terminalID: terminal.id, sessionID: sessionID,
                launchDirectory: launchDirectory, dataHome: dataHome)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            let deadline = ContinuousClock.now + .seconds(3)
            var committed = false
            while ContinuousClock.now < deadline {
                if let stored = try fixture.sourceStore.record(id: recordID),
                   try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                    > plan.context.sourceRevision,
                   isStored(stored.terminal) {
                    committed = true
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(committed)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.activity?.status.agent == .working)

            releaseContinuation.yield(())
            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A changed recovery target produced a source-end receipt")
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(await fixture.sourceHost.hasSourceEndFenceForTesting() == false)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Ownership validation suspends on the directory actor. A verified binding
    /// committed during that await must be seen before the cleanup intent or any
    /// destructive work starts.
    @Test func verifiedBindingChangeDuringOwnerAdmissionHasNoDestructiveEffect() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sessionID = HarnessSessionID("ses_owner_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let sourceHost = fixture.sourceHost
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedSourceEndOwnerAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))

            try await applyVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                   sessionID: sessionID)
            #expect(await waitForStoredBinding(fixture, recordID: recordID,
                                               above: plan.context.sourceRevision,
                                               sessionID: sessionID))

            releaseContinuation.yield(())
            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding change during owner admission produced a receipt")
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.harnessSessionID == sessionID)
            #expect(stored.terminal.openCodeResume?.sessionID == sessionID)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The owned execution cleanup is destructive too. A binding committed while
    /// it is in flight must be preserved, stop the PTY admission, and leave no
    /// false receipt for the old target.
    @Test func verifiedBindingChangeDuringOwnedCleanupAdmissionRejectsReceipt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sessionID = HarnessSessionID("ses_cleanup_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let sourceHost = fixture.sourceHost
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceLocal.setCleanupAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))

            try await applyVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                   sessionID: sessionID)
            #expect(await waitForStoredBinding(fixture, recordID: recordID,
                                               above: plan.context.sourceRevision,
                                               sessionID: sessionID))

            releaseContinuation.yield(())
            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding change during owned cleanup produced a receipt")
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == .unconfirmed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.harnessSessionID == sessionID)
            #expect(stored.terminal.openCodeResume?.sessionID == sessionID)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 1: the actual HostedTerminal accepts a new verified binding
    /// while the throttled publication still exposes the reviewed catalogue
    /// fact. The reviewed termination must not submit any cleanup or PTY effect.
    @Test func liveBindingBeforePublicationCannotBeEndedFromReviewedCatalogue() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let sessionID = HarnessSessionID("ses_live_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.harnessSessionID == nil)
            #expect(stored.terminal.openCodeResume == nil)
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                == plan.context.sourceRevision)

            let result = await Task { try await sourceHost.endForUpgrade(plan) }.result
            guard case .failure(let error) = result else {
                Issue.record("A live binding absent from the catalogue produced a receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            let final = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(final.terminal.harnessSessionID == sessionID)
            #expect(final.terminal.openCodeResume?.sessionID == sessionID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 2: a binding accepted after directory/catalogue validation but
    /// before the first cleanup submission stops at the actual permit.
    @Test func liveBindingAfterCatalogueValidationStopsBeforeCleanup() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let sessionID = HarnessSessionID("ses_gap_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedSourceEndOwnerAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == nil)
            releaseContinuation.yield(())

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding after catalogue validation produced a receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == sessionID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 2/6: the binding changes at the owned registry's submission
    /// boundary, after its catalogue validation and before any cleanup effect.
    @Test func liveBindingDuringRegistryWaitHasNoOwnedCleanupEffect() async throws {
        let service = try OpenCodeServiceFixture.make(mode: "ready")
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            try await installOpenCodeCleanupLease(service, fixture: fixture,
                                                  terminal: terminal.id, survivor: false,
                                                  bindLease: false)
            #expect(await waitForServiceEvent(service, prefix: "start"))
            let registry = try #require(await fixture.sourceLocal.openCodeServicesForTesting())
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await registry.setSubmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let sourceHost = fixture.sourceHost
            let sessionID = HarnessSessionID("ses_wait_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == nil)
            #expect(try await fixture.sourceLocal.sourceEndLiveState(terminal.id).stamp > 0)
            releaseContinuation.yield(())

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding during the registry wait produced a receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == .unconfirmed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            let events = try service.events()
            #expect(events.contains(where: { $0.hasPrefix("eof") }) == false, "events: \(events)")
            #expect(events.contains(where: { $0.hasPrefix("interrupt:") }) == false, "events: \(events)")
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 3: the owned cleanup completed, then a binding is accepted
    /// before the PTY queue boundary. No PTY effect or old receipt may follow.
    @Test func liveBindingAfterCleanupRejectsPTYAndReceipt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let sessionID = HarnessSessionID("ses_post_cleanup_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceLocal.setCleanupAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == nil)
            releaseContinuation.yield(())

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A post-cleanup binding produced a source-end receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == .unconfirmed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == sessionID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 4: a cleanup interrupt is already admitted and in flight when
    /// the binding changes. The partial effect remains, but no remaining release
    /// or PTY is submitted and no stale receipt is returned.
    @Test func bindingDuringAdmittedCleanupStopsRemainingEffectsAndReceipt() async throws {
        let service = try OpenCodeServiceFixture.make(mode: "hold-interrupt")
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            try await installOpenCodeCleanupLease(service, fixture: fixture,
                                                  terminal: terminal.id, survivor: true)
            #expect(await waitForServiceEvent(service, prefix: "start"))
            let registry = try #require(await fixture.sourceLocal.openCodeServicesForTesting())
            let sessionID = HarnessSessionID("ses_interrupt_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let sourceHost = fixture.sourceHost
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForEndingOperation(registry))
            #expect(await waitForServiceEvent(service, prefix: "interrupt:"))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            try releaseServiceHold(service, named: "interrupt-release")

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding during admitted cleanup produced a receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == .unconfirmed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect((try service.events()).contains(where: { $0.hasPrefix("eof") }) == false)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == sessionID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 5: the PTY effect is already admitted when a verified binding
    /// arrives. Shutdown may complete, but its final facts survive and the old
    /// receipt is refused.
    @Test func bindingAfterPTYSubmissionSurvivesFinalDrainWithoutReceipt() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "trap '' HUP TERM; sleep 5"],
                workingDirectory: "/tmp", title: "late binding", harness: .shell))
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let sourceHost = fixture.sourceHost
            let sessionID = HarnessSessionID("ses_final_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            let terminating = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < terminating,
                  try await fixture.sourceLocal.liveSessionForTesting(terminal.id).process != .terminating {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try await fixture.sourceLocal.liveSessionForTesting(terminal.id).process == .terminating)
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding after PTY submission produced a stale receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == false)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == .confirmed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            let final = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(final.terminal.harnessSessionID == sessionID)
            #expect(final.terminal.openCodeResume?.sessionID == sessionID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 6: after the permit is armed, B then A must not revalidate the
    /// old review. The final live fact equals the reviewed one, but the stamped
    /// permit stays invalid.
    @Test func bindingRoundTripAfterPermitArmStaysInvalid() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let original = HarnessSessionID("ses_sticky_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let priorRevision = try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
            try await applyVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                   sessionID: original)
            #expect(await waitForStoredBinding(fixture, recordID: recordID,
                                               above: priorRevision, sessionID: original))
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID, restoration: nil)
            guard case .openCode = plan.context.restoration else {
                Issue.record("The original verified binding was not reviewed")
                await fixture.shutdown()
                return
            }
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedSourceEndOwnerAdmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let sourceHost = fixture.sourceHost
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            let intermediate = HarnessSessionID("ses_sticky_b_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: intermediate)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: intermediate))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: original)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: original))
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID
                == original)
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                == plan.context.sourceRevision)
            releaseContinuation.yield(())

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("An A-to-B-to-A binding round trip produced a receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 2: the owned execution request is prepared but not submitted.
    /// A verified binding accepted at that exact point must suppress the HTTP
    /// interrupt submission itself, not merely a later release or PTY effect.
    @Test func preparedOwnedCleanupSubmissionRejectsBindingAtTheAdmissionGap() async throws {
        let service = try OpenCodeServiceFixture.make(mode: "ready")
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            try await installOpenCodeCleanupLease(service, fixture: fixture,
                                                  terminal: terminal.id, survivor: true)
            #expect(await waitForServiceEvent(service, prefix: "start"))
            let registry = try #require(await fixture.sourceLocal.openCodeServicesForTesting())
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await registry.setAdmissionSubmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let sourceHost = fixture.sourceHost
            let sessionID = HarnessSessionID("ses_submit_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == nil)
            releaseContinuation.yield(())

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding before interrupt submission produced a receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            let events = try service.events()
            #expect(events.contains(where: { $0.hasPrefix("interrupt:") }) == false,
                    "events: \(events)")
            #expect(events.contains(where: { $0.hasPrefix("eof") }) == false,
                    "events: \(events)")
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: plan.route.current.host) == .unconfirmed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == sessionID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 2: lease/claim removal and the resulting drain are one
    /// synchronously admitted submission. A binding accepted before that point
    /// leaves the lease, its drain and the service process untouched.
    @Test func preparedLeaseReleaseSubmissionRejectsBindingBeforeRemoval() async throws {
        let service = try OpenCodeServiceFixture.make(mode: "ready")
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            try await installOpenCodeCleanupLease(service, fixture: fixture,
                                                  terminal: terminal.id, survivor: false,
                                                  bindLease: false)
            #expect(await waitForServiceEvent(service, prefix: "start"))
            let registry = try #require(await fixture.sourceLocal.openCodeServicesForTesting())
            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await registry.setAdmissionSubmissionBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let sourceHost = fixture.sourceHost
            let sessionID = HarnessSessionID("ses_release_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            releaseContinuation.yield(())

            let result = await ended.result
            guard case .failure(let error) = result else {
                Issue.record("A binding before lease release produced a receipt")
                await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
                await fixture.shutdown()
                return
            }
            #expect(lifecycleIssue(error) == .staleReview)
            let events = try service.events()
            #expect(events.contains(where: { $0.hasPrefix("eof") }) == false,
                    "events: \(events)")
            #expect(events.contains(where: { $0.hasPrefix("interrupt:") }) == false,
                    "events: \(events)")
            #expect(await fixture.sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == sessionID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Acceptance 6: a publication emitted with reviewed facts A can be delayed
    /// until after the owner directly reconciled verified facts B. The stale
    /// publication must not roll B or its context revision back while a source
    /// end awaits the next admission.
    @Test func delayedOldPublicationCannotRollBackDirectlyReconciledLiveFacts() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)

            let published = SignalFlag()
            let releasePublished = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            let applied = SignalFlag()
            await fixture.sourceHost.setManagedPublicationBarrierForTesting {
                guard !published.isFired else { return }
                published.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
                releasePublished.fire()
            }
            await fixture.sourceHost.setManagedPublicationCompletionBarrierForTesting {
                if releasePublished.isFired { applied.fire() }
            }
            let sessionID = HarnessSessionID("ses_delayed_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            // A publication carrying the old reviewed recovery facts is now
            // waiting for the catalogue actor.
            #expect(await waitForSignal(published))
            // The owner reconciles B directly even though that older Local
            // publication is still queued for the catalogue actor.
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID,
                                                               restoration: nil)
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                == plan.context.sourceRevision)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID == sessionID)

            let sourceHost = fixture.sourceHost
            let reached = SignalFlag()
            let (releaseEnd, releaseEndContinuation) = AsyncStream<Void>.makeStream()
            await sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                reached.fire()
                var iterator = releaseEnd.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            #expect(await waitForSignal(reached))
            let revisionBefore = try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
            #expect(revisionBefore == plan.context.sourceRevision)

            releaseContinuation.yield(())
            #expect(await waitForSignal(applied))
            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.harnessSessionID == sessionID)
            #expect(stored.terminal.openCodeResume?.sessionID == sessionID)
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                == revisionBefore)

            releaseEndContinuation.yield(())
            let receipt = try await ended.value
            #expect(receipt.context == plan.context)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A durable ended attempt with a confirmed cleanup acknowledgement remains
    /// reviewable and endable after its Local ended screen is evicted and the
    /// Host restarts. No source terminal or service is resurrected.
    @Test func endedHistoryReviewAndEndSurviveRuntimeEvictionAndRestart() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let endedRecord = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(endedRecord.terminal.process.isLive == false)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: HostReference(hostID: fixture.sourceStore.hostID,
                                    generation: endedRecord.generation)) == .confirmed)
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            #expect(await fixture.evictEndedTerminalFromRuntimeCache(terminal.id,
                                                               on: fixture.sourceLocal))
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)

            let restartLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let restartGeneration = UUID()
            let restartPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.sourceStore.hostID,
                                         generation: restartGeneration),
                catalogueBase: fixture.base)
            let restarted = try fixture.makeStandaloneHost(
                local: restartLocal, store: fixture.sourceStore,
                generation: restartGeneration, policy: restartPolicy)
            do {
                #expect(await restartLocal.sessions().isEmpty)
                let context = try await restarted.reviewForUpgrade(
                    recordID: recordID, restoration: .shell(directory: "/tmp"))
                let route = try #require(try await fixture.directory.route(recordID))
                let plan = HostUpgradePlan(id: UUID(), route: route,
                                           target: fixture.targetBuild, context: context)
                try await fixture.directory.reserveUpgrade(plan)
                try await fixture.directory.advance(
                    HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                      source: plan.route.current, target: nil, issue: nil),
                    expected: .prepared)
                _ = try await fixture.directory.admitSourceEnd(plan)
                let receipt = try await restarted.endForUpgrade(plan)
                #expect(receipt.operationID == plan.id)
                #expect(receipt.context == context)
                #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
                #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: terminal.id))
                #expect(await restartLocal.sessions().isEmpty)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(restarted)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The durable history route is evidence-driven, not absence-driven.
    /// Unknown attempt outcome, unconfirmed cleanup and a live attempt all fail.
    @Test func durableEndedHistoryRequiresEndedAttemptConfirmedCleanupAndNonLiveFacts() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let endedRecord = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: HostReference(hostID: fixture.sourceStore.hostID,
                                    generation: endedRecord.generation)) == .confirmed)
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            #expect(await fixture.evictEndedTerminalFromRuntimeCache(terminal.id,
                                                               on: fixture.sourceLocal))
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)

            let restartLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let restartGeneration = UUID()
            let restartPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.sourceStore.hostID,
                                         generation: restartGeneration),
                catalogueBase: fixture.base)
            let restarted = try fixture.makeStandaloneHost(
                local: restartLocal, store: fixture.sourceStore,
                generation: restartGeneration, policy: restartPolicy)
            do {
                let context = try await restarted.reviewForUpgrade(
                    recordID: recordID, restoration: .shell(directory: "/tmp"))
                let route = try #require(try await fixture.directory.route(recordID))
                let plan = HostUpgradePlan(id: UUID(), route: route,
                                           target: fixture.targetBuild, context: context)
                try await fixture.directory.reserveUpgrade(plan)
                try await fixture.directory.advance(
                    HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                      source: plan.route.current, target: nil, issue: nil),
                    expected: .prepared)
                _ = try await fixture.directory.admitSourceEnd(plan)

                let operationID = try #require(try fixture.sourceStore.operationID(terminalID: terminal.id))
                try executeSourceSQL(fixture,
                    "UPDATE catalogue_operations SET state='unknown', session=NULL WHERE operation_id='\(operationID.uuidString)'")
                #expect(await throwsIssue(.sourceEndUnconfirmed) {
                    _ = try await restarted.reviewForUpgrade(
                        recordID: recordID, restoration: .shell(directory: "/tmp"))
                })
                #expect(await throwsIssue(.sourceEndUnconfirmed) {
                    _ = try await restarted.endForUpgrade(plan)
                })
                try executeSourceSQL(fixture,
                    "UPDATE catalogue_operations SET state='ended' WHERE operation_id='\(operationID.uuidString)'")

                try executeSourceSQL(fixture,
                    "UPDATE transfer_attempt_cleanups SET state='unconfirmed' WHERE terminal_id='\(terminal.id.rawValue.uuidString)'")
                #expect(await throwsIssue(.sourceEndUnconfirmed) {
                    _ = try await restarted.reviewForUpgrade(
                        recordID: recordID, restoration: .shell(directory: "/tmp"))
                })
                #expect(await throwsIssue(.sourceEndUnconfirmed) {
                    _ = try await restarted.endForUpgrade(plan)
                })
                try executeSourceSQL(fixture,
                    "UPDATE transfer_attempt_cleanups SET state='confirmed' WHERE terminal_id='\(terminal.id.rawValue.uuidString)'")

                var live = try #require(try fixture.sourceStore.record(id: recordID))
                live.terminal.process = .running
                try fixture.sourceStore.save(live)
                #expect(await throwsIssue(.staleReview) {
                    _ = try await restarted.reviewForUpgrade(
                        recordID: recordID, restoration: .shell(directory: "/tmp"))
                })
                #expect(await throwsIssue(.staleReview) {
                    _ = try await restarted.endForUpgrade(plan)
                })
                #expect(await restartLocal.sessions().isEmpty)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(restarted)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// An ordinary user OpenCode exit returns the live shell as the main
    /// recovery target. Only an admitted source-end may retain the old harness.
    @Test func ordinaryOpenCodeExitFallsBackToShellRecoveryHarness() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "while :; do sleep 0.05; done"],
                workingDirectory: "/tmp", title: "ordinary exit", harness: .shell))
            let recordID = try #require(terminal.recordID)
            let sessionID = HarnessSessionID("ses_ordinary_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await applyVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                   sessionID: sessionID)
            guard let socket = await fixture.sourceLocal.statusIngressSocketForTesting() else {
                throw UpgradeFixtureError.missingValue("status ingress socket")
            }
            try StatusIngressClient.send(.init(
                terminalID: terminal.id, source: .shellIntegration,
                payload: JSONEncoder().encode(ShellIntegrationEvent.end(.opencode, exitStatus: 0))),
                to: socket, timeout: .milliseconds(250))
            let fallback = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < fallback {
                let current = try await fixture.sourceLocal.liveSessionForTesting(terminal.id)
                if current.recoveryHarness == .shell, current.activity?.ended == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let live = try await fixture.sourceLocal.liveSessionForTesting(terminal.id)
            #expect(live.recoveryHarness == .shell)
            #expect(live.activity?.ended == true)
            #expect(live.process.isLive)

            let stored = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < stored {
                if try fixture.sourceStore.record(id: recordID)?.terminal.recoveryHarness == .shell {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let record = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(record.terminal.recoveryHarness == .shell,
                    "an ordinary user exit must leave the live shell as the main recovery target")
            #expect(record.terminal.process.isLive)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A's armed source-end permit must not preserve B's ordinary OpenCode
    /// exit, even while both terminals publish through the same owning Host.
    @Test func ordinaryOpenCodeExitDuringAnotherAdmittedSourceEndPersistsShell() async throws {
        let fixture = try await UpgradeFixture.make(monitorSession: RouterEventProtocol.session)
        do {
            let source = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "while read -r line; do :; done"],
                workingDirectory: "/tmp", title: "admitted source", harness: .shell))
            let other = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "while read -r line; do :; done"],
                workingDirectory: "/tmp", title: "ordinary survivor", harness: .shell))
            let sourceRecord = try #require(source.recordID)
            let otherRecord = try #require(other.recordID)
            let sourceSession = HarnessSessionID("ses_admitted_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            let otherSession = HarnessSessionID("ses-fixture-1")
            try await applyVerifiedOpenCodeBinding(fixture, terminalID: source.id,
                                                   sessionID: sourceSession)
            try await applyVerifiedLegacyOpenCodeBinding(fixture, terminalID: other.id)
            _ = try await fixture.sourceHost.reviewForUpgrade(recordID: otherRecord,
                                                              restoration: nil)
            let prior = try #require(try fixture.sourceStore.record(id: otherRecord))
            try #require(prior.terminal.recoveryHarness == .opencode)
            let otherRevision = try fixture.sourceStore.upgradeContextRevision(recordID: otherRecord)
            let otherStamp = try await fixture.sourceLocal.sourceEndLiveState(other.id).stamp
            let plan = try await fixture.reserveReviewedUpgrade(recordID: sourceRecord,
                                                                 restoration: nil)
            let sourceStamp = try await fixture.sourceLocal.sourceEndLiveState(source.id).stamp
            let gate = fixture.gate()
            // This owner boundary is reached only after Local arms A's permit.
            await fixture.sourceHost.setManagedSourceEndOwnerAdmissionBarrierForTesting {
                await gate.wait()
            }
            let host = fixture.sourceHost
            let ended = fixture.call { try await host.endForUpgrade(plan) }
            try #require(await waitForSignal(gate.reached))
            #expect(await host.hasSourceEndFenceForTesting())

            try await publishOpenCodeExit(fixture, terminalID: other.id, recordID: otherRecord)
            let otherLive = try await fixture.sourceLocal.sourceEndLiveState(other.id)
            #expect(otherLive.session.recoveryHarness == .shell)
            #expect(otherLive.session.process.isLive)
            #expect(otherLive.stamp > otherStamp)
            let storedOther = try #require(try fixture.sourceStore.record(id: otherRecord))
            #expect(storedOther.terminal.recoveryHarness == .shell,
                    "A's admitted source end must not preserve B's old OpenCode target")
            #expect(storedOther.terminal.process.isLive)
            #expect(storedOther.terminal.openCodeResume?.sessionID == otherSession)
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: otherRecord)
                    > otherRevision)

            // The same exit is expected shutdown for A, whose permit is armed.
            try await publishOpenCodeExit(fixture, terminalID: source.id, recordID: sourceRecord)
            let admitted = try await fixture.sourceLocal.sourceEndLiveState(source.id)
            #expect(admitted.session.recoveryHarness == .opencode)
            #expect(admitted.stamp == sourceStamp)
            #expect(try fixture.sourceStore.record(id: sourceRecord)?.terminal.recoveryHarness == .opencode)
            gate.release()
            let receipt = try await ended.value
            #expect(receipt.context == plan.context)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            #expect(try fixture.sourceStore.record(id: otherRecord)?.terminal.recoveryHarness == .shell)
            #expect(try fixture.sourceStore.record(id: otherRecord)?.terminal.process.isLive == true)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A matching record fence precedes Local's permit: an ordinary exit in
    /// that window changes the reviewed target and must never end the shell.
    @Test func ordinaryOpenCodeExitBeforePermitArmingInvalidatesSourceEnd() async throws {
        let fixture = try await UpgradeFixture.make(monitorSession: RouterEventProtocol.session)
        do {
            let terminal = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "while read -r line; do :; done"],
                workingDirectory: "/tmp", title: "pre-permit exit", harness: .shell))
            let recordID = try #require(terminal.recordID)
            try await applyVerifiedLegacyOpenCodeBinding(fixture, terminalID: terminal.id)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID,
                                                                 restoration: nil)
            let priorStamp = try await fixture.sourceLocal.sourceEndLiveState(terminal.id).stamp
            let gate = fixture.gate()
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                await gate.wait()
            }
            let host = fixture.sourceHost
            let ended = fixture.call { try await host.endForUpgrade(plan) }
            try #require(await waitForSignal(gate.reached))
            #expect(await host.hasSourceEndFenceForTesting())

            try await publishOpenCodeExit(fixture, terminalID: terminal.id, recordID: recordID)
            let live = try await fixture.sourceLocal.sourceEndLiveState(terminal.id)
            #expect(live.session.recoveryHarness == .shell)
            #expect(live.session.process.isLive)
            #expect(live.stamp > priorStamp)
            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.recoveryHarness == .shell,
                    "a matching fence without an armed permit must not preserve OpenCode")
            #expect(stored.terminal.process.isLive)
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                    > plan.context.sourceRevision)
            gate.release()
            #expect(await throwsIssue(.staleReview) { _ = try await ended.value })
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .staleReview)
            #expect(try await fixture.sourceLocal.liveSessionForTesting(terminal.id).process.isLive)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.recoveryHarness == .shell)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The selected TUI may publish its own end status during the admitted
    /// source end. That expected shutdown is not a new recovery target and must
    /// not invalidate the reviewed OpenCode target or its receipt.
    @Test func expectedHarnessShutdownDoesNotInvalidateAdmittedSourceEnd() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "trap '' HUP TERM; sleep 3"],
                workingDirectory: "/tmp", title: "shutdown binding", harness: .shell))
            let recordID = try #require(terminal.recordID)
            let sessionID = HarnessSessionID("ses_shutdown_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await applyVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                   sessionID: sessionID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID, restoration: nil)
            guard case .openCode = plan.context.restoration else {
                Issue.record("The verified binding was not reviewed")
                await fixture.shutdown()
                return
            }
            guard let socket = await fixture.sourceLocal.statusIngressSocketForTesting() else {
                throw UpgradeFixtureError.missingValue("status ingress socket")
            }
            let sourceHost = fixture.sourceHost
            let ended = Task { try await sourceHost.endForUpgrade(plan) }
            let terminating = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < terminating,
                  try await fixture.sourceLocal.liveSessionForTesting(terminal.id).process != .terminating {
                try await Task.sleep(for: .milliseconds(10))
            }
            try StatusIngressClient.send(.init(
                terminalID: terminal.id, source: .shellIntegration,
                payload: JSONEncoder().encode(ShellIntegrationEvent.end(.opencode, exitStatus: 0))),
                to: socket, timeout: .milliseconds(250))
            let shutdown = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < shutdown {
                let live = try await fixture.sourceLocal.liveSessionForTesting(terminal.id)
                if live.recoveryHarness == .shell, live.activity?.ended == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let live = try await fixture.sourceLocal.liveSessionForTesting(terminal.id)
            #expect(live.recoveryHarness == .shell)
            #expect(live.activity?.ended == true)

            let receipt = try await ended.value
            #expect(receipt.context == plan.context)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == receipt)
            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.recoveryHarness == .opencode)
            #expect(stored.terminal.openCodeResume?.sessionID == sessionID)
            #expect(stored.terminal.process.isLive == false)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// An imported shell rebuild must read the same launch preference as an
    /// ordinary launch. With shell integration disabled, the imported target's
    /// login shell must not receive the MuxHaven hook environment.
    @Test func importedShellRespectsDisabledShellIntegrationPreference() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let preferencesRoot = fixture.base.appendingPathComponent("Preferences",
                                                                      isDirectory: true)
            try FileManager.default.createDirectory(at: preferencesRoot,
                                                    withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let preferences = PreferencesStore(directory: preferencesRoot)
            try preferences.save(Preferences(shellIntegration: false))
            let hook = fixture.base.appendingPathComponent("ImportHook")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: hook)
            try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: hook.path)

            let home = fixture.base.appendingPathComponent("ImportedShell", isDirectory: true)
            try FileManager.default.createDirectory(at: home,
                withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let shellDirectories = ["HOME": home, "ZDOTDIR": home,
                "XDG_CONFIG_HOME": home.appendingPathComponent("config"),
                "XDG_CACHE_HOME": home.appendingPathComponent("cache"),
                "XDG_DATA_HOME": home.appendingPathComponent("data"),
                "XDG_STATE_HOME": home.appendingPathComponent("state")]
            for directory in Set(shellDirectories.values) where directory != home {
                try FileManager.default.createDirectory(at: directory,
                    withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let bin = home.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin,
                withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var environment = shellDirectories.mapValues(\.path)
            environment["PATH"] = bin.path + ":/usr/bin:/bin"
            environment["ENV"] = ""
            environment["BASH_ENV"] = ""

            // The imported login shell is account-selected, not necessarily zsh.
            let probe = home.appendingPathComponent("hook-probe.sh")
            try Data(#"""
            #!/bin/sh
            set -eu
            printf 'started\n' > "$0.started"
            printf '%s\n' "${MUXHAVEN_HOOK-unset}" > "$0.pending"
            /bin/mv "$0.pending" "$0.result"
            """#.utf8).write(to: probe)

            let terminal = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "trap '' HUP TERM; sleep 20"],
                workingDirectory: "/tmp", title: "preference source",
                harness: .shell))
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()

            // Rebuild the target Host over the same catalogue with a preference
            // store whose shell integration is disabled. Import then runs the
            // production imported-spawn path.
            let rebuiltTarget = try fixture.makeStandaloneHost(
                local: LocalTerminalHost(configuration: HostConfiguration(
                    hookExecutable: hook,
                    shellIntegration: true,
                    runtimeBase: fixture.runtimeRoot),
                    monitorSession: .shared, environment: environment),
                store: fixture.targetStore,
                generation: fixture.targetGeneration,
                policy: fixture.targetPolicy,
                launchPreferences: preferences)
            let importStarted = ContinuousClock.now
            let imported = try await rebuiltTarget.importForUpgrade(
                .ended(receipt), operationID: plan.id)
            let target = try #require(imported.target)
            let importedSession = try #require(
                await rebuiltTarget.sessions().first { $0.id == target.terminalID })
            #expect(importedSession.process.isLive)
            let importElapsed = importStarted.duration(to: .now)
            let output = probe.appendingPathExtension("result")
            let quotedProbe = "'" + probe.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let probeStarted = ContinuousClock.now
            try await rebuiltTarget.sendInput(
                Array("/bin/sh \(quotedProbe)\n".utf8),
                to: target.terminalID)
            let deadline = ContinuousClock.now + .seconds(5)
            var text = ""
            var completed = false
            var resultObserved = false
            while ContinuousClock.now < deadline {
                if FileManager.default.fileExists(atPath: output.path) {
                    resultObserved = true
                    if let value = try? String(contentsOf: output, encoding: .utf8),
                       value.hasSuffix("\n") {
                        text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        completed = true
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let probeElapsed = probeStarted.duration(to: .now)
            let probeDiagnostics = "shell=\(importedSession.title), import=\(importElapsed), probe=\(probeElapsed), done=\(completed), started=\(FileManager.default.fileExists(atPath: probe.path + ".started")), pending=\(FileManager.default.fileExists(atPath: probe.path + ".pending")), result=\(resultObserved), valueBytes=\(text.utf8.count)"
            print("imported-shell-probe: \(probeDiagnostics)")
            #expect(completed, "hook probe did not complete; \(probeDiagnostics)")
            #expect(text == "unset",
                    "the imported shell received shell integration while the preference was disabled")
            try await rebuiltTarget.terminateForQuit([target.terminalID])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func partiallyPublishedTargetRepairsThePinnedAttemptWithoutSpawn() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()

            await fixture.targetHost.setManagedImportPublicationBarrierForTesting { _ in
                throw TerminalHostError.launchFailed("route publication fault")
            }
            let failed: Bool
            do {
                _ = try await fixture.importForUpgrade(.ended(receipt),
                                                                  on: fixture.targetHost, operationID: plan.id)
                failed = false
            } catch { failed = true }
            #expect(failed)
            let pinnedStatus = try #require(try await fixture.directory.lifecycleStatus(plan.id))
            #expect(pinnedStatus.phase == .startingTarget)
            let pinned = try #require(pinnedStatus.target)
            let operation = try #require(try await fixture.directory.targetOperation(plan.id))
            #expect(operation.terminalID == pinned.terminalID)
            #expect(operation.pinnedTarget == pinned)

            try await fixture.shutdownHostForSimulatedLoss(fixture.targetHost)
            let restartLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let restartGeneration = UUID()
            let restartPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.targetBuild,
                reference: HostReference(hostID: fixture.targetStore.hostID,
                                         generation: restartGeneration),
                catalogueBase: fixture.base)
            let restarted = try fixture.makeStandaloneHost(
                local: restartLocal, store: fixture.targetStore,
                generation: restartGeneration, policy: restartPolicy)
            do {
                let repaired = try await fixture.importForUpgrade(.ended(receipt),
                                                                    on: restarted, operationID: plan.id)
                #expect(repaired.phase == .committed)
                #expect(repaired.target == pinned)
                #expect(pinned.host.generation != restartGeneration)
                #expect(await restartLocal.sessions().isEmpty)
                #expect(try await fixture.directory.route(recordID)?.current == pinned)
                #expect(try fixture.targetStore.record(id: recordID)?.generation
                    == pinned.host.generation)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(restarted)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unpublishedTargetStartRemainsUnknownAndIsNeverReplayed() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()

            await fixture.targetHost.setManagedImportStartBarrierForTesting { _ in
                throw TerminalHostError.launchFailed("start acknowledgement fault")
            }
            let failed: Bool
            do {
                _ = try await fixture.importForUpgrade(.ended(receipt),
                                                                  on: fixture.targetHost, operationID: plan.id)
                failed = false
            } catch { failed = true }
            #expect(failed)
            #expect(try await fixture.directory.lifecycleStatus(plan.id)?.phase == .startingTarget)
            #expect(try fixture.targetStore.operation(id: plan.id)?.state == .reserved)

            try await fixture.shutdownHostForSimulatedLoss(fixture.targetHost)
            let restartLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let restartGeneration = UUID()
            let restartPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.targetBuild,
                reference: HostReference(hostID: fixture.targetStore.hostID,
                                         generation: restartGeneration),
                catalogueBase: fixture.base)
            let restarted = try fixture.makeStandaloneHost(
                local: restartLocal, store: fixture.targetStore,
                generation: restartGeneration, policy: restartPolicy)
            do {
                #expect(await throwsIssue(.targetOutcomeUnknown) {
                    _ = try await fixture.importForUpgrade(.ended(receipt),
                                                             on: restarted, operationID: plan.id)
                })
                #expect(await restartLocal.sessions().isEmpty)
                #expect(try await fixture.directory.route(recordID) == plan.route)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(restarted)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sameBuildNewGenerationRecoversCommittedInterruption() async throws {
        let fixture = try await UpgradeFixture.make()
        let sourceRuntime = fixture.sourceRuntime
        do {
            let seeded = try await fixture.seedInterruptedSource()
            try fixture.sourceStore.reconcile(generation: UUID())
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)

            let restartLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let restartGeneration = UUID()
            let restartPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.sourceStore.hostID,
                                         generation: restartGeneration),
                catalogueBase: fixture.base)
            let restarted = try fixture.makeStandaloneHost(
                local: restartLocal, store: fixture.sourceStore,
                generation: restartGeneration, policy: restartPolicy)
            do {
                let newGenerationOnly = HostRecoveryReview(
                    id: UUID(), route: seeded.route, context: seeded.review.context,
                    observedOwner: HostReference(hostID: sourceRuntime.hostID,
                                                 generation: restartGeneration),
                    reason: .interrupted)
                #expect(await throwsIssue(.wrongOwner) {
                    try await fixture.directory.reserveRecovery(newGenerationOnly)
                })

                try await fixture.directory.reserveRecovery(seeded.review)
                let imported = try await fixture.importForUpgrade(
                    .reviewedRecovery(seeded.review), on: restarted, operationID: seeded.review.id)
                let target = try #require(imported.target)
                #expect(imported.phase == .committed)
                #expect(target.host.hostID == sourceRuntime.hostID)
                #expect(target.host.generation == restartGeneration)
                #expect(target.terminalID != seeded.route.current.terminalID)
                #expect(try await fixture.directory.route(seeded.record.id)?.current == target)
                #expect(try fixture.sourceStore.record(id: seeded.record.id)?.generation
                    == restartGeneration)
                #expect(await restartLocal.sessions().count == 1)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(restarted)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sameBuildPinnedRecoverySurvivesReplacementAndRepairs() async throws {
        let fixture = try await UpgradeFixture.make()
        let sourceRuntime = fixture.sourceRuntime
        do {
            let seeded = try await fixture.seedInterruptedSource()
            try fixture.sourceStore.reconcile(generation: UUID())
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)

            let firstLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let firstGeneration = UUID()
            let firstPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.sourceStore.hostID,
                                         generation: firstGeneration),
                catalogueBase: fixture.base)
            let firstHost = try fixture.makeStandaloneHost(
                local: firstLocal, store: fixture.sourceStore,
                generation: firstGeneration, policy: firstPolicy)
            try await fixture.directory.reserveRecovery(seeded.review)
            await firstHost.setManagedImportPublicationBarrierForTesting { _ in
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
            let failed: Bool
            do {
                _ = try await fixture.importForUpgrade(
                    .reviewedRecovery(seeded.review), on: firstHost, operationID: seeded.review.id)
                failed = false
            } catch { failed = true }
            #expect(failed)

            let pinnedStatus = try #require(try await fixture.directory.lifecycleStatus(
                seeded.review.id))
            #expect(pinnedStatus.phase == .startingTarget)
            let pinned = try #require(pinnedStatus.target)
            let operation = try #require(try await fixture.directory.targetOperation(
                seeded.review.id))
            #expect(operation.terminalID == pinned.terminalID)
            #expect(operation.started)
            #expect(pinned.host.hostID == sourceRuntime.hostID)
            #expect(pinned.host.generation == firstGeneration)
            #expect(pinned.terminalID != seeded.route.current.terminalID)

            // The target spawn replaced the catalogue's current source row. The
            // exact reviewed authorization remains the immutable proof of the old
            // interruption, and a foreign review is still refused.
            #expect(try await fixture.directory.recoveryReview(seeded.review.id) == seeded.review)
            #expect(try fixture.sourceStore.record(id: seeded.record.id)?.terminal.id
                == pinned.terminalID)
            #expect(try fixture.sourceStore.record(terminalID: seeded.route.current.terminalID) == nil)
            let foreign = HostRecoveryReview(
                id: seeded.review.id, route: seeded.review.route,
                context: seeded.review.context, observedOwner: seeded.review.observedOwner,
                reason: .naturalExit)
            #expect(await throwsIssue(.wrongOwner) {
                _ = try await fixture.importForUpgrade(.reviewedRecovery(foreign),
                                                         on: firstHost, operationID: seeded.review.id)
            })
            try await fixture.shutdownHostForSimulatedLoss(firstHost)

            try fixture.sourceStore.reconcile(generation: UUID())
            let secondLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let secondGeneration = UUID()
            let secondPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.sourceStore.hostID,
                                         generation: secondGeneration),
                catalogueBase: fixture.base)
            let restarted = try fixture.makeStandaloneHost(
                local: secondLocal, store: fixture.sourceStore,
                generation: secondGeneration, policy: secondPolicy)
            do {
                let repaired = try await fixture.importForUpgrade(
                    .reviewedRecovery(seeded.review), on: restarted, operationID: seeded.review.id)
                #expect(repaired.phase == .committed)
                #expect(repaired.target == pinned)
                #expect(pinned.host.generation != secondGeneration)
                #expect(try await fixture.directory.route(seeded.record.id)?.current == pinned)
                #expect(try fixture.sourceStore.record(id: seeded.record.id)?.terminal.id
                    == pinned.terminalID)
                #expect(try fixture.sourceStore.record(terminalID: pinned.terminalID)?.generation
                    == pinned.host.generation)
                #expect(await secondLocal.sessions().isEmpty)
                let repeated = try await fixture.importForUpgrade(
                    .reviewedRecovery(seeded.review), on: restarted, operationID: seeded.review.id)
                #expect(repeated == repaired)
                #expect(await secondLocal.sessions().isEmpty)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(restarted)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func recoveryTargetIsPinnedAtReservationAndReadyCannotSpawn() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let seeded = try await fixture.seedInterruptedSource()
            try fixture.sourceStore.reconcile(generation: UUID())
            try await fixture.activateTarget()
            try await fixture.directory.reserveRecovery(seeded.review)

            let thirdBuild = try fixture.directoryRoot.key()
            let thirdCatalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: thirdBuild,
                base: fixture.base)
            let thirdStore = try SessionStore(
                directory: thirdCatalogue, managed: true,
                namespace: HostDeploymentNamespace.production)
            let thirdRuntime = fixture.directoryRoot.runtime(
                key: thirdBuild, hostID: thirdStore.hostID)
            try await fixture.directory.register(thirdRuntime)
            let revision = try await fixture.directory.snapshot().revision
            try await fixture.directory.activate(
                thirdBuild,
                order: fixture.directoryRoot.order(major: 2, minor: 0, patch: 0, build: 1),
                expectedRevision: revision, explicit: true)

            let thirdLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let thirdPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: thirdBuild,
                reference: HostReference(hostID: thirdStore.hostID, generation: UUID()),
                catalogueBase: fixture.base)
            let thirdHost = try fixture.makeStandaloneHost(
                local: thirdLocal, store: thirdStore,
                generation: thirdPolicy.reference.generation, policy: thirdPolicy)
            do {
                // A competing, later-active recipient may not consume the review.
                #expect(await throwsIssue(.wrongOwner) {
                    _ = try await fixture.importForUpgrade(
                        .reviewedRecovery(seeded.review), on: thirdHost, operationID: seeded.review.id)
                })
                #expect(await thirdLocal.sessions().isEmpty)

                // The originally admitted target survives the later default switch
                // even though it is now draining.
                let imported = try await fixture.importForUpgrade(
                    .reviewedRecovery(seeded.review), on: fixture.targetHost, operationID: seeded.review.id)
                let target = try #require(imported.target)
                #expect(imported.phase == .committed)
                #expect(target.host.hostID == fixture.targetRuntime.hostID)
                #expect(target.terminalID != seeded.route.current.terminalID)
                #expect(await fixture.targetHost.sessions().count == 1)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(thirdHost)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(thirdHost)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func readyTargetIsNotAllocationAuthority() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)

            #expect(await throwsIssue(.invalidRuntime) {
                _ = try await fixture.importForUpgrade(.ended(receipt),
                                                                  on: fixture.targetHost, operationID: plan.id)
            })
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try fixture.targetStore.count() == 0)

            try await fixture.activateTarget()
            let imported = try await fixture.importForUpgrade(.ended(receipt),
                                                                         on: fixture.targetHost, operationID: plan.id)
            #expect(imported.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementReceiptPersistAdmissionRefusesAttachAndPreservesScreen() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            try await fixture.activateTarget()

            let reached = SignalFlag()
            let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
            await fixture.sourceHost.setManagedRetirementReceiptBarrierForTesting {
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let sourceHost = fixture.sourceHost
            let expected = fixture.sourceReference
            let retiring = Task { try await sourceHost.prepareRetirement(expected: expected) }
            #expect(await waitForSignal(reached))

            // The local admission gate must close before the receipt round-trip,
            // otherwise an ended-screen attachment can enter and be destroyed by
            // the clean stop that follows the durable receipt.
            #expect(await throwsIssue(.cleanupIncomplete) {
                _ = try await fixture.sourceHost.attach(terminal.id)
            })
            #expect(await fixture.sourceHost.sessions().contains { $0.id == terminal.id })

            releaseContinuation.yield(())
            let receipt = try await retiring.value
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == receipt)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retired)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementSavedReceiptResumesTeardownBeforeExitCallback() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            try await fixture.activateTarget()
            let revision = try await fixture.directory.snapshot().revision
            try await fixture.directory.beginRetirement(fixture.sourceReference,
                                                        expectedRevision: revision)
            let retirementRevision = try await fixture.directory.snapshot().revision
            let saved = HostRetirementReceipt(host: fixture.sourceReference,
                                              directoryRevision: retirementRevision)
            try await fixture.directory.recordRetirementReceipt(saved)

            let stopped = SignalFlag()
            try fixture.startSourceRPC(onIdleStop: { stopped.fire() })
            let receipt = try #require(try await fixture.sourceClient?.prepareRetirement(
                expected: fixture.sourceReference))
            #expect(receipt == saved)
            // A saved receipt is durable authorization, not proof that the local
            // stop and final publication already finished.
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retired)
            #expect(await waitForSignal(stopped))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementPostReceiptFaultPreservesScreenAndDoesNotExit() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completedJoin = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completedJoin.isEmpty)
            try await fixture.activateTarget()
            await fixture.sourceHost.setManagedRetirementPostReceiptBarrierForTesting {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.cleanupIncomplete.rawValue)
            }
            let stopped = SignalFlag()
            try fixture.startSourceRPC(onIdleStop: { stopped.fire() })

            #expect(await throwsIssue(.cleanupIncomplete) {
                _ = try await fixture.sourceClient?.prepareRetirement(
                    expected: fixture.sourceReference)
            })
            let receipt = try #require(try await fixture.directory.retirement(
                fixture.sourceReference))
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retiring)
            try await Task.sleep(for: .milliseconds(200))
            #expect(!stopped.isFired)
            #expect(await fixture.sourceLocal.sessions().contains { $0.id == terminal.id })

            await fixture.sourceHost.setManagedRetirementPostReceiptBarrierForTesting(nil)
            let completed = try #require(try await fixture.sourceClient?.prepareRetirement(
                expected: fixture.sourceReference))
            #expect(completed == receipt)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retired)
            #expect(await waitForSignal(stopped))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func durableUncleanAttemptBlocksRetirementAcrossHostRestart() async throws {
        let service = try OpenCodeServiceFixture.make(mode: "slow-interrupt-failure")
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await installUnconfirmedOpenCodeCleanup(service, fixture: fixture,
                                                        terminal: terminal.id)
            let failed: Bool
            do {
                try await fixture.sourceHost.terminateForQuit([terminal.id])
                failed = false
            } catch { failed = true }
            #expect(failed)
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)
            try await fixture.activateTarget()

            let restartLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let restarted = try fixture.makeStandaloneHost(
                local: restartLocal, store: fixture.sourceStore,
                generation: fixture.sourceGeneration, policy: fixture.sourcePolicy)
            do {
                #expect(await throwsIssue(.cleanupIncomplete) {
                    _ = try await restarted.prepareRetirement(
                        expected: fixture.sourceReference)
                })
                #expect(try await fixture.directory.retirement(fixture.sourceReference) == nil)
            } catch {
                try? await fixture.shutdownHostForSimulatedLoss(restarted)
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementRPCInvokesTheControlledIdleStopAfterReply() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            try await fixture.activateTarget()
            let stopped = SignalFlag()
            try fixture.startSourceRPC(onIdleStop: { stopped.fire() })
            let receipt = try await fixture.sourceClient?.prepareRetirement(
                expected: fixture.sourceReference)
            let confirmed = try #require(receipt)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == confirmed)
            #expect(await waitForSignal(stopped))
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retired)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementLostReplyLeavesDurableReceiptAndStopsAfterBound() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            try await fixture.activateTarget()
            let stopped = SignalFlag()
            try fixture.startSourceRPC(onIdleStop: { stopped.fire() })
            let channel = try HostRPCChannel(paths: fixture.sourcePaths)
            _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
            let request = HostRequest(generation: fixture.sourceHost.generation,
                                      operation: .prepareRetirement(fixture.sourceReference))
            let pending = Task { try await channel.request(request) }
            try await Task.sleep(for: .milliseconds(30))
            channel.close()
            _ = try? await pending.value

            var receipt: HostRetirementReceipt?
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                receipt = try await fixture.directory.retirement(fixture.sourceReference)
                if receipt != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(receipt != nil)
            #expect(await waitForSignal(stopped))
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementReceiptFaultDoesNotTearDownTheHost() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            try await fixture.activateTarget()
            let revision = try await fixture.directory.snapshot().revision
            try await fixture.directory.beginRetirement(fixture.sourceReference,
                                                        expectedRevision: revision)
            let writer = try fixture.directoryRoot.beginInterruptedWrite()
            let failed: Bool
            do {
                _ = try await fixture.sourceHost.prepareRetirement(
                    expected: fixture.sourceReference)
                failed = false
            } catch { failed = true }
            #expect(failed)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == nil)

            // A real attachment proves the local Host was not torn down before
            // its retirement receipt was durable.
            let attachment = try await fixture.sourceHost.attach(terminal.id)
            await fixture.sourceHost.detach(attachment.id)

            fixture.directoryRoot.rollbackAndClose(writer)
            let receipt = try await fixture.sourceHost.prepareRetirement(
                expected: fixture.sourceReference)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == receipt)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retirementObstructionReadFailureReleasesLocalAdmission() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let stopped = SignalFlag()
            try fixture.startSourceRPC(onIdleStop: { stopped.fire() })
            let client = try #require(fixture.sourceClient)

            // A real storage read fault after the local admission but before any
            // durable retirement receipt. The owned gate must be released.
            try executeSourceSQL(fixture, "DROP TABLE transfer_ends")
            let failed: Bool
            do {
                _ = try await client.prepareRetirement(expected: fixture.sourceReference)
                failed = false
            } catch { failed = true }
            #expect(failed)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == nil)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retiring)
            try await Task.sleep(for: .milliseconds(200))
            #expect(!stopped.isFired)
            #expect(await fixture.sourceLocal.sessions().contains {
                $0.id == terminal.id && !$0.process.isLive
            })

            // The retained ended screen must remain attachable because this
            // attempt never persisted a receipt and never owned teardown.
            let attachment = try await fixture.sourceHost.attach(terminal.id)
            await fixture.sourceHost.detach(attachment.id)
            try executeSourceSQL(fixture, """
                CREATE TABLE IF NOT EXISTS transfer_ends (
                    operation_id TEXT PRIMARY KEY,
                    record_id TEXT NOT NULL,
                    terminal_id TEXT NOT NULL,
                    host_id TEXT NOT NULL,
                    generation TEXT NOT NULL,
                    state TEXT NOT NULL,
                    receipt BLOB,
                    updated REAL NOT NULL
                )
                """)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Carry-forward from the Task 6 breaker: a publication captured before an
    /// owner await must not be written back after a newer writer committed. The
    /// stale publication is held inside its own live-owner read while a second
    /// production writer (a fresh verified binding reviewed through
    /// `reviewForUpgrade`) commits newer facts and watermark, plus a metadata
    /// edit. The resumed stale writer must neither roll the facts/metadata back
    /// nor lower the watermark, while still applying its valid status facts.
    @Test func suspendedStalePublicationCannotRollBackSecondWriterOrLowerWatermark() async throws {
        let fixture = try await UpgradeFixture.make()
        let (releasePublication, publicationContinuation) = AsyncStream<Void>.makeStream()
        let (releaseOwnerRead, ownerReadContinuation) = AsyncStream<Void>.makeStream()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let sourceHost = fixture.sourceHost
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)

            let publicationWaiting = SignalFlag()
            await sourceHost.setManagedPublicationBarrierForTesting {
                guard !publicationWaiting.isFired else { return }
                publicationWaiting.fire()
                var iterator = releasePublication.makeAsyncIterator()
                _ = await iterator.next()
            }
            let ownerReadSuspended = SignalFlag()
            await sourceHost.setManagedPublicationOwnerReadBarrierForTesting {
                guard !ownerReadSuspended.isFired else { return }
                ownerReadSuspended.fire()
                var iterator = releaseOwnerRead.makeAsyncIterator()
                _ = await iterator.next()
            }

            // Writer A commits a verified binding directly while the Local
            // publication still withholds those recovery facts.
            let firstSession = HarnessSessionID("ses_stale_"
                + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: firstSession)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: firstSession))
            _ = try await sourceHost.reviewForUpgrade(recordID: recordID, restoration: nil)
            let watermarkAfterWriterA = await sourceHost
                .sourceEndWatermarkForTesting(terminal.id)

            // The throttled publication now carries only the pre-binding facts.
            // It is held before the catalogue actor applies it.
            #expect(await waitForSignal(publicationWaiting))
            publicationContinuation.yield(())
            // It is stale against writer A, so it resumes into the live-owner
            // read and is suspended there by its own observation. An ordinary
            // status/input fact advances the live snapshot, so the stale writer
            // cannot simply compare equal and skip its commit.
            try await fixture.sourceLocal.sendInput([13], to: terminal.id)
            #expect(await waitForSignal(ownerReadSuspended))

            // Writer B: a newer verified binding committed by the owner itself.
            let secondSession = HarnessSessionID("ses_newer_"
                + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: secondSession)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: secondSession))
            _ = try await sourceHost.reviewForUpgrade(recordID: recordID, restoration: nil)
            let watermarkAfterWriterB = await sourceHost
                .sourceEndWatermarkForTesting(terminal.id)
            #expect(watermarkAfterWriterB > watermarkAfterWriterA)

            // Writer C: metadata authority commits a rename while the stale
            // publication is still suspended.
            try await sourceHost.mutateMetadata(terminal.id, mutation: .rename("Renamed during gap"))
            let revisionAfterMetadata = try fixture.sourceStore.upgradeContextRevision(recordID: recordID)

            ownerReadContinuation.yield(())
            // Let the resumed publication settle into the catalogue.
            try await Task.sleep(for: .milliseconds(300))
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline,
                  (try? fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID)
                    != secondSession {
                try await Task.sleep(for: .milliseconds(10))
            }

            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.harnessSessionID == secondSession)
            #expect(stored.terminal.openCodeResume?.sessionID == secondSession)
            #expect(stored.terminal.metadata?.customName == "Renamed during gap")
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                == revisionAfterMetadata)
            #expect(await sourceHost.sourceEndWatermarkForTesting(terminal.id)
                >= watermarkAfterWriterB)
            // Valid status/process facts from the stale publication still apply;
            // the fix must not suppress every publication.
            #expect(stored.terminal.process.isLive)
            #expect(stored.terminal.activity != nil)
            #expect(await sourceHost.sessions().first { $0.id == terminal.id }?.process.isLive == true)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            ownerReadContinuation.finish()
            publicationContinuation.finish()
            await fixture.shutdown()
            throw error
        }
        ownerReadContinuation.finish()
        publicationContinuation.finish()
        await fixture.shutdown()
    }

    /// Carry-forward from the Task 6 breaker: the durable ended-history branch
    /// checked its reviewed context before an unfenced presence await and then
    /// issued a receipt from the older capture. A metadata edit committed inside
    /// that gap must force a fresh review, never a receipt that omits the rename
    /// (and never a false transfer).
    @Test func metadataMutationInsideDurableHistoryPresenceGapRejectsReceipt() async throws {
        let fixture = try await UpgradeFixture.make()
        let presenceGate = fixture.gate()
        let reached = SignalFlag()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let endedRecord = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(endedRecord.terminal.process.isLive == false)
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            #expect(await fixture.evictEndedTerminalFromRuntimeCache(terminal.id,
                                                               on: fixture.sourceLocal))
            try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)

            let restartLocal = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let restartGeneration = UUID()
            let restartPolicy = ManagedHostPolicy(
                directory: fixture.directory, build: fixture.sourceBuild,
                reference: HostReference(hostID: fixture.sourceStore.hostID,
                                         generation: restartGeneration),
                catalogueBase: fixture.base)
            let restarted = try fixture.makeStandaloneHost(
                local: restartLocal, store: fixture.sourceStore,
                generation: restartGeneration, policy: restartPolicy)
            do {
                #expect(await restartLocal.sessions().isEmpty)
                let context = try await restarted.reviewForUpgrade(
                    recordID: recordID, restoration: .shell(directory: "/tmp"))
                let route = try #require(try await fixture.directory.route(recordID))
                let plan = HostUpgradePlan(id: UUID(), route: route,
                                           target: fixture.targetBuild, context: context)
                try await fixture.directory.reserveUpgrade(plan)
                try await fixture.directory.advance(
                    HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                      source: plan.route.current, target: nil, issue: nil),
                    expected: .prepared)
                _ = try await fixture.directory.admitSourceEnd(plan)

                await restarted.setManagedDurableHistoryPresenceBarrierForTesting {
                    guard !reached.isFired else { return }
                    reached.fire()
                    await presenceGate.wait()
                }
                let ended = fixture.call { try await restarted.endForUpgrade(plan) }
                #expect(await waitForSignal(reached))

                // Metadata authority commits inside the unfenced presence gap.
                try await restarted.mutateMetadata(terminal.id,
                                                   mutation: .rename("Renamed in gap"))
                let revisedContext = try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                #expect(revisedContext > plan.context.sourceRevision)

                presenceGate.release()
                let result = await ended.result
                await restarted.setManagedDurableHistoryPresenceBarrierForTesting(nil)
                guard case .failure(let error) = result else {
                    Issue.record("A stale durable-history context produced a source-end receipt")
                    await fixture.shutdown()
                    return
                }
                #expect(lifecycleIssue(error) == .staleReview)
                // The durable-history branch never began a transfer or wrote a
                // receipt, so no stale operation row exists to be mistaken for
                // progress towards one.
                #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
                #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
                #expect(try fixture.sourceStore.isAttemptTransferred(terminalID: terminal.id) == false)
                let latest = try #require(try fixture.sourceStore.record(id: recordID))
                #expect(latest.terminal.metadata?.customName == "Renamed in gap")
                #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
                    == revisedContext)
                #expect(await restarted.hasSourceEndFenceForTesting() == false)
                #expect(await restartLocal.sessions().isEmpty)
            } catch {
                await restarted.setManagedDurableHistoryPresenceBarrierForTesting(nil)
                // Release the fixture-owned gate and join the registered owner
                // request/flight before any Local handle or path is touched. The
                // outer fixture error path repeats this ordering idempotently.
                presenceGate.release()
                await fixture.shutdown()
                throw error
            }
            try await fixture.shutdownHostForSimulatedLoss(restarted)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Carry-forward from the Task 6 breaker: the direct source reconciliation
    /// also captured its owner read before persisting. A suspended direct writer
    /// must reload the latest record/watermark before committing, so a newer
    /// writer's facts and a metadata edit committed in the gap survive while the
    /// older review is still rejected rather than silently admitted.
    @Test func suspendedDirectReconciliationCannotRollBackNewerWriterOrMetadata() async throws {
        let fixture = try await UpgradeFixture.make()
        let (release, continuation) = AsyncStream<Void>.makeStream()
        let reached = SignalFlag()
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let sourceHost = fixture.sourceHost
            await sourceHost.setManagedSourceFactsReadBarrierForTesting {
                guard !reached.isFired else { return }
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            let firstReview = Task {
                try await sourceHost.reviewForUpgrade(recordID: recordID, restoration: nil)
            }
            #expect(await waitForSignal(reached))

            let sessionID = HarnessSessionID("ses_direct_"
                + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            // Writer B completes a full review, persisting the newer binding and
            // advancing this writer's watermark.
            _ = try await sourceHost.reviewForUpgrade(recordID: recordID, restoration: nil)
            let watermark = await sourceHost.sourceEndWatermarkForTesting(terminal.id)
            try await sourceHost.mutateMetadata(terminal.id, mutation: .rename("Direct gap rename"))
            let revision = try fixture.sourceStore.upgradeContextRevision(recordID: recordID)

            continuation.yield(())
            _ = await firstReview.result
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline,
                  (try? fixture.sourceStore.record(id: recordID)?.terminal.harnessSessionID)
                    != sessionID {
                try await Task.sleep(for: .milliseconds(10))
            }

            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.harnessSessionID == sessionID)
            #expect(stored.terminal.openCodeResume?.sessionID == sessionID)
            #expect(stored.terminal.metadata?.customName == "Direct gap rename")
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID) == revision)
            #expect(await sourceHost.sourceEndWatermarkForTesting(terminal.id) >= watermark)
            #expect(stored.terminal.process.isLive)
        } catch {
            continuation.finish()
            await sourceHostBarrierCleanup(fixture)
            await fixture.shutdown()
            throw error
        }
        continuation.finish()
        await sourceHostBarrierCleanup(fixture)
        await fixture.shutdown()
    }

    private func sourceHostBarrierCleanup(_ fixture: UpgradeFixture) async {
        await fixture.sourceHost.setManagedSourceFactsReadBarrierForTesting(nil)
    }

    /// Carry-forward from the Task 6 breaker, finalized path: an exit
    /// finalization captured before its owner/presence read must not write back
    /// stale facts. A newer verified binding and a metadata edit committed while
    /// that finalization is suspended must survive, and the authoritative end
    /// must still be recorded for the exact attempt.
    @Test func suspendedFinalizationCannotRollBackNewerFactsOrMetadata() async throws {
        let fixture = try await UpgradeFixture.make()
        let (release, continuation) = AsyncStream<Void>.makeStream()
        let reached = SignalFlag()
        do {
            let terminal = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/bin/sh", arguments: ["-c", "sleep 0.6"], workingDirectory: "/tmp",
                title: "finalization fixture", harness: .shell))
            let recordID = try #require(terminal.recordID)
            let sourceHost = fixture.sourceHost
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(true)
            let sessionID = HarnessSessionID("ses_final_"
                + UUID().uuidString.replacingOccurrences(of: "-", with: ""))
            try await sendVerifiedOpenCodeBinding(fixture, terminalID: terminal.id,
                                                  sessionID: sessionID)
            #expect(await waitForLiveBinding(fixture, terminalID: terminal.id,
                                             sessionID: sessionID))
            // Writer A raises this writer's watermark above the withheld Local
            // publication stamp, so the exit finalization below is stale.
            _ = try await sourceHost.reviewForUpgrade(recordID: recordID, restoration: nil)
            await sourceHost.setManagedFinalizationPresenceBarrierForTesting {
                guard !reached.isFired else { return }
                reached.fire()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
            #expect(await waitForSignal(reached, timeout: .seconds(8)))

            // Writer C: metadata authority commits a rename while the exit
            // finalization that already captured its record is suspended.
            try await sourceHost.mutateMetadata(terminal.id, mutation: .rename("Finalized rename"))
            let revision = try fixture.sourceStore.upgradeContextRevision(recordID: recordID)
            continuation.yield(())
            // Wait for the suspended finalization to finish its own commit: the
            // durable revision must stop changing while the end is recorded.
            var previous: UInt64?
            while true {
                let current = try fixture.sourceStore.record(id: recordID)?.revision
                if current == previous, current != nil { break }
                previous = current
                try await Task.sleep(for: .milliseconds(150))
            }

            let stored = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(stored.terminal.process.isLive == false)
            #expect(stored.terminal.harnessSessionID == sessionID)
            #expect(stored.terminal.openCodeResume?.sessionID == sessionID)
            #expect(stored.terminal.metadata?.customName == "Finalized rename")
            #expect(try fixture.sourceStore.upgradeContextRevision(recordID: recordID) == revision)
            #expect(try fixture.sourceStore.operationID(terminalID: terminal.id) != nil)
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await sourceHost.setManagedFinalizationPresenceBarrierForTesting(nil)
        } catch {
            await fixture.sourceLocal.setStatusPublicationSuspendedForTesting(false)
            await fixture.sourceHost.setManagedFinalizationPresenceBarrierForTesting(nil)
            continuation.finish()
            await fixture.shutdown()
            throw error
        }
        continuation.finish()
        await fixture.shutdown()
    }

    @Test func lifecycleRPCPathNegotiatesAndReturnsDurableTargetStatus() async throws {
        let fixture = try await UpgradeFixture.make()
        do {
            try fixture.startRPC()
            let sourceClient = try #require(fixture.sourceClient)
            let targetClient = try #require(fixture.targetClient)
            _ = await sourceClient.sessions()
            _ = await targetClient.sessions()
            #expect(await sourceClient.runtimeInfo()?.hostLifecycleRevision == 1)
            #expect(await targetClient.runtimeInfo()?.recordTransferRevision == 1)

            let created = try await fixture.createThroughRPC(
                sourceClient, on: fixture.sourceHost,
                TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                                   workingDirectory: "/tmp", title: "rpc fixture", harness: .shell))
            let recordID = try #require(created.recordID)
            let context = try await sourceClient.reviewForUpgrade(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            let route = try #require(try await fixture.directory.route(recordID))
            let plan = HostUpgradePlan(id: UUID(), route: route, target: fixture.targetBuild,
                                       context: context)
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource, source: route.current,
                                  target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(plan)
            let receipt = try await sourceClient.endForUpgrade(plan)
            #expect(receipt.context == context)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .sourceEnded, source: route.current,
                                  target: nil, issue: nil),
                expected: .endingSource)
            try await fixture.activateTarget()
            let imported = try await fixture.importThroughRPC(
                targetClient, on: fixture.targetHost,
                .ended(receipt), operationID: plan.id)
            let repeated = try await fixture.importThroughRPC(
                targetClient, on: fixture.targetHost,
                .ended(receipt), operationID: plan.id)
            #expect(imported.phase == .committed)
            #expect(repeated == imported)
            #expect(try await targetClient.upgradeStatus(plan.id) == imported)
            #expect(await targetClient.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func lifecycleRPCsAreRefusedByAnOlderHostBeforeEffects() async throws {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-upgrade-old-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let host = try PersistentTerminalHost(local: LocalTerminalHost(),
                                              store: SessionStore(directory: storage))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString,
                                         base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        let client = RemoteTerminalHost(paths: paths)
        do {
            try server.start()
            #expect(await client.runtimeInfo()?.hostLifecycleRevision == nil)
            #expect(await throwsIssue(.unsupported) {
                _ = try await client.reviewForUpgrade(recordID: SessionRecordID(), restoration: nil)
            })
            #expect(await host.sessions().isEmpty)
        } catch {
            await client.disconnect()
            server.stop()
            await host.shutdown()
            try? FileManager.default.removeItem(at: storage)
            throw error
        }
        await client.disconnect()
        server.stop()
        await host.shutdown()
        try? FileManager.default.removeItem(at: storage)
    }

    /// The simulated-loss boundary itself must not release a Local handle table
    /// before the exact controlled child is joined. An inconclusive join retains
    /// the actual Host, Local, child and paths, and a later explicit cleanup after
    /// the real exit completes the positive join.
    @Test func simulatedLossShutdownRetainsInconclusiveOwnerAndPaths() async throws {
        let controlRoot = URL(fileURLWithPath: "/private/tmp/mh-up-loss-"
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
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let terminal = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", script] + [ready.path, release.path, released.path],
                workingDirectory: "/tmp", title: "simulated loss child", harness: .shell))
            let readyDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: ready.path),
                  ContinuousClock.now < readyDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(FileManager.default.fileExists(atPath: ready.path))
            fixture.childJoinTimeout = .milliseconds(200)
            fixture.allowsInconclusiveTeardownForTesting = true
            var refused = false
            do {
                try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)
            } catch {
                refused = true
            }
            #expect(refused)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await fixture.sourceLocal.sessions().contains { $0.id == terminal.id })
            #expect(await fixture.sourceLocal.shutdownAttemptCountForTesting() == 0)
            #expect(!fixture.preShutdownJoinedChildren.contains(terminal.id))

            FileManager.default.createFile(atPath: release.path, contents: Data())
            let releasedDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: released.path),
                  ContinuousClock.now < releasedDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(FileManager.default.fileExists(atPath: released.path))
            await fixture.cleanupRetainedFixtureForTesting()
            #expect(!FileManager.default.fileExists(atPath: base.path))
            #expect(await fixture.sourceLocal.sessions().isEmpty)
        } catch {
            try? FileManager.default.removeItem(at: controlRoot)
            await fixture.shutdown()
            throw error
        }
        try? FileManager.default.removeItem(at: controlRoot)
    }

    /// Teardown evidence: a live controlled child is really reaped before the
    /// fixture paths are removed, on the success and error paths.
    @Test func fixtureTeardownJoinsControlledChildBeforePathRemoval() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        let terminal = try await fixture.createSourceTerminal()
        #expect(await fixture.sourceLocal.sessions().first?.process.isLive == true)
        #expect(await fixture.sourceLocal.sessions().contains { $0.id == terminal.id })
        await fixture.shutdown()
        #expect(fixture.teardownChildJoinConclusive)
        #expect(fixture.teardownUnresolvedChildren.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: base.path))
        #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
        #expect(await fixture.sourceLocal.sessions().isEmpty)

        let errorFixture = try await UpgradeFixture.make()
        let errorBase = errorFixture.base
        do {
            _ = try await errorFixture.createSourceTerminal()
            throw UpgradeFixtureError.timedOut
        } catch {
            await errorFixture.shutdown()
        }
        #expect(errorFixture.teardownChildJoinConclusive)
        #expect(errorFixture.teardownUnresolvedChildren.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: errorBase.path))

        // A cancelled teardown caller must still complete the positive join.
        let cancelledFixture = try await UpgradeFixture.make()
        let cancelledBase = cancelledFixture.base
        _ = try await cancelledFixture.createSourceTerminal()
        let teardown = Task { await cancelledFixture.shutdown() }
        teardown.cancel()
        await teardown.value
        #expect(cancelledFixture.teardownChildJoinConclusive)
        #expect(!FileManager.default.fileExists(atPath: cancelledBase.path))
    }

    /// An inconclusive child join must retain the ACTUAL fixture, owners and
    /// paths immediately. Only after the controlled child really exits may the
    /// explicit cleanup reclaim them.
    @Test func inconclusiveFixtureChildJoinRetainsActualOwnerAndPaths() async throws {
        let controlRoot = URL(fileURLWithPath: "/private/tmp/mh-up-retain-"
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
        let fixture = try await UpgradeFixture.make()
        do {
            _ = try await fixture.createSourceTerminal(TerminalLaunchSpec(
                executable: "/usr/bin/perl",
                arguments: ["-e", script] + [ready.path, release.path, released.path],
                workingDirectory: "/tmp", title: "retained child", harness: .shell))
            let readyDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: ready.path),
                  ContinuousClock.now < readyDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(FileManager.default.fileExists(atPath: ready.path))
            fixture.childJoinTimeout = .milliseconds(200)
            fixture.allowsInconclusiveTeardownForTesting = true
            let base = fixture.base
            let runtimeRoot = fixture.runtimeRoot
            await fixture.shutdown()
            #expect(!fixture.teardownChildJoinConclusive)
            #expect(!fixture.teardownUnresolvedChildren.isEmpty)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            // The actual Local owner still holds the child while retained.
            #expect(await fixture.sourceLocal.sessions()
                .contains { $0.id == fixture.teardownUnresolvedChildren[0] })

            FileManager.default.createFile(atPath: release.path, contents: Data())
            let releasedDeadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: released.path),
                  ContinuousClock.now < releasedDeadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(FileManager.default.fileExists(atPath: released.path))
            await fixture.cleanupRetainedFixtureForTesting()
            #expect(fixture.teardownChildJoinConclusive)
            #expect(!FileManager.default.fileExists(atPath: base.path))
            #expect(await fixture.sourceLocal.sessions().isEmpty)
        } catch {
            try? FileManager.default.removeItem(at: controlRoot)
            await fixture.shutdown()
            throw error
        }
        try? FileManager.default.removeItem(at: controlRoot)
    }

    /// A standalone Host is registered at construction and its Local remains in
    /// both the normal and retained teardown graph. An inconclusive join keeps
    /// the exact live owner and paths; an explicit retained cleanup before the
    /// child exits cannot delete; only the later positive join may reclaim.
    @Test func standaloneHostInconclusiveJoinStaysRetainedUntilPositiveCompletion() async throws {
        let holding = try makeHoldingChild(named: "standalone")
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let local = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let host = try fixture.makeStandaloneHost(
                local: local, store: fixture.sourceStore,
                generation: fixture.sourceGeneration, policy: fixture.sourcePolicy)
            #expect(fixture.standaloneHostCountForTesting == 1)
            let terminal = try await fixture.create(host, holding.spec)
            #expect(await waitForHoldingChildFile(holding.ready))
            #expect(await local.sessions().contains { $0.id == terminal.id })

            fixture.childJoinTimeout = .milliseconds(200)
            fixture.allowsInconclusiveTeardownForTesting = true
            var refused = false
            do {
                try await fixture.shutdownHostForSimulatedLoss(host)
            } catch {
                refused = true
            }
            #expect(refused)
            #expect(fixture.isRetainingPathsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await local.sessions().contains { $0.id == terminal.id })
            #expect(await local.shutdownAttemptCountForTesting() == 0)

            // The retained retry is still an actual join attempt. Before the
            // child exits it must remain retained and must not touch paths.
            await fixture.cleanupRetainedFixtureForTesting(timeout: .milliseconds(200))
            #expect(fixture.isRetainingPathsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await local.sessions().contains { $0.id == terminal.id })

            #expect(await releaseHoldingChild(holding))
            await fixture.cleanupRetainedFixtureForTesting()
            #expect(!fixture.isRetainingPathsForTesting)
            #expect(fixture.teardownChildJoinConclusive)
            #expect(!FileManager.default.fileExists(atPath: base.path))
            #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await local.sessions().isEmpty)
        } catch {
            try? FileManager.default.removeItem(at: holding.root)
            await fixture.shutdown()
            throw error
        }
        try? FileManager.default.removeItem(at: holding.root)
    }

    /// A standalone target Host that has already spawned an imported child is
    /// owned by the outer fixture error path from the moment of construction. A
    /// forced failing read after the spawn must release gates/callers, join the
    /// standalone Local's exact child and remove paths without leaving an
    /// unreaped process.
    @Test func standaloneSpawnThenForcedReadErrorIsCleanedByOuterFixture() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        let local = LocalTerminalHost(configuration: HostConfiguration(
            runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()

            let host = try fixture.makeStandaloneHost(
                local: local, store: fixture.targetStore,
                generation: UUID(), policy: fixture.targetPolicy)
            let imported = try await fixture.importForUpgrade(
                .ended(receipt), on: host, operationID: plan.id)
            let target = try #require(imported.target)
            #expect(imported.phase == .committed)
            #expect(await local.sessions().contains { $0.id == target.terminalID })
            #expect(await local.sessions().first?.process.isLive == true)

            // A read/guard immediately after the import spawn. There is
            // deliberately no inner catch: only the outer handler below owns
            // fixture cleanup for this error.
            guard try fixture.targetStore.record(id: SessionRecordID()) == nil else {
                throw UpgradeFixtureError.unexpectedResponse
            }
            throw UpgradeFixtureError.missingValue("forced post-import-spawn read")
        } catch let error as UpgradeFixtureError {
            guard case .missingValue(let reason) = error,
                  reason == "forced post-import-spawn read" else {
                await fixture.shutdown()
                throw error
            }
            // This is the actual outer error handler for the forced post-spawn
            // read. It must own the registered standalone Host, join the child
            // and only then remove paths.
            await fixture.shutdown()
            #expect(fixture.teardownChildJoinConclusive)
            #expect(fixture.teardownUnresolvedChildren.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: base.path))
            #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await local.sessions().isEmpty)
            #expect(await local.shutdownAttemptCountForTesting() == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// A held restarted-Host upgrade flight is a registered fixture caller. An
    /// error unwind must release its fixture-owned gate and join the owner and a
    /// cancelled joiner before any Local handle or path is removed.
    @Test func heldStandaloneUpgradeFlightErrorUnwindJoinsBeforePathRemoval() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let local = LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp")))
            let host = try fixture.makeStandaloneHost(
                local: local, store: fixture.sourceStore,
                generation: fixture.sourceGeneration, policy: fixture.sourcePolicy)
            let terminal = try await fixture.create(
                host,
                TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                                   workingDirectory: "/tmp", title: "held flight",
                                   harness: .shell))
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(
                recordID: recordID, reviewHost: host)
            let gate = fixture.gate()
            let reached = SignalFlag()
            await host.setManagedSourceEndPostAdmissionBarrierForTesting {
                guard !reached.isFired else { return }
                reached.fire()
                await gate.wait()
            }
            // Each caller independently records completion and whether the real
            // fixture paths still existed at that completion instant. These
            // witnesses are checked as soon as teardown returns, before later
            // result awaits can mask a premature path deletion.
            let ownerDone = SignalFlag()
            let ownerSawPaths = SignalFlag()
            let joinerDone = SignalFlag()
            let joinerSawPaths = SignalFlag()
            let fixtureBase = base
            let owner = fixture.call {
                defer {
                    ownerDone.fire()
                    if FileManager.default.fileExists(atPath: fixtureBase.path) {
                        ownerSawPaths.fire()
                    }
                }
                return try await host.endForUpgrade(plan)
            }
            #expect(await waitForSignal(reached))
            let cancelledJoiner = fixture.call {
                defer {
                    joinerDone.fire()
                    if FileManager.default.fileExists(atPath: fixtureBase.path) {
                        joinerSawPaths.fire()
                    }
                }
                return try await host.endForUpgrade(plan)
            }
            #expect(await waitForUpgradeJoin(host, endJoins: 1))
            cancelledJoiner.cancel()

            do {
                throw UpgradeFixtureError.timedOut
            } catch UpgradeFixtureError.timedOut {
                await fixture.shutdown()
                #expect(ownerDone.isFired)
                #expect(joinerDone.isFired)
                #expect(ownerSawPaths.isFired)
                #expect(joinerSawPaths.isFired)
                #expect(fixture.teardownChildJoinConclusive)
                #expect(fixture.teardownUnresolvedChildren.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: base.path))
                #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
                #expect(await local.sessions().isEmpty)

                // Only now may the test inspect the held results. The owner must
                // have completed successfully; the cancelled joiner may surface
                // cancellation, but no other failure is silently discarded.
                do {
                    _ = try await owner.value
                } catch {
                    Issue.record(Comment(rawValue:
                        "held owner end failed after gate release: \(error)"))
                }
                do {
                    _ = try await cancelledJoiner.value
                } catch is CancellationError {
                    // Expected explicit cancellation outcome for the joiner.
                } catch {
                    Issue.record(Comment(rawValue:
                        "cancelled joiner failed unexpectedly: \(error)"))
                }
            } catch {
                await fixture.shutdown()
                throw error
            }
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// A completion record for an earlier exact child cannot be reused as
    /// coverage for a later direct Local child. The later id is observed at
    /// creation (while handles are available); an unrecorded direct Local stop
    /// must retain, not delete, because the old subset omits it.
    @Test func staleCompletionRecordCannotCoverLaterDirectChildAfterUnrecordedStop() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let first = try await fixture.createSourceTerminal()
            try await fixture.sourceLocal.terminateForQuit([first.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            #expect(fixture.preShutdownJoinedChildren.contains(first.id))

            let later = try await fixture.createDirectly(
                fixture.sourceLocal,
                TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                                   workingDirectory: "/tmp", title: "later direct",
                                   harness: .shell))
            try await fixture.sourceLocal.terminateForQuit([later.id])
            let reaped = await fixture.waitForExactChildReap(
                later.id, on: fixture.sourceLocal)
            #expect(reaped)
            guard reaped else {
                fixture.retainUnprovenNegativePreconditionForTesting(
                    "later direct child reap not observed before deliberate release")
                return
            }
            #expect(await fixture.sourceLocal.shutdownAttemptCountForTesting() == 0)
            #expect(fixture.observedChildrenForTesting(fixture.sourceLocal).contains(later.id))
            #expect(!fixture.completedChildrenForTesting(fixture.sourceLocal).contains(later.id))

            // Deliberate unrecorded direct Local release after the later child
            // existed and its exact reap was positively observed. That generic
            // observation does not enter the fixture completion record under
            // test, and both children are ended, so this releases no live orphan.
            await fixture.sourceLocal.shutdown()
            #expect(await fixture.sourceLocal.shutdownAttemptCountForTesting() == 1)

            fixture.allowsInconclusiveTeardownForTesting = true
            await fixture.shutdown()
            #expect(fixture.isRetainingPathsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(!fixture.preShutdownJoinedChildren.contains(later.id))
            #expect(fixture.observedChildrenForTesting(fixture.sourceLocal).contains(later.id))
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// The same stale-subset rule applies to a later imported target child: the
    /// fixture observes the exact import spawn before an unrecorded target Local
    /// release, so the prior completion record cannot authorize deletion.
    @Test func staleCompletionRecordCannotCoverLaterImportedChildAfterUnrecordedStop() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)

            try await fixture.activateTarget()
            let direct = try await fixture.create(
                fixture.targetHost,
                TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                                   workingDirectory: "/tmp", title: "prior target",
                                   harness: .shell))
            try await fixture.targetHost.terminateForQuit([direct.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.targetLocal)
            #expect(completed.isEmpty)
            #expect(fixture.preShutdownJoinedChildren.contains(direct.id))

            let imported = try await fixture.importForUpgrade(
                .ended(receipt), on: fixture.targetHost, operationID: plan.id)
            let target = try #require(imported.target)
            #expect(imported.phase == .committed)
            try await fixture.targetHost.terminateForQuit([target.terminalID])
            let reaped = await fixture.waitForExactChildReap(
                target.terminalID, on: fixture.targetLocal)
            #expect(reaped)
            guard reaped else {
                fixture.retainUnprovenNegativePreconditionForTesting(
                    "imported target child reap not observed before deliberate release")
                return
            }
            #expect(await fixture.targetLocal.shutdownAttemptCountForTesting() == 0)
            #expect(fixture.observedChildrenForTesting(fixture.targetLocal)
                .contains(target.terminalID))
            #expect(!fixture.completedChildrenForTesting(fixture.targetLocal)
                .contains(target.terminalID))

            // Deliberate unrecorded direct Local release after the later imported
            // child existed and its exact reap was positively observed. That
            // generic observation does not enter the fixture completion record
            // under test, and the imported child is ended, not a live orphan.
            await fixture.targetLocal.shutdown()
            #expect(await fixture.targetLocal.shutdownAttemptCountForTesting() == 1)

            fixture.allowsInconclusiveTeardownForTesting = true
            await fixture.shutdown()
            #expect(fixture.isRetainingPathsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(!fixture.preShutdownJoinedChildren.contains(target.terminalID))
            #expect(fixture.observedChildrenForTesting(fixture.targetLocal)
                .contains(target.terminalID))
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// A controlled RPC-import handoff is still capable of real Host entry
    /// before its import flight exists, while the client-facing operation has
    /// already failed. Teardown/retained retry/simulated loss must preserve the
    /// actual transport, Host, Local and pending-task graph. Only the controlled
    /// continuation's committed import plus exact positive child reap may end
    /// the ambiguity.
    @Test func ambiguousRPCImportHandoffRetainsActualGraphUntilControlledCompletion() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()
            try fixture.startRPC()
            let sourceClient = try #require(fixture.sourceClient)
            let targetClient = try #require(fixture.targetClient)
            _ = await sourceClient.sessions()
            let targetHost = fixture.targetHost
            let targetLocal = fixture.targetLocal

            // The controlled submission is owned here and held BEFORE the real
            // Host import (and therefore before import-flight registration).
            let handoff = fixture.submitControlledImportHandoff(
                on: targetHost, authorization: .ended(receipt), operationID: plan.id)
            #expect(await waitForSignal(handoff.submitted))
            #expect(handoff.submitted.isFired)
            #expect(!handoff.completed.isFired)
            #expect(await targetHost.upgradeFlightCountsForTesting().import == 0)
            #expect(await targetLocal.sessions().isEmpty)

            // The client-facing transport fails through the actual shared
            // fixture import path. This marks the exact operation ambiguous.
            await targetClient.disconnect()
            var failed = false
            do {
                _ = try await fixture.importThroughRPC(
                    targetClient, on: targetHost, .ended(receipt),
                    operationID: plan.id)
            } catch {
                failed = true
            }
            #expect(failed)
            #expect(fixture.hasUnprovenRPCImportForTesting(plan.id))
            #expect(await targetHost.upgradeFlightCountsForTesting().import == 0)
            #expect(await targetLocal.sessions().isEmpty)

            fixture.allowsInconclusiveTeardownForTesting = true
            await fixture.shutdown()

            // Witnesses at the retention return, BEFORE releasing or awaiting
            // the pending continuation: empty tables did not release the graph.
            #expect(fixture.isRetainingPathsForTesting)
            #expect(fixture.retainedRPCTransportsForTesting)
            #expect(fixture.hasUnprovenRPCWorkForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(!handoff.completed.isFired)
            #expect(await targetHost.upgradeFlightCountsForTesting().import == 0)
            #expect(await targetLocal.sessions().isEmpty)
            #expect(try await fixture.directory.lifecycleStatus(plan.id) != nil)
            // The original source connection is still live. A fresh probe also
            // proves the target server listener/engine survived retained
            // teardown; the failed client connection itself is not resurrected.
            #expect(await fixture.sourceClient?.runtimeInfo() != nil)
            let targetProbe = RemoteTerminalHost(paths: fixture.targetPaths)
            _ = await targetProbe.sessions()
            #expect(await targetProbe.runtimeInfo() != nil)
            await targetProbe.disconnect()

            // Simulated loss and an explicit retained retry both remain
            // conservative while the same pending submission is unproven.
            var simulatedLossRefused = false
            do {
                try await fixture.shutdownHostForSimulatedLoss(targetHost)
            } catch {
                simulatedLossRefused = true
            }
            #expect(simulatedLossRefused)
            #expect(fixture.isRetainingPathsForTesting)
            #expect(fixture.retainedRPCTransportsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))

            await fixture.cleanupRetainedFixtureForTesting(timeout: .milliseconds(200))
            #expect(fixture.isRetainingPathsForTesting)
            #expect(fixture.retainedRPCTransportsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(!handoff.completed.isFired)

            // Controlled continuation reaches the REAL Host import and Local.
            handoff.release()
            let imported = try await handoff.waitForResult()
            #expect(handoff.completed.isFired)
            let target = try #require(imported.target)
            #expect(imported.phase == .committed)
            #expect(await targetLocal.sessions().contains { $0.id == target.terminalID })
            #expect(await targetLocal.sessions()
                .first(where: { $0.id == target.terminalID })?.process.isLive == true)

            // The exact child remains owned through its identity-checked reap.
            try await targetHost.terminateForQuit([target.terminalID])
            let reaped = await fixture.waitForExactChildReap(
                target.terminalID, on: targetLocal)
            #expect(reaped)
            guard reaped else {
                fixture.retainUnprovenNegativePreconditionForTesting(
                    "controlled imported child reap not observed")
                return
            }
            let resolved = try await fixture.resolveControlledImportSubmission(
                handoff, operationID: plan.id,
                expectedTarget: target.terminalID, on: targetLocal)
            #expect(resolved == imported)
            #expect(!fixture.hasUnprovenRPCImportForTesting(plan.id))
            #expect(await targetHost.upgradeFlightCountsForTesting().import == 0)

            // With affirmative submission and child evidence, the retained
            // retry may finally release the actual graph and paths.
            await fixture.cleanupRetainedFixtureForTesting()
            #expect(!fixture.isRetainingPathsForTesting)
            #expect(fixture.teardownChildJoinConclusive)
            #expect(!FileManager.default.fileExists(atPath: base.path))
            #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await targetLocal.sessions().isEmpty)
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// RPC producer failures exposed while teardown is joining registered
    /// callers are caught by the post-join recheck, not the initial precheck.
    /// Both the create Boolean and the exact import operation are exercised.
    @Test func rpcProducerFailureDuringCallerJoinRetainsTransportsBeforeRelease() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()
            try fixture.startRPC()
            let sourceClient = try #require(fixture.sourceClient)
            let targetClient = try #require(fixture.targetClient)
            let sourceHost = fixture.sourceHost
            let targetHost = fixture.targetHost
            let targetLocal = fixture.targetLocal
            await sourceClient.disconnect()
            await targetClient.disconnect()

            let gate = fixture.gate()
            let createFailed = SignalFlag()
            let importFailed = SignalFlag()
            // Both operations run sequentially in this one registered caller:
            // their shared error paths mutate fixture ownership bookkeeping,
            // which belongs to the single task, not concurrent child tasks.
            _ = fixture.call {
                await gate.wait()
                do {
                    _ = try await fixture.createThroughRPC(
                        sourceClient, on: sourceHost,
                        TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                                           workingDirectory: "/tmp",
                                           title: "ambiguous rpc create", harness: .shell))
                } catch {
                    createFailed.fire()
                }
                do {
                    _ = try await fixture.importThroughRPC(
                        targetClient, on: targetHost, .ended(receipt),
                        operationID: plan.id)
                } catch {
                    importFailed.fire()
                }
            }

            fixture.allowsInconclusiveTeardownForTesting = true
            await fixture.shutdown()

            #expect(createFailed.isFired)
            #expect(importFailed.isFired)
            #expect(fixture.hasUnprovenRPCImportForTesting(plan.id))
            #expect(fixture.hasUnprovenRPCWorkForTesting)
            #expect(fixture.isRetainingPathsForTesting)
            #expect(fixture.retainedRPCTransportsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await targetLocal.sessions().isEmpty)
            let sourceSessions = await fixture.sourceLocal.sessions()
            #expect(sourceSessions.allSatisfy { !$0.process.isLive })
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// A controlled import that reaches the real Host and fails, plus one
    /// cancelled before entry, leave no child or flight; the intentionally
    /// unproven graph is retained rather than inferred clean from emptiness.
    @Test func controlledImportHandoffErrorAndCancellationDoNotOrphanChildren() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let plan = try await fixture.reserveReviewedUpgrade(recordID: recordID)
            let receipt = try await fixture.endSource(plan)
            try await fixture.activateTarget()
            try fixture.startRPC()
            let targetClient = try #require(fixture.targetClient)
            let targetHost = fixture.targetHost
            let targetLocal = fixture.targetLocal
            fixture.allowsInconclusiveTeardownForTesting = true

            // Error: the controlled submission enters the real Host import and
            // fails before any target pin/spawn.
            let errorHandoff = fixture.submitControlledImportHandoff(
                on: targetHost, authorization: .ended(receipt), operationID: UUID())
            #expect(await waitForSignal(errorHandoff.submitted))
            errorHandoff.release()
            #expect(await throwsIssue(.wrongOwner) {
                _ = try await errorHandoff.waitForResult()
            })
            #expect(errorHandoff.completed.isFired)
            #expect(await targetHost.upgradeFlightCountsForTesting().import == 0)
            #expect(await targetLocal.sessions().isEmpty)

            // Cancellation before Host entry: the task is released from its
            // fixture gate and observes cancellation without calling the owner.
            let cancelHandoff = fixture.submitControlledImportHandoff(
                on: targetHost, authorization: .ended(receipt), operationID: plan.id)
            #expect(await waitForSignal(cancelHandoff.submitted))

            await targetClient.disconnect()
            var clientFailed = false
            do {
                _ = try await fixture.importThroughRPC(
                    targetClient, on: targetHost, .ended(receipt),
                    operationID: plan.id)
            } catch {
                clientFailed = true
            }
            #expect(clientFailed)
            #expect(fixture.hasUnprovenRPCImportForTesting(plan.id))
            cancelHandoff.cancel()
            cancelHandoff.release()
            do {
                _ = try await cancelHandoff.waitForResult()
                Issue.record(Comment(rawValue: "cancelled handoff unexpectedly succeeded"))
            } catch is CancellationError {
                // Expected: cancellation is observed before owner entry.
            } catch {
                Issue.record(Comment(rawValue: "cancelled handoff failed unexpectedly: \(error)"))
            }
            #expect(cancelHandoff.completed.isFired)
            #expect(cancelHandoff.recordedStatusForTesting == nil)
            #expect(await targetHost.upgradeFlightCountsForTesting().import == 0)
            #expect(await targetLocal.sessions().isEmpty)

            await fixture.shutdown()
            #expect(fixture.isRetainingPathsForTesting)
            #expect(fixture.retainedRPCTransportsForTesting)
            #expect(fixture.hasUnprovenRPCWorkForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await targetLocal.sessions().isEmpty)
            #expect(await targetHost.upgradeFlightCountsForTesting().import == 0)
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// A durable manual retirement receipt, a retired phase and the production
    /// retirement local stop are all authorization evidence, not the fixture's
    /// exact controlled-child completion. Without the positive join record the
    /// actual owners and paths stay retained; this test intentionally leaves the
    /// childless fixture retained rather than infer completion from emptiness.
    /// A later simulated-loss call also cannot repair the missing record from the
    /// already-stopped Local's empty table.
    @Test func retirementReceiptAloneCannotAuthorizeFixtureDeletionWithoutExactChildCompletion() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            try await fixture.activateTarget()
            let revision = try await fixture.directory.snapshot().revision
            try await fixture.directory.beginRetirement(fixture.sourceReference,
                                                        expectedRevision: revision)
            let retirementRevision = try await fixture.directory.snapshot().revision
            let saved = HostRetirementReceipt(host: fixture.sourceReference,
                                              directoryRevision: retirementRevision)
            try await fixture.directory.recordRetirementReceipt(saved)

            let receipt = try await fixture.sourceHost.prepareRetirement(
                expected: fixture.sourceReference)
            #expect(receipt == saved)
            #expect(await fixture.sourceLocal.shutdownAttemptCountForTesting() == 1)
            #expect(!fixture.preShutdownJoinedChildren.contains(terminal.id))

            fixture.allowsInconclusiveTeardownForTesting = true
            await fixture.shutdown()
            #expect(fixture.isRetainingPathsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == saved)

            // The receipt-only fixture is already stopped and has no completion
            // record. A simulated-loss call must reject before recording rather
            // than create an empty record that the retained retry could accept.
            var repaired = false
            do {
                try await fixture.shutdownHostForSimulatedLoss(fixture.sourceHost)
            } catch {
                repaired = true
            }
            #expect(repaired)
            #expect(fixture.isRetainingPathsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(!fixture.hasCompletionRecordForTesting(fixture.sourceLocal))

            // A retained retry may only validate an existing lifetime record. It
            // still cannot delete this intentionally unproven fixture.
            await fixture.cleanupRetainedFixtureForTesting()
            #expect(fixture.isRetainingPathsForTesting)
            #expect(FileManager.default.fileExists(atPath: base.path))
            #expect(FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == saved)
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    /// Actual positive completion of an ordinary-ended controlled child, captured
    /// before the production retirement Local stop, is sufficient. The fixture
    /// teardown performs no second Local stop once that exact join is recorded.
    @Test func ordinaryEndedChildCompletionPermitsRetirementTeardownWithoutSecondAttempt() async throws {
        let fixture = try await UpgradeFixture.make()
        let base = fixture.base
        let runtimeRoot = fixture.runtimeRoot
        do {
            let terminal = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
            let completed = await fixture.recordPositiveChildCompletion(fixture.sourceLocal)
            #expect(completed.isEmpty)
            #expect(fixture.preShutdownJoinedChildren.contains(terminal.id))
            try await fixture.activateTarget()

            let receipt = try await fixture.sourceHost.prepareRetirement(
                expected: fixture.sourceReference)
            #expect(try await fixture.directory.retirement(fixture.sourceReference) == receipt)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceBuild }?.phase == .retired)
            #expect(await fixture.sourceLocal.shutdownAttemptCountForTesting() == 1)

            await fixture.shutdown()
            #expect(fixture.teardownChildJoinConclusive)
            #expect(fixture.teardownUnresolvedChildren.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: base.path))
            #expect(!FileManager.default.fileExists(atPath: runtimeRoot.path))
            #expect(await fixture.sourceLocal.shutdownAttemptCountForTesting() == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
    }
}
#endif
