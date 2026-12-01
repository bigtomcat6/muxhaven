#if canImport(Darwin)
import Foundation
import CryptoKit
import CSQLite
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private enum LegacyAdoptionTestError: Error, Equatable {
    case simulatedCrash
}

private final class RegistrationEvidenceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HostServiceRegistration?

    init(_ value: HostServiceRegistration?) { self.value = value }

    func set(_ registration: HostServiceRegistration?) {
        lock.withLock { value = registration }
    }

    func read() -> HostServiceRegistration? { lock.withLock { value } }
}

private final class CrashBox: @unchecked Sendable {
    private let lock = NSLock()
    private let phase: LegacyAdoptionPhase?
    private var fired = false

    init(_ phase: LegacyAdoptionPhase?) { self.phase = phase }

    func hit(_ phase: LegacyAdoptionPhase) throws {
        let shouldFire = lock.withLock {
            guard !fired, self.phase == phase else { return false }
            fired = true
            return true
        }
        if shouldFire { throw LegacyAdoptionTestError.simulatedCrash }
    }
}

private final class DurabilityFaultBox: @unchecked Sendable {
    private let lock = NSLock()
    private let point: LegacyAdoptionDurabilityPoint
    private var fired = false

    init(_ point: LegacyAdoptionDurabilityPoint) { self.point = point }

    func hit(_ point: LegacyAdoptionDurabilityPoint) throws {
        let shouldFire = lock.withLock {
            guard !fired, self.point == point else { return false }
            fired = true
            return true
        }
        if shouldFire { throw LegacyAdoptionTestError.simulatedCrash }
    }
}

private final class LockObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var acquiredAtImported = false
    private var acquiredAtAdopted = false

    func observe(_ phase: LegacyAdoptionPhase, paths: HostServicePaths) {
        guard phase == .imported || phase == .adopted else { return }
        guard let ownership = try? HostServiceOwnership(paths: paths) else { return }
        withExtendedLifetime(ownership) {}
        lock.withLock {
            if phase == .imported { acquiredAtImported = true }
            if phase == .adopted { acquiredAtAdopted = true }
        }
    }

    var heldThroughImportAndCommit: Bool {
        lock.withLock { !acquiredAtImported && !acquiredAtAdopted }
    }
}

private enum LegacyBinaryFixture {
    static let expectedSHA256 = "9bf92f8df19a788c6371a8a318e16877dc070ca88edba392005a9d33bf6a2fe0"
    static let expectedSize = 20_597_040
    static let url: URL? = {
        guard let path = ProcessInfo.processInfo.environment["MUXHAVEN_LEGACY_HOST_FIXTURE"],
              path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path)
    }()
}

private struct LegacyAdoptionFixture {
    let root: URL
    let supportBase: URL
    let runtimeBase: URL
    let legacyCatalogue: URL
    let hostDirectory: URL
    let namespace: String
    let paths: HostServicePaths
    let directory: HostDirectoryStore
    let target: HostRuntimeRecord
    let targetCatalogue: URL
    let targetPaths: HostServicePaths

    init(compatibility: Bool = false) async throws {
        namespace = HostDeploymentNamespace.development
        root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("mh-" + String(UUID().uuidString.prefix(12)), isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        supportBase = root.appendingPathComponent("AppSupport", isDirectory: true)
        runtimeBase = root.appendingPathComponent("Runtime", isDirectory: true)
        legacyCatalogue = root.appendingPathComponent("Sessions", isDirectory: true)
        for directory in [supportBase, runtimeBase, legacyCatalogue] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        hostDirectory = try HostServicePaths.managedHostDirectory(
            namespace: namespace, base: supportBase)
        paths = try HostServicePaths(namespace: namespace, base: runtimeBase)
        do {
            let original = try HostServiceOwnership(paths: paths)
            withExtendedLifetime(original) {}
        }
        directory = try HostDirectoryStore(directory: hostDirectory, verifiedFreshNamespace: !compatibility)
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let key = try HostBuildKey(rawValue: uuid + uuid)
        targetCatalogue = try HostServicePaths.managedCatalogueDirectory(
            namespace: namespace, build: key, base: supportBase)
        let store = try SessionStore(directory: targetCatalogue, managed: true,
                                     namespace: namespace)
        try store.claimNamespace(namespace)
        target = HostRuntimeRecord(
            key: key, hostID: store.hostID, namespace: namespace,
            bundleRelativePath: "Development/\(namespace)/Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready)
        if compatibility {
            // The v2 catalogue has the same base objects and no surface journals.
            try executeSQLite(targetCatalogue.appendingPathComponent("sessions.sqlite"), """
                DROP TABLE surface_replacement_attempts;
                DROP TABLE conversation_stop_intents;
                DROP TABLE conversation_stop_receipts;
                DROP TABLE conversation_contexts;
                PRAGMA user_version=2;
                """)
        }
        try await directory.register(target)
        let revision = try await directory.snapshot().revision
        try await directory.activate(
            key, order: HostDistributionOrder(channel: "test", major: 1, minor: 0,
                                              patch: 0, build: 1),
            expectedRevision: revision, explicit: true)
        targetPaths = try HostServicePaths.managed(namespace: namespace, build: key,
                                                   base: FileManager.default.temporaryDirectory)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: targetPaths.directory)
    }

    func makeLegacyRecord(_ index: Int, generation: UUID = UUID()) -> RetainedSession {
        var terminal = TerminalSession(
            title: "legacy \(index)", workingDirectory: "/tmp", harness: .shell,
            process: index == 0 ? .running : .exited(code: 0),
            metadata: SessionMetadata(customName: "Legacy \(index)",
                                      pinned: index == 0))
        terminal.retentionReason = index == 0 ? nil : .naturalExit
        return RetainedSession(generation: generation, terminal: terminal,
                               revision: UInt64(index + 1))
    }

    func writeLegacyRecords(_ count: Int) throws -> [RetainedSession] {
        let store = try SessionStore(directory: legacyCatalogue)
        var records: [RetainedSession] = []
        for index in 0..<count {
            let record = makeLegacyRecord(index)
            try store.save(record)
            records.append(record)
        }
        return records
    }

    func adoption(registration: RegistrationEvidenceBox,
                  crash: CrashBox? = nil,
                  durability: DurabilityFaultBox? = nil,
                  observe: (@Sendable (LegacyAdoptionPhase) -> Void)? = nil) -> LegacyHostAdoption {
        let observer: LegacyHostAdoption.PhaseObserver?
        if let crash {
            observer = { phase in
                observe?(phase)
                try crash.hit(phase)
            }
        } else if let observe {
            observer = { phase in observe(phase) }
        } else {
            observer = nil
        }
        let durabilityObserver: LegacyHostAdoption.DurabilityObserver?
        if let durability {
            durabilityObserver = { point in try durability.hit(point) }
        } else {
            durabilityObserver = nil
        }
        return LegacyHostAdoption(
            directory: directory,
            registrationEvidence: { registration.read() },
            phaseObserver: observer,
            durabilityObserver: durabilityObserver)
    }

    func targetStore(readOnly: Bool = false) throws -> SessionStore {
        try SessionStore(directory: targetCatalogue, readOnly: readOnly, managed: true,
                         namespace: namespace, layout: directory.managedSessionLayout)
    }

    func archiveDirectory() async throws -> URL {
        let row = try #require(try await directory.legacyAdoption())
        return hostDirectory.appendingPathComponent("LegacyAdoptions", isDirectory: true)
            .appendingPathComponent(row.id.uuidString, isDirectory: true)
            .appendingPathComponent("Archive", isDirectory: true)
    }
}

private func sqliteVersion(_ url: URL) throws -> Int64? {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                          nil) == SQLITE_OK, let database else {
        if let database { sqlite3_close(database) }
        return nil
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
          let statement else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return sqlite3_column_int64(statement, 0)
}

private func sqliteScalar(_ url: URL, _ sql: String) throws -> Int64 {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                          nil) == SQLITE_OK, let database else {
        if let database { sqlite3_close(database) }
        throw LegacyAdoptionTestError.simulatedCrash
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else { throw LegacyAdoptionTestError.simulatedCrash }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw LegacyAdoptionTestError.simulatedCrash
    }
    return sqlite3_column_int64(statement, 0)
}

