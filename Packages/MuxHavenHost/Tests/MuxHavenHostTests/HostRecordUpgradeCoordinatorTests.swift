#if canImport(Darwin)
import Foundation
import Testing
import CSQLite
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

private enum CoordinatorFixtureError: Error {
    case missingValue(String)
    case timedOut
}

private func waitUntil(_ condition: () async -> Bool,
                       timeout: Duration = .seconds(5)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// A bounded asynchronous gate used to hold one external owner-side effect while
/// another independent coordinator reaches the same operation.
private actor AsyncGate {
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

private actor AsyncSignal {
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

private func executeCatalogueSQL(_ fixture: CoordinatorFixture, build: HostBuildKey,
                                 _ sql: String) throws {
    let directory = try HostServicePaths.managedCatalogueDirectory(
        namespace: fixture.namespace, build: build, base: fixture.base)
    let url = directory.appendingPathComponent("sessions.sqlite")
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else {
        throw CoordinatorFixtureError.missingValue("source catalogue")
    }
    defer { sqlite3_close(database) }
    sqlite3_busy_timeout(database, 1_000)
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw CoordinatorFixtureError.missingValue("source catalogue SQL")
    }
}

/// Durable private retry-validation identity, read through a side connection so
/// the regression observes the shared rows rather than a coordinator cache.
private func retryValidationRow(_ fixture: CoordinatorFixture,
                                operationID: UUID) -> (token: String, state: String)? {
    var database: OpaquePointer?
    guard sqlite3_open_v2(fixture.directoryRoot.databaseURL.path, &database,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else { return nil }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    let sql = """
        SELECT token, state FROM retry_validations
        WHERE operation_id = '\(operationID.uuidString)'
        """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
          let token = sqlite3_column_text(statement, 0),
          let state = sqlite3_column_text(statement, 1) else { return nil }
    return (String(cString: token), String(cString: state))
}

/// Durable private source-end admission, read through a side connection so the
/// regressions observe the shared row rather than a coordinator/owner cache.
private func sourceEndAdmissionRow(
    _ fixture: CoordinatorFixture, operationID: UUID
) -> (token: String, recordID: String, hostID: String, generation: String,
      terminalID: String, contextRevision: Int64)? {
    var database: OpaquePointer?
    guard sqlite3_open_v2(fixture.directoryRoot.databaseURL.path, &database,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else { return nil }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    let sql = """
        SELECT token, record_id, host_id, generation, terminal_id, context_revision
        FROM source_end_admissions
        WHERE operation_id = '\(operationID.uuidString)'
        """
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
          let token = sqlite3_column_text(statement, 0),
          let recordID = sqlite3_column_text(statement, 1),
          let hostID = sqlite3_column_text(statement, 2),
          let generation = sqlite3_column_text(statement, 3),
          let terminalID = sqlite3_column_text(statement, 4) else { return nil }
    return (String(cString: token), String(cString: recordID),
            String(cString: hostID), String(cString: generation),
            String(cString: terminalID), sqlite3_column_int64(statement, 5))
}

/// A synthetic v1 OpenCode executable for the controlled recovery fixtures.
/// It answers only the version probe and otherwise stays alive so the target
/// Host has a real PTY to own; no user provider or global shell file is touched.
private func installSyntheticOpenCodeBinary(in directory: URL) throws -> URL {
    let bin = directory.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let executable = bin.appendingPathComponent("opencode")
    try Data("""
    #!/bin/sh
    if [ "$1" = "--version" ]; then printf '1.19.4\\n'; exit 0; fi
    exec /bin/sleep 20
    """.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                          ofItemAtPath: executable.path)
    return executable
}

private func installSyntheticOpenCodeProvider(_ history: RecoveryHistoryFixture) throws {
    _ = try installSyntheticOpenCodeBinary(in: history.directory)
    try installLoginShellStartup("export PATH=\"$HOME/bin:/usr/bin:/bin:/usr/sbin:/sbin\"\n",
                                 in: history.directory)
}

/// A login-shell environment whose only OpenCode provider is the synthetic
/// binary. ZDOTDIR keeps the provider ahead of system paths after the login
/// profile runs, even when a recovery context overrides HOME.
private func syntheticOpenCodeEnvironment(in home: URL) throws -> [String: String] {
    let executable = try installSyntheticOpenCodeBinary(in: home)
    let bin = executable.deletingLastPathComponent().path
    for name in [".zshenv", ".zprofile"] {
        try Data("export PATH=\"\(bin):$PATH\"\n".utf8)
            .write(to: home.appendingPathComponent(name))
    }
    var environment = ProcessInfo.processInfo.environment
    environment["HOME"] = home.path
    environment["ZDOTDIR"] = home.path
    environment["PATH"] = bin + ":" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
    return environment
}

private func cleanupSQL(record: RetainedSession, hostID: UUID, state: String) -> String {
    """
    INSERT INTO transfer_attempt_cleanups(record_id, terminal_id, host_id, generation, state, updated)
    VALUES('\(record.id.rawValue.uuidString)', '\(record.terminal.id.rawValue.uuidString)',
           '\(hostID.uuidString)', '\(record.generation.uuidString)', '\(state)', 0)
    ON CONFLICT(terminal_id) DO UPDATE SET state = excluded.state
    """
}

private func coordinatorIssue(_ error: any Error) -> HostLifecycleIssue? {
    if let issue = error as? HostLifecycleIssue { return issue }
    guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
    return HostLifecycleIssue(rawValue: raw)
}

private func throwsCoordinatorIssue(_ issue: HostLifecycleIssue,
                                    _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch {
        return coordinatorIssue(error) == issue
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ next: Bool) { lock.withLock { value = next } }
    var current: Bool { lock.withLock { value } }
}

/// The external peer boundary only. Faults model a lost transport reply or a
/// pre-admission refusal; the underlying production Host still performs every
/// real effect.
private actor FaultingPeer: HostLifecyclePeer {
    private let underlying: any HostLifecyclePeer
    private var failImportBefore: HostLifecycleIssue?
    private var failImportAfterOnce = false
    private var failEndBefore: HostLifecycleIssue?
    private var failEndAfterOnce = false
    private var failRuntimeInfoOnce = false
    private var pauseRuntimeInfo: (entered: AsyncSignal, gate: AsyncGate,
                                   unavailable: Bool)?
    private var beforeImport: (@Sendable () async -> Void)?
    private(set) var importCalls = 0
    private(set) var endCalls = 0

    init(underlying: any HostLifecyclePeer) {
        self.underlying = underlying
    }

    func failNextImport(before issue: HostLifecycleIssue) { failImportBefore = issue }
    func failNextImport(afterForwarding: Bool) { failImportAfterOnce = afterForwarding }
    func failNextEnd(before issue: HostLifecycleIssue) { failEndBefore = issue }
    func failNextEnd(afterForwarding: Bool) { failEndAfterOnce = afterForwarding }
    func failNextRuntimeInfo() { failRuntimeInfoOnce = true }
    func pauseNextRuntimeInfo(entered: AsyncSignal, gate: AsyncGate,
                              unavailable: Bool = false) {
        pauseRuntimeInfo = (entered, gate, unavailable)
    }
    func observeBeforeImport(_ body: @escaping @Sendable () async -> Void) { beforeImport = body }
    func clearFaults() {
        failImportBefore = nil
        failImportAfterOnce = false
        failEndBefore = nil
        failEndAfterOnce = false
        failRuntimeInfoOnce = false
        pauseRuntimeInfo = nil
        beforeImport = nil
    }
    func importCallCount() -> Int { importCalls }
    func endCallCount() -> Int { endCalls }

    func runtimeInfo() async -> HostRuntimeInfo? {
        if let pause = pauseRuntimeInfo {
            pauseRuntimeInfo = nil
            await pause.entered.fire()
            await pause.gate.wait()
            if pause.unavailable { return nil }
        }
        if failRuntimeInfoOnce {
            failRuntimeInfoOnce = false
            return nil
        }
        return await underlying.runtimeInfo()
    }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? {
        await underlying.runtimeInfo(for: terminal)
    }
    func availabilityProblem() async -> String? { await underlying.availabilityProblem() }
    func sessions() async -> [TerminalSession] { await underlying.sessions() }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        await underlying.sessionUpdates()
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        try await underlying.create(spec)
    }
    func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        try await underlying.createWorktree(request, operationID: operationID)
    }
    func worktrees(at directory: String) async throws -> [GitWorktree] {
        try await underlying.worktrees(at: directory)
    }
    func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        try await underlying.repositorySnapshot(at: directory)
    }
    func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        try await underlying.repositoryDiff(at: directory, path: path, side: side)
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        try await underlying.attach(id)
    }
    func attach(_ id: TerminalSessionID,
                openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
        try await underlying.attach(id, openCodeNativeTabsRevision: openCodeNativeTabsRevision)
    }
    func detach(_ attachmentID: UUID) async { await underlying.detach(attachmentID) }
    func setFocus(_ attachmentID: UUID, focused: Bool) async {
        await underlying.setFocus(attachmentID, focused: focused)
    }
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        try await underlying.sendInput(bytes, to: id)
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        try await underlying.resize(id, columns: columns, rows: rows)
    }
    func terminate(_ id: TerminalSessionID) async throws { try await underlying.terminate(id) }
    func terminateForQuit(_ ids: [TerminalSessionID]) async throws {
        try await underlying.terminateForQuit(ids)
    }
    func takeControl(_ id: TerminalSessionID) async throws { try await underlying.takeControl(id) }
    func forget(_ id: TerminalSessionID) async throws { try await underlying.forget(id) }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        try await underlying.preview(id, lines: lines)
    }
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        try await underlying.mutateMetadata(id, mutation: mutation)
    }
    func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws {
        try await underlying.updateMetadata(id, metadata: metadata)
    }
    func setAppearance(_ appearance: TerminalAppearance) async {
        await underlying.setAppearance(appearance)
    }
    func loadMoreHistory() async { await underlying.loadMoreHistory() }
    func moreHistoryAvailable() async -> Bool { await underlying.moreHistoryAvailable() }
    func performOpenCodeTabOperation(_ terminalID: TerminalSessionID, attachmentID: UUID,
                                     bridgeID: UUID, layoutGeneration: UInt64,
                                     operation: OpenCodeTabOperation) async throws {
        try await underlying.performOpenCodeTabOperation(
            terminalID, attachmentID: attachmentID, bridgeID: bridgeID,
            layoutGeneration: layoutGeneration, operation: operation)
    }
    func setOpenCodeTabsPresentation(_ terminalID: TerminalSessionID, attachmentID: UUID,
                                     bridgeID: UUID, layoutGeneration: UInt64,
                                     reportSequence: UInt64, ready: Bool) async throws {
        try await underlying.setOpenCodeTabsPresentation(
            terminalID, attachmentID: attachmentID, bridgeID: bridgeID,
            layoutGeneration: layoutGeneration, reportSequence: reportSequence, ready: ready)
    }
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?,
                 operationID: UUID, target: OpenCodeResumeContext?,
                 newConversation: Bool) async throws -> TerminalSession {
        try await underlying.recover(id, configuration: configuration,
                                     operationID: operationID, target: target,
                                     newConversation: newConversation)
    }
    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext {
        try await underlying.reviewForUpgrade(recordID: recordID, restoration: restoration)
    }
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        endCalls += 1
        if let failEndBefore {
            self.failEndBefore = nil
            throw TerminalHostError.launchFailed(failEndBefore.rawValue)
        }
        let receipt = try await underlying.endForUpgrade(plan)
        if failEndAfterOnce {
            failEndAfterOnce = false
            throw TerminalHostError.notRunning
        }
        return receipt
    }
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        importCalls += 1
        if let beforeImport { await beforeImport() }
        if let failImportBefore {
            self.failImportBefore = nil
            throw TerminalHostError.launchFailed(failImportBefore.rawValue)
        }
        let status = try await underlying.importForUpgrade(authorization,
                                                           operationID: operationID)
        if failImportAfterOnce {
            failImportAfterOnce = false
            throw TerminalHostError.notRunning
        }
        return status
    }
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        try await underlying.upgradeStatus(operationID)
    }
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        try await underlying.prepareRetirement(expected: expected)
    }
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        try await underlying.endForMaintenance(request)
    }
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus {
        try await underlying.maintenanceStatus(identity)
    }
    func disconnect() async { await underlying.disconnect() }
}

/// A second facade with independent transport wrappers over the same real RPC
/// servers. The wrappers are external-boundary fakes only; the owner Hosts,
/// directory and effects are shared production instances.
private struct IndependentConnection {
    let facade: MultiplexedTerminalHost
    let sourcePeer: FaultingPeer
    let targetPeer: FaultingPeer
}

