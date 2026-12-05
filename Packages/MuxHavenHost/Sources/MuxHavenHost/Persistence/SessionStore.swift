import Foundation
import CSQLite
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum SessionStoreError: Error, Equatable, Sendable {
    case unavailable, unsafeLocation, incompatibleSchema, invalidRecord
}

/// Single catalogue writer. Transactions acknowledge metadata, never terminal transcripts.
public final class SessionStore: @unchecked Sendable {
    public enum ManagedLayout: Int64, Sendable {
        case compatibility = 2
        case surface = 3
    }
    enum State: String, Sendable {
        case reserved, started, unknown, ended
    }

    /// One managed create's durable intent and outcome. The catalogue is the
    /// per-build owner of this record; the Host directory additionally pins
    /// capacity and routing authority.
    struct CatalogueOperation: Equatable, Sendable {
        let id: UUID
        let recordID: SessionRecordID
        let terminalID: TerminalSessionID
        let intent: String
        let state: State
        let session: TerminalSession?
    }

    static let schema1Tables: Set<String> = ["meta", "records", "attempts"]
    static let schema2Tables: Set<String> = schema1Tables.union([
        "catalogue_operations", "transferred_attempts", "transfer_ends",
        "transfer_attempt_cleanups", "process_end_records",
    ])
    static let schema1Indexes: Set<String> = ["records_updated"]
    static let schema2Indexes: Set<String> = schema1Indexes.union(["catalogue_operations_terminal"])
    static let schema3Tables = schema2Tables.union([
        "surface_replacement_attempts", "conversation_stop_intents", "conversation_stop_receipts",
        "conversation_contexts",
    ])
    private static let schema3Definitions: [String: String] = [
        "surface_replacement_attempts": "CREATE TABLE surface_replacement_attempts (operation_id TEXT PRIMARY KEY NOT NULL, record_id TEXT NOT NULL, replacement_terminal TEXT NOT NULL UNIQUE, request BLOB NOT NULL, prepared BLOB, phase TEXT NOT NULL CHECK (phase IN ('reserved','prepared','published','aborted')))",
        "conversation_stop_intents": "CREATE TABLE conversation_stop_intents (allocation_id TEXT NOT NULL, operation_id TEXT NOT NULL, purpose TEXT NOT NULL, identity BLOB NOT NULL, PRIMARY KEY (allocation_id, operation_id, purpose))",
        "conversation_stop_receipts": "CREATE TABLE conversation_stop_receipts (allocation_id TEXT NOT NULL, operation_id TEXT NOT NULL, purpose TEXT NOT NULL, receipt BLOB NOT NULL, cleanup TEXT NOT NULL CHECK (cleanup IN ('unconfirmed','confirmed')), PRIMARY KEY (allocation_id, operation_id, purpose))",
        "conversation_contexts": "CREATE TABLE conversation_contexts (terminal_id TEXT PRIMARY KEY NOT NULL, record_id TEXT NOT NULL, generation TEXT NOT NULL, restoration BLOB NOT NULL)",
    ]

    /// Host-owned agent-orchestration rows. They are additive to surface schema
    /// 3: an older catalogue without them remains valid, and the writer creates
    /// them transactionally without rewriting records or the schema version.
    static let agentTables: Set<String> = [
        "agent_families", "agent_members", "agent_operations", "agent_events",
        "agent_requests", "agent_notices", "agent_control",
    ]
    static let agentIndexes: Set<String> = [
        "agent_families_credential", "agent_members_main", "agent_operations_main",
        "agent_events_dedupe", "agent_events_pending", "agent_requests_open",
        "agent_notices_open", "agent_control_main",
    ]
    private static let agentDefinitions: [String: String] = [
        "agent_families": "CREATE TABLE agent_families (main_id TEXT PRIMARY KEY NOT NULL, credential_hash TEXT NOT NULL, credential_revision INTEGER NOT NULL CHECK (credential_revision > 0), host_generation TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL)",
        "agent_members": "CREATE TABLE agent_members (record_id TEXT PRIMARY KEY NOT NULL, main_id TEXT NOT NULL, parent_id TEXT, role TEXT NOT NULL CHECK (role IN ('main','child')), one_shot INTEGER NOT NULL CHECK (one_shot IN (0,1)), title TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, CHECK ((role = 'main' AND parent_id IS NULL AND record_id = main_id) OR (role = 'child' AND parent_id IS NOT NULL AND parent_id = main_id AND record_id <> main_id)))",
        "agent_operations": "CREATE TABLE agent_operations (operation_id TEXT PRIMARY KEY NOT NULL, main_id TEXT, kind TEXT NOT NULL CHECK (kind IN ('createMain','spawn','send','answer','permit','stop')), child_id TEXT, intent TEXT NOT NULL, state TEXT NOT NULL CHECK (state IN ('reserved','unknown','started','settled')), credential_hash TEXT, credential_revision INTEGER, created_at REAL NOT NULL, updated_at REAL NOT NULL)",
        "agent_events": "CREATE TABLE agent_events (event_id TEXT PRIMARY KEY NOT NULL, main_id TEXT NOT NULL, child_id TEXT NOT NULL, kind TEXT NOT NULL CHECK (kind IN ('waiting','permission','completed','failed','attention')), observed_at REAL NOT NULL, detail TEXT, request_id TEXT, result BLOB, dedupe_key TEXT NOT NULL, terminal_id TEXT, host_generation TEXT, claim_id TEXT, claim_expires_at REAL, acknowledged_at REAL, resolved_by TEXT CHECK (resolved_by IN ('acknowledge','status','control','replaced')), created_at REAL NOT NULL)",
        "agent_requests": "CREATE TABLE agent_requests (child_id TEXT NOT NULL, request_id TEXT NOT NULL, binding TEXT NOT NULL, event_id TEXT NOT NULL, main_id TEXT NOT NULL, kind TEXT NOT NULL CHECK (kind IN ('permission','form')), tool TEXT NOT NULL, detail TEXT, created_at REAL NOT NULL, resolved_at REAL, resolution TEXT CHECK (resolution IN ('acknowledged','replaced','control','status','dismissed')), PRIMARY KEY (child_id, request_id, binding))",
        "agent_notices": "CREATE TABLE agent_notices (notice_id TEXT PRIMARY KEY NOT NULL, main_id TEXT NOT NULL, child_id TEXT, kind TEXT NOT NULL CHECK (kind IN ('userRequested','approvalRequired','unhandledFailure')), message TEXT NOT NULL, request_id TEXT, event_id TEXT, revision_key TEXT, due_at REAL, created_at REAL NOT NULL, resolved_at REAL, resolution TEXT CHECK (resolution IN ('acknowledged','status','control','replaced','returnControl','dismissed')))",
        "agent_control": "CREATE TABLE agent_control (child_id TEXT PRIMARY KEY NOT NULL, main_id TEXT NOT NULL, takeover INTEGER NOT NULL CHECK (takeover IN (0,1)), updated_at REAL NOT NULL)",
        "agent_families_credential": "CREATE UNIQUE INDEX agent_families_credential ON agent_families(credential_hash)",
        "agent_members_main": "CREATE INDEX agent_members_main ON agent_members(main_id, role, record_id)",
        "agent_operations_main": "CREATE INDEX agent_operations_main ON agent_operations(main_id, state, updated_at)",
        "agent_events_dedupe": "CREATE UNIQUE INDEX agent_events_dedupe ON agent_events(main_id, child_id, dedupe_key)",
        "agent_events_pending": "CREATE INDEX agent_events_pending ON agent_events(main_id, acknowledged_at, observed_at, event_id)",
        "agent_requests_open": "CREATE INDEX agent_requests_open ON agent_requests(main_id, resolved_at, created_at)",
        "agent_notices_open": "CREATE INDEX agent_notices_open ON agent_notices(main_id, resolved_at, due_at)",
        "agent_control_main": "CREATE INDEX agent_control_main ON agent_control(main_id)",
    ]

