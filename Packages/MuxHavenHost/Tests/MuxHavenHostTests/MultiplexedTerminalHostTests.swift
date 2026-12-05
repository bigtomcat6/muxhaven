#if canImport(Darwin)
import Foundation
import CSQLite
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Two (or three) real managed Hosts over one private Host directory, reached
/// through their real RPC servers and `RemoteTerminalHost` clients. Only the
/// socket boundary is supplied by the fixture; routing, merge and ownership run
/// in production code.
private final class FacadeFixture: @unchecked Sendable {
    let base: URL
    let runtimeRoot: URL
    let directoryRoot: HostDirectoryFixture
    let namespace = HostDeploymentNamespace.production
    let directory: HostDirectoryStore

    final class Owner {
        let build: HostBuildKey
        var runtime: HostRuntimeRecord
        let store: SessionStore
        let local: LocalTerminalHost
        let host: PersistentTerminalHost
        let paths: HostServicePaths
        let generation: UUID
        var server: HostRPCServer?
        var connectCount = 0

        init(build: HostBuildKey, runtime: HostRuntimeRecord, store: SessionStore,
             local: LocalTerminalHost, host: PersistentTerminalHost,
             paths: HostServicePaths, generation: UUID) {
            self.build = build
            self.runtime = runtime
            self.store = store
            self.local = local
            self.host = host
            self.paths = paths
            self.generation = generation
        }

        var reference: HostReference {
            HostReference(hostID: runtime.hostID, generation: generation)
        }
    }

    var owners: [Owner] = []
    private let lock = NSLock()
    private var pathsByKey: [HostBuildKey: HostServicePaths] = [:]

    static func make(ownerCount: Int = 2, environment: [String: String]? = nil) async throws -> FacadeFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-facade-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let runtimeRoot = URL(fileURLWithPath: "/private/tmp/mh-fc-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let directoryRoot = try HostDirectoryFixture(namespace: HostDeploymentNamespace.production)
        let fixture = FacadeFixture(base: base, runtimeRoot: runtimeRoot,
                                    directoryRoot: directoryRoot)
        do {
            for _ in 0..<ownerCount { try await fixture.addOwner(environment: environment) }
            return fixture
        } catch {
            await fixture.shutdown()
            throw error
        }
    }

    private init(base: URL, runtimeRoot: URL, directoryRoot: HostDirectoryFixture) {
        self.base = base
        self.runtimeRoot = runtimeRoot
        self.directoryRoot = directoryRoot
        directory = (try? directoryRoot.store()) ?? (try! HostDirectoryStore(directory: directoryRoot.root))
    }

    /// Reuse the private directory actor created for this fixture.
    private func addOwner(environment: [String: String]? = nil) async throws {
        let build = try directoryRoot.key()
        let runtime = directoryRoot.runtime(key: build)
        let catalogue = try HostServicePaths.managedCatalogueDirectory(
            namespace: namespace, build: build, base: base)
        let store = try SessionStore(directory: catalogue, managed: true, namespace: namespace)
        let runtimeRecord = HostRuntimeRecord(key: build, hostID: store.hostID,
                                              namespace: namespace,
                                              bundleRelativePath: runtime.bundleRelativePath,
                                              phase: runtime.phase)
        let paths = try HostServicePaths.managed(namespace: namespace, build: build,
                                                base: runtimeRoot)
        let remote = RemoteTerminalHost(paths: paths)
        await remote.disconnect()
        _ = remote
        let local = environment.map {
            LocalTerminalHost(configuration: HostConfiguration(runtimeBase: runtimeRoot),
                              monitorSession: .shared, environment: $0)
        } ?? LocalTerminalHost(configuration: HostConfiguration(runtimeBase: runtimeRoot))
        let generation = UUID()
        let policy = ManagedHostPolicy(directory: directory, build: build,
                                       reference: HostReference(hostID: store.hostID,
                                                                generation: generation),
                                       catalogueBase: base)
        let host = try PersistentTerminalHost(local: local, store: store,
                                              generation: generation, policy: policy,
                                              recoveryValidator: { _, _ in })
        let owner = Owner(build: build, runtime: runtimeRecord, store: store, local: local,
                          host: host, paths: paths, generation: generation)
        if owners.isEmpty {
            try await directory.register(runtimeRecord)
        } else {
            try await directory.register(runtimeRecord)
        }
        owners.append(owner)
        pathsByKey[build] = paths
    }

    /// Register an additional runtime that has no server, for unreachability.
    func addUnreachableOwner() async throws -> HostRuntimeRecord {
        let build = try directoryRoot.key()
        let runtime = directoryRoot.runtime(key: build)
        try await directory.register(runtime)
        let paths = try HostServicePaths.managed(namespace: namespace, build: build, base: runtimeRoot)
        lock.withLock { pathsByKey[build] = paths }
        return runtime
    }

    func redirect(_ record: HostRuntimeRecord, to paths: HostServicePaths) {
        lock.withLock { pathsByKey[record.key] = paths }
    }

    /// Register a second runtime whose socket actually reaches another Host, so
    /// the handshake HostID disagrees with its discovery record.
    func addMismatchedOwner(using owner: Owner) async throws -> HostRuntimeRecord {
        let build = try directoryRoot.key()
        let runtime = HostRuntimeRecord(
            key: build, hostID: UUID(), namespace: namespace,
            bundleRelativePath: "Runtimes/\(build.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready)
        try await directory.register(runtime)
        pathsByKey[build] = owner.paths
        return runtime
    }

    func activate(_ owner: Owner) async throws {
        let revision = try await directory.snapshot().revision
        try await directory.activate(owner.build,
                                     order: directoryRoot.order(major: 1, minor: 0,
                                                                patch: 0, build: 1),
                                     expectedRevision: revision, explicit: true)
    }

    func start(_ owner: Owner, deviceAccessEnabled: Bool = true) throws {
        // A managed runtime reports its own host-build.json key. The in-process
        // test server does not carry one, so inject the fixture's exact build.
        let identity = RuntimeBuildIdentity(
            version: "fixture", build: "1",
            hostBuild: HostBuildIdentity(key: owner.build, inputsSchema: 1))
        let server = HostRPCServer(host: owner.host, paths: owner.paths,
                                   buildIdentity: identity,
                                   deviceAccessEnabled: deviceAccessEnabled)
        try server.start()
        owner.server = server
    }

    func stop(_ owner: Owner) {
        owner.server?.stop()
        owner.server = nil
    }

    /// The production socket boundary the facade is allowed to be given.
    func connect(_ record: HostRuntimeRecord) async throws -> any HostLifecyclePeer {
        lock.withLock {
            if let owner = owners.first(where: { $0.build == record.key }) {
                owner.connectCount += 1
            }
        }
        let resolvePaths: @Sendable () throws -> HostServicePaths = { [self] in
            guard let paths = lock.withLock({ pathsByKey[record.key] }) else {
                throw TerminalHostError.notRunning
            }
            return paths
        }
        // No launchd in this fixture: take one real socket reading instead of
        // starting a service or looping on an intentionally absent listener.
        return RemoteTerminalHost(resolvePaths: resolvePaths, ensureService: {
            let probe = try HostRPCChannel(paths: try resolvePaths())
            probe.close()
        })
    }

    func connectCount(_ owner: Owner) -> Int {
        lock.withLock { owner.connectCount }
    }

    func facade() -> MultiplexedTerminalHost {
        let connect = ConnectBox(fixture: self)
        return MultiplexedTerminalHost(directory: directory, catalogueBase: base,
                                       connect: { record in try await connect.call(record) })
    }

    func shutdown() async {
        for owner in owners {
            owner.server?.stop(); owner.server = nil
            await owner.host.shutdown()
        }
        directoryRoot.remove()
        try? FileManager.default.removeItem(at: runtimeRoot)
        try? FileManager.default.removeItem(at: base)
    }
}

/// A tiny `@unchecked Sendable` hops the fixture's socket lookup into the
/// facade's `@Sendable` connect closure. The fixture's own state is
/// lock-guarded; nothing else crosses this boundary.
private final class ConnectBox: @unchecked Sendable {
    private let fixture: FacadeFixture
    init(fixture: FacadeFixture) { self.fixture = fixture }
    func call(_ record: HostRuntimeRecord) async throws -> any HostLifecyclePeer {
        try await fixture.connect(record)
    }
}

/// The durable catalogue's own view of one attempt, without any fixture cache.
private func storeIsLive(_ owner: FacadeFixture.Owner, _ id: TerminalSessionID) -> Bool {
    ((try? owner.store.record(terminalID: id)) ?? nil)?.terminal.process.isLive ?? false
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

/// Read and replace one managed catalogue row's payload through a real SQLite
/// side connection. These are storage-boundary faults, not store substitutes.
private func firstCataloguePayload(at database: URL) throws -> Data {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(database.path, &handle,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let handle else { throw CocoaError(.fileReadUnknown) }
    defer { sqlite3_close(handle) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, "SELECT payload FROM records ORDER BY rowid LIMIT 1",
                             -1, &statement, nil) == SQLITE_OK, let statement else {
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW,
          let bytes = sqlite3_column_blob(statement, 0) else {
        throw CocoaError(.fileReadUnknown)
    }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
}

private func replaceSomeCataloguePayload(at database: URL, with data: Data) throws {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(database.path, &handle,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let handle else { throw CocoaError(.fileWriteUnknown) }
    defer { sqlite3_close(handle) }
    let hex = data.map { String(format: "%02X", $0) }.joined()
    let sql = "UPDATE records SET payload = X'\(hex)' WHERE rowid=(SELECT min(rowid) FROM records)"
    guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
        throw CocoaError(.fileWriteUnknown)
    }
}

/// Deterministic external gate. Waiters ignore task cancellation until the test
/// releases them, so a late connect or attach result is observable instead of
/// being hidden by cooperative cancellation.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    func mark() { lock.withLock { set = true } }
    var isSet: Bool { lock.withLock { set } }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if lock.withLock({ opened }) { return }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if opened { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true
            let values = waiters
            waiters.removeAll()
            return values
        }
        for continuation in pending { continuation.resume() }
    }

    func isWaiting() -> Bool {
        lock.withLock { !opened && !waiters.isEmpty }
    }
}

private struct FakeTabCall: Equatable, Sendable {
    let terminal: TerminalSessionID
    let attachment: UUID
    let bridge: UUID
    let layout: UInt64
    let operation: OpenCodeTabOperation
}

private struct FakePresentationCall: Equatable, Sendable {
    let terminal: TerminalSessionID
    let attachment: UUID
    let bridge: UUID
    let layout: UInt64
    let reportSequence: UInt64
    let ready: Bool
}

/// The external peer boundary only. Routing, merge and attachment ownership run
/// in production code; this actor supplies deterministic catalogue, attach and
/// control answers.
private actor FakePeer: HostLifecyclePeer {
    let record: HostRuntimeRecord
    private(set) var info: HostRuntimeInfo
    private var rows: [TerminalSession]
    private var problem: String?
    private let attachReal = UUID()

    private var sessionGates: [AsyncGate?] = []
    private var sessionGateIndex = 0
    private var sessionCalls = 0
    private var attachGate: AsyncGate?
    private var attachStarted = false
    private var attachContinuation: AsyncStream<PresentationUpdate>.Continuation?
    private var appearanceGate: AsyncGate?
    private var runtimeInfoGate: AsyncGate?
    private var appearanceCalls = 0
    private var disconnected = false
    private var disconnectCalls = 0
    private var createCalls = 0
    private var inputFailure: TerminalHostError?
    private(set) var detaches: [UUID] = []
    private(set) var inputs: [TerminalSessionID] = []
    private(set) var resizes = 0
    private(set) var terminations: [TerminalSessionID] = []
    private(set) var forgets: [TerminalSessionID] = []
    private(set) var metadataMutations = 0
    private(set) var controls = 0
    private(set) var recoverCalls = 0
    private(set) var tabCalls: [FakeTabCall] = []
    private(set) var presentationCalls: [FakePresentationCall] = []
    private(set) var conversationCreates: [UUID] = []
    private(set) var conversationActions: [(TerminalSessionID, UUID, UInt64, OpenCodeConversationAction)] = []
    private(set) var conversationReads: [TerminalSessionID] = []
    private(set) var surfaceSwitches: [UUID] = []
    private var conversationContinuation: AsyncStream<OpenCodeConversationUpdate>.Continuation?
    private var conversationControlling = true
    private var conversationReadGate: AsyncGate?
    func setConversationControlling(_ controlling: Bool) { conversationControlling = controlling }
    func setConversationReadGate(_ gate: AsyncGate) { conversationReadGate = gate }

    func enableConversations(surfaceRevision: Int? = 1) {
        info = HostRuntimeInfo(buildIdentity: info.buildIdentity, hostID: info.hostID,
                               generation: info.generation, openCodeLaunchRevision: 5,
                               openCodeConversationRevision: 1, hostLifecycleRevision: 1,
                               recordTransferRevision: 1, surfaceLifecycleRevision: surfaceRevision)
    }
    func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession {
        conversationCreates.append(operationID)
        return TerminalSession(title: "conversation", workingDirectory: request.workingDirectory,
                               harness: .opencode, process: .running, surface: .conversation)
    }
    func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        attachStarted = true
        if let gate = attachGate { await gate.wait() }
        let pair = AsyncStream<OpenCodeConversationUpdate>.makeStream()
        conversationContinuation = pair.continuation
        pair.continuation.yield(.snapshot(sequence: 0, OpenCodeConversationState(selectionGeneration: 1)))
        return OpenCodeConversationAttachment(id: attachReal, terminalID: id,
                                               controlling: conversationControlling, updates: pair.stream)
    }
    func emitConversation(_ update: OpenCodeConversationUpdate) { conversationContinuation?.yield(update) }
    func finishConversation() { conversationContinuation?.finish() }
    func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID,
                                   requestSequence: UInt64, action: OpenCodeConversationAction) async throws {
        conversationActions.append((id, attachmentID, requestSequence, action))
    }
    func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] {
        conversationReads.append(id)
        if let gate = conversationReadGate { await gate.wait() }
        return [record.key.rawValue + "/" + query]
    }
    func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID,
                                messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        conversationReads.append(id)
        return OpenCodeToolDetail(input: session.rawValue + "/" + messageID + "/" + toolID)
    }
    func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws {
        conversationReads.append(id)
    }
    func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface,
                       operationID: UUID, draft: String?) async throws -> TerminalSession {
        surfaceSwitches.append(operationID)
        return TerminalSession(id: id, title: "switched", workingDirectory: "/tmp",
                               harness: .opencode, process: .running, surface: target)
    }

    init(record: HostRuntimeRecord, generation: UUID, rows: [TerminalSession],
         problem: String?, identityKey: HostBuildKey?) {
        self.record = record
        self.rows = rows
        self.problem = problem
        info = HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "fixture", build: "1",
                hostBuild: HostBuildIdentity(key: identityKey ?? record.key, inputsSchema: 1)),
            hostID: record.hostID, generation: generation)
    }

    func setRows(_ value: [TerminalSession]) { rows = value }
    func setProblem(_ value: String?) { problem = value }
    /// A one-shot failure after the owner records the attempt models an
    /// ambiguous send: the caller cannot know whether the PTY received it.
    func failNextInput(_ failure: TerminalHostError) { inputFailure = failure }
    /// A deterministic gate per successive `sessions()` call. Calls after the
    /// sequence are not gated; a nil entry advances without waiting.
    func setSessionGateSequence(_ gates: [AsyncGate?]) {
        sessionGates = gates
        sessionGateIndex = 0
    }
    func setSessionGate(_ gate: AsyncGate) { setSessionGateSequence([gate]) }
    func setAttachGate(_ gate: AsyncGate) { attachGate = gate }
    func setAppearanceGate(_ gate: AsyncGate) { appearanceGate = gate }
    func setRuntimeInfoGate(_ gate: AsyncGate) { runtimeInfoGate = gate }
    func setGeneration(_ generation: UUID) {
        info = HostRuntimeInfo(
            buildIdentity: info.buildIdentity, hostID: info.hostID, generation: generation,
            openCodeLaunchRevision: info.openCodeLaunchRevision,
            openCodeTabAttentionRevision: info.openCodeTabAttentionRevision,
            openCodeNativeTabsRevision: info.openCodeNativeTabsRevision,
            openCodeSharedServiceRevision: info.openCodeSharedServiceRevision,
            repositoryRevision: info.repositoryRevision,
            worktreeRevision: info.worktreeRevision,
            hostLifecycleRevision: info.hostLifecycleRevision,
            recordTransferRevision: info.recordTransferRevision,
            maintenanceRevision: info.maintenanceRevision)
    }
    func sessionCallCount() -> Int { sessionCalls }
    func attachWasStarted() -> Bool { attachStarted }
    func attachedRealID() -> UUID { attachReal }
    func wasDisconnected() -> Bool { disconnected }
    func disconnectCallCount() -> Int { disconnectCalls }
    func appearanceCallCount() -> Int { appearanceCalls }
    func createCallCount() -> Int { createCalls }

    func runtimeInfo() async -> HostRuntimeInfo? {
        if let gate = runtimeInfoGate { await gate.wait() }
        return info
    }
    func availabilityProblem() async -> String? { problem }
    func sessions() async -> [TerminalSession] {
        // The catalogue visible to this call is captured before the gate; a
        // held owner read must not observe a later mutation.
        let snapshot = rows
        sessionCalls += 1
        if sessionGateIndex < sessionGates.count {
            let gate = sessionGates[sessionGateIndex]
            sessionGateIndex += 1
            if let gate { await gate.wait() }
        }
        return snapshot
    }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> {
        AsyncStream { $0.finish() }
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        createCalls += 1
        return TerminalSession(id: TerminalSessionID(), title: spec.title,
                               workingDirectory: spec.workingDirectory,
                               harness: spec.harness, process: .running)
    }
    func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        throw RepositoryProblem.unsupported
    }
    func worktrees(at directory: String) async throws -> [GitWorktree] {
        throw RepositoryProblem.unsupported
    }
    func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        throw RepositoryProblem.unsupported
    }
    func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        throw RepositoryProblem.unsupported
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        try await attach(id, openCodeNativeTabsRevision: nil)
    }
    func attach(_ id: TerminalSessionID,
                openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
        attachStarted = true
        if let gate = attachGate { await gate.wait() }
        let pair = AsyncStream<PresentationUpdate>.makeStream(bufferingPolicy: .bufferingOldest(8))
        attachContinuation = pair.continuation
        return TerminalAttachment(id: attachReal, terminalID: id, updates: pair.stream,
                                  controlling: true)
    }
    func detach(_ attachmentID: UUID) async {
        detaches.append(attachmentID)
        if attachmentID == attachReal {
            attachContinuation?.finish()
            attachContinuation = nil
            conversationContinuation?.finish()
            conversationContinuation = nil
        }
    }
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        inputs.append(id)
        if let failure = inputFailure {
            inputFailure = nil
            throw failure
        }
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws { resizes += 1 }
    func terminate(_ id: TerminalSessionID) async throws { terminations.append(id) }
    func terminateForQuit(_ ids: [TerminalSessionID]) async throws { terminations += ids }
    func forget(_ id: TerminalSessionID) async throws { forgets.append(id) }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { ["preview"] }
    func takeControl(_ id: TerminalSessionID) async throws { controls += 1 }
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        metadataMutations += 1
    }
    func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws {
        metadataMutations += 1
    }
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?,
                 operationID: UUID, target: OpenCodeResumeContext?,
                 newConversation: Bool) async throws -> TerminalSession {
        recoverCalls += 1
        return TerminalSession(
            id: TerminalSessionID(), title: "recovered",
            workingDirectory: target?.launch.workingDirectory ?? "/tmp",
            harness: target != nil || newConversation ? .opencode : .shell,
            process: .running)
    }
    func setAppearance(_ appearance: TerminalAppearance) async {
        appearanceCalls += 1
        if let gate = appearanceGate { await gate.wait() }
    }
    func loadMoreHistory() async {}
    func moreHistoryAvailable() async -> Bool { false }
    func performOpenCodeTabOperation(_ terminalID: TerminalSessionID, attachmentID: UUID,
                                     bridgeID: UUID, layoutGeneration: UInt64,
                                     operation: OpenCodeTabOperation) async throws {
        tabCalls.append(FakeTabCall(terminal: terminalID, attachment: attachmentID,
                                    bridge: bridgeID, layout: layoutGeneration,
                                    operation: operation))
    }
    func setOpenCodeTabsPresentation(_ terminalID: TerminalSessionID, attachmentID: UUID,
                                     bridgeID: UUID, layoutGeneration: UInt64,
                                     reportSequence: UInt64, ready: Bool) async throws {
        presentationCalls.append(FakePresentationCall(
            terminal: terminalID, attachment: attachmentID, bridge: bridgeID,
            layout: layoutGeneration, reportSequence: reportSequence, ready: ready))
    }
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
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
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
    func disconnect() async {
        disconnectCalls += 1
        disconnected = true
        attachContinuation?.finish()
        attachContinuation = nil
    }
}

