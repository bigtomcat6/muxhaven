#if canImport(Darwin)
import Foundation
import CSQLite
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private struct ManagedFixture {
    let storage: URL
    let directoryRoot: HostDirectoryFixture
    let build: HostBuildKey
    let runtime: HostRuntimeRecord
    let directoryStore: HostDirectoryStore
    let store: SessionStore
    let local: LocalTerminalHost
    let generation: UUID
    let policy: ManagedHostPolicy
    let host: PersistentTerminalHost
    let paths: HostServicePaths

    static func make(active: Bool = true, namespace: String = HostDeploymentNamespace.production) async throws -> Self {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-db-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fixture = try HostDirectoryFixture(namespace: namespace)
        let store = try SessionStore(directory: storage, managed: true)
        let build = try fixture.key()
        let runtime = fixture.runtime(key: build, hostID: store.hostID)
        let directoryStore = try fixture.store()
        try await directoryStore.register(runtime)
        if active {
            try await directoryStore.activate(build, order: fixture.order(), expectedRevision: 0, explicit: true)
        }
        let generation = UUID()
        let policy = ManagedHostPolicy(directory: directoryStore, build: build,
                                       reference: HostReference(hostID: store.hostID, generation: generation))
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let host = try PersistentTerminalHost(local: local, store: store, generation: generation, policy: policy)
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString,
                                         base: URL(fileURLWithPath: "/private/tmp"))
        return Self(storage: storage, directoryRoot: fixture, build: build, runtime: runtime,
                    directoryStore: directoryStore, store: store, local: local,
                    generation: generation, policy: policy, host: host, paths: paths)
    }

    func activateSecondRuntime() async throws -> HostRuntimeRecord {
        let key = try directoryRoot.key()
        let runtime = directoryRoot.runtime(key: key)
        try await directoryStore.register(runtime)
        let revision = try await directoryStore.snapshot().revision
        try await directoryStore.activate(key, order: directoryRoot.order(major: 0, minor: 2, patch: 0, build: 1),
                                          expectedRevision: revision, explicit: true)
        return runtime
    }

    func shutdown() async {
        await host.shutdown()
        directoryRoot.remove()
        try? FileManager.default.removeItem(at: storage)
    }

    var spec: TerminalLaunchSpec {
        TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
                           title: "managed fixture", harness: .shell)
    }
}

private func sqliteVersion(_ url: URL) throws -> Int64 {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else { throw SessionStoreError.unavailable }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
          let statement else { throw SessionStoreError.unavailable }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { throw SessionStoreError.unavailable }
    return sqlite3_column_int64(statement, 0)
}

private func executeSQLite(_ url: URL, _ sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else { throw SessionStoreError.unavailable }
    defer { sqlite3_close(database) }
    var message: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
        sqlite3_free(message)
        throw SessionStoreError.invalidRecord
    }
}

private func sqliteStrings(_ url: URL, _ sql: String) throws -> [String] {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
          let database else { throw SessionStoreError.unavailable }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else { throw SessionStoreError.unavailable }
    defer { sqlite3_finalize(statement) }
    var values: [String] = []
    while true {
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return values }
        guard status == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else {
            throw SessionStoreError.unavailable
        }
        values.append(String(cString: bytes))
    }
}

private func directoryFiles(_ url: URL) throws -> [String: Data] {
    let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
    return try Dictionary(uniqueKeysWithValues: names.map {
        ($0, try Data(contentsOf: url.appendingPathComponent($0)))
    })
}