private func sqliteText(_ url: URL, _ sql: String) throws -> String? {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                          nil) == SQLITE_OK, let database else {
        if let database { sqlite3_close(database) }
        throw LegacyAdoptionTestError.simulatedCrash
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
          let statement else { throw LegacyAdoptionTestError.simulatedCrash }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW else {
        throw LegacyAdoptionTestError.simulatedCrash
    }
    guard sqlite3_column_type(statement, 0) != SQLITE_NULL,
          let bytes = sqlite3_column_text(statement, 0) else { return nil }
    return String(cString: bytes)
}

private func executeSQLite(_ url: URL, _ sql: String, mode: Int = 0o600) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                          nil) == SQLITE_OK, let database else {
        if let database { sqlite3_close(database) }
        throw LegacyAdoptionTestError.simulatedCrash
    }
    defer { sqlite3_close(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw LegacyAdoptionTestError.simulatedCrash
    }
    guard chmod(url.path, mode_t(mode)) == 0 else {
        throw LegacyAdoptionTestError.simulatedCrash
    }
}

private func sha256(_ url: URL) throws -> String {
    let data = try Data(contentsOf: url)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func setLegacyImportMarker(_ marker: SessionStore.LegacyImportMarker,
                                   in database: URL) throws {
    let data = try JSONEncoder().encode(marker)
    guard let value = String(data: data, encoding: .utf8) else {
        throw LegacyAdoptionTestError.simulatedCrash
    }
    let escaped = value.replacingOccurrences(of: "'", with: "''")
    try executeSQLite(database, """
        UPDATE meta SET value = '\(escaped)' WHERE key = 'legacyAdoption'
        """)
}

/// The two resume boundaries that precede the final directory commit: before
/// any imported row (`pending`), and after the complete import but before
/// `commitLegacyAdoption` (`complete`).
enum LegacyResumeBoundary: String, CaseIterable, Sendable {
    case pending
    case complete

    var crashPhase: LegacyAdoptionPhase {
        switch self {
        case .pending: .sentinelPublished
        case .complete: .imported
        }
    }

    var markerState: SessionStore.LegacyImportMarker.State {
        switch self {
        case .pending: .pending
        case .complete: .complete
        }
    }
}

/// Corruptions of the stored import projection. Every SQL update/insert here is
/// a raw test fixture: production only ever reaches these states through a
/// crash plus byte-level database damage.
enum StoredImportCorruption: String, CaseIterable, Sendable {
    case terminalProjection
    case invalidTerminalProjection
    case contextRevision
    case contextFingerprint
    case nullRecordIdentifier
    case invalidRecordIdentifier
    case nullAttemptTerminal
    case invalidAttemptTerminal
}

private func applyStoredImportCorruption(_ corruption: StoredImportCorruption,
                                         database: URL,
                                         recordID: SessionRecordID) throws {
    let id = recordID.rawValue.uuidString
    switch corruption {
    case .terminalProjection:
        try executeSQLite(database, """
            UPDATE records SET terminal='\(UUID().uuidString)' WHERE id='\(id)'
            """)
    case .invalidTerminalProjection:
        try executeSQLite(database, "UPDATE records SET terminal=X'FF' WHERE id='\(id)'")
    case .contextRevision:
        try executeSQLite(database, """
            UPDATE records SET context_revision=context_revision+1 WHERE id='\(id)'
            """)
    case .contextFingerprint:
        try executeSQLite(database, """
            UPDATE records SET context_fingerprint=context_fingerprint || 'corrupt' WHERE id='\(id)'
            """)
    case .nullRecordIdentifier:
        try executeSQLite(database, """
            INSERT INTO records(id, terminal, active, generation, updated, payload,
                                context_revision, context_fingerprint)
            VALUES(NULL, '\(UUID().uuidString)', 0, '\(UUID().uuidString)', 0.0, X'00', 0, '')
            """)
    case .invalidRecordIdentifier:
        try executeSQLite(database, """
            INSERT INTO records(id, terminal, active, generation, updated, payload,
                                context_revision, context_fingerprint)
            VALUES(X'FF', '\(UUID().uuidString)', 0, '\(UUID().uuidString)', 0.0, X'00', 0, '')
            """)
    case .nullAttemptTerminal:
        try executeSQLite(database, """
            INSERT INTO attempts(terminal, record_id, payload) VALUES(NULL, '\(id)', X'00')
            """)
    case .invalidAttemptTerminal:
        try executeSQLite(database, """
            INSERT INTO attempts(terminal, record_id, payload) VALUES(X'FF', '\(id)', X'00')
            """)
    }
}

/// A compact observable fingerprint of the corrupted projection, so a refused
/// resume must neither repair nor overwrite it.
private func storedImportCorruptionState(_ corruption: StoredImportCorruption,
                                         database: URL,
                                         recordID: SessionRecordID) throws -> String {
    let id = recordID.rawValue.uuidString
    switch corruption {
    case .terminalProjection:
        return try sqliteText(database, "SELECT terminal FROM records WHERE id='\(id)'")
            ?? "<missing>"
    case .invalidTerminalProjection:
        return try sqliteText(database, "SELECT typeof(terminal) FROM records WHERE id='\(id)'")
            ?? "<missing>"
    case .contextRevision:
        return String(try sqliteScalar(
            database, "SELECT context_revision FROM records WHERE id='\(id)'"))
    case .contextFingerprint:
        return try sqliteText(database,
                              "SELECT context_fingerprint FROM records WHERE id='\(id)'")
            ?? "<missing>"
    case .nullRecordIdentifier:
        return String(try sqliteScalar(
            database, "SELECT count(*) FROM records WHERE id IS NULL"))
    case .invalidRecordIdentifier:
        return String(try sqliteScalar(
            database, "SELECT count(*) FROM records WHERE typeof(id)='blob'"))
    case .nullAttemptTerminal:
        return String(try sqliteScalar(
            database, "SELECT count(*) FROM attempts WHERE terminal IS NULL"))
    case .invalidAttemptTerminal:
        return String(try sqliteScalar(
            database, "SELECT count(*) FROM attempts WHERE typeof(terminal)='blob'"))
    }
}

private func privateFileSize(_ url: URL) -> Int64? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = attributes[.size] as? NSNumber else { return nil }
    return size.int64Value
}