    let lock = NSRecursiveLock()
    var database: OpaquePointer?
    public private(set) var hostID: UUID = UUID()
    let managed: Bool
    /// True when the validated catalogue contains the complete additive agent
    /// orchestration schema. Older surface catalogues remain readable without it.
    private(set) var agentSchemaPresent = false
    public var supportsAgentOrchestration: Bool {
        managed && schemaVersion == 3 && agentSchemaPresent
    }
    /// Test-only fault seam at the real catalogue write boundary. It is inert
    /// unless a regression installs it to model a failed save before a local
    /// destructive call.
    var saveFault: (@Sendable () throws -> Void)?
    private(set) var schemaVersion = 1
    #if canImport(Darwin)
    private let directory: IngressDirectory
    #endif

    public init(directory requested: URL, readOnly: Bool = false, managed: Bool = false,
                namespace expectedNamespace: String? = nil, layout: ManagedLayout? = nil,
                existingHostID: UUID? = nil) throws {
        self.managed = managed
        #if canImport(Darwin)
        let create = !readOnly && existingHostID == nil
        directory = try IngressDirectory(requested, create: create)
        let file = "sessions.sqlite"
        let fd = openat(directory.fd, file, (readOnly ? O_RDONLY : O_RDWR) | (create ? O_CREAT : 0)
                        | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw SessionStoreError.unsafeLocation }
        var info = stat()
        let safe = fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o600 && info.st_nlink == 1
        close(fd)
        guard safe else { throw SessionStoreError.unsafeLocation }
        let url = directory.url.appendingPathComponent(file)
        #else
        throw SessionStoreError.unavailable
        #endif
        #if canImport(Darwin)
        guard sqlite3_open_v2(url.path, &database, (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }; database = nil
            throw SessionStoreError.unavailable
        }
        do {
            let version = try scalar("PRAGMA user_version")
            guard let database else { throw SessionStoreError.unavailable }
            var existingManagedIdentity: UUID?
            if managed {
                if let expectedNamespace, !HostDeploymentNamespace.isSupported(expectedNamespace) {
                    throw SessionStoreError.incompatibleSchema
                }
                let writerLayout = layout ?? .surface
                if version != 0, let layout, version != layout.rawValue { throw SessionStoreError.incompatibleSchema }
                switch version {
                case 0:
                    guard create,
                          try scalar("SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") == 0 else {
                        throw SessionStoreError.incompatibleSchema
                    }
                    try Self.configure(database)
                    try Self.transaction(database) {
                        try Self.createManagedSchema(database, layout: writerLayout)
                        try Self.run(database, "PRAGMA user_version=\(writerLayout.rawValue)")
                        try Self.verifyManagedSchema(database, version: Int(writerLayout.rawValue))
                    }
                    schemaVersion = Int(writerLayout.rawValue)
                    agentSchemaPresent = writerLayout == .surface
                case 1:
                    // Old validated history remains readable, never writer-compatible.
                    // No configure/WAL/schema mutation precedes this fence.
                    guard readOnly else { throw SessionStoreError.incompatibleSchema }
                    try Self.verifySchemaVersion1(database)
                    existingManagedIdentity = try Self.readManagedIdentity(
                        database, expectedNamespace: expectedNamespace)
                    schemaVersion = 1
                case 2, 3:
                    guard readOnly || version == writerLayout.rawValue else { throw SessionStoreError.incompatibleSchema }
                    try Self.verifyManagedSchema(database, version: Int(version))
                    let agentState = try Self.agentSchemaState(database)
                    if agentState == .partial { throw SessionStoreError.incompatibleSchema }
                    let identity = try Self.readManagedIdentity(
                        database, expectedNamespace: expectedNamespace)
                    guard existingHostID == nil || identity == existingHostID else { throw SessionStoreError.invalidRecord }
                    existingManagedIdentity = identity
                    schemaVersion = Int(version)
                    agentSchemaPresent = agentState == .complete
                    if !readOnly {
                        try Self.configure(database)
                        // Additive only: a validated surface catalogue from an
                        // earlier build gains the orchestration rows without a
                        // record rewrite or version change.
                        if version == 3, agentState == .absent, writerLayout == .surface {
                            try Self.transaction(database) { try Self.createAgentSchema(database) }
                            try Self.verifyManagedSchema(database, version: 3)
                            agentSchemaPresent = true
                        }
                    }
                default:
                    throw SessionStoreError.incompatibleSchema
                }
            } else {
                guard version == 0 || version == 1 else { throw SessionStoreError.incompatibleSchema }
                if version == 1 {
                    try Self.verifySchemaVersion1(database)
                } else {
                    guard !readOnly, try scalar("SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'") == 0 else {
                        throw SessionStoreError.incompatibleSchema
                    }
                }
                if !readOnly {
                    try Self.configure(database)
                }
                if version == 0 {
                    try Self.transaction(database) {
                        try Self.createLegacySchema(database)
                        try Self.run(database, "PRAGMA user_version=1")
                    }
                }
                schemaVersion = 1
            }
            if readOnly {
                if let existingManagedIdentity {
                    hostID = existingManagedIdentity
                    return
                }
                try readHostID()
                return
            }
            if let existingManagedIdentity {
                hostID = existingManagedIdentity
                return
            }
            if let bytes = try blobs("SELECT CAST(value AS BLOB) FROM meta WHERE key='hostID'").first,
               let text = String(data: bytes, encoding: .utf8), let id = UUID(uuidString: text) { hostID = id }
            else { try execute("INSERT INTO meta(key,value) VALUES('hostID',?)", [.text(hostID.uuidString)]) }
        } catch {
            try? execute("ROLLBACK")
            sqlite3_close(database); database = nil
            throw error
        }
        #endif
    }