private func fakeBuildKey(_ character: Character) throws -> HostBuildKey {
    try HostBuildKey(rawValue: String(repeating: String(character), count: 64))
}

/// Real private Host directory plus fake external peers. Routes, ownership and
/// priority transitions all use the production directory actor.
private final class FakeHosts: @unchecked Sendable {
    let fixture: HostDirectoryFixture
    let base: URL
    let directory: HostDirectoryStore
    private let lock = NSLock()
    private var peers: [HostBuildKey: FakePeer] = [:]
    private var connects: [HostBuildKey: Int] = [:]

    init() throws {
        fixture = try HostDirectoryFixture()
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-fake-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        directory = try fixture.store()
    }

    func addPeer(_ suffix: Character, generation: UUID = UUID(),
                 rows: [TerminalSession] = [], problem: String? = nil,
                 identityKey: HostBuildKey? = nil) async throws -> (HostRuntimeRecord, FakePeer) {
        let key = try fakeBuildKey(suffix)
        let record = HostRuntimeRecord(
            key: key, hostID: UUID(), namespace: fixture.namespace,
            bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready)
        try await directory.register(record)
        let peer = FakePeer(record: record, generation: generation, rows: rows,
                            problem: problem, identityKey: identityKey)
        lock.withLock { peers[key] = peer }
        return (record, peer)
    }

    func activate(_ record: HostRuntimeRecord) async throws {
        let revision = try await directory.snapshot().revision
        try await directory.activate(record.key,
                                     order: fixture.order(major: 1, minor: 0, patch: 0, build: 1),
                                     expectedRevision: revision, explicit: true)
    }

    func startedRoute(_ record: HostRuntimeRecord, generation: UUID,
                      recordID: SessionRecordID,
                      terminalID: TerminalSessionID) async throws -> HostRecordRoute {
        try await fixture.startedRoute(store: directory, runtime: record,
                                       recordID: recordID, terminalID: terminalID,
                                       generation: generation).route
    }

    func transfer(_ route: HostRecordRoute, target: HostRuntimeRecord,
                  targetTerminalID: TerminalSessionID) async throws -> HostRecordRoute {
        let plan = fixture.upgradePlan(route: route, target: target.key,
                                       context: fixture.context(route: route))
        try await directory.reserveUpgrade(plan)
        return try await fixture.completeUpgrade(store: directory, plan: plan,
                                                 targetRuntime: target,
                                                 targetTerminalID: targetTerminalID)
    }

    /// Retire one registered runtime through the production directory
    /// transitions, leaving any already-open client connection in place.
    func retire(_ record: HostRuntimeRecord, generation: UUID) async throws {
        let reference = HostReference(hostID: record.hostID, generation: generation)
        let before = try await directory.snapshot()
        try await directory.beginRetirement(reference, expectedRevision: before.revision)
        let after = try await directory.snapshot()
        let receipt = HostRetirementReceipt(host: reference,
                                            directoryRevision: after.revision)
        try await directory.recordRetirementReceipt(receipt)
        try await directory.finishRetirement(receipt)
    }

    struct RetiredCatalogue {
        let record: HostRuntimeRecord
        let store: SessionStore
        let terminals: [TerminalSession]
    }

    /// A ready runtime backed by a real managed catalogue, so its rows remain
    /// readable through the production read-only path after retirement.
    func catalogueHost(_ suffix: Character, generation: UUID,
                       rows: [TerminalSession]) async throws -> HostRuntimeRecord {
        let key = try fakeBuildKey(suffix)
        let catalogue = try HostServicePaths.managedCatalogueDirectory(
            namespace: fixture.namespace, build: key, base: base)
        let store = try SessionStore(directory: catalogue, managed: true,
                                     namespace: fixture.namespace)
        let record = HostRuntimeRecord(
            key: key, hostID: store.hostID, namespace: fixture.namespace,
            bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready)
        try await directory.register(record)
        let sessionGeneration = UUID()
        for row in rows {
            guard let recordID = row.recordID else { continue }
            try store.save(RetainedSession(id: recordID, generation: sessionGeneration,
                                           terminal: row))
        }
        let peer = FakePeer(record: record, generation: generation, rows: rows,
                            problem: nil, identityKey: nil)
        lock.withLock { peers[key] = peer }
        return record
    }

    /// A production retired runtime backed by a real managed SQLite catalogue.
    /// The directory transitions are the same ones a Host performs.
    func retiredCatalogue(_ suffix: Character, count: Int,
                          timeOffset: TimeInterval = 0) async throws -> RetiredCatalogue {
        let key = try fakeBuildKey(suffix)
        let catalogue = try HostServicePaths.managedCatalogueDirectory(
            namespace: fixture.namespace, build: key, base: base)
        let store = try SessionStore(directory: catalogue, managed: true,
                                     namespace: fixture.namespace)
        let generation = UUID()
        let record = HostRuntimeRecord(
            key: key, hostID: store.hostID, namespace: fixture.namespace,
            bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready)
        try await directory.register(record)
        var terminals: [TerminalSession] = []
        for index in 0..<count {
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let createdAt = Date(timeIntervalSince1970: timeOffset + Double(index))
            let terminal = TerminalSession(
                id: terminalID, title: "retired \(index)", workingDirectory: "/tmp",
                harness: .shell, process: .exited(code: 0), createdAt: createdAt,
                recordID: recordID)
            try store.save(RetainedSession(id: recordID, generation: generation,
                                           terminal: terminal))
            terminals.append(terminal)
        }
        let reference = HostReference(hostID: record.hostID, generation: generation)
        let before = try await directory.snapshot()
        try await directory.beginRetirement(reference, expectedRevision: before.revision)
        let after = try await directory.snapshot()
        let receipt = HostRetirementReceipt(host: reference,
                                            directoryRevision: after.revision)
        try await directory.recordRetirementReceipt(receipt)
        try await directory.finishRetirement(receipt)
        return RetiredCatalogue(record: record, store: store, terminals: terminals)
    }

    func connect(_ record: HostRuntimeRecord) throws -> any HostLifecyclePeer {
        try lock.withLock {
            connects[record.key, default: 0] += 1
            guard let peer = peers[record.key] else { throw TerminalHostError.notRunning }
            return peer
        }
    }

    func connectCount(_ key: HostBuildKey) -> Int { lock.withLock { connects[key] ?? 0 } }

    func facade() -> MultiplexedTerminalHost {
        let box = FakeConnectBox(hosts: self)
        return MultiplexedTerminalHost(
            directory: directory, catalogueBase: base,
            connect: { record in try box.connect(record) })
    }

    func shutdown() {
        fixture.remove()
        try? FileManager.default.removeItem(at: base)
    }
}

private final class FakeConnectBox: @unchecked Sendable {
    private let hosts: FakeHosts
    init(hosts: FakeHosts) { self.hosts = hosts }
    func connect(_ record: HostRuntimeRecord) throws -> any HostLifecyclePeer {
        try hosts.connect(record)
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct MultiplexedTerminalHostTests {
    @Test func automationCatalogueAggregatesConnectedHostsWithoutStartingServices() async throws {
        let fixture = try await FacadeFixture.make()
        let facade = fixture.facade()
        do {
            for owner in fixture.owners { try fixture.start(owner) }
            try await fixture.activate(fixture.owners[0])
            _ = await facade.sessions()
            let response = await facade.openCodeAutomation(.catalogue(.all))
            guard case .catalogue(let catalogue) = response else {
                Issue.record("expected catalogue, got \(response)")
                return
            }
            #expect(Set(catalogue.hosts.map(\.host.hostID))
                    == Set(fixture.owners.map(\.runtime.hostID)))
            #expect(catalogue.hosts.allSatisfy { $0.supported })
            // No OpenCode service was started merely by opening the catalogue.
            #expect(catalogue.services.isEmpty)
        } catch {
            await facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await facade.disconnect()
        await fixture.shutdown()
    }

    @Test func endAndForgetCandidatesUseTheReachableOwnerOnFreshCatalogue() async throws {
        let fixture = try await FacadeFixture.make()
        let original = fixture.owners[0]
        let selected = fixture.owners[1]
        let facade = fixture.facade()
        do {
            try fixture.start(original)
            try fixture.start(selected)
            try await fixture.activate(original)
            let terminal = try await original.host.create(TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp",
                title: "exact owner", harness: .shell))
            try await fixture.activate(selected)

            let initial = try #require(await facade.sessionCatalogue())
            #expect(initial.sessions.contains { $0.id == terminal.id })
            #expect(initial.endAndForgetCandidates == [terminal.id])

            fixture.stop(original)
            #expect(await waitUntil {
                await facade.sessionCatalogue()?.endAndForgetCandidates.isEmpty == true
            })
        } catch {
            await facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await facade.disconnect()
        await fixture.shutdown()
    }

