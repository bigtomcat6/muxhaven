import Foundation
import MuxHavenCore
#if canImport(Darwin)
import CryptoKit
import CSQLite
import MuxHavenIngress
import Darwin
#endif

/// Durable, one-way progress of the single legacy catalogue adoption.
public enum LegacyAdoptionPhase: String, Codable, CaseIterable, Sendable {
    case prepared, archived, sentinelPublished, imported, adopted
}

/// A completed durable sync/rename step. Tests inject a failure after the real
/// operation to prove the adoption refuses to advance its phase on a filesystem
/// error; production has no side effect at this boundary.
package enum LegacyAdoptionDurabilityPoint: Sendable {
    case archiveHierarchy, sourceDirectory
}

/// What a client may do with the legacy singleton right now. Only `adopted`
/// permits managed routing; `ready` means the source is stopped and
/// unregistered but no adoption has been started.
public enum LegacyAdoptionState: Equatable, Sendable {
    case waitingForSafeStop
    case ready
    case adopted
    case blocked(HostLifecycleIssue)
}

/// Read-only classification of the legacy catalogue location. Discovery uses it
/// before composition allocates anything; it never creates or migrates the
/// directory, database or sidecars.
public enum LegacyCatalogueEvidence: Equatable, Sendable {
    /// No catalogue database and no sidecar or foreign entry.
    case absent
    /// A valid schema-1 catalogue, including one with zero records.
    case schema1(hostID: UUID, recordCount: Int)
    /// The adoption sentinel version is present. Only the managed directory's
    /// adoption row may authorize it; without that row it is foreign state.
    case sentinel
    /// The catalogue may need WAL replay. Not schema, identity or content proof.
    case walRecoveryRequired
    /// The location exists but cannot be verified as either state.
    case unresolved
}