    deinit { if let database { sqlite3_close(database) } }

    private func readHostID() throws {
        guard let bytes = try blobs("SELECT CAST(value AS BLOB) FROM meta WHERE key='hostID'").first,
              let text = String(data: bytes, encoding: .utf8), let id = UUID(uuidString: text) else {
            throw SessionStoreError.incompatibleSchema
        }
        hostID = id
    }

    private static func configure(_ database: OpaquePointer) throws {
        sqlite3_busy_timeout(database, 1_000)
        try run(database, "PRAGMA journal_mode=WAL")
        try run(database, "PRAGMA synchronous=FULL")
    }

    private static func transaction(_ database: OpaquePointer, _ body: () throws -> Void) throws {
        try run(database, "BEGIN IMMEDIATE")
        do {
            try body()
            try run(database, "COMMIT")
        } catch {
            try? run(database, "ROLLBACK")
            throw error
        }
    }

    private static func run(_ database: OpaquePointer, _ sql: String,
                            _ bindings: [Binding] = []) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw SessionStoreError.unavailable }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            let status: Int32
            switch value {
            case .text(let text):
                status = text.withCString {
                    sqlite3_bind_text(statement, Int32(index + 1), $0, -1, transient)
                }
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
            guard status == SQLITE_OK else { throw SessionStoreError.unavailable }
        }
        let status = sqlite3_step(statement)
        guard status == SQLITE_ROW || status == SQLITE_DONE else {
            throw SessionStoreError.unavailable
        }
    }

    private static func createLegacySchema(_ database: OpaquePointer) throws {
        try run(database, "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try run(database, "CREATE TABLE IF NOT EXISTS records (id TEXT PRIMARY KEY, terminal TEXT NOT NULL UNIQUE, active INTEGER NOT NULL, generation TEXT NOT NULL, updated REAL NOT NULL, payload BLOB NOT NULL)")
        try run(database, "CREATE TABLE IF NOT EXISTS attempts (terminal TEXT PRIMARY KEY, record_id TEXT NOT NULL, payload BLOB NOT NULL)")
        try run(database, "CREATE INDEX IF NOT EXISTS records_updated ON records(updated DESC, id)")
    }

    private static func createManagedSchema(_ database: OpaquePointer, layout: ManagedLayout) throws {
        try run(database, "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try run(database, """
            CREATE TABLE IF NOT EXISTS records (
                id TEXT PRIMARY KEY,
                terminal TEXT NOT NULL UNIQUE,
                active INTEGER NOT NULL,
                generation TEXT NOT NULL,
                updated REAL NOT NULL,
                payload BLOB NOT NULL,
                context_revision INTEGER NOT NULL DEFAULT 0,
                context_fingerprint TEXT NOT NULL DEFAULT ''
            )
            """)
        try run(database, "CREATE TABLE IF NOT EXISTS attempts (terminal TEXT PRIMARY KEY, record_id TEXT NOT NULL, payload BLOB NOT NULL)")
        try run(database, "CREATE INDEX IF NOT EXISTS records_updated ON records(updated DESC, id)")
        try createManagedOperationTables(database)
        if layout == .surface {
            for definition in schema3Definitions.values { try run(database, definition) }
            try createAgentSchema(database)
        }
    }

    /// Creates only the additive orchestration rows. Callers validate the
    /// surrounding catalogue and run this in a transaction.
    private static func createAgentSchema(_ database: OpaquePointer) throws {
        for name in agentDefinitions.keys.sorted() {
            guard let definition = agentDefinitions[name] else { throw SessionStoreError.incompatibleSchema }
            try run(database, definition)
        }
    }

    enum AgentSchemaState: Equatable { case absent, complete, partial }

    private static func agentSchemaState(_ database: OpaquePointer) throws -> AgentSchemaState {
        let actual = try objects(database)
        let present = actual.intersection(agentTables.union(agentIndexes))
        if present.isEmpty { return .absent }
        return present == agentTables.union(agentIndexes) ? .complete : .partial
    }

    private static func createManagedOperationTables(_ database: OpaquePointer) throws {
        try run(database, """
            CREATE TABLE IF NOT EXISTS catalogue_operations (
                operation_id TEXT PRIMARY KEY,
                record_id TEXT NOT NULL,
                terminal_id TEXT NOT NULL,
                intent TEXT NOT NULL,
                state TEXT NOT NULL,
                session BLOB,
                updated REAL NOT NULL
            )
            """)
        try run(database, "CREATE UNIQUE INDEX IF NOT EXISTS catalogue_operations_terminal ON catalogue_operations(terminal_id)")
        try run(database, """
            CREATE TABLE IF NOT EXISTS transferred_attempts (
                terminal TEXT PRIMARY KEY,
                record_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                transferred_at REAL NOT NULL
            )
            """)
        try run(database, """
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
        try run(database, """
            CREATE TABLE IF NOT EXISTS transfer_attempt_cleanups (
                record_id TEXT NOT NULL,
                terminal_id TEXT PRIMARY KEY,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                state TEXT NOT NULL,
                updated REAL NOT NULL
            )
            """)
        // Owner-qualified process-end provenance. A `terminating` row is the
        // durable uncertainty marker; only an actual owner reap may promote it
        // to `observed`. Imported history and old weak writers never create it.
        try run(database, """
            CREATE TABLE IF NOT EXISTS process_end_records (
                terminal_id TEXT PRIMARY KEY,
                record_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                state TEXT NOT NULL CHECK (state IN ('intent', 'observed')),
                updated REAL NOT NULL
            )
            """)
    }

    private static func tables(_ database: OpaquePointer) throws -> Set<String> {
        Set(try strings(database, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"))
    }

    private static func objects(_ database: OpaquePointer) throws -> Set<String> {
        Set(try strings(database, "SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'"))
    }

    private static func columns(_ database: OpaquePointer, _ table: String) throws -> Set<String> {
        Set(try strings(database, "SELECT name FROM pragma_table_info('\(table)')"))
    }

    private struct ColumnShape: Equatable {
        let name: String
        let type: String
        let notNull: Int64
        let defaultValue: String?
        let primaryKey: Int64

        init(_ name: String, _ type: String, notNull: Bool, defaultValue: String? = nil,
             primaryKey: Int64 = 0) {
            self.name = name
            self.type = type
            self.notNull = notNull ? 1 : 0
            self.defaultValue = defaultValue
            self.primaryKey = primaryKey
        }
    }

    private struct IndexColumn: Equatable {
        let name: String
        let descending: Int64
    }

    private struct NamedIndex {
        let unique: Bool
        let columns: [IndexColumn]
    }

    private struct IndexShape {
        let name: String
        let unique: Bool
        let origin: String
        let partial: Bool
    }

    static func verifySchemaVersion1(_ database: OpaquePointer) throws {
        guard try tables(database) == schema1Tables,
              try objects(database) == schema1Tables.union(schema1Indexes) else {
            throw SessionStoreError.incompatibleSchema
        }
        try verifyColumns(database, "meta", [
            ColumnShape("key", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("value", "TEXT", notNull: true),
        ])
        try verifyColumns(database, "records", [
            ColumnShape("id", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("terminal", "TEXT", notNull: true),
            ColumnShape("active", "INTEGER", notNull: true),
            ColumnShape("generation", "TEXT", notNull: true),
            ColumnShape("updated", "REAL", notNull: true),
            ColumnShape("payload", "BLOB", notNull: true),
        ])
        try verifyColumns(database, "attempts", [
            ColumnShape("terminal", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("record_id", "TEXT", notNull: true),
            ColumnShape("payload", "BLOB", notNull: true),
        ])
        try verifyIndexes(database, table: "meta", primaryKey: ["key"], unique: [])
        try verifyIndexes(database, table: "records", primaryKey: ["id"], unique: [["terminal"]],
                          named: ["records_updated": NamedIndex(unique: false, columns: [
                              IndexColumn(name: "updated", descending: 1),
                              IndexColumn(name: "id", descending: 0),
                          ])])
        try verifyIndexes(database, table: "attempts", primaryKey: ["terminal"], unique: [])
        try verifyDefinitions(database, schema1Definitions)
    }

    private static func verifyManagedSchema(_ database: OpaquePointer, version: Int = 3) throws {
        let expectedTables = version == 3 ? schema3Tables : schema2Tables
        let agentState = try agentSchemaState(database)
        if version != 3, agentState != .absent { throw SessionStoreError.incompatibleSchema }
        guard agentState != .partial,
              try tables(database) == expectedTables.union(agentState == .complete ? agentTables : []),
              try objects(database) == expectedTables.union(schema2Indexes)
                .union(agentState == .complete ? agentTables.union(agentIndexes) : []) else {
            throw SessionStoreError.incompatibleSchema
        }
        try verifyColumns(database, "meta", [
            ColumnShape("key", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("value", "TEXT", notNull: true),
        ])
        try verifyColumns(database, "records", [
            ColumnShape("id", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("terminal", "TEXT", notNull: true),
            ColumnShape("active", "INTEGER", notNull: true),
            ColumnShape("generation", "TEXT", notNull: true),
            ColumnShape("updated", "REAL", notNull: true),
            ColumnShape("payload", "BLOB", notNull: true),
            ColumnShape("context_revision", "INTEGER", notNull: true, defaultValue: "0"),
            ColumnShape("context_fingerprint", "TEXT", notNull: true, defaultValue: "''"),
        ])
        try verifyColumns(database, "attempts", [
            ColumnShape("terminal", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("record_id", "TEXT", notNull: true),
            ColumnShape("payload", "BLOB", notNull: true),
        ])
        try verifyColumns(database, "catalogue_operations", [
            ColumnShape("operation_id", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("record_id", "TEXT", notNull: true),
            ColumnShape("terminal_id", "TEXT", notNull: true),
            ColumnShape("intent", "TEXT", notNull: true),
            ColumnShape("state", "TEXT", notNull: true),
            ColumnShape("session", "BLOB", notNull: false),
            ColumnShape("updated", "REAL", notNull: true),
        ])
        try verifyColumns(database, "transferred_attempts", [
            ColumnShape("terminal", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("record_id", "TEXT", notNull: true),
            ColumnShape("host_id", "TEXT", notNull: true),
            ColumnShape("generation", "TEXT", notNull: true),
            ColumnShape("transferred_at", "REAL", notNull: true),
        ])
        try verifyColumns(database, "transfer_ends", [
            ColumnShape("operation_id", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("record_id", "TEXT", notNull: true),
            ColumnShape("terminal_id", "TEXT", notNull: true),
            ColumnShape("host_id", "TEXT", notNull: true),
            ColumnShape("generation", "TEXT", notNull: true),
            ColumnShape("state", "TEXT", notNull: true),
            ColumnShape("receipt", "BLOB", notNull: false),
            ColumnShape("updated", "REAL", notNull: true),
        ])
        try verifyColumns(database, "transfer_attempt_cleanups", [
            ColumnShape("record_id", "TEXT", notNull: true),
            ColumnShape("terminal_id", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("host_id", "TEXT", notNull: true),
            ColumnShape("generation", "TEXT", notNull: true),
            ColumnShape("state", "TEXT", notNull: true),
            ColumnShape("updated", "REAL", notNull: true),
        ])
        try verifyColumns(database, "process_end_records", [
            ColumnShape("terminal_id", "TEXT", notNull: false, primaryKey: 1),
            ColumnShape("record_id", "TEXT", notNull: true),
            ColumnShape("host_id", "TEXT", notNull: true),
            ColumnShape("generation", "TEXT", notNull: true),
            ColumnShape("state", "TEXT", notNull: true),
            ColumnShape("updated", "REAL", notNull: true),
        ])
        try verifyIndexes(database, table: "meta", primaryKey: ["key"], unique: [])
        try verifyIndexes(database, table: "records", primaryKey: ["id"], unique: [["terminal"]],
                          named: ["records_updated": NamedIndex(unique: false, columns: [
                              IndexColumn(name: "updated", descending: 1),
                              IndexColumn(name: "id", descending: 0),
                          ])])
        try verifyIndexes(database, table: "attempts", primaryKey: ["terminal"], unique: [])
        try verifyIndexes(database, table: "catalogue_operations", primaryKey: ["operation_id"], unique: [],
                          named: ["catalogue_operations_terminal": NamedIndex(
                              unique: true, columns: [IndexColumn(name: "terminal_id", descending: 0)]
                          )])
        try verifyIndexes(database, table: "transferred_attempts", primaryKey: ["terminal"], unique: [])
        try verifyIndexes(database, table: "transfer_ends", primaryKey: ["operation_id"], unique: [])
        try verifyIndexes(database, table: "transfer_attempt_cleanups", primaryKey: ["terminal_id"], unique: [])
        try verifyDefinitions(database, schema2Definitions)
        if version == 3 { try verifyDefinitions(database, schema3Definitions) }
        guard agentState == .complete else { return }
        try verifyColumns(database, "agent_families", [
            ColumnShape("main_id", "TEXT", notNull: true, primaryKey: 1),
            ColumnShape("credential_hash", "TEXT", notNull: true),
            ColumnShape("credential_revision", "INTEGER", notNull: true),
            ColumnShape("host_generation", "TEXT", notNull: true),
            ColumnShape("created_at", "REAL", notNull: true),
            ColumnShape("updated_at", "REAL", notNull: true),
        ])
        try verifyColumns(database, "agent_members", [
            ColumnShape("record_id", "TEXT", notNull: true, primaryKey: 1),
            ColumnShape("main_id", "TEXT", notNull: true),
            ColumnShape("parent_id", "TEXT", notNull: false),
            ColumnShape("role", "TEXT", notNull: true),
            ColumnShape("one_shot", "INTEGER", notNull: true),
            ColumnShape("title", "TEXT", notNull: true),
            ColumnShape("created_at", "REAL", notNull: true),
            ColumnShape("updated_at", "REAL", notNull: true),
        ])
        try verifyColumns(database, "agent_operations", [
            ColumnShape("operation_id", "TEXT", notNull: true, primaryKey: 1),
            ColumnShape("main_id", "TEXT", notNull: false),
            ColumnShape("kind", "TEXT", notNull: true),
            ColumnShape("child_id", "TEXT", notNull: false),
            ColumnShape("intent", "TEXT", notNull: true),
            ColumnShape("state", "TEXT", notNull: true),
            ColumnShape("credential_hash", "TEXT", notNull: false),
            ColumnShape("credential_revision", "INTEGER", notNull: false),
            ColumnShape("created_at", "REAL", notNull: true),
            ColumnShape("updated_at", "REAL", notNull: true),
        ])
        try verifyColumns(database, "agent_events", [
            ColumnShape("event_id", "TEXT", notNull: true, primaryKey: 1),
            ColumnShape("main_id", "TEXT", notNull: true),
            ColumnShape("child_id", "TEXT", notNull: true),
            ColumnShape("kind", "TEXT", notNull: true),
            ColumnShape("observed_at", "REAL", notNull: true),
            ColumnShape("detail", "TEXT", notNull: false),
            ColumnShape("request_id", "TEXT", notNull: false),
            ColumnShape("result", "BLOB", notNull: false),
            ColumnShape("dedupe_key", "TEXT", notNull: true),
            ColumnShape("terminal_id", "TEXT", notNull: false),
            ColumnShape("host_generation", "TEXT", notNull: false),
            ColumnShape("claim_id", "TEXT", notNull: false),
            ColumnShape("claim_expires_at", "REAL", notNull: false),
            ColumnShape("acknowledged_at", "REAL", notNull: false),
            ColumnShape("resolved_by", "TEXT", notNull: false),
            ColumnShape("created_at", "REAL", notNull: true),
        ])
        try verifyColumns(database, "agent_requests", [
            ColumnShape("child_id", "TEXT", notNull: true, primaryKey: 1),
            ColumnShape("request_id", "TEXT", notNull: true, primaryKey: 2),
            ColumnShape("binding", "TEXT", notNull: true, primaryKey: 3),
            ColumnShape("event_id", "TEXT", notNull: true),
            ColumnShape("main_id", "TEXT", notNull: true),
            ColumnShape("kind", "TEXT", notNull: true),
            ColumnShape("tool", "TEXT", notNull: true),
            ColumnShape("detail", "TEXT", notNull: false),
            ColumnShape("created_at", "REAL", notNull: true),
            ColumnShape("resolved_at", "REAL", notNull: false),
            ColumnShape("resolution", "TEXT", notNull: false),
        ])
        try verifyColumns(database, "agent_notices", [
            ColumnShape("notice_id", "TEXT", notNull: true, primaryKey: 1),
            ColumnShape("main_id", "TEXT", notNull: true),
            ColumnShape("child_id", "TEXT", notNull: false),
            ColumnShape("kind", "TEXT", notNull: true),
            ColumnShape("message", "TEXT", notNull: true),
            ColumnShape("request_id", "TEXT", notNull: false),
            ColumnShape("event_id", "TEXT", notNull: false),
            ColumnShape("revision_key", "TEXT", notNull: false),
            ColumnShape("due_at", "REAL", notNull: false),
            ColumnShape("created_at", "REAL", notNull: true),
            ColumnShape("resolved_at", "REAL", notNull: false),
            ColumnShape("resolution", "TEXT", notNull: false),
        ])
        try verifyColumns(database, "agent_control", [
            ColumnShape("child_id", "TEXT", notNull: true, primaryKey: 1),
            ColumnShape("main_id", "TEXT", notNull: true),
            ColumnShape("takeover", "INTEGER", notNull: true),
            ColumnShape("updated_at", "REAL", notNull: true),
        ])
        try verifyIndexes(database, table: "agent_families", primaryKey: ["main_id"], unique: [],
                          named: ["agent_families_credential": NamedIndex(
                              unique: true, columns: [IndexColumn(name: "credential_hash", descending: 0)])])
        try verifyIndexes(database, table: "agent_members", primaryKey: ["record_id"], unique: [],
                          named: ["agent_members_main": NamedIndex(unique: false, columns: [
                              IndexColumn(name: "main_id", descending: 0),
                              IndexColumn(name: "role", descending: 0),
                              IndexColumn(name: "record_id", descending: 0)])])
        try verifyIndexes(database, table: "agent_operations", primaryKey: ["operation_id"], unique: [],
                          named: ["agent_operations_main": NamedIndex(unique: false, columns: [
                              IndexColumn(name: "main_id", descending: 0),
                              IndexColumn(name: "state", descending: 0),
                              IndexColumn(name: "updated_at", descending: 0)])])
        try verifyIndexes(database, table: "agent_events", primaryKey: ["event_id"], unique: [],
                          named: [
                              "agent_events_dedupe": NamedIndex(unique: true, columns: [
                                  IndexColumn(name: "main_id", descending: 0),
                                  IndexColumn(name: "child_id", descending: 0),
                                  IndexColumn(name: "dedupe_key", descending: 0)]),
                              "agent_events_pending": NamedIndex(unique: false, columns: [
                                  IndexColumn(name: "main_id", descending: 0),
                                  IndexColumn(name: "acknowledged_at", descending: 0),
                                  IndexColumn(name: "observed_at", descending: 0),
                                  IndexColumn(name: "event_id", descending: 0)]),
                          ])
        try verifyIndexes(database, table: "agent_requests", primaryKey: ["child_id", "request_id", "binding"], unique: [],
                          named: ["agent_requests_open": NamedIndex(unique: false, columns: [
                              IndexColumn(name: "main_id", descending: 0),
                              IndexColumn(name: "resolved_at", descending: 0),
                              IndexColumn(name: "created_at", descending: 0)])])
        try verifyIndexes(database, table: "agent_notices", primaryKey: ["notice_id"], unique: [],
                          named: ["agent_notices_open": NamedIndex(unique: false, columns: [
                              IndexColumn(name: "main_id", descending: 0),
                              IndexColumn(name: "resolved_at", descending: 0),
                              IndexColumn(name: "due_at", descending: 0)])])
        try verifyIndexes(database, table: "agent_control", primaryKey: ["child_id"], unique: [],
                          named: ["agent_control_main": NamedIndex(unique: false, columns: [
                              IndexColumn(name: "main_id", descending: 0)])])
        try verifyDefinitions(database, agentDefinitions)
    }

    /// Exact definitions of the tables and named indexes this catalogue owns.
    /// SQLite's structural PRAGMAs do not expose CHECK, collation, STRICT or
    /// generated-column semantics, so an unrecognised definition is refused
    /// before WAL configuration or migration. The comparison tokenizes the
    /// stored DDL rather than accepting any merely name-compatible schema.
    private static let schema1Definitions: [String: String] = [
        "meta": "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        "records": "CREATE TABLE records (id TEXT PRIMARY KEY, terminal TEXT NOT NULL UNIQUE, active INTEGER NOT NULL, generation TEXT NOT NULL, updated REAL NOT NULL, payload BLOB NOT NULL)",
        "attempts": "CREATE TABLE attempts (terminal TEXT PRIMARY KEY, record_id TEXT NOT NULL, payload BLOB NOT NULL)",
        "records_updated": "CREATE INDEX records_updated ON records(updated DESC, id)",
    ]

    private static let schema2Definitions: [String: String] = [
        "meta": "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        "records": "CREATE TABLE records (id TEXT PRIMARY KEY, terminal TEXT NOT NULL UNIQUE, active INTEGER NOT NULL, generation TEXT NOT NULL, updated REAL NOT NULL, payload BLOB NOT NULL, context_revision INTEGER NOT NULL DEFAULT 0, context_fingerprint TEXT NOT NULL DEFAULT '')",
        "attempts": "CREATE TABLE attempts (terminal TEXT PRIMARY KEY, record_id TEXT NOT NULL, payload BLOB NOT NULL)",
        "records_updated": "CREATE INDEX records_updated ON records(updated DESC, id)",
        "catalogue_operations": "CREATE TABLE catalogue_operations (operation_id TEXT PRIMARY KEY, record_id TEXT NOT NULL, terminal_id TEXT NOT NULL, intent TEXT NOT NULL, state TEXT NOT NULL, session BLOB, updated REAL NOT NULL)",
        "catalogue_operations_terminal": "CREATE UNIQUE INDEX catalogue_operations_terminal ON catalogue_operations(terminal_id)",
        "transferred_attempts": "CREATE TABLE transferred_attempts (terminal TEXT PRIMARY KEY, record_id TEXT NOT NULL, host_id TEXT NOT NULL, generation TEXT NOT NULL, transferred_at REAL NOT NULL)",
        "transfer_ends": "CREATE TABLE transfer_ends (operation_id TEXT PRIMARY KEY, record_id TEXT NOT NULL, terminal_id TEXT NOT NULL, host_id TEXT NOT NULL, generation TEXT NOT NULL, state TEXT NOT NULL, receipt BLOB, updated REAL NOT NULL)",
        "transfer_attempt_cleanups": "CREATE TABLE transfer_attempt_cleanups (record_id TEXT NOT NULL, terminal_id TEXT PRIMARY KEY, host_id TEXT NOT NULL, generation TEXT NOT NULL, state TEXT NOT NULL, updated REAL NOT NULL)",
        "process_end_records": "CREATE TABLE process_end_records (terminal_id TEXT PRIMARY KEY, record_id TEXT NOT NULL, host_id TEXT NOT NULL, generation TEXT NOT NULL, state TEXT NOT NULL CHECK (state IN ('intent', 'observed')), updated REAL NOT NULL)",
    ]

    private static func verifyDefinitions(_ database: OpaquePointer,
                                          _ expected: [String: String]) throws {
        for (name, definition) in expected {
            guard let stored = try schemaDefinition(database, name),
                  let actual = definitionTokens(stored),
                  let wanted = definitionTokens(definition),
                  actual == wanted else {
                throw SessionStoreError.incompatibleSchema
            }
        }
    }

    private static func schemaDefinition(_ database: OpaquePointer, _ name: String) throws -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database,
                                 "SELECT sql FROM sqlite_master WHERE name = ? AND type IN ('table','index')",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SessionStoreError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        guard name.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK else {
            throw SessionStoreError.unavailable
        }
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW: return text(statement, 0)
        default: throw SessionStoreError.unavailable
        }
    }

    /// A small lexer is enough to pin the owned DDL. It is not a SQL parser:
    /// any extra token (CHECK, COLLATE, STRICT, GENERATED, table options) makes
    /// the definition differ from the accepted form and fails closed.
    private static func definitionTokens(_ sql: String) -> [String]? {
        var tokens: [String] = []
        var index = sql.startIndex
        while index < sql.endIndex {
            let character = sql[index]
            if character.isWhitespace {
                index = sql.index(after: index)
                continue
            }
            if character == "-" {
                let next = sql.index(after: index)
                if next < sql.endIndex, sql[next] == "-" {
                    index = next
                    while index < sql.endIndex, sql[index] != "\n" { index = sql.index(after: index) }
                    continue
                }
            }
            if character == "/" {
                let next = sql.index(after: index)
                if next < sql.endIndex, sql[next] == "*" {
                    index = sql.index(after: next)
                    var closed = false
                    while index < sql.endIndex {
                        if sql[index] == "*", sql.index(after: index) < sql.endIndex,
                           sql[sql.index(after: index)] == "/" {
                            index = sql.index(index, offsetBy: 2)
                            closed = true
                            break
                        }
                        index = sql.index(after: index)
                    }
                    guard closed else { return nil }
                    continue
                }
            }
            if character == "'" || character == "\"" || character == "`" || character == "[" {
                let close: Character = character == "[" ? "]" : character
                var value = ""
                index = sql.index(after: index)
                var closed = false
                while index < sql.endIndex {
                    let current = sql[index]
                    if current == close {
                        let next = sql.index(after: index)
                        if close != "]", next < sql.endIndex, sql[next] == close {
                            value.append(close)
                            index = sql.index(after: next)
                            continue
                        }
                        closed = true
                        index = next
                        break
                    }
                    value.append(current)
                    index = sql.index(after: index)
                }
                guard closed else { return nil }
                tokens.append("quoted:" + value)
                continue
            }
            if character.isLetter || character.isNumber || character == "_" || character == "$" {
                var word = ""
                while index < sql.endIndex {
                    let current = sql[index]
                    guard current.isLetter || current.isNumber || current == "_" || current == "$" else { break }
                    word.append(current)
                    index = sql.index(after: index)
                }
                tokens.append(word.lowercased())
                continue
            }
            tokens.append(String(character))
            index = sql.index(after: index)
        }
        return tokens
    }

    private static func verifyColumns(_ database: OpaquePointer, _ table: String,
                                      _ expected: [ColumnShape]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database,
                                 "SELECT name, type, \"notnull\", dflt_value, pk FROM pragma_table_info(?)",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SessionStoreError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        guard table.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK else {
            throw SessionStoreError.unavailable
        }
        var actual: [ColumnShape] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW, let name = text(statement, 0), let type = text(statement, 1) else {
                throw SessionStoreError.incompatibleSchema
            }
            actual.append(ColumnShape(
                name, type, notNull: (integer(statement, 2) ?? 0) != 0,
                defaultValue: text(statement, 3), primaryKey: integer(statement, 4) ?? -1
            ))
        }
        guard actual == expected,
              try foreignKeyCount(database, table) == 0 else {
            throw SessionStoreError.incompatibleSchema
        }
    }

    private static func verifyIndexes(_ database: OpaquePointer, table: String, primaryKey: [String],
                                      unique expectedUnique: [[String]],
                                      named expectedNamed: [String: NamedIndex] = [:]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database,
                                 "SELECT name, \"unique\", origin, partial FROM pragma_index_list(?)",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SessionStoreError.unavailable
        }
        var shapes: [IndexShape] = []
        do {
            guard table.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK else {
                throw SessionStoreError.unavailable
            }
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW, let name = text(statement, 0),
                      let origin = text(statement, 2) else {
                    throw SessionStoreError.incompatibleSchema
                }
                shapes.append(IndexShape(name: name, unique: (integer(statement, 1) ?? 0) != 0,
                                         origin: origin, partial: (integer(statement, 3) ?? 0) != 0))
            }
        } catch {
            sqlite3_finalize(statement)
            throw error
        }
        sqlite3_finalize(statement)

        var actualPrimaryKey: [String]?
        var actualUnique: [[String]] = []
        var actualNamed: [String: NamedIndex] = [:]
        for shape in shapes {
            guard !shape.partial else { throw SessionStoreError.incompatibleSchema }
            let columns = try indexColumns(database, shape.name)
            switch shape.origin {
            case "pk":
                guard actualPrimaryKey == nil else { throw SessionStoreError.incompatibleSchema }
                actualPrimaryKey = columns.map(\.name)
            case "u":
                guard shape.unique else { throw SessionStoreError.incompatibleSchema }
                actualUnique.append(columns.map(\.name))
            case "c":
                guard let expected = expectedNamed[shape.name], shape.unique == expected.unique,
                      columns == expected.columns else {
                    throw SessionStoreError.incompatibleSchema
                }
                actualNamed[shape.name] = expected
            default:
                throw SessionStoreError.incompatibleSchema
            }
        }
        guard actualPrimaryKey == primaryKey,
              actualUnique.map({ $0.sorted() }).sorted(by: { $0.joined() < $1.joined() })
                == expectedUnique.map({ $0.sorted() }).sorted(by: { $0.joined() < $1.joined() }),
              actualNamed.keys.sorted() == expectedNamed.keys.sorted() else {
            throw SessionStoreError.incompatibleSchema
        }
    }

    private static func indexColumns(_ database: OpaquePointer, _ index: String) throws -> [IndexColumn] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database,
                                 "SELECT name, \"desc\" FROM pragma_index_xinfo(?) WHERE key=1 ORDER BY seqno",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SessionStoreError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        guard index.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK else {
            throw SessionStoreError.unavailable
        }
        var columns: [IndexColumn] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return columns }
            guard status == SQLITE_ROW, let name = text(statement, 0),
                  let descending = integer(statement, 1) else {
                throw SessionStoreError.incompatibleSchema
            }
            columns.append(IndexColumn(name: name, descending: descending))
        }
    }

    private static func foreignKeyCount(_ database: OpaquePointer, _ table: String) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT count(*) FROM pragma_foreign_key_list(?)",
                                 -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SessionStoreError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        guard table.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            throw SessionStoreError.incompatibleSchema
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private static func readManagedIdentity(_ database: OpaquePointer,
                                            expectedNamespace: String?) throws -> UUID {
        let hostIDs = try strings(database, "SELECT value FROM meta WHERE key='hostID'")
        guard hostIDs.count == 1, let hostID = UUID(uuidString: hostIDs[0]) else {
            throw SessionStoreError.incompatibleSchema
        }
        let namespaces = try strings(database, "SELECT value FROM meta WHERE key='namespace'")
        guard namespaces.count <= 1 else { throw SessionStoreError.incompatibleSchema }
        if let namespace = namespaces.first {
            guard HostDeploymentNamespace.isSupported(namespace),
                  expectedNamespace.map({ $0 == namespace }) ?? true else {
                throw SessionStoreError.incompatibleSchema
            }
        }
        return hostID
    }

    enum Binding { case text(String), integer(Int64), double(Double), data(Data), null }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    func statement(_ sql: String, _ bindings: [Binding]) throws -> OpaquePointer {
        guard let database else { throw SessionStoreError.unavailable }
        #if canImport(Darwin)
        try directory.validateIdentity()
        #endif
        var result: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &result, nil) == SQLITE_OK, let result else { throw SessionStoreError.unavailable }
        for (index, value) in bindings.enumerated() {
            let status: Int32
            switch value {
            case .text(let text): status = text.withCString { sqlite3_bind_text(result, Int32(index + 1), $0, -1, transient) }
            case .integer(let number): status = sqlite3_bind_int64(result, Int32(index + 1), number)
            case .double(let number): status = sqlite3_bind_double(result, Int32(index + 1), number)
            case .data(let data): status = data.withUnsafeBytes { sqlite3_bind_blob(result, Int32(index + 1), $0.baseAddress, Int32($0.count), transient) }
            case .null: status = sqlite3_bind_null(result, Int32(index + 1))
            }
            guard status == SQLITE_OK else { sqlite3_finalize(result); throw SessionStoreError.unavailable }
        }
        return result
    }

    func execute(_ sql: String, _ bindings: [Binding] = []) throws {
        let stmt = try statement(sql, bindings); defer { sqlite3_finalize(stmt) }
        let status = sqlite3_step(stmt)
        guard status == SQLITE_DONE || status == SQLITE_ROW else { throw SessionStoreError.unavailable }
    }

    func scalar(_ sql: String, _ bindings: [Binding] = []) throws -> Int {
        let stmt = try statement(sql, bindings); defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw SessionStoreError.unavailable }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func blobs(_ sql: String, _ bindings: [Binding] = []) throws -> [Data] {
        let stmt = try statement(sql, bindings); defer { sqlite3_finalize(stmt) }
        var values: [Data] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return values }
            guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { throw SessionStoreError.unavailable }
            values.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
        }
    }

    func row<T>(_ sql: String, _ bindings: [Binding] = [],
                _ mapping: (OpaquePointer) throws -> T) throws -> T? {
        let statement = try statement(sql, bindings)
        defer { sqlite3_finalize(statement) }
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw SessionStoreError.unavailable }
        let value = try mapping(statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw SessionStoreError.unavailable }
        return value
    }

    static func strings(_ database: OpaquePointer, _ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SessionStoreError.unavailable
        }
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

    static func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let bytes = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: bytes)
    }

    static func integer(_ statement: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, index)
    }

}