    @Test func conversationCreateUsesActivePeerAndExistingReadsKeepOwner() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peerA) = try await hosts.addPeer("a", generation: generation)
        let (b, peerB) = try await hosts.addPeer("b")
        await peerA.enableConversations(); await peerB.enableConversations()
        try await hosts.activate(a)
        _ = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peerA.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                            harness: .opencode, process: .running,
                                            recordID: recordID, surface: .conversation)])
        let facade = hosts.facade()
        let first = UUID(), second = UUID()
        _ = try await facade.createConversation(.init(workingDirectory: "/tmp"), operationID: first)
        try await hosts.activate(b)
        _ = try await facade.createConversation(.init(workingDirectory: "/tmp"), operationID: second)
        #expect(await peerA.conversationCreates == [first])
        #expect(await peerB.conversationCreates == [second])
        #expect(try await facade.conversationFiles(terminal, query: "file") == [a.key.rawValue + "/file"])
        #expect(try await facade.conversationToolDetail(terminal, session: .init("ses-root"),
                                                       messageID: "message", toolID: "tool").input == "ses-root/message/tool")
        try await facade.loadOlderConversation(terminal, session: .init("ses-root"))
        let operation = UUID()
        _ = try await facade.switchSurface(terminal, to: .tui, operationID: operation, draft: nil)
        #expect(await peerA.surfaceSwitches == [operation])
        #expect(await peerB.conversationReads.isEmpty)
        await #expect(throws: TerminalHostError.self) {
            _ = try await facade.conversationFiles(TerminalSessionID(), query: "unknown")
        }
        await facade.disconnect()
        #expect(await peerA.terminations.isEmpty)
    }

    @Test(arguments: [Int?.none, 0, 2])
    func conversationCreateRejectsOlderActiveOwnerWithoutFallback(revision: Int?) async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (a, peerA) = try await hosts.addPeer("a")
        let (b, peerB) = try await hosts.addPeer("b")
        await peerA.enableConversations()
        await peerB.enableConversations(surfaceRevision: revision)
        try await hosts.activate(b)
        let facade = hosts.facade()
        await #expect(throws: TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)) {
            _ = try await facade.createConversation(.init(workingDirectory: "/tmp"))
        }
        #expect(await peerA.conversationCreates.isEmpty)
        #expect(await peerB.conversationCreates.isEmpty)
        #expect(hosts.connectCount(a.key) == 0)
        await facade.disconnect()
    }

    @Test(arguments: [false, true])
    func cancelledConversationAttachReleasesLateChild(disconnect: Bool) async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peer) = try await hosts.addPeer("a", generation: generation)
        await peer.enableConversations()
        try await hosts.activate(a)
        _ = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peer.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                           harness: .opencode, process: .running,
                                           recordID: recordID, surface: .conversation)])
        let gate = AsyncGate()
        defer { gate.open() }
        await peer.setAttachGate(gate)
        let facade = hosts.facade()
        let pending = Task { try await facade.attachConversation(terminal) }
        #expect(await waitUntil { await peer.attachWasStarted() })
        if disconnect { await facade.disconnect() } else { pending.cancel() }
        gate.open()
        if case .success = await pending.result { Issue.record("Late conversation attachment escaped") }
        let real = await peer.attachedRealID()
        #expect(await peer.detaches == [real])
        #expect(await peer.terminations.isEmpty)
        await facade.disconnect()
    }

    @Test func conversationVirtualGrantBindsTerminalAndPreservesActionSequence() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peer) = try await hosts.addPeer("a", generation: generation)
        await peer.enableConversations()
        try await hosts.activate(a)
        _ = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peer.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                           harness: .opencode, process: .running,
                                           recordID: recordID, surface: .conversation)])
        let facade = hosts.facade()
        let attachment = try await facade.attachConversation(terminal)
        let real = await peer.attachedRealID()
        #expect(attachment.id != real)
        var updates = attachment.updates.makeAsyncIterator()
        #expect(await updates.next() == .snapshot(sequence: 0, OpenCodeConversationState(selectionGeneration: 1)))
        let action = OpenCodeConversationAction.send(text: "draft", files: [], requestID: UUID())
        for sequence in [UInt64(3), 3, 1] {
            try await facade.performConversationAction(terminal, attachmentID: attachment.id,
                                                        requestSequence: sequence, action: action)
        }
        let calls = await peer.conversationActions
        #expect(calls.map { $0.1 } == [real, real, real])
        #expect(calls.map { $0.2 } == [3, 3, 1])
        #expect(calls.allSatisfy { $0.0 == terminal && $0.3 == action })
        await #expect(throws: TerminalHostError.self) {
            try await facade.performConversationAction(TerminalSessionID(), attachmentID: attachment.id,
                                                        requestSequence: 4, action: action)
        }
        await #expect(throws: TerminalHostError.self) {
            try await facade.performConversationAction(terminal, attachmentID: real,
                                                        requestSequence: 4, action: action)
        }
        await facade.detach(attachment.id); await facade.detach(attachment.id)
        #expect(await peer.detaches == [real])
        #expect(await peer.terminations.isEmpty)
        await facade.disconnect()
    }

    @Test func conversationOverflowClosesGrantWithoutEndingOwner() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peer) = try await hosts.addPeer("a", generation: generation)
        await peer.enableConversations()
        try await hosts.activate(a)
        _ = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peer.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                           harness: .opencode, process: .running,
                                           recordID: recordID, surface: .conversation)])
        let facade = hosts.facade()
        let attachment = try await facade.attachConversation(terminal)
        for sequence in 1...256 {
            await peer.emitConversation(.snapshot(sequence: UInt64(sequence), OpenCodeConversationState(selectionGeneration: 1)))
        }
        #expect(await waitUntil { await peer.detaches.count == 1 })
        await facade.detach(attachment.id)
        #expect(await peer.detaches.count == 1)
        #expect(await peer.terminations.isEmpty)
        await facade.disconnect()
    }

    @Test(arguments: ["finish", "cancel", "disconnect"])
    func conversationStreamTeardownReleasesOnlyItsChild(mode: String) async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peer) = try await hosts.addPeer("a", generation: generation)
        await peer.enableConversations()
        try await hosts.activate(a)
        _ = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peer.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                           harness: .opencode, process: .running,
                                           recordID: recordID, surface: .conversation)])
        let facade = hosts.facade()
        let attachment = try await facade.attachConversation(terminal)
        switch mode {
        case "finish": await peer.finishConversation()
        case "cancel":
            let consumer = Task { for await _ in attachment.updates {} }
            consumer.cancel()
            await consumer.value
        default: await facade.disconnect()
        }
        #expect(await waitUntil { await peer.detaches.count == 1 })
        await facade.detach(attachment.id)
        #expect(await peer.detaches.count == 1)
        #expect(await peer.terminations.isEmpty)
        await facade.disconnect()
    }

    @Test func conversationReadOnlyGrantCannotActBeforeTakeControl() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peer) = try await hosts.addPeer("a", generation: generation)
        await peer.enableConversations()
        await peer.setConversationControlling(false)
        try await hosts.activate(a)
        _ = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peer.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                           harness: .opencode, process: .running,
                                           recordID: recordID, surface: .conversation)])
        let facade = hosts.facade()
        let attachment = try await facade.attachConversation(terminal)
        await #expect(throws: TerminalHostError.self) {
            try await facade.performConversationAction(terminal, attachmentID: attachment.id,
                                                        requestSequence: 1, action: .interrupt)
        }
        #expect(await peer.conversationActions.isEmpty)
        try await facade.takeControl(terminal)
        try await facade.performConversationAction(terminal, attachmentID: attachment.id,
                                                    requestSequence: 1, action: .interrupt)
        #expect(await peer.conversationActions.count == 1)
        await facade.disconnect()
    }

    @Test func conversationAttachCannotPublishAfterRouteMoves() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peer) = try await hosts.addPeer("a", generation: generation)
        let (b, _) = try await hosts.addPeer("b")
        await peer.enableConversations()
        try await hosts.activate(a)
        let route = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peer.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                           harness: .opencode, process: .running,
                                           recordID: recordID, surface: .conversation)])
        let gate = AsyncGate()
        defer { gate.open() }
        await peer.setAttachGate(gate)
        let facade = hosts.facade()
        let pending = Task { try await facade.attachConversation(terminal) }
        #expect(await waitUntil { await peer.attachWasStarted() })
        _ = try await hosts.transfer(route, target: b, targetTerminalID: TerminalSessionID())
        gate.open()
        if case .success = await pending.result { Issue.record("Superseded attachment escaped") }
        #expect(await peer.detaches.count == 1)
        #expect(await peer.terminations.isEmpty)
        await facade.disconnect()
    }

    @Test func conversationReadCannotPublishAfterRouteMovesDuringPeerAwait() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID(), terminal = TerminalSessionID(), recordID = SessionRecordID()
        let (a, peer) = try await hosts.addPeer("a", generation: generation)
        let (b, _) = try await hosts.addPeer("b")
        await peer.enableConversations()
        try await hosts.activate(a)
        let route = try await hosts.startedRoute(a, generation: generation, recordID: recordID, terminalID: terminal)
        await peer.setRows([TerminalSession(id: terminal, title: "owned", workingDirectory: "/tmp",
                                           harness: .opencode, process: .running,
                                           recordID: recordID, surface: .conversation)])
        let gate = AsyncGate()
        defer { gate.open() }
        await peer.setConversationReadGate(gate)
        let facade = hosts.facade()
        let pending = Task { try await facade.conversationFiles(terminal, query: "file") }
        #expect(await waitUntil { gate.isWaiting() })
        _ = try await hosts.transfer(route, target: b, targetTerminalID: TerminalSessionID())
        gate.open()
        if case .success = await pending.result { Issue.record("Superseded conversation read escaped") }
        #expect(await peer.terminations.isEmpty)
        await facade.disconnect()
    }

    @Test func nativeRecoveryKeepsTypedTabsAndExplicitTargetStorage() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let facade = hosts.facade()
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        launch.profile = .v2_1_4; launch.reportedVersion = "2.2.5"
        let first = HarnessSessionID("ses-first"), second = HarnessSessionID("ses-second")
        let explicit = HarnessSessionID("ses-explicit")
        let session = TerminalSession(title: "native", workingDirectory: "/tmp/project",
                                       harness: .opencode, process: .interrupted,
                                       openCodeResume: OpenCodeResumeContext(sessionID: first, launch: launch),
                                       surface: .conversation, openCodeConversationTabs: [second, first],
                                       openCodeConversationSelected: first)
        let retained = try await facade.recoveryRestoration(for: session, configuration: nil,
                                                             target: nil, newConversation: false)
        guard case .openCodeConversation(let native) = retained else {
            Issue.record("Native restoration became a PTY"); return
        }
        #expect(native.tabs == [second, first]); #expect(native.selected == first)
        let target = OpenCodeResumeContext(sessionID: explicit, launch: launch)
        let same = try await facade.recoveryRestoration(for: session, configuration: nil,
                                                         target: target, newConversation: false)
        guard case .openCodeConversation(let sameNative) = same else {
            Issue.record("Explicit native restoration became a PTY"); return
        }
        #expect(sameNative.tabs == [second, first, explicit]); #expect(sameNative.selected == explicit)
        var other = target; other.launch.home = "/tmp/other"
        let changed = try await facade.recoveryRestoration(for: session, configuration: nil,
                                                            target: other, newConversation: false)
        guard case .openCodeConversation(let otherNative) = changed else {
            Issue.record("Changed-storage native restoration became a PTY"); return
        }
        #expect(otherNative.tabs == [explicit]); #expect(otherNative.selected == explicit)
        await facade.disconnect()
    }

    // MARK: - Ownership basics

    @Test func createUsesActiveButInputUsesOriginalOwner() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0], b = fixture.owners[1]
            try await fixture.activate(a)
            try fixture.start(a); try fixture.start(b)
            let facade = fixture.facade()

            let onA = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "on A", harness: .shell))
            #expect(try a.store.record(terminalID: onA.id) != nil)
            #expect(try b.store.record(terminalID: onA.id) == nil)

            try await fixture.activate(b)
            let onB = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "on B", harness: .shell))
            #expect(try b.store.record(terminalID: onB.id) != nil)
            #expect(try a.store.record(terminalID: onB.id) == nil)

            // Existing work keeps its original owner after the switch.
            let attachment = try await facade.attach(onA.id)
            try await facade.sendInput(Array("a".utf8), to: onA.id)
            try await facade.resize(onA.id, columns: 100, rows: 30)
            await facade.detach(attachment.id)
            #expect(try a.store.record(terminalID: onA.id)?.terminal.process.isLive == true)
            #expect(try b.store.record(terminalID: onA.id) == nil)

            let rows = await facade.sessions()
            #expect(rows.contains { $0.id == onA.id })
            #expect(rows.contains { $0.id == onB.id })
            #expect(await facade.runtimeInfo()?.hostID == b.store.hostID)
            #expect(await facade.runtimeInfo(for: onA.id)?.hostID == a.store.hostID)
            #expect(await facade.runtimeInfo(for: onB.id)?.hostID == b.store.hostID)

            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func attachmentIDsCannotCrossOwners() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0], b = fixture.owners[1]
            try await fixture.activate(a)
            try fixture.start(a); try fixture.start(b)
            let facade = fixture.facade()
            let onA = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "A", harness: .shell))
            let onB = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "B", harness: .shell))

            let attachmentA = try await facade.attach(onA.id)
            let attachmentALegacy = try await facade.attach(onA.id, openCodeNativeTabsRevision: nil)
            #expect(attachmentA.terminalID == onA.id)
            #expect(attachmentALegacy.terminalID == onA.id)
            #expect(attachmentA.id != attachmentALegacy.id)

            // Another owner's terminal can never use this grant.
            await #expect(throws: TerminalHostError.self) {
                try await facade.performOpenCodeTabOperation(
                    onB.id, attachmentID: attachmentA.id, bridgeID: UUID(),
                    layoutGeneration: 1, operation: .select(.init("ses-other")))
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.setOpenCodeTabsPresentation(
                    onB.id, attachmentID: attachmentA.id, bridgeID: UUID(),
                    layoutGeneration: 1, reportSequence: 1, ready: true)
            }
            // Each attachment forwards its own real grant; focus/input still work.
            await facade.setFocus(attachmentA.id, focused: true)
            try await facade.sendInput(Array("x".utf8), to: onA.id)
            await facade.detach(attachmentA.id)
            await facade.detach(attachmentALegacy.id)
            // A cancelled tab request is reported, never silently performed.
            let cancelled = Task {
                try await facade.performOpenCodeTabOperation(
                    onA.id, attachmentID: UUID(), bridgeID: UUID(),
                    layoutGeneration: 1, operation: .select(.init("ses-cancelled")))
            }
            cancelled.cancel()
            let result = await cancelled.result
            if case .success = result { Issue.record("A cancelled tab request reported success") }
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func staleSourceCannotReplaceNewRecordAttempt() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0], b = fixture.owners[1]
            try await fixture.activate(a)
            try fixture.start(a); try fixture.start(b)
            let facade = fixture.facade()

            let original = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "moved", harness: .shell))
            let recordID = try #require(original.recordID)
            try await facade.mutateMetadata(original.id, mutation: .rename("Moved name"))
            // The superseded attempt keeps unread attention and live tabs.
            var stale = try #require(try a.store.record(id: recordID))
            stale.terminal.openCodeAttention = .init(bridgeID: UUID(), scopeGeneration: 1,
                                                     complete: true, navigationAvailable: true,
                                                     targets: [])
            try a.store.save(stale)

            // The production reviewed transfer moves the record to B.
            let sourcePeer = try await facade.peer(for: a.build)
            let context = try await sourcePeer.reviewForUpgrade(
                recordID: recordID, restoration: .shell(directory: "/tmp"))
            let sourceRoute = try #require(try await fixture.directory.route(recordID))
            let plan = HostUpgradePlan(id: UUID(), route: sourceRoute, target: b.build,
                                       context: context)
            try await fixture.directory.reserveUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .endingSource, source: sourceRoute.current,
                                  target: nil, issue: nil),
                expected: .prepared)
            _ = try await fixture.directory.admitSourceEnd(plan)
            let receipt = try await sourcePeer.endForUpgrade(plan)
            try await fixture.directory.advance(
                HostUpgradeStatus(id: plan.id, phase: .sourceEnded, source: sourceRoute.current,
                                  target: nil, issue: nil),
                expected: .endingSource)
            try await fixture.activate(b)
            let targetPeer = try await facade.peer(for: b.build)
            let status = try await targetPeer.importForUpgrade(.ended(receipt), operationID: plan.id)
            #expect(status.phase == .committed)
            let targetTerminal = try #require(status.target?.terminalID)
            #expect(targetTerminal != original.id)
            let movedRoute = try #require(try await fixture.directory.route(recordID))
            #expect(movedRoute.current.terminalID == targetTerminal)
            #expect(movedRoute.revision == sourceRoute.revision + 1)

            let rows = await facade.sessions()
            let matching = rows.filter { $0.recordID == recordID }
            #expect(matching.count == 1)
            #expect(matching.first?.id == targetTerminal)
            // No replayed attention or live tabs from the superseded attempt.
            #expect(matching.first?.openCodeAttention == nil)
            #expect(matching.first?.openCodeNativeTabs == nil)
            #expect(matching.first?.metadata?.customName == "Moved name")
            // The superseded attempt is no longer addressable as current work.
            await #expect(throws: TerminalHostError.self) {
                try await facade.sendInput(Array("z".utf8), to: original.id)
            }
            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.attach(original.id)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.mutateMetadata(original.id, mutation: .pin(true))
            }
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func oneUnavailableHostDoesNotHideHealthyHosts() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0]
            try await fixture.activate(a)
            try fixture.start(a)
            let healthy = try await fixture.owners[0].host.create(
                TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp",
                                   title: "healthy", harness: .shell), operationID: UUID())
            let missing = try await fixture.addUnreachableOwner()
            let facade = fixture.facade()
            let rows = await facade.sessions()
            #expect(rows.contains { $0.id == healthy.id })
            let summaries = await facade.runtimeSummaries()
            #expect(summaries.count == 3)
            #expect(summaries.map(\.runtime.key.rawValue) == summaries.map(\.runtime.key.rawValue).sorted())
            #expect(summaries.first { $0.runtime.key == a.build }?.problem == nil)
            #expect(summaries.first { $0.runtime.key == a.build }?.liveCount == 1)
            #expect(summaries.first { $0.runtime.key == missing.key }?.problem != nil)
            // An explicitly selected candidate that is unreachable blocks new
            // work instead of silently creating on the older build.
            let revision = try await fixture.directory.snapshot().revision
            try await fixture.directory.activate(missing.key,
                                                 order: fixture.directoryRoot.order(major: 1, minor: 0,
                                                                                    patch: 0, build: 2),
                                                 expectedRevision: revision, explicit: true)
            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.create(TerminalLaunchSpec(
                    executable: "/bin/cat", workingDirectory: "/tmp", title: "blocked",
                    harness: .shell))
            }
            #expect(await facade.newWorkProblem() != nil)
            // The healthy owner's input still works while another is missing.
            let attachment = try await facade.attach(healthy.id)
            try await facade.sendInput(Array("q".utf8), to: healthy.id)
            await facade.detach(attachment.id)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    // MARK: - Direct live routing

    /// After one successful resolution, further input for the same live attempt
    /// must use the authoritative per-record route instead of re-reading every
    /// owner's catalogue. A slow unrelated Host cannot hold the keystroke.
    @Test func knownLiveDirectRouteDoesNotReadUnrelatedOwnerCatalogue() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let (record, peer) = try await hosts.addPeer("a", generation: generation)
        let (_, unrelated) = try await hosts.addPeer("b")
        try await hosts.activate(record)
        _ = try await hosts.startedRoute(record, generation: generation,
                                         recordID: recordID, terminalID: terminalID)
        await peer.setRows([TerminalSession(
            id: terminalID, title: "direct", workingDirectory: "/tmp",
            harness: .shell, process: .running, recordID: recordID)])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: terminalID)
        #expect(await peer.inputs == [terminalID])
        let ownerReads = await peer.sessionCallCount()
        let unrelatedReads = await unrelated.sessionCallCount()

        let gate = AsyncGate()
        await unrelated.setSessionGate(gate)
        let finished = Latch()
        let send = Task {
            defer { finished.mark() }
            try await facade.sendInput([2], to: terminalID)
        }
        let observed = await waitUntil {
            if finished.isSet { return true }
            return gate.isWaiting()
        }
        #expect(observed)
        // Red until the hot path stops merging unrelated owners: the unrelated
        // Host's held catalogue read is reached before input is sent.
        #expect(finished.isSet)
        let waitedOnUnrelated = gate.isWaiting()
        #expect(waitedOnUnrelated == false)
        gate.open()
        try await send.value
        #expect(await peer.inputs == [terminalID, terminalID])
        #expect(await peer.sessionCallCount() == ownerReads)
        #expect(await unrelated.sessionCallCount() == unrelatedReads)
        await facade.disconnect()
    }

    /// A warm direct route still revalidates the directory's current attempt.
    /// Input for a superseded attempt must fail without reaching either owner.
    @Test func warmDirectRouteRejectsMovedOwner() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let original = TerminalSessionID()
        let (source, sourcePeer) = try await hosts.addPeer("a", generation: generation)
        let (target, targetPeer) = try await hosts.addPeer("b")
        try await hosts.activate(source)
        let sourceRoute = try await hosts.startedRoute(
            source, generation: generation, recordID: recordID, terminalID: original)
        await sourcePeer.setRows([TerminalSession(
            id: original, title: "source", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        await targetPeer.setRows([])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: original)
        #expect(await sourcePeer.inputs == [original])

        let targetTerminal = TerminalSessionID()
        let moved = try await hosts.transfer(sourceRoute, target: target,
                                             targetTerminalID: targetTerminal)
        await targetPeer.setGeneration(moved.current.host.generation)
        await targetPeer.setRows([TerminalSession(
            id: targetTerminal, title: "target", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])

        await #expect(throws: TerminalHostError.self) {
            try await facade.sendInput([2], to: original)
        }
        #expect(await sourcePeer.inputs == [original])
        #expect(await targetPeer.inputs.isEmpty)
        await facade.disconnect()
    }

    /// The direct route re-reads the directory after its owner peer awaits. A
    /// move committed during that window must invalidate before dispatch.
    @Test func directRouteMovedDuringPeerCheckCannotDispatch() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let original = TerminalSessionID()
        let (source, sourcePeer) = try await hosts.addPeer("a", generation: generation)
        let (target, targetPeer) = try await hosts.addPeer("b")
        try await hosts.activate(source)
        let sourceRoute = try await hosts.startedRoute(
            source, generation: generation, recordID: recordID, terminalID: original)
        await sourcePeer.setRows([TerminalSession(
            id: original, title: "source", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        await targetPeer.setRows([])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: original)
        #expect(await sourcePeer.inputs == [original])

        let gate = AsyncGate()
        await sourcePeer.setRuntimeInfoGate(gate)
        let send = Task { try await facade.sendInput([2], to: original) }
        #expect(await waitUntil { gate.isWaiting() })

        let targetTerminal = TerminalSessionID()
        let moved = try await hosts.transfer(sourceRoute, target: target,
                                             targetTerminalID: targetTerminal)
        await targetPeer.setGeneration(moved.current.host.generation)
        await targetPeer.setRows([TerminalSession(
            id: targetTerminal, title: "target", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        gate.open()

        switch await send.result {
        case .success:
            Issue.record("Input dispatched after its record moved during the owner peer await")
        case .failure:
            break
        }
        #expect(await sourcePeer.inputs == [original])
        #expect(await targetPeer.inputs.isEmpty)
        await facade.disconnect()
    }

    /// The same post-await recheck covers owner retirement even when the record
    /// route itself has not changed.
    @Test func directRouteRetiredDuringPeerCheckCannotDispatch() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let (source, sourcePeer) = try await hosts.addPeer("a", generation: generation)
        let (replacement, _) = try await hosts.addPeer("b")
        try await hosts.activate(source)
        let started = try await hosts.fixture.startedRoute(
            store: hosts.directory, runtime: source, recordID: recordID,
            terminalID: terminalID, generation: generation)
        await sourcePeer.setRows([TerminalSession(
            id: terminalID, title: "retiring", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: terminalID)
        #expect(await sourcePeer.inputs == [terminalID])

        let gate = AsyncGate()
        await sourcePeer.setRuntimeInfoGate(gate)
        let send = Task { try await facade.sendInput([2], to: terminalID) }
        #expect(await waitUntil { gate.isWaiting() })

        try await hosts.directory.recordAllocationOutcome(
            id: started.allocation.id, outcome: .ended)
        try await hosts.activate(replacement)
        try await hosts.retire(source, generation: generation)
        gate.open()

        switch await send.result {
        case .success:
            Issue.record("Input dispatched after its owner retired during the peer await")
        case .failure:
            break
        }
        #expect(await sourcePeer.inputs == [terminalID])
        await facade.disconnect()
    }

    /// The hot path never resolves a duplicate terminal identity by itself. An
    /// observed collision still refuses every operation after a warm route.
    @Test func warmDirectRouteKeepsDuplicateIdentityRefused() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let shared = TerminalSessionID()
        let recordA = SessionRecordID(), recordB = SessionRecordID()
        let (record, peer) = try await hosts.addPeer("a", generation: generation)
        let (_, conflicting) = try await hosts.addPeer("b")
        try await hosts.activate(record)
        _ = try await hosts.startedRoute(record, generation: generation,
                                         recordID: recordA, terminalID: shared)
        await peer.setRows([TerminalSession(
            id: shared, title: "owner A", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordA)])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: shared)
        #expect(await peer.inputs == [shared])

        await conflicting.setRows([TerminalSession(
            id: shared, title: "owner B", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordB)])
        let catalogue = await facade.sessions()
        #expect(!catalogue.contains { $0.id == shared })
        await #expect(throws: TerminalHostError.self) {
            try await facade.sendInput([2], to: shared)
        }
        #expect(await peer.inputs == [shared])
        #expect(await conflicting.inputs.isEmpty)
        await facade.disconnect()
    }

    /// A warm direct route preserves the executing-generation fence. A Host that
    /// restarted without updating the route is refused before any input.
    @Test func warmDirectRouteRevalidatesExecutingGeneration() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let (record, peer) = try await hosts.addPeer("a", generation: generation)
        try await hosts.activate(record)
        _ = try await hosts.startedRoute(record, generation: generation,
                                         recordID: recordID, terminalID: terminalID)
        await peer.setRows([TerminalSession(
            id: terminalID, title: "fenced", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: terminalID)
        #expect(await peer.inputs == [terminalID])

        await peer.setGeneration(UUID())
        await #expect(throws: TerminalHostError.self) {
            try await facade.sendInput([2], to: terminalID)
        }
        #expect(await peer.inputs == [terminalID])
        await facade.disconnect()
    }

    /// A warm route must not outlive its runtime's retirement. Even though the
    /// record route is unchanged, a retired owner is still catalogue-only.
    @Test func warmDirectRouteStopsAfterOwnerRetires() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let (record, peer) = try await hosts.addPeer("a", generation: generation)
        try await hosts.activate(record)
        let started = try await hosts.fixture.startedRoute(
            store: hosts.directory, runtime: record, recordID: recordID,
            terminalID: terminalID, generation: generation)
        await peer.setRows([TerminalSession(
            id: terminalID, title: "archived", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: terminalID)
        #expect(await peer.inputs == [terminalID])

        // The owner reports the process ended, releasing its counted slot, then
        // the build is retired through the production directory transitions.
        try await hosts.directory.recordAllocationOutcome(
            id: started.allocation.id, outcome: .ended)
        let (replacement, _) = try await hosts.addPeer("b")
        try await hosts.activate(replacement)
        try await hosts.retire(record, generation: generation)
        await peer.setRows([TerminalSession(
            id: terminalID, title: "archived", workingDirectory: "/tmp", harness: .shell,
            process: .exited(code: 0), recordID: recordID)])

        await #expect(throws: TerminalHostError.self) {
            try await facade.sendInput([2], to: terminalID)
        }
        #expect(await peer.inputs == [terminalID])
        await facade.disconnect()
    }

    /// An ambiguous send result is returned to the caller exactly once. The
    /// facade never falls back to a second resolution or retry.
    @Test func ambiguousInputFailureIsNotRetried() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let (record, peer) = try await hosts.addPeer("a", generation: generation)
        let (_, unrelated) = try await hosts.addPeer("b")
        try await hosts.activate(record)
        _ = try await hosts.startedRoute(record, generation: generation,
                                         recordID: recordID, terminalID: terminalID)
        await peer.setRows([TerminalSession(
            id: terminalID, title: "ambiguous", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        let facade = hosts.facade()
        try await facade.sendInput([1], to: terminalID)
        let ownerReads = await peer.sessionCallCount()
        let unrelatedReads = await unrelated.sessionCallCount()

        await peer.failNextInput(.notRunning)
        await #expect(throws: TerminalHostError.notRunning) {
            try await facade.sendInput([2], to: terminalID)
        }
        // One attempt at the owner; no resolver merge or second send.
        #expect(await peer.inputs == [terminalID, terminalID])
        #expect(await peer.sessionCallCount() == ownerReads)
        #expect(await unrelated.sessionCallCount() == unrelatedReads)
        await facade.disconnect()
    }

    /// A cancellation that arrives while the cold/fallback catalogue read is
    /// held is observed after the resolver returns and before the input dispatch.
    @Test func fallbackCancellationStopsBeforeInput() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let generation = UUID()
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let (record, peer) = try await hosts.addPeer("a", generation: generation)
        try await hosts.activate(record)
        _ = try await hosts.startedRoute(record, generation: generation,
                                         recordID: recordID, terminalID: terminalID)
        await peer.setRows([TerminalSession(
            id: terminalID, title: "fallback", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: recordID)])
        let facade = hosts.facade()
        // Establish the owner connection without warming the input route cache.
        _ = await facade.sessions()
        let gate = AsyncGate()
        await peer.setSessionGate(gate)

        let send = Task { try await facade.sendInput([1], to: terminalID) }
        #expect(await waitUntil { gate.isWaiting() })
        send.cancel()
        gate.open()

        switch await send.result {
        case .success:
            Issue.record("A cancelled fallback send dispatched input")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        #expect(await peer.inputs.isEmpty)
        await facade.disconnect()
    }

    @Test func duplicateTerminalIdentityIsRejected() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0], b = fixture.owners[1]
            try await fixture.activate(a)
            try fixture.start(a); try fixture.start(b)
            let shared = TerminalSessionID()
            let recordA = SessionRecordID(), recordB = SessionRecordID()
            try a.store.save(RetainedSession(
                id: recordA, generation: a.generation,
                terminal: TerminalSession(id: shared, title: "owner A", workingDirectory: "/tmp",
                                          harness: .shell, process: .running, recordID: recordA)))
            try b.store.save(RetainedSession(
                id: recordB, generation: b.generation,
                terminal: TerminalSession(id: shared, title: "owner B", workingDirectory: "/tmp",
                                          harness: .shell, process: .running, recordID: recordB)))
            let facade = fixture.facade()
            let rows = await facade.sessions()
            // A bare terminal UUID is not identity authority: the colliding row
            // is not published as either owner's work.
            #expect(!rows.contains { $0.id == shared })
            // Every operation addressing it is refused instead of guessing.
            await #expect(throws: TerminalHostError.self) {
                try await facade.preview(shared, lines: 1)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.sendInput([], to: shared)
            }
            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.attach(shared)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.mutateMetadata(shared, mutation: .pin(true))
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.terminate(shared)
            }
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func handshakeHostIDMustMatchTheDiscoveryRecord() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0]
            try await fixture.activate(a)
            try fixture.start(a)
            // The record claims another HostID while its socket reaches A.
            let mismatched = try await fixture.addMismatchedOwner(using: a)
            let facade = fixture.facade()
            let summaries = await facade.runtimeSummaries()
            #expect(summaries.first { $0.runtime.key == mismatched.key }?.info == nil)
            #expect(summaries.first { $0.runtime.key == mismatched.key }?.problem != nil)
            #expect(summaries.first { $0.runtime.key == a.build }?.info?.hostID == a.store.hostID)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    // MARK: - Complete protocol surface

    @Test func completeSurfaceRoutesToTheOwningHost() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0]
            try await fixture.activate(a)
            try fixture.start(a)
            let facade = fixture.facade()
            let terminal = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "surface",
                harness: .shell))
            let id = terminal.id

            // Both attach overloads, detach and focus. Reattaching never
            // relaunches: the first update is the Host-generated presentation
            // snapshot and the durable record set is unchanged.
            let recordCount = try a.store.count()
            let createdAt = try #require(try a.store.record(terminalID: id)?.terminal.createdAt)
            let first = try await facade.attach(id)
            var snapshotIterator = first.updates.makeAsyncIterator()
            let firstUpdate = await snapshotIterator.next()
            if case .bytes = firstUpdate {} else {
                Issue.record("The first attachment update was not Host presentation data")
            }
            let second = try await facade.attach(id, openCodeNativeTabsRevision: 1)
            #expect(first.controlling)
            #expect(try a.store.count() == recordCount)
            #expect(try a.store.record(terminalID: id)?.terminal.createdAt == createdAt)
            await facade.setFocus(first.id, focused: true)
            // Input and resize through the first grant.
            try await facade.sendInput(Array("hi".utf8), to: id)
            try await facade.resize(id, columns: 90, rows: 40)
            // A valid virtual attachment forwards real bridge/layout/report
            // sequence to the owning Host. A shell rejects the tab command itself,
            // which proves forwarding stopped at the owner's capability check.
            let bridge = UUID()
            try await facade.setOpenCodeTabsPresentation(
                id, attachmentID: second.id, bridgeID: bridge, layoutGeneration: 3,
                reportSequence: 1, ready: false)
            await #expect(throws: TerminalHostError.openCodeTabs(.unavailable)) {
                try await facade.performOpenCodeTabOperation(
                    id, attachmentID: second.id, bridgeID: bridge, layoutGeneration: 3,
                    operation: .select(.init("ses-shell")))
            }
            await facade.detach(second.id)
            // Preview is read-only and never takes the control grant.
            _ = try await facade.preview(id, lines: 3)
            try await facade.takeControl(id)
            // Metadata mutations route to the owner that holds the record.
            try await facade.mutateMetadata(id, mutation: .rename("Renamed"))
            try await facade.mutateMetadata(id, mutation: .pin(true))
            try await facade.mutateMetadata(id, mutation: .group(.directory(path: "/tmp/grp")))
            try await facade.updateMetadata(id, metadata: SessionMetadata(
                group: .directory(path: "/tmp/grp"), customName: "Renamed", pinned: true))
            #expect(try a.store.record(terminalID: id)?.terminal.metadata?.customName == "Renamed")
            // Native-tab controls carry the facade's virtual identity only.
            await #expect(throws: (any Error).self) {
                try await facade.performOpenCodeTabOperation(
                    id, attachmentID: UUID(), bridgeID: UUID(), layoutGeneration: 1,
                    operation: .select(.init("ses-none")))
            }
            await #expect(throws: (any Error).self) {
                try await facade.setOpenCodeTabsPresentation(
                    id, attachmentID: UUID(), bridgeID: UUID(), layoutGeneration: 1,
                    reportSequence: 0, ready: true)
            }
            // Settings broadcast reaches the reachable managed owner.
            await facade.setAppearance(AppearanceFixture.first)
            // An unknown terminal is refused everywhere, never defaulted.
            await #expect(throws: TerminalHostError.unknownTerminal) {
                try await facade.sendInput([], to: TerminalSessionID())
            }
            await #expect(throws: TerminalHostError.unknownTerminal) {
                try await facade.terminate(TerminalSessionID())
            }
            // Terminate keeps the record, forget removes the ended one.
            try await facade.terminate(id)
            _ = await waitUntil { !storeIsLive(a, id) }
            await facade.detach(first.id)
            try await facade.forget(id)
            #expect(try a.store.record(terminalID: id) == nil)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func claudeRecoveryRestorationCarriesOnlyAResumableVerifiedSnapshot() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let facade = hosts.facade()
        let sessionID = UUID()
        let snapshot = ClaudeCodeSession(
            sessionID: HarnessSessionID(sessionID.uuidString.lowercased()),
            transcriptPath: "/tmp/\(sessionID.uuidString.lowercased()).jsonl",
            title: "Saved prompt", state: .ended)
        let session = TerminalSession(
            id: TerminalSessionID(), title: "Claude", workingDirectory: "/tmp",
            harness: .claudeCode, process: .exited(code: 0),
            recordID: SessionRecordID(), claudeCodeSession: snapshot)
        #expect(try await facade.recoveryRestoration(
            for: session, configuration: nil, target: nil, newConversation: false)
            == .claudeCode(snapshot, directory: "/tmp"))

        var unusable = session
        unusable.claudeCodeSession = ClaudeCodeSession(
            sessionID: HarnessSessionID("not-a-uuid"), transcriptPath: "",
            title: "", state: .ended)
        await #expect(throws: TerminalHostError.launchFailed(
            HostLifecycleIssue.recoveryUnavailable.rawValue)) {
            _ = try await facade.recoveryRestoration(
                for: unusable, configuration: nil, target: nil, newConversation: false)
        }
        unusable.claudeCodeSession = nil
        await #expect(throws: TerminalHostError.launchFailed(
            HostLifecycleIssue.recoveryUnavailable.rawValue)) {
            _ = try await facade.recoveryRestoration(
                for: unusable, configuration: nil, target: nil, newConversation: false)
        }
        await facade.disconnect()
    }

    @Test func freshRecoveryUsesTargetOpenCodeOrOriginalRecordHarness() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (record, _) = try await hosts.addPeer("a")
        try await hosts.activate(record)
        let facade = hosts.facade()
        _ = await facade.sessions()
        let old = OpenCodeResumeContext(
            sessionID: HarnessSessionID("ses-old"),
            launch: OpenCodeLaunchContext(workingDirectory: "/old", home: "/old"))
        let session = TerminalSession(
            id: TerminalSessionID(), title: "Claude with earlier OpenCode",
            workingDirectory: "/tmp", harness: .claudeCode, process: .exited(code: 0),
            recordID: SessionRecordID(), openCodeResume: old)
        let target = OpenCodeResumeContext(
            sessionID: HarnessSessionID(""),
            launch: OpenCodeLaunchContext(workingDirectory: "/private/tmp",
                                          home: "/private/tmp"),
            evidence: .explicitSelection)

        #expect(try await facade.recoveryRestoration(
            for: session, configuration: nil, target: target, newConversation: true)
            == .freshHarness(.opencode, directory: "/private/tmp", configuration: nil))
        #expect(try await facade.recoveryRestoration(
            for: session, configuration: nil, target: nil, newConversation: true)
            == .freshHarness(.claudeCode, directory: "/tmp", configuration: nil))

        var openCodeRecord = session
        openCodeRecord.harness = .opencode
        #expect(try await facade.recoveryRestoration(
            for: openCodeRecord, configuration: nil, target: nil, newConversation: true)
            == .freshHarness(.opencode, directory: "/tmp", configuration: nil))
    }

    @Test func legacyFreshClaudeIsRejectedBeforePeerRecovery() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let row = TerminalSession(
            id: TerminalSessionID(), title: "Legacy Claude", workingDirectory: "/tmp",
            harness: .claudeCode, process: .exited(code: 0), recordID: nil)
        let (record, peer) = try await hosts.addPeer("a", rows: [row])
        try await hosts.activate(record)
        let facade = hosts.facade()
        _ = await facade.sessions()

        await #expect(throws: TerminalHostError.launchFailed(
            HostLifecycleIssue.unsupported.rawValue)) {
            _ = try await facade.recover(
                row.id, configuration: nil, operationID: UUID(),
                target: nil, newConversation: true)
        }
        #expect(await peer.recoverCalls == 0)

        let target = OpenCodeResumeContext(
            sessionID: HarnessSessionID(""),
            launch: OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp"),
            evidence: .explicitSelection)
        _ = try await facade.recover(
            row.id, configuration: nil, operationID: UUID(),
            target: target, newConversation: true)
        #expect(await peer.recoverCalls == 1)
    }

    @Test func quitEndsEachOwnersSetAndLeavesHistory() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0], b = fixture.owners[1]
            try await fixture.activate(a)
            try fixture.start(a); try fixture.start(b)
            let facade = fixture.facade()
            let first = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "A1", harness: .shell))
            try await fixture.activate(b)
            let second = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "B1", harness: .shell))
            try await facade.terminateForQuit([first.id, second.id])
            #expect(await waitUntil {
                fixture.owners.allSatisfy { owner in
                    (try? owner.store.record(terminalID: first.id)) ?? nil != nil
                        || (try? owner.store.record(terminalID: second.id)) ?? nil != nil
                }
            })
            #expect(try a.store.record(terminalID: first.id)?.terminal.process.isLive == false)
            #expect(try b.store.record(terminalID: second.id)?.terminal.process.isLive == false)
            #expect(try a.store.record(terminalID: second.id) == nil)
            #expect(try b.store.record(terminalID: first.id) == nil)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func disconnectReleasesStreamsAndGrantsButKeepsPTYsLive() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0]
            try await fixture.activate(a)
            try fixture.start(a)
            let facade = fixture.facade()
            let terminal = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "streamed",
                harness: .shell))
            let attachment = try await facade.attach(terminal.id)
            let updates = Task { () -> Int in
                var count = 0
                for await _ in attachment.updates { count += 1 }
                return count
            }
            let catalogue = await facade.sessionUpdates()
            let catalogueTask = Task { () -> Int in
                var count = 0
                for await _ in catalogue { count += 1 }
                return count
            }
            try await facade.sendInput(Array("x".utf8), to: terminal.id)
            await facade.disconnect()
            // The subscription task observes disconnect; both streams finish.
            let updateCount = await updates.value
            let catalogueCount = await catalogueTask.value
            #expect(updateCount >= 0)
            #expect(catalogueCount >= 1)
            // The PTY belongs to the Host, not the client connection.
            let reconnected = RemoteTerminalHost(paths: a.paths)
            let rows = await reconnected.sessions()
            #expect(rows.first { $0.id == terminal.id }?.process.isLive == true)
            let reattachment = try await reconnected.attach(terminal.id)
            try await reconnected.sendInput(Array("y".utf8), to: terminal.id)
            await reconnected.detach(reattachment.id)
            await reconnected.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func repositoryReadsUseTheActiveOwner() async throws {
        let files = try GitRepositoryFixture()
        let fixture = try await FacadeFixture.make(ownerCount: 1, environment: files.environment)
        do {
            let a = fixture.owners[0]
            try await fixture.activate(a)
            try fixture.start(a)
            let facade = fixture.facade()
            let worktrees = try await facade.worktrees(at: files.a.path)
            #expect(worktrees.map(\.path) == [files.a.path])
            let snapshot = try await facade.repositorySnapshot(at: files.a.path)
            #expect(snapshot.worktreeRoot == files.a.path)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retiredHistoryIsReadOnlyAndNeverRestartsAService() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0], b = fixture.owners[1]
            try await fixture.activate(a)
            try fixture.start(a)
            let facade = fixture.facade()
            let terminal = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "retired",
                harness: .shell))
            try await facade.terminateForQuit([terminal.id])
            let retired = await waitUntil { !storeIsLive(a, terminal.id) }
            #expect(retired)
            // Retire A through its own reviewed retirement RPC.
            try await fixture.activate(b)
            try fixture.start(b)
            _ = try await a.host.prepareRetirement(expected: HostReference(
                hostID: a.store.hostID, generation: a.generation))
            fixture.stop(a)
            let afterRetire = try await fixture.directory.snapshot()
            #expect(afterRetire.runtimes.first { $0.key == a.build }?.phase == .retired)
            let connectionsBefore = fixture.connectCount(a)
            let rows = await facade.sessions()
            #expect(rows.contains { $0.id == terminal.id })
            #expect(rows.first { $0.id == terminal.id }?.process.isLive == false)
            // Reading retired history opens no service and starts no process.
            #expect(fixture.connectCount(a) == connectionsBefore)
            #expect(await a.local.sessions().isEmpty)
            // History is merged read-only from every owner, fairly.
            await facade.loadMoreHistory()
            #expect(await facade.moreHistoryAvailable() == false)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retiredOwnershipIsReadOnlyAndExcludesNonRetiredRows() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let retired = try await hosts.retiredCatalogue("b", count: 3)
        let replacement = TerminalSession(
            title: "active replacement", workingDirectory: "/tmp", harness: .shell,
            process: .exited(code: 0), recordID: retired.terminals[0].recordID)
        let activeLive = TerminalSession(
            title: "active live", workingDirectory: "/tmp", harness: .shell,
            process: .running, recordID: SessionRecordID())
        let generation = UUID()
        let (active, _) = try await hosts.addPeer("a", generation: generation, rows: [replacement, activeLive])
        try await hosts.activate(active)
        _ = try await hosts.startedRoute(active, generation: generation,
                                         recordID: try #require(activeLive.recordID), terminalID: activeLive.id)
        let facade = hosts.facade()

        // An eligibility read must not wake a peer just to populate a catalogue.
        #expect(await facade.latestSessionCatalogue() == nil)
        #expect(hosts.connectCount(active.key) == 0)
        let initial = try #require(await facade.sessionCatalogue()).retired
        #expect(Set(initial.retiredOwners.keys) == Set(retired.terminals.map(\.id)))
        #expect(Set(initial.retiredOwners.values) == [retired.record.hostID])
        #expect(initial.hostsWithHistory == [retired.record.hostID])

        // The latest route must change the rows and ownership together.
        _ = try await hosts.startedRoute(active, generation: generation,
                                         recordID: try #require(replacement.recordID), terminalID: replacement.id)
        let replacementCatalogue = try #require(await facade.sessionCatalogue())
        let eligible = replacementCatalogue.retired
        #expect(Set(eligible.retiredOwners.keys) == Set(retired.terminals.dropFirst().map(\.id)))
        #expect(eligible.hostsWithHistory == [retired.record.hostID])
        #expect(replacementCatalogue.sessions.contains { $0.id == replacement.id })
        #expect(!replacementCatalogue.sessions.contains { $0.id == retired.terminals[0].id })
        #expect(hosts.connectCount(retired.record.key) == 0)
        await facade.disconnect()
    }

    @Test func recoveredAttemptKeepsItsReplacementHostIdentityWhenThatOwnerRetires() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let old = try await hosts.retiredCatalogue("b", count: 2)
        let record = try #require(old.terminals[0].recordID)
        let generation = UUID()
        let recovered = TerminalSession(
            title: "recovered", workingDirectory: "/tmp",
            harness: .shell, process: .exited(code: 0), recordID: record)
        let replacementHost = try await hosts.catalogueHost(
            "a", generation: generation, rows: [recovered])
        try await hosts.activate(replacementHost)
        let operationID = UUID()
        _ = try await hosts.fixture.startedRoute(
            store: hosts.directory, runtime: replacementHost, recordID: record,
            terminalID: recovered.id, generation: generation, operationID: operationID)
        try await hosts.directory.recordAllocationOutcome(id: operationID, outcome: .ended)
        let facade = hosts.facade()

        let activeProjection = try #require(await facade.sessionCatalogue()).retired
        // The old catalogue's alias is history; the recovered attempt is on the
        // replacement owner, so the old Host identity cannot claim it.
        #expect(activeProjection.retiredOwners[old.terminals[0].id] == nil)
        #expect(activeProjection.retiredOwners[old.terminals[1].id] == old.record.hostID)
        #expect(activeProjection.hostsWithHistory == [old.record.hostID])
        let connections = hosts.connectCount(replacementHost.key)

        // When the replacement owner retires, the same attempt now belongs to
        // that owner's history, not back to the Host that was hidden first.
        let (next, _) = try await hosts.addPeer("c")
        try await hosts.activate(next)
        try await hosts.retire(replacementHost, generation: generation)
        let retiredProjection = try #require(await facade.sessionCatalogue()).retired
        #expect(retiredProjection.retiredOwners[recovered.id] == replacementHost.hostID)
        #expect(retiredProjection.retiredOwners[old.terminals[0].id] == nil)
        #expect(retiredProjection.retiredOwners[old.terminals[1].id] == old.record.hostID)
        #expect(retiredProjection.hostsWithHistory
                == Set([old.record.hostID, replacementHost.hostID]))
        #expect(hosts.connectCount(old.record.key) == 0)
        // Reading retired history never opens another connection.
        #expect(hosts.connectCount(replacementHost.key) == connections)
        await facade.disconnect()
    }

    // MARK: - Lifecycle admission (review round 1)

    @Test func pendingConnectAfterDisconnectIsClosedAndCannotResurrect() async throws {
        let hosts = try FakeHosts()
        do {
            let terminal = TerminalSession(title: "pending", workingDirectory: "/tmp",
                                           harness: .shell, process: .running)
            let (_, peer) = try await hosts.addPeer("a", rows: [terminal])
            let gate = AsyncGate()
            await peer.setSessionGate(gate)
            let facade = hosts.facade()

            let pending = Task { await facade.sessions() }
            // A second caller joins the same in-flight connection.
            let joined = Task { await facade.sessions() }
            #expect(await waitUntil { await peer.sessionCallCount() > 0 })
            let start = ContinuousClock.now
            await facade.disconnect()
            let teardown = start.duration(to: .now)
            #expect(teardown < .seconds(5))

            gate.open()
            let rows = await pending.value
            let joinedRows = await joined.value
            #expect(rows.isEmpty)
            #expect(joinedRows.isEmpty)
            #expect(await peer.wasDisconnected())
            #expect(await peer.terminations.isEmpty)
            #expect(await facade.runtimeInfo() == nil)
            #expect(await facade.sessions().isEmpty)
            await #expect(throws: TerminalHostError.notRunning) {
                _ = try await facade.create(TerminalLaunchSpec(
                    executable: "/bin/cat", workingDirectory: "/tmp", title: "after",
                    harness: .shell))
            }
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    @Test func pendingAttachAfterDisconnectIsDetachedAndCannotResurrect() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let (record, peer) = try await hosts.addPeer("a", generation: generation)
            try await hosts.activate(record)
            _ = try await hosts.startedRoute(record, generation: generation,
                                             recordID: recordID, terminalID: terminalID)
            await peer.setRows([TerminalSession(
                id: terminalID, title: "pending attach", workingDirectory: "/tmp",
                harness: .shell, process: .running, recordID: recordID)])
            let gate = AsyncGate()
            await peer.setAttachGate(gate)
            let facade = hosts.facade()
            let real = await peer.attachedRealID()

            let pending = Task { try await facade.attach(terminalID) }
            #expect(await waitUntil { await peer.attachWasStarted() })
            await facade.disconnect()
            gate.open()
            let result = await pending.result
            switch result {
            case .success:
                Issue.record("An attachment completed after disconnect")
            case .failure:
                break
            }
            #expect(await peer.detaches == [real])
            #expect(await peer.wasDisconnected())
            #expect(await peer.terminations.isEmpty)
            #expect(await facade.sessions().isEmpty)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    @Test func canceledAttachReleasesTheOwnerGrantWithoutInstallingAGrant() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let (record, peer) = try await hosts.addPeer("a", generation: generation)
            try await hosts.activate(record)
            _ = try await hosts.startedRoute(record, generation: generation,
                                             recordID: recordID, terminalID: terminalID)
            await peer.setRows([TerminalSession(
                id: terminalID, title: "cancel attach", workingDirectory: "/tmp",
                harness: .shell, process: .running, recordID: recordID)])
            let gate = AsyncGate()
            await peer.setAttachGate(gate)
            let facade = hosts.facade()
            let real = await peer.attachedRealID()

            let pending = Task { try await facade.attach(terminalID) }
            #expect(await waitUntil { await peer.attachWasStarted() })
            pending.cancel()
            gate.open()
            let result = await pending.result
            switch result {
            case .success:
                Issue.record("A cancelled attachment reported success")
            case .failure:
                break
            }
            #expect(await peer.detaches == [real])
            #expect(await peer.wasDisconnected() == false)
            #expect(await peer.terminations.isEmpty)
            await facade.disconnect()
            #expect(await peer.wasDisconnected())
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    // MARK: - Managed identity (review round 1)

    @Test func matchingHostIDWithWrongNegotiatedBuildIsRefused() async throws {
        let hosts = try FakeHosts()
        do {
            let wrongBuild = try fakeBuildKey("b")
            let generation = UUID()
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let (record, peer) = try await hosts.addPeer(
                "a", generation: generation, identityKey: wrongBuild)
            try await hosts.activate(record)
            _ = try await hosts.startedRoute(record, generation: generation,
                                             recordID: recordID, terminalID: terminalID)
            await peer.setRows([TerminalSession(
                id: terminalID, title: "wrong build", workingDirectory: "/tmp",
                harness: .shell, process: .running, recordID: recordID)])
            let facade = hosts.facade()

            do {
                _ = try await facade.peer(for: record.key)
                Issue.record("A Host with the wrong negotiated build was accepted")
            } catch {
                #expect(error as? TerminalHostError
                        == .launchFailed(HostLifecycleIssue.wrongOwner.rawValue))
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.sendInput([1], to: terminalID)
            }
            #expect(await peer.inputs.isEmpty)
            let summaries = await facade.runtimeSummaries()
            #expect(summaries.first { $0.runtime.key == record.key }?.problem != nil)
            #expect(summaries.first { $0.runtime.key == record.key }?.info == nil)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    @Test func wrongLiveGenerationRefusesControlButKeepsDurableMetadata() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let (record, peer) = try await hosts.addPeer("a", generation: generation)
            try await hosts.activate(record)
            _ = try await hosts.startedRoute(record, generation: generation,
                                             recordID: recordID, terminalID: terminalID)
            await peer.setRows([TerminalSession(
                id: terminalID, title: "generation", workingDirectory: "/tmp",
                harness: .shell, process: .running, recordID: recordID)])
            await peer.setGeneration(UUID())
            let facade = hosts.facade()

            await #expect(throws: TerminalHostError.self) {
                try await facade.sendInput([1], to: terminalID)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.resize(terminalID, columns: 90, rows: 30)
            }
            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.attach(terminalID)
            }
            #expect(await peer.inputs.isEmpty)
            #expect(await peer.resizes == 0)
            // Durable reviewed metadata belongs to the logical record; an older
            // executing generation does not erase that authority.
            try await facade.mutateMetadata(terminalID, mutation: .rename("Kept"))
            #expect(await peer.metadataMutations == 1)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    @Test func directoryRouteQueryFailureReachesNoOwnerControl() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let (record, peer) = try await hosts.addPeer("a", generation: generation)
            try await hosts.activate(record)
            _ = try await hosts.startedRoute(record, generation: generation,
                                             recordID: recordID, terminalID: terminalID)
            await peer.setRows([TerminalSession(
                id: terminalID, title: "route failure", workingDirectory: "/tmp",
                harness: .shell, process: .running, recordID: recordID)])
            let facade = hosts.facade()
            // A real SQLite query failure after the store opened. Snapshot reads
            // still work; only route authority is unavailable.
            try hosts.fixture.executeSQL("ALTER TABLE routes RENAME TO routes_broken")

            await #expect(throws: TerminalHostError.self) {
                try await facade.sendInput([1], to: terminalID)
            }
            #expect(await peer.inputs.isEmpty)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    // MARK: - Retired history (review round 1)

    @Test func retiredHistoryAdvancesThroughBoundedPagesForEveryOwner() async throws {
        let hosts = try FakeHosts()
        do {
            let alpha = try await hosts.retiredCatalogue("a", count: 450, timeOffset: 0)
            let beta = try await hosts.retiredCatalogue("b", count: 210, timeOffset: 10_000)
            let facade = hosts.facade()

            let firstCatalogue = try #require(await facade.sessionCatalogue())
            let first = firstCatalogue.sessions
            #expect(first.count == 400)
            #expect(await facade.moreHistoryAvailable())
            // One immutable Host identity covers every page, so the clear action
            // does not depend on how much of the bounded page is loaded.
            let firstProjection = firstCatalogue.retired
            #expect(firstProjection.hostsWithHistory == Set([alpha.record.hostID, beta.record.hostID]))
            #expect(firstProjection.retiredOwners.count == 400)
            // Pages are newest-first; the oldest rows stay hidden until offset
            // advances beyond the first 200-row window.
            #expect(!first.contains { $0.id == alpha.terminals[0].id })
            #expect(!first.contains { $0.id == beta.terminals[0].id })

            await facade.loadMoreHistory()
            let secondCatalogue = try #require(await facade.sessionCatalogue())
            let second = secondCatalogue.sessions
            #expect(second.count == 610)
            #expect(second.contains { $0.id == alpha.terminals[100].id })
            #expect(second.contains { $0.id == beta.terminals[0].id })
            #expect(await facade.moreHistoryAvailable())
            let secondProjection = secondCatalogue.retired
            #expect(secondProjection.hostsWithHistory == Set([alpha.record.hostID, beta.record.hostID]))
            #expect(secondProjection.retiredOwners.count == 610)

            await facade.loadMoreHistory()
            let third = await facade.sessions()
            #expect(third.count == 660)
            #expect(third.contains { $0.id == alpha.terminals[0].id })
            #expect(third.contains { $0.id == alpha.terminals[449].id })
            #expect(await facade.moreHistoryAvailable() == false)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    @Test func retiredOperationsNeverConnectOrWrite() async throws {
        let hosts = try FakeHosts()
        do {
            let retired = try await hosts.retiredCatalogue("a", count: 2)
            let facade = hosts.facade()
            let rows = await facade.sessions()
            #expect(rows.count == 2)
            let id = try #require(rows.first?.id)
            let connections = hosts.connectCount(retired.record.key)

            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.preview(id, lines: 1)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.forget(id)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.sendInput([1], to: id)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.resize(id, columns: 80, rows: 24)
            }
            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.attach(id)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.mutateMetadata(id, mutation: .pin(true))
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.terminate(id)
            }
            await #expect(throws: TerminalHostError.self) {
                try await facade.takeControl(id)
            }
            #expect(hosts.connectCount(retired.record.key) == connections)
            #expect(try retired.store.count() == 2)
            #expect(await facade.sessions().count == 2)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    // MARK: - Owner health (review round 1)

    /// A retiring build that cannot be reached is an older-Host warning, not the
    /// selected Host's connection problem. The selected Host is separately
    /// verified healthy, and Settings keeps the per-runtime detail.
    @Test(arguments: [false, true])
    func unreachableRetiringOwnerIsScopedWhenSelectedOwnerIsHealthy(reconnect: Bool) async throws {
        let fixture = try await FacadeFixture.make()
        let facade = fixture.facade()
        do {
            let selected = fixture.owners[0], retiring = fixture.owners[1]
            try fixture.start(selected)
            try await fixture.activate(selected)
            let before = try await fixture.directory.snapshot()
            try await fixture.directory.beginRetirement(retiring.reference, expectedRevision: before.revision)
            if reconnect { try await connectThenStopRetiringOwner(retiring, fixture: fixture, facade: facade) }

            _ = await facade.sessions()
            #expect(await facade.availabilityProblem() == nil)
            #expect(await facade.newWorkProblem() == nil)

            let summaries = await facade.runtimeSummaries()
            let current = try #require(summaries.first { $0.runtime.key == selected.build })
            #expect(current.problem == nil)
            #expect(current.info?.hostID == selected.store.hostID)
            let old = try #require(summaries.first { $0.runtime.key == retiring.build })
            #expect(old.runtime.phase == .retiring)
            #expect(old.problem == HostLifecycleIssue.unavailable.rawValue)
            #expect(old.info == nil)

            await facade.disconnect()
        } catch {
            await facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unreachableRetiringOwnerStaysGlobalWithoutASelectedOwner() async throws {
        let fixture = try await FacadeFixture.make(ownerCount: 0)
        do {
            let retiring = try await fixture.addUnreachableOwner()
            let before = try await fixture.directory.snapshot()
            try await fixture.directory.beginRetirement(
                HostReference(hostID: retiring.hostID, generation: UUID()),
                expectedRevision: before.revision)
            let facade = fixture.facade()

            #expect(await facade.availabilityProblem() != nil)

            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func nonRetiringUnreachableOwnerRemainsGlobal() async throws {
        let fixture = try await FacadeFixture.make(ownerCount: 1)
        do {
            let selected = fixture.owners[0]
            try fixture.start(selected)
            try await fixture.activate(selected)
            _ = try await fixture.addUnreachableOwner()
            let facade = fixture.facade()

            #expect(await facade.availabilityProblem() != nil)

            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func selectedOwnerFailureRemainsGlobalBesideRetiringOwner() async throws {
        let fixture = try await FacadeFixture.make(ownerCount: 1)
        do {
            let selected = fixture.owners[0]
            try fixture.start(selected)
            try await fixture.activate(selected)
            let retiring = try await fixture.addUnreachableOwner()
            let before = try await fixture.directory.snapshot()
            try await fixture.directory.beginRetirement(
                HostReference(hostID: retiring.hostID, generation: UUID()),
                expectedRevision: before.revision)
            fixture.stop(selected)
            let facade = fixture.facade()

            #expect(await facade.availabilityProblem() != nil)

            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func wrongOwnerOnRetiringOwnerRemainsGlobal() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (selected, _) = try await hosts.addPeer("a")
        let wrongBuild = try fakeBuildKey("c")
        let (retiring, _) = try await hosts.addPeer("b", identityKey: wrongBuild)
        try await hosts.activate(selected)
        let before = try await hosts.directory.snapshot()
        try await hosts.directory.beginRetirement(
            HostReference(hostID: retiring.hostID, generation: UUID()),
            expectedRevision: before.revision)
        let facade = hosts.facade()

        // A reused endpoint or wrong negotiated build is a Host-wide identity
        // refusal even when the record is retiring; only lost transport is local.
        #expect(await facade.availabilityProblem() == HostLifecycleIssue.wrongOwner.rawValue)
        let summaries = await facade.runtimeSummaries()
        let current = try #require(summaries.first { $0.runtime.key == selected.key })
        #expect(current.problem == nil)
        #expect(current.info?.hostID == selected.hostID)
        #expect(summaries.first { $0.runtime.key == retiring.key }?.problem
                == HostLifecycleIssue.wrongOwner.rawValue)
    }

    @Test(arguments: [HostLifecycleIssue.wrongOwner.rawValue,
                      HostLifecycleIssue.unavailable.rawValue, "unknown availability detail"])
    func retiringOwnerAvailabilityTextAloneRemainsGlobal(detail: String) async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (selected, _) = try await hosts.addPeer("a")
        let (retiring, _) = try await hosts.addPeer("b", problem: detail)
        try await hosts.activate(selected)
        let before = try await hosts.directory.snapshot()
        try await hosts.directory.beginRetirement(
            HostReference(hostID: retiring.hostID, generation: UUID()),
            expectedRevision: before.revision)
        let facade = hosts.facade()

        // A presentation string is not evidence of lost transport.
        #expect(await facade.availabilityProblem() == detail)
        let summaries = await facade.runtimeSummaries()
        let current = try #require(summaries.first { $0.runtime.key == selected.key })
        #expect(current.info?.hostID == selected.hostID)
        #expect(current.problem == nil)
        #expect(summaries.first { $0.runtime.key == retiring.key }?.problem == detail)
    }

    @Test(arguments: [false, true])
    func retiringOwnerWireProtocolRefusalRemainsGlobal(reconnect: Bool) async throws {
        let fixture = try await FacadeFixture.make()
        let facade = fixture.facade()
        do {
            let selected = fixture.owners[0], retiring = fixture.owners[1]
            try fixture.start(selected)
            try await fixture.activate(selected)
            let before = try await fixture.directory.snapshot()
            try await fixture.directory.beginRetirement(retiring.reference, expectedRevision: before.revision)
            if reconnect { try await connectThenStopRetiringOwner(retiring, fixture: fixture, facade: facade) }
            let incompatible = try ObservationHostFixture(mode: .helloRefused)
            defer { incompatible.stop() }
            fixture.redirect(retiring.runtime, to: incompatible.paths)

            #expect(await facade.availabilityProblem() == "The app and background Host use incompatible protocols")
            #expect(incompatible.operations == ["hello"])
        } catch {
            await facade.disconnect()
            await fixture.shutdown()
            throw error
        }
        await facade.disconnect()
        await fixture.shutdown()
    }

    private func connectThenStopRetiringOwner(_ owner: FacadeFixture.Owner,
                                              fixture: FacadeFixture,
                                              facade: MultiplexedTerminalHost) async throws {
        try fixture.start(owner)
        let peer = try await facade.peer(for: owner.build)
        try #require(await peer.runtimeInfo()?.hostID == owner.store.hostID)
        let server = try #require(owner.server)
        try #require(await server.stopAndJoinForTesting())
        owner.server = nil
        try #require(await waitUntil { await peer.runtimeInfo() == nil })
    }

    @Test func unsafeRetiringCatalogueDirectoryRemainsGlobal() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (selected, peer) = try await hosts.addPeer("a")
        let (retiring, _) = try await hosts.addPeer("b")
        try await hosts.activate(selected)
        let before = try await hosts.directory.snapshot()
        try await hosts.directory.beginRetirement(
            HostReference(hostID: retiring.hostID, generation: UUID()), expectedRevision: before.revision)
        let catalogue = try HostServicePaths.managedCatalogueDirectory(
            namespace: retiring.namespace, build: retiring.key, base: hosts.base)
        try FileManager.default.removeItem(at: catalogue)
        try Data().write(to: URL(fileURLWithPath: catalogue.path, isDirectory: false))
        let base = hosts.base
        let facade = MultiplexedTerminalHost(directory: hosts.directory, catalogueBase: base) { runtime in
            if runtime.key == selected.key { return peer }
            _ = try HostServicePaths.managedCatalogueDirectory(
                namespace: runtime.namespace, build: runtime.key, base: base)
            throw TerminalHostError.notRunning
        }

        #expect(await facade.availabilityProblem() == HostLifecycleIssue.storageUnavailable.rawValue)
        await facade.disconnect()
    }

    @Test func availabilityUsesTheSelectedOwnerFromTheMergedSnapshot() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (a, peerA) = try await hosts.addPeer("a", problem: "A owner unavailable")
        let (b, _) = try await hosts.addPeer("b", problem: "B owner unavailable")
        try await hosts.activate(a)
        let facade = hosts.facade()
        _ = await facade.sessions()
        let baseline = await peerA.sessionCallCount()
        let gate = AsyncGate()
        defer { gate.open() }
        await peerA.setSessionGate(gate)

        let pending = Task { await facade.availabilityProblem() }
        #expect(await waitUntil { await peerA.sessionCallCount() == baseline + 1 })
        try await hosts.activate(b)
        _ = await facade.sessions()
        gate.open()

        // The newer committed merge selected B. Its exact problem wins over the
        // original snapshot's selected A, without mixing either with stale cache.
        #expect(await pending.value == "B owner unavailable")
        let summaries = await facade.runtimeSummaries()
        #expect(summaries.first { $0.runtime.key == a.key }?.problem == "A owner unavailable")
        #expect(summaries.first { $0.runtime.key == b.key }?.problem == "B owner unavailable")
    }

    @Test func availabilityScopesRetirementReportedByTheMergedSnapshot() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (a, peerA) = try await hosts.addPeer("a")
        let (retiring, _) = try await hosts.addPeer("b")
        try await hosts.activate(a)
        let facade = MultiplexedTerminalHost(directory: hosts.directory, catalogueBase: hosts.base) { record in
            if record.key == a.key { return peerA }
            throw HostEndpointUnavailable.missingSocket
        }
        _ = await facade.sessions()
        let baseline = await peerA.sessionCallCount()
        let gate = AsyncGate()
        defer { gate.open() }
        await peerA.setSessionGate(gate)

        let pending = Task { await facade.availabilityProblem() }
        #expect(await waitUntil { await peerA.sessionCallCount() == baseline + 1 })
        let before = try await hosts.directory.snapshot()
        try await hosts.directory.beginRetirement(
            HostReference(hostID: retiring.hostID, generation: UUID()),
            expectedRevision: before.revision)
        _ = await facade.sessions()
        gate.open()

        // The newer merged snapshot proves the selected owner healthy and the
        // failing owner retiring; the original snapshot's ready phase is stale.
        #expect(await pending.value == nil)
        let summaries = await facade.runtimeSummaries()
        let current = try #require(summaries.first { $0.runtime.key == a.key })
        #expect(current.problem == nil)
        #expect(current.info?.hostID == a.hostID)
        #expect(summaries.first { $0.runtime.key == retiring.key }?.problem
                == HostLifecycleIssue.unavailable.rawValue)
    }

    @Test func availabilityRechecksNewWorkBlockAfterMerging() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (record, peer) = try await hosts.addPeer("a")
        try await hosts.activate(record)
        let facade = hosts.facade()
        _ = await facade.sessions()
        let baseline = await peer.sessionCallCount()
        let gate = AsyncGate()
        defer { gate.open() }
        await peer.setSessionGate(gate)

        let pending = Task { await facade.availabilityProblem() }
        #expect(await waitUntil { await peer.sessionCallCount() == baseline + 1 })
        await facade.blockNewWorkForHostCandidate("exact new-work block")
        gate.open()

        #expect(await pending.value == "exact new-work block")
        #expect(await facade.newWorkProblem() == "exact new-work block")
    }

    @Test func previouslyConnectedOwnerLossIsLocalAndHealthyOwnerStaysUsable() async throws {
        let fixture = try await FacadeFixture.make()
        do {
            let a = fixture.owners[0], b = fixture.owners[1]
            try await fixture.activate(a)
            try fixture.start(a); try fixture.start(b)
            let facade = fixture.facade()
            let onA = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "A", harness: .shell))
            try await fixture.activate(b)
            let onB = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "B", harness: .shell))
            let initial = await facade.sessions()
            #expect(initial.contains { $0.id == onA.id })
            #expect(initial.contains { $0.id == onB.id })
            #expect(await facade.runtimeInfo(for: onB.id)?.hostID == b.store.hostID)

            fixture.stop(b)
            var after: [TerminalSession] = []
            let noticed = await waitUntil {
                after = await facade.sessions()
                return after.first { $0.id == onB.id }?.retentionWarning != nil
            }
            #expect(noticed)
            // Stale rows stay visible and warned; they are not published as
            // healthy or as a completed/ended proof.
            let staleB = try #require(after.first { $0.id == onB.id })
            #expect(staleB.retentionWarning != nil)
            #expect(staleB.process.isLive)
            #expect(staleB.retentionReason == nil)
            #expect(after.contains { $0.id == onA.id })

            let summaries = await facade.runtimeSummaries()
            #expect(summaries.first { $0.runtime.key == b.build }?.problem != nil)
            #expect(summaries.first { $0.runtime.key == b.build }?.info == nil)
            #expect(summaries.first { $0.runtime.key == a.build }?.problem == nil)
            #expect(await facade.availabilityProblem() != nil)
            #expect(await facade.runtimeInfo(for: onB.id) == nil)
            #expect(await facade.runtimeInfo() == nil)

            // The healthy owner remains usable while another is unavailable.
            let attachment = try await facade.attach(onA.id)
            try await facade.sendInput(Array("q".utf8), to: onA.id)
            await facade.detach(attachment.id)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    // MARK: - Current attempt projection (review round 1)

    @Test func missingCurrentTargetIsExplicitAndKeepsLogicalOrder() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let firstRecord = SessionRecordID(), secondRecord = SessionRecordID()
            let firstTerminal = TerminalSessionID(), secondTerminal = TerminalSessionID()
            let (a, peerA) = try await hosts.addPeer("a", generation: generation)
            let (b, peerB) = try await hosts.addPeer("b")
            try await hosts.activate(a)
            let firstRoute = try await hosts.startedRoute(
                a, generation: generation, recordID: firstRecord, terminalID: firstTerminal)
            _ = try await hosts.startedRoute(
                a, generation: generation, recordID: secondRecord, terminalID: secondTerminal)
            let target = TerminalSessionID()
            let moved = try await hosts.transfer(firstRoute, target: b,
                                                 targetTerminalID: target)
            await peerB.setGeneration(moved.current.host.generation)

            var first = TerminalSession(
                id: firstTerminal, title: "first", workingDirectory: "/tmp", harness: .shell,
                process: .running, createdAt: Date(timeIntervalSince1970: 1_000),
                recordID: firstRecord,
                metadata: SessionMetadata(customName: "Kept", pinned: true))
            first.openCodeAttention = .init(bridgeID: UUID(), scopeGeneration: 1,
                                            complete: true, navigationAvailable: true,
                                            targets: [])
            first.activity = HarnessActivity(
                harness: .shell, capabilities: [],
                status: TerminalStatus(agent: .working, monitoring: .live))
            let second = TerminalSession(
                id: secondTerminal, title: "second", workingDirectory: "/tmp", harness: .shell,
                process: .running, createdAt: Date(timeIntervalSince1970: 2_000),
                recordID: secondRecord)
            await peerA.setRows([first, second])
            await peerB.setRows([])
            let facade = hosts.facade()

            let delayed = await facade.sessions()
            let projected = try #require(delayed.first { $0.recordID == firstRecord })
            #expect(projected.id == target)
            #expect(projected.process.isLive == false)
            #expect(projected.process != .interrupted)
            if case .exited = projected.process { Issue.record("Missing target looked ended") }
            #expect(projected.retentionReason == nil)
            #expect(projected.retentionWarning != nil)
            #expect(projected.openCodeAttention == nil)
            #expect(projected.activity == nil)
            #expect(projected.metadata?.customName == "Kept")
            #expect(delayed.first?.recordID == firstRecord)
            #expect(delayed.last?.recordID == secondRecord)
            #expect(await facade.runtimeInfo(for: target)?.hostID == b.hostID)

            // The target catalogue arrives late with a later PTY createdAt; the
            // logical record keeps its original position.
            let targetRow = TerminalSession(
                id: target, title: "first", workingDirectory: "/tmp", harness: .shell,
                process: .running, createdAt: Date(timeIntervalSince1970: 3_000),
                recordID: firstRecord,
                metadata: SessionMetadata(customName: "Kept", pinned: true))
            await peerB.setRows([targetRow])
            let arrived = await facade.sessions()
            #expect(arrived.first { $0.recordID == firstRecord }?.id == target)
            #expect(arrived.first?.recordID == firstRecord)
            #expect(arrived.last?.recordID == secondRecord)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    @Test func overlappingMergeCannotCommitAnOlderAttemptOverTheNewerRoute() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let recordID = SessionRecordID()
            let sourceTerminal = TerminalSessionID()
            let (a, peerA) = try await hosts.addPeer("a", generation: generation)
            let (b, peerB) = try await hosts.addPeer("b")
            try await hosts.activate(a)
            let sourceRoute = try await hosts.startedRoute(
                a, generation: generation, recordID: recordID, terminalID: sourceTerminal)
            let target = TerminalSessionID()
            let moved = try await hosts.transfer(sourceRoute, target: b,
                                                 targetTerminalID: target)
            await peerB.setGeneration(moved.current.host.generation)
            await peerA.setRows([TerminalSession(
                id: sourceTerminal, title: "source", workingDirectory: "/tmp",
                harness: .shell, process: .running,
                createdAt: Date(timeIntervalSince1970: 1_000), recordID: recordID)])
            await peerB.setRows([])
            let facade = hosts.facade()
            // Establish the shared owner connections before delaying the next
            // catalogue read. A later session read then overlaps an older merge
            // instead of joining a pending connect.
            _ = await facade.sessions()
            let baseline = await peerB.sessionCallCount()
            let gate = AsyncGate()
            await peerB.setSessionGate(gate)

            let first = Task { await facade.sessionCatalogue() }
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 1 })
            let retired = try await hosts.retiredCatalogue("c", count: 1)
            let targetRow = TerminalSession(
                id: target, title: "target", workingDirectory: "/tmp", harness: .shell,
                process: .running, createdAt: Date(timeIntervalSince1970: 2_000),
                recordID: recordID)
            await peerB.setRows([targetRow])

            let fresh = try #require(await facade.sessionCatalogue())
            #expect(fresh.sessions.first { $0.recordID == recordID }?.id == target)
            gate.open()
            let late = try #require(await first.value)
            #expect(late.sessions.first { $0.recordID == recordID }?.id == target)
            #expect(late.sessions.first { $0.recordID == recordID }?.process.isLive == true)
            let retiredID = retired.terminals[0].id
            #expect(late.sessions.contains { $0.id == retiredID })
            #expect(late.retired.retiredOwners == [retiredID: retired.record.hostID])
            #expect(late.revision == fresh.revision)
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
    }

    @Test func validAttachmentForwardsTabBridgeLayoutAndReportSequence() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let recordID = SessionRecordID()
            let terminalID = TerminalSessionID()
            let (record, peer) = try await hosts.addPeer("a", generation: generation)
            try await hosts.activate(record)
            _ = try await hosts.startedRoute(record, generation: generation,
                                             recordID: recordID, terminalID: terminalID)
            await peer.setRows([TerminalSession(
                id: terminalID, title: "tabs", workingDirectory: "/tmp",
                harness: .shell, process: .running, recordID: recordID)])
            let facade = hosts.facade()
            let attachment = try await facade.attach(terminalID,
                                                     openCodeNativeTabsRevision: 1)
            let bridge = UUID()
            try await facade.performOpenCodeTabOperation(
                terminalID, attachmentID: attachment.id, bridgeID: bridge,
                layoutGeneration: 7, operation: .select(.init("ses-tab")))
            try await facade.setOpenCodeTabsPresentation(
                terminalID, attachmentID: attachment.id, bridgeID: bridge,
                layoutGeneration: 7, reportSequence: 42, ready: true)
            let real = await peer.attachedRealID()
            #expect(await peer.tabCalls == [FakeTabCall(
                terminal: terminalID, attachment: real, bridge: bridge, layout: 7,
                operation: .select(.init("ses-tab")))])
            #expect(await peer.presentationCalls == [FakePresentationCall(
                terminal: terminalID, attachment: real, bridge: bridge, layout: 7,
                reportSequence: 42, ready: true)])
            await facade.detach(attachment.id)
            #expect(await peer.detaches == [real])
            hosts.shutdown()
        } catch {
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    // MARK: - Admission after stored appearance (review round 2)

    @Test func disconnectDuringStoredAppearanceRefusesEveryLateAdmission() async throws {
        let hosts = try FakeHosts()
        let gate = AsyncGate()
        defer { gate.open() }
        do {
            let (record, peer) = try await hosts.addPeer("a")
            try await hosts.activate(record)
            await peer.setAppearanceGate(gate)
            let facade = hosts.facade()
            // Stored before any connection, so the owner's admission applies it.
            await facade.setAppearance(AppearanceFixture.first)

            let owner = Task { try await facade.peer(for: record.key) }
            let joined = Task { await facade.sessions() }
            let newWork = Task {
                try await facade.create(TerminalLaunchSpec(
                    executable: "/bin/cat", workingDirectory: "/tmp", title: "late",
                    harness: .shell))
            }
            #expect(await waitUntil { await peer.appearanceCallCount() > 0 })
            // Let every caller join the same in-flight admission.
            try? await Task.sleep(for: .milliseconds(50))
            await facade.disconnect()
            gate.open()

            switch await owner.result {
            case .success:
                Issue.record("The owner admission reported a peer after disconnect")
            case .failure(let error):
                #expect(error as? TerminalHostError == .notRunning)
            }
            let rows = await joined.value
            #expect(rows.isEmpty)
            switch await newWork.result {
            case .success:
                Issue.record("New work reported a terminal after disconnect")
            case .failure(let error):
                #expect(error as? TerminalHostError == .notRunning)
            }
            #expect(await peer.createCallCount() == 0)
            // The unpublished peer is closed exactly once; teardown already
            // released anything that had been published.
            #expect(await peer.disconnectCallCount() == 1)
            #expect(await peer.terminations.isEmpty)
            #expect(await facade.runtimeInfo() == nil)
            #expect(await facade.sessions().isEmpty)
        } catch {
            gate.open()
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    // MARK: - Caller cancellation and published admission (review round 3)

    @Test func canceledAdmissionsDoNotCloseTheSharedPeerOrBlockNewWork() async throws {
        let hosts = try FakeHosts()
        let gate = AsyncGate()
        defer { gate.open() }
        do {
            let row = TerminalSession(title: "shared", workingDirectory: "/tmp",
                                      harness: .shell, process: .running)
            let (record, peer) = try await hosts.addPeer("a", rows: [row])
            try await hosts.activate(record)
            await peer.setAppearanceGate(gate)
            let facade = hosts.facade()
            await facade.setAppearance(AppearanceFixture.first)

            // The first caller owns the shared connect task; the second joins
            // it. Both are cancelled while admission is held on the stored
            // appearance, after the caller's own task is no longer running.
            let initiating = Task {
                try await facade.create(TerminalLaunchSpec(
                    executable: "/bin/cat", workingDirectory: "/tmp", title: "initiating",
                    harness: .shell))
            }
            #expect(await waitUntil { await peer.appearanceCallCount() > 0 })
            let joining = Task {
                try await facade.create(TerminalLaunchSpec(
                    executable: "/bin/cat", workingDirectory: "/tmp", title: "joining",
                    harness: .shell))
            }
            let healthy = Task { await facade.sessions() }
            try? await Task.sleep(for: .milliseconds(50))
            initiating.cancel()
            joining.cancel()
            gate.open()

            switch await initiating.result {
            case .success:
                Issue.record("A canceled initiating create reported a terminal")
            case .failure(let error):
                #expect(error is CancellationError)
            }
            switch await joining.result {
            case .success:
                Issue.record("A canceled joining create reported a terminal")
            case .failure(let error):
                #expect(error is CancellationError)
            }
            let rows = await healthy.value
            #expect(rows.contains { $0.id == row.id })
            #expect(await peer.createCallCount() == 0)
            #expect(hosts.connectCount(record.key) == 1)
            #expect(await peer.disconnectCallCount() == 0)
            #expect(await facade.newWorkProblem() == nil)
            #expect(await peer.terminations.isEmpty)

            // The cancelled refusals neither closed nor cancelled the shared
            // admitted connection: subsequent new work reuses that connection.
            let created = try await facade.create(TerminalLaunchSpec(
                executable: "/bin/cat", workingDirectory: "/tmp", title: "next",
                harness: .shell))
            #expect(created.title == "next")
            #expect(await peer.createCallCount() == 1)
            #expect(hosts.connectCount(record.key) == 1)
            #expect(await peer.disconnectCallCount() == 0)
            await facade.disconnect()
        } catch {
            gate.open()
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    @Test func disconnectAfterPeerPublicationRefusesLateOwnerAndNewWork() async throws {
        let hosts = try FakeHosts()
        let appearance = AsyncGate()
        let publication = AsyncGate()
        defer { appearance.open(); publication.open() }
        do {
            let (record, peer) = try await hosts.addPeer("a")
            try await hosts.activate(record)
            await peer.setAppearanceGate(appearance)
            let facade = hosts.facade()
            await facade.setAppearance(AppearanceFixture.first)
            await facade.setAdmissionPublicationBarrierForTesting {
                await publication.wait()
            }

            let owner = Task { try await facade.peer(for: record.key) }
            let newWork = Task {
                try await facade.create(TerminalLaunchSpec(
                    executable: "/bin/cat", workingDirectory: "/tmp", title: "late",
                    harness: .shell))
            }
            #expect(await waitUntil { await peer.appearanceCallCount() > 0 })
            // Let both callers join the in-flight admission before the held
            // stored appearance is released.
            try? await Task.sleep(for: .milliseconds(50))
            appearance.open()
            #expect(await waitUntil { publication.isWaiting() })
            // The connection is installed; teardown now closes the published
            // peer before either caller can resume with its value.
            await facade.disconnect()
            publication.open()

            switch await owner.result {
            case .success:
                Issue.record("The owner admission reported a peer published before teardown")
            case .failure(let error):
                #expect(error as? TerminalHostError == .notRunning)
            }
            switch await newWork.result {
            case .success:
                Issue.record("New work reported a terminal published before teardown")
            case .failure(let error):
                #expect(error as? TerminalHostError == .notRunning)
            }
            #expect(await peer.createCallCount() == 0)
            #expect(await peer.disconnectCallCount() == 1)
            #expect(await peer.terminations.isEmpty)
            #expect(await facade.runtimeInfo() == nil)
            #expect(await facade.sessions().isEmpty)
            #expect(await facade.newWorkProblem() == nil)
        } catch {
            appearance.open()
            publication.open()
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    // MARK: - Rejected identity cleanup (review round 2)

    @Test func rejectedIdentityReleasesItsNewHostConnection() async throws {
        let fixture = try await FacadeFixture.make(ownerCount: 1)
        do {
            let a = fixture.owners[0]
            try await fixture.activate(a)
            try fixture.start(a)
            let mismatched = try await fixture.addMismatchedOwner(using: a)
            let facade = fixture.facade()
            _ = await facade.sessions()

            // Each attempt opens a real RPC connection and fails the negotiated
            // identity check. The owner must close it instead of retaining a
            // reader thread and its server-side client slot.
            for _ in 0..<18 {
                await #expect(throws: TerminalHostError.self) {
                    _ = try await facade.peer(for: mismatched.key)
                }
            }
            let recovered = await waitUntil({
                let probe = RemoteTerminalHost(paths: a.paths)
                _ = await probe.sessions()
                let info = await probe.runtimeInfo()
                await probe.disconnect()
                return info?.hostID == a.store.hostID
            }, timeout: .seconds(3))
            #expect(recovered)
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    // MARK: - Retired read faults (review round 2)

    @Test func retiredCatalogueFaultKeepsLastHistoryAndRecoversWithoutRestart() async throws {
        let hosts = try FakeHosts()
        do {
            let alpha = try await hosts.retiredCatalogue("a", count: 3, timeOffset: 0)
            let beta = try await hosts.retiredCatalogue("b", count: 2, timeOffset: 100)
            let facade = hosts.facade()
            let initial = await facade.sessions()
            #expect(Set(initial.map(\.id)) == Set(alpha.terminals.map(\.id) + beta.terminals.map(\.id)))
            #expect(await facade.moreHistoryAvailable() == false)

            let directory = try HostServicePaths.managedCatalogueDirectory(
                namespace: hosts.fixture.namespace, build: alpha.record.key, base: hosts.base)
            let database = directory.appendingPathComponent("sessions.sqlite")
            let unavailable = directory.appendingPathComponent("sessions.sqlite.unavailable")
            try FileManager.default.moveItem(at: database, to: unavailable)

            // A failed open is not empty visible history and not exhaustion.
            // The healthy retired owner still contributes its rows.
            let degraded = await facade.sessions()
            #expect(degraded.count == 5)
            #expect(degraded.contains { $0.id == alpha.terminals[0].id })
            #expect(degraded.contains { $0.id == beta.terminals[0].id })
            #expect(await facade.availabilityProblem() != nil)
            #expect(await facade.moreHistoryAvailable())
            let summaries = await facade.runtimeSummaries()
            #expect(summaries.first { $0.runtime.key == alpha.record.key }?.problem != nil)
            #expect(summaries.first { $0.runtime.key == beta.record.key }?.problem == nil)

            // Restoring the read-only storage recovers the same facade; no
            // service start, restart or writer is involved.
            try FileManager.default.moveItem(at: unavailable, to: database)
            let recovered = await facade.sessions()
            #expect(recovered.count == 5)
            #expect(recovered.contains { $0.id == alpha.terminals[2].id })
            #expect(await facade.availabilityProblem() == nil)
            #expect(await facade.moreHistoryAvailable() == false)

            // A page decode failure after the store opens is also an owner-local
            // problem: the last valid page stays visible and exhaustion stays
            // unknown until a later successful read.
            let original = try firstCataloguePayload(at: database)
            try replaceSomeCataloguePayload(at: database, with: Data("{".utf8))
            let pageFault = await facade.sessions()
            #expect(pageFault.count == 5)
            #expect(pageFault.contains { $0.id == alpha.terminals[0].id })
            #expect(await facade.availabilityProblem() != nil)
            #expect(await facade.moreHistoryAvailable())
            let pageSummaries = await facade.runtimeSummaries()
            #expect(pageSummaries.first { $0.runtime.key == alpha.record.key }?.problem != nil)
            #expect(pageSummaries.first { $0.runtime.key == beta.record.key }?.problem == nil)

            try replaceSomeCataloguePayload(at: database, with: original)
            let afterPageFault = await facade.sessions()
            #expect(afterPageFault.count == 5)
            #expect(await facade.availabilityProblem() == nil)
            #expect(await facade.moreHistoryAvailable() == false)
            #expect(try beta.store.count() == 2)
        } catch {
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    // MARK: - Retired coordination hooks (review round 2)

    @Test func retiredPeerHookNeverConnectsAndKeepsHistoryReadable() async throws {
        let hosts = try FakeHosts()
        do {
            let retired = try await hosts.retiredCatalogue("a", count: 2)
            let facade = hosts.facade()
            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.peer(for: retired.record.key)
            }
            #expect(hosts.connectCount(retired.record.key) == 0)
            await facade.setAppearance(AppearanceFixture.first)
            #expect(hosts.connectCount(retired.record.key) == 0)
            #expect(await facade.sessions().count == 2)
            await facade.disconnect()
        } catch {
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    @Test func appearanceAfterRetirementSkipsThePreviouslyConnectedPeer() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let (record, peer) = try await hosts.addPeer("a", generation: generation)
            let facade = hosts.facade()
            // A ready build may already be connected for coordination without
            // being the active new-work target.
            _ = try await facade.peer(for: record.key)
            let connections = hosts.connectCount(record.key)
            #expect(connections == 1)
            await facade.setAppearance(AppearanceFixture.first)
            #expect(await peer.appearanceCallCount() == 1)

            try await hosts.retire(record, generation: generation)
            await facade.setAppearance(AppearanceFixture.second)
            #expect(await peer.appearanceCallCount() == 1)
            #expect(hosts.connectCount(record.key) == connections)
            await #expect(throws: TerminalHostError.self) {
                _ = try await facade.peer(for: record.key)
            }
            #expect(hosts.connectCount(record.key) == connections)
            #expect(await facade.runtimeInfo() == nil)
            #expect(await peer.wasDisconnected() == false)
            await facade.disconnect()
            #expect(await peer.disconnectCallCount() == 1)
            #expect(await peer.terminations.isEmpty)
        } catch {
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    // MARK: - Bounded merge final result (review round 2)

    @Test func exhaustedMergeRetriesCannotPublishAnOlderUnavailableProjection() async throws {
        let hosts = try FakeHosts()
        do {
            let generation = UUID()
            let firstRecord = SessionRecordID(), secondRecord = SessionRecordID()
            let sourceTerminal = TerminalSessionID(), secondTerminal = TerminalSessionID()
            let (a, peerA) = try await hosts.addPeer("a", generation: generation)
            let (b, peerB) = try await hosts.addPeer("b")
            try await hosts.activate(a)
            let sourceRoute = try await hosts.startedRoute(
                a, generation: generation, recordID: firstRecord, terminalID: sourceTerminal)
            _ = try await hosts.startedRoute(
                a, generation: generation, recordID: secondRecord, terminalID: secondTerminal)
            let target = TerminalSessionID()
            let moved = try await hosts.transfer(sourceRoute, target: b,
                                                 targetTerminalID: target)
            await peerB.setGeneration(moved.current.host.generation)

            let source = TerminalSession(
                id: sourceTerminal, title: "source", workingDirectory: "/tmp",
                harness: .shell, process: .running,
                createdAt: Date(timeIntervalSince1970: 1_000), recordID: firstRecord)
            let second = TerminalSession(
                id: secondTerminal, title: "second", workingDirectory: "/tmp",
                harness: .shell, process: .running,
                createdAt: Date(timeIntervalSince1970: 2_000), recordID: secondRecord)
            await peerA.setRows([source, second])
            await peerB.setRows([])
            let facade = hosts.facade()
            _ = await facade.sessions()
            let baseline = await peerB.sessionCallCount()

            let gates = (0..<8).map { _ in AsyncGate() }
            defer { for gate in gates { gate.open() } }
            await peerB.setSessionGateSequence(gates.map { Optional($0) })

            // One merge is superseded three times while its catalogue reads are
            // held. The fourth call is its bounded final computation.
            let owner = Task { await facade.sessions() }
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 1 })
            let superseder1 = Task { await facade.sessions() }
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 2 })
            gates[0].open()
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 3 })
            let superseder2 = Task { await facade.sessions() }
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 4 })
            gates[2].open()
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 5 })
            let superseder3 = Task { await facade.sessions() }
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 6 })
            gates[4].open()
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 7 })

            // A newer real target row commits while the older merge's final
            // computation is still waiting on its captured source catalogue.
            var targetRow = TerminalSession(
                id: target, title: "source", workingDirectory: "/tmp",
                harness: .shell, process: .running,
                createdAt: Date(timeIntervalSince1970: 3_000), recordID: firstRecord)
            targetRow.openCodeAttention = .init(
                bridgeID: UUID(), scopeGeneration: 1, complete: true,
                navigationAvailable: true, targets: [])
            await peerB.setRows([targetRow])
            let newest = Task { await facade.sessions() }
            #expect(await waitUntil { await peerB.sessionCallCount() == baseline + 8 })
            gates[7].open()
            let newestRows = await newest.value
            #expect(newestRows.first { $0.recordID == firstRecord }?.id == target)
            #expect(newestRows.first { $0.recordID == firstRecord }?.process.isLive == true)

            gates[6].open()
            let late = await owner.value
            #expect(late.first { $0.recordID == firstRecord }?.id == target)
            #expect(late.first { $0.recordID == firstRecord }?.process.isLive == true)
            #expect(late.first { $0.recordID == firstRecord }?.openCodeAttention != nil)
            #expect(late.first?.recordID == firstRecord)
            #expect(late.last?.recordID == secondRecord)

            let published = await facade.sessions()
            #expect(published.first { $0.recordID == firstRecord }?.id == target)
            #expect(published.first { $0.recordID == firstRecord }?.process.isLive == true)
            #expect(published.first?.recordID == firstRecord)
            #expect(published.first { $0.recordID == firstRecord }?.openCodeAttention != nil)

            gates[1].open(); gates[3].open(); gates[5].open()
            _ = await superseder1.value
            _ = await superseder2.value
            _ = await superseder3.value
        } catch {
            hosts.shutdown()
            throw error
        }
        hosts.shutdown()
    }

    /// Control administration addresses the requested owner generation, not
    /// the directory's active pointer. A retained/non-active owner still
    /// answers for itself, and a wrong generation is refused before any
    /// substituted owner can be used.
    @Test func remoteControlAdministrationUsesExactOwnerNotActivePointer() async throws {
        let hosts = try await FacadeFixture.make(ownerCount: 2)
        do {
            let active = hosts.owners[0], retained = hosts.owners[1]
            try await hosts.activate(active)
            try hosts.start(active)
            try hosts.start(retained)
            let facade = hosts.facade()
            let activeStatus = try await facade.remoteControlStatus(for: active.reference)
            #expect(activeStatus.owner == active.reference)
            let retainedStatus = try await facade.remoteControlStatus(for: retained.reference)
            #expect(retainedStatus.owner == retained.reference)
            #expect(retainedStatus.owner != activeStatus.owner)
            await #expect(throws: RemoteControlAccessError.self) {
                _ = try await facade.remoteControlStatus(for: HostReference(
                    hostID: retained.reference.hostID, generation: UUID()))
            }
            await facade.disconnect()
        } catch {
            await hosts.shutdown()
            throw error
        }
        await hosts.shutdown()
    }

    @Test func passiveLANStatusSendsNothingWhileOrdinaryWorkWaits() async throws {
        let hosts = try FakeHosts()
        defer { hosts.shutdown() }
        let (record, peer) = try await hosts.addPeer("a")
        try await hosts.activate(record)
        let facade = hosts.facade()
        await #expect(throws: DeviceAdministrationError.unavailable) {
            _ = try await facade.lanSharingStatusOfActiveConnectedOwner()
        }
        #expect(hosts.connectCount(record.key) == 0)
        _ = await facade.sessions()
        let gate = AsyncGate()
        await peer.setSessionGate(gate)
        let listing = Task { await facade.sessions() }
        defer { gate.open() }
        #expect(await waitUntil { gate.isWaiting() })

        await #expect(throws: DeviceAdministrationError.unavailable) {
            _ = try await facade.lanSharingStatusOfActiveConnectedOwner()
        }
        #expect(gate.isWaiting())
        gate.open()
        _ = await listing.value
        #expect(await facade.runtimeInfo()?.hostID == record.hostID)
        #expect(hosts.connectCount(record.key) == 1)
        await facade.disconnect()
    }

}
#endif