/// Real private Host directory, real managed Hosts and real RPC sockets. The
/// faulting peer only changes the external transport reply boundary.
private final class CoordinatorFixture: @unchecked Sendable {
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
    let sourceLocal: LocalTerminalHost
    let targetLocal: LocalTerminalHost
    let sourceHost: PersistentTerminalHost
    let targetHost: PersistentTerminalHost
    let sourcePaths: HostServicePaths
    let targetPaths: HostServicePaths
    let sourcePeer: FaultingPeer
    let targetPeer: FaultingPeer
    let facade: MultiplexedTerminalHost
    private var sourceServer: HostRPCServer?
    private var targetServer: HostRPCServer?
    private let lock = NSLock()
    private var sourceConnects = 0
    private var targetConnects = 0

    private init(base: URL, runtimeRoot: URL, directoryRoot: HostDirectoryFixture,
                 directory: HostDirectoryStore, sourceBuild: HostBuildKey, targetBuild: HostBuildKey,
                 sourceRuntime: HostRuntimeRecord, targetRuntime: HostRuntimeRecord,
                 sourceStore: SessionStore, targetStore: SessionStore,
                 sourceGeneration: UUID, targetGeneration: UUID,
                 sourcePolicy: ManagedHostPolicy, targetPolicy: ManagedHostPolicy,
                 sourceLocal: LocalTerminalHost, targetLocal: LocalTerminalHost,
                 sourceHost: PersistentTerminalHost, targetHost: PersistentTerminalHost,
                 sourcePaths: HostServicePaths, targetPaths: HostServicePaths,
                 sourcePeer: FaultingPeer, targetPeer: FaultingPeer,
                 facade: MultiplexedTerminalHost) {
        self.base = base; self.runtimeRoot = runtimeRoot
        self.directoryRoot = directoryRoot; self.directory = directory
        self.sourceBuild = sourceBuild; self.targetBuild = targetBuild
        self.sourceRuntime = sourceRuntime; self.targetRuntime = targetRuntime
        self.sourceStore = sourceStore; self.targetStore = targetStore
        self.sourceGeneration = sourceGeneration; self.targetGeneration = targetGeneration
        self.sourcePolicy = sourcePolicy; self.targetPolicy = targetPolicy
        self.sourceLocal = sourceLocal; self.targetLocal = targetLocal
        self.sourceHost = sourceHost; self.targetHost = targetHost
        self.sourcePaths = sourcePaths; self.targetPaths = targetPaths
        self.sourcePeer = sourcePeer; self.targetPeer = targetPeer
        self.facade = facade
    }

