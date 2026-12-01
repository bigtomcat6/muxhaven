#if canImport(Darwin)
import Foundation
import CSQLite
import MuxHavenCore
@testable import MuxHavenHost

enum HostDirectoryFixtureError: Error, Equatable {
    case sqlite(String)
}

/// Controlled temporary store and real SQLite side-connection helpers. Setup uses
/// only the production directory actor; no reducer or schema shortcut is duplicated.
struct HostDirectoryFixture {
    let root: URL
    let namespace: String

    init(namespace: String = HostDeploymentNamespace.production) throws {
        self.namespace = namespace
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mh-" + UUID().uuidString.prefix(12))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    var databaseURL: URL { root.appendingPathComponent("directory.sqlite") }

    func key(_ id: UUID = UUID()) throws -> HostBuildKey {
        let hex = id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return try HostBuildKey(rawValue: hex + hex)
    }

    func runtime(key: HostBuildKey, hostID: UUID = UUID(), phase: HostRuntimePhase = .ready,
                 namespace: String? = nil) -> HostRuntimeRecord {
        HostRuntimeRecord(key: key, hostID: hostID, namespace: namespace ?? self.namespace,
                          bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
                          phase: phase)
    }

    func order(channel: String = "production", major: UInt = 0, minor: UInt = 1,
               patch: UInt = 0, build: UInt = 1) -> HostDistributionOrder {
        HostDistributionOrder(channel: channel, major: major, minor: minor, patch: patch, build: build)
    }

    func store() throws -> HostDirectoryStore {
        try HostDirectoryStore(directory: root, verifiedFreshNamespace: true)
    }

    func activeStore(order: HostDistributionOrder? = nil, explicit: Bool = true, hostID: UUID? = nil)
        async throws -> (HostDirectoryStore, HostRuntimeRecord) {
        let store = try store()
        let build = try key()
        let runtime = runtime(key: build, hostID: hostID ?? UUID())
        try await store.register(runtime)
        try await store.activate(build, order: order ?? self.order(), expectedRevision: 0, explicit: explicit)
        return (store, runtime)
    }

    func allocation(store: HostDirectoryStore, runtime: HostRuntimeRecord,
                    recordID: SessionRecordID = SessionRecordID(),
                    terminalID: TerminalSessionID = TerminalSessionID(),
                    operationID: UUID = UUID()) async throws -> HostAllocation {
        let revision = try await store.snapshot().revision
        return HostAllocation(id: operationID, recordID: recordID, terminalID: terminalID,
                              build: runtime.key, activationRevision: revision)
    }

    func reserveCreate(store: HostDirectoryStore, runtime: HostRuntimeRecord,
                       recordID: SessionRecordID = SessionRecordID(),
                       terminalID: TerminalSessionID = TerminalSessionID(),
                       operationID: UUID = UUID(), surface: OpenCodeSurface? = nil) async throws -> HostAllocation {
        let allocation = try await allocation(store: store, runtime: runtime, recordID: recordID,
                                              terminalID: terminalID, operationID: operationID)
        try await store.reserveCreate(allocation, surface: surface)
        return allocation
    }

    func reference(hostID: UUID, generation: UUID = UUID(),
                   terminalID: TerminalSessionID) -> HostedTerminalReference {
        HostedTerminalReference(host: HostReference(hostID: hostID, generation: generation),
                                terminalID: terminalID)
    }

    /// Reserve, acknowledge the new attempt, and commit its first route.
    func startedRoute(store: HostDirectoryStore, runtime: HostRuntimeRecord,
                      recordID: SessionRecordID = SessionRecordID(),
                      terminalID: TerminalSessionID = TerminalSessionID(),
                      generation: UUID = UUID(), operationID: UUID = UUID(), surface: OpenCodeSurface? = nil)
        async throws -> (route: HostRecordRoute, allocation: HostAllocation) {
        let allocation = try await reserveCreate(store: store, runtime: runtime, recordID: recordID,
                                                 terminalID: terminalID, operationID: operationID, surface: surface)
        let current = reference(hostID: runtime.hostID, generation: generation, terminalID: terminalID)
        if surface == .conversation { try await store.recordAllocationOutcome(id: operationID, outcome: .unknown) }
        try await store.recordAllocationOutcome(id: operationID, outcome: .started(current))
        let route = HostRecordRoute(recordID: recordID, current: current, revision: 1)
        try await store.commitRoute(route, operationID: operationID)
        return (route, allocation)
    }

    func context(route: HostRecordRoute, restoration: HostRestoration = .shell(directory: "/tmp/project"),
                 sourceRevision: UInt64? = nil) -> HostRecreateContext {
        HostRecreateContext(recordID: route.recordID, metadata: SessionMetadata(customName: "Saved", pinned: true),
                            restoration: restoration, sourceRevision: sourceRevision ?? route.revision)
    }

    func upgradePlan(route: HostRecordRoute, target: HostBuildKey,
                     context: HostRecreateContext? = nil, id: UUID = UUID()) -> HostUpgradePlan {
        HostUpgradePlan(id: id, route: route, target: target, context: context ?? self.context(route: route))
    }

    func sourceEnd(plan: HostUpgradePlan) -> HostSourceEndReceipt {
        HostSourceEndReceipt(operationID: plan.id, source: plan.route.current, context: plan.context)
    }

    func review(route: HostRecordRoute, reason: SessionRetentionReason = .interrupted,
                id: UUID = UUID()) -> HostRecoveryReview {
        HostRecoveryReview(id: id, route: route, context: context(route: route),
                           observedOwner: route.current.host, reason: reason)
    }

    /// Drive a reserved upgrade through source end to a committed target route.
    func completeUpgrade(store: HostDirectoryStore, plan: HostUpgradePlan,
                         targetRuntime: HostRuntimeRecord,
                         targetTerminalID: TerminalSessionID = TerminalSessionID())
        async throws -> HostRecordRoute {
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .prepared)
        try await store.recordSourceEnd(sourceEnd(plan: plan))
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .endingSource)
        let target = reference(hostID: targetRuntime.hostID, terminalID: targetTerminalID)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .importingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .sourceEnded)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .startingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .importingTarget)
        let route = HostRecordRoute(recordID: plan.route.recordID, current: target,
                                    revision: plan.route.revision + 1)
        try await store.commitRoute(route, operationID: plan.id)
        return route
    }

    // MARK: - Real SQLite side connections
    func surfaceRequest(route: HostRecordRoute, build: HostBuildKey,
                        id: UUID = UUID(), replacementID: TerminalSessionID = TerminalSessionID(),
                        fingerprint: String = String(repeating: "a", count: 64)) throws -> HostSurfaceReplacementRequest {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
        launch.profile = .v2_1_4; launch.reportedVersion = "2.2.5"
        return try HostSurfaceReplacementRequest(
            id: id, build: build, source: route,
            sourceContext: context(route: route, restoration: .openCode(
                OpenCodeResumeContext(sessionID: HarnessSessionID("ses_source"), launch: launch)), sourceRevision: 0),
            sourceSurface: .tui, destination: .conversation, replacementID: replacementID,
            requestFingerprint: fingerprint)
    }

    func surfacePrepared(_ request: HostSurfaceReplacementRequest) throws -> HostSurfaceReplacementPrepared {
        guard case .openCode(let resume) = request.sourceContext.restoration else {
            throw HostLifecycleIssue.recoveryUnavailable
        }
        let restoration = try HostConversationRestoration(launch: resume.launch, configuration: resume.configuration,
                                                         tabs: [resume.sessionID], selected: resume.sessionID)
        return HostSurfaceReplacementPrepared(
            replacement: HostedTerminalReference(host: request.source.current.host, terminalID: request.replacementID),
            context: HostRecreateContext(recordID: request.source.recordID, metadata: request.sourceContext.metadata,
                                         restoration: .openCodeConversation(restoration), sourceRevision: 0))
    }


    func executeSQL(_ sql: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
        else { throw HostDirectoryFixtureError.sqlite("open") }
        defer { sqlite3_close(database) }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "exec"
            sqlite3_free(message)
            throw HostDirectoryFixtureError.sqlite(detail)
        }
        try setDatabaseMode()
    }

    func scalarSQL(_ sql: String) throws -> Int64 {
        var database: OpaquePointer?
        // WAL reads can need writable shared-memory sidecars after the last
        // actor closes. Open the disposable fixture read/write, never create.
        guard sqlite3_open_v2(databaseURL.path, &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
        else { throw HostDirectoryFixtureError.sqlite("open") }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1_000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw HostDirectoryFixtureError.sqlite("prepare")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HostDirectoryFixtureError.sqlite(String(cString: sqlite3_errmsg(database)))
        }
        return sqlite3_column_int64(statement, 0)
    }

    /// Holds an uncommitted real write transaction on a second connection.
    func beginInterruptedWrite(_ sql: String? = nil) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let database else { throw HostDirectoryFixtureError.sqlite("open") }
        sqlite3_busy_timeout(database, 100)
        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw HostDirectoryFixtureError.sqlite("begin")
        }
        if let sql, sqlite3_exec(database, sql, nil, nil, nil) != SQLITE_OK {
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            sqlite3_close(database)
            throw HostDirectoryFixtureError.sqlite("insert")
        }
        return database
    }

    func rollbackAndClose(_ database: OpaquePointer) {
        sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
        sqlite3_close(database)
    }

    func setDatabaseMode() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
    }
}
#endif