/// Bounded cleanup for the exact child this test launched. Never searches for or
/// signals another process; survives test cancellation because Thread.sleep is
/// synchronous and every wait has a deadline.
private func stopOwnedLegacyChild(_ child: Process) {
    guard child.isRunning else { return }
    child.terminate()
    let grace = ContinuousClock.now + .milliseconds(250)
    while child.isRunning && ContinuousClock.now < grace {
        Thread.sleep(forTimeInterval: 0.005)
    }
    if child.isRunning {
        _ = kill(child.processIdentifier, SIGKILL)
        let reapDeadline = ContinuousClock.now + .seconds(1)
        while child.isRunning && ContinuousClock.now < reapDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
}

@Suite(.timeLimit(.minutes(2)))
struct LegacyHostAdoptionTests {
    @Test func busyLegacyHostIsNeverStopped() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let sourceHash = try sha256(fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite"))
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        let holder = try HostServiceOwnership(paths: fixture.paths)
        defer { withExtendedLifetime(holder) {} }

        #expect(try await adoption.inspect(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue) == .waitingForSafeStop)
        await #expect(throws: (any Error).self) {
            try await adoption.adoptStopped(paths: fixture.paths,
                                            catalogue: fixture.legacyCatalogue,
                                            target: fixture.target)
        }
        #expect(try sha256(fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")) == sourceHash)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(try fixture.targetStore(readOnly: true).count() == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.hostDirectory.appendingPathComponent("LegacyAdoptions").path))
        #expect(HostServiceOwnership.lockState(paths: fixture.paths) == .held)
    }

    @Test func legacyArchiveIsConsistentWithWAL() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let walStore = try SessionStore(directory: fixture.legacyCatalogue)
        let generation = UUID()
        let records = (0..<3).map { fixture.makeLegacyRecord($0, generation: generation) }
        for record in records { try walStore.save(record) }
        let wal = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite-wal")
        #expect(FileManager.default.fileExists(atPath: wal.path))
        #expect((privateFileSize(wal) ?? 0) > 0)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        #expect(try await adoption.inspect(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue) == .ready)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)

        let archiveDirectory = try await fixture.archiveDirectory()
        let archive = try SessionStore(directory: archiveDirectory, readOnly: true)
        #expect(try archive.count() == records.count)
        #expect(archive.hostID == walStore.hostID)
        for record in records {
            let saved = try #require(try archive.record(id: record.id))
            #expect(saved.terminal.id == record.terminal.id)
            #expect(saved.terminal.metadata?.customName == record.terminal.metadata?.customName)
            #expect(saved.terminal.metadata?.pinned == record.terminal.metadata?.pinned)
        }
        #expect(try sqliteVersion(fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite"))
                == LegacyHostAdoption.sentinelVersion)
        #expect(!FileManager.default.fileExists(atPath: wal.path))
        let imported = try #require(try fixture.targetStore(readOnly: true)
            .record(id: records[0].id))
        #expect(imported.terminal.process == .interrupted)
        #expect(imported.terminal.retentionReason == .interrupted)
        let route = try #require(try await fixture.directory.route(records[0].id))
        #expect(route.current.host.hostID == fixture.target.hostID)
        #expect(route.current.host.generation == records[0].generation)
        #expect(route.current.terminalID == records[0].terminal.id)
        #expect(route.revision == 1)
        withExtendedLifetime(walStore) {}
    }

    @Test(arguments: LegacyAdoptionPhase.allCases)
    func crashAtEachAdoptionPhaseDoesNotLoseRecords(phase: LegacyAdoptionPhase) async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let crash = CrashBox(phase)
        let first = fixture.adoption(registration: registration, crash: crash)
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let snapshot = try await fixture.directory.snapshot()
        if phase == .adopted {
            #expect(snapshot.maintenanceID == nil)
            #expect(try await first.inspect(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue) == .adopted)
        } else {
            #expect(snapshot.maintenanceID != nil)
            let allocation = HostAllocation(
                id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
                build: fixture.target.key, activationRevision: snapshot.revision)
            await #expect(throws: HostLifecycleIssue.unavailable) {
                try await fixture.directory.reserveCreate(allocation)
            }
            #expect(try await first.inspect(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue) == .ready)
        }

        let resumed = fixture.adoption(registration: registration)
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try await resumed.inspect(paths: fixture.paths,
                                      catalogue: fixture.legacyCatalogue) == .adopted)
        let target = try fixture.targetStore()
        #expect(try target.count() == records.count)
        let after = try await fixture.directory.snapshot()
        #expect(after.maintenanceID == nil)
        let allocation = HostAllocation(
            id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
            build: fixture.target.key, activationRevision: after.revision)
        try await fixture.directory.reserveCreate(allocation)
        #expect(try await fixture.directory.allocation(id: allocation.id)?.allocation == allocation)
    }

    @Test(arguments: LegacyResumeBoundary.allCases)
    func pendingAdoptionResumesOnOriginalManagedV2CatalogueWithoutConvertingIt(boundary: LegacyResumeBoundary) async throws {
        let fixture = try await LegacyAdoptionFixture(compatibility: true)
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let first = fixture.adoption(registration: registration, crash: CrashBox(boundary.crashPhase))
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths, catalogue: fixture.legacyCatalogue, target: fixture.target)
        }
        let pending = try #require(try await fixture.directory.legacyAdoption())
        #expect(pending.phase == boundary.crashPhase)
        #expect(pending.target == fixture.target.key)
        let archive = try await fixture.archiveDirectory().appendingPathComponent("sessions.sqlite")
        let archiveHash = try sha256(archive)
        let targetDB = fixture.targetCatalogue.appendingPathComponent("sessions.sqlite")
        #expect(try sqliteVersion(targetDB) == 2)

        let reopenedDirectory = try HostDirectoryStore(directory: fixture.hostDirectory, create: false)
        let resumed = LegacyHostAdoption(directory: reopenedDirectory, registrationEvidence: { registration.read() })
        try await resumed.adoptStopped(paths: fixture.paths, catalogue: fixture.legacyCatalogue, target: fixture.target)

        let adopted = try #require(try await reopenedDirectory.legacyAdoption())
        #expect(adopted.id == pending.id)
        #expect(adopted.phase == .adopted)
        #expect(adopted.target == pending.target)
        #expect(adopted.archiveSHA256 == pending.archiveSHA256)
        #expect(try sha256(archive) == archiveHash)
        #expect(try sqliteVersion(targetDB) == 2)
        let oldLayoutWriter = try fixture.targetStore()
        #expect(oldLayoutWriter.hostID == fixture.target.hostID)
        #expect(try oldLayoutWriter.count() == records.count)
        #expect(try oldLayoutWriter.legacyImportMarker()?.state == .complete)
        // Release v2 hashes were FNV-1a of the sorted base projection, not SHA-256.
        #expect(try sqliteText(targetDB, "SELECT context_fingerprint FROM records WHERE id = '\(records[0].id.rawValue)'") == "731fab0db9383454")
        for record in records {
            #expect(try await reopenedDirectory.route(record.id)?.current.host.hostID == fixture.target.hostID)
        }
    }

    @Test func missingLegacyDatabaseStillPublishesDurableSentinel() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        #expect(try await adoption.inspect(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue) == .ready)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        let row = try #require(try await fixture.directory.legacyAdoption())
        #expect(row.phase == .adopted)
        #expect(row.sourceHostID == nil)
        #expect(row.sourceRecordCount == 0)
        #expect(row.archiveRelativePath == nil)
        #expect(try sqliteVersion(fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite"))
                == LegacyHostAdoption.sentinelVersion)
        let target = try fixture.targetStore(readOnly: true)
        #expect(try target.count() == 0)
        #expect(try target.legacyImportMarker()?.state == .complete)
    }

    @Test func completedAdoptionDoesNotImportTwice() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        let archiveBefore = try sha256(
            try await fixture.archiveDirectory().appendingPathComponent("sessions.sqlite"))

        let target = try fixture.targetStore()
        var changed = try #require(try target.page().first)
        changed.terminal.metadata?.customName = "Changed after adoption"
        try target.save(changed)

        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        let reopened = try fixture.targetStore(readOnly: true)
        #expect(try reopened.count() == 2)
        #expect(try reopened.record(id: changed.id)?.terminal.metadata?.customName
                == "Changed after adoption")
        #expect(try sha256(
            try await fixture.archiveDirectory().appendingPathComponent("sessions.sqlite"))
                == archiveBefore)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
    }

    @Test func unknownSchemaIsRefusedWithoutTouchingSourceOrTarget() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let source = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
        try executeSQLite(source, "PRAGMA user_version=999")
        let sourceHash = try sha256(source)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)

        #expect(try await adoption.inspect(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue)
                == .blocked(.incompatibleSchema))
        await #expect(throws: (any Error).self) {
            try await adoption.adoptStopped(paths: fixture.paths,
                                            catalogue: fixture.legacyCatalogue,
                                            target: fixture.target)
        }
        #expect(try sha256(source) == sourceHash)
        #expect(try sqliteVersion(source) == 999)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(try fixture.targetStore(readOnly: true).count() == 0)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.hostDirectory.appendingPathComponent("LegacyAdoptions").path))
    }

    @Test func substitutedArchiveIsRefusedAndRetryable() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let source = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
        let sourceHash = try sha256(source)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let crash = CrashBox(.archived)
        let first = fixture.adoption(registration: registration, crash: crash)
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let archiveDirectory = try await fixture.archiveDirectory()
        let archiveDatabase = archiveDirectory.appendingPathComponent("sessions.sqlite")
        let originalArchive = try Data(contentsOf: archiveDatabase)

        let replacementRoot = fixture.root.appendingPathComponent("Replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let replacement = try SessionStore(directory: replacementRoot)
            try replacement.save(RetainedSession(
                generation: UUID(),
                terminal: TerminalSession(title: "substitute", workingDirectory: "/tmp",
                                          harness: .shell, process: .exited(code: 0))))
        }
        let replacementDatabase = replacementRoot.appendingPathComponent("sessions.sqlite")
        try Data(contentsOf: replacementDatabase).write(to: archiveDatabase)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: archiveDatabase.path)

        let resumed = fixture.adoption(registration: registration)
        #expect(try await resumed.inspect(paths: fixture.paths,
                                      catalogue: fixture.legacyCatalogue)
                == .blocked(.incompatibleSchema))
        await #expect(throws: (any Error).self) {
            try await resumed.adoptStopped(paths: fixture.paths,
                                           catalogue: fixture.legacyCatalogue,
                                           target: fixture.target)
        }
        #expect(try sha256(source) == sourceHash)
        #expect(try sqliteVersion(source) != LegacyHostAdoption.sentinelVersion)
        #expect(try fixture.targetStore(readOnly: true).count() == 0)

        try originalArchive.write(to: archiveDatabase)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: archiveDatabase.path)
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try fixture.targetStore(readOnly: true).count() == 2)
    }

    @Test func sourcePermissionFailureLeavesDataAndBundleIntact() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer {
            let source = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: source.path)
            fixture.remove()
        }
        _ = try fixture.writeLegacyRecords(1)
        let source = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
        let sourceHash = try sha256(source)
        try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                              ofItemAtPath: source.path)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)

        #expect(try await adoption.inspect(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue)
                == .blocked(.storageUnavailable))
        await #expect(throws: (any Error).self) {
            try await adoption.adoptStopped(paths: fixture.paths,
                                            catalogue: fixture.legacyCatalogue,
                                            target: fixture.target)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: source.path)
        #expect(try sha256(source) == sourceHash)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(try fixture.targetStore(readOnly: true).count() == 0)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        #expect(try fixture.targetStore(readOnly: true).count() == 1)
    }

    @Test func resumedArchiveRejectsSameCountSourceChanges() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let first = fixture.adoption(registration: registration, crash: CrashBox(.archived))
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let row = try #require(try await fixture.directory.legacyAdoption())
        #expect(row.phase == .archived)
        let snapshot = try await fixture.directory.snapshot()
        #expect(snapshot.maintenanceID == row.id)
        let archiveDatabase = try await fixture.archiveDirectory()
            .appendingPathComponent("sessions.sqlite")
        let archiveHash = try sha256(archiveDatabase)
        let sourceDatabase = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
        let sourceStore = try SessionStore(directory: fixture.legacyCatalogue)
        var changed = try #require(try sourceStore.page().first)
        changed.terminal.metadata?.customName = "Changed after the archive"
        try sourceStore.save(changed)
        let sourceHash = try sha256(sourceDatabase)
        #expect(try sqliteVersion(sourceDatabase) != LegacyHostAdoption.sentinelVersion)

        let resumed = fixture.adoption(registration: registration)
        await #expect(throws: (any Error).self) {
            try await resumed.adoptStopped(paths: fixture.paths,
                                           catalogue: fixture.legacyCatalogue,
                                           target: fixture.target)
        }
        #expect(try sha256(sourceDatabase) == sourceHash)
        #expect(try sha256(archiveDatabase) == archiveHash)
        #expect(try sqliteVersion(sourceDatabase) != LegacyHostAdoption.sentinelVersion)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .archived)
        let after = try await fixture.directory.snapshot()
        #expect(after.maintenanceID == row.id)
        #expect(try fixture.targetStore(readOnly: true).count() == 0)
        #expect(try await fixture.directory.route(changed.id) == nil)
        withExtendedLifetime(sourceStore) {}
    }

    @Test func archiveSyncFaultKeepsSourceAndPreparedGate() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let sourceDatabase = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
        let sourceHash = try sha256(sourceDatabase)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let faulted = fixture.adoption(
            registration: registration,
            durability: DurabilityFaultBox(.archiveHierarchy))
        await #expect(throws: (any Error).self) {
            try await faulted.adoptStopped(paths: fixture.paths,
                                           catalogue: fixture.legacyCatalogue,
                                           target: fixture.target)
        }
        #expect(try sha256(sourceDatabase) == sourceHash)
        #expect(try sqliteVersion(sourceDatabase) != LegacyHostAdoption.sentinelVersion)
        let row = try #require(try await fixture.directory.legacyAdoption())
        #expect(row.phase == .prepared)
        let snapshot = try await fixture.directory.snapshot()
        #expect(snapshot.maintenanceID == row.id)
        #expect(try fixture.targetStore(readOnly: true).count() == 0)
        let archiveDatabase = try await fixture.archiveDirectory()
            .appendingPathComponent("sessions.sqlite")
        #expect(FileManager.default.fileExists(atPath: archiveDatabase.path))

        let resumed = fixture.adoption(registration: registration)
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try await resumed.inspect(paths: fixture.paths,
                                          catalogue: fixture.legacyCatalogue) == .adopted)
        #expect(try fixture.targetStore(readOnly: true).count() == 2)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
    }

    @Test func sourceSyncFaultIsPropagatedAndRecoveredFromSentinel() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let faulted = fixture.adoption(
            registration: registration,
            durability: DurabilityFaultBox(.sourceDirectory))
        await #expect(throws: (any Error).self) {
            try await faulted.adoptStopped(paths: fixture.paths,
                                           catalogue: fixture.legacyCatalogue,
                                           target: fixture.target)
        }
        let sourceDatabase = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
        #expect(try sqliteVersion(sourceDatabase) == LegacyHostAdoption.sentinelVersion)
        let row = try #require(try await fixture.directory.legacyAdoption())
        #expect(row.phase == .archived)
        let snapshot = try await fixture.directory.snapshot()
        #expect(snapshot.maintenanceID == row.id)
        #expect(try fixture.targetStore(readOnly: true).count() == 0)
        let archiveHash = try sha256(
            try await fixture.archiveDirectory().appendingPathComponent("sessions.sqlite"))

        let resumed = fixture.adoption(registration: registration)
        #expect(try await resumed.inspect(paths: fixture.paths,
                                          catalogue: fixture.legacyCatalogue) == .ready)
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(try sha256(
            try await fixture.archiveDirectory().appendingPathComponent("sessions.sqlite"))
                == archiveHash)
        #expect(try sqliteVersion(sourceDatabase) == LegacyHostAdoption.sentinelVersion)
        #expect(try fixture.targetStore(readOnly: true).count() == 2)
    }

    @Test func importedRecordsBindManagedDirectoryAuthorityWithoutLiveAttempts() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        for record in records {
            let route = try #require(try await fixture.directory.route(record.id))
            #expect(route.current.host.hostID == fixture.target.hostID)
            #expect(route.current.host.generation == record.generation)
            #expect(route.current.terminalID == record.terminal.id)
            #expect(route.revision == 1)
            #expect(try await fixture.directory.attemptState(
                recordID: record.id, terminalID: record.terminal.id) == nil)
        }
        let directoryDatabase = fixture.hostDirectory
            .appendingPathComponent("directory.sqlite")
        #expect(try sqliteScalar(directoryDatabase, "SELECT count(*) FROM operations") == 0)
        #expect(try sqliteScalar(directoryDatabase, "SELECT count(*) FROM attempts") == 0)
        #expect(try sqliteScalar(
            fixture.targetCatalogue.appendingPathComponent("sessions.sqlite"),
            "SELECT count(*) FROM transfer_attempt_cleanups") == 0)

        let generation = UUID()
        let policy = ManagedHostPolicy(
            directory: fixture.directory, build: fixture.target.key,
            reference: HostReference(hostID: fixture.target.hostID, generation: generation))
        let host = try PersistentTerminalHost(
            local: LocalTerminalHost(), store: fixture.targetStore(),
            generation: generation, policy: policy)
        defer { Task { await host.shutdown() } }
        let interrupted = records[0]
        try await host.mutateMetadata(interrupted.terminal.id,
                                      mutation: .rename("Managed imported record"))
        let saved = try #require(try fixture.targetStore(readOnly: true)
            .record(id: interrupted.id))
        #expect(saved.terminal.metadata?.customName == "Managed imported record")
        #expect(saved.generation == interrupted.generation)
        #expect(saved.terminal.id == interrupted.terminal.id)
    }

    @Test func reviewedRecoveryUsesImportedAuthorityAndRefusesMissingEndProof() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)

        let targetGeneration = UUID()
        let policy = ManagedHostPolicy(
            directory: fixture.directory, build: fixture.target.key,
            reference: HostReference(hostID: fixture.target.hostID, generation: targetGeneration))
        let targetLocal = LocalTerminalHost(
            configuration: HostConfiguration(runtimeBase: fixture.runtimeBase))
        let targetHost = try PersistentTerminalHost(
            local: targetLocal, store: fixture.targetStore(), generation: targetGeneration,
            policy: policy, recoveryValidator: { _, _ in })
        let server = HostRPCServer(
            host: targetHost, paths: fixture.targetPaths,
            buildIdentity: RuntimeBuildIdentity(
                version: "fixture", build: "1",
                hostBuild: HostBuildIdentity(key: fixture.target.key, inputsSchema: 1)))
        do {
            try server.start()
            let peer = RemoteTerminalHost(paths: fixture.targetPaths,
                                          ensureService: { throw TerminalHostError.notRunning })
            let facade = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.supportBase,
                connect: { _ in peer })
            let coordinator = HostRecordUpgradeCoordinator(
                directory: fixture.directory, peers: facade,
                catalogueBase: fixture.supportBase)
            let interrupted = records[0]
            let review = try await coordinator.prepareRecovery(
                recordID: interrupted.id, restoration: .shell(directory: "/tmp"),
                operationID: UUID())
            #expect(review.reason == .interrupted)
            #expect(review.route.current.host.hostID == fixture.target.hostID)
            #expect(review.route.current.host.generation == interrupted.generation)
            #expect(review.route.current.terminalID == interrupted.terminal.id)
            #expect(review.context.metadata.customName
                == interrupted.terminal.metadata?.customName)
            #expect(await targetLocal.sessions().isEmpty)
            #expect(try await fixture.directory.recoveryReview(review.id) == nil)

            let ended = records[1]
            await #expect(throws: (any Error).self) {
                _ = try await coordinator.prepareRecovery(
                    recordID: ended.id, restoration: .shell(directory: "/tmp"),
                    operationID: UUID())
            }
            #expect(await targetLocal.sessions().isEmpty)
        } catch {
            server.stop()
            await facadeShutdown(targetHost)
            throw error
        }
        server.stop()
        await targetHost.shutdown()
    }

    private func facadeShutdown(_ host: PersistentTerminalHost) async {
        await host.shutdown()
    }

    @Test func completedAdoptionIgnoresNormalCatalogueChanges() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        let targetStore = try fixture.targetStore()
        for index in 0..<2 {
            try targetStore.save(RetainedSession(
                generation: UUID(),
                terminal: TerminalSession(title: "new managed \(index)", workingDirectory: "/tmp",
                                          harness: .shell, process: .exited(code: 0))))
        }
        try targetStore.remove(id: records[1].id)
        #expect(try targetStore.count() == 3)
        #expect(try await adoption.inspect(paths: fixture.paths,
                                            catalogue: fixture.legacyCatalogue) == .adopted)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        #expect(try fixture.targetStore(readOnly: true).count() == 3)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
    }

    @Test func targetOwnershipSpansImportValidationAndCommit() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let observation = LockObservationBox()
        let adoption = fixture.adoption(
            registration: registration,
            observe: { phase in observation.observe(phase, paths: fixture.targetPaths) })
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        #expect(observation.heldThroughImportAndCommit)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
    }

    @Test func partialImportRejectsModifiedSameCountRows() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let first = fixture.adoption(registration: registration, crash: CrashBox(.sentinelPublished))
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let row = try #require(try await fixture.directory.legacyAdoption())
        #expect(row.phase == .sentinelPublished)
        let archive = try await fixture.archiveDirectory()
        let archiveStore = try SessionStore(directory: archive, readOnly: true)
        let raw = try archiveStore.page(limit: 100, offset: 0)
        let targetStore = try fixture.targetStore()
        let targetDatabase = fixture.targetCatalogue.appendingPathComponent("sessions.sqlite")
        let digest = try #require(row.archiveSHA256)
        let seed = SessionStore.LegacyImportMarker(
            adoptionID: row.id, targetKey: fixture.target.key.rawValue,
            sourceDigest: digest, recordCount: 1, state: .pending)
        _ = try targetStore.importLegacy([raw[0]], marker: seed)
        try setLegacyImportMarker(SessionStore.LegacyImportMarker(
            adoptionID: row.id, targetKey: fixture.target.key.rawValue,
            sourceDigest: digest, recordCount: row.sourceRecordCount, state: .pending),
            in: targetDatabase)
        var modified = try #require(try targetStore.record(id: records[0].id))
        modified.terminal.metadata?.customName = "foreign partial row"
        try targetStore.save(modified)
        let targetHash = try sha256(targetDatabase)

        let resumed = fixture.adoption(registration: registration)
        await #expect(throws: (any Error).self) {
            try await resumed.adoptStopped(paths: fixture.paths,
                                           catalogue: fixture.legacyCatalogue,
                                           target: fixture.target)
        }
        #expect(try await fixture.directory.legacyAdoption()?.phase == .sentinelPublished)
        let snapshot = try await fixture.directory.snapshot()
        #expect(snapshot.maintenanceID == row.id)
        #expect(try fixture.targetStore(readOnly: true).count() == 1)
        #expect(try fixture.targetStore(readOnly: true)
            .record(id: records[0].id)?.terminal.metadata?.customName == "foreign partial row")
        #expect(try sha256(
            fixture.targetCatalogue.appendingPathComponent("sessions.sqlite")) == targetHash)
        #expect(try await fixture.directory.route(records[0].id) == nil)
    }

    @Test func partialImportResumesAnExactSubset() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let first = fixture.adoption(registration: registration,
                                     crash: CrashBox(.sentinelPublished))
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let row = try #require(try await fixture.directory.legacyAdoption())
        let archive = try await fixture.archiveDirectory()
        let archiveStore = try SessionStore(directory: archive, readOnly: true)
        let raw = try archiveStore.page(limit: 100, offset: 0)
        let targetStore = try fixture.targetStore()
        let targetDatabase = fixture.targetCatalogue.appendingPathComponent("sessions.sqlite")
        let digest = try #require(row.archiveSHA256)
        _ = try targetStore.importLegacy([raw[0]], marker: SessionStore.LegacyImportMarker(
            adoptionID: row.id, targetKey: fixture.target.key.rawValue,
            sourceDigest: digest, recordCount: 1, state: .pending))
        try setLegacyImportMarker(SessionStore.LegacyImportMarker(
            adoptionID: row.id, targetKey: fixture.target.key.rawValue,
            sourceDigest: digest, recordCount: row.sourceRecordCount, state: .pending),
            in: targetDatabase)

        let resumed = fixture.adoption(registration: registration)
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(try fixture.targetStore(readOnly: true).count() == records.count)
        for record in records {
            #expect(try await fixture.directory.route(record.id) != nil)
        }

        // The production terminal lookup resolves every canonical imported
        // terminal, and the stored save-produced context columns stay equal to
        // the production formula: re-saving an identical normalized row must not
        // advance the context revision.
        let importedStore = try fixture.targetStore()
        let normalized = SessionStore.normalizedLegacyImport(records)
        for wanted in normalized {
            #expect(try importedStore.record(terminalID: wanted.terminal.id)?.id == wanted.id)
            #expect(try importedStore.upgradeContextRevision(recordID: wanted.id) == 0)
        }
        for wanted in normalized { try importedStore.save(wanted) }
        for wanted in normalized {
            #expect(try importedStore.upgradeContextRevision(recordID: wanted.id) == 0)
        }
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try importedStore.count() == records.count)
    }

    @Test func completeImportMarkerDoesNotTrustCount() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let first = fixture.adoption(registration: registration,
                                     crash: CrashBox(.sentinelPublished))
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let row = try #require(try await fixture.directory.legacyAdoption())
        let archive = try await fixture.archiveDirectory()
        let archiveStore = try SessionStore(directory: archive, readOnly: true)
        let raw = try archiveStore.page(limit: 100, offset: 0)
        let targetStore = try fixture.targetStore()
        _ = try targetStore.importLegacy(raw, marker: SessionStore.LegacyImportMarker(
            adoptionID: row.id, targetKey: fixture.target.key.rawValue,
            sourceDigest: try #require(row.archiveSHA256),
            recordCount: row.sourceRecordCount, state: .pending))
        #expect(try targetStore.legacyImportMarker()?.state == .complete)
        var modified = try #require(try targetStore.record(id: records[0].id))
        modified.terminal.metadata?.customName = "foreign complete row"
        try targetStore.save(modified)
        let targetHash = try sha256(
            fixture.targetCatalogue.appendingPathComponent("sessions.sqlite"))

        let resumed = fixture.adoption(registration: registration)
        await #expect(throws: (any Error).self) {
            try await resumed.adoptStopped(paths: fixture.paths,
                                           catalogue: fixture.legacyCatalogue,
                                           target: fixture.target)
        }
        #expect(try await fixture.directory.legacyAdoption()?.phase == .sentinelPublished)
        #expect(try fixture.targetStore(readOnly: true)
            .record(id: records[0].id)?.terminal.metadata?.customName == "foreign complete row")
        #expect(try sha256(
            fixture.targetCatalogue.appendingPathComponent("sessions.sqlite")) == targetHash)
    }

    @Test(arguments: LegacyResumeBoundary.allCases, StoredImportCorruption.allCases)
    func resumedAdoptionRejectsCorruptStoredImport(
        boundary: LegacyResumeBoundary,
        corruption: StoredImportCorruption
    ) async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let first = fixture.adoption(registration: registration,
                                     crash: CrashBox(boundary.crashPhase))
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let row = try #require(try await fixture.directory.legacyAdoption())
        #expect(row.phase == boundary.crashPhase)

        let targetDatabase = fixture.targetCatalogue.appendingPathComponent("sessions.sqlite")
        let targetStore = try fixture.targetStore()
        if boundary == .pending {
            // Reproduce a crash after one record transaction, with the durable
            // pending marker already counting the full archive.
            let archive = try await fixture.archiveDirectory()
            let raw = try SessionStore(directory: archive, readOnly: true)
                .page(limit: 100, offset: 0)
            let digest = try #require(row.archiveSHA256)
            _ = try targetStore.importLegacy([raw[0]], marker: .init(
                adoptionID: row.id, targetKey: fixture.target.key.rawValue,
                sourceDigest: digest, recordCount: 1, state: .pending))
            try setLegacyImportMarker(.init(
                adoptionID: row.id, targetKey: fixture.target.key.rawValue,
                sourceDigest: digest, recordCount: row.sourceRecordCount, state: .pending),
                in: targetDatabase)
        }

        try applyStoredImportCorruption(corruption, database: targetDatabase,
                                        recordID: records[0].id)
        let preserved = try storedImportCorruptionState(corruption, database: targetDatabase,
                                                        recordID: records[0].id)
        let recordsBefore = try sqliteScalar(targetDatabase, "SELECT count(*) FROM records")
        let attemptsBefore = try sqliteScalar(targetDatabase, "SELECT count(*) FROM attempts")
        let archiveHash = try sha256(
            try await fixture.archiveDirectory().appendingPathComponent("sessions.sqlite"))
        let targetHash = try sha256(targetDatabase)

        let resumed = fixture.adoption(registration: registration)
        await #expect(throws: (any Error).self) {
            try await resumed.adoptStopped(paths: fixture.paths,
                                           catalogue: fixture.legacyCatalogue,
                                           target: fixture.target)
        }

        // The same adoption row, gate and phase survive; the corrupted projection,
        // archive, sentinel and every foreign row are untouched.
        let after = try #require(try await fixture.directory.legacyAdoption())
        #expect(after.id == row.id)
        #expect(after.phase == boundary.crashPhase)
        let snapshot = try await fixture.directory.snapshot()
        #expect(snapshot.maintenanceID == row.id)
        #expect(try fixture.targetStore(readOnly: true).legacyImportMarker()?.state
                == boundary.markerState)
        #expect(try sqliteScalar(targetDatabase, "SELECT count(*) FROM records") == recordsBefore)
        #expect(try sqliteScalar(targetDatabase, "SELECT count(*) FROM attempts") == attemptsBefore)
        #expect(try storedImportCorruptionState(corruption, database: targetDatabase,
                                                recordID: records[0].id) == preserved)
        #expect(try sha256(targetDatabase) == targetHash)
        #expect(try sha256(
            try await fixture.archiveDirectory().appendingPathComponent("sessions.sqlite"))
                == archiveHash)
        #expect(try sqliteVersion(
            fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite"))
                == LegacyHostAdoption.sentinelVersion)
        if boundary == .pending {
            #expect(try await fixture.directory.route(records[0].id) == nil)
        } else {
            #expect(try await fixture.directory.route(records[0].id) != nil)
        }
        withExtendedLifetime(targetStore) {}
    }

    @Test func unchangedCompleteResumeMatchesProductionTerminalLookupAndContext() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        let records = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let first = fixture.adoption(registration: registration, crash: CrashBox(.imported))
        await #expect(throws: (any Error).self) {
            try await first.adoptStopped(paths: fixture.paths,
                                         catalogue: fixture.legacyCatalogue,
                                         target: fixture.target)
        }
        let row = try #require(try await fixture.directory.legacyAdoption())
        #expect(row.phase == .imported)

        let resumed = fixture.adoption(registration: registration)
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)

        let store = try fixture.targetStore()
        let normalized = SessionStore.normalizedLegacyImport(records)
        for wanted in normalized {
            let found = try #require(try store.record(terminalID: wanted.terminal.id))
            #expect(found == wanted)
            #expect(try store.upgradeContextRevision(recordID: wanted.id) == 0)
        }
        // Re-saving the same normalized row must keep the production context
        // revision: it proves the stored fingerprint matches save's own formula.
        for wanted in normalized { try store.save(wanted) }
        for wanted in normalized {
            #expect(try store.upgradeContextRevision(recordID: wanted.id) == 0)
            #expect(try store.record(terminalID: wanted.terminal.id)?.id == wanted.id)
        }
        #expect(try store.count() == records.count)

        // A completed adoption is a no-op and never imports again.
        try await resumed.adoptStopped(paths: fixture.paths,
                                       catalogue: fixture.legacyCatalogue,
                                       target: fixture.target)
        #expect(try store.count() == records.count)
    }

    @Test func unknownLegacyDefinitionsAreRefusedIntact() async throws {
        let mutations = [
            "ALTER TABLE records ADD COLUMN extra TEXT",
            "DROP INDEX records_updated; CREATE INDEX records_updated ON records(updated, id)",
            "CREATE TRIGGER legacy_extra AFTER INSERT ON records BEGIN SELECT 1; END",
        ]
        for mutation in mutations {
            let fixture = try await LegacyAdoptionFixture()
            defer { fixture.remove() }
            _ = try fixture.writeLegacyRecords(1)
            let sourceDatabase = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
            try executeSQLite(sourceDatabase, mutation)
            let sourceHash = try sha256(sourceDatabase)
            let registration = RegistrationEvidenceBox(.notRegistered)
            let adoption = fixture.adoption(registration: registration)
            #expect(try await adoption.inspect(paths: fixture.paths,
                                                catalogue: fixture.legacyCatalogue)
                == .blocked(.incompatibleSchema))
            await #expect(throws: (any Error).self) {
                try await adoption.adoptStopped(paths: fixture.paths,
                                                catalogue: fixture.legacyCatalogue,
                                                target: fixture.target)
            }
            #expect(try sha256(sourceDatabase) == sourceHash)
            #expect(try await fixture.directory.legacyAdoption() == nil)
            #expect(!FileManager.default.fileExists(
                atPath: fixture.hostDirectory.appendingPathComponent("LegacyAdoptions").path))
            #expect(try fixture.targetStore(readOnly: true).count() == 0)
        }
    }

    @Test(.enabled(if: LegacyBinaryFixture.url != nil,
                   "actual preserved legacy base binary unavailable; set MUXHAVEN_LEGACY_HOST_FIXTURE"))
    func sentinelBlocksAnActualLegacyBinary() async throws {
        let fixture = try await LegacyAdoptionFixture()
        defer { fixture.remove() }
        _ = try fixture.writeLegacyRecords(2)
        let registration = RegistrationEvidenceBox(.notRegistered)
        let adoption = fixture.adoption(registration: registration)
        try await adoption.adoptStopped(paths: fixture.paths,
                                        catalogue: fixture.legacyCatalogue,
                                        target: fixture.target)
        let binary = try #require(LegacyBinaryFixture.url)
        let source = fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite")
        #expect(try sqliteVersion(source) == LegacyHostAdoption.sentinelVersion)
        #expect(try sha256(binary) == LegacyBinaryFixture.expectedSHA256)
        #expect(privateFileSize(binary) == Int64(LegacyBinaryFixture.expectedSize))

        let home = fixture.root.appendingPathComponent("LegacyHome", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = binary
        process.arguments = ["--namespace", fixture.namespace,
                             "--storage-path", fixture.legacyCatalogue.path,
                             "--socket-base", fixture.runtimeBase.path]
        process.environment = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin",
            "SHELL": "/bin/zsh",
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "TMPDIR": fixture.root.path,
        ]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer { stopOwnedLegacyChild(process) }
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if process.isRunning {
            stopOwnedLegacyChild(process)
            Issue.record("The owned legacy binary did not exit before its deadline")
            #expect(!process.isRunning)
            return
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        #expect(process.terminationStatus == 1)
        #expect(text.contains("could not start"))
        #expect(try sqliteVersion(source) == LegacyHostAdoption.sentinelVersion)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.legacyCatalogue.appendingPathComponent("sessions.sqlite-wal").path))
    }
}
#endif