    static func make(syntheticOpenCode: Bool = false, syntheticClaude: Bool = false,
                     environment: [String: String]? = nil) async throws -> CoordinatorFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-coordinator-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let runtimeRoot = URL(fileURLWithPath: "/private/tmp/mh-co-" + UUID().uuidString.prefix(8))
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
            let sourcePolicy = ManagedHostPolicy(
                directory: directory, build: sourceBuild,
                reference: HostReference(hostID: sourceStore.hostID, generation: sourceGeneration),
                catalogueBase: base)
            let targetPolicy = ManagedHostPolicy(
                directory: directory, build: targetBuild,
                reference: HostReference(hostID: targetStore.hostID, generation: targetGeneration),
                catalogueBase: base)
            // A direct-harness target needs the production hook path present; a
            // private executable keeps this fixture independent of build order
            // and of any user shell configuration.
            let hook: URL
            let sourceLocal: LocalTerminalHost
            let targetEnvironment: [String: String]?
            if syntheticClaude {
                var root = URL(fileURLWithPath: #filePath)
                for _ in 0..<5 { root.deleteLastPathComponent() }
                hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
                let environment = try syntheticClaudeEnvironment(in: base)
                sourceLocal = LocalTerminalHost(configuration: HostConfiguration(hookExecutable: hook, runtimeBase: runtimeRoot),
                                                monitorSession: .shared, environment: environment)
                targetEnvironment = environment
            } else {
                hook = base.appendingPathComponent("muxhaven-hook")
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: hook)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
                sourceLocal = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: runtimeRoot))
                targetEnvironment = nil
            }
            let targetLocal: LocalTerminalHost
            if syntheticOpenCode {
                let home = base.appendingPathComponent("synthetic-home")
                try FileManager.default.createDirectory(
                    at: home, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                targetLocal = LocalTerminalHost(configuration: HostConfiguration(hookExecutable: hook, runtimeBase: runtimeRoot),
                                                monitorSession: .shared, environment: try syntheticOpenCodeEnvironment(in: home))
            } else if let targetEnvironment {
                targetLocal = LocalTerminalHost(
                    configuration: HostConfiguration(
                        hookExecutable: hook, runtimeBase: runtimeRoot),
                    monitorSession: .shared, environment: targetEnvironment)
            } else if let environment {
                targetLocal = LocalTerminalHost(
                    configuration: HostConfiguration(
                        hookExecutable: hook, runtimeBase: runtimeRoot),
                    monitorSession: .shared, environment: environment)
            } else {
                targetLocal = LocalTerminalHost(configuration: HostConfiguration(
                    hookExecutable: hook, runtimeBase: runtimeRoot))
            }
            let sourceHost = try PersistentTerminalHost(
                local: sourceLocal, store: sourceStore, generation: sourceGeneration,
                policy: sourcePolicy, recoveryValidator: { _, _ in })
            let targetHost = try PersistentTerminalHost(
                local: targetLocal, store: targetStore, generation: targetGeneration,
                policy: targetPolicy, recoveryValidator: { _, _ in })
            let sourcePaths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: sourceBuild,
                base: URL(fileURLWithPath: "/private/tmp"))
            let targetPaths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: targetBuild,
                base: URL(fileURLWithPath: "/private/tmp"))
            let sourcePeer = FaultingPeer(underlying: RemoteTerminalHost(
                paths: sourcePaths, ensureService: { throw TerminalHostError.notRunning },
                resolveOpenCodeVersion: { _ in "2.2.7" }))
            let targetPeer = FaultingPeer(underlying: RemoteTerminalHost(
                paths: targetPaths, ensureService: { throw TerminalHostError.notRunning },
                resolveOpenCodeVersion: { _ in "2.2.7" }))
            let box = CoordinatorConnectBox(sourceBuild: sourceBuild, targetBuild: targetBuild,
                                            sourcePeer: sourcePeer, targetPeer: targetPeer)
            let facade = MultiplexedTerminalHost(
                directory: directory, catalogueBase: base,
                resolveOpenCodeVersion: { _ in "2.2.7" },
                connect: { record in try await box.connect(record) })
            let fixture = CoordinatorFixture(
                base: base, runtimeRoot: runtimeRoot, directoryRoot: directoryRoot,
                directory: directory, sourceBuild: sourceBuild, targetBuild: targetBuild,
                sourceRuntime: sourceRuntime, targetRuntime: targetRuntime,
                sourceStore: sourceStore, targetStore: targetStore,
                sourceGeneration: sourceGeneration, targetGeneration: targetGeneration,
                sourcePolicy: sourcePolicy, targetPolicy: targetPolicy,
                sourceLocal: sourceLocal, targetLocal: targetLocal,
                sourceHost: sourceHost, targetHost: targetHost,
                sourcePaths: sourcePaths, targetPaths: targetPaths,
                sourcePeer: sourcePeer, targetPeer: targetPeer, facade: facade)
            box.owner = fixture
            return fixture
        } catch {
            directoryRoot.remove()
            try? FileManager.default.removeItem(at: runtimeRoot)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    private static func syntheticClaudeEnvironment(in home: URL) throws -> [String: String] {
        let cli = home.appendingPathComponent("claude")
        try Data(#"""
        #!/bin/sh
        while [ $# -gt 0 ]; do
          case "$1" in
            --resume) id=$2; source=resume; shift 2;;
            --session-id) id=$2; source=startup; shift 2;;
            *) shift;;
          esac
        done
        printf '{"session_id":"%s","transcript_path":"/tmp/%s.jsonl","cwd":"/tmp","hook_event_name":"SessionStart","source":"%s"}' "$id" "$id" "$source" | "$MUXHAVEN_HOOK" --source claude-code
        if [ "$source" = startup ]; then
          printf '{"session_id":"%s","transcript_path":"/tmp/%s.jsonl","cwd":"/tmp","hook_event_name":"UserPromptSubmit","prompt":"Live source title"}' "$id" "$id" | "$MUXHAVEN_HOOK" --source claude-code
        fi
        exec /bin/sleep 20
        """#.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try Data("export PATH=\"\(home.path):$PATH\"\n".utf8).write(to: home.appendingPathComponent(".zshenv"))
        return ["HOME": home.path, "ZDOTDIR": home.path, "PATH": home.path + ":/usr/bin:/bin:/usr/sbin:/sbin"]
    }

    var sourceReference: HostReference {
        HostReference(hostID: sourceRuntime.hostID, generation: sourceGeneration)
    }
    var targetReference: HostReference {
        HostReference(hostID: targetRuntime.hostID, generation: targetGeneration)
    }

    /// A second facade with its own directory actor on the same database. This
    /// models one GUI process reconnecting independently, not a second owner.
    func makeFacade(directory: HostDirectoryStore) -> MultiplexedTerminalHost {
        MultiplexedTerminalHost(directory: directory, catalogueBase: base,
                                resolveOpenCodeVersion: { _ in "2.2.7" }) { [weak self] record in
            guard let self else { throw TerminalHostError.notRunning }
            self.noteConnect(record.key)
            if record.key == self.sourceBuild { return self.sourcePeer }
            if record.key == self.targetBuild { return self.targetPeer }
            throw TerminalHostError.notRunning
        }
    }

    /// Independent peer actors for deterministic schedules. Each wrapper can be
    /// paused independently while both reach the same source/target owners.
    func makeIndependentConnection(directory: HostDirectoryStore) -> IndependentConnection {
        let source = FaultingPeer(underlying: RemoteTerminalHost(
            paths: sourcePaths, ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in "2.2.7" }))
        let target = FaultingPeer(underlying: RemoteTerminalHost(
            paths: targetPaths, ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in "2.2.7" }))
        let box = CoordinatorConnectBox(sourceBuild: sourceBuild, targetBuild: targetBuild,
                                        sourcePeer: source, targetPeer: target)
        box.owner = self
        let facade = MultiplexedTerminalHost(
            directory: directory, catalogueBase: base,
            resolveOpenCodeVersion: { _ in "2.2.7" },
            connect: { record in try await box.connect(record) })
        return IndependentConnection(facade: facade, sourcePeer: source, targetPeer: target)
    }

    /// Seed a durable ended attempt with no cleanup acknowledgement. Callers add
    /// the exact confirmed/unconfirmed cleanup row they mean to test.
    func seedEndedSource(harness: HarnessKind = .shell,
                         workingDirectory: String = "/tmp",
                         openCodeResume: OpenCodeResumeContext? = nil,
                         metadata: SessionMetadata = SessionMetadata(
                            customName: "Ended", pinned: true))
        async throws -> (record: RetainedSession, route: HostRecordRoute) {
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let attemptGeneration = UUID()
        let terminal = TerminalSession(
            id: terminalID, title: "ended", workingDirectory: workingDirectory,
            harness: harness, process: .exited(code: 0),
            openCodeConfiguration: openCodeResume?.configuration,
            recordID: recordID, metadata: metadata, openCodeResume: openCodeResume,
            retentionReason: .naturalExit)
        let record = RetainedSession(id: recordID, generation: attemptGeneration,
                                     terminal: terminal)
        try sourceStore.save(record)
        try sourceStore.recordObservedProcessEnd(
            recordID: record.id, terminalID: terminalID,
            host: HostReference(hostID: sourceRuntime.hostID,
                                generation: attemptGeneration))
        let revision = try await directory.snapshot().revision
        let allocation = HostAllocation(
            id: UUID(), recordID: recordID, terminalID: terminalID,
            build: sourceBuild, activationRevision: revision)
        try await directory.reserveCreate(allocation)
        let reference = HostedTerminalReference(
            host: HostReference(hostID: sourceRuntime.hostID, generation: attemptGeneration),
            terminalID: terminalID)
        try await directory.recordAllocationOutcome(id: allocation.id, outcome: .started(reference))
        let route = HostRecordRoute(recordID: recordID, current: reference, revision: 1)
        try await directory.commitRoute(route, operationID: allocation.id)
        try await directory.recordAllocationOutcome(id: allocation.id, outcome: .ended)
        return (record, route)
    }

    func noteConnect(_ key: HostBuildKey) {
        lock.withLock {
            if key == sourceBuild { sourceConnects += 1 }
            if key == targetBuild { targetConnects += 1 }
        }
    }
    var sourceConnectCount: Int { lock.withLock { sourceConnects } }
    var targetConnectCount: Int { lock.withLock { targetConnects } }

    func startRPC() throws {
        guard sourceServer == nil, targetServer == nil else { return }
        let source = HostRPCServer(
            host: sourceHost, paths: sourcePaths,
            buildIdentity: RuntimeBuildIdentity(
                version: "fixture", build: "1",
                hostBuild: HostBuildIdentity(key: sourceBuild, inputsSchema: 1)))
        let target = HostRPCServer(
            host: targetHost, paths: targetPaths,
            buildIdentity: RuntimeBuildIdentity(
                version: "fixture", build: "1",
                hostBuild: HostBuildIdentity(key: targetBuild, inputsSchema: 1)))
        try source.start()
        do { try target.start() }
        catch { source.stop(); throw error }
        sourceServer = source
        targetServer = target
    }

    func stopSourceRPC() {
        sourceServer?.stop()
        sourceServer = nil
    }

    func activateTarget() async throws {
        try await directory.activate(
            targetBuild,
            order: directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
            expectedRevision: try await directory.snapshot().revision,
            explicit: true)
    }

    func waitSourceAttemptEnded(recordID: SessionRecordID,
                                terminalID: TerminalSessionID) async -> Bool {
        await waitUntil {
            (try? await directory.attemptState(recordID: recordID,
                                               terminalID: terminalID))??.state == .ended
        }
    }

    func retireSource() async throws {        let reference = sourceReference
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            do {
                let before = try await directory.snapshot()
                try await directory.beginRetirement(reference, expectedRevision: before.revision)
                break
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let revision = try await directory.snapshot().revision
        let receipt = HostRetirementReceipt(host: reference, directoryRevision: revision)
        try await directory.recordRetirementReceipt(receipt)
        try await directory.finishRetirement(receipt)
    }

    func shutdown() async {
        await facade.disconnect()
        sourceServer?.stop(); targetServer?.stop()
        sourceServer = nil; targetServer = nil
        await sourceHost.shutdown()
        await targetHost.shutdown()
        directoryRoot.remove()
        try? FileManager.default.removeItem(at: runtimeRoot)
        try? FileManager.default.removeItem(at: base)
    }
}

private final class CoordinatorConnectBox: @unchecked Sendable {
    let sourceBuild: HostBuildKey
    let targetBuild: HostBuildKey
    let sourcePeer: FaultingPeer
    let targetPeer: FaultingPeer
    private let lock = NSLock()
    private weak var weakOwner: CoordinatorFixture?
    var owner: CoordinatorFixture? {
        get { lock.withLock { weakOwner } }
        set { lock.withLock { weakOwner = newValue } }
    }
    init(sourceBuild: HostBuildKey, targetBuild: HostBuildKey,
         sourcePeer: FaultingPeer, targetPeer: FaultingPeer) {
        self.sourceBuild = sourceBuild; self.targetBuild = targetBuild
        self.sourcePeer = sourcePeer; self.targetPeer = targetPeer
    }
    func connect(_ record: HostRuntimeRecord) async throws -> any HostLifecyclePeer {
        owner?.noteConnect(record.key)
        if record.key == sourceBuild { return sourcePeer }
        if record.key == targetBuild { return targetPeer }
        throw TerminalHostError.notRunning
    }
}

private func shellSpec(directory: String, title: String = "source") -> TerminalLaunchSpec {
    TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: directory,
                       title: title, harness: .shell)
}

private func makeSourceTerminal(_ fixture: CoordinatorFixture,
                                directory: String = "/tmp",
                                harness: HarnessKind = .shell,
                                metadata: SessionMetadata? = nil) async throws -> TerminalSession {
    let created = try await fixture.sourceHost.create(
        TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                           workingDirectory: directory, title: "source", harness: harness))
    if let metadata {
        try await fixture.sourceHost.updateMetadata(created.id, metadata: metadata)
    }
    guard let stored = try fixture.sourceStore.record(terminalID: created.id) else {
        throw CoordinatorFixtureError.missingValue("source record")
    }
    return stored.terminal
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostRecordUpgradeCoordinatorTests {
    @Test func preflightFailureLeavesSourceRunning() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let claude = try await makeSourceTerminal(fixture, harness: .claudeCode)
            let openCode = try await makeSourceTerminal(fixture)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base, resolveOpenCodeVersion: { _ in nil })
            #expect(await throwsCoordinatorIssue(.unsupported) {
                _ = try await coordinator.prepare(
                    recordID: try #require(claude.recordID), restoration: nil)
            })
            #expect(await fixture.sourceLocal.sessions().first?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)

            let recordID = try #require(openCode.recordID)
            let missing = OpenCodeConfigurationReference(name: "missing",
                                                         path: "/tmp/mh-missing-config.json")
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await coordinator.prepare(
                    recordID: recordID,
                    restoration: .freshHarness(.opencode, directory: "/tmp",
                                               configuration: missing))
            })
            #expect(await fixture.sourceLocal.sessions().allSatisfy(\.process.isLive))
            #expect(await fixture.targetHost.sessions().isEmpty)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sourceEndPrecedesTargetSpawn() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let order = LockedFlag()
            await fixture.targetPeer.observeBeforeImport {
                order.set(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            }
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            let status = try await coordinator.execute(plan)
            #expect(status.phase == .committed)
            #expect(order.current)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func liveClaudeUpgradeKeepsTheReviewedIdentityAfterSourceEnd() async throws {
        let fixture = try await CoordinatorFixture.make(syntheticClaude: true)
        do {
            try fixture.startRPC()
            var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
            spec.startup = HarnessStartup(harness: .claudeCode)
            let source = try await fixture.sourceHost.create(spec)
            let recordID = try #require(source.recordID)
            #expect(await waitUntil {
                (try? fixture.sourceStore.record(id: recordID))?.terminal.claudeCodeSession?.state == .running
            })
            let snapshot = try #require(try fixture.sourceStore.record(id: recordID)?.terminal.claudeCodeSession)
            #expect(snapshot.state == .running)
            try await fixture.activateTarget()
            let coordinator = HostRecordUpgradeCoordinator(directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base, harnessLookup: { _, _ in URL(fileURLWithPath: "/bin/echo") })
            let plan = try await coordinator.prepare(recordID: recordID,
                restoration: .claudeCode(snapshot, directory: "/tmp"))
            let published = try await coordinator.execute(plan)
            #expect(published.phase == .committed)
            #expect(try fixture.sourceStore.record(id: recordID)?.terminal.claudeCodeSession?.state == .ended)
            let restored = try #require(try fixture.targetStore.record(id: recordID)).terminal
            #expect(restored.process == .running)
            #expect(restored.claudeCodeSession?.sessionID == snapshot.sessionID)
            #expect(restored.claudeCodeSession?.title == "Live source title")
            #expect(restored.id != source.id)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func twoWindowsShareOneUpgrade() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let first = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let second = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await first.prepare(recordID: recordID,
                                               restoration: .shell(directory: "/tmp"))
            async let left = first.execute(plan)
            async let right = second.execute(plan)
            let statuses = try await [left, right]
            #expect(statuses.allSatisfy { $0.phase == .committed })
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func independentFacadesAndDirectoriesJoinOneUpgrade() async throws {
        let fixture = try await CoordinatorFixture.make()
        let secondDirectory = try fixture.directoryRoot.store()
        let secondFacade = fixture.makeFacade(directory: secondDirectory)
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let first = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let second = HostRecordUpgradeCoordinator(
                directory: secondDirectory, peers: secondFacade,
                catalogueBase: fixture.base)
            let plan = try await first.prepare(recordID: recordID,
                                               restoration: .shell(directory: "/tmp"))
            let gate = AsyncGate()
            let entered = AsyncSignal()
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                await entered.fire()
                await gate.wait()
            }
            async let left = first.execute(plan)
            guard await entered.wait() else { throw CoordinatorFixtureError.timedOut }
            async let right = second.execute(plan)
            guard await waitUntil({ await fixture.sourcePeer.endCallCount() >= 2 }) else {
                throw CoordinatorFixtureError.timedOut
            }
            await gate.open()
            let statuses = try await [left, right]
            #expect(statuses.allSatisfy { $0.phase == .committed })
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            #expect(try await secondDirectory.upgrade(plan.id)?.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            let status = try #require(statuses.first)
            let target = try #require(status.target)
            #expect(try await fixture.directory.route(recordID)?.current == target)
            #expect(try await secondDirectory.route(recordID)?.current == target)
        } catch {
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting(nil)
            await secondFacade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting(nil)
        await secondFacade.disconnect()
        await fixture.shutdown()
    }

    @Test func independentObserverAfterUncleanIntentJoinsThePendingEnd() async throws {
        let fixture = try await CoordinatorFixture.make()
        let secondDirectory = try fixture.directoryRoot.store()
        let secondFacade = fixture.makeFacade(directory: secondDirectory)
        let gate = AsyncGate()
        let entered = AsyncSignal()
        var left: Task<HostUpgradeStatus, any Error>?
        var right: Task<HostUpgradeStatus, any Error>?
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let first = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let second = HostRecordUpgradeCoordinator(
                directory: secondDirectory, peers: secondFacade,
                catalogueBase: fixture.base)
            let plan = try await first.prepare(recordID: recordID,
                                               restoration: .shell(directory: "/tmp"))
            // The barrier runs after the owner has persisted the exact attempt
            // intent and before the PTY submission. The second independent
            // observer therefore arrives with the canonical `.unconfirmed`
            // cleanup and a pending source end already durable.
            await fixture.sourceLocal.setCleanupAdmissionBarrierForTesting {
                await entered.fire()
                await gate.wait()
            }
            left = Task { try await first.execute(plan) }
            guard await entered.wait() else { throw CoordinatorFixtureError.timedOut }
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: source.id,
                host: plan.route.current.host) == .unconfirmed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .pending)

            right = Task { try await second.execute(plan) }
            let observed = await waitUntil {
                if await fixture.sourcePeer.endCallCount() >= 2 { return true }
                return (try? await fixture.directory.upgrade(plan.id))??.phase == .failed
            }
            #expect(observed)
            // The active phase owns its pending effect. A second observer must
            // join it rather than rerun admission and fail the shared operation.
            #expect(try await fixture.directory.upgrade(plan.id)?.phase != .failed)
            #expect(try await secondDirectory.upgrade(plan.id)?.phase != .failed)

            await gate.open()
            let leftStatus = try await left?.value
            let rightStatus = try await right?.value
            let statuses = [try #require(leftStatus), try #require(rightStatus)]
            #expect(statuses.allSatisfy { $0.phase == .committed })
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            #expect(try await secondDirectory.upgrade(plan.id)?.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            let target = try #require(statuses.first?.target)
            #expect(try await fixture.directory.route(recordID)?.current == target)
            #expect(try await secondDirectory.route(recordID)?.current == target)
        } catch {
            await gate.open()
            if let left { _ = await left.result }
            if let right { _ = await right.result }
            await fixture.sourceLocal.setCleanupAdmissionBarrierForTesting(nil)
            await secondFacade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await gate.open()
        await fixture.sourceLocal.setCleanupAdmissionBarrierForTesting(nil)
        await secondFacade.disconnect()
        await fixture.shutdown()
    }

    @Test func delayedPreparedExecutorJoinsCommittedUpgrade() async throws {
        let fixture = try await CoordinatorFixture.make()
        let observerDirectory = try fixture.directoryRoot.store()
        let observerConnection = fixture.makeIndependentConnection(directory: observerDirectory)
        let gate = AsyncGate()
        let entered = AsyncSignal()
        var observerTask: Task<HostUpgradeStatus, any Error>?
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let winner = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let observer = HostRecordUpgradeCoordinator(
                directory: observerDirectory, peers: observerConnection.facade,
                catalogueBase: fixture.base)
            let plan = try await winner.prepare(recordID: recordID,
                                                restoration: .shell(directory: "/tmp"))
            _ = try await observerConnection.facade.peer(for: fixture.targetBuild)

            // The observer has chosen the prepared transition and finished the
            // source review. Let the winner commit before the observer writes.
            await observerConnection.targetPeer.pauseNextRuntimeInfo(entered: entered, gate: gate)
            let pending = Task { try await observer.execute(plan) }
            observerTask = pending
            guard await entered.wait() else { throw CoordinatorFixtureError.timedOut }
            try #require(try await fixture.directory.upgrade(plan.id)?.phase == .prepared)
            let committed = try await winner.execute(plan)
            try #require(committed.phase == .committed)
            try #require(try await observerDirectory.upgrade(plan.id) == committed)

            await gate.open()
            let observed = try await pending.value
            #expect(observed == committed)
            let target = try #require(committed.target)
            #expect(try await observerDirectory.route(recordID)?.current == target)
            #expect(await observerConnection.sourcePeer.endCallCount() == 0)
            #expect(await observerConnection.targetPeer.importCallCount() == 0)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await gate.open()
            if let observerTask { _ = await observerTask.result }
            await observerConnection.facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await observerConnection.facade.disconnect()
        await fixture.shutdown()
    }

    @Test func lostImportReplyDoesNotSpawnAgain() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            await fixture.targetPeer.failNextImport(afterForwarding: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            let first = try await coordinator.execute(plan)
            #expect(first.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.targetPeer.importCallCount() == 1)
            let repeated = try await coordinator.execute(plan)
            #expect(repeated.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.targetPeer.importCallCount() == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sourceContextChangeRequiresReview() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(
                fixture, metadata: SessionMetadata(customName: "Original", pinned: true))
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            try await fixture.sourceHost.mutateMetadata(source.id, mutation: .rename("Changed"))
            #expect(await throwsCoordinatorIssue(.staleReview) {
                _ = try await coordinator.execute(plan)
            })
            #expect(await fixture.sourceLocal.sessions().first?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)
            let status = try #require(await fixture.directory.upgrade(plan.id))
            #expect(status.phase == .failed)
            #expect(status.issue == .staleReview)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sameRecordNewTerminalPreservesMetadata() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let metadata = SessionMetadata(
                group: .directory(path: "/tmp"), customName: "Kept", pinned: true)
            let source = try await makeSourceTerminal(fixture, metadata: metadata)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            let status = try await coordinator.execute(plan)
            #expect(status.phase == .committed)
            let target = try #require(status.target)
            #expect(target.terminalID != source.id)
            guard let targetRecord = try fixture.targetStore.record(id: recordID) else {
                throw CoordinatorFixtureError.missingValue("target record")
            }
            #expect(targetRecord.terminal.id == target.terminalID)
            #expect(targetRecord.terminal.metadata?.customName == "Kept")
            #expect(targetRecord.terminal.metadata?.group == .directory(path: "/tmp"))
            #expect(targetRecord.terminal.metadata?.pinned == true)
            #expect(targetRecord.terminal.activity == nil)
            #expect(targetRecord.terminal.openCodeAttention == nil)
            #expect(targetRecord.terminal.openCodeResume == nil)
            #expect(targetRecord.terminal.harnessSessionID == nil)
            let historical = try #require(try fixture.sourceStore.record(id: recordID))
            #expect(historical.terminal.id == source.id)
            #expect(historical.terminal.process.isLive == false)
            let visible = await fixture.facade.sessions()
            #expect(visible.filter { $0.recordID == recordID }.map(\.id) == [target.terminalID])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retiredHistoryRecoveryDoesNotConnectOrRestartSource() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let metadata = SessionMetadata(customName: "Retired", pinned: true)
            let source = try await makeSourceTerminal(fixture, metadata: metadata)
            let recordID = try #require(source.recordID)
            try await fixture.sourceHost.terminate(source.id)
            guard await fixture.waitSourceAttemptEnded(recordID: recordID,
                                                       terminalID: source.id),
                  (try? fixture.sourceStore.record(terminalID: source.id))??.terminal.process.isLive == false else {
                throw CoordinatorFixtureError.timedOut
            }
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            try await fixture.retireSource()
            let beforeConnect = fixture.sourceConnectCount
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let operationID = UUID()
            let review = try await coordinator.prepareRecovery(
                recordID: recordID, restoration: .shell(directory: "/tmp"),
                operationID: operationID)
            #expect(review.observedOwner == fixture.sourceReference)
            #expect(review.reason != .interrupted)
            #expect(try await fixture.directory.sourceEnd(operationID: operationID) == nil)
            let status = try await coordinator.recover(review)
            #expect(status.phase == .committed)
            #expect(try await fixture.directory.sourceEnd(operationID: operationID) == nil)
            let target = try #require(status.target)
            #expect(target.terminalID != source.id)
            #expect(target.host.hostID == fixture.targetRuntime.hostID)
            #expect(fixture.sourceConnectCount == beforeConnect)
            #expect(try await fixture.directory.snapshot().runtimes
                .first(where: { $0.key == fixture.sourceBuild })?.phase == .retired)
            guard let targetRecord = try fixture.targetStore.record(id: recordID) else {
                throw CoordinatorFixtureError.missingValue("target record")
            }
            #expect(targetRecord.terminal.metadata?.customName == "Retired")
            #expect(targetRecord.terminal.activity == nil)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func endedHistoryNeedsExactConfirmedCleanup() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let seeded = try await fixture.seedEndedSource()
            try await fixture.activateTarget()
            try await fixture.retireSource()
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let operationID = UUID()
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await coordinator.prepareRecovery(
                    recordID: seeded.record.id, restoration: .shell(directory: "/tmp"),
                    operationID: operationID)
            })
            #expect(await fixture.targetHost.sessions().isEmpty)

            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: seeded.record, hostID: seeded.route.current.host.hostID,
                           state: "unconfirmed"))
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await coordinator.prepareRecovery(
                    recordID: seeded.record.id, restoration: .shell(directory: "/tmp"),
                    operationID: operationID)
            })
            #expect(await fixture.targetHost.sessions().isEmpty)

            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: seeded.record, hostID: seeded.route.current.host.hostID,
                           state: "confirmed"))
            let review = try await coordinator.prepareRecovery(
                recordID: seeded.record.id, restoration: .shell(directory: "/tmp"),
                operationID: operationID)
            #expect(review.reason == .naturalExit)

            // The target Host independently requires the same exact confirmed
            // cleanup. A client cannot skip the coordinator's check.
            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                "DELETE FROM transfer_attempt_cleanups WHERE terminal_id = '\(seeded.record.terminal.id.rawValue.uuidString)'")
            let forged = HostRecoveryReview(
                id: UUID(), route: seeded.route, context: review.context,
                observedOwner: seeded.route.current.host, reason: .naturalExit)
            try await fixture.directory.reserveRecovery(forged)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await fixture.targetHost.importForUpgrade(
                    .reviewedRecovery(forged), operationID: forged.id)
            })
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try await fixture.directory.route(seeded.record.id) == seeded.route)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func facadeRecoverRestoresRetiredHistoryWithoutFormerHost() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(
                fixture, metadata: SessionMetadata(customName: "Facade", pinned: true))
            let recordID = try #require(source.recordID)
            try await fixture.sourceHost.terminate(source.id)
            guard await fixture.waitSourceAttemptEnded(recordID: recordID,
                                                       terminalID: source.id),
                  (try? fixture.sourceStore.record(terminalID: source.id))??.terminal.process.isLive == false else {
                throw CoordinatorFixtureError.timedOut
            }
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            try await fixture.retireSource()
            let visible = await fixture.facade.sessions()
            #expect(visible.contains { $0.id == source.id && $0.recordID == recordID })
            let beforeConnect = fixture.sourceConnectCount
            let restored = try await fixture.facade.recover(
                source.id, configuration: nil, operationID: UUID(),
                target: nil, newConversation: false)
            #expect(restored.recordID == recordID)
            #expect(restored.id != source.id)
            #expect(restored.metadata?.customName == "Facade")
            #expect(restored.process.isLive)
            #expect(fixture.sourceConnectCount == beforeConnect)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func facadeNewConversationTakesPrecedenceOverExplicitTarget() async throws {
        let fixture = try await CoordinatorFixture.make(syntheticOpenCode: true)
        do {
            try fixture.startRPC()
            let old = OpenCodeResumeContext(
                sessionID: HarnessSessionID("ses-old"),
                launch: OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp"))
            let seeded = try await fixture.seedEndedSource(openCodeResume: old)
            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: seeded.record, hostID: seeded.route.current.host.hostID,
                           state: "confirmed"))
            try await fixture.activateTarget()
            try await fixture.retireSource()
            let target = OpenCodeResumeContext(
                sessionID: HarnessSessionID(""),
                launch: OpenCodeLaunchContext(workingDirectory: "/private/tmp",
                                              home: "/private/tmp"),
                evidence: .explicitSelection)
            #expect(target.isValid == false)
            let restored = try await fixture.facade.recover(
                seeded.record.terminal.id, configuration: nil, operationID: UUID(),
                target: target, newConversation: true)
            #expect(restored.recordID == seeded.record.id)
            #expect(restored.id != seeded.record.terminal.id)
            #expect(restored.workingDirectory == "/private/tmp")
            #expect(restored.openCodeResume == nil)
            #expect(restored.harnessSessionID == nil)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func facadeFreshRetryUsesTheSameConfigurationPrecedence() async throws {
        let fixture = try await CoordinatorFixture.make(syntheticOpenCode: true)
        do {
            try fixture.startRPC()
            let seeded = try await fixture.seedEndedSource()
            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: seeded.record, hostID: seeded.route.current.host.hostID,
                           state: "confirmed"))
            try await fixture.activateTarget()
            try await fixture.retireSource()
            let configurationA = OpenCodeConfigurationReference(
                name: "A", path: fixture.base.appendingPathComponent("config-a.json").path)
            let configurationB = OpenCodeConfigurationReference(
                name: "B", path: fixture.base.appendingPathComponent("config-b.json").path)
            let configurationC = OpenCodeConfigurationReference(
                name: "C", path: fixture.base.appendingPathComponent("config-c.json").path)
            for configuration in [configurationA, configurationB, configurationC] {
                try Data("{}".utf8).write(to: URL(fileURLWithPath: configuration.path))
            }
            let target = OpenCodeResumeContext(
                sessionID: HarnessSessionID(""),
                launch: OpenCodeLaunchContext(workingDirectory: "/private/tmp",
                                              home: "/private/tmp"),
                configuration: configurationA,
                evidence: .explicitSelection)
            let operationID = UUID()
            let oldID = seeded.record.terminal.id
            let restored = try await fixture.facade.recover(
                oldID, configuration: configurationB, operationID: operationID,
                target: target, newConversation: true)
            #expect(restored.recordID == seeded.record.id)
            #expect(restored.id != oldID)
            #expect(restored.workingDirectory == "/private/tmp")
            let storedReview = try #require(try await fixture.directory
                .recoveryReview(operationID))
            #expect(storedReview.context.restoration
                == .freshHarness(.opencode, directory: "/private/tmp",
                                 configuration: configurationB))

            // The same public request must validate the SAME effective
            // configuration normalization used initially: explicit override B
            // wins over the form target's saved A, so the stored context B is
            // reused instead of being compared against A.
            let repeated = try await fixture.facade.recover(
                oldID, configuration: configurationB, operationID: operationID,
                target: target, newConversation: true)
            #expect(repeated.id == restored.id)
            #expect(await fixture.targetHost.sessions().count == 1)

            #expect(await throwsCoordinatorIssue(.staleReview) {
                _ = try await fixture.facade.recover(
                    oldID, configuration: configurationC, operationID: operationID,
                    target: target, newConversation: true)
            })
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(try await fixture.directory.route(seeded.record.id)?.current.terminalID
                == restored.id)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test(RecoveryShellIsolation()) func retainedRecoveryAcceptsReviewedParentRootAndConfigurationRepair() async throws {
        let history = try RecoveryHistoryFixture("""
        INSERT INTO session VALUES('ses-child','ses-root','project','$DIRECTORY');
        INSERT INTO session VALUES('ses-root',NULL,'project','$DIRECTORY');
        """)
        defer { history.remove() }
        try installSyntheticOpenCodeProvider(history)
        let fixture = try await CoordinatorFixture.make(
            environment: fixtureLaunchEnvironment(home: history.directory))
        do {
            try fixture.startRPC()
            let saved = history.target("ses-child")
            let seeded = try await fixture.seedEndedSource(
                harness: .opencode, workingDirectory: history.directory.path,
                openCodeResume: saved,
                metadata: SessionMetadata(customName: "Repaired", pinned: true))
            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: seeded.record, hostID: seeded.route.current.host.hostID,
                           state: "confirmed"))
            try await fixture.activateTarget()
            try await fixture.retireSource()
            let configuration = OpenCodeConfigurationReference(
                name: "Selected", path: history.directory.appendingPathComponent("selected.json").path)
            try Data("{}".utf8).write(to: URL(fileURLWithPath: configuration.path))
            let repairedData = history.directory.appendingPathComponent("repaired-data")
            try FileManager.default.copyItem(
                at: history.directory.appendingPathComponent("selected-data"),
                to: repairedData)
            var destination = history.target("ses-root")
            destination.launch.dataHome = repairedData.path
            destination.configuration = configuration
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base,
                nativeRecoveryValidation: fixtureRecoveryValidation(home: history.directory))
            let operationID = UUID()
            let review = try await coordinator.prepareRecovery(
                recordID: seeded.record.id, restoration: .openCode(destination),
                operationID: operationID)
            #expect(review.context.restoration == .openCode(destination))
            #expect(review.context.metadata.customName == "Repaired")
            let status = try await coordinator.recover(review)
            #expect(status.phase == .committed)
            let target = try #require(status.target)
            guard let restored = try fixture.targetStore.record(id: seeded.record.id) else {
                throw CoordinatorFixtureError.missingValue("target record")
            }
            #expect(restored.terminal.id == target.terminalID)
            #expect(restored.terminal.openCodeResume?.sessionID
                == HarnessSessionID("ses-root"))
            #expect(restored.terminal.openCodeResume?.launch.dataHome == repairedData.path)
            #expect(restored.terminal.openCodeConfiguration == configuration)
            #expect(restored.terminal.workingDirectory == history.directory.path)
            #expect(restored.terminal.metadata?.customName == "Repaired")
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func facadeRepeatedOldIDReplaysTheBoundOperation() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let seeded = try await fixture.seedEndedSource()
            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: seeded.record, hostID: seeded.route.current.host.hostID,
                           state: "confirmed"))
            try await fixture.activateTarget()
            try await fixture.retireSource()
            let operationID = UUID()
            let oldID = seeded.record.terminal.id
            let restored = try await fixture.facade.recover(
                oldID, configuration: nil, operationID: operationID,
                target: nil, newConversation: false)
            #expect(restored.recordID == seeded.record.id)
            #expect(restored.id != oldID)
            let repeated = try await fixture.facade.recover(
                oldID, configuration: nil, operationID: operationID,
                target: nil, newConversation: false)
            #expect(repeated.id == restored.id)
            #expect(await fixture.targetHost.sessions().count == 1)

            #expect(await throwsCoordinatorIssue(.wrongOwner) {
                _ = try await fixture.facade.recover(
                    TerminalSessionID(), configuration: nil, operationID: operationID,
                    target: nil, newConversation: false)
            })
            do {
                _ = try await fixture.facade.recover(
                    oldID, configuration: nil, operationID: operationID,
                    target: nil, newConversation: true)
                Issue.record("a changed request reused the bound operation")
            } catch {
                #expect([.staleReview, .wrongOwner].contains(coordinatorIssue(error)))
            }
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func recordBackedFreshRecoveryWaitsForExplicitNewWorkAcceptance() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let stored = try await fixture.seedEndedSource()
            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: stored.record, hostID: stored.route.current.host.hostID,
                           state: "confirmed"))
            let blocked = try await fixture.seedEndedSource()
            try executeCatalogueSQL(
                fixture, build: fixture.sourceBuild,
                cleanupSQL(record: blocked.record, hostID: blocked.route.current.host.hostID,
                           state: "confirmed"))
            try await fixture.activateTarget()
            try await fixture.retireSource()

            // A durable prior review remains queryable while new work is blocked.
            let storedOperation = UUID()
            let first = try await fixture.facade.recover(
                stored.record.terminal.id, configuration: nil,
                operationID: storedOperation, target: nil, newConversation: true)
            #expect(first.recordID == stored.record.id)
            #expect(await fixture.targetHost.sessions().count == 1)

            let reason = "Choose the retained Host before starting new work"
            await fixture.facade.blockNewWorkForHostCandidate(reason)
            #expect(await fixture.facade.newWorkProblem() == reason)

            let blockedOperation = UUID()
            do {
                _ = try await fixture.facade.recover(
                    blocked.record.terminal.id, configuration: nil,
                    operationID: blockedOperation, target: nil, newConversation: true)
                Issue.record("a blocked record-backed recovery prepared a new review")
            } catch {
                if case TerminalHostError.launchFailed(let value) = error {
                    #expect(value == reason)
                } else {
                    Issue.record("unexpected blocked recovery error: \(error)")
                }
            }
            #expect(try await fixture.directory.recoveryReview(blockedOperation) == nil)
            #expect(await fixture.targetHost.sessions().count == 1)

            let repeated = try await fixture.facade.recover(
                stored.record.terminal.id, configuration: nil,
                operationID: storedOperation, target: nil, newConversation: true)
            #expect(repeated.id == first.id)
            #expect(await fixture.targetHost.sessions().count == 1)

            await fixture.facade.acceptSelectedRuntimeForNewWork()
            #expect(await fixture.facade.newWorkProblem() == nil)
            let allowedOperation = UUID()
            let allowed = try await fixture.facade.recover(
                blocked.record.terminal.id, configuration: nil,
                operationID: allowedOperation, target: nil, newConversation: true)
            #expect(allowed.recordID == blocked.record.id)
            #expect(try await fixture.directory.recoveryReview(allowedOperation) != nil)
            #expect(await fixture.targetHost.sessions().count == 2)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func disconnectionDoesNotAuthorizeRecovery() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let visible = await fixture.facade.sessions()
            #expect(visible.contains { $0.id == source.id && $0.recordID == recordID })
            await fixture.facade.disconnect()
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let operationID = UUID()
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await coordinator.prepareRecovery(
                    recordID: recordID, restoration: .shell(directory: "/tmp"),
                    operationID: operationID)
            })
            #expect(await fixture.targetHost.sessions().isEmpty)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func cancelBeforeEndReleasesAndAfterEndRetains() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            try await fixture.directory.reserveUpgrade(plan)
            let cancelled = try await coordinator.cancel(plan.id)
            #expect(cancelled.phase == .cancelled)
            #expect(await fixture.sourceLocal.sessions().first?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)

            let second = try await coordinator.prepare(recordID: recordID,
                                                       restoration: .shell(directory: "/tmp"))
            try await fixture.directory.reserveUpgrade(second)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: second.id, phase: .endingSource,
                                  source: second.route.current, target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(second)
            let receipt = try await fixture.sourceHost.endForUpgrade(second)
            try await fixture.directory.recordSourceEnd(receipt)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: second.id, phase: .sourceEnded,
                                  source: second.route.current, target: nil, issue: nil),
                expected: .endingSource)
            let retained = try await coordinator.cancel(second.id)
            #expect(retained.phase == .sourceEnded)
            #expect(try await fixture.directory.sourceEnd(operationID: second.id) == receipt)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(await fixture.targetHost.sessions().isEmpty)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func targetDefaultSwitchDoesNotRetargetReservedUpgrade() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            try await fixture.directory.reserveUpgrade(plan)

            let thirdBuild = try fixture.directoryRoot.key()
            let thirdRuntime = fixture.directoryRoot.runtime(key: thirdBuild)
            try await fixture.directory.register(thirdRuntime)
            try await fixture.directory.activate(
                thirdBuild,
                order: fixture.directoryRoot.order(major: 2, minor: 0, patch: 0, build: 3),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            #expect(try await fixture.directory.snapshot().runtimes
                .first(where: { $0.key == fixture.targetBuild })?.phase == .draining)

            let status = try await coordinator.execute(plan)
            #expect(status.phase == .committed)
            #expect(status.target?.host.hostID == fixture.targetRuntime.hostID)
            #expect(try await fixture.directory.route(recordID)?.current.host.hostID
                == fixture.targetRuntime.hostID)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func uncertainSourceEndNeverSpawnsAndRetryReusesTheOperation() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            await fixture.sourcePeer.failNextEnd(before: .sourceEndUnconfirmed)
            #expect(await throwsCoordinatorIssue(.sourceEndUnconfirmed) {
                _ = try await coordinator.execute(plan)
            })
            // The transport failed before forwarding, but admission is already
            // durable and the call may still arrive. The operation must retain
            // uncertainty instead of becoming a failed/reopenable successor.
            let pending = try #require(await fixture.directory.upgrade(plan.id))
            #expect(pending.phase == .endingSource)
            #expect(pending.issue == nil)
            #expect(retryValidationRow(fixture, operationID: plan.id) == nil)
            #expect(sourceEndAdmissionRow(fixture, operationID: plan.id) != nil)
            #expect(await fixture.sourceLocal.sessions().first?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(await fixture.targetPeer.importCallCount() == 0)
            let retried = try await coordinator.execute(plan)
            #expect(retried.phase == .committed)
            #expect(await fixture.sourcePeer.endCallCount() == 2)
            #expect(await fixture.targetPeer.importCallCount() == 1)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(sourceEndAdmissionRow(fixture, operationID: plan.id) != nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retryAfterTargetPreflightFailureRevalidatesDestinationBeforeEndingSource() async throws {
        let fixture = try await CoordinatorFixture.make()
        let secondDirectory = try fixture.directoryRoot.store()
        let secondFacade = fixture.makeFacade(directory: secondDirectory)
        let destination = fixture.base.appendingPathComponent("destination")
        do {
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture, directory: destination.path)
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            let first = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let second = HostRecordUpgradeCoordinator(
                directory: secondDirectory, peers: secondFacade,
                catalogueBase: fixture.base)
            let plan = try await first.prepare(
                recordID: recordID, restoration: .shell(directory: destination.path))

            // The controlled destination becomes unavailable after the review.
            try FileManager.default.removeItem(at: destination)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await first.execute(plan)
            })
            #expect(await fixture.sourceLocal.sessions().allSatisfy(\.process.isLive))
            #expect(await fixture.sourcePeer.endCallCount() == 0)
            #expect(await fixture.targetPeer.importCallCount() == 0)
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .failed)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: source.id,
                host: plan.route.current.host) == nil)

            // The same operation reopened by an independent coordinator/directory
            // must validate the still-invalid destination before ending anything.
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await second.execute(plan)
            })
            #expect(await fixture.sourceLocal.sessions().allSatisfy(\.process.isLive))
            #expect(await fixture.sourcePeer.endCallCount() == 0)
            #expect(await fixture.targetPeer.importCallCount() == 0)
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try await secondDirectory.upgrade(plan.id)?.phase == .failed)
            #expect(try await secondDirectory.upgradePlan(plan.id) == plan)
            #expect(try await fixture.directory.upgrade(plan.id)?.id == plan.id)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: source.id,
                host: plan.route.current.host) == nil)
            #expect(try fixture.targetStore.record(id: recordID) == nil)

            // Correcting the destination lets the same explicit retry progress.
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let committed = try await second.execute(plan)
            #expect(committed.phase == .committed)
            #expect(await fixture.sourcePeer.endCallCount() == 1)
            #expect(await fixture.targetPeer.importCallCount() == 1)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
        } catch {
            await secondFacade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await secondFacade.disconnect()
        await fixture.shutdown()
    }

    @Test func staleValidatorCannotConsumeReopenedRetryInstance() async throws {
        let fixture = try await CoordinatorFixture.make()
        let secondDirectory = try fixture.directoryRoot.store()
        let connection = fixture.makeIndependentConnection(directory: secondDirectory)
        let destination = fixture.base.appendingPathComponent("aba-destination")
        let firstGate = AsyncGate()
        let firstEntered = AsyncSignal()
        let secondGate = AsyncGate()
        let secondEntered = AsyncSignal()
        var firstTask: Task<HostUpgradeStatus, any Error>?
        var secondTask: Task<HostUpgradeStatus, any Error>?
        do {
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture, directory: destination.path)
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            _ = try await connection.facade.peer(for: fixture.sourceBuild)
            _ = try await connection.facade.peer(for: fixture.targetBuild)
            let first = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let second = HostRecordUpgradeCoordinator(
                directory: secondDirectory, peers: connection.facade,
                catalogueBase: fixture.base)
            let plan = try await first.prepare(
                recordID: recordID, restoration: .shell(directory: destination.path))

            // Establish the ordinary receipt-less failed state.
            try FileManager.default.removeItem(at: destination)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await first.execute(plan)
            })
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .failed)
            #expect(retryValidationRow(fixture, operationID: plan.id) == nil)
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])

            // Validator A opens retry instance 1 and pauses inside the target
            // handshake. Its remaining checks are valid; it has not confirmed.
            await fixture.targetPeer.pauseNextRuntimeInfo(
                entered: firstEntered, gate: firstGate)
            firstTask = Task { try await first.execute(plan) }
            guard await firstEntered.wait() else { throw CoordinatorFixtureError.timedOut }
            let firstValidation = retryValidationRow(fixture, operationID: plan.id)
            #expect(firstValidation?.state == "pending")
            let firstStatus = try #require(try await fixture.directory.upgrade(plan.id))
            #expect(firstStatus.phase == .endingSource)
            #expect(firstStatus.issue != nil)

            // Independent validator B fails that same instance, then explicitly
            // reopens retry instance 2. The issue text and phase are identical.
            await connection.targetPeer.failNextRuntimeInfo()
            #expect(await throwsCoordinatorIssue(.unsupported) {
                _ = try await second.execute(plan)
            })
            let failed = try #require(try await secondDirectory.upgrade(plan.id))
            #expect(failed.phase == .failed)
            let repeatedIssue = try #require(failed.issue)
            await connection.targetPeer.pauseNextRuntimeInfo(
                entered: secondEntered, gate: secondGate)
            secondTask = Task { try await second.execute(plan) }
            guard await secondEntered.wait() else { throw CoordinatorFixtureError.timedOut }
            let secondValidation = retryValidationRow(fixture, operationID: plan.id)
            #expect(secondValidation?.state == "pending")
            if let firstValidation, let secondValidation {
                #expect(secondValidation.token != firstValidation.token)
            }
            let reopened = try #require(try await secondDirectory.upgrade(plan.id))
            #expect(reopened.phase == .endingSource)
            #expect(reopened.issue == repeatedIssue)

            // A's stale successful preflight must not consume instance 2 or run
            // any source end/target import.
            await firstGate.open()
            #expect(await throwsCoordinatorIssue(.staleReview) {
                _ = try await firstTask?.value
            })
            #expect(await fixture.sourcePeer.endCallCount() == 0)
            #expect(await fixture.targetPeer.importCallCount() == 0)
            #expect(await fixture.sourceLocal.sessions().allSatisfy(\.process.isLive))
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id) == nil)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: source.id,
                host: plan.route.current.host) == nil)
            #expect(await fixture.targetHost.sessions().isEmpty)
            let stillReopened = try #require(try await fixture.directory.upgrade(plan.id))
            #expect(stillReopened.phase == .endingSource)
            #expect(stillReopened.issue == repeatedIssue)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.token
                == secondValidation?.token)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.state == "pending")

            // Instance 2 requires and consumes its own valid preflight.
            await secondGate.open()
            let committed = try await secondTask?.value
            #expect(committed?.phase == .committed)
            #expect(await connection.sourcePeer.endCallCount() == 1)
            #expect(await connection.targetPeer.importCallCount() == 1)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(retryValidationRow(fixture, operationID: plan.id)?.token
                == secondValidation?.token)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.state == "consumed")
            let restartedDirectory = try fixture.directoryRoot.store()
            #expect(try await restartedDirectory.upgrade(plan.id)?.phase == .committed)
            #expect(try await restartedDirectory.retryValidation(plan.id)?.token.uuidString
                == secondValidation?.token)
            #expect(try await restartedDirectory.retryValidation(plan.id)?.state == .consumed)
        } catch {
            await firstGate.open()
            await secondGate.open()
            if let firstTask { _ = await firstTask.result }
            if let secondTask { _ = await secondTask.result }
            await connection.facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await firstGate.open()
        await secondGate.open()
        await connection.facade.disconnect()
        await fixture.shutdown()
    }

    @Test func losingValidatorCannotFailWinnerAfterRetryConsumption() async throws {
        let fixture = try await CoordinatorFixture.make()
        let secondDirectory = try fixture.directoryRoot.store()
        let connection = fixture.makeIndependentConnection(directory: secondDirectory)
        let destination = fixture.base.appendingPathComponent("winner-destination")
        let loserGate = AsyncGate()
        let loserEntered = AsyncSignal()
        let winnerGate = AsyncGate()
        let winnerEntered = AsyncSignal()
        var winnerTask: Task<HostUpgradeStatus, any Error>?
        var loserTask: Task<HostUpgradeStatus, any Error>?
        do {
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture, directory: destination.path)
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            _ = try await connection.facade.peer(for: fixture.sourceBuild)
            _ = try await connection.facade.peer(for: fixture.targetBuild)
            let winner = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let loser = HostRecordUpgradeCoordinator(
                directory: secondDirectory, peers: connection.facade,
                catalogueBase: fixture.base)
            let plan = try await winner.prepare(
                recordID: recordID, restoration: .shell(directory: destination.path))

            try FileManager.default.removeItem(at: destination)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await winner.execute(plan)
            })
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .failed)
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])

            // The loser owns the explicit retry preflight for instance 1 and
            // pauses; it will fail after the winner has consumed that instance.
            await connection.targetPeer.pauseNextRuntimeInfo(
                entered: loserEntered, gate: loserGate, unavailable: true)
            loserTask = Task { try await loser.execute(plan) }
            guard await loserEntered.wait() else { throw CoordinatorFixtureError.timedOut }
            let validation = retryValidationRow(fixture, operationID: plan.id)
            #expect(validation?.state == "pending")
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .endingSource)

            // The winner validates the same instance, consumes it, and blocks
            // after the canonical source-end intent, before PTY destruction.
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting {
                await winnerEntered.fire()
                await winnerGate.wait()
            }
            winnerTask = Task { try await winner.execute(plan) }
            guard await winnerEntered.wait() else { throw CoordinatorFixtureError.timedOut }
            #expect(retryValidationRow(fixture, operationID: plan.id)?.token
                == validation?.token)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.state == "consumed")
            let pending = try #require(try await fixture.directory.upgrade(plan.id))
            #expect(pending.phase == .endingSource)
            #expect(pending.issue == nil)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .pending)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) == nil)
            #expect(await fixture.sourceLocal.sessions().allSatisfy(\.process.isLive))

            // The loser's exact-instance validation failure must join the
            // consumed owner operation, never write the shared phase failed.
            await loserGate.open()
            let reachedJoin = await waitUntil {
                if await connection.sourcePeer.endCallCount() >= 1 { return true }
                return (try? await fixture.directory.upgrade(plan.id))??.phase == .failed
            }
            #expect(reachedJoin)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .endingSource)
            #expect(try await secondDirectory.upgrade(plan.id)?.phase == .endingSource)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.state == "consumed")
            #expect(await connection.targetPeer.importCallCount() == 0)

            await winnerGate.open()
            let winnerStatus = try await winnerTask?.value
            let loserStatus = try await loserTask?.value
            #expect(winnerStatus?.phase == .committed)
            #expect(loserStatus?.phase == .committed)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            #expect(try await secondDirectory.upgrade(plan.id)?.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            let target = try #require(winnerStatus?.target)
            #expect(try await fixture.directory.route(recordID)?.current == target)
            #expect(try await secondDirectory.route(recordID)?.current == target)
        } catch {
            await loserGate.open()
            await winnerGate.open()
            if let winnerTask { _ = await winnerTask.result }
            if let loserTask { _ = await loserTask.result }
            await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting(nil)
            await connection.facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await loserGate.open()
        await winnerGate.open()
        await fixture.sourceHost.setManagedSourceEndPostAdmissionBarrierForTesting(nil)
        await connection.facade.disconnect()
        await fixture.shutdown()
    }

    /// A retry token is confirmed before the source-end call. Once the durable
    /// admission exists, a pre-forward transport failure or a delayed nil-issue
    /// observer must not turn that operation into a failed/reopenable successor.
    @Test func admittedSourceEndCannotBeReopenedByDelayedObservers() async throws {
        let fixture = try await CoordinatorFixture.make()
        let secondDirectory = try fixture.directoryRoot.store()
        let secondConnection = fixture.makeIndependentConnection(directory: secondDirectory)
        let thirdDirectory = try fixture.directoryRoot.store()
        let thirdConnection = fixture.makeIndependentConnection(directory: thirdDirectory)
        let destination = fixture.base.appendingPathComponent("admission-destination")
        let ownerGate = AsyncGate()
        let ownerEntered = AsyncSignal()
        let validationGate = AsyncGate()
        let validationEntered = AsyncSignal()
        var firstTask: Task<HostUpgradeStatus, any Error>?
        var retryTask: Task<HostUpgradeStatus, any Error>?
        do {
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture, directory: destination.path)
            let recordID = try #require(source.recordID)
            try await fixture.activateTarget()
            _ = try await secondConnection.facade.peer(for: fixture.sourceBuild)
            _ = try await secondConnection.facade.peer(for: fixture.targetBuild)
            _ = try await thirdConnection.facade.peer(for: fixture.sourceBuild)
            _ = try await thirdConnection.facade.peer(for: fixture.targetBuild)
            let first = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let second = HostRecordUpgradeCoordinator(
                directory: secondDirectory, peers: secondConnection.facade,
                catalogueBase: fixture.base)
            let third = HostRecordUpgradeCoordinator(
                directory: thirdDirectory, peers: thirdConnection.facade,
                catalogueBase: fixture.base)
            let plan = try await first.prepare(
                recordID: recordID, restoration: .shell(directory: destination.path))

            // Establish the explicit receipt-less retry state with the same
            // controlled destination fault used by the approved retry path.
            try FileManager.default.removeItem(at: destination)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await first.execute(plan)
            })
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .failed)
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])

            // A validates retry instance 1, consumes its token, and pauses inside
            // the source owner before the destructive admission can be delivered.
            await fixture.sourceHost.setManagedSourceEndPreAdmissionBarrierForTesting {
                await ownerEntered.fire()
                await ownerGate.wait()
            }
            firstTask = Task { try await first.execute(plan) }
            guard await ownerEntered.wait() else { throw CoordinatorFixtureError.timedOut }
            let firstValidation = try #require(retryValidationRow(fixture, operationID: plan.id))
            #expect(firstValidation.state == "consumed")

            // B is an ordinary nil-issue observer. Its transport fails before the
            // forward. That local failure cannot revoke A's durable admission.
            await secondConnection.sourcePeer.failNextEnd(before: .sourceEndUnconfirmed)
            #expect(await throwsCoordinatorIssue(.sourceEndUnconfirmed) {
                _ = try await second.execute(plan)
            })
            let retained = try #require(try await fixture.directory.upgrade(plan.id))
            #expect(retained.phase == .endingSource)
            #expect(retained.issue == nil)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.token
                == firstValidation.token)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.state == "consumed")
            let admitted = try #require(sourceEndAdmissionRow(fixture, operationID: plan.id))
            #expect(admitted.recordID == plan.route.recordID.rawValue.uuidString)
            #expect(admitted.hostID == plan.route.current.host.hostID.uuidString)
            #expect(admitted.generation == plan.route.current.host.generation.uuidString)
            #expect(admitted.terminalID == plan.route.current.terminalID.rawValue.uuidString)
            #expect(admitted.contextRevision == Int64(plan.context.sourceRevision))
            #expect(await fixture.sourceLocal.sessions().allSatisfy(\.process.isLive))
            #expect(await fixture.targetHost.sessions().isEmpty)

            // C attempts the same explicit retry. With a non-revocable admission
            // it can only join A's admitted owner call; it must not create a new
            // validation token or reopen the phase.
            await thirdConnection.targetPeer.pauseNextRuntimeInfo(
                entered: validationEntered, gate: validationGate)
            retryTask = Task { try await third.execute(plan) }
            let reached = await waitUntil {
                if retryValidationRow(fixture, operationID: plan.id)?.token
                    != firstValidation.token { return true }
                return await thirdConnection.sourcePeer.endCallCount() >= 1
            }
            #expect(reached)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.token
                == firstValidation.token)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.state == "consumed")
            let stillPending = try #require(try await fixture.directory.upgrade(plan.id))
            #expect(stillPending.phase == .endingSource)
            #expect(stillPending.issue == nil)
            #expect(sourceEndAdmissionRow(fixture, operationID: plan.id) != nil)
            #expect(await validationEntered.wait(timeout: .milliseconds(100)) == false)
            #expect(await fixture.sourceLocal.sessions().allSatisfy(\.process.isLive))

            // The original validated operation may complete; both clients then
            // converge on its one effect and one target attempt.
            await ownerGate.open()
            let firstStatus = try await firstTask?.value
            await validationGate.open()
            let retryStatus = try await retryTask?.value
            #expect(firstStatus?.phase == .committed)
            #expect(retryStatus?.phase == .committed)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.targetPeer.importCallCount() == 1)
            #expect(try fixture.sourceStore.transferEnd(operationID: plan.id)?.state == .ended)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: source.id,
                host: plan.route.current.host) == .confirmed)
            #expect(try await fixture.directory.sourceEnd(operationID: plan.id) != nil)
            #expect(try await fixture.directory.upgrade(plan.id)?.phase == .committed)
            #expect(try await thirdDirectory.upgrade(plan.id)?.phase == .committed)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.token
                == firstValidation.token)
            #expect(retryValidationRow(fixture, operationID: plan.id)?.state == "consumed")
            #expect(sourceEndAdmissionRow(fixture, operationID: plan.id) != nil)
        } catch {
            await ownerGate.open()
            await validationGate.open()
            if let firstTask { _ = await firstTask.result }
            if let retryTask { _ = await retryTask.result }
            await fixture.sourceHost.setManagedSourceEndPreAdmissionBarrierForTesting(nil)
            await secondConnection.facade.disconnect()
            await thirdConnection.facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await ownerGate.open()
        await validationGate.open()
        await fixture.sourceHost.setManagedSourceEndPreAdmissionBarrierForTesting(nil)
        await secondConnection.facade.disconnect()
        await thirdConnection.facade.disconnect()
        await fixture.shutdown()
    }

    @Test func targetImportFailureBeforeAttemptRetriesOnceAfterAcknowledgedEnd() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            await fixture.targetPeer.failNextImport(before: .unavailable)
            #expect(await throwsCoordinatorIssue(.unavailable) {
                _ = try await coordinator.execute(plan)
            })
            let failed = try #require(await fixture.directory.upgrade(plan.id))
            #expect(failed.phase == .failed)
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(await fixture.sourceLocal.sessions().allSatisfy { !$0.process.isLive })
            let retried = try await coordinator.execute(plan)
            #expect(retried.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            #expect(await fixture.targetPeer.importCallCount() == 2)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func publicationFailureRetriesTheSamePinnedTarget() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            let armed = LockedFlag()
            armed.set(true)
            await fixture.targetHost.setManagedImportPublicationBarrierForTesting { _ in
                if armed.current {
                    armed.set(false)
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
                }
            }
            do {
                _ = try await coordinator.execute(plan)
                Issue.record("expected publication failure")
            } catch {
                #expect(coordinatorIssue(error) == .staleReview
                    || coordinatorIssue(error) == .targetOutcomeUnknown)
            }
            #expect(await fixture.targetHost.sessions().count == 1)
            let retried = try await coordinator.execute(plan)
            #expect(retried.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
            let route = try #require(await fixture.directory.route(recordID))
            #expect(route.current.terminalID == retried.target?.terminalID)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func sourceDisconnectBeforeEndLeavesSourceIntact() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            fixture.stopSourceRPC()
            _ = await fixture.sourcePeer.sessions()
            guard await waitUntil({ await fixture.sourcePeer.availabilityProblem() != nil }) else {
                throw CoordinatorFixtureError.timedOut
            }
            #expect(await throwsCoordinatorIssue(.unavailable) {
                _ = try await coordinator.execute(plan)
            })
            #expect(await fixture.sourceLocal.sessions().first?.process.isLive == true)
            #expect(await fixture.targetHost.sessions().isEmpty)
            #expect(try await fixture.directory.route(recordID) == plan.route)
            let status = try await fixture.directory.upgrade(plan.id)
            #expect(status?.phase == .failed)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func reopenedCoordinatorQueriesTheCommittedOperation() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let first = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await first.prepare(recordID: recordID,
                                               restoration: .shell(directory: "/tmp"))
            #expect(try await first.execute(plan).phase == .committed)
            let reopened = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let status = try await reopened.status(plan.id)
            #expect(status.phase == .committed)
            let repeated = try await reopened.execute(plan)
            #expect(repeated == status)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func diskFullBeforeEndLeavesSourceRunningAndRetryCompletes() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            let huge = SessionMetadata(customName: String(repeating: "x", count: 1_000_000),
                                       pinned: true)
            try await fixture.sourceHost.updateMetadata(source.id, metadata: huge)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            let pages = try await fixture.directory.storagePageCountForTesting()
            try await fixture.directory.limitStorageForTesting(pages: pages)
            #expect(await throwsCoordinatorIssue(.storageUnavailable) {
                _ = try await coordinator.execute(plan)
            })
            #expect(await fixture.sourceLocal.sessions().first?.process.isLive == true)
            #expect(try await fixture.directory.upgrade(plan.id) == nil)
            try await fixture.directory.limitStorageForTesting(pages: 0)
            let completed = try await coordinator.execute(plan)
            #expect(completed.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func capacitySlotTransfersForUpgradeAtTheLimit() async throws {
        let fixture = try await CoordinatorFixture.make()
        do {
            try fixture.startRPC()
            for _ in 0..<31 {
                _ = try await fixture.directoryRoot.reserveCreate(
                    store: fixture.directory, runtime: fixture.sourceRuntime)
            }
            let source = try await makeSourceTerminal(fixture)
            let recordID = try #require(source.recordID)
            try await fixture.directory.activate(
                fixture.targetBuild,
                order: fixture.directoryRoot.order(major: 1, minor: 0, patch: 0, build: 2),
                expectedRevision: try await fixture.directory.snapshot().revision,
                explicit: true)
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let plan = try await coordinator.prepare(recordID: recordID,
                                                     restoration: .shell(directory: "/tmp"))
            let status = try await coordinator.execute(plan)
            #expect(status.phase == .committed)
            #expect(await fixture.targetHost.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }
}

/// One build, one active new generation and a durable interrupted attempt from
/// an older generation. No old Host is restarted to supply recovery evidence.
private final class SameBuildRecoveryFixture: @unchecked Sendable {
    let base: URL
    let runtimeRoot: URL
    let directoryRoot: HostDirectoryFixture
    let directory: HostDirectoryStore
    let build: HostBuildKey
    let store: SessionStore
    let record: RetainedSession
    let route: HostRecordRoute
    let generation: UUID
    let local: LocalTerminalHost
    let host: PersistentTerminalHost
    let paths: HostServicePaths
    let peer: FaultingPeer
    let facade: MultiplexedTerminalHost
    private var server: HostRPCServer?

    private init(base: URL, runtimeRoot: URL, directoryRoot: HostDirectoryFixture,
                 directory: HostDirectoryStore, build: HostBuildKey, store: SessionStore,
                 record: RetainedSession, route: HostRecordRoute, generation: UUID,
                 local: LocalTerminalHost, host: PersistentTerminalHost,
                 paths: HostServicePaths, peer: FaultingPeer,
                 facade: MultiplexedTerminalHost) {
        self.base = base; self.runtimeRoot = runtimeRoot
        self.directoryRoot = directoryRoot; self.directory = directory
        self.build = build; self.store = store; self.record = record; self.route = route
        self.generation = generation; self.local = local; self.host = host
        self.paths = paths; self.peer = peer; self.facade = facade
    }

    static func make(environment: [String: String]? = nil,
                     hookExecutable: URL? = nil) async throws -> SameBuildRecoveryFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-samebuild-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let runtimeRoot = URL(fileURLWithPath: "/private/tmp/mh-sb-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let directoryRoot = try HostDirectoryFixture(namespace: HostDeploymentNamespace.production)
        do {
            let build = try directoryRoot.key()
            let catalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: build, base: base)
            let store = try SessionStore(directory: catalogue, managed: true,
                                         namespace: HostDeploymentNamespace.production)
            let runtime = HostRuntimeRecord(
                key: build, hostID: store.hostID, namespace: HostDeploymentNamespace.production,
                bundleRelativePath: "Runtimes/\(build.rawValue)/MuxHavenHostRuntime.app",
                phase: .ready)
            let directory = try directoryRoot.store()
            try await directory.register(runtime)
            try await directory.activate(build, order: directoryRoot.order(),
                                          expectedRevision: 0, explicit: true)
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let attemptGeneration = UUID()
            let record = RetainedSession(
                id: recordID, generation: attemptGeneration,
                terminal: TerminalSession(id: terminalID, title: "interrupted",
                                          workingDirectory: "/tmp", harness: .shell,
                                          process: .running,
                                          metadata: SessionMetadata(customName: "Interrupted",
                                                                    pinned: true)))
            try store.save(record)
            let revision = try await directory.snapshot().revision
            let allocation = HostAllocation(id: UUID(), recordID: recordID, terminalID: terminalID,
                                            build: build, activationRevision: revision)
            try await directory.reserveCreate(allocation)
            let reference = HostedTerminalReference(
                host: HostReference(hostID: store.hostID, generation: attemptGeneration),
                terminalID: terminalID)
            try await directory.recordAllocationOutcome(id: allocation.id, outcome: .started(reference))
            let route = HostRecordRoute(recordID: recordID, current: reference, revision: 1)
            try await directory.commitRoute(route, operationID: allocation.id)

            let generation = UUID()
            let local: LocalTerminalHost
            if let environment {
                local = LocalTerminalHost(
                    configuration: HostConfiguration(hookExecutable: hookExecutable,
                                                     runtimeBase: runtimeRoot),
                    monitorSession: .shared, environment: environment)
            } else {
                local = LocalTerminalHost(configuration: HostConfiguration(
                    hookExecutable: hookExecutable, runtimeBase: runtimeRoot))
            }
            let policy = ManagedHostPolicy(
                directory: directory, build: build,
                reference: HostReference(hostID: store.hostID, generation: generation),
                catalogueBase: base)
            let host = try PersistentTerminalHost(
                local: local, store: store, generation: generation,
                policy: policy, recoveryValidator: { _, _ in })
            let paths = try HostServicePaths.managed(
                namespace: HostDeploymentNamespace.production, build: build,
                base: URL(fileURLWithPath: "/private/tmp"))
            let peer = FaultingPeer(underlying: RemoteTerminalHost(
                paths: paths, ensureService: { throw TerminalHostError.notRunning }))
            let facade = MultiplexedTerminalHost(
                directory: directory, catalogueBase: base,
                connect: { _ in peer })
            return SameBuildRecoveryFixture(
                base: base, runtimeRoot: runtimeRoot, directoryRoot: directoryRoot,
                directory: directory, build: build, store: store, record: record,
                route: route, generation: generation, local: local, host: host,
                paths: paths, peer: peer, facade: facade)
        } catch {
            directoryRoot.remove()
            try? FileManager.default.removeItem(at: runtimeRoot)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    func startRPC() throws {
        guard server == nil else { return }
        let server = HostRPCServer(
            host: host, paths: paths,
            buildIdentity: RuntimeBuildIdentity(
                version: "fixture", build: "1",
                hostBuild: HostBuildIdentity(key: build, inputsSchema: 1)))
        try server.start()
        self.server = server
    }

    func shutdown() async {
        await facade.disconnect()
        server?.stop(); server = nil
        await host.shutdown()
        directoryRoot.remove()
        try? FileManager.default.removeItem(at: runtimeRoot)
        try? FileManager.default.removeItem(at: base)
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostRecordUpgradeRecoveryTests {
    @Test func recoveryCancelBeforeAttemptReleasesReservation() async throws {
        let fixture = try await SameBuildRecoveryFixture.make()
        do {
            try fixture.startRPC()
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let operationID = UUID()
            let review = try await coordinator.prepareRecovery(
                recordID: fixture.record.id, restoration: .shell(directory: "/tmp"),
                operationID: operationID)
            try await fixture.directory.reserveRecovery(review)
            let cancelled = try await coordinator.cancel(operationID)
            #expect(cancelled.phase == .cancelled)
            #expect(try await fixture.directory.route(fixture.record.id) == fixture.route)
            #expect(await fixture.host.sessions().allSatisfy { !$0.process.isLive })
            #expect(try await fixture.directory.targetOperation(operationID)?.state == .ended)
            #expect(try await fixture.directory.recoveryReview(operationID) == review)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func facadeRepeatedOldIDRepairsSameBuildPartialPublication() async throws {
        let fixture = try await SameBuildRecoveryFixture.make()
        do {
            try fixture.startRPC()
            try fixture.store.save(fixture.record)
            try fixture.store.reconcile(generation: UUID())
            let armed = LockedFlag()
            armed.set(true)
            await fixture.host.setManagedImportPublicationBarrierForTesting { _ in
                if armed.current {
                    armed.set(false)
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
                }
            }
            let operationID = UUID()
            let oldID = fixture.record.terminal.id
            do {
                _ = try await fixture.facade.recover(
                    oldID, configuration: nil, operationID: operationID,
                    target: nil, newConversation: false)
                Issue.record("expected the first publication to fail")
            } catch {
                #expect([.staleReview, .targetOutcomeUnknown].contains(coordinatorIssue(error)))
            }
            let pending = try #require(await fixture.directory.lifecycleStatus(operationID))
            #expect(pending.phase == .startingTarget)
            let pinned = try #require(pending.target)
            #expect(pinned.terminalID != oldID)
            #expect(try fixture.store.record(terminalID: oldID) == nil)
            let repaired = try await fixture.facade.recover(
                oldID, configuration: nil, operationID: operationID,
                target: nil, newConversation: false)
            #expect(repaired.id == pinned.terminalID)
            #expect(try await fixture.directory.route(fixture.record.id)?.current == pinned)
            #expect(await fixture.host.sessions().count == 1)
        } catch {
            await fixture.host.setManagedImportPublicationBarrierForTesting(nil)
            await fixture.shutdown()
            throw error
        }
        await fixture.host.setManagedImportPublicationBarrierForTesting(nil)
        await fixture.shutdown()
    }

    @Test func confirmedInterruptionRecoveryCreatesOnActiveGenerationOnly() async throws {
        let fixture = try await SameBuildRecoveryFixture.make()
        do {
            try fixture.startRPC()
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base)
            let operationID = UUID()
            // The new Host reconciled its catalogue during construction. Re-save
            // the exact pre-crash running row to prove a live record is not
            // recovery evidence, then commit the production interruption again.
            try fixture.store.save(fixture.record)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await coordinator.prepareRecovery(
                    recordID: fixture.record.id, restoration: .shell(directory: "/tmp"),
                    operationID: operationID)
            })
            try fixture.store.reconcile(generation: UUID())
            guard let interrupted = try fixture.store.record(id: fixture.record.id),
                  interrupted.terminal.retentionReason == .interrupted else {
                throw CoordinatorFixtureError.missingValue("interrupted record")
            }
            let review = try await coordinator.prepareRecovery(
                recordID: fixture.record.id, restoration: .shell(directory: "/tmp"),
                operationID: operationID)
            #expect(review.reason == .interrupted)
            #expect(review.observedOwner == fixture.route.current.host)
            #expect(try await fixture.directory.sourceEnd(operationID: operationID) == nil)
            let status = try await coordinator.recover(review)
            #expect(status.phase == .committed)
            let target = try #require(status.target)
            #expect(target.host.hostID == fixture.route.current.host.hostID)
            #expect(target.host.generation == fixture.generation)
            #expect(target.host.generation != fixture.route.current.host.generation)
            #expect(target.terminalID != fixture.route.current.terminalID)
            #expect(try await fixture.directory.sourceEnd(operationID: operationID) == nil)
            #expect(try await fixture.directory.route(fixture.record.id)?.current == target)
            #expect(await fixture.host.sessions().count == 1)
            #expect(try fixture.store.record(id: fixture.record.id)?.terminal.process.isLive == true)
            let repeated = try await coordinator.recover(review)
            #expect(repeated == status)
            #expect(await fixture.host.sessions().count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func claudeRecoveryUsesTheVerifiedSnapshotAndRejectsAnotherIdentity() async throws {
        let fixture = try await SameBuildRecoveryFixture.make()
        do {
            try fixture.startRPC()
            let sessionID = UUID()
            let snapshot = ClaudeCodeSession(
                sessionID: HarnessSessionID(sessionID.uuidString.lowercased()),
                transcriptPath: "/tmp/\(sessionID.uuidString.lowercased()).jsonl",
                title: "Verified prompt", state: .running)
            var terminal = fixture.record.terminal
            terminal.harness = .claudeCode
            terminal.claudeCodeSession = snapshot
            terminal.title = "claude"
            try fixture.store.save(RetainedSession(
                id: fixture.record.id, generation: fixture.record.generation,
                terminal: terminal))
            try fixture.store.reconcile(generation: UUID())
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base,
                harnessLookup: { kind, _ in
                    kind == .claudeCode ? URL(fileURLWithPath: "/bin/echo") : nil
                })
            let operationID = UUID()
            let restoration = HostRestoration.claudeCode(snapshot, directory: "/tmp")
            let review = try await coordinator.prepareRecovery(
                recordID: fixture.record.id, restoration: restoration,
                operationID: operationID)
            #expect(review.context.restoration == restoration)
            #expect(review.reason == .interrupted)

            // The source termination changes the snapshot state before the
            // reviewed restore is imported. The stable UUID still authorizes it.
            var ended = terminal
            ended.claudeCodeSession?.state = .ended
            ended.claudeCodeSession?.title = "Terminated title"
            ended.process = .interrupted
            ended.retentionReason = .interrupted
            try fixture.store.save(RetainedSession(
                id: fixture.record.id, generation: fixture.record.generation,
                terminal: ended))
            let endedReview = try await coordinator.prepareRecovery(
                recordID: fixture.record.id,
                restoration: .claudeCode(try #require(ended.claudeCodeSession), directory: "/tmp"),
                operationID: UUID())
            #expect(endedReview.context.restoration.claudeCodeSession?.sessionID == snapshot.sessionID)

            // A different session is a stale request, not a reason to resume it.
            let other = ClaudeCodeSession(
                sessionID: HarnessSessionID(UUID().uuidString.lowercased()),
                transcriptPath: "/tmp/other.jsonl", title: "Other", state: .idle)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await coordinator.prepareRecovery(
                    recordID: fixture.record.id,
                    restoration: .claudeCode(other, directory: "/tmp"),
                    operationID: UUID())
            })
            #expect(try await fixture.directory.recoveryReview(operationID) == nil)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func claudeResumeWithoutFreshEvidencePreservesTheRetainedRoute() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-claude-resume-fail-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let bin = base.appendingPathComponent("bin")
        let home = base.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let executable = bin.appendingPathComponent("claude")
        try Data("#!/bin/sh\nprintf '%s\\0' \"$@\" > \"$TEST_ARGS\"\nexit 1\n".utf8)
            .write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data("export PATH=\"\(bin.path):$PATH\"\n".utf8)
            .write(to: home.appendingPathComponent(".zshenv"))
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
        let fixture = try await SameBuildRecoveryFixture.make(
            environment: ["HOME": home.path, "ZDOTDIR": home.path,
                          "PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                          "TEST_ARGS": base.appendingPathComponent("args").path,
                          "PS1": "", "PS2": "", MuxHavenEnvironment.startup: ""],
            hookExecutable: hook)
        do {
            try fixture.startRPC()
            let sessionID = UUID()
            let snapshot = ClaudeCodeSession(
                sessionID: HarnessSessionID(sessionID.uuidString.lowercased()),
                transcriptPath: "/tmp/\(sessionID.uuidString.lowercased()).jsonl",
                title: "Verified prompt", state: .idle)
            var terminal = fixture.record.terminal
            terminal.harness = .claudeCode
            terminal.claudeCodeSession = snapshot
            terminal.process = .interrupted
            terminal.retentionReason = .interrupted
            try fixture.store.save(RetainedSession(
                id: fixture.record.id, generation: fixture.record.generation,
                terminal: terminal))
            try fixture.store.reconcile(generation: UUID())
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base,
                harnessLookup: { kind, _ in
                    kind == .claudeCode ? URL(fileURLWithPath: "/bin/echo") : nil
                })
            let operationID = UUID()
            let review = try await coordinator.prepareRecovery(
                recordID: fixture.record.id,
                restoration: .claudeCode(snapshot, directory: "/tmp"),
                operationID: operationID)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await coordinator.recover(review)
            })
            #expect(try await fixture.directory.route(fixture.record.id) == fixture.route)
            let retained = try fixture.store.record(id: fixture.record.id)
            #expect(retained?.terminal.claudeCodeSession == snapshot)
            #expect(retained?.terminal.process == .interrupted)
            #expect(await fixture.host.sessions().allSatisfy { !$0.process.isLive })
        } catch {
            await fixture.shutdown()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        await fixture.shutdown()
        try? FileManager.default.removeItem(at: base)
    }

    @Test(arguments: ["harness", "session", "directory"])
    func claudeTargetRejectsMismatchedReservedRecoveryBeforePinning(_ mismatch: String) async throws {
        // No hook executable: a regression can attempt import, but cannot run Claude.
        let fixture = try await SameBuildRecoveryFixture.make()
        do {
            let saved = HarnessSessionID("00000000-0000-4000-8000-000000000001")
            let snapshot = ClaudeCodeSession(sessionID: saved, transcriptPath: "/tmp/\(saved.rawValue).jsonl",
                                             title: "Retained prompt", state: .ended)
            var terminal = fixture.record.terminal
            terminal.harness = mismatch == "harness" ? .shell : .claudeCode
            terminal.claudeCodeSession = snapshot
            terminal.process = .interrupted
            terminal.retentionReason = .interrupted
            let record = RetainedSession(id: fixture.record.id, generation: fixture.record.generation,
                                         terminal: terminal)
            try fixture.store.save(record)

            var requested = snapshot
            if mismatch == "session" {
                requested.sessionID = HarnessSessionID("00000000-0000-4000-8000-000000000002")
                requested.transcriptPath = "/tmp/\(requested.sessionID.rawValue).jsonl"
            }
            let context = HostRecreateContext(recordID: record.id, metadata: terminal.metadata ?? SessionMetadata(),
                restoration: .claudeCode(requested, directory: mismatch == "directory" ? "/private/tmp" : "/tmp"),
                sourceRevision: try fixture.store.upgradeContextRevision(recordID: record.id))
            let review = HostRecoveryReview(id: UUID(), route: fixture.route, context: context,
                observedOwner: fixture.route.current.host, reason: .interrupted)
            try await fixture.directory.reserveRecovery(review)

            #expect(await throwsCoordinatorIssue(.staleReview) {
                _ = try await fixture.host.importForUpgrade(.reviewedRecovery(review), operationID: review.id)
            })
            #expect(try #require(await fixture.directory.targetOperation(review.id)).terminalID == nil)
            #expect(await fixture.host.upgradeSubmissionCountsForTesting().importSpawn == 0)
            #expect(try await fixture.directory.route(record.id) == fixture.route)
            #expect(try fixture.store.record(id: record.id) == record)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func claudeResumeCommitsOnlyAfterFreshManagedEvidence() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-claude-resume-ok-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let bin = base.appendingPathComponent("bin")
        let home = base.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let executable = bin.appendingPathComponent("claude")
        try Data(#"""
        #!/bin/sh
        id=
        while [ $# -gt 0 ]; do
          case "$1" in --resume) id=$2; shift 2;; *) shift;; esac
        done
        printf '{"session_id":"%s","transcript_path":"/tmp/%s.jsonl","cwd":"/tmp","hook_event_name":"SessionStart","source":"resume"}' "$id" "$id" > "$TEST_START"
        "$MUXHAVEN_HOOK" --source claude-code < "$TEST_START"
        exec /bin/sleep 20
        """#.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data("export PATH=\"\(bin.path):$PATH\"\n".utf8)
            .write(to: home.appendingPathComponent(".zshenv"))
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
        let fixture = try await SameBuildRecoveryFixture.make(
            environment: ["HOME": home.path, "ZDOTDIR": home.path,
                          "PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                          "TEST_START": base.appendingPathComponent("start.json").path,
                          "PS1": "", "PS2": "", MuxHavenEnvironment.startup: ""],
            hookExecutable: hook)
        do {
            try fixture.startRPC()
            let sessionID = UUID()
            let snapshot = ClaudeCodeSession(
                sessionID: HarnessSessionID(sessionID.uuidString.lowercased()),
                transcriptPath: "/tmp/\(sessionID.uuidString.lowercased()).jsonl",
                title: "Verified prompt", state: .idle)
            var terminal = fixture.record.terminal
            terminal.harness = .claudeCode
            terminal.claudeCodeSession = snapshot
            terminal.process = .interrupted
            terminal.retentionReason = .interrupted
            try fixture.store.save(RetainedSession(
                id: fixture.record.id, generation: fixture.record.generation,
                terminal: terminal))
            try fixture.store.reconcile(generation: UUID())
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: fixture.facade,
                catalogueBase: fixture.base,
                harnessLookup: { kind, _ in
                    kind == .claudeCode ? URL(fileURLWithPath: "/bin/echo") : nil
                })
            let review = try await coordinator.prepareRecovery(
                recordID: fixture.record.id,
                restoration: .claudeCode(snapshot, directory: "/tmp"),
                operationID: UUID())
            let status = try await coordinator.recover(review)
            #expect(status.phase == .committed)
            let target = try #require(status.target)
            #expect(target.terminalID != fixture.route.current.terminalID)
            #expect(try await fixture.directory.route(fixture.record.id)?.current == target)
            let restored = try fixture.store.record(id: fixture.record.id)
            #expect(restored?.terminal.process.isLive == true)
            #expect(restored?.terminal.claudeCodeSession?.sessionID == snapshot.sessionID)
            #expect(await fixture.host.sessions().first(where: { $0.id == target.terminalID })?
                .claudeCodeSession?.sessionID == snapshot.sessionID)
        } catch {
            await fixture.shutdown()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        await fixture.shutdown()
        try? FileManager.default.removeItem(at: base)
    }
}
#endif