private func privateDirectory(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(prefix + "-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

private func seedLegacyCatalogue(_ storage: URL) throws -> SessionRecordID {
    let legacy = try SessionStore(directory: storage)
    let record = RetainedSession(generation: UUID(),
                                 terminal: TerminalSession(title: "legacy", workingDirectory: "/tmp",
                                                           harness: .shell, process: .exited(code: 0)))
    try legacy.save(record)
    return record.id
}

/// Remove WAL sidecars before a rejection test so an exact before/after byte and
/// file-set comparison proves the managed preflight performed no configuration
/// or schema write. The production database remains a normal rollback-journal
/// SQLite catalogue; only the sidecar representation changes.
private func normalizeCatalogueJournal(_ storage: URL) throws {
    let database = storage.appendingPathComponent("sessions.sqlite")
    try executeSQLite(database, "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;")
    for suffix in ["-wal", "-shm"] {
        try? FileManager.default.removeItem(at: storage.appendingPathComponent("sessions.sqlite" + suffix))
    }
}

private func replaceRecordsDefinition(_ storage: URL, definition: String) throws {
    try executeSQLite(storage.appendingPathComponent("sessions.sqlite"), """
        BEGIN IMMEDIATE;
        DELETE FROM records;
        DROP INDEX records_updated;
        ALTER TABLE records RENAME TO records_legacy;
        \(definition);
        INSERT INTO records (id, terminal, active, generation, updated, payload)
            SELECT id, terminal, active, generation, updated, payload FROM records_legacy;
        DROP TABLE records_legacy;
        CREATE INDEX records_updated ON records(updated DESC, id);
        COMMIT;
        """)
}

private func byteHash(_ url: URL) throws -> UInt64 {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in try Data(contentsOf: url) {
        hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
    }
    return hash
}

private func expectManagedCatalogueRejected(_ storage: URL, namespace: String? = nil) throws {
    let database = storage.appendingPathComponent("sessions.sqlite")
    let files = try directoryFiles(storage)
    let version = try sqliteVersion(database)
    let columns = try sqliteStrings(database, "SELECT name FROM pragma_table_info('records')")
    let hash = try byteHash(database)
    #expect(throws: SessionStoreError.incompatibleSchema) {
        _ = try SessionStore(directory: storage, managed: true, namespace: namespace)
    }
    #expect(try sqliteVersion(database) == version)
    #expect(try sqliteStrings(database, "SELECT name FROM pragma_table_info('records')") == columns)
    #expect(try byteHash(database) == hash)
    #expect(try directoryFiles(storage) == files)
}

private func isFailure(_ response: HostResponse) -> Bool {
    if case .failure = response.body { return true }
    return false
}

private actor FinalizationGate {
    private var blockedID: TerminalSessionID?
    private var holdsAll = true
    private var released = false
    private var entered: Set<TerminalSessionID> = []

    func wait(_ id: TerminalSessionID) async {
        entered.insert(id)
        while holdsAll && !released { try? await Task.sleep(for: .milliseconds(2)) }
        guard id == blockedID, !released else { return }
        while !released { try? await Task.sleep(for: .milliseconds(2)) }
    }

    func hold(_ id: TerminalSessionID) {
        blockedID = id
        holdsAll = false
    }

    func hasEntered(_ id: TerminalSessionID) -> Bool { entered.contains(id) }
    func release() { released = true }
}

private actor PublicationGate {
    private var released = false

    func wait() async {
        while !released { try? await Task.sleep(for: .milliseconds(2)) }
    }

    func release() { released = true }
}

private func waitUntil(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// The owner records the catalogue operation end before it awaits the directory
/// outcome, so an ended operation does not yet imply an ended allocation.
private func allocationEnded(_ operation: UUID, in fixture: ManagedFixture) async -> Bool {
    (try? await fixture.directoryStore.allocation(id: operation))?.outcome == .ended
}

private func waitForStartedTerminal(_ operation: UUID, store: SessionStore) async -> TerminalSessionID? {
    for _ in 0..<500 {
        if let current = try? store.operation(id: operation), current.state == .started {
            return current.terminalID
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return try? store.operation(id: operation)?.terminalID
}

/// Drives the real LocalTerminalHost ended-record retention path with owned
/// processes. The target is the managed PTY whose finalization is delayed.
private func evictFromRuntimeCache(_ target: TerminalSessionID, local: LocalTerminalHost) async -> Bool {
    let spec = TerminalLaunchSpec(executable: "/usr/bin/true", workingDirectory: "/tmp",
                                  title: "retention pressure", harness: .shell)
    for _ in 0..<(TerminalLimits.retainedEndedRecords + 1) {
        let id = TerminalSessionID()
        do { _ = try await local.create(spec, id: id) }
        catch { return false }
        _ = await waitUntil {
            await local.sessions().first(where: { $0.id == id })?.process.isLive == false
        }
    }
    return await waitUntil { !(await local.sessions().contains { $0.id == target }) }
}

private func expectManagedAttemptEndReleasesCapacity(_ fixture: ManagedFixture,
                                                     terminalID: TerminalSessionID,
                                                     recordID: SessionRecordID) async throws {
    let route = try #require(try await fixture.directoryStore.route(recordID))
    #expect(route.current.terminalID == terminalID)
    #expect(route.current.host.hostID == fixture.runtime.hostID)

    try await fixture.host.mutateMetadata(terminalID, mutation: .rename("evicted but ended"))
    #expect(try fixture.store.record(terminalID: terminalID)?.terminal.metadata?.customName
        == "evicted but ended")

    let revision = try await fixture.directoryStore.snapshot().revision
    for _ in 0..<32 {
        try await fixture.directoryStore.reserveCreate(HostAllocation(
            id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
            build: fixture.build, activationRevision: revision))
    }
    await #expect(throws: HostLifecycleIssue.self) {
        try await fixture.directoryStore.reserveCreate(HostAllocation(
            id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
            build: fixture.build, activationRevision: revision))
    }

    try await fixture.host.forget(terminalID)
    #expect(try fixture.store.record(terminalID: terminalID) == nil)
}

@Suite(.timeLimit(.minutes(2)))
struct ManagedHostPolicyTests {
    @Test func replacementPolicyBindsBuildAndExecutingGenerationBeforeReservation() async throws {
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (store, runtime) = try await f.activeStore()
        let (route, _) = try await f.startedRoute(store: store, runtime: runtime)
        try await store.publishExecutingGeneration(route.current.host, build: runtime.key)
        let request = try f.surfaceRequest(route: route, build: runtime.key)
        let stale = ManagedHostPolicy(directory: store, build: runtime.key,
            reference: HostReference(hostID: runtime.hostID, generation: UUID()))
        await #expect(throws: (any Error).self) { try await stale.reserveSurfaceReplacement(request) }
        #expect(try await store.capacityCount() == 1)
        let owner = ManagedHostPolicy(directory: store, build: runtime.key, reference: route.current.host)
        let reserved = try await owner.reserveSurfaceReplacement(request)
        #expect(reserved.phase == .reserved)
        try await owner.abortSurfaceReplacement(request, cleanup: .notStarted)
        #expect(try await store.capacityCount() == 1)
        #expect(try await owner.surfaceReplacement(request.id)?.phase == .aborted)
    }
    @Test func managedHelloAdvertisesLifecycleAndTransferRevisions() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let info = try #require(await fixture.host.runtimeInfo())
        #expect(info.hostLifecycleRevision == 1)
        #expect(info.recordTransferRevision == 1)
        #expect(info.maintenanceRevision == 1)
        #expect(info.supportsMaintenance)
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        let channel = try HostRPCChannel(paths: fixture.paths)
        defer { channel.close(); server.stop() }
        let response = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        guard case .hello(let hello) = response.body else {
            Issue.record("The managed Host did not answer the handshake"); return
        }
        #expect(hello.hostLifecycleRevision == 1)
        #expect(hello.recordTransferRevision == 1)
        #expect(hello.maintenanceRevision == 1)
        #expect(hello.supportsMaintenance)

        let plainStorage = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-plain-db-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: plainStorage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: plainStorage) }
        let plain = try PersistentTerminalHost(local: LocalTerminalHost(),
                                               store: SessionStore(directory: plainStorage))
        #expect(await plain.runtimeInfo()?.hostLifecycleRevision == nil)
        #expect(await plain.runtimeInfo()?.recordTransferRevision == nil)
        #expect(await plain.runtimeInfo()?.maintenanceRevision == nil)
        #expect(await plain.runtimeInfo()?.supportsMaintenance == false)
        await plain.shutdown()
    }

    @Test func readyRegistrationHandshakesButCannotAllocateBeforeActivation() async throws {
        let fixture = try await ManagedFixture.make(active: false)
        defer { Task { await fixture.shutdown() } }
        await #expect(throws: TerminalHostError.self) {
            _ = try await fixture.host.create(fixture.spec, operationID: UUID())
        }
        #expect(await fixture.local.sessions().isEmpty)
        let revision = try await fixture.directoryStore.snapshot().revision
        try await fixture.directoryStore.activate(fixture.build, order: fixture.directoryRoot.order(),
                                                  expectedRevision: revision, explicit: true)
        let created = try await fixture.host.create(fixture.spec, operationID: UUID())
        #expect(await fixture.local.sessions().map(\.id) == [created.id])
        try await fixture.host.terminateForQuit([created.id])
    }

    @Test func staleGenerationRequestIsRejectedBeforeLaunch() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        let channel = try HostRPCChannel(paths: fixture.paths)
        defer { channel.close(); server.stop() }
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let response = try await channel.request(HostRequest(generation: UUID(), operation: .create(fixture.spec)))
        #expect(isFailure(response))
        #expect(await fixture.local.sessions().isEmpty)
    }

    @Test func drainingHostRejectsLegacyCreateAndRecoverWithZeroNewPTYs() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let server = HostRPCServer(host: fixture.host, paths: fixture.paths)
        try server.start()
        let channel = try HostRPCChannel(paths: fixture.paths)
        defer { channel.close(); server.stop() }
        _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let first = try await channel.request(HostRequest(generation: fixture.host.generation,
                                                          operation: .create(fixture.spec)))
        guard case .session(let created) = first.body else {
            Issue.record("The active managed Host did not create its fixture terminal"); return
        }
        _ = try await channel.request(HostRequest(generation: fixture.host.generation,
                                                  operation: .terminate(created.id)))
        let before = Set(await fixture.local.sessions().map(\.id))
        let second = try await fixture.activateSecondRuntime()
        #expect(second.hostID != fixture.runtime.hostID)

        let create = try await channel.request(HostRequest(generation: fixture.host.generation,
                                                           operation: .create(fixture.spec)))
        guard case .failure(let createError) = create.body,
              case .launchFailed(let createReason) = createError else {
            Issue.record("A draining managed Host returned an unexpected create error"); return
        }
        #expect(createReason == HostLifecycleIssue.unavailable.rawValue)
        let recover = try await channel.request(HostRequest(generation: fixture.host.generation,
                                                            operation: .recover(created.id, nil, nil, false)))
        guard case .failure(let recoverError) = recover.body,
              case .launchFailed(let recoverReason) = recoverError else {
            Issue.record("A draining managed Host returned an unexpected recover error"); return
        }
        #expect(recoverReason == HostLifecycleIssue.unavailable.rawValue)
        #expect(Set(await fixture.local.sessions().map(\.id)) == before)
    }

    @Test func activationRaceHasOneOwner() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let operation = UUID()
        async let allocation = fixture.host.create(fixture.spec, operationID: operation)
        async let activation: HostRuntimeRecord = fixture.activateSecondRuntime()
        let created: TerminalSession?
        do { created = try await allocation }
        catch { created = nil }
        _ = try await activation
        let sessions = await fixture.local.sessions()
        #expect(sessions.count == (created == nil ? 0 : 1))
        if let created {
            let route = try #require(try await fixture.directoryStore.route(created.recordID ?? SessionRecordID()))
            #expect(route.current.host.hostID == fixture.runtime.hostID)
            #expect(route.current.terminalID == created.id)
        }
        let before = sessions.count
        await #expect(throws: TerminalHostError.self) {
            _ = try await fixture.host.create(fixture.spec, operationID: UUID())
        }
        #expect(await fixture.local.sessions().count == before)
    }

    @Test func sameOperationRetryReturnsOneAttemptAndDifferentIntentFails() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let operation = UUID()
        #expect(try await fixture.directoryStore.allocation(id: operation) == nil)
        let first = try await fixture.host.create(fixture.spec, operationID: operation)
        let second = try await fixture.host.create(fixture.spec, operationID: operation)
        #expect(first.id == second.id)
        #expect(await fixture.local.sessions().count == 1)
        let saved = try #require(try fixture.store.operation(id: operation))
        #expect(saved.state == .started)
        #expect(saved.session?.id == first.id)
        let outcome = try #require(try await fixture.directoryStore.allocation(id: operation)?.outcome)
        guard case .started(let reference) = outcome else {
            Issue.record("The durable directory outcome was not started"); return
        }
        #expect(reference.terminalID == first.id)

        var changed = fixture.spec
        changed.title = "different intent"
        await #expect(throws: TerminalHostError.self) {
            _ = try await fixture.host.create(changed, operationID: operation)
        }
        #expect(await fixture.local.sessions().count == 1)
        try await fixture.host.terminateForQuit([first.id])
    }

    @Test func managedRecoveryWaitsForAcknowledgedRouteTransfer() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let created = try await fixture.host.create(fixture.spec, operationID: UUID())
        try await fixture.host.terminateForQuit([created.id])
        for _ in 0..<50 {
            if await fixture.local.sessions().allSatisfy({ !$0.process.isLive }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let before = Set(await fixture.local.sessions().map(\.id))
        do {
            _ = try await fixture.host.recover(created.id, configuration: nil, operationID: UUID())
            Issue.record("A managed Host recovered without an acknowledged route transfer")
        } catch TerminalHostError.launchFailed(let reason) {
            #expect(reason == HostLifecycleIssue.unsupported.rawValue)
        }
        #expect(Set(await fixture.local.sessions().map(\.id)) == before)
    }

    @Test func unresolvedRestartOperationIsNeverReplayed() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let operation = UUID()
        _ = try await fixture.policy.reserveCreate(recordID: recordID, terminalID: terminalID,
                                                   operationID: operation)
        _ = try fixture.store.beginOperation(id: operation, recordID: recordID, terminalID: terminalID,
                                             intent: try SessionStore.operationIntent(for: fixture.spec))
        await #expect(throws: TerminalHostError.self) {
            _ = try await fixture.host.create(fixture.spec, operationID: operation)
        }
        #expect(await fixture.local.sessions().isEmpty)
        #expect(try fixture.store.operation(id: operation)?.state == .reserved)
        let count = try await fixture.directoryStore.snapshot().revision
        _ = count
    }

    @Test func startedRestartOperationReturnsTheRecordedAttemptWithoutSpawn() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let operation = UUID()
        _ = try await fixture.policy.reserveCreate(recordID: recordID, terminalID: terminalID,
                                                   operationID: operation)
        _ = try fixture.store.beginOperation(id: operation, recordID: recordID, terminalID: terminalID,
                                             intent: try SessionStore.operationIntent(for: fixture.spec))
        var terminal = TerminalSession(id: terminalID, title: "saved", workingDirectory: "/tmp",
                                       harness: .shell, process: .exited(code: 0))
        terminal.recordID = recordID
        let record = RetainedSession(id: recordID, generation: fixture.generation, terminal: terminal)
        try fixture.store.save(record)
        try fixture.store.recordOperationOutcome(id: operation, state: .started, session: terminal)
        let oldAttempt = HostedTerminalReference(
            host: HostReference(hostID: fixture.runtime.hostID, generation: UUID()),
            terminalID: terminalID)
        try await fixture.directoryStore.recordAllocationOutcome(id: operation, outcome: .started(oldAttempt))
        try await fixture.directoryStore.commitRoute(
            HostRecordRoute(recordID: recordID, current: oldAttempt, revision: 1),
            operationID: operation)

        let returned = try await fixture.host.create(fixture.spec, operationID: operation)
        #expect(returned.id == terminalID)
        #expect(await fixture.local.sessions().isEmpty)
        #expect(await fixture.host.sessions().map(\.id) == [terminalID])
        #expect(try await fixture.directoryStore.route(recordID)?.current.host.generation == oldAttempt.host.generation)
    }

    @Test func restartStartedRepairUsesTheDurableAttemptGeneration() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let operation = UUID()
        _ = try await fixture.policy.reserveCreate(recordID: recordID, terminalID: terminalID,
                                                   operationID: operation)
        _ = try fixture.store.beginOperation(id: operation, recordID: recordID, terminalID: terminalID,
                                             intent: try SessionStore.operationIntent(for: fixture.spec))
        var terminal = TerminalSession(id: terminalID, title: "saved", workingDirectory: "/tmp",
                                       harness: .shell, process: .running)
        terminal.recordID = recordID
        let attemptGeneration = UUID()
        try fixture.store.save(RetainedSession(id: recordID, generation: attemptGeneration, terminal: terminal))
        try fixture.store.recordOperationOutcome(id: operation, state: .started, session: terminal)

        // Simulate a crash after the catalogue's started outcome and before the
        // directory acknowledged the process start. A new Host generation must
        // repair the old attempt, not rewrite it as its own generation.
        let restartGeneration = UUID()
        let restartedPolicy = ManagedHostPolicy(
            directory: fixture.directoryStore, build: fixture.build,
            reference: HostReference(hostID: fixture.store.hostID, generation: restartGeneration))
        let restarted = try PersistentTerminalHost(local: fixture.local, store: fixture.store,
                                                   generation: restartGeneration, policy: restartedPolicy)
        let returned = try await restarted.create(fixture.spec, operationID: operation)
        let route = try #require(try await fixture.directoryStore.route(recordID))
        #expect(returned.id == terminalID)
        #expect(route.current.host.hostID == fixture.runtime.hostID)
        #expect(route.current.host.generation == attemptGeneration)
        #expect(route.current.host.generation != restartGeneration)
        #expect(await fixture.local.sessions().isEmpty)
        await restarted.shutdown()
    }

    @Test func immediateExitCannotOrphanTheInitialManagedRoute() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let operation = UUID()
        // Pause after the durable started outcome and before the first route
        // commit. The real process-exit observer must wait for that publication.
        await fixture.host.setManagedInitialPublicationBarrierForTesting { [local = fixture.local] in
            for _ in 0..<200 {
                if await local.sessions().allSatisfy({ !$0.process.isLive }) { break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        var spec = fixture.spec
        spec.executable = "/bin/sh"
        spec.arguments = ["-c", "exit 0"]
        let created = try await fixture.host.create(spec, operationID: operation)
        await fixture.host.setManagedInitialPublicationBarrierForTesting(nil)
        let recordID = try #require(created.recordID)
        let route = try #require(try await fixture.directoryStore.route(recordID))
        #expect(route.current.terminalID == created.id)
        #expect(route.current.host.hostID == fixture.runtime.hostID)

        for _ in 0..<300 {
            let saved = try fixture.store.operation(id: operation)
            let outcome = try await fixture.directoryStore.allocation(id: operation)?.outcome
            if saved?.state == .ended, outcome == .ended { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try fixture.store.operation(id: operation)?.state == .ended)
        #expect(try await fixture.directoryStore.allocation(id: operation)?.outcome == .ended)

        // The published route still authorizes metadata and forget for the
        // immediately exited record.
        try await fixture.host.mutateMetadata(created.id, mutation: .rename("exited"))
        #expect(try fixture.store.record(terminalID: created.id)?.terminal.metadata?.customName == "exited")

        // The acknowledged end released the global capacity slot.
        let revision = try await fixture.directoryStore.snapshot().revision
        for _ in 0..<32 {
            try await fixture.directoryStore.reserveCreate(HostAllocation(
                id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
                build: fixture.build, activationRevision: revision))
        }
        await #expect(throws: HostLifecycleIssue.self) {
            try await fixture.directoryStore.reserveCreate(HostAllocation(
                id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
                build: fixture.build, activationRevision: revision))
        }

        try await fixture.host.forget(created.id)
        #expect(try fixture.store.record(terminalID: created.id) == nil)
    }

    @Test func evictionBeforeInitialManagedRouteStillCommitsAndEnds() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let finalization = FinalizationGate(), publication = PublicationGate()
        await fixture.host.setManagedFinalizationBarrierForTesting { id in await finalization.wait(id) }
        await fixture.host.setManagedInitialPublicationBarrierForTesting { await publication.wait() }
        defer { Task { await finalization.release(); await publication.release() } }

        let operation = UUID()
        var spec = fixture.spec
        spec.executable = "/bin/sh"
        spec.arguments = ["-c", "exit 0"]
        let create = Task { try await fixture.host.create(spec, operationID: operation) }
        let terminalID = try #require(await waitForStartedTerminal(operation, store: fixture.store))
        await finalization.hold(terminalID)
        #expect(await waitUntil { await finalization.hasEntered(terminalID) })
        #expect(await waitUntil {
            (try? fixture.store.record(terminalID: terminalID)?.terminal.process.isLive) == false
        })

        // The real runtime must evict the ended record before the delayed
        // finalization callback runs; the initial route is still unpublished.
        #expect(await evictFromRuntimeCache(terminalID, local: fixture.local))
        #expect(!(await fixture.local.sessions().contains { $0.id == terminalID }))
        #expect(await fixture.local.sessions().count == TerminalLimits.retainedEndedRecords)
        #expect(await waitUntil { !(await fixture.host.retainedTerminalIDsForTesting().contains(terminalID)) })
        await finalization.release()
        #expect(await waitUntil {
            await fixture.host.deferredFinalizationIDsForTesting().contains(terminalID)
        })
        await publication.release()

        let created = try await create.value
        #expect(created.id == terminalID)
        let recordID = try #require(created.recordID)
        #expect(await waitUntil {
            (try? fixture.store.operation(id: operation)?.state) == .ended
        })
        #expect(await waitUntil { await allocationEnded(operation, in: fixture) })
        try await expectManagedAttemptEndReleasesCapacity(fixture, terminalID: terminalID,
                                                          recordID: recordID)
        await fixture.host.setManagedFinalizationBarrierForTesting(nil)
        await fixture.host.setManagedInitialPublicationBarrierForTesting(nil)
    }

    @Test func evictionAfterInitialManagedRouteStillEnds() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let finalization = FinalizationGate()
        await fixture.host.setManagedFinalizationBarrierForTesting { id in await finalization.wait(id) }
        defer { Task { await finalization.release() } }

        let operation = UUID()
        var spec = fixture.spec
        spec.executable = "/bin/sh"
        spec.arguments = ["-c", "exit 0"]
        let created = try await fixture.host.create(spec, operationID: operation)
        let recordID = try #require(created.recordID)
        await finalization.hold(created.id)
        #expect(await waitUntil { await finalization.hasEntered(created.id) })
        #expect(await waitUntil {
            (try? fixture.store.record(terminalID: created.id)?.terminal.process.isLive) == false
        })
        let route = try #require(try await fixture.directoryStore.route(recordID))
        #expect(route.current.terminalID == created.id)

        // The route is already published. Evict the known cache entry through
        // the real runtime retention policy, then let finalization continue.
        #expect(await evictFromRuntimeCache(created.id, local: fixture.local))
        #expect(!(await fixture.local.sessions().contains { $0.id == created.id }))
        #expect(await fixture.local.sessions().count == TerminalLimits.retainedEndedRecords)
        #expect(await waitUntil {
            !(await fixture.host.retainedTerminalIDsForTesting().contains(created.id))
        })
        await finalization.release()
        #expect(await waitUntil {
            (try? fixture.store.operation(id: operation)?.state) == .ended
        })
        #expect(await waitUntil { await allocationEnded(operation, in: fixture) })
        try await expectManagedAttemptEndReleasesCapacity(fixture, terminalID: created.id,
                                                          recordID: recordID)
        await fixture.host.setManagedFinalizationBarrierForTesting(nil)
    }

    @Test func maintenanceAdmissionIsRecheckedInsideCreateReservation() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let revision = try await fixture.directoryStore.snapshot().revision
        try await fixture.policy.requireAllocation()
        try fixture.directoryRoot.executeSQL(
            "UPDATE directory SET maintenance_id = '\(UUID().uuidString)' WHERE id = 1")
        let allocation = HostAllocation(id: UUID(), recordID: SessionRecordID(),
                                        terminalID: TerminalSessionID(), build: fixture.build,
                                        activationRevision: revision)
        do {
            try await fixture.directoryStore.reserveCreate(allocation)
            Issue.record("A maintenance gate written after the policy snapshot admitted a reservation")
        } catch HostLifecycleIssue.unavailable {
        } catch {
            Issue.record("The reservation failed with an unexpected error: \(error)")
        }
        #expect(try await fixture.directoryStore.allocation(id: allocation.id) == nil)
    }

    @Test func metadataMutationReloadsTheRecordAfterOwnershipValidation() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let created = try await fixture.host.create(fixture.spec, operationID: UUID())
        await fixture.host.setManagedMutationValidationBarrierForTesting { [store = fixture.store] in
            guard var latest = try? store.record(terminalID: created.id) else { return }
            var status = TerminalStatusTracker().current
            status.agent = .working
            status.attentionSequence += 1
            latest.terminal.activity = HarnessActivity(harness: .shell, capabilities: [.started],
                                                        status: status)
            latest.terminal.metadata?.read = ReadState(unreadSince: Date(timeIntervalSince1970: 900))
            latest.revision += 1
            try? store.save(latest)
        }
        try await fixture.host.mutateMetadata(created.id, mutation: .rename("kept"))
        await fixture.host.setManagedMutationValidationBarrierForTesting(nil)
        let saved = try #require(try fixture.store.record(terminalID: created.id))
        #expect(saved.terminal.metadata?.customName == "kept")
        #expect(saved.terminal.activity?.status.agent == .working)
        #expect(saved.terminal.metadata?.read.unreadSince != nil)
        try await fixture.host.terminateForQuit([created.id])
    }

    @Test func maintenanceAndCapacityFailBeforeLaunch() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        try fixture.directoryRoot.executeSQL(
            "UPDATE directory SET maintenance_id = '\(UUID().uuidString)' WHERE id = 1")
        await #expect(throws: TerminalHostError.self) {
            _ = try await fixture.host.create(fixture.spec, operationID: UUID())
        }
        #expect(await fixture.local.sessions().isEmpty)
        try fixture.directoryRoot.executeSQL("UPDATE directory SET maintenance_id = NULL WHERE id = 1")

        let revision = try await fixture.directoryStore.snapshot().revision
        for _ in 0..<32 {
            try await fixture.directoryStore.reserveCreate(HostAllocation(
                id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
                build: fixture.build, activationRevision: revision))
        }
        await #expect(throws: TerminalHostError.self) {
            _ = try await fixture.host.create(fixture.spec, operationID: UUID())
        }
        #expect(await fixture.local.sessions().isEmpty)
    }

    @Test func foreignRuntimeIdentityFailsBeforeLaunch() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let foreign = ManagedHostPolicy(directory: fixture.directoryStore, build: fixture.build,
                                        reference: HostReference(hostID: UUID(), generation: UUID()))
        await #expect(throws: TerminalHostError.self) {
            _ = try await foreign.reserveCreate(recordID: SessionRecordID(), terminalID: TerminalSessionID(),
                                                operationID: UUID())
        }
    }

    enum RemoteAttachAdmissionChange: CaseIterable, Sendable {
        case transferred, missingRecord, staleRecord, wrongRouteGeneration, removedTerminal
    }

    @Test(arguments: RemoteAttachAdmissionChange.allCases)
    func remotePassiveAttachRevalidatesManagedOwnerAfterPassiveAllocation(change: RemoteAttachAdmissionChange) async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let created = try await fixture.host.create(fixture.spec, operationID: UUID())
        let recordID = try #require(created.recordID)
        if change == .missingRecord || change == .removedTerminal {
            try await fixture.host.terminateForQuit([created.id])
        }
        let terminal = try #require(try await fixture.local.remoteControlTerminal(created.id) as? HostedTerminal)
        let pending = Mutex<TerminalAttachment?>(nil)
        await fixture.host.setManagedRemoteAttachBarrierForTesting { attachment in
            #expect(terminal.withStateForTesting { $0.attachments[attachment.id]?.passive == true })
            switch change {
            case .transferred, .removedTerminal:
                try fixture.store.markAttemptTransferred(recordID: recordID, terminalID: created.id,
                                                        host: fixture.policy.reference)
                if change == .removedTerminal { try await fixture.local.forget(created.id) }
            case .missingRecord:
                try fixture.store.remove(id: recordID)
            case .staleRecord:
                var record = try #require(try fixture.store.record(id: recordID))
                record.generation = UUID()
                try fixture.store.save(record)
            case .wrongRouteGeneration:
                try fixture.directoryRoot.executeSQL("""
                    UPDATE routes SET generation = '\(UUID())' WHERE record_id = '\(recordID.rawValue)'
                    """)
            }
            // Keep the stream alive so its termination callback cannot mask a missed detach.
            pending.withLock { $0 = attachment }
        }
        await #expect(throws: LANGatewayError.sessionUnavailable) {
            _ = try await fixture.host.attachRemote(created.id)
        }
        await fixture.host.setManagedRemoteAttachBarrierForTesting(nil)
        let attachment = try #require(pending.withLock { $0 })
        withExtendedLifetime(attachment) {
            #expect(terminal.withStateForTesting { $0.attachments[attachment.id] == nil })
        }
    }

    enum RemotePreviewAdmissionChange: CaseIterable, Sendable {
        case transferred, missingRecord, staleRecord, wrongRouteGeneration
    }

    @Test(arguments: RemotePreviewAdmissionChange.allCases)
    func remotePreviewRevalidatesExactAttemptAfterScreenCapture(change: RemotePreviewAdmissionChange) async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let created = try await fixture.host.create(fixture.spec, operationID: UUID())
        let recordID = try #require(created.recordID)
        // The preview must succeed when the durable attempt is unchanged.
        let validLines = try await fixture.host.previewRemote(created.id, lines: 2)
        #expect(validLines.count <= 2)
        // A live record cannot be removed through the ordinary store boundary;
        // an ended-and-retained attempt can, which is exactly the forgotten-record
        // state this post-capture recheck must refuse.
        if change == .missingRecord { try await fixture.host.terminateForQuit([created.id]) }
        // Now mutate the durable state mid-capture and confirm the post-read
        // recheck refuses to return content captured under a stale authority.
        await fixture.host.setManagedRemotePreviewBarrierForTesting {
            switch change {
            case .transferred:
                try fixture.store.markAttemptTransferred(recordID: recordID, terminalID: created.id,
                                                        host: fixture.policy.reference)
            case .missingRecord:
                try fixture.store.remove(id: recordID)
            case .staleRecord:
                var record = try #require(try fixture.store.record(id: recordID))
                record.generation = UUID()
                try fixture.store.save(record)
            case .wrongRouteGeneration:
                try fixture.directoryRoot.executeSQL("""
                    UPDATE routes SET generation = '\(UUID())' WHERE record_id = '\(recordID.rawValue)'
                    """)
            }
        }
        await #expect(throws: TerminalHostError.self) {
            _ = try await fixture.host.previewRemote(created.id, lines: 2)
        }
        await fixture.host.setManagedRemotePreviewBarrierForTesting(nil)
    }

    @Test func transferredAttemptRejectsSourceMutationAndForget() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let created = try await fixture.host.create(fixture.spec, operationID: UUID())
        let recordID = try #require(created.recordID)
        try await fixture.local.terminateForQuit([created.id])
        for _ in 0..<50 {
            if await fixture.host.sessions().first?.process.isLive == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try fixture.store.markAttemptTransferred(recordID: recordID, terminalID: created.id,
                                                 host: fixture.policy.reference)
        await #expect(throws: TerminalHostError.self) {
            try await fixture.host.mutateMetadata(created.id, mutation: .rename("source edit"))
        }
        await #expect(throws: TerminalHostError.self) {
            try await fixture.host.forget(created.id)
        }
        let saved = try #require(try fixture.store.record(id: recordID))
        #expect(saved.terminal.metadata?.customName == nil)
    }

    @Test func transferredRouteRejectsSourceMutationAndForget() async throws {
        let fixture = try await ManagedFixture.make()
        defer { Task { await fixture.shutdown() } }
        let created = try await fixture.host.create(fixture.spec, operationID: UUID())
        let recordID = try #require(created.recordID)
        try await fixture.local.terminateForQuit([created.id])
        for _ in 0..<50 {
            if await fixture.host.sessions().first?.process.isLive == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let target = try await fixture.activateSecondRuntime()
        let route = try #require(try await fixture.directoryStore.route(recordID))
        let plan = fixture.directoryRoot.upgradePlan(route: route, target: target.key)
        try await fixture.directoryStore.reserveUpgrade(plan)
        _ = try await fixture.directoryRoot.completeUpgrade(store: fixture.directoryStore, plan: plan,
                                                             targetRuntime: target)
        await #expect(throws: TerminalHostError.self) {
            try await fixture.host.mutateMetadata(created.id, mutation: .rename("source edit"))
        }
        await #expect(throws: TerminalHostError.self) {
            try await fixture.host.forget(created.id)
        }
        #expect(try fixture.store.record(id: recordID)?.terminal.metadata?.customName == nil)
    }

    @Test func managedMigrationRejectsMissingOrMalformedHostIdentityBeforeWriting() async throws {
        for mutation in ["DELETE FROM meta WHERE key='hostID'",
                         "UPDATE meta SET value='not-a-uuid' WHERE key='hostID'"] {
            let storage = try privateDirectory("MH-managed-identity")
            defer { try? FileManager.default.removeItem(at: storage) }
            _ = try seedLegacyCatalogue(storage)
            try normalizeCatalogueJournal(storage)
            try executeSQLite(storage.appendingPathComponent("sessions.sqlite"), mutation)
            try expectManagedCatalogueRejected(storage, namespace: HostDeploymentNamespace.production)
        }
    }

    @Test func managedMigrationRejectsForeignNamespaceBeforeWriting() async throws {
        let storage = try privateDirectory("MH-managed-namespace")
        defer { try? FileManager.default.removeItem(at: storage) }
        _ = try seedLegacyCatalogue(storage)
        do {
            let legacy = try SessionStore(directory: storage)
            try legacy.claimNamespace(HostDeploymentNamespace.development)
        }
        try normalizeCatalogueJournal(storage)
        try expectManagedCatalogueRejected(storage, namespace: HostDeploymentNamespace.production)
    }

    @Test func managedMigrationRejectsForeignConstraintsBeforeWriting() async throws {
        let storage = try privateDirectory("MH-managed-constraints")
        defer { try? FileManager.default.removeItem(at: storage) }
        _ = try seedLegacyCatalogue(storage)
        try normalizeCatalogueJournal(storage)
        let database = storage.appendingPathComponent("sessions.sqlite")
        try executeSQLite(database, """
            BEGIN IMMEDIATE;
            ALTER TABLE records RENAME TO records_legacy;
            CREATE TABLE records (
                id TEXT PRIMARY KEY,
                terminal TEXT NOT NULL,
                active INTEGER NOT NULL,
                generation TEXT NOT NULL,
                updated REAL NOT NULL,
                payload BLOB NOT NULL
            );
            INSERT INTO records SELECT id, terminal, active, generation, updated, payload FROM records_legacy;
            DROP TABLE records_legacy;
            CREATE INDEX records_updated ON records(updated DESC, id);
            COMMIT;
            """)
        try expectManagedCatalogueRejected(storage, namespace: HostDeploymentNamespace.production)
    }

    @Test func managedMigrationRejectsUnsupportedRecordDefinitionsBeforeWriting() async throws {
        let definitions: [(name: String, sql: String)] = [
            ("check", """
                CREATE TABLE records (
                    id TEXT PRIMARY KEY,
                    terminal TEXT NOT NULL UNIQUE,
                    active INTEGER NOT NULL,
                    generation TEXT NOT NULL,
                    updated REAL NOT NULL,
                    payload BLOB NOT NULL,
                    CHECK (active = 1)
                )
                """),
            ("strict", """
                CREATE TABLE records (
                    id TEXT PRIMARY KEY,
                    terminal TEXT NOT NULL UNIQUE,
                    active INTEGER NOT NULL,
                    generation TEXT NOT NULL,
                    updated REAL NOT NULL,
                    payload BLOB NOT NULL
                ) STRICT
                """),
            ("collation", """
                CREATE TABLE records (
                    id TEXT PRIMARY KEY,
                    terminal TEXT NOT NULL UNIQUE COLLATE NOCASE,
                    active INTEGER NOT NULL,
                    generation TEXT NOT NULL,
                    updated REAL NOT NULL,
                    payload BLOB NOT NULL
                )
                """),
        ]
        for definition in definitions {
            let storage = try privateDirectory("MH-managed-definition-" + definition.name)
            defer { try? FileManager.default.removeItem(at: storage) }
            _ = try seedLegacyCatalogue(storage)
            try normalizeCatalogueJournal(storage)
            try replaceRecordsDefinition(storage, definition: definition.sql)
            let database = storage.appendingPathComponent("sessions.sqlite")
            #expect(try sqliteVersion(database) == 1)
            #expect(try sqliteStrings(database, "SELECT name FROM pragma_table_info('records')")
                == ["id", "terminal", "active", "generation", "updated", "payload"])
            #expect(try sqliteStrings(database,
                "SELECT name FROM pragma_index_list('records') ORDER BY name")
                == ["records_updated", "sqlite_autoindex_records_1", "sqlite_autoindex_records_2"])
            #expect(try sqliteStrings(database, "SELECT count(*) FROM pragma_foreign_key_list('records')")
                == ["0"])
            try expectManagedCatalogueRejected(storage, namespace: HostDeploymentNamespace.production)
        }
    }

    @Test func managedSchemaRejectsMissingHostIdentityBeforeConfigurationWrites() async throws {
        let storage = try privateDirectory("MH-managed-schema2-identity")
        defer { try? FileManager.default.removeItem(at: storage) }
        do {
            let managed = try SessionStore(directory: storage, managed: true)
            try managed.claimNamespace(HostDeploymentNamespace.production)
        }
        try normalizeCatalogueJournal(storage)
        try executeSQLite(storage.appendingPathComponent("sessions.sqlite"),
                          "DELETE FROM meta WHERE key='hostID'")
        try expectManagedCatalogueRejected(storage, namespace: HostDeploymentNamespace.production)
    }

    @Test func managedCatalogueRejectsWritableMigrationButReadsValidatedHistoryAndRejectsSentinel() async throws {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-migrate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: storage) }
        var recordID: SessionRecordID?
        do {
            let legacy = try SessionStore(directory: storage)
            let record = RetainedSession(generation: UUID(),
                                         terminal: TerminalSession(title: "legacy", workingDirectory: "/tmp",
                                                                   harness: .shell, process: .exited(code: 0)))
            recordID = record.id
            try legacy.save(record)
        }
        #expect(throws: SessionStoreError.incompatibleSchema) { try SessionStore(directory: storage, managed: true) }
        let reader = try SessionStore(directory: storage, readOnly: true, managed: true)
        let persistedID = try #require(recordID)
        #expect(try reader.record(id: persistedID)?.terminal.title == "legacy")
        let database = storage.appendingPathComponent("sessions.sqlite")
        #expect(try sqliteVersion(database) == 1)
        #expect(try reader.upgradeContextRevision(recordID: persistedID) == 0)
        let retained = try #require(try reader.record(id: persistedID))
        #expect(throws: (any Error).self) { try reader.save(retained) }

        let sentinel = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-sentinel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: sentinel, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sentinel) }
        let sentinelDatabase = sentinel.appendingPathComponent("sessions.sqlite")
        try executeSQLite(sentinelDatabase, "PRAGMA user_version=2147483647")
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: sentinelDatabase.path)
        #expect(throws: SessionStoreError.incompatibleSchema) {
            _ = try SessionStore(directory: sentinel, managed: true)
        }
        #expect(try sqliteVersion(sentinelDatabase) == 2_147_483_647)
    }

    @Test func upgradeContextRevisionIgnoresHeartbeatsAndReadAcknowledgments() async throws {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-context-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = try SessionStore(directory: storage, managed: true)
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        launch.profile = .v1
        var terminal = TerminalSession(title: "OpenCode", workingDirectory: "/tmp/project", harness: .opencode,
                                       process: .exited(code: 0),
                                       openCodeConfiguration: OpenCodeConfigurationReference(name: "Original",
                                                                                             path: "/tmp/config.json"))
        terminal.openCodeResume = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-context"),
                                                        launch: launch,
                                                        configuration: terminal.openCodeConfiguration,
                                                        observedAt: Date(timeIntervalSince1970: 100))
        let record = RetainedSession(generation: UUID(), terminal: terminal)
        try store.save(record)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 0)

        var heartbeat = try #require(try store.record(id: record.id))
        heartbeat.terminal.lastActivityAt = Date(timeIntervalSince1970: 1_000)
        var status = TerminalStatusTracker().current
        status.attentionSequence += 1
        status.agent = .working
        heartbeat.terminal.activity = HarnessActivity(harness: .opencode, capabilities: [.started], status: status)
        heartbeat.terminal.metadata?.read = ReadState(unreadSince: Date(timeIntervalSince1970: 900))
        heartbeat.terminal.openCodeResume?.observedAt = Date(timeIntervalSince1970: 2_000)
        try store.save(heartbeat)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 0)

        var renamed = try #require(try store.record(id: record.id))
        renamed.terminal.metadata?.customName = "Reviewed"
        try store.save(renamed)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 1)

        var rooted = try #require(try store.record(id: record.id))
        rooted.terminal.workingDirectory = "/tmp/other"
        try store.save(rooted)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 2)

        var conversation = try #require(try store.record(id: record.id))
        conversation.terminal.openCodeResume?.sessionID = HarnessSessionID("ses-other")
        try store.save(conversation)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 3)

        var pinned = try #require(try store.record(id: record.id))
        pinned.terminal.metadata?.pinned = true
        try store.save(pinned)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 4)

        var grouped = try #require(try store.record(id: record.id))
        grouped.terminal.metadata?.group = .directory(path: "/tmp/group")
        try store.save(grouped)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 5)

        var configured = try #require(try store.record(id: record.id))
        configured.terminal.openCodeConfiguration = OpenCodeConfigurationReference(name: "Other", path: "/tmp/other.json")
        try store.save(configured)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 6)

        var harness = try #require(try store.record(id: record.id))
        harness.terminal.harness = .claudeCode
        try store.save(harness)
        #expect(try store.upgradeContextRevision(recordID: record.id) == 7)
    }

    @Test func transferredAttemptMarkersAreDurableAndConflictSafe() async throws {
        let storage = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-transfer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: storage) }
        let recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let host = HostReference(hostID: UUID(), generation: UUID())
        do {
            let store = try SessionStore(directory: storage, managed: true)
            #expect(try store.isAttemptTransferred(terminalID: terminalID) == false)
            try store.markAttemptTransferred(recordID: recordID, terminalID: terminalID, host: host)
            try store.markAttemptTransferred(recordID: recordID, terminalID: terminalID, host: host)
            #expect(try store.isAttemptTransferred(terminalID: terminalID))
        }
        let reopened = try SessionStore(directory: storage, managed: true)
        #expect(try reopened.isAttemptTransferred(terminalID: terminalID))
        #expect(throws: SessionStoreError.invalidRecord) {
            try reopened.markAttemptTransferred(recordID: recordID, terminalID: terminalID,
                                                host: HostReference(hostID: UUID(), generation: host.generation))
        }
    }

    @Test func managedHostDirectoryPathStaysInsideThePrivateNamespaceRoot() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-paths-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let key = try fixture.key()
        let root = try HostServicePaths.managedHostDirectory(namespace: HostDeploymentNamespace.production,
                                                             base: base)
        let catalogue = try HostServicePaths.managedCatalogueDirectory(namespace: HostDeploymentNamespace.production,
                                                                       build: key, base: base)
        #expect(catalogue.deletingLastPathComponent().deletingLastPathComponent() == root)
        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }
}
#endif