/// Archives, imports and retires the former singleton exactly once.
///
/// `adoptStopped` requires positive source unregistration evidence and the
/// original instance's exclusive lock before its first write. That lock covers
/// backup, sentinel publication, idempotent import and the final directory
/// marker. The managed target can decline its own idle-stop RPC. Registration
/// evidence comes from the Mac owner.
#if canImport(Darwin)
public actor LegacyHostAdoption {
    public typealias RegistrationEvidence = @Sendable () async -> HostServiceRegistration?
    public typealias PhaseObserver = @Sendable (LegacyAdoptionPhase) throws -> Void
    package typealias TargetPaths = @Sendable (HostRuntimeRecord) throws -> HostServiceEndpoints
    package typealias DurabilityObserver = @Sendable (LegacyAdoptionDurabilityPoint) throws -> Void

    static let sentinelVersion: Int64 = 2_147_483_647
    private static let adoptionDirectoryName = "LegacyAdoptions"
    private static let archiveDirectoryName = "Archive"
    private static let archiveFileName = "sessions.sqlite"
    private static let sourceDatabaseName = "sessions.sqlite"
    private static let maximumImportRecords = 100_000

    private let directory: HostDirectoryStore
    private let registrationEvidence: RegistrationEvidence
    private let targetPaths: TargetPaths
    private let phaseObserver: PhaseObserver?
    private let durabilityObserver: DurabilityObserver?

    /// Production init deliberately has no registration authority. The owning
    /// Mac target supplies typed observed evidence through the package init.
    public init(directory: HostDirectoryStore) {
        self.directory = directory
        registrationEvidence = { nil }
        targetPaths = {
            HostServiceEndpoints(
                primary: try HostServicePaths.managed(
                    namespace: $0.namespace, build: $0.key,
                    base: FileManager.default.temporaryDirectory),
                companions: [])
        }
        phaseObserver = nil
        durabilityObserver = nil
    }

    package init(directory: HostDirectoryStore,
                 registrationEvidence: @escaping RegistrationEvidence,
                 targetPaths: TargetPaths? = nil,
                 phaseObserver: PhaseObserver? = nil,
                 durabilityObserver: DurabilityObserver? = nil) {
        self.directory = directory
        self.registrationEvidence = registrationEvidence
        self.targetPaths = targetPaths ?? { target in
            HostServiceEndpoints(
                primary: try HostServicePaths.managed(
                    namespace: target.namespace, build: target.key,
                    base: FileManager.default.temporaryDirectory),
                companions: [])
        }
        self.phaseObserver = phaseObserver
        self.durabilityObserver = durabilityObserver
    }

    // MARK: - Inspection

    public func inspect(paths: HostServicePaths, catalogue: URL) async throws
        -> LegacyAdoptionState {
        do {
            let row = try await directory.legacyAdoption()
            if let row {
                return try await inspectExisting(row, paths: paths, catalogue: catalogue)
            }
            if try Self.userVersion(catalogue: catalogue) == Self.sentinelVersion {
                // A marker without the directory's adoption row is foreign; never
                // treat an empty sentinel catalogue as a fresh legacy source.
                return .blocked(.incompatibleSchema)
            }
            let registration = await registrationEvidence()
            guard registration == .notRegistered else { return .waitingForSafeStop }
            guard HostServiceOwnership.lockState(paths: paths) == .available else {
                return .waitingForSafeStop
            }
            _ = try Self.sourceSnapshot(catalogue: catalogue)
            return .ready
        } catch {
            return .blocked(Self.issue(error))
        }
    }

    /// Classify the catalogue without creating, opening for write or migrating
    /// it. An empty or absent location is not installation evidence; a
    /// zero-record schema-1 database is.
    public static func catalogueEvidence(at catalogue: URL) -> LegacyCatalogueEvidence {
        let database = catalogue.appendingPathComponent(sourceDatabaseName)
        var info = stat()
        if lstat(database.path, &info) != 0 {
            guard errno == ENOENT, catalogueAncestorsAreTrusted(catalogue) else {
                return .unresolved
            }
            return directoryIsAbsentOrEmpty(catalogue) ? .absent : .unresolved
        }
        guard catalogueAncestorsAreTrusted(catalogue),
              let directory = try? IngressDirectory(catalogue, create: false),
              let before = catalogueProbeSnapshot(directory, named: catalogue),
              before.database == CatalogueProbeFile(info) else {
            return .unresolved
        }
        let result: LegacyCatalogueEvidence
        if let wal = before.wal, wal.info.st_size > 0 {
            result = plausibleWAL(in: directory, file: wal)
                ? immutableEvidence(in: directory, needsWALRecovery: true) : .unresolved
        } else {
            result = immutableEvidence(in: directory, needsWALRecovery: false)
        }
        // Immutable SQLite deliberately ignores concurrent edits. Discard a
        // read if the database, directory or any sidecar changed around it.
        guard catalogueProbeSnapshot(directory, named: catalogue) == before else {
            return .unresolved
        }
        return result
    }

    private struct CatalogueProbeFile: Equatable {
        let info: stat

        init(_ info: stat) { self.info = info }

        static func == (lhs: Self, rhs: Self) -> Bool {
            let a = lhs.info, b = rhs.info
            return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_gen == b.st_gen
                && a.st_size == b.st_size && a.st_mode == b.st_mode
                && a.st_uid == b.st_uid && a.st_nlink == b.st_nlink
                && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
                && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
                && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec
                && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        }
    }

    private struct CatalogueProbeSnapshot: Equatable {
        let directory: CatalogueProbeFile
        let database: CatalogueProbeFile
        let wal: CatalogueProbeFile?
        let sharedMemory: CatalogueProbeFile?
    }

    private static func catalogueProbeSnapshot(_ directory: IngressDirectory, named catalogue: URL)
        -> CatalogueProbeSnapshot? {
        var pinned = stat(), named = stat(), journal = stat()
        guard catalogueAncestorsAreTrusted(catalogue), fstat(directory.fd, &pinned) == 0,
              pinned.st_mode & S_IFMT == S_IFDIR, pinned.st_uid == geteuid(),
              pinned.st_mode & 0o7777 == 0o700,
              fstatat(directory.fd, sourceDatabaseName + "-journal", &journal, AT_SYMLINK_NOFOLLOW) != 0,
              errno == ENOENT else { return nil }

        func file(_ suffix: String) throws -> CatalogueProbeFile? {
            var info = stat()
            if fstatat(directory.fd, sourceDatabaseName + suffix, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw HostLifecycleIssue.storageUnavailable
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_mode & 0o7777 == 0o600 else {
                throw HostLifecycleIssue.storageUnavailable
            }
            return CatalogueProbeFile(info)
        }

        do {
            guard let database = try file("") else { return nil }
            let wal = try file("-wal"), sharedMemory = try file("-shm")
            guard wal != nil || sharedMemory == nil,
                  lstat(catalogue.path, &named) == 0,
                  CatalogueProbeFile(pinned) == CatalogueProbeFile(named) else { return nil }
            return CatalogueProbeSnapshot(directory: CatalogueProbeFile(named), database: database,
                                          wal: wal, sharedMemory: sharedMemory)
        } catch {
            return nil
        }
    }

    /// Recognize a possible SQLite WAL, not a valid replay. Only independent
    /// registration evidence can make this routable; SQLite on the owner will
    /// validate and recover the log. No frames are interpreted here.
    private static func plausibleWAL(in directory: IngressDirectory, file: CatalogueProbeFile) -> Bool {
        let fd = openat(directory.fd, sourceDatabaseName + "-wal", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        var header = [UInt8](repeating: 0, count: 32)
        guard fstat(fd, &info) == 0, CatalogueProbeFile(info) == file,
              pread(fd, &header, header.count, 0) == header.count else { return false }
        func word(at offset: Int) -> UInt32 {
            header[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
        }
        let magic = word(at: 0), pageSize = word(at: 8)
        return (magic == 0x377f0682 || magic == 0x377f0683) && word(at: 4) == 3_007_000
            && (512...65_536).contains(pageSize) && pageSize.nonzeroBitCount == 1
            && info.st_size >= 32 + 24 + Int64(pageSize)
    }

    /// Even a WAL-mode database with no sidecars can cause ordinary read-only
    /// SQLite to create them. Immutable mode never opens a shared-memory index
    /// or takes locks. If frames may exist, the base version can only veto
    /// routing (e.g. a foreign sentinel); it cannot certify the catalogue.
    private static func immutableEvidence(in directory: IngressDirectory, needsWALRecovery: Bool)
        -> LegacyCatalogueEvidence {
        let uri = directory.url.appendingPathComponent(sourceDatabaseName).absoluteString + "?immutable=1"
        var handle: OpaquePointer?
        guard sqlite3_open_v2(uri, &handle,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX |
                              SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return .unresolved
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, "PRAGMA temp_store=MEMORY", nil, nil, nil) == SQLITE_OK else {
            return .unresolved
        }
        guard let version = scalarInt64(handle, "PRAGMA user_version") else { return .unresolved }
        if needsWALRecovery { return version == 0 || version == 1 ? .walRecoveryRequired : .unresolved }
        if version == sentinelVersion { return .sentinel }
        guard version == 1 else { return .unresolved }
        do { try SessionStore.verifySchemaVersion1(handle) }
        catch { return .unresolved }
        guard let count = scalarInt64(handle, "SELECT count(*) FROM records"),
              count >= 0, count <= Int64(maximumImportRecords) else {
            return .unresolved
        }
        do {
            for payload in try payloadPage(handle, count: Int(count)) {
                _ = try JSONDecoder().decode(RetainedSession.self, from: payload)
            }
        } catch {
            return .unresolved
        }
        let identities = strings(handle, "SELECT value FROM meta WHERE key = 'hostID'")
        guard identities.count == 1, let hostID = UUID(uuidString: identities[0]) else {
            return .unresolved
        }
        return .schema1(hostID: hostID, recordCount: Int(count))
    }

    private static func payloadPage(_ database: OpaquePointer, count: Int) throws -> [Data] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, """
              SELECT payload FROM records
              ORDER BY active DESC, updated DESC, id LIMIT ?
              """, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_int64(statement, 1, Int64(min(max(count, 1), 200))) == SQLITE_OK else {
            throw HostLifecycleIssue.storageUnavailable
        }
        var payloads: [Data] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(statement, 0) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                payloads.append(Data(bytes: bytes,
                                     count: Int(sqlite3_column_bytes(statement, 0))))
            case SQLITE_DONE:
                return payloads
            default:
                throw HostLifecycleIssue.storageUnavailable
            }
        }
    }

    /// A missing catalogue is affirmative absence only when every existing
    /// ancestor below the `MuxHaven` root is one of our private directories. A
    /// dangling `Instances`/`Sessions` symlink otherwise turns the final
    /// `lstat` into ENOENT and would be mistaken for a fresh install.
    private static func catalogueAncestorsAreTrusted(_ catalogue: URL) -> Bool {
        var current = catalogue.deletingLastPathComponent()
        var checks: [URL] = []
        while true {
            checks.append(current)
            if current.lastPathComponent == "MuxHaven" { break }
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { return false }
            current = parent
        }
        for check in checks.reversed() {
            var info = stat()
            if lstat(check.path, &info) != 0 { return errno == ENOENT }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o700 else { return false }
        }
        return true
    }

    private static func directoryIsAbsentOrEmpty(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o700 else { return false }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return false
        }
        return entries.isEmpty
    }

    private func inspectExisting(_ row: HostDirectoryStore.LegacyAdoptionRow,
                                 paths: HostServicePaths,
                                 catalogue: URL) async throws -> LegacyAdoptionState {
        if row.phase == .adopted {
            try await validateAdopted(row, catalogue: catalogue)
            return .adopted
        }
        guard let target = try await targetRuntime(row.target),
              target.phase != .retired, target.phase != .retiring else {
            return .blocked(.invalidRuntime)
        }
        switch row.phase {
        case .prepared:
            break
        case .archived, .sentinelPublished, .imported:
            try validateArchive(row)
        case .adopted:
            break
        }
        if row.phase == .sentinelPublished || row.phase == .imported {
            guard try Self.userVersion(catalogue: catalogue) == Self.sentinelVersion else {
                return .blocked(.incompatibleSchema)
            }
        }
        // Once the marker is published an old executable cannot reopen the
        // catalogue, so a later registration race does not invalidate resume.
        if row.phase == .prepared || row.phase == .archived {
            guard await registrationEvidence() == .notRegistered else {
                return .waitingForSafeStop
            }
            guard HostServiceOwnership.lockState(paths: paths) == .available else {
                return .waitingForSafeStop
            }
        }
        if row.phase == .archived, try !Self.isPublishedSentinel(catalogue: catalogue) {
            try validateSourceMatchesArchive(row, catalogue: catalogue)
        }
        return .ready
    }

    // MARK: - Adoption

    public func adoptStopped(paths: HostServicePaths, catalogue: URL,
                             target: HostRuntimeRecord) async throws {
        try await adoptStopped(paths: paths, catalogue: catalogue, target: target) { paths in
            // Ordinary entry owns its lock: the exclusive source instance lock
            // is acquired here, just before the first authoritative effect, and
            // released on every exit.
            do {
                return try HostServiceOwnership.acquireExistingForRetirement(paths: paths)
            } catch {
                throw HostLifecycleIssue.unavailable
            }
        }
    }

    /// Explicit safe-stop entry: the caller already holds the original instance
    /// lock for this exact source. Reusing it avoids opening a second file
    /// description, which `flock` would refuse inside the same process. The
    /// borrowed proof must be this exact path with its original lock/path
    /// identity; a foreign source, renamed lock or missing ownership refuses
    /// before any durable effect. The borrowed object is not retained here.
    package func adoptStopped(paths: HostServicePaths, catalogue: URL,
                              target: HostRuntimeRecord,
                              borrowing ownership: HostServiceOwnership) async throws {
        try await adoptStopped(paths: paths, catalogue: catalogue, target: target) { paths in
            guard ownership.paths.directory == paths.directory,
                  ownership.paths.namespace == paths.namespace else {
                throw HostLifecycleIssue.wrongOwner
            }
            do {
                try ownership.validateOriginalIdentity()
            } catch {
                throw HostLifecycleIssue.unavailable
            }
            return ownership
        }
    }

    /// Shared transaction. `acquire` runs at the exact point the ordinary entry
    /// used to take its flock: after the pre-lock registration/row checks and
    /// before the authoritative recheck, source snapshot and durable phases.
    private func adoptStopped(
        paths: HostServicePaths, catalogue: URL, target: HostRuntimeRecord,
        acquire: (HostServicePaths) throws -> HostServiceOwnership
    ) async throws {
        var row = try await directory.legacyAdoption()
        if let row, row.phase == .adopted {
            guard row.target == target.key else { throw HostLifecycleIssue.wrongOwner }
            try await validateAdopted(row, catalogue: catalogue)
            return
        }
        guard await registrationEvidence() == .notRegistered else {
            throw await registrationFailure()
        }
        if let row {
            guard row.target == target.key else { throw HostLifecycleIssue.wrongOwner }
        }

        // The exclusive source lock is the ownership proof for every destructive
        // or authoritative effect. A busy source is refused before any directory
        // row or allocation gate is written.
        let ownership = try acquire(paths)
        defer { withExtendedLifetime(ownership) {} }

        let requiresRegistrationGate = row.map {
            $0.phase == .prepared || $0.phase == .archived
        } ?? true
        if requiresRegistrationGate {
            // Recheck registration under the owned lock before creating a new
            // durable row; a concurrent legacy registration refuses here.
            guard await registrationEvidence() == .notRegistered else {
                throw await registrationFailure()
            }
        }

        // The snapshot is taken only while the original instance lock is held, so
        // an old GUI cannot stop between observation and the consistent backup.
        var source: SourceSnapshot?
        switch row?.phase {
        case nil, .prepared:
            source = try Self.sourceSnapshot(catalogue: catalogue)
        case .archived:
            if try !Self.isPublishedSentinel(catalogue: catalogue) {
                source = try Self.sourceSnapshot(catalogue: catalogue)
            }
        case .sentinelPublished, .imported, .adopted:
            break
        }

        if row == nil {
            let prepared = try await directory.beginLegacyAdoption(
                id: UUID(), target: target, sourceHostID: source?.hostID,
                sourceRecordCount: source?.count ?? 0)
            row = prepared
            try await observed(prepared)
        }
        guard let adoption = row else { throw HostLifecycleIssue.unavailable }

        var current = try await currentRow(id: adoption.id)
        if current.phase == .prepared {
            let archived = try await archiveIfNeeded(current, catalogue: catalogue,
                                                     source: source)
            current = try await directory.recordLegacyArchive(
                id: current.id, relativePath: archived.path, sha256: archived.sha256,
                size: archived.size, sourceHostID: current.sourceHostID,
                recordCount: current.sourceRecordCount)
            try await observed(current)
        }

        if current.phase == .archived {
            try validateArchive(current)
            if try Self.isPublishedSentinel(catalogue: catalogue) {
                // The sentinel rename completed before its phase commit. The
                // archive is already complete; finish the directory sync and
                // record the phase instead of trying to search for the old rows.
                try Self.finishPublishedSentinel(catalogue: catalogue)
                try durabilityObserver?(.sourceDirectory)
            } else {
                try validateSourceMatchesArchive(current, catalogue: catalogue)
                try await publishSentinel(current, catalogue: catalogue,
                                          sourceStillPresent: current.sourceHostID != nil)
            }
            current = try await directory.recordLegacySentinelPublished(id: current.id)
            try await observed(current)
        }

        guard current.phase == .sentinelPublished || current.phase == .imported else {
            throw HostLifecycleIssue.staleReview
        }
        guard try Self.userVersion(catalogue: catalogue) == Self.sentinelVersion else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        try await finishAdoption(current, target: target, catalogue: catalogue)
    }

    // MARK: - Source evidence

    private struct SourceSnapshot {
        let hostID: UUID
        let count: Int
        /// Complete logical content of the SQLite database including pages that
        /// are still only visible through the WAL. HostID/count alone cannot
        /// distinguish a record replacement or metadata rewrite.
        let contentDigest: String
    }

    private static func sourceSnapshot(catalogue: URL) throws -> SourceSnapshot? {
        let database = catalogue.appendingPathComponent(sourceDatabaseName)
        var info = stat()
        if lstat(database.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw HostLifecycleIssue.storageUnavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o600 else {
            throw HostLifecycleIssue.storageUnavailable
        }
        let store = try SessionStore(directory: catalogue, readOnly: true)
        let count = try store.count()
        guard count >= 0, count <= maximumImportRecords else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        _ = try store.page(limit: min(max(count, 1), 200), offset: 0)
        return SourceSnapshot(hostID: store.hostID, count: count,
                              contentDigest: try legacyContentDigest(at: database))
    }

    private func validateSourceMatchesArchive(
        _ row: HostDirectoryStore.LegacyAdoptionRow, catalogue: URL
    ) throws {
        guard let expectedHost = row.sourceHostID else {
            guard row.sourceRecordCount == 0,
                  try Self.sourceSnapshot(catalogue: catalogue) == nil else {
                throw HostLifecycleIssue.staleReview
            }
            return
        }
        guard let source = try Self.sourceSnapshot(catalogue: catalogue),
              source.hostID == expectedHost, source.count == row.sourceRecordCount,
              let relativeText = row.archiveRelativePath,
              let relative = try? Self.safeRelativePath(relativeText) else {
            throw HostLifecycleIssue.staleReview
        }
        let directory = try Self.privateExistingDirectory(
            archiveDirectory(relative: relative))
        let archiveDigest = try Self.legacyContentDigest(
            at: directory.appendingPathComponent(Self.archiveFileName))
        guard source.contentDigest == archiveDigest else {
            throw HostLifecycleIssue.staleReview
        }
    }

    private static func isPublishedSentinel(catalogue: URL) throws -> Bool {
        guard try userVersion(catalogue: catalogue) == sentinelVersion else { return false }
        let database = catalogue.appendingPathComponent(sourceDatabaseName)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_close(handle) }
        guard strings(handle, "PRAGMA integrity_check") == ["ok"],
              scalarInt64(handle, """
                  SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'
                  """) == 0 else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return true
    }

    /// A crash after the sentinel rename leaves the old sidecars behind. The
    /// archive is already complete, so remove only regular private sidecars and
    /// make the source directory entry durable before recording the phase.
    private static func finishPublishedSentinel(catalogue: URL) throws {
        let directory: IngressDirectory
        do { directory = try IngressDirectory(catalogue, create: false) }
        catch { throw HostLifecycleIssue.storageUnavailable }
        for suffix in ["-wal", "-shm"] {
            var info = stat()
            if fstatat(directory.fd, sourceDatabaseName + suffix, &info,
                       AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      info.st_nlink == 1 else {
                    throw HostLifecycleIssue.storageUnavailable
                }
                guard unlinkat(directory.fd, sourceDatabaseName + suffix, 0) == 0 else {
                    throw HostLifecycleIssue.storageUnavailable
                }
            } else if errno != ENOENT {
                throw HostLifecycleIssue.storageUnavailable
            }
        }
        guard fsync(directory.fd) == 0 else {
            throw HostLifecycleIssue.storageUnavailable
        }
    }

    // MARK: - Archive

    private struct ArchiveEvidence {
        let path: String?
        let sha256: String?
        let size: Int64?
    }

    private func archiveIfNeeded(_ row: HostDirectoryStore.LegacyAdoptionRow,
                                 catalogue: URL,
                                 source: SourceSnapshot?) async throws -> ArchiveEvidence {
        let adoptionRoot = try adoptionDirectory(row.id)
        let archiveRoot = adoptionRoot.appendingPathComponent(Self.archiveDirectoryName,
                                                               isDirectory: true)
        let finalDatabase = archiveRoot.appendingPathComponent(Self.archiveFileName)
        _ = try Self.preparePrivateDirectory(archiveRoot)
        guard let source else {
            guard row.sourceHostID == nil, row.sourceRecordCount == 0 else {
                throw HostLifecycleIssue.staleReview
            }
            if FileManager.default.fileExists(atPath: finalDatabase.path) {
                throw HostLifecycleIssue.staleReview
            }
            return ArchiveEvidence(path: nil, sha256: nil, size: nil)
        }

        if FileManager.default.fileExists(atPath: finalDatabase.path) {
            // A crash after rename but before the directory phase update resumes
            // from the completed private archive rather than recopying a live file.
            try Self.validateLegacyDatabase(at: archiveRoot, expectedHostID: source.hostID,
                                            count: source.count)
            guard try Self.legacyContentDigest(at: finalDatabase) == source.contentDigest else {
                throw HostLifecycleIssue.staleReview
            }
            try Self.fsyncFile(finalDatabase)
            try Self.syncArchiveHierarchy(archiveRoot, hostDirectory: directory.hostDirectoryURL)
            try durabilityObserver?(.archiveHierarchy)
            let digest = try Self.digest(finalDatabase)
            return ArchiveEvidence(
                path: Self.relativeArchivePath(row.id),
                sha256: digest.sha256, size: digest.size)
        }

        let temporary = archiveRoot.appendingPathComponent(".archive-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Self.consistentBackup(from: catalogue.appendingPathComponent(Self.sourceDatabaseName),
                                  to: temporary)
        try Self.setPrivateFileMode(temporary)
        try Self.validateLegacyDatabaseFile(at: temporary, expectedHostID: source.hostID,
                                            count: source.count)
        guard try Self.legacyContentDigest(at: temporary) == source.contentDigest else {
            throw HostLifecycleIssue.staleReview
        }
        try Self.fsyncFile(temporary)
        guard rename(temporary.path, finalDatabase.path) == 0 else {
            throw HostLifecycleIssue.storageUnavailable
        }
        try Self.syncArchiveHierarchy(archiveRoot, hostDirectory: directory.hostDirectoryURL)
        try durabilityObserver?(.archiveHierarchy)
        let digest = try Self.digest(finalDatabase)
        return ArchiveEvidence(path: Self.relativeArchivePath(row.id),
                               sha256: digest.sha256, size: digest.size)
    }

    private static func syncArchiveHierarchy(_ archiveRoot: URL,
                                             hostDirectory: URL) throws {
        let adoptionRoot = archiveRoot.deletingLastPathComponent()
        let root = adoptionRoot.deletingLastPathComponent()
        for directory in [archiveRoot, adoptionRoot, root, hostDirectory] {
            try syncDirectory(directory)
        }
    }

    private static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostLifecycleIssue.storageUnavailable }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            throw HostLifecycleIssue.storageUnavailable
        }
        guard fsync(descriptor) == 0 else { throw HostLifecycleIssue.storageUnavailable }
    }

    private static func consistentBackup(from source: URL, to destination: URL) throws {
        var sourceDatabase: OpaquePointer?
        guard sqlite3_open_v2(source.path, &sourceDatabase,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let sourceDatabase else {
            if let sourceDatabase { sqlite3_close(sourceDatabase) }
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_close(sourceDatabase) }
        var destinationDatabase: OpaquePointer?
        guard sqlite3_open_v2(destination.path, &destinationDatabase,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE |
                              SQLITE_OPEN_EXCLUSIVE | SQLITE_OPEN_FULLMUTEX |
                              SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let destinationDatabase else {
            if let destinationDatabase { sqlite3_close(destinationDatabase) }
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_close(destinationDatabase) }
        guard let backup = sqlite3_backup_init(destinationDatabase, "main",
                                               sourceDatabase, "main") else {
            throw HostLifecycleIssue.storageUnavailable
        }
        let status = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard status == SQLITE_DONE, finish == SQLITE_OK else {
            throw HostLifecycleIssue.storageUnavailable
        }
        guard sqlite3_exec(destinationDatabase, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK else {
            throw HostLifecycleIssue.storageUnavailable
        }
    }

    private static func validateLegacyDatabase(at directory: URL,
                                               expectedHostID: UUID, count: Int) throws {
        try validateLegacyDatabaseFile(
            at: directory.appendingPathComponent(archiveFileName),
            expectedHostID: expectedHostID, count: count)
    }

    /// The archive is validated before it is published and again whenever it is
    /// read. This duplicates no catalogue writer: it only verifies the exact
    /// legacy schema/identity/count that the production read-only store accepts.
    private static func validateLegacyDatabaseFile(at database: URL,
                                                   expectedHostID: UUID,
                                                   count expectedCount: Int) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw HostLifecycleIssue.incompatibleSchema
        }
        defer { sqlite3_close(handle) }
        guard scalarInt64(handle, "PRAGMA user_version") == 1 else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        guard strings(handle, "PRAGMA integrity_check") == ["ok"] else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        // Reuse the owning catalogue's exact schema-1 verifier: DDL, columns,
        // constraints, indexes and the complete object set (so views/triggers
        // cannot be silently carried into the archive/import).
        do { try SessionStore.verifySchemaVersion1(handle) }
        catch { throw HostLifecycleIssue.incompatibleSchema }
        let hostIDs = strings(handle, "SELECT value FROM meta WHERE key = 'hostID'")
        guard hostIDs.count == 1, UUID(uuidString: hostIDs[0]) == expectedHostID,
              scalarInt64(handle, "SELECT count(*) FROM records") == Int64(expectedCount) else {
            throw HostLifecycleIssue.staleReview
        }
    }

    private static func scalarInt64(_ database: OpaquePointer, _ sql: String) -> Int64? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    private static func strings(_ database: OpaquePointer, _ sql: String) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_text(statement, 0) else { return [] }
            values.append(String(cString: bytes))
        }
        return values
    }

    /// Hash every legacy row and column in a deterministic order. SQLite reads
    /// the WAL-visible state, so a `.sqlite` main-file hash is deliberately not
    /// used to compare a live source with its archived snapshot.
    private static func legacyContentDigest(at database: URL) throws -> String {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_close(handle) }
        guard scalarInt64(handle, "PRAGMA user_version") == 1,
              strings(handle, "PRAGMA integrity_check") == ["ok"] else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        do { try SessionStore.verifySchemaVersion1(handle) }
        catch { throw HostLifecycleIssue.incompatibleSchema }

        var hash = SHA256()
        try hashLegacyRows(handle, table: "meta",
                           sql: "SELECT key, value FROM meta ORDER BY key, value", into: &hash)
        try hashLegacyRows(handle, table: "records",
                           sql: """
                               SELECT id, terminal, active, generation, updated, payload
                               FROM records ORDER BY id
                               """, into: &hash)
        try hashLegacyRows(handle, table: "attempts",
                           sql: "SELECT terminal, record_id, payload FROM attempts ORDER BY terminal",
                           into: &hash)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hashLegacyRows(_ database: OpaquePointer, table: String,
                                       sql: String, into hash: inout SHA256) throws {
        try updateHash(&hash, tag: 6, data: Data(table.utf8))
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_finalize(statement) }
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW else { throw HostLifecycleIssue.storageUnavailable }
            try updateHash(&hash, tag: 7, data: Data())
            let columnCount = sqlite3_column_count(statement)
            for index in 0..<columnCount {
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER:
                    var value = UInt64(bitPattern: sqlite3_column_int64(statement, index))
                    try withUnsafeBytes(of: &value) {
                        try updateHash(&hash, tag: 1, data: Data($0))
                    }
                case SQLITE_FLOAT:
                    var value = sqlite3_column_double(statement, index).bitPattern
                    try withUnsafeBytes(of: &value) {
                        try updateHash(&hash, tag: 2, data: Data($0))
                    }
                case SQLITE_TEXT:
                    guard let bytes = sqlite3_column_text(statement, index) else {
                        throw HostLifecycleIssue.storageUnavailable
                    }
                    let data = Data(bytes: bytes,
                                    count: Int(sqlite3_column_bytes(statement, index)))
                    try updateHash(&hash, tag: 3, data: data)
                case SQLITE_BLOB:
                    guard let bytes = sqlite3_column_blob(statement, index) else {
                        throw HostLifecycleIssue.storageUnavailable
                    }
                    let data = Data(bytes: bytes,
                                    count: Int(sqlite3_column_bytes(statement, index)))
                    try updateHash(&hash, tag: 4, data: data)
                case SQLITE_NULL:
                    try updateHash(&hash, tag: 5, data: Data())
                default:
                    throw HostLifecycleIssue.storageUnavailable
                }
            }
        }
    }

    private static func updateHash(_ hash: inout SHA256, tag: UInt8,
                                   data: Data) throws {
        hash.update(data: Data([tag]))
        var length = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
        hash.update(data: data)
    }

    private func validateArchive(_ row: HostDirectoryStore.LegacyAdoptionRow) throws {
        guard let path = row.archiveRelativePath, let digest = row.archiveSHA256,
              let size = row.archiveSize else {
            guard row.sourceHostID == nil, row.sourceRecordCount == 0 else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return
        }
        guard let relative = try? Self.safeRelativePath(path),
              let expectedHost = row.sourceHostID else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        let directory = try Self.privateExistingDirectory(
            archiveDirectory(relative: relative))
        let database = directory.appendingPathComponent(Self.archiveFileName)
        let actual = try Self.digest(database)
        guard actual.sha256 == digest, actual.size == size else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        try Self.validateLegacyDatabase(
            at: directory, expectedHostID: expectedHost, count: row.sourceRecordCount)
    }

    // MARK: - Sentinel

    private func publishSentinel(_ row: HostDirectoryStore.LegacyAdoptionRow,
                                 catalogue: URL,
                                 sourceStillPresent: Bool) async throws {
        _ = try Self.preparePrivateDirectory(catalogue)
        let directory = try IngressDirectory(catalogue, create: false)
        let temporaryName = ".sentinel-" + UUID().uuidString
        let temporaryURL = catalogue.appendingPathComponent(temporaryName)
        defer {
            var current = stat()
            if fstatat(directory.fd, temporaryName, &current, AT_SYMLINK_NOFOLLOW) == 0 {
                _ = unlinkat(directory.fd, temporaryName, 0)
            }
        }
        try Self.createSentinelDatabase(at: temporaryURL)
        try Self.setPrivateFileMode(temporaryURL)
        try Self.fsyncFile(temporaryURL)

        var currentSource = stat()
        let sourcePresent = fstatat(directory.fd, Self.sourceDatabaseName, &currentSource,
                                    AT_SYMLINK_NOFOLLOW) == 0
        if sourceStillPresent {
            guard sourcePresent, currentSource.st_mode & S_IFMT == S_IFREG,
                  currentSource.st_uid == geteuid(), currentSource.st_nlink == 1,
                  currentSource.st_mode & 0o7777 == 0o600 else {
                throw HostLifecycleIssue.staleReview
            }
        } else if sourcePresent {
            // The archive was made from an absent source. A file that appeared
            // later is foreign and is never swapped into the archive's place.
            throw HostLifecycleIssue.staleReview
        }
        if sourcePresent {
            guard renameatx_np(directory.fd, temporaryName, directory.fd,
                               Self.sourceDatabaseName, UInt32(RENAME_SWAP)) == 0 else {
                throw HostLifecycleIssue.storageUnavailable
            }
            var swapped = stat()
            guard fstatat(directory.fd, temporaryName, &swapped, AT_SYMLINK_NOFOLLOW) == 0,
                  swapped.st_dev == currentSource.st_dev,
                  swapped.st_ino == currentSource.st_ino,
                  swapped.st_uid == currentSource.st_uid else {
                // A substituted source was never deleted. Put it back and fail.
                _ = renameatx_np(directory.fd, temporaryName, directory.fd,
                                 Self.sourceDatabaseName, UInt32(RENAME_SWAP))
                throw HostLifecycleIssue.storageUnavailable
            }
            _ = unlinkat(directory.fd, temporaryName, 0)
        } else {
            guard renameatx_np(directory.fd, temporaryName, directory.fd,
                               Self.sourceDatabaseName, UInt32(RENAME_EXCL)) == 0 else {
                throw HostLifecycleIssue.storageUnavailable
            }
        }
        // The archive is already complete. Old sidecars would otherwise be
        // considered for the sentinel database on the next legacy open.
        try Self.finishPublishedSentinel(catalogue: catalogue)
        try durabilityObserver?(.sourceDirectory)
        guard try Self.userVersion(catalogue: catalogue) == Self.sentinelVersion else {
            throw HostLifecycleIssue.incompatibleSchema
        }
    }

    private static func createSentinelDatabase(at url: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE |
                              SQLITE_OPEN_EXCLUSIVE | SQLITE_OPEN_FULLMUTEX |
                              SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, "PRAGMA user_version=\(sentinelVersion)", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(database, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK else {
            throw HostLifecycleIssue.storageUnavailable
        }
    }

    // MARK: - Import

    /// Hold the target instance lock from the first catalogue write through the
    /// exact import validation and final directory commit, including an
    /// `imported`-phase resume.
    private func finishAdoption(_ row: HostDirectoryStore.LegacyAdoptionRow,
                                target: HostRuntimeRecord, catalogue: URL) async throws {
        guard row.phase == .sentinelPublished || row.phase == .imported else {
            throw HostLifecycleIssue.staleReview
        }
        try await validateImportTarget(row, target: target)
        try validateArchive(row)
        let targetDirectory = try targetCatalogue(target)
        // Do not ask a live owner to stop unless its exact saved catalogue can
        // be read. The exclusive writer repeats the proof under the target lock.
        do {
            let existing = try SessionStore(directory: targetDirectory, readOnly: true,
                managed: true, namespace: target.namespace, layout: directory.managedSessionLayout)
            guard existing.hostID == target.hostID else { throw HostLifecycleIssue.wrongOwner }
        } catch {
            throw Self.issue(error)
        }
        let targetEndpoints: HostServiceEndpoints
        do {
            targetEndpoints = try self.targetPaths(target)
        } catch {
            throw HostLifecycleIssue.storageUnavailable
        }
        let targetOwnership = try await acquireImportTarget(target, endpoints: targetEndpoints)
        defer { withExtendedLifetime(targetOwnership) {} }

        try await validateImportTarget(row, target: target)
        do { try targetOwnership.validateOriginalIdentity() }
        catch { throw HostLifecycleIssue.unavailable }
        guard try targetCatalogue(target) == targetDirectory else { throw HostLifecycleIssue.storageUnavailable }
        let targetStore: SessionStore
        do {
            targetStore = try SessionStore(
                directory: targetDirectory, managed: true, namespace: target.namespace,
                layout: directory.managedSessionLayout, existingHostID: target.hostID)
            try targetStore.claimNamespace(target.namespace)
        } catch SessionStoreError.invalidRecord {
            throw HostLifecycleIssue.wrongOwner
        } catch {
            throw Self.issue(error)
        }
        guard targetStore.hostID == target.hostID else {
            throw HostLifecycleIssue.wrongOwner
        }

        var current = try await currentRow(id: row.id)
        let records = try loadArchiveRecords(current)
        let routes = try Self.legacyRoutes(records, target: target)
        if current.phase == .sentinelPublished {
            try performImport(current, records: records, targetStore: targetStore)
            try await directory.bindLegacyRecordRoutes(id: current.id, target: target,
                                                       routes: routes)
            current = try await directory.recordLegacyImported(id: current.id)
            try await observed(current)
        }

        guard current.phase == .imported else {
            throw HostLifecycleIssue.staleReview
        }
        try validateImported(current, target: target, store: targetStore, records: records)
        try await directory.validateLegacyRecordRoutes(id: current.id, target: target,
                                                       routes: routes)
        current = try await directory.commitLegacyAdoption(id: current.id,
                                                           expectedRoutes: routes)
        try await observed(current)
        try await validateAdopted(current, catalogue: catalogue)
    }

    private func validateImportTarget(_ row: HostDirectoryStore.LegacyAdoptionRow,
                                      target: HostRuntimeRecord) async throws {
        let snapshot = try await directory.snapshot()
        guard snapshot.maintenanceID == row.id else { throw HostLifecycleIssue.staleReview }
        guard row.target == target.key,
              let registered = snapshot.runtimes.first(where: { $0.key == target.key }),
              registered.hostID == target.hostID, registered.namespace == target.namespace,
              registered.bundleRelativePath == target.bundleRelativePath,
              registered.phase != .retired, registered.phase != .retiring else {
            throw HostLifecycleIssue.invalidRuntime
        }
    }

    private func acquireImportTarget(_ target: HostRuntimeRecord, endpoints: HostServiceEndpoints)
        async throws -> HostServiceOwnership {
        let active: HostServicePaths
        let identities: [HostServiceOwnership.OriginalLockIdentity?]
        do {
            active = try HostServicePaths.active(endpoints)
            identities = try endpoints.all.map { try HostServiceOwnership.originalIdentity(paths: $0) }
        } catch { throw HostLifecycleIssue.unavailable }

        switch HostServiceOwnership.executionState(paths: active) {
        case .idle:
            break
        case .unknown:
            throw HostLifecycleIssue.unavailable
        case .held:
            guard let index = endpoints.all.firstIndex(where: { $0.directory == active.directory }),
                  let original = identities[index],
                  let expected = try await directory.executingGeneration(build: target.key),
                  expected.hostID == target.hostID else {
                throw HostLifecycleIssue.unavailable
            }
            let peer = RemoteTerminalHost(paths: active)
            do {
                guard try HostServiceOwnership.matchesOriginalIdentity(paths: active, identity: original) else {
                    throw HostLifecycleIssue.unavailable
                }
                try await peer.stopIfIdle(expected: expected)
                await peer.disconnect()
            } catch {
                await peer.disconnect()
                throw error
            }
            do {
                try await HostServiceOwnership.waitForIdle(
                    endpoints: endpoints, identities: identities, timeout: .seconds(10))
            } catch is CancellationError { throw CancellationError() }
            catch { throw HostLifecycleIssue.unavailable }
        }

        try Task.checkCancellation()
        do {
            let ownership = try HostServiceOwnership(
                paths: endpoints.primary, companions: endpoints.companions)
            for (path, identity) in zip(endpoints.all, identities) {
                if let identity, try !HostServiceOwnership.matchesOriginalIdentity(paths: path, identity: identity) {
                    throw HostLifecycleIssue.unavailable
                }
            }
            return ownership
        } catch { throw HostLifecycleIssue.unavailable }
    }

    private func performImport(_ row: HostDirectoryStore.LegacyAdoptionRow,
                               records: [RetainedSession],
                               targetStore: SessionStore) throws {
        guard records.count == row.sourceRecordCount else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        let marker = SessionStore.LegacyImportMarker(
            adoptionID: row.id, targetKey: row.target.rawValue,
            sourceDigest: Self.sourceDigest(row),
            recordCount: row.sourceRecordCount, state: .pending)
        try targetStore.importLegacy(records, marker: marker)
        guard let complete = try targetStore.legacyImportMarker(),
              complete.state == .complete,
              complete.adoptionID == row.id,
              complete.targetKey == row.target.rawValue,
              complete.sourceDigest == Self.sourceDigest(row),
              complete.recordCount == row.sourceRecordCount else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        try targetStore.verifyStoredLegacyImport(records, allowSubset: false)
    }

    private func loadArchiveRecords(_ row: HostDirectoryStore.LegacyAdoptionRow) throws
        -> [RetainedSession] {
        try validateArchive(row)
        guard row.archiveSHA256 != nil else {
            guard row.sourceHostID == nil, row.sourceRecordCount == 0 else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return []
        }
        guard let relativeText = row.archiveRelativePath,
              let relative = try? Self.safeRelativePath(relativeText) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        let archiveDirectory = try archiveDirectory(relative: relative)
        let archive: SessionStore
        do {
            archive = try SessionStore(directory: archiveDirectory, readOnly: true)
        } catch {
            throw HostLifecycleIssue.incompatibleSchema
        }
        guard let hostID = row.sourceHostID, archive.hostID == hostID,
              try archive.count() == row.sourceRecordCount else {
            throw HostLifecycleIssue.staleReview
        }
        var records: [RetainedSession] = []
        var offset = 0
        while offset < row.sourceRecordCount {
            let page = try archive.page(limit: min(500, row.sourceRecordCount - offset),
                                        offset: offset)
            guard !page.isEmpty else { throw HostLifecycleIssue.incompatibleSchema }
            records.append(contentsOf: page)
            offset += page.count
        }
        let normalized = SessionStore.normalizedLegacyImport(records)
        guard normalized.count == row.sourceRecordCount,
              Set(normalized.map(\.id.rawValue)).count == normalized.count,
              Set(normalized.map(\.terminal.id.rawValue)).count == normalized.count else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return normalized
    }

    private func validateImported(_ row: HostDirectoryStore.LegacyAdoptionRow,
                                  target: HostRuntimeRecord,
                                  store: SessionStore,
                                  records: [RetainedSession]) throws {
        guard store.hostID == target.hostID,
              let marker = try store.legacyImportMarker(),
              marker.state == .complete,
              marker.adoptionID == row.id,
              marker.targetKey == target.key.rawValue,
              marker.sourceDigest == Self.sourceDigest(row),
              marker.recordCount == row.sourceRecordCount else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        try store.verifyStoredLegacyImport(records, allowSubset: false)
    }

    private func validateAdopted(_ row: HostDirectoryStore.LegacyAdoptionRow,
                                 catalogue: URL) async throws {
        guard row.phase == .adopted,
              let target = try await targetRuntime(row.target) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        try validateArchive(row)
        guard try Self.userVersion(catalogue: catalogue) == Self.sentinelVersion else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        let targetDirectory = try targetCatalogue(target)
        let store: SessionStore
        do {
            store = try SessionStore(directory: targetDirectory, readOnly: true,
                                     managed: true, namespace: target.namespace,
                                     layout: directory.managedSessionLayout)
        } catch {
            throw Self.issue(error)
        }
        // Post-commit inspection validates immutable adoption provenance only.
        // New terminals, metadata edits, forgets and reviewed recoveries change
        // the live catalogue rows and must not invalidate the lifecycle selection.
        guard store.hostID == target.hostID,
              let marker = try store.legacyImportMarker(),
              marker.state == .complete,
              marker.adoptionID == row.id,
              marker.targetKey == target.key.rawValue,
              marker.sourceDigest == Self.sourceDigest(row),
              marker.recordCount == row.sourceRecordCount else {
            throw HostLifecycleIssue.incompatibleSchema
        }
    }

    private static func sourceDigest(_ row: HostDirectoryStore.LegacyAdoptionRow) -> String {
        row.archiveSHA256 ?? "absent:" + row.id.uuidString
    }

    private static func legacyRoutes(_ records: [RetainedSession],
                                     target: HostRuntimeRecord) throws -> [HostRecordRoute] {
        var terminals: Set<TerminalSessionID> = []
        return try records.map { record in
            guard terminals.insert(record.terminal.id).inserted else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return HostRecordRoute(
                recordID: record.id,
                current: HostedTerminalReference(
                    host: HostReference(hostID: target.hostID,
                                        generation: record.generation),
                    terminalID: record.terminal.id),
                revision: 1)
        }
    }

    // MARK: - Directory/path helpers

    private func targetRuntime(_ key: HostBuildKey) async throws -> HostRuntimeRecord? {
        try await directory.snapshot().runtimes.first { $0.key == key }
    }

    private func targetCatalogue(_ target: HostRuntimeRecord) throws -> URL {
        let keyed = directory.hostDirectoryURL
            .appendingPathComponent(target.key.rawValue, isDirectory: true)
        _ = try Self.privateExistingDirectory(keyed)
        return try Self.privateExistingDirectory(keyed.appendingPathComponent("Catalogue", isDirectory: true))
    }

    private func currentRow(id: UUID) async throws -> HostDirectoryStore.LegacyAdoptionRow {
        guard let row = try await directory.legacyAdoption(), row.id == id else {
            throw HostLifecycleIssue.unavailable
        }
        return row
    }

    private func observed(_ row: HostDirectoryStore.LegacyAdoptionRow) async throws {
        try phaseObserver?(row.phase)
    }

    private func adoptionDirectory(_ id: UUID) throws -> URL {
        let root = try Self.preparePrivateDirectory(
            directory.hostDirectoryURL
                .appendingPathComponent(Self.adoptionDirectoryName, isDirectory: true))
        return try Self.preparePrivateDirectory(
            root.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    private func archiveDirectory(relative: String) throws -> URL {
        let root = directory.hostDirectoryURL
        guard root.path.hasPrefix("/") else { throw HostLifecycleIssue.storageUnavailable }
        let url = root.appendingPathComponent(relative, isDirectory: true)
        let prefix = root.standardizedFileURL.path + "/"
        guard url.standardizedFileURL.path.hasPrefix(prefix) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return url
    }

    private func registrationFailure() async -> HostLifecycleIssue {
        switch await registrationEvidence() {
        case .enabled, .requiresApproval: return .approvalRequired
        default: return .unavailable
        }
    }

    private static func relativeArchivePath(_ id: UUID) -> String {
        "\(adoptionDirectoryName)/\(id.uuidString)/\(archiveDirectoryName)"
    }

    private static func safeRelativePath(_ value: String) throws -> String {
        guard !value.isEmpty, !value.hasPrefix("/"), !value.contains("\\"),
              !value.contains("\0") else { throw HostLifecycleIssue.incompatibleSchema }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return value
    }

    private static func preparePrivateDirectory(_ url: URL) throws -> URL {
        do { return try PrivateRuntimeDirectory.prepare(at: url) }
        catch { throw HostLifecycleIssue.storageUnavailable }
    }

    private static func privateExistingDirectory(_ url: URL) throws -> URL {
        do { return try IngressDirectory(url, create: false).url }
        catch { throw HostLifecycleIssue.storageUnavailable }
    }

    // MARK: - File primitives

    private static func userVersion(catalogue: URL) throws -> Int64? {
        let database = catalogue.appendingPathComponent(sourceDatabaseName)
        var info = stat()
        if lstat(database.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw HostLifecycleIssue.storageUnavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o7777 == 0o600 else {
            throw HostLifecycleIssue.storageUnavailable
        }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(database.path, &handle,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw HostLifecycleIssue.storageUnavailable
        }
        return sqlite3_column_int64(statement, 0)
    }

    private static func digest(_ url: URL) throws -> (sha256: String, size: Int64) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7777 == 0o600, info.st_size >= 0 else {
            throw HostLifecycleIssue.storageUnavailable
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw HostLifecycleIssue.storageUnavailable }
        defer { try? handle.close() }
        var hash = SHA256()
        var total: Int64 = 0
        while true {
            let data: Data
            do { data = try handle.read(upToCount: 64 * 1_024) ?? Data() }
            catch { throw HostLifecycleIssue.storageUnavailable }
            if data.isEmpty { break }
            total += Int64(data.count)
            hash.update(data: data)
        }
        guard total == info.st_size else { throw HostLifecycleIssue.storageUnavailable }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    private static func setPrivateFileMode(_ url: URL) throws {
        guard chmod(url.path, 0o600) == 0 else { throw HostLifecycleIssue.storageUnavailable }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
              info.st_nlink == 1 else {
            throw HostLifecycleIssue.storageUnavailable
        }
    }

    private static func fsyncFile(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostLifecycleIssue.storageUnavailable }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw HostLifecycleIssue.storageUnavailable }
    }

    private static func issue(_ error: Error) -> HostLifecycleIssue {
        if let issue = error as? HostLifecycleIssue { return issue }
        if let store = error as? SessionStoreError {
            switch store {
            case .incompatibleSchema, .invalidRecord: return .incompatibleSchema
            case .unsafeLocation, .unavailable: return .storageUnavailable
            }
        }
        if error is StatusIngressError { return .storageUnavailable }
        return .storageUnavailable
    }
}
#endif
