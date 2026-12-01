import Foundation
import CSQLite
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Sole writer of the private Host directory. It stores discovery hints, the
/// current record route and durable operation/capacity state; it is not proof
/// of process liveness, cleanup or terminal success.
public actor HostDirectoryStore {
    static let maximumLiveAllocations = 32
    static let databaseFileName = "directory.sqlite"
    /// Version 7 adds same-Host surface journals and distinct processless stop
    /// evidence. It is not backward-writer compatible; old stores stay intact.
    private static let compatibilityVersion: Int64 = 6
    private static let surfaceVersion: Int64 = 7

    private static let compatibilityTables: Set<String> = [
        "directory", "runtimes", "distribution_orders", "routes", "attempts",
        "operations", "upgrades", "source_ends", "reviews", "retirements",
        "retry_validations", "source_end_admissions", "legacy_adoption",
        "update_reviews", "maintenance_drivers", "maintenance_effects",
        "ordinary_end_facts", "attempt_end_intents",
    ]
    private static let surfaceTables = compatibilityTables.union(["surface_replacements", "conversation_stops"])
    private static let expectedIndexes: Set<String> = [
        "operations_owner", "operations_terminal", "operations_capacity",
        "maintenance_effects_attempt", "maintenance_effects_review",
    ]
    private static let surfaceReplacementTableSQL = "CREATE TABLE surface_replacements (operation_id TEXT PRIMARY KEY NOT NULL, request BLOB NOT NULL, prepared BLOB, phase TEXT NOT NULL CHECK (phase IN ('reserved','prepared','committed','completed','aborted')), cleanup BLOB)"
    private static let conversationStopTableSQL = "CREATE TABLE conversation_stops (allocation_id TEXT NOT NULL, operation_id TEXT NOT NULL, purpose TEXT NOT NULL, receipt BLOB NOT NULL, cleanup TEXT NOT NULL CHECK (cleanup IN ('unconfirmed','confirmed')), PRIMARY KEY (allocation_id, operation_id, purpose))"
    private static let operationsColumnsSQL = "id TEXT PRIMARY KEY, record_id TEXT NOT NULL, kind TEXT NOT NULL, ownership INTEGER NOT NULL, state TEXT NOT NULL, counted INTEGER NOT NULL, started INTEGER NOT NULL, terminal_id TEXT, build TEXT, activation_revision INTEGER, outcome_host_id TEXT, outcome_generation TEXT, committed INTEGER NOT NULL"
    private static let operationsTableSQL = "CREATE TABLE operations (\(operationsColumnsSQL), surface TEXT CHECK (surface IN ('tui','conversation')))"
    private static let compatibilityOperationsSQL = """
        CREATE TABLE operations (
            id TEXT PRIMARY KEY,
            record_id TEXT NOT NULL,
            kind TEXT NOT NULL,
            ownership INTEGER NOT NULL,
            state TEXT NOT NULL,
            counted INTEGER NOT NULL,
            started INTEGER NOT NULL,
            terminal_id TEXT,
            build TEXT,
            activation_revision INTEGER,
            outcome_host_id TEXT,
            outcome_generation TEXT,
            committed INTEGER NOT NULL
        )
        """
    // End must first cancel/join its exact replacement. The DB fence also covers
    // another connection racing the policy's asynchronous admission checks.
    private static let surfaceEndFenceSQL = "CREATE TRIGGER surface_end_fence BEFORE INSERT ON attempt_end_intents WHEN EXISTS (SELECT 1 FROM operations WHERE record_id = NEW.record_id AND kind = 'surfaceReplacement' AND ownership = 1) BEGIN SELECT RAISE(ABORT, 'surface replacement owns attempt'); END"
    private static let surfaceMaintenanceFenceSQL = "CREATE TRIGGER surface_maintenance_fence BEFORE UPDATE OF admission ON maintenance_effects WHEN NEW.admission = 'admitted' AND EXISTS (SELECT 1 FROM operations WHERE record_id = NEW.record_id AND kind = 'surfaceReplacement' AND ownership = 1) BEGIN SELECT RAISE(ABORT, 'surface replacement owns attempt'); END"
    private static let expectedTriggers: Set<String> = ["surface_end_fence", "surface_maintenance_fence"]
    /// The amended layout fails closed for the previous column set instead of
    /// treating a missing selection channel as no channel.
    private static let expectedDirectoryColumns: Set<String> = [
        "id", "revision", "active_key", "maintenance_id", "selection_channel",
    ]
    private static let expectedRuntimeColumns: Set<String> = [
        "key", "host_id", "namespace", "bundle_relative_path", "phase",
        "executing_generation",
    ]

    private struct ColumnDefinition: Equatable {
        let name: String
        let type: String
        let notNull: Bool
        let primaryKey: Int64
    }

    private static let retryValidationColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "operation_id", type: "TEXT", notNull: true, primaryKey: 1),
        ColumnDefinition(name: "token", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "state", type: "TEXT", notNull: true, primaryKey: 0),
    ]
    private static let sourceEndAdmissionColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "operation_id", type: "TEXT", notNull: true, primaryKey: 1),
        ColumnDefinition(name: "token", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "record_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "host_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "generation", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "terminal_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "context_revision", type: "INTEGER", notNull: true, primaryKey: 0),
    ]
    private static let legacyAdoptionColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "id", type: "INTEGER", notNull: false, primaryKey: 1),
        ColumnDefinition(name: "adoption_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "phase", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "target_key", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "source_host_id", type: "TEXT", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "source_record_count", type: "INTEGER", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "archive_path", type: "TEXT", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "archive_sha256", type: "TEXT", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "archive_size", type: "INTEGER", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "updated", type: "REAL", notNull: true, primaryKey: 0),
    ]
    private static let updateReviewColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "id", type: "TEXT", notNull: true, primaryKey: 1),
        ColumnDefinition(name: "review", type: "BLOB", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "authorized_revision", type: "INTEGER", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "authority_active", type: "INTEGER", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "target_activated", type: "INTEGER", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "result", type: "BLOB", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "updated", type: "REAL", notNull: true, primaryKey: 0),
    ]
    private static let runtimeColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "key", type: "TEXT", notNull: false, primaryKey: 1),
        ColumnDefinition(name: "host_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "namespace", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "bundle_relative_path", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "phase", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "executing_generation", type: "TEXT", notNull: false, primaryKey: 0),
    ]
    private static let ordinaryEndFactColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "terminal_id", type: "TEXT", notNull: true, primaryKey: 1),
        ColumnDefinition(name: "record_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "operation_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "host_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "generation", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "pty", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "cleanup", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "proof", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "updated", type: "REAL", notNull: true, primaryKey: 0),
    ]
    private static let attemptEndIntentColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "terminal_id", type: "TEXT", notNull: true, primaryKey: 1),
        ColumnDefinition(name: "record_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "operation_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "host_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "generation", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "updated", type: "REAL", notNull: true, primaryKey: 0),
    ]
    private static let maintenanceDriverColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "review_id", type: "TEXT", notNull: true, primaryKey: 1),
        ColumnDefinition(name: "driver_id", type: "TEXT", notNull: true, primaryKey: 0),
    ]
    private static let maintenanceEffectColumns: [ColumnDefinition] = [
        ColumnDefinition(name: "effect_id", type: "TEXT", notNull: true, primaryKey: 1),
        ColumnDefinition(name: "review_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "record_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "host_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "generation", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "terminal_id", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "admission", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "executor_host_id", type: "TEXT", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "executor_generation", type: "TEXT", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "invocation_id", type: "TEXT", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "pty", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "cleanup", type: "TEXT", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "cleanup_issue", type: "TEXT", notNull: false, primaryKey: 0),
        ColumnDefinition(name: "issues", type: "BLOB", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "evidence_revision", type: "INTEGER", notNull: true, primaryKey: 0),
        ColumnDefinition(name: "updated", type: "REAL", notNull: true, primaryKey: 0),
    ]

    private static let retryValidationTableSQL = """
        CREATE TABLE retry_validations (
            operation_id TEXT PRIMARY KEY NOT NULL,
            token TEXT NOT NULL,
            state TEXT NOT NULL
        )
        """
    private static let sourceEndAdmissionTableSQL = """
        CREATE TABLE source_end_admissions (
            operation_id TEXT PRIMARY KEY NOT NULL,
            token TEXT NOT NULL,
            record_id TEXT NOT NULL,
            host_id TEXT NOT NULL,
            generation TEXT NOT NULL,
            terminal_id TEXT NOT NULL,
            context_revision INTEGER NOT NULL
        )
        """
    private static let legacyAdoptionTableSQL = """
        CREATE TABLE legacy_adoption (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            adoption_id TEXT NOT NULL,
            phase TEXT NOT NULL,
            target_key TEXT NOT NULL,
            source_host_id TEXT,
            source_record_count INTEGER NOT NULL,
            archive_path TEXT,
            archive_sha256 TEXT,
            archive_size INTEGER,
            updated REAL NOT NULL
        )
        """
    private static let updateReviewTableSQL = """
        CREATE TABLE update_reviews (
            id TEXT PRIMARY KEY NOT NULL,
            review BLOB NOT NULL,
            authorized_revision INTEGER NOT NULL,
            authority_active INTEGER NOT NULL CHECK (authority_active IN (0, 1)),
            target_activated INTEGER NOT NULL CHECK (target_activated IN (0, 1)),
            result BLOB,
            updated REAL NOT NULL
        )
        """
    private static let runtimeTableSQL = """
        CREATE TABLE runtimes (
            key TEXT PRIMARY KEY,
            host_id TEXT NOT NULL UNIQUE,
            namespace TEXT NOT NULL,
            bundle_relative_path TEXT NOT NULL,
            phase TEXT NOT NULL,
            executing_generation TEXT
        )
        """
    /// Positive ordinary-end facts are separate from maintenance authority.
    /// The fixed checks make it impossible to store a weaker generic end or an
    /// unresolved cleanup as history.
    private static let ordinaryEndFactTableSQL = """
        CREATE TABLE ordinary_end_facts (
            terminal_id TEXT PRIMARY KEY NOT NULL,
            record_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            host_id TEXT NOT NULL,
            generation TEXT NOT NULL,
            pty TEXT NOT NULL CHECK (pty = 'ended'),
            cleanup TEXT NOT NULL CHECK (cleanup = 'confirmed'),
            proof TEXT NOT NULL CHECK (proof = 'ownerObservedPTYAndCleanup'),
            updated REAL NOT NULL
        )
        """
    /// A destructive ordinary end was submitted for the exact attempt. Presence
    /// is the shared durable uncertainty; only an owner-observed fact or an
    /// explicit attempt-qualified resolution may remove it. A generic operation
    /// end, cleanup receipt or Host disappearance never does.
    private static let attemptEndIntentTableSQL = """
        CREATE TABLE attempt_end_intents (
            terminal_id TEXT PRIMARY KEY NOT NULL,
            record_id TEXT NOT NULL,
            operation_id TEXT NOT NULL,
            host_id TEXT NOT NULL,
            generation TEXT NOT NULL,
            updated REAL NOT NULL
        )
        """
    private static let maintenanceDriverTableSQL = """
        CREATE TABLE maintenance_drivers (
            review_id TEXT PRIMARY KEY NOT NULL,
            driver_id TEXT NOT NULL
        )
        """
    private static let maintenanceEffectTableSQL = """
        CREATE TABLE maintenance_effects (
            effect_id TEXT PRIMARY KEY NOT NULL,
            review_id TEXT NOT NULL,
            record_id TEXT NOT NULL,
            host_id TEXT NOT NULL,
            generation TEXT NOT NULL,
            terminal_id TEXT NOT NULL,
            admission TEXT NOT NULL CHECK (admission IN ('notAdmitted', 'admitted', 'revokedBeforeAdmission')),
            executor_host_id TEXT,
            executor_generation TEXT,
            invocation_id TEXT,
            pty TEXT NOT NULL CHECK (pty IN ('unconfirmed', 'ended')),
            cleanup TEXT NOT NULL CHECK (cleanup IN ('unconfirmed', 'confirmed', 'failed')),
            cleanup_issue TEXT,
            issues BLOB NOT NULL,
            evidence_revision INTEGER NOT NULL CHECK (evidence_revision >= 0),
            updated REAL NOT NULL,
            UNIQUE(review_id, record_id),
            UNIQUE(review_id, terminal_id),
            CHECK ((admission = 'admitted' AND executor_host_id IS NOT NULL AND executor_generation IS NOT NULL AND invocation_id IS NOT NULL) OR (admission <> 'admitted' AND executor_host_id IS NULL AND executor_generation IS NULL AND invocation_id IS NULL)),
            CHECK ((cleanup = 'failed' AND cleanup_issue IS NOT NULL) OR (cleanup <> 'failed' AND cleanup_issue IS NULL))
        )
        """
    private static let maintenanceEffectAttemptIndexSQL = """
        CREATE UNIQUE INDEX maintenance_effects_attempt
        ON maintenance_effects(host_id, generation, terminal_id)
        WHERE admission = 'admitted' AND (pty <> 'ended' OR cleanup <> 'confirmed')
        """
    private static let maintenanceEffectReviewIndexSQL = """
        CREATE INDEX maintenance_effects_review ON maintenance_effects(review_id)
        """
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    enum Binding {
        case text(String)
        case integer(Int64)
        case double(Double)
        case data(Data)
        case null
    }

    enum OperationKind: String {
        case create, upgrade, recovery, surfaceReplacement
    }

    enum AllocationState: String {
        case pending, live, unknown, sourceEnded, ended
    }

    public enum SurfaceReplacementStartAdmission: Equatable, Sendable {
        case execute, retainedUnknown
    }

    struct OperationRow {
        let id: String
        let recordID: String
        let kind: OperationKind
        let ownership: Bool
        let state: AllocationState
        let counted: Bool
        let started: Bool
        let terminalID: String?
        let build: String?
        let activationRevision: UInt64?
        let outcomeHostID: String?
        let outcomeGeneration: String?
        let committed: Bool
    }

    struct UpgradeRow {
        let plan: HostUpgradePlan
        let status: HostUpgradeStatus
    }

    /// Private durable identity for one explicit receipt-less retry. The token is
    /// created only by `retryUpgrade`; target validation may consume or fail that
    /// exact instance, never a newer/older retry or a phase-only marker.
    struct RetryValidation {
        enum State: String, Sendable {
            case pending, consumed, failed
        }
        let token: UUID
        let state: State
    }

    /// Private durable authority for one possible source-end submission. It is
    /// created only after the exact initial/retry validation decision and is
    /// never revoked or downgraded into a retry permit. The source owner requires
    /// this exact instance before any destructive work, so a phase-only row or a
    /// later reopened retry can never authorize the same or a successor call.
    struct SourceEndAdmission: Equatable, Sendable {
        let token: UUID
        let recordID: SessionRecordID
        let host: HostReference
        let terminalID: TerminalSessionID
        let contextRevision: UInt64
    }

    /// Atomic exact-instance result for a retry-validation confirmation/failure.
    /// `joined` means the same instance was already consumed and the caller may
    /// join its owner operation; `stale` never authorizes a destructive effect.
    enum UpgradeRetryDecision: Sendable {
        case consumed, joined, failed, stale
    }

    /// The exact target-side operation and pinned attempt. It is not proof that
    /// a process started; `started`/`outcome` require the owner's acknowledgement.
    struct TargetOperation {
        let id: UUID
        let kind: OperationKind
        let recordID: SessionRecordID
        let ownership: Bool
        let state: AllocationState
        let counted: Bool
        let started: Bool
        let committed: Bool
        let terminalID: TerminalSessionID?
        let build: HostBuildKey?
        let pinnedTarget: HostedTerminalReference?
        let outcome: HostedTerminalReference?
    }

    /// Exact durable state of one terminal attempt. Retained-history recovery
    /// uses the ended outcome; a catalogue row alone is not end authority.
    struct AttemptState {
        let operationID: UUID
        let kind: OperationKind
        let state: AllocationState
        let outcome: HostAllocationOutcome?
    }

    struct DirectoryRow {
        let revision: UInt64
        let active: HostBuildKey?
        let selectionChannel: String?
        let maintenanceID: UUID?
    }

    /// One durable, single-use legacy adoption. A phase is committed before the
    /// matching external effect so a crash can resume from evidence instead of
    /// inferring completion.
    public struct LegacyAdoptionRow: Equatable, Sendable {
        public let id: UUID
        public let phase: LegacyAdoptionPhase
        public let target: HostBuildKey
        public let sourceHostID: UUID?
        public let sourceRecordCount: Int
        public let archiveRelativePath: String?
        public let archiveSHA256: String?
        public let archiveSize: Int64?

        init(id: UUID, phase: LegacyAdoptionPhase, target: HostBuildKey,
             sourceHostID: UUID?, sourceRecordCount: Int,
             archiveRelativePath: String?, archiveSHA256: String?, archiveSize: Int64?) {
            self.id = id
            self.phase = phase
            self.target = target
            self.sourceHostID = sourceHostID
            self.sourceRecordCount = sourceRecordCount
            self.archiveRelativePath = archiveRelativePath
            self.archiveSHA256 = archiveSHA256
            self.archiveSize = archiveSize
        }
    }

    /// The durable origin of a managed directory. A first bootstrap created
    /// from positive clean discovery records the surface layout; the legacy
    /// adoption bootstrap deliberately creates the compatibility layout and its
    /// own row. Neither value is inferred from a live endpoint, so this
    /// survives a restart without a new table or an invented adoption marker.
    public struct ManagedOrigin: Equatable, Sendable {
        public let isCleanBootstrap: Bool
        public let adoption: LegacyAdoptionRow?
    }

    /// Owns the SQLite handle across the actor's nonisolated deinit. Only this
    /// store accesses the connection; closing is therefore single-owner.
    private final class SQLiteHandle: @unchecked Sendable {
        let database: OpaquePointer
        init(_ database: OpaquePointer) { self.database = database }
        deinit { sqlite3_close(database) }
    }

    var database: OpaquePointer? { handle?.database }
    private var handle: SQLiteHandle?
    /// Inert unless a test installs it. Storage-side deterministic fault points
    /// let transaction-boundary tests observe real commits/rollbacks.
    var maintenanceFault: (@Sendable (HostMaintenanceFaultPoint) throws -> Void)?
    /// Canonical private root of this directory. Managed per-build catalogues are
    /// its children; callers use this instead of a second Application Support lookup.
    public nonisolated let hostDirectoryURL: URL
    public nonisolated let supportsSurfaceLifecycle: Bool
    public nonisolated var managedSessionLayout: SessionStore.ManagedLayout {
        supportsSurfaceLifecycle ? .surface : .compatibility
    }
    #if canImport(Darwin)
    private let directory: IngressDirectory
    private let databaseIdentity: stat
    #endif

    public init(directory requested: URL, create: Bool = true, verifiedFreshNamespace: Bool = false) throws {
        try self.init(directory: requested, create: create, verifiedFreshNamespace: verifiedFreshNamespace,
                      beforeFirstPublication: nil)
    }

    init(directory requested: URL, create: Bool, verifiedFreshNamespace: Bool,
         beforeFirstPublication: (@Sendable (URL) throws -> Void)?) throws {
        #if canImport(Darwin)
        let directory: IngressDirectory
        do {
            directory = try IngressDirectory(requested, create: create)
        } catch {
            throw HostLifecycleIssue.storageUnavailable
        }
        hostDirectoryURL = directory.url
        if create {
            try Self.publishInitialDatabase(in: directory,
                version: verifiedFreshNamespace ? Self.surfaceVersion : Self.compatibilityVersion,
                beforePublication: beforeFirstPublication)
        }
        let descriptor = openat(directory.fd, Self.databaseFileName,
                                O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw HostLifecycleIssue.storageUnavailable }
        var identity = stat()
        let safe = fstat(descriptor, &identity) == 0
            && identity.st_mode & S_IFMT == S_IFREG
            && identity.st_uid == geteuid()
            && identity.st_mode & 0o7777 == 0o600
            && identity.st_nlink == 1
        close(descriptor)
        guard safe else { throw HostLifecycleIssue.storageUnavailable }

        let url = directory.url.appendingPathComponent(Self.databaseFileName)
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw HostLifecycleIssue.storageUnavailable
        }
        self.directory = directory
        self.databaseIdentity = identity
        do {
            try Self.verifyStorage(directory: directory, identity: identity)
            let format = try Self.configure(database)
            self.supportsSurfaceLifecycle = format == Self.surfaceVersion
            self.handle = SQLiteHandle(database)
        } catch {
            sqlite3_close(database)
            throw error
        }
        #else
        hostDirectoryURL = requested
        supportsSurfaceLifecycle = false
        throw HostLifecycleIssue.unavailable
        #endif
    }

    // MARK: - Schema

    private static let bootstrapPrefix = ".directory-bootstrap-"

    /// A crashed initializer leaves only scratch data. Ignore it, never open
    /// or promote it, and still treat every other entry as possible authority.
    package static func hasNonBootstrapEntries(in root: URL) throws -> Bool {
        #if canImport(Darwin)
        let directory = try IngressDirectory(root, create: false)
        for entry in try FileManager.default.contentsOfDirectory(atPath: directory.url.path) {
            guard entry.hasPrefix(bootstrapPrefix),
                  let id = UUID(uuidString: String(entry.dropFirst(bootstrapPrefix.count))),
                  entry == bootstrapPrefix + id.uuidString else { return true }
            var info = stat()
            if fstatat(directory.fd, entry, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw HostLifecycleIssue.storageUnavailable
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o700 else { return true }
        }
        return false
        #else
        throw HostLifecycleIssue.unavailable
        #endif
    }

    #if canImport(Darwin)
    private static func publishInitialDatabase(in directory: IngressDirectory, version: Int64,
                                               beforePublication: (@Sendable (URL) throws -> Void)?) throws {
        var info = stat()
        if fstatat(directory.fd, databaseFileName, &info, AT_SYMLINK_NOFOLLOW) == 0 { return }
        guard errno == ENOENT else { throw HostLifecycleIssue.storageUnavailable }
        if try hasNonBootstrapEntries(in: directory.url) {
            // Another opener may have published after the first lookup.
            guard fstatat(directory.fd, databaseFileName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw HostLifecycleIssue.storageUnavailable
            }
            return
        }

        let name = bootstrapPrefix + UUID().uuidString
        guard mkdirat(directory.fd, name, 0o700) == 0 else { throw HostLifecycleIssue.storageUnavailable }
        defer { _ = unlinkat(directory.fd, name, AT_REMOVEDIR) }
        let scratch = try IngressDirectory(directory.url.appendingPathComponent(name, isDirectory: true), create: false)
        let fd = openat(scratch.fd, databaseFileName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostLifecycleIssue.storageUnavailable }
        defer {
            close(fd)
            _ = unlinkat(scratch.fd, databaseFileName, 0)
            _ = unlinkat(scratch.fd, databaseFileName + "-journal", 0)
        }
        try buildInitialDatabase(at: scratch.url.appendingPathComponent(databaseFileName), version: version)
        guard fsync(fd) == 0 else { throw HostLifecycleIssue.storageUnavailable }
        try beforePublication?(scratch.url)
        try directory.validateIdentity()
        try scratch.validateIdentity()
        // The exclusive rename is the publication fence between competing
        // openers. A published database is never replaced, even if invalid.
        if renameatx_np(scratch.fd, databaseFileName, directory.fd, databaseFileName, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST else { throw HostLifecycleIssue.storageUnavailable }
        }
        guard fsync(directory.fd) == 0 else { throw HostLifecycleIssue.storageUnavailable }
    }

    private static func buildInitialDatabase(at url: URL, version: Int64) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw HostLifecycleIssue.storageUnavailable
        }
        defer { sqlite3_close(handle) }
        // Only the main DB crosses the publication boundary; commit and close
        // it without a WAL. Configure WAL once the verified file is published.
        try execute(handle, "PRAGMA journal_mode=DELETE")
        try execute(handle, "PRAGMA synchronous=FULL")
        try transaction(handle) {
            try createSchema(handle, surfaces: version == surfaceVersion)
            try execute(handle, "PRAGMA user_version=\(version)")
        }
        _ = try verifySchema(handle)
    }
    #endif

    private static func configure(_ database: OpaquePointer) throws -> Int64 {
        sqlite3_busy_timeout(database, 1_000)
        let version = try verifySchema(database)
        try execute(database, "PRAGMA journal_mode=WAL")
        try execute(database, "PRAGMA synchronous=FULL")
        return version
    }

    private static func verifySchema(_ database: OpaquePointer) throws -> Int64 {
        let version = try scalar(database, "PRAGMA user_version")
        let surfaces = version == surfaceVersion
        guard surfaces || version == compatibilityVersion else { throw HostLifecycleIssue.incompatibleSchema }
        let objects = Set(try strings(database,
            "SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'"))
        let tables = Set(try strings(database,
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"))
        let expectedTables = surfaces ? surfaceTables : compatibilityTables
        let expectedObjects = expectedTables.union(expectedIndexes).union(surfaces ? expectedTriggers : [])
        guard tables == expectedTables, objects == expectedObjects else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        // Validate the owning DDL before configuring an existing database.
        try verifyDirectoryColumns(database)
        try verifyRuntimeColumns(database)
        try verifyAuthorityLayouts(database, surfaces: surfaces)
        return version
    }

    private static func verifyDirectoryColumns(_ database: OpaquePointer) throws {
        guard Set(try strings(database, "SELECT name FROM pragma_table_info('directory')")) == expectedDirectoryColumns else {
            throw HostLifecycleIssue.incompatibleSchema
        }
    }

    private static func verifyRuntimeColumns(_ database: OpaquePointer) throws {
        guard Set(try strings(database, "SELECT name FROM pragma_table_info('runtimes')")) == expectedRuntimeColumns else {
            throw HostLifecycleIssue.incompatibleSchema
        }
    }

    private static func verifyAuthorityLayouts(_ database: OpaquePointer, surfaces: Bool) throws {
        let surfaceDefinitions = [
            ("surface_replacements", surfaceReplacementTableSQL),
            ("conversation_stops", conversationStopTableSQL),
            ("operations", operationsTableSQL),
            ("surface_end_fence", surfaceEndFenceSQL),
            ("surface_maintenance_fence", surfaceMaintenanceFenceSQL),
        ]
        for (name, sql) in surfaces ? surfaceDefinitions : [("operations", compatibilityOperationsSQL)] {
            let stored = try strings(database, "SELECT sql FROM sqlite_master WHERE name = '\(name)'")
            guard stored.count == 1, normalizedSQL(stored[0]) == normalizedSQL(sql) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
        }
        try verifyAuthorityTable(database, name: "runtimes",
                                 sql: runtimeTableSQL,
                                 columns: runtimeColumns)
        try verifyAuthorityTable(database, name: "retry_validations",
                                 sql: retryValidationTableSQL,
                                 columns: retryValidationColumns)
        try verifyAuthorityTable(database, name: "source_end_admissions",
                                 sql: sourceEndAdmissionTableSQL,
                                 columns: sourceEndAdmissionColumns)
        try verifyAuthorityTable(database, name: "legacy_adoption",
                                 sql: legacyAdoptionTableSQL,
                                 columns: legacyAdoptionColumns)
        try verifyAuthorityTable(database, name: "update_reviews",
                                 sql: updateReviewTableSQL,
                                 columns: updateReviewColumns)
        try verifyAuthorityTable(database, name: "ordinary_end_facts",
                                 sql: ordinaryEndFactTableSQL,
                                 columns: ordinaryEndFactColumns)
        try verifyAuthorityTable(database, name: "attempt_end_intents",
                                 sql: attemptEndIntentTableSQL,
                                 columns: attemptEndIntentColumns)
        try verifyAuthorityTable(database, name: "maintenance_drivers",
                                 sql: maintenanceDriverTableSQL,
                                 columns: maintenanceDriverColumns)
        try verifyAuthorityTable(database, name: "maintenance_effects",
                                 sql: maintenanceEffectTableSQL,
                                 columns: maintenanceEffectColumns)
        try verifyIndex(database, name: "maintenance_effects_attempt",
                        sql: maintenanceEffectAttemptIndexSQL)
        try verifyIndex(database, name: "maintenance_effects_review",
                        sql: maintenanceEffectReviewIndexSQL)
    }

    private static func verifyIndex(_ database: OpaquePointer, name: String,
                                    sql: String) throws {
        let stored = try strings(database,
            "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = '\(name)'")
        guard stored.count == 1,
              normalizedSQL(stored[0]) == normalizedSQL(sql) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
    }

    /// The private authority tables are compared as exact owning DDL, not only
    /// by object presence. Extra/missing columns, changed nullability, key shape
    /// or another constraint variant therefore fail the whole layout closed
    /// before any journal/schema mutation.
    private static func verifyAuthorityTable(_ database: OpaquePointer,
                                             name: String,
                                             sql: String,
                                             columns: [ColumnDefinition]) throws {
        let stored = try strings(database,
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = '\(name)'")
        guard stored.count == 1,
              normalizedSQL(stored[0]) == normalizedSQL(sql),
              try tableColumns(database, name: name) == columns else {
            throw HostLifecycleIssue.incompatibleSchema
        }
    }

    private static func normalizedSQL(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func tableColumns(_ database: OpaquePointer,
                                     name: String) throws -> [ColumnDefinition] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(
            database,
            "SELECT name, type, \"notnull\", pk FROM pragma_table_info('\(name)')",
            -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw issue(prepared) }
        defer { sqlite3_finalize(statement) }
        var values: [ColumnDefinition] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return values }
            guard status == SQLITE_ROW,
                  let nameBytes = sqlite3_column_text(statement, 0),
                  let typeBytes = sqlite3_column_text(statement, 1) else {
                throw issue(status)
            }
            values.append(ColumnDefinition(
                name: String(cString: nameBytes), type: String(cString: typeBytes),
                notNull: sqlite3_column_int(statement, 2) != 0,
                primaryKey: sqlite3_column_int64(statement, 3)))
        }
    }

    private static func createSchema(_ database: OpaquePointer, surfaces: Bool) throws {
        try execute(database, """
            CREATE TABLE IF NOT EXISTS directory (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                revision INTEGER NOT NULL,
                active_key TEXT,
                maintenance_id TEXT,
                selection_channel TEXT
            )
            """)
        try execute(database, "INSERT OR IGNORE INTO directory(id, revision, active_key, maintenance_id) VALUES(1, 0, NULL, NULL)")
        try execute(database, """
            CREATE TABLE IF NOT EXISTS runtimes (
                key TEXT PRIMARY KEY,
                host_id TEXT NOT NULL UNIQUE,
                namespace TEXT NOT NULL,
                bundle_relative_path TEXT NOT NULL,
                phase TEXT NOT NULL,
                executing_generation TEXT
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS distribution_orders (
                channel TEXT PRIMARY KEY,
                major INTEGER NOT NULL,
                minor INTEGER NOT NULL,
                patch INTEGER NOT NULL,
                build INTEGER NOT NULL,
                key TEXT NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS routes (
                record_id TEXT PRIMARY KEY,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                terminal_id TEXT NOT NULL,
                revision INTEGER NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS attempts (
                record_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                terminal_id TEXT NOT NULL,
                revision INTEGER NOT NULL,
                PRIMARY KEY (record_id, revision)
            )
            """)
        try execute(database, surfaces ? operationsTableSQL : compatibilityOperationsSQL)
        try execute(database, "CREATE UNIQUE INDEX IF NOT EXISTS operations_owner ON operations(record_id) WHERE ownership = 1")
        try execute(database, "CREATE UNIQUE INDEX IF NOT EXISTS operations_terminal ON operations(terminal_id) WHERE terminal_id IS NOT NULL")
        try execute(database, "CREATE INDEX IF NOT EXISTS operations_capacity ON operations(counted, state)")
        try execute(database, """
            CREATE TABLE IF NOT EXISTS upgrades (
                id TEXT PRIMARY KEY,
                record_id TEXT NOT NULL,
                plan BLOB NOT NULL,
                status BLOB NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS source_ends (
                operation_id TEXT PRIMARY KEY,
                record_id TEXT NOT NULL,
                receipt BLOB NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS reviews (
                id TEXT PRIMARY KEY,
                record_id TEXT NOT NULL,
                review BLOB NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS retirements (
                host_id TEXT PRIMARY KEY,
                intended_revision INTEGER NOT NULL,
                intent BLOB NOT NULL,
                receipt BLOB
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS retry_validations (
                operation_id TEXT PRIMARY KEY NOT NULL,
                token TEXT NOT NULL,
                state TEXT NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS source_end_admissions (
                operation_id TEXT PRIMARY KEY NOT NULL,
                token TEXT NOT NULL,
                record_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                terminal_id TEXT NOT NULL,
                context_revision INTEGER NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS legacy_adoption (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                adoption_id TEXT NOT NULL,
                phase TEXT NOT NULL,
                target_key TEXT NOT NULL,
                source_host_id TEXT,
                source_record_count INTEGER NOT NULL,
                archive_path TEXT,
                archive_sha256 TEXT,
                archive_size INTEGER,
                updated REAL NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS update_reviews (
                id TEXT PRIMARY KEY NOT NULL,
                review BLOB NOT NULL,
                authorized_revision INTEGER NOT NULL,
                authority_active INTEGER NOT NULL CHECK (authority_active IN (0, 1)),
                target_activated INTEGER NOT NULL CHECK (target_activated IN (0, 1)),
                result BLOB,
                updated REAL NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS ordinary_end_facts (
                terminal_id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL,
                operation_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                pty TEXT NOT NULL CHECK (pty = 'ended'),
                cleanup TEXT NOT NULL CHECK (cleanup = 'confirmed'),
                proof TEXT NOT NULL CHECK (proof = 'ownerObservedPTYAndCleanup'),
                updated REAL NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS attempt_end_intents (
                terminal_id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL,
                operation_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                updated REAL NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS maintenance_drivers (
                review_id TEXT PRIMARY KEY NOT NULL,
                driver_id TEXT NOT NULL
            )
            """)
        try execute(database, """
            CREATE TABLE IF NOT EXISTS maintenance_effects (
                effect_id TEXT PRIMARY KEY NOT NULL,
                review_id TEXT NOT NULL,
                record_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                terminal_id TEXT NOT NULL,
                admission TEXT NOT NULL CHECK (admission IN ('notAdmitted', 'admitted', 'revokedBeforeAdmission')),
                executor_host_id TEXT,
                executor_generation TEXT,
                invocation_id TEXT,
                pty TEXT NOT NULL CHECK (pty IN ('unconfirmed', 'ended')),
                cleanup TEXT NOT NULL CHECK (cleanup IN ('unconfirmed', 'confirmed', 'failed')),
                cleanup_issue TEXT,
                issues BLOB NOT NULL,
                evidence_revision INTEGER NOT NULL CHECK (evidence_revision >= 0),
                updated REAL NOT NULL,
                UNIQUE(review_id, record_id),
                UNIQUE(review_id, terminal_id),
                CHECK ((admission = 'admitted' AND executor_host_id IS NOT NULL AND executor_generation IS NOT NULL AND invocation_id IS NOT NULL) OR (admission <> 'admitted' AND executor_host_id IS NULL AND executor_generation IS NULL AND invocation_id IS NULL)),
                CHECK ((cleanup = 'failed' AND cleanup_issue IS NOT NULL) OR (cleanup <> 'failed' AND cleanup_issue IS NULL))
            )
            """)
        try execute(database, """
            CREATE UNIQUE INDEX IF NOT EXISTS maintenance_effects_attempt
            ON maintenance_effects(host_id, generation, terminal_id)
            WHERE admission = 'admitted' AND (pty <> 'ended' OR cleanup <> 'confirmed')
            """)
        try execute(database, """
            CREATE INDEX IF NOT EXISTS maintenance_effects_review
            ON maintenance_effects(review_id)
            """)
        if surfaces {
            try execute(database, surfaceReplacementTableSQL)
            try execute(database, conversationStopTableSQL)
            try execute(database, surfaceEndFenceSQL)
            try execute(database, surfaceMaintenanceFenceSQL)
        }
    }

    // MARK: - Public reads

    public func snapshot() throws -> HostDirectorySnapshot {
        try readTransaction {
            let directory = try readDirectory()
            let runtimes = try rows(
                "SELECT key, host_id, namespace, bundle_relative_path, phase FROM runtimes ORDER BY key",
                []
            ) { statement in
                let keyText = try text(statement, 0)
                guard let key = try? HostBuildKey(rawValue: keyText) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                guard let hostID = UUID(uuidString: try text(statement, 1)) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                guard let phase = HostRuntimePhase(rawValue: try text(statement, 4)) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                return HostRuntimeRecord(key: key, hostID: hostID, namespace: try text(statement, 2),
                                         bundleRelativePath: try text(statement, 3), phase: phase)
            }
            return HostDirectorySnapshot(revision: directory.revision, active: directory.active,
                                         runtimes: runtimes, maintenanceID: directory.maintenanceID)
        }
    }

    public func route(_ record: SessionRecordID) throws -> HostRecordRoute? {
        try readTransaction { try readRoute(record) }
    }

    /// One consistent route snapshot for catalogue merging. Reading each route
    /// separately would let a newer attempt commit between two records and
    /// produce a mixed generation of the visible catalogue.
    public func routes(for records: [SessionRecordID]) throws -> [SessionRecordID: HostRecordRoute] {
        try readTransaction {
            var result: [SessionRecordID: HostRecordRoute] = [:]
            for record in Set(records) {
                if let route = try readRoute(record) { result[record] = route }
            }
            return result
        }
    }

    /// Narrow durable retry lookup for a managed create. A missing or non-create
    /// operation returns nil; a present operation always includes its current
    /// outcome so a caller can distinguish "not started" from an acknowledged run.
    public func allocation(id: UUID) throws
        -> (allocation: HostAllocation, outcome: HostAllocationOutcome?)? {
        try readTransaction({
            guard let operation = try readOperation(id: id), operation.kind == .create,
                  let recordID = UUID(uuidString: operation.recordID),
                  let terminalText = operation.terminalID,
                  let terminalID = UUID(uuidString: terminalText),
                  let buildText = operation.build,
                  let activationRevision = operation.activationRevision else {
                return nil
            }
            let build: HostBuildKey
            do { build = try HostBuildKey(rawValue: buildText) }
            catch { throw HostLifecycleIssue.incompatibleSchema }
            let allocation = HostAllocation(id: id, recordID: SessionRecordID(recordID),
                                            terminalID: TerminalSessionID(terminalID), build: build,
                                            activationRevision: activationRevision)
            let outcome: HostAllocationOutcome?
            switch operation.state {
            case .unknown:
                outcome = .unknown
            case .ended:
                outcome = .ended
            case .live, .pending, .sourceEnded:
                let outcomeHostID = operation.outcomeHostID.flatMap { UUID(uuidString: $0) }
                let outcomeGeneration = operation.outcomeGeneration.flatMap { UUID(uuidString: $0) }
                if operation.started, let hostID = outcomeHostID, let generation = outcomeGeneration {
                    outcome = .started(HostedTerminalReference(
                        host: HostReference(hostID: hostID, generation: generation),
                        terminalID: allocation.terminalID))
                } else {
                    outcome = nil
                }
            }
            return (allocation, outcome)
        })
    }

    public func upgrade(_ id: UUID) throws -> HostUpgradeStatus? {
        try readTransaction { try readUpgrade(id)?.status }
    }

    public func sourceEnd(operationID: UUID) throws -> HostSourceEndReceipt? {
        try readTransaction { try readSourceEnd(operationID) }
    }

    public func retirement(_ host: HostReference) throws -> HostRetirementReceipt? {
        try readTransaction {
            let receipt = try readRetirementReceipt(hostID: host.hostID)
            return receipt?.host == host ? receipt : nil
        }
    }

    /// Durable receipt lookup by the immutable HostID when the caller has not
    /// observed the exact executing generation (for example reconnect recovery).
    public func retirement(hostID: UUID) throws -> HostRetirementReceipt? {
        try readTransaction { try readRetirementReceipt(hostID: hostID) }
    }

    private func readRetirementReceipt(hostID: UUID) throws -> HostRetirementReceipt? {
        let fetched = try row(
            "SELECT receipt FROM retirements WHERE host_id = ?",
            [.text(hostID.uuidString)]
        ) { statement in
            try optionalData(statement, 0)
        }
        guard let blob = fetched, let data = blob else { return nil }
        return try decode(HostRetirementReceipt.self, from: data)
    }

    // MARK: - Registration and activation

    public func register(_ runtime: HostRuntimeRecord) throws {
        guard HostDeploymentNamespace.isSupported(runtime.namespace) else {
            throw HostLifecycleIssue.unsupported
        }
        guard Self.isSafeRelativeBundlePath(runtime.bundleRelativePath) else {
            throw HostLifecycleIssue.invalidRuntime
        }
        try transaction {
            let directory = try readDirectory()
            let namespaces = Set(try rows("SELECT DISTINCT namespace FROM runtimes", []) { statement in
                try text(statement, 0)
            })
            guard namespaces.count <= 1 else { throw HostLifecycleIssue.incompatibleSchema }
            if let existingNamespace = namespaces.first, existingNamespace != runtime.namespace {
                throw HostLifecycleIssue.wrongOwner
            }
            if runtime.phase == .active, directory.active != runtime.key {
                throw HostLifecycleIssue.invalidRuntime
            }
            let existing = try readRuntime(key: runtime.key)
            if let existing {
                guard existing.hostID == runtime.hostID, existing.namespace == runtime.namespace else {
                    throw HostLifecycleIssue.wrongOwner
                }
                // Lifecycle phases belong to activate/beginRetirement/finishRetirement.
                // Re-registration refreshes only the immutable build's bundle location;
                // it cannot resurrect a retired Host or retire a live one.
                try execute(
                    "UPDATE runtimes SET bundle_relative_path = ? WHERE key = ?",
                    [.text(runtime.bundleRelativePath), .text(runtime.key.rawValue)]
                )
                return
            }
            if try readRuntime(hostID: runtime.hostID) != nil {
                throw HostLifecycleIssue.wrongOwner
            }
            try execute(
                "INSERT INTO runtimes(key, host_id, namespace, bundle_relative_path, phase) VALUES(?, ?, ?, ?, ?)",
                [.text(runtime.key.rawValue), .text(runtime.hostID.uuidString), .text(runtime.namespace),
                 .text(runtime.bundleRelativePath), .text(runtime.phase.rawValue)]
            )
        }
    }

    public func activate(_ key: HostBuildKey, order: HostDistributionOrder?,
                         expectedRevision: UInt64, explicit: Bool) throws {
        try transaction {
            _ = try Self.integer(expectedRevision)
            let directory = try readDirectory()
            guard directory.revision == expectedRevision else { throw HostLifecycleIssue.staleReview }
            guard let runtime = try readRuntime(key: key) else { throw HostLifecycleIssue.unavailable }
            guard runtime.phase != .retired, runtime.phase != .retiring else {
                throw HostLifecycleIssue.unavailable
            }
            if !explicit, directory.active != key, runtime.phase != .ready, runtime.phase != .active {
                throw HostLifecycleIssue.approvalRequired
            }
            if let order {
                guard Self.isSafeChannel(order.channel) else { throw HostLifecycleIssue.unsupported }
                _ = try Self.integer(order.major)
                _ = try Self.integer(order.minor)
                _ = try Self.integer(order.patch)
                _ = try Self.integer(order.build)
            }

            let sameKey = directory.active == key
            if !explicit, !sameKey {
                guard let order else { throw HostLifecycleIssue.approvalRequired }
                if directory.active != nil {
                    // Numeric orders are comparable only inside the channel that
                    // actually selected the current Host. A highwater mark in some
                    // other channel never authorizes an automatic cross-channel move.
                    guard let selectionChannel = directory.selectionChannel,
                          order.channel == selectionChannel else {
                        throw HostLifecycleIssue.approvalRequired
                    }
                }
                if let highest = try readHighest(channel: order.channel) {
                    if !order.isNewer(than: highest) {
                        throw order == highest ? HostLifecycleIssue.approvalRequired : HostLifecycleIssue.unsupported
                    }
                } else if try scalar("SELECT count(*) FROM distribution_orders") > 0 {
                    // A channel without a prior tuple has no comparable ordering.
                    throw HostLifecycleIssue.approvalRequired
                }
            }

            var changed = false
            var selectionChannel = directory.selectionChannel
            if let order {
                if let highest = try readHighest(channel: order.channel) {
                    if order.isNewer(than: highest) {
                        try writeHighest(order, key: key)
                        changed = true
                    }
                } else {
                    try writeHighest(order, key: key)
                    changed = true
                }
                // Only an explicit choice, or the first verified automatic
                // selection while no key is active, establishes the channel that
                // authorizes a future different-key move. Automatic same-key
                // provenance may advance another channel's high-water mark but
                // never changes the current authority, including a cleared one.
                if explicit || directory.active == nil {
                    if selectionChannel != order.channel {
                        selectionChannel = order.channel
                        changed = true
                    }
                }
            } else if explicit {
                // An explicit selection without an order has no comparable channel;
                // later automatic moves must require a new explicit choice. This
                // also clears provenance for the already-active key.
                if selectionChannel != nil {
                    selectionChannel = nil
                    changed = true
                }
            }
            if !sameKey {
                if let previous = directory.active, previous != key {
                    try execute("UPDATE runtimes SET phase = 'draining' WHERE key = ? AND phase IN ('active', 'ready')",
                                [.text(previous.rawValue)])
                }
                try execute("UPDATE runtimes SET phase = 'active' WHERE key = ?", [.text(key.rawValue)])
                changed = true
            }
            guard changed else { return }
            let revision = try Self.increment(directory.revision)
            let channel: Binding = selectionChannel.map { .text($0) } ?? .null
            try execute("UPDATE directory SET revision = ?, active_key = ?, selection_channel = ? WHERE id = 1",
                        [.integer(try Self.integer(revision)), .text(key.rawValue), channel])
        }
    }

    // MARK: - Test-only storage fault boundary

    func storagePageCountForTesting() throws -> Int32 {
        try validateStorage()
        guard let database else { throw HostLifecycleIssue.unavailable }
        let value = try Self.scalar(database, "PRAGMA page_count")
        guard value >= 0, value <= Int64(Int32.max) else { throw HostLifecycleIssue.incompatibleSchema }
        return Int32(value)
    }

    func limitStorageForTesting(pages: Int32) throws {
        guard pages >= 0 else { throw HostLifecycleIssue.incompatibleSchema }
        try validateStorage()
        guard let database else { throw HostLifecycleIssue.unavailable }
        if pages == 0 {
            try Self.execute(database, "PRAGMA max_page_count=1073741823")
            try Self.execute(database, "PRAGMA wal_checkpoint(TRUNCATE)")
        } else {
            try Self.execute(database, "PRAGMA wal_checkpoint(TRUNCATE)")
            try Self.execute(database, "PRAGMA max_page_count=\(pages)")
        }
    }

    // MARK: - Storage transactions and identity

    @discardableResult
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try validateStorage()
        guard let database else { throw HostLifecycleIssue.unavailable }
        try Self.execute(database, "BEGIN IMMEDIATE")
        do {
            let value = try body()
            try Self.execute(database, "COMMIT")
            return value
        } catch {
            try? Self.execute(database, "ROLLBACK")
            throw error
        }
    }

    @discardableResult
    func readTransaction<T>(_ body: () throws -> T) throws -> T {
        try validateStorage()
        guard let database else { throw HostLifecycleIssue.unavailable }
        try Self.execute(database, "BEGIN")
        do {
            let value = try body()
            try Self.execute(database, "COMMIT")
            return value
        } catch {
            try? Self.execute(database, "ROLLBACK")
            throw error
        }
    }

    private func validateStorage() throws {
        #if canImport(Darwin)
        do {
            try Self.verifyStorage(directory: directory, identity: databaseIdentity)
        } catch {
            throw HostLifecycleIssue.storageUnavailable
        }
        #else
        guard database != nil else { throw HostLifecycleIssue.unavailable }
        #endif
    }

    #if canImport(Darwin)
    private static func verifyStorage(directory: IngressDirectory, identity: stat) throws {
        try directory.validateIdentity()
        let descriptor = openat(directory.fd, databaseFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw StatusIngressError.unsafeDirectory }
        defer { close(descriptor) }
        var current = stat()
        guard fstat(descriptor, &current) == 0,
              current.st_mode & S_IFMT == S_IFREG,
              current.st_dev == identity.st_dev,
              current.st_ino == identity.st_ino,
              current.st_uid == identity.st_uid,
              current.st_mode == identity.st_mode,
              current.st_nlink == 1 else {
            throw StatusIngressError.unsafeDirectory
        }
    }
    #endif

    // MARK: - SQLite helpers

    func statement(_ sql: String, _ bindings: [Binding]) throws -> OpaquePointer {
        guard let database else { throw HostLifecycleIssue.unavailable }
        var result: OpaquePointer?
        let status = sqlite3_prepare_v2(database, sql, -1, &result, nil)
        guard status == SQLITE_OK, let result else { throw Self.issue(status) }
        for (index, value) in bindings.enumerated() {
            let bindStatus: Int32
            switch value {
            case .text(let text):
                bindStatus = text.withCString {
                    sqlite3_bind_text(result, Int32(index + 1), $0, -1, Self.transient)
                }
            case .integer(let number):
                bindStatus = sqlite3_bind_int64(result, Int32(index + 1), number)
            case .double(let number):
                bindStatus = sqlite3_bind_double(result, Int32(index + 1), number)
            case .data(let data):
                bindStatus = data.withUnsafeBytes {
                    sqlite3_bind_blob(result, Int32(index + 1), $0.baseAddress, Int32($0.count), Self.transient)
                }
            case .null:
                bindStatus = sqlite3_bind_null(result, Int32(index + 1))
            }
            guard bindStatus == SQLITE_OK else {
                sqlite3_finalize(result)
                throw Self.issue(bindStatus)
            }
        }
        return result
    }

    func execute(_ sql: String, _ bindings: [Binding] = []) throws {
        guard let database else { throw HostLifecycleIssue.unavailable }
        try Self.execute(database, sql, bindings)
    }

    func scalar(_ sql: String, _ bindings: [Binding] = []) throws -> Int64 {
        guard let database else { throw HostLifecycleIssue.unavailable }
        return try Self.scalar(database, sql, bindings)
    }

    func row<T>(_ sql: String, _ bindings: [Binding] = [],
                _ mapping: (OpaquePointer) throws -> T) throws -> T? {
        let values = try rows(sql, bindings, mapping)
        guard values.count <= 1 else { throw HostLifecycleIssue.incompatibleSchema }
        return values.first
    }

    func rows<T>(_ sql: String, _ bindings: [Binding] = [],
                 _ mapping: (OpaquePointer) throws -> T) throws -> [T] {
        let statement = try statement(sql, bindings)
        defer { sqlite3_finalize(statement) }
        var values: [T] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return values }
            guard status == SQLITE_ROW else { throw Self.issue(status) }
            values.append(try mapping(statement))
        }
    }

    static func execute(_ database: OpaquePointer, _ sql: String,
                        _ bindings: [Binding] = []) throws {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw issue(prepared) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            let status: Int32
            switch value {
            case .text(let text):
                status = text.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, transient) }
            case .integer(let number):
                status = sqlite3_bind_int64(statement, Int32(index + 1), number)
            case .double(let number):
                status = sqlite3_bind_double(statement, Int32(index + 1), number)
            case .data(let data):
                status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32($0.count), transient)
                }
            case .null:
                status = sqlite3_bind_null(statement, Int32(index + 1))
            }
            guard status == SQLITE_OK else { throw issue(status) }
        }
        let status = sqlite3_step(statement)
        guard status == SQLITE_ROW || status == SQLITE_DONE else { throw issue(status) }
    }

    static func scalar(_ database: OpaquePointer, _ sql: String,
                       _ bindings: [Binding] = []) throws -> Int64 {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw issue(prepared) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            let status: Int32
            switch value {
            case .text(let text):
                status = text.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, transient) }
            case .integer(let number):
                status = sqlite3_bind_int64(statement, Int32(index + 1), number)
            case .double(let number):
                status = sqlite3_bind_double(statement, Int32(index + 1), number)
            case .data(let data):
                status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32($0.count), transient)
                }
            case .null:
                status = sqlite3_bind_null(statement, Int32(index + 1))
            }
            guard status == SQLITE_OK else { throw issue(status) }
        }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw HostLifecycleIssue.storageUnavailable }
        return sqlite3_column_int64(statement, 0)
    }

    static func strings(_ database: OpaquePointer, _ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw issue(prepared) }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return values }
            guard status == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) else {
                throw HostLifecycleIssue.storageUnavailable
            }
            values.append(String(cString: bytes))
        }
    }

    static func transaction<T>(_ database: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execute(database, "BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute(database, "COMMIT")
            return value
        } catch {
            try? execute(database, "ROLLBACK")
            throw error
        }
    }

    static func issue(_ status: Int32) -> HostLifecycleIssue {
        switch status {
        case SQLITE_CONSTRAINT: .wrongOwner
        case SQLITE_CORRUPT, SQLITE_NOTADB: .incompatibleSchema
        default: .storageUnavailable
        }
    }

    // MARK: - Scalar conversions

    static func integer(_ value: UInt64) throws -> Int64 {
        guard value <= UInt64(Int64.max) else { throw HostLifecycleIssue.incompatibleSchema }
        return Int64(value)
    }

    static func integer(_ value: UInt) throws -> Int64 {
        guard value <= UInt(Int64.max) else { throw HostLifecycleIssue.incompatibleSchema }
        return Int64(value)
    }

    static func increment(_ value: UInt64) throws -> UInt64 {
        guard value < UInt64.max else { throw HostLifecycleIssue.incompatibleSchema }
        return value + 1
    }

    static func unsigned(_ value: Int64) throws -> UInt64 {
        guard value >= 0 else { throw HostLifecycleIssue.incompatibleSchema }
        return UInt64(value)
    }

    static func unsigned(_ value: Int64) throws -> UInt {
        guard value >= 0, UInt64(value) <= UInt64(UInt.max) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return UInt(value)
    }

    // MARK: - Column helpers

    func uuid(_ statement: OpaquePointer, _ index: Int32) throws -> UUID {
        guard let value = UUID(uuidString: try text(statement, index)) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return value
    }

    func text(_ statement: OpaquePointer, _ index: Int32) throws -> String {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let bytes = sqlite3_column_text(statement, index) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return String(cString: bytes)
    }

    func optionalText(_ statement: OpaquePointer, _ index: Int32) throws -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return try text(statement, index)
    }

    func integer(_ statement: OpaquePointer, _ index: Int32) throws -> Int64 {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return sqlite3_column_int64(statement, index)
    }

    func optionalInteger(_ statement: OpaquePointer, _ index: Int32) throws -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, index)
    }

    func data(_ statement: OpaquePointer, _ index: Int32) throws -> Data {
        guard let bytes = sqlite3_column_blob(statement, index) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
    }

    func optionalData(_ statement: OpaquePointer, _ index: Int32) throws -> Data? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return try data(statement, index)
    }

    // MARK: - Codec

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        do { return try JSONEncoder().encode(value) }
        catch { throw HostLifecycleIssue.storageUnavailable }
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw HostLifecycleIssue.incompatibleSchema }
    }

    // MARK: - Validation

    static func isSafeChannel(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func isSafeRelativeBundlePath(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 4_096, !value.hasPrefix("/"), !value.contains("\\") else {
            return false
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        return !components.isEmpty && components.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0")
        }
    }
}
