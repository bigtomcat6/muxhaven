#if canImport(Darwin)
import Foundation
import Testing
import CSQLite
import MuxHavenCore
@testable import MuxHavenHost

private struct ProvenanceFixture {
    let root: HostDirectoryFixture
    let base: URL
    let catalogue: URL
    let store: SessionStore
    let directory: HostDirectoryStore
    let build: HostBuildKey
    let runtime: HostRuntimeRecord
    let route: HostRecordRoute
    let allocation: HostAllocation
    let generation: UUID

    static func make() async throws -> Self {
        let root = try HostDirectoryFixture()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-provenance-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        do {
            let build = try root.key()
            let catalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production,
                build: build, base: base)
            let store = try SessionStore(
                directory: catalogue, managed: true,
                namespace: HostDeploymentNamespace.production)
            let runtime = root.runtime(key: build, hostID: store.hostID)
            let directory = try root.store()
            try await directory.register(runtime)
            try await directory.activate(
                build, order: root.order(), expectedRevision: 0,
                explicit: true)
            let generation = UUID()
            let started = try await root.startedRoute(
                store: directory, runtime: runtime, generation: generation)
            return Self(root: root, base: base, catalogue: catalogue,
                        store: store, directory: directory, build: build,
                        runtime: runtime, route: started.route,
                        allocation: started.allocation, generation: generation)
        } catch {
            root.remove()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    func save(_ process: TerminalProcessState,
              retention: SessionRetentionReason? = nil) throws -> RetainedSession {
        let terminal = TerminalSession(
            id: route.current.terminalID, title: "provenance",
            workingDirectory: "/tmp", harness: .shell, process: process,
            recordID: route.recordID, retentionReason: retention)
        let record = RetainedSession(
            id: route.recordID, generation: generation, terminal: terminal)
        try store.save(record)
        return record
    }

    func clean() {
        root.remove()
        try? FileManager.default.removeItem(at: base)
    }
}

private func sqliteExecute(_ url: URL, _ sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                          nil) == SQLITE_OK, let database else {
        throw HostDirectoryFixtureError.sqlite("open")
    }
    defer { sqlite3_close(database) }
    var message: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
        let detail = message.map { String(cString: $0) } ?? "exec"
        sqlite3_free(message)
        throw HostDirectoryFixtureError.sqlite(detail)
    }
}

private func sqliteScalar(_ url: URL, _ sql: String) throws -> Int64 {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                          nil) == SQLITE_OK, let database else {
        throw HostDirectoryFixtureError.sqlite("open")
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else { throw HostDirectoryFixtureError.sqlite("prepare") }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw HostDirectoryFixtureError.sqlite("step")
    }
    return sqlite3_column_int64(statement, 0)
}

private func removeDatabaseSidecars(_ url: URL) {
    for suffix in ["-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: url.path + suffix)
    }
}

private func provenanceIssue(_ error: any Error) -> HostLifecycleIssue? {
    if let issue = error as? HostLifecycleIssue { return issue }
    guard case .launchFailed(let raw) = error as? TerminalHostError else {
        return nil
    }
    return HostLifecycleIssue(rawValue: raw)
}

private func throwsProvenanceIssue(_ issue: HostLifecycleIssue,
                                   _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch {
        return provenanceIssue(error) == issue
    }
}

/// Regression and coverage cases for historical end-proof laundering and the
/// old-writer layouts that an unreleased strict managed store must refuse
/// intact. The first three cases use only the production APIs available at the
/// reviewed base and failed behaviorally before the fix; the later cases
/// exercise the new owning intent boundary and are post-fix coverage, not RED.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ProcessEndProvenanceTests {
    @Test func oldManagedShapeWithoutProcessEndProvenanceIsRejectedIntact() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-managed-provenance-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let database = base.appendingPathComponent("sessions.sqlite")
        do {
            let store = try SessionStore(directory: base, managed: true)
            _ = try store.save(RetainedSession(
                generation: UUID(),
                terminal: TerminalSession(title: "legacy-exit", workingDirectory: "/tmp",
                                          harness: .shell, process: .exited(code: nil))))
        }
        // The reviewed managed shape has no durable observation row. Removing
        // the new owning table (a no-op before the fix) leaves the exact old
        // supported reader/writer layout.
        try sqliteExecute(database, """
            DROP TABLE IF EXISTS process_end_records;
            PRAGMA journal_mode=DELETE;
            """)
        removeDatabaseSidecars(database)
        let before = try Data(contentsOf: database)
        let version = try sqliteScalar(database, "PRAGMA user_version")

        #expect(throws: SessionStoreError.incompatibleSchema) {
            _ = try SessionStore(directory: base, managed: true)
        }
        #expect(try Data(contentsOf: database) == before)
        #expect(try sqliteScalar(database, "PRAGMA user_version") == version)
        #expect(!FileManager.default.fileExists(atPath: database.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: database.path + "-shm"))
    }

    @Test func weakExitWithCleanupAndGenericEndCannotPublishOrdinaryFact() async throws {
        let fixture = try await ProvenanceFixture.make()
        defer { fixture.clean() }
        _ = try fixture.save(.exited(code: nil), retention: .naturalExit)
        try fixture.store.recordAttemptCleanup(
            recordID: fixture.route.recordID,
            terminalID: fixture.route.current.terminalID,
            host: fixture.route.current.host, state: .confirmed)
        try await fixture.directory.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)

        let peers = MultiplexedTerminalHost(
            directory: fixture.directory, catalogueBase: fixture.base) { _ in
            throw HostLifecycleIssue.unavailable
        }
        let coordinator = HostRecordUpgradeCoordinator(
            directory: fixture.directory, peers: peers,
            catalogueBase: fixture.base)

        // A retained `.exited(nil)` from an older weak writer plus cleanup and
        // a generic directory end is not owner observation. The read-only
        // repair must refuse without creating a fact.
        #expect(await throwsProvenanceIssue(.recoveryUnavailable) {
            _ = try await coordinator.publishOrdinaryEndFact(
                recordID: fixture.route.recordID)
        })
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 0)
        #expect(try await fixture.directory.route(fixture.route.recordID)
                == fixture.route)
    }

    @Test func importedLegacyExitDoesNotMintObservedProof() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-import-proof-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try SessionStore(directory: base, managed: true)
        let generation = UUID()
        let terminal = TerminalSession(
            id: TerminalSessionID(), title: "imported", workingDirectory: "/tmp",
            harness: .shell, process: .exited(code: nil),
            retentionReason: .naturalExit)
        let record = RetainedSession(
            id: SessionRecordID(), generation: generation, terminal: terminal)
        let marker = SessionStore.LegacyImportMarker(
            adoptionID: UUID(), targetKey: "fixture",
            sourceDigest: "fixture", recordCount: 1, state: .pending)
        try store.importLegacy([record], marker: marker)

        #expect(try store.processEndRecord(
            recordID: record.id, terminalID: terminal.id,
            host: HostReference(hostID: store.hostID, generation: generation))
                == nil)
        #expect(try store.hasObservedProcessEnd(
            recordID: record.id, terminalID: terminal.id,
            host: HostReference(hostID: store.hostID, generation: generation))
                == false)
    }

    @Test func unmanagedTerminatingRecordReopensWithoutManagedProvenance() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-unmanaged-terminating-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let store = try SessionStore(directory: base)
        let generation = UUID()
        let recordID = SessionRecordID()
        let terminalID = TerminalSessionID()
        let terminal = TerminalSession(
            id: terminalID, title: "unmanaged terminating",
            workingDirectory: "/tmp", harness: .shell,
            process: .terminating, recordID: recordID,
            retentionReason: .userEnded)
        let record = RetainedSession(
            id: recordID, generation: generation, terminal: terminal)
        try store.save(record)

        let host = try PersistentTerminalHost(
            local: LocalTerminalHost(), store: store, generation: UUID())
        do {
            let restored = try #require(try store.record(id: recordID))
            #expect(restored.terminal.process == .interrupted)
            #expect(restored.terminal.retentionReason == .interrupted)
            #expect(restored.generation == generation)
            #expect(restored.terminal.id == terminalID)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    @Test func managedTerminatingRecordStillRetainsIntentOnReopen() async throws {
        let fixture = try await ProvenanceFixture.make()
        defer { fixture.clean() }
        _ = try fixture.save(.terminating, retention: .userEnded)
        let host = try PersistentTerminalHost(
            local: LocalTerminalHost(), store: fixture.store,
            generation: UUID())
        do {
            let restored = try #require(
                try fixture.store.record(id: fixture.route.recordID))
            #expect(restored.terminal.process == .interrupted)
            #expect(restored.generation == fixture.generation)
            let end = try #require(try fixture.store.processEndRecord(
                recordID: fixture.route.recordID,
                terminalID: fixture.route.current.terminalID,
                host: HostReference(hostID: fixture.store.hostID,
                                    generation: fixture.generation)))
            #expect(end.state == .intent)
        } catch {
            await host.shutdown()
            throw error
        }
        await host.shutdown()
    }

    // Post-fix shared-transaction coverage: these cases exercise the owning
    // intent boundary added by the fix rather than claiming pre-fix RED.
    @Test func terminatingIntentBlocksSharedRecoveryAndCommitBeforeRestart() async throws {
        let fixture = try await ProvenanceFixture.make()
        defer { fixture.clean() }
        _ = try fixture.save(.terminating, retention: .userEnded)
        let review = fixture.root.review(route: fixture.route, reason: .interrupted)
        // Reserve while the operation is still a legitimate recovery candidate;
        // the destructive intent arrives before ownership commit. The commit
        // transaction must still refuse to transfer the source charge.
        try await fixture.directory.reserveRecovery(review)
        try await fixture.directory.recordAttemptEndIntent(
            recordID: fixture.route.recordID,
            terminalID: fixture.route.current.terminalID,
            host: fixture.route.current.host)
        let target = HostedTerminalReference(
            host: HostReference(hostID: fixture.runtime.hostID, generation: UUID()),
            terminalID: TerminalSessionID())
        let successor = HostRecordRoute(
            recordID: fixture.route.recordID, current: target,
            revision: fixture.route.revision + 1)

        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.directory.commitRoute(
                successor, operationID: review.id)
        }
        #expect(try await fixture.directory.route(fixture.route.recordID)
                == fixture.route)
        #expect(try fixture.root.scalarSQL("""
            SELECT counted FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 1)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM reviews") == 1)
    }

    @Test func genericEndAndForeignOwnerAssertionCannotResolveUnknownIntent() async throws {
        let fixture = try await ProvenanceFixture.make()
        defer { fixture.clean() }
        _ = try fixture.save(.terminating, retention: .userEnded)
        try await fixture.directory.recordAttemptEndIntent(
            recordID: fixture.route.recordID,
            terminalID: fixture.route.current.terminalID,
            host: fixture.route.current.host)

        // A generic end, and an assertion whose owner generation does not match
        // the original attempt, must leave the charge, operation and intent
        // untouched. Only the exact durable observation may resolve it.
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.directory.recordAllocationOutcome(
                id: fixture.allocation.id, outcome: .ended)
        }
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.directory.recordOwnerObservedProcessEnd(
                HostOwnerObservedProcessEnd(
                    recordID: fixture.route.recordID,
                    operationID: fixture.allocation.id,
                    terminal: HostedTerminalReference(
                        host: HostReference(
                            hostID: fixture.route.current.host.hostID,
                            generation: UUID()),
                        terminalID: fixture.route.current.terminalID)))
        }
        #expect(try fixture.root.scalarSQL("""
            SELECT counted FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 1)
        #expect(try fixture.root.scalarSQL("""
            SELECT count(*) FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)' AND state = 'live'
            """) == 1)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM attempt_end_intents") == 1)
        #expect(try await fixture.directory.route(fixture.route.recordID)
                == fixture.route)

        try await fixture.directory.recordOwnerObservedProcessEnd(
            HostOwnerObservedProcessEnd(
                recordID: fixture.route.recordID,
                operationID: fixture.allocation.id,
                terminal: fixture.route.current))
        #expect(try fixture.root.scalarSQL("""
            SELECT counted FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 0)
        #expect(try fixture.root.scalarSQL("""
            SELECT count(*) FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)' AND state = 'ended'
            """) == 1)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM attempt_end_intents") == 0)
        #expect(try await fixture.directory.route(fixture.route.recordID)
                == fixture.route)
    }

    @Test func genericEndCannotResolveDestructiveIntentOrReleaseCharge() async throws {
        let fixture = try await ProvenanceFixture.make()
        defer { fixture.clean() }
        _ = try fixture.save(.terminating, retention: .userEnded)
        try await fixture.directory.recordAttemptEndIntent(
            recordID: fixture.route.recordID,
            terminalID: fixture.route.current.terminalID,
            host: fixture.route.current.host)

        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.directory.recordAllocationOutcome(
                id: fixture.allocation.id, outcome: .ended)
        }
        #expect(try fixture.root.scalarSQL("""
            SELECT counted FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 1)
        #expect(try fixture.root.scalarSQL("""
            SELECT count(*) FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)' AND state = 'live'
            """) == 1)
        #expect(try fixture.root.scalarSQL(
            "SELECT count(*) FROM attempt_end_intents") == 1)
    }

    @Test func intentBeforeTerminatingProjectionStillBlocksAfterReconcile() async throws {
        let fixture = try await ProvenanceFixture.make()
        defer { fixture.clean() }
        // The directory marker can be durable before the catalogue projects
        // `.terminating`. Even then restart must not treat the row as ordinary
        // interrupted history.
        _ = try fixture.save(.running)
        try await fixture.directory.recordAttemptEndIntent(
            recordID: fixture.route.recordID,
            terminalID: fixture.route.current.terminalID,
            host: fixture.route.current.host)
        try fixture.store.reconcile(generation: UUID())
        let reconciled = try #require(
            try fixture.store.record(id: fixture.route.recordID))
        #expect(reconciled.terminal.process == .interrupted)
        let review = fixture.root.review(route: fixture.route, reason: .interrupted)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.directory.reserveRecovery(review)
        }
        #expect(try await fixture.directory.route(fixture.route.recordID)
                == fixture.route)
        #expect(try fixture.root.scalarSQL("""
            SELECT counted FROM operations
            WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 1)
    }

    @Test func oldOrdinaryEndFactLayoutWithoutProofIsRejectedIntact() throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        _ = try fixture.store()
        let terminalID = UUID(), recordID = UUID(), operationID = UUID(),
            hostID = UUID(), generation = UUID()
        // Reconstruct schema 6 before installing its historical proofless layout.
        try fixture.executeSQL("""
            DROP TRIGGER surface_end_fence;
            DROP TRIGGER surface_maintenance_fence;
            DROP TABLE surface_replacements;
            DROP TABLE conversation_stops;
            ALTER TABLE operations DROP COLUMN surface;
            PRAGMA user_version=6;
            DROP TABLE ordinary_end_facts;
            CREATE TABLE ordinary_end_facts (
                terminal_id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL,
                operation_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                pty TEXT NOT NULL CHECK (pty = 'ended'),
                cleanup TEXT NOT NULL CHECK (cleanup = 'confirmed'),
                updated REAL NOT NULL
            );
            INSERT INTO ordinary_end_facts(
                terminal_id, record_id, operation_id, host_id, generation,
                pty, cleanup, updated)
            VALUES('\(terminalID.uuidString)', '\(recordID.uuidString)',
                   '\(operationID.uuidString)', '\(hostID.uuidString)',
                   '\(generation.uuidString)', 'ended', 'confirmed', 0);
            PRAGMA journal_mode=DELETE;
            """)
        let database = fixture.databaseURL
        removeDatabaseSidecars(database)
        let before = try Data(contentsOf: database)

        // The published ordinary fact exists but the owning row has no
        // observation provenance. The previous schema-6 shape must be refused
        // before WAL/schema work rather than consumed as clean history.
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try Data(contentsOf: database) == before)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM ordinary_end_facts") == 1)
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 6)
        #expect(!FileManager.default.fileExists(atPath: database.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: database.path + "-shm"))
    }
}
#endif
