import Foundation
import CSQLite
import MuxHavenCore
#if canImport(CryptoKit)
import CryptoKit
#endif

extension SessionStore {
    private func journalTransaction<T>(minimumLayout: ManagedLayout = .surface, _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard managed, schemaVersion >= minimumLayout.rawValue else { throw SessionStoreError.incompatibleSchema }
            try execute("BEGIN IMMEDIATE")
            do {
                let result = try body()
                try execute("COMMIT")
                return result
            } catch { try? execute("ROLLBACK"); throw error }
        }
    }

    // MARK: - Managed conversation and surface journals (schema 3 only)

    private static func executionDigest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(value)
        guard bytes.count <= 1_048_576 else { throw SessionStoreError.invalidRecord }
        #if canImport(CryptoKit)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        throw SessionStoreError.unavailable
        #endif
    }

    private static func journalData<T: Encodable>(_ value: T) throws -> Data {
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 1_048_576 else { throw SessionStoreError.invalidRecord }
        return bytes
    }

    static func surfaceRequestFingerprint(operationID: UUID, destination: OpenCodeSurface,
                                           restoration: HostRestoration, draft: String?) throws -> String {
        struct Input: Encodable {
            let operationID: UUID
            let destination: OpenCodeSurface
            let restoration: HostRestoration
            let draft: String?
        }
        // Draft bytes live only in this stack value and the digest computation.
        // The operation is also the delivery identity; the journal never stores Input.
        return try executionDigest(Input(operationID: operationID, destination: destination,
                                          restoration: restoration, draft: draft))
    }

    static func operationIntent(for request: OpenCodeConversationRequest,
                                agentChildMain: SessionRecordID? = nil) throws -> String {
        guard HostDirectoryStore.isSafeDirectory(request.workingDirectory),
              request.configuration.map({ HostDirectoryStore.isSafeDirectory($0.path) }) ?? true else {
            throw SessionStoreError.invalidRecord
        }
        // Ordinary requests keep the pre-orchestration fingerprint. A child
        // intent binds its exact stable parent and cannot be used as an ordinary create.
        guard let agentChildMain else { return try executionDigest(request) }
        struct ChildIntent: Encodable {
            let request: OpenCodeConversationRequest
            let agentChildMain: SessionRecordID
        }
        return try executionDigest(ChildIntent(request: request, agentChildMain: agentChildMain))
    }

    func beginConversationCreate(id: UUID, recordID: SessionRecordID, terminalID: TerminalSessionID,
                                 request: OpenCodeConversationRequest,
                                 agentChildMain: SessionRecordID? = nil) throws -> CatalogueOperation {
        guard managed, schemaVersion == 3 else { throw SessionStoreError.incompatibleSchema }
        return try beginOperation(id: id, recordID: recordID, terminalID: terminalID,
                                   intent: Self.operationIntent(for: request, agentChildMain: agentChildMain))
    }

    enum ConversationCreateStartAdmission: Sendable {
        case execute
        case retained(CatalogueOperation)
    }

    /// Only the winner of the catalogue CAS may attempt acquisition. Retained
    /// unknown/started operations join/repair; neither is permission to respawn.
    func admitConversationCreateStart(id: UUID, request: OpenCodeConversationRequest,
                                      agentChildMain: SessionRecordID? = nil) throws -> ConversationCreateStartAdmission {
        let intent = try Self.operationIntent(for: request, agentChildMain: agentChildMain)
        return try journalTransaction {
            guard let operation = try operation(id: id), operation.intent == intent else {
                throw SessionStoreError.invalidRecord
            }
            guard operation.state == .reserved else { return .retained(operation) }
            try execute("UPDATE catalogue_operations SET state = 'unknown', updated = ? WHERE operation_id = ? AND state = 'reserved'",
                        [.double(Date().timeIntervalSince1970), .text(id.uuidString)])
            return .execute
        }
    }

    /// An exact start acknowledgement can repair an unknown outcome, but no
    /// operation in unknown/started state authorizes acquiring a second lifetime.
    func recordConversationCreateStarted(id: UUID, request: OpenCodeConversationRequest,
                                          session: TerminalSession, owner: HostReference,
                                          restoration: HostConversationRestoration,
                                          agentChildMain: SessionRecordID? = nil) throws {
        let intent = try Self.operationIntent(for: request, agentChildMain: agentChildMain)
        try journalTransaction {
            guard let operation = try operation(id: id), operation.intent == intent,
                  operation.terminalID == session.id, session.surface == .conversation,
                  session.process.isLive, owner.hostID == hostID,
                  request.workingDirectory == restoration.launch.workingDirectory,
                  request.configuration == restoration.configuration else { throw SessionStoreError.invalidRecord }
            var saved = try Self.conversationSnapshot(session, recordID: operation.recordID, restoration: restoration)
            saved.metadata = request.metadata ?? session.metadata ?? SessionMetadata()
            if operation.state == .started {
                guard operation.session == saved,
                      try conversationGeneration(terminalID: session.id) == owner.generation,
                      try conversationRestoration(terminalID: session.id) == restoration else { throw SessionStoreError.invalidRecord }
                return
            }
            guard operation.state == .unknown else { throw SessionStoreError.invalidRecord }
            try writeConversationContext(recordID: operation.recordID, terminalID: session.id,
                                          generation: owner.generation, context: restoration)
            try execute("UPDATE catalogue_operations SET state = 'started', session = ?, updated = ? WHERE operation_id = ?",
                        [.data(try Self.journalData(saved)), .double(Date().timeIntervalSince1970), .text(id.uuidString)])
        }
    }

    /// Historical acknowledgement only: nil is never start admission or proof of
    /// cleanup. The caller must match the directory allocation and live Local
    /// commitment separately before publishing a currently running client.
    func conversationCreateAcknowledgement(id: UUID, request: OpenCodeConversationRequest,
                                           agentChildMain: SessionRecordID? = nil) throws -> HostedTerminalReference? {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { throw SessionStoreError.incompatibleSchema }
            let intent = try Self.operationIntent(for: request, agentChildMain: agentChildMain)
            // One SQLite snapshot also prevents a second store connection from
            // interleaving operation and context reads underneath this owner's lock.
            return try row("""
                SELECT o.operation_id, o.record_id, o.terminal_id, o.intent, o.state, o.session,
                       c.record_id, c.generation, c.restoration, c.terminal_id
                FROM catalogue_operations o LEFT JOIN conversation_contexts c ON c.terminal_id = o.terminal_id
                WHERE o.operation_id = ?
                """, [.text(id.uuidString)]) { statement -> HostedTerminalReference? in
                let record = try Self.legacyText(statement, 1), terminal = try Self.legacyText(statement, 2)
                guard try Self.legacyText(statement, 0) == id.uuidString,
                      let recordUUID = UUID(uuidString: record), recordUUID.uuidString == record,
                      let terminalUUID = UUID(uuidString: terminal), terminalUUID.uuidString == terminal,
                      try Self.legacyText(statement, 3) == intent,
                      let state = State(rawValue: try Self.legacyText(statement, 4)) else { throw SessionStoreError.invalidRecord }
                guard state == .started else { return nil }
                let value = try Self.legacyText(statement, 7)
                guard try Self.legacyText(statement, 6) == record, try Self.legacyText(statement, 9) == terminal,
                      let generation = UUID(uuidString: value), generation.uuidString == value else {
                    throw SessionStoreError.invalidRecord
                }
                let session: TerminalSession, restoration: HostConversationRestoration
                do {
                    session = try JSONDecoder().decode(TerminalSession.self, from: Self.legacyBlob(statement, 5))
                    restoration = try JSONDecoder().decode(HostConversationRestoration.self, from: Self.legacyBlob(statement, 8))
                } catch { throw SessionStoreError.invalidRecord }
                let recordID = SessionRecordID(recordUUID), terminalID = TerminalSessionID(terminalUUID)
                guard session.id == terminalID, session.recordID == recordID, session.process.isLive,
                      request.workingDirectory == restoration.launch.workingDirectory,
                      request.configuration == restoration.configuration,
                      session.openCodeConfiguration == restoration.configuration,
                      try Self.conversationSnapshot(session, recordID: recordID, restoration: restoration) == session else {
                    throw SessionStoreError.invalidRecord
                }
                return HostedTerminalReference(host: HostReference(hostID: hostID, generation: generation), terminalID: terminalID)
            } ?? nil
        }
    }

    /// Caller supplies the authenticated, committed current directory route.
    /// This is conditional catalogue publication, not a cross-DB transaction.
    @discardableResult
    func publishConversationCreate(id: UUID, request: OpenCodeConversationRequest, currentRoute: HostRecordRoute,
                                   agentChildMain: SessionRecordID? = nil) throws -> RetainedSession {
        let intent = try Self.operationIntent(for: request, agentChildMain: agentChildMain)
        return try journalTransaction {
            guard let operation = try operation(id: id), operation.intent == intent,
                  operation.state == .started, let session = operation.session,
                  operation.recordID == currentRoute.recordID, operation.terminalID == currentRoute.current.terminalID,
                  currentRoute.current.host.hostID == hostID, currentRoute.revision == 1,
                  try conversationGeneration(terminalID: session.id) == currentRoute.current.host.generation,
                  try conversationRestoration(terminalID: session.id) != nil else { throw SessionStoreError.invalidRecord }
            // A publication never changes an existing record's agent role. Only
            // the matching creator may publish its record, and a child's exact
            // family/member row commits atomically with the record itself.
            let member = try agentMember(recordID: operation.recordID)
            if let existing = try record(id: operation.recordID) {
                guard existing.terminal.id == operation.terminalID,
                      existing.generation == currentRoute.current.host.generation else { throw SessionStoreError.invalidRecord }
                if let agentChildMain {
                    guard member?.role == .child, member?.mainID == agentChildMain,
                          member?.parentID == agentChildMain, member?.oneShot == true else {
                        throw SessionStoreError.invalidRecord
                    }
                } else if member != nil {
                    throw SessionStoreError.invalidRecord
                }
                return existing
            }
            guard member == nil else { throw SessionStoreError.invalidRecord }
            let result = RetainedSession(id: operation.recordID, generation: currentRoute.current.host.generation, terminal: session)
            try saveRecord(result, replacementPublication: nil)
            if let agentChildMain {
                try recordAgentChildMember(mainID: agentChildMain, childID: operation.recordID,
                                           title: session.title, at: Date())
            }
            return result
        }
    }

    /// Managed readers must use the directory route, including during the
    /// commit/publication crash gap. Old catalogue bytes are retained as history,
    /// but are never returned as the current successor.
    func recordForRoute(_ route: HostRecordRoute) throws -> RetainedSession {
        try lock.withLock {
            guard route.current.host.hostID == hostID, let record = try record(id: route.recordID),
                  record.terminal.id == route.current.terminalID,
                  record.generation == route.current.host.generation else { throw HostLifecycleIssue.unavailable }
            return record
        }
    }

    func conversationRestoration(terminalID: TerminalSessionID) throws -> HostConversationRestoration? {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { return nil }
            guard let bytes = try blobs("SELECT restoration FROM conversation_contexts WHERE terminal_id = ?",
                                        [.text(terminalID.rawValue.uuidString)]).first else { return nil }
            return try JSONDecoder().decode(HostConversationRestoration.self, from: bytes)
        }
    }

    /// The live owner saves reviewed storage/configuration and tab context in the
    /// same catalogue transaction as its record. Home has no resume session ID,
    /// so these facts cannot be reconstructed from `openCodeResume` alone.
    func saveConversation(_ record: RetainedSession, restoration: HostConversationRestoration) throws {
        try journalTransaction {
            guard let current = try self.record(id: record.id), current.terminal.id == record.terminal.id,
                  current.generation == record.generation, record.terminal.surface == .conversation,
                  record.terminal.workingDirectory == restoration.launch.workingDirectory,
                  record.terminal.openCodeConfiguration == restoration.configuration,
                  (record.terminal.openCodeConversationTabs ?? []) == restoration.tabs,
                  record.terminal.openCodeConversationSelected == restoration.selected else { throw SessionStoreError.invalidRecord }
            try writeConversationContext(recordID: record.id, terminalID: record.terminal.id,
                                          generation: record.generation, context: restoration)
            try saveRecord(record, replacementPublication: nil)
        }
    }

    private func writeConversationContext(recordID: SessionRecordID, terminalID: TerminalSessionID,
                                           generation: UUID, context: HostConversationRestoration) throws {
        if let owner: String = try row("SELECT record_id FROM conversation_contexts WHERE terminal_id = ?",
                                       [.text(terminalID.rawValue.uuidString)], { Self.text($0, 0) ?? "" }),
           owner != recordID.rawValue.uuidString { throw SessionStoreError.invalidRecord }
        if let existing = try conversationGeneration(terminalID: terminalID), existing != generation { throw SessionStoreError.invalidRecord }
        try execute("INSERT INTO conversation_contexts(terminal_id, record_id, generation, restoration) VALUES(?, ?, ?, ?) ON CONFLICT(terminal_id) DO UPDATE SET restoration = excluded.restoration",
                    [.text(terminalID.rawValue.uuidString), .text(recordID.rawValue.uuidString),
                     .text(generation.uuidString), .data(try Self.journalData(context))])
    }

    private func conversationGeneration(terminalID: TerminalSessionID) throws -> UUID? {
        try row("SELECT generation FROM conversation_contexts WHERE terminal_id = ?", [.text(terminalID.rawValue.uuidString)]) {
            guard let value = Self.text($0, 0), let generation = UUID(uuidString: value) else { throw SessionStoreError.invalidRecord }
            return generation
        }
    }

    private static func conversationSnapshot(_ session: TerminalSession, recordID: SessionRecordID,
                                              restoration: HostConversationRestoration) throws -> TerminalSession {
        guard session.surface == .conversation, session.harness == .opencode,
              session.workingDirectory == restoration.launch.workingDirectory,
              (session.openCodeConversationTabs ?? []) == restoration.tabs,
              session.openCodeConversationSelected == restoration.selected else { throw SessionStoreError.invalidRecord }
        // Persist only catalogue metadata, never status payloads or client handles.
        return TerminalSession(id: session.id, title: session.title, workingDirectory: session.workingDirectory,
            harness: .opencode, harnessSessionID: restoration.selected, process: session.process,
            createdAt: session.createdAt, lastActivityAt: session.lastActivityAt,
            openCodeConfiguration: restoration.configuration, recordID: recordID, metadata: session.metadata,
            openCodeResume: restoration.selected.map { OpenCodeResumeContext(sessionID: $0, launch: restoration.launch,
                configuration: restoration.configuration, observedAt: session.createdAt, evidence: .managedResume) },
            surface: .conversation, openCodeConversationTabs: restoration.tabs, openCodeConversationSelected: restoration.selected)
    }

    struct SurfaceReplacementAttempt: Codable, Equatable, Sendable {
        enum Phase: String, Codable, Sendable { case reserved, prepared, published, aborted }
        let request: HostSurfaceReplacementRequest
        let prepared: HostSurfaceReplacementPrepared?
        let session: TerminalSession?
        let phase: Phase
    }

    private struct PreparedSurface: Codable {
        let descriptor: HostSurfaceReplacementPrepared
        let session: TerminalSession
    }

    func surfaceReplacementAttempt(_ id: UUID) throws -> SurfaceReplacementAttempt? {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { return nil }
            return try row("SELECT request, prepared, phase FROM surface_replacement_attempts WHERE operation_id = ?",
                           [.text(id.uuidString)]) { statement in
                let request = try JSONDecoder().decode(HostSurfaceReplacementRequest.self, from: Self.legacyBlob(statement, 0))
                let prepared = try sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil :
                    JSONDecoder().decode(PreparedSurface.self, from: Self.legacyBlob(statement, 1))
                guard let phase = SurfaceReplacementAttempt.Phase(rawValue: Self.text(statement, 2) ?? "") else { throw SessionStoreError.invalidRecord }
                return SurfaceReplacementAttempt(request: request, prepared: prepared?.descriptor,
                                                  session: prepared?.session, phase: phase)
            }
        }
    }

    /// Cheap catalogue-read gate. A changed prepared/published set is the only
    /// reason to re-scan the journals, so an unchanged broken operation is not
    /// retried on every catalogue publication.
    func surfaceReplacementReconciliationCounts() throws -> (pending: Int, published: Int) {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { return (0, 0) }
            return try row("""
                SELECT sum(CASE WHEN phase IN ('reserved','prepared') THEN 1 ELSE 0 END),
                       sum(CASE WHEN phase = 'published' THEN 1 ELSE 0 END)
                FROM surface_replacement_attempts WHERE phase IN ('reserved','prepared','published')
                """) { statement in
                (pending: Int(Self.integer(statement, 0) ?? 0),
                 published: Int(Self.integer(statement, 1) ?? 0))
            } ?? (0, 0)
        }
    }

    /// Pending acknowledgement is not evidence of a commit or abort. The caller
    /// still has to prove the exact directory outcome and current route.
    func reconcilableSurfaceReplacementAttempts() throws -> [SurfaceReplacementAttempt] {
        let ids: [UUID] = try lock.withLock {
            guard managed, schemaVersion == 3, let database else { return [] }
            return try Self.strings(database,
                "SELECT operation_id FROM surface_replacement_attempts WHERE phase IN ('reserved','prepared','published') ORDER BY rowid")
                .compactMap(UUID.init(uuidString:))
        }
        return try ids.compactMap { try surfaceReplacementAttempt($0) }
    }

    @discardableResult
    func beginSurfaceReplacement(_ request: HostSurfaceReplacementRequest) throws -> SurfaceReplacementAttempt {
        try journalTransaction {
            if let existing = try surfaceReplacementAttempt(request.id) {
                guard existing.request == request else { throw SessionStoreError.invalidRecord }; return existing
            }
            try validateCatalogueSource(request)
            guard try operation(id: request.id) == nil,
                  try operation(terminalID: request.replacementID) == nil,
                  try scalar("SELECT count(*) FROM attempts WHERE terminal = ?", [.text(request.replacementID.rawValue.uuidString)]) == 0 else {
                throw SessionStoreError.invalidRecord
            }
            guard try scalar("SELECT count(*) FROM surface_replacement_attempts WHERE record_id = ? AND phase IN ('reserved','prepared')",
                              [.text(request.source.recordID.rawValue.uuidString)]) == 0 else { throw SessionStoreError.invalidRecord }
            try execute("INSERT INTO surface_replacement_attempts(operation_id, record_id, replacement_terminal, request, phase) VALUES(?, ?, ?, ?, 'reserved')",
                        [.text(request.id.uuidString), .text(request.source.recordID.rawValue.uuidString),
                         .text(request.replacementID.rawValue.uuidString), .data(try Self.journalData(request))])
            return SurfaceReplacementAttempt(request: request, prepared: nil, session: nil, phase: .reserved)
        }
    }

    func prepareSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
                                    prepared: HostSurfaceReplacementPrepared, session: TerminalSession) throws {
        try journalTransaction {
            guard let existing = try surfaceReplacementAttempt(request.id), existing.request == request,
                  prepared.context.recordID == request.source.recordID,
                  prepared.replacement == request.replacementRoute.current,
                  session.id == request.replacementID, session.process.isLive else { throw SessionStoreError.invalidRecord }
            var saved: TerminalSession
            switch (request.destination, prepared.context.restoration) {
            case (.conversation, .openCodeConversation(let context)):
                saved = try Self.conversationSnapshot(session, recordID: request.source.recordID, restoration: context)
            case (.tui, .openCode(let resume)):
                guard session.surface != .conversation, resume.isValid,
                      session.openCodeResume == resume, session.workingDirectory == resume.launch.workingDirectory else { throw SessionStoreError.invalidRecord }
                var sanitized = session
                sanitized.activity = nil; sanitized.openCodeNativeTabs = nil; sanitized.openCodeAttention = nil
                sanitized.openCodeResume?.launch.bridgeID = nil; sanitized.recordID = request.source.recordID
                saved = sanitized
            default: throw SessionStoreError.invalidRecord
            }
            saved.metadata = prepared.context.metadata
            if existing.prepared != nil {
                guard existing.prepared == prepared, existing.session == saved else { throw SessionStoreError.invalidRecord }; return
            }
            guard existing.phase == .reserved else { throw SessionStoreError.invalidRecord }
            try validateCatalogueSource(request)
            try execute("UPDATE surface_replacement_attempts SET prepared = ?, phase = 'prepared' WHERE operation_id = ?",
                        [.data(try Self.journalData(PreparedSurface(descriptor: prepared, session: saved))), .text(request.id.uuidString)])
        }
    }

    private func validateCatalogueSource(_ request: HostSurfaceReplacementRequest) throws {
        guard request.source.current.host.hostID == hostID,
              let source = try record(id: request.source.recordID), source.terminal.id == request.source.current.terminalID,
              source.generation == request.source.current.host.generation,
              source.terminal.metadata == request.sourceContext.metadata,
              try upgradeContextRevision(recordID: source.id) == request.sourceContext.sourceRevision else { throw SessionStoreError.invalidRecord }
        switch (request.sourceSurface, request.sourceContext.restoration) {
        case (.conversation, .openCodeConversation(let context)):
            guard try conversationRestoration(terminalID: source.terminal.id) == context else { throw SessionStoreError.invalidRecord }
        case (.tui, .openCode(let resume)):
            guard source.terminal.surface != .conversation, source.terminal.openCodeResume == resume else { throw SessionStoreError.invalidRecord }
        default: throw SessionStoreError.invalidRecord
        }
    }

    @discardableResult
    func publishSurfaceReplacement(_ committed: HostSurfaceReplacementState,
                                    currentRoute: HostRecordRoute, live: Bool = false) throws -> RetainedSession {
        try journalTransaction {
            let request = committed.request
            guard committed.phase == .committed || committed.phase == .completed,
                  currentRoute == request.replacementRoute,
                  let attempt = try surfaceReplacementAttempt(request.id), attempt.request == request,
                  attempt.prepared == committed.prepared, let prepared = attempt.prepared,
                  var session = attempt.session else { throw SessionStoreError.invalidRecord }
            if attempt.phase == .published {
                var record = try recordForRoute(currentRoute)
                if live && record.terminal.process.isLive { return record }
                let process = live ? session.process : (record.terminal.process.isLive ? .interrupted : record.terminal.process)
                if record.terminal.process != process {
                    record.terminal.process = process
                    record.terminal.retentionReason = live ? nil : .interrupted
                    record.revision += 1
                    try saveRecord(record, replacementPublication: request.id)
                }
                return record
            }
            guard attempt.phase == .prepared else { throw SessionStoreError.invalidRecord }
            try validateCatalogueSource(request)
            if case .openCodeConversation(let context) = prepared.context.restoration {
                try writeConversationContext(recordID: request.source.recordID, terminalID: request.replacementID,
                                              generation: prepared.replacement.host.generation, context: context)
            }
            // Prepared bytes survive a Host restart; they prove identity, not liveness.
            if !live { session.process = .interrupted; session.retentionReason = .interrupted }
            let result = RetainedSession(id: request.source.recordID,
                generation: prepared.replacement.host.generation, terminal: session)
            try saveRecord(result, replacementPublication: request.id)
            try execute("UPDATE surface_replacement_attempts SET phase = 'published' WHERE operation_id = ?", [.text(request.id.uuidString)])
            return result
        }
    }

    func abortSurfaceReplacement(_ aborted: HostSurfaceReplacementState, currentRoute: HostRecordRoute) throws {
        try journalTransaction {
            guard aborted.phase == .aborted, currentRoute == aborted.request.source,
                  let existing = try surfaceReplacementAttempt(aborted.request.id),
                  existing.request == aborted.request, existing.phase != .published else { throw SessionStoreError.invalidRecord }
            try execute("UPDATE surface_replacement_attempts SET phase = 'aborted' WHERE operation_id = ?",
                        [.text(aborted.request.id.uuidString)])
        }
    }

    /// The owner has read exact directory absence before calling. This closes
    /// only the local pre-reservation intent; it creates no cleanup/end proof.
    func abandonUnreservedSurfaceReplacement(_ request: HostSurfaceReplacementRequest) throws {
        try journalTransaction {
            guard let existing = try surfaceReplacementAttempt(request.id), existing.request == request,
                  existing.phase == .reserved, existing.prepared == nil, existing.session == nil else {
                throw SessionStoreError.invalidRecord
            }
            try execute("UPDATE surface_replacement_attempts SET phase = 'aborted' WHERE operation_id = ?",
                        [.text(request.id.uuidString)])
        }
    }

    private func validateSurfaceSave(_ record: RetainedSession, publicationID: UUID?) throws {
        let pending = try blobs("SELECT request FROM surface_replacement_attempts WHERE record_id = ? AND phase IN ('reserved','prepared')",
                                [.text(record.id.rawValue.uuidString)])
        for bytes in pending {
            let request = try JSONDecoder().decode(HostSurfaceReplacementRequest.self, from: bytes)
            guard record.terminal.id == request.source.current.terminalID
                || (publicationID == request.id && record.terminal.id == request.replacementID) else { throw SessionStoreError.invalidRecord }
        }
        for bytes in try blobs("SELECT request FROM surface_replacement_attempts WHERE record_id = ? AND phase = 'published'",
                               [.text(record.id.rawValue.uuidString)]) {
            let request = try JSONDecoder().decode(HostSurfaceReplacementRequest.self, from: bytes)
            guard record.terminal.id != request.source.current.terminalID else { throw SessionStoreError.invalidRecord }
        }
    }

    /// Old/provisional cleanup updates retained attempt history, not the current
    /// workbench record. It cannot insert a new attempt or fabricate PTY evidence.
    func saveHistoricalAttempt(_ record: RetainedSession) throws {
        try journalTransaction {
            guard let current = try self.record(id: record.id), current.terminal.id != record.terminal.id,
                  try scalar("SELECT count(*) FROM attempts WHERE terminal = ? AND record_id = ?",
                              [.text(record.terminal.id.rawValue.uuidString), .text(record.id.rawValue.uuidString)]) == 1 else { throw SessionStoreError.invalidRecord }
            guard let previous = try decode(blobs("SELECT payload FROM attempts WHERE terminal = ?",
                                                  [.text(record.terminal.id.rawValue.uuidString)])).first,
                  previous.id == record.id, previous.generation == record.generation,
                  record.terminal.recordID == record.id else { throw SessionStoreError.invalidRecord }
            var sanitized = record; sanitized.terminal.openCodeResume?.launch.bridgeID = nil
            try execute("UPDATE attempts SET payload = ? WHERE terminal = ? AND record_id = ?",
                        [.data(try Self.journalData(sanitized)), .text(record.terminal.id.rawValue.uuidString), .text(record.id.rawValue.uuidString)])
        }
    }

    func recordConversationStopIntent(_ identity: HostConversationStopIdentity) throws {
        try journalTransaction {
            guard identity.terminal.host.hostID == hostID, identity.surface == .conversation,
                  identity.ticket.hostGeneration == identity.terminal.host.generation,
                  identity.ticket.launch.terminalID == identity.terminal.terminalID else { throw SessionStoreError.invalidRecord }
            if let operation = try operation(id: identity.allocationID) {
                guard operation.recordID == identity.recordID, operation.terminalID == identity.terminal.terminalID,
                      operation.session.map({ $0.surface == .conversation }) ?? true else { throw SessionStoreError.invalidRecord }
            } else if let replacement = try surfaceReplacementAttempt(identity.allocationID) {
                guard replacement.request.source.recordID == identity.recordID,
                      replacement.request.replacementID == identity.terminal.terminalID,
                      replacement.request.destination == .conversation,
                      replacement.request.source.current.host == identity.terminal.host else { throw SessionStoreError.invalidRecord }
            } else { throw SessionStoreError.invalidRecord }
            if let generation = try conversationGeneration(terminalID: identity.terminal.terminalID),
               generation != identity.terminal.host.generation { throw SessionStoreError.invalidRecord }
            if let cleanup = try attemptCleanupRow(terminalID: identity.terminal.terminalID) {
                guard cleanup.recordID == identity.recordID, cleanup.host == identity.terminal.host else {
                    throw SessionStoreError.invalidRecord
                }
            } else {
                // Canonical owned-execution uncertainty is durable before effects,
                // in the same transaction as the purpose/ticket-bound intent.
                try execute("INSERT INTO transfer_attempt_cleanups(record_id, terminal_id, host_id, generation, state, updated) VALUES(?, ?, ?, ?, 'unconfirmed', ?)",
                    [.text(identity.recordID.rawValue.uuidString), .text(identity.terminal.terminalID.rawValue.uuidString),
                     .text(identity.terminal.host.hostID.uuidString), .text(identity.terminal.host.generation.uuidString),
                     .double(Date().timeIntervalSince1970)])
            }
            let bindings = Self.stopBindings(identity)
            if let existing = try blobs("SELECT identity FROM conversation_stop_intents WHERE allocation_id = ? AND operation_id = ? AND purpose = ?", bindings).first {
                guard try JSONDecoder().decode(HostConversationStopIdentity.self, from: existing) == identity else { throw SessionStoreError.invalidRecord }
                return
            }
            try execute("INSERT INTO conversation_stop_intents(allocation_id, operation_id, purpose, identity) VALUES(?, ?, ?, ?)",
                        bindings + [.data(try Self.journalData(identity))])
        }
    }

    struct ConversationStop: Equatable, Sendable {
        let receipt: HostConversationStopReceipt
        let cleanupConfirmed: Bool
    }

    func conversationStopIntent(allocationID: UUID, operationID: UUID,
        purpose: HostConversationStopPurpose) throws -> HostConversationStopIdentity? {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { throw SessionStoreError.incompatibleSchema }
            guard let bytes = try blobs("SELECT identity FROM conversation_stop_intents WHERE allocation_id = ? AND operation_id = ? AND purpose = ?",
                [.text(allocationID.uuidString), .text(operationID.uuidString), .text(purpose.rawValue)]).first else { return nil }
            let identity = try JSONDecoder().decode(HostConversationStopIdentity.self, from: bytes)
            guard identity.allocationID == allocationID, identity.operationID == operationID,
                  identity.purpose == purpose, identity.terminal.host.hostID == hostID,
                  identity.surface == .conversation, identity.ticket.launch.terminalID == identity.terminal.terminalID,
                  identity.ticket.hostGeneration == identity.terminal.host.generation else { throw SessionStoreError.invalidRecord }
            return identity
        }
    }

    func confirmedConversationEnd(recordID: SessionRecordID,
        terminal: HostedTerminalReference) throws -> HostConversationStopReceipt? {
        try lock.withLock {
            guard managed, schemaVersion == 3, terminal.host.hostID == hostID else { throw SessionStoreError.incompatibleSchema }
            let receipts = try blobs("SELECT receipt FROM conversation_stop_receipts WHERE cleanup = 'confirmed'")
                .map { try JSONDecoder().decode(HostConversationStopReceipt.self, from: $0) }
                .filter { $0.identity.recordID == recordID && $0.identity.terminal == terminal
                    && ($0.identity.purpose == .userEnd || $0.identity.purpose == .maintenance) }
            guard receipts.count <= 1 else { throw SessionStoreError.invalidRecord }
            guard let receipt = receipts.first else { return nil }
            let identity = receipt.identity
            guard try conversationStopIntent(allocationID: identity.allocationID, operationID: identity.operationID,
                purpose: identity.purpose) == identity,
                try attemptCleanup(recordID: recordID, terminalID: terminal.terminalID, host: terminal.host) == .confirmed else {
                throw SessionStoreError.invalidRecord
            }
            return receipt
        }
    }

    /// Only an actual Local child-reap observation qualifies. A provisional or
    /// historical PTY need not be the catalogue's current surface anymore.
    func recordSurfaceReplacementPTYEnd(_ request: HostSurfaceReplacementRequest, source: Bool,
        observed: HostSourceEndLiveState) throws {
        try journalTransaction {
            let terminal = source ? request.source.current : request.replacementRoute.current
            guard let attempt = try surfaceReplacementAttempt(request.id), attempt.request == request,
                  (source ? request.sourceSurface : request.destination) == .tui,
                  terminal.host.hostID == hostID, observed.session.id == terminal.terminalID,
                  observed.session.surface != .conversation, observed.processEndObserved,
                  case .exited = observed.session.process else { throw SessionStoreError.invalidRecord }
            var session = observed.session
            session.recordID = request.source.recordID
            try writeObservedProcessEndLocked(RetainedSession(id: request.source.recordID,
                generation: terminal.host.generation, terminal: session))
        }
    }

    private static func stopBindings(_ identity: HostConversationStopIdentity) -> [Binding] {
        [.text(identity.allocationID.uuidString), .text(identity.operationID.uuidString), .text(identity.purpose.rawValue)]
    }

    func conversationStop(_ identity: HostConversationStopIdentity) throws -> ConversationStop? {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { return nil }
            return try row("SELECT receipt, cleanup FROM conversation_stop_receipts WHERE allocation_id = ? AND operation_id = ? AND purpose = ?",
                           Self.stopBindings(identity)) { statement in
                let receipt = try JSONDecoder().decode(HostConversationStopReceipt.self, from: Self.legacyBlob(statement, 0))
                try receipt.validate(expected: identity)
                guard let cleanup = Self.text(statement, 1), cleanup == "confirmed" || cleanup == "unconfirmed" else { throw SessionStoreError.invalidRecord }
                return ConversationStop(receipt: receipt, cleanupConfirmed: cleanup == "confirmed")
            }
        }
    }

    func recordConversationStop(_ receipt: HostConversationStopReceipt, cleanupConfirmed: Bool) throws {
        try journalTransaction {
            let identity = receipt.identity, bindings = Self.stopBindings(identity)
            guard let intent = try blobs("SELECT identity FROM conversation_stop_intents WHERE allocation_id = ? AND operation_id = ? AND purpose = ?", bindings).first,
                  try JSONDecoder().decode(HostConversationStopIdentity.self, from: intent) == identity else { throw SessionStoreError.invalidRecord }
            if cleanupConfirmed {
                guard try attemptCleanup(recordID: identity.recordID, terminalID: identity.terminal.terminalID,
                                          host: identity.terminal.host) == .confirmed else { throw SessionStoreError.invalidRecord }
            }
            if let existing = try conversationStop(identity) {
                guard existing.receipt == receipt else { throw SessionStoreError.invalidRecord }
                if !cleanupConfirmed || existing.cleanupConfirmed { return }
                try execute("UPDATE conversation_stop_receipts SET cleanup = 'confirmed' WHERE allocation_id = ? AND operation_id = ? AND purpose = ?", bindings)
            } else {
                try execute("INSERT INTO conversation_stop_receipts(allocation_id, operation_id, purpose, receipt, cleanup) VALUES(?, ?, ?, ?, ?)",
                            bindings + [.data(try Self.journalData(receipt)), .text(cleanupConfirmed ? "confirmed" : "unconfirmed")])
            }
        }
    }

    func unresolvedConversationStops() throws -> [HostConversationStopIdentity] {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { return [] }
            return try blobs("SELECT i.identity FROM conversation_stop_intents i LEFT JOIN conversation_stop_receipts r ON r.allocation_id = i.allocation_id AND r.operation_id = i.operation_id AND r.purpose = i.purpose WHERE r.cleanup IS NULL OR r.cleanup <> 'confirmed'")
                .map { try JSONDecoder().decode(HostConversationStopIdentity.self, from: $0) }
        }
    }

    func pendingSurfaceReplacementCount() throws -> Int {
        try lock.withLock {
            guard managed, schemaVersion == 3 else { return 0 }
            return try scalar("SELECT count(*) FROM surface_replacement_attempts WHERE phase IN ('reserved','prepared')")
        }
    }

    public func claimNamespace(_ namespace: String) throws {
        try lock.withLock {
            try execute("INSERT INTO meta(key,value) VALUES('namespace',?) ON CONFLICT(key) DO NOTHING", [.text(namespace)])
            guard let bytes = try blobs("SELECT CAST(value AS BLOB) FROM meta WHERE key='namespace'").first,
                  String(data: bytes, encoding: .utf8) == namespace else { throw SessionStoreError.unsafeLocation }
        }
    }

    /// Installs a test-only save failure at the catalogue boundary. Production
    /// never calls this; it lets a regression order another End's local failure
    /// after a shared intent is already durable.
    func setSaveFaultForTesting(_ fault: (@Sendable () throws -> Void)?) {
        lock.withLock { saveFault = fault }
    }

    public func save(_ record: RetainedSession,
                      processEndObserved: Bool = false) throws {
        try saveRecord(record, processEndObserved: processEndObserved, replacementPublication: nil)
    }

    private func saveRecord(_ record: RetainedSession, processEndObserved: Bool = false,
                            replacementPublication: UUID?) throws {
        try lock.withLock {
            if let saveFault { try saveFault() }
            guard record.terminal.recordID == record.id else { throw SessionStoreError.invalidRecord }
            if processEndObserved {
                guard record.terminal.surface != .conversation, case .exited = record.terminal.process else {
                    throw SessionStoreError.invalidRecord
                }
            }
            var persisted = record
            if managed, schemaVersion == 2 {
                guard record.terminal.surface != .conversation,
                      record.terminal.openCodeConversationTabs == nil,
                      record.terminal.openCodeConversationSelected == nil else {
                    throw SessionStoreError.incompatibleSchema
                }
                persisted.terminal.surface = nil
            }
            var agentObservation: (mainID: SessionRecordID, previous: TerminalSession?)?
            if managed, schemaVersion == 3, agentSchemaPresent,
               let mainID = try agentChildMain(record.id) {
                agentObservation = (mainID, try self.record(id: record.id)?.terminal)
            }
            persisted.terminal.openCodeResume?.launch.bridgeID = nil
            let bytes = try JSONEncoder().encode(persisted)
            guard bytes.count <= 1_048_576 else { throw SessionStoreError.invalidRecord }
            let id = record.id.rawValue.uuidString, terminal = record.terminal.id.rawValue.uuidString
            guard let database else { throw SessionStoreError.unavailable }
            // Publication joins this canonical writer under the recursive lock;
            // the enclosing transaction owns rollback/commit, never an await.
            let ownsTransaction = sqlite3_get_autocommit(database) != 0
            if ownsTransaction { try execute("BEGIN IMMEDIATE") }
            do {
                if managed, schemaVersion == 3 {
                    try validateSurfaceSave(record, publicationID: replacementPublication)
                    if record.terminal.surface == .conversation,
                       let saved = try conversationRestoration(terminalID: record.terminal.id) {
                        let updated = try HostConversationRestoration(launch: saved.launch,
                            configuration: record.terminal.openCodeConfiguration,
                            tabs: record.terminal.openCodeConversationTabs ?? [], selected: record.terminal.openCodeConversationSelected)
                        try writeConversationContext(recordID: record.id, terminalID: record.terminal.id,
                                                      generation: record.generation, context: updated)
                    }
                }
                let context: ManagedContext?
                if managed {
                    // The upgrade context counter is independent of activity
                    // revisions. Only fields that define the reviewed recovery
                    // target advance it; a terminal that was merely recovered keeps
                    // the same evaluated context.
                    let previous = try row(
                        "SELECT context_revision, context_fingerprint FROM records WHERE id=?",
                        [.text(id)]
                    ) { statement in
                        (Self.integer(statement, 0) ?? 0, Self.text(statement, 1) ?? "")
                    }
                    context = try Self.managedContext(record, previous: previous, surfaceSchema: schemaVersion == 3,
                        conversation: schemaVersion == 3 ? conversationRestoration(terminalID: record.terminal.id) : nil)
                } else {
                    context = nil
                }
                try execute("INSERT INTO attempts(terminal,record_id,payload) VALUES(?,?,?) ON CONFLICT(terminal) DO UPDATE SET payload=excluded.payload", [.text(terminal), .text(id), .data(bytes)])
                if let context {
                    try execute("""
                        INSERT INTO records(id,terminal,active,generation,updated,payload,context_revision,context_fingerprint)
                        VALUES(?,?,?,?,?,?,?,?)
                        ON CONFLICT(id) DO UPDATE SET
                            terminal=excluded.terminal,
                            active=excluded.active,
                            generation=excluded.generation,
                            updated=excluded.updated,
                            payload=excluded.payload,
                            context_revision=excluded.context_revision,
                            context_fingerprint=excluded.context_fingerprint
                        """, [.text(id), .text(terminal), .integer(record.terminal.process.isLive ? 1 : 0),
                              .text(record.generation.uuidString), .double(record.terminal.lastActivityAt.timeIntervalSince1970),
                              .data(bytes), .integer(context.revision), .text(context.fingerprint)])
                } else {
                    try execute("INSERT INTO records(id,terminal,active,generation,updated,payload) VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET terminal=excluded.terminal, active=excluded.active, generation=excluded.generation, updated=excluded.updated, payload=excluded.payload", [.text(id), .text(terminal), .integer(record.terminal.process.isLive ? 1 : 0), .text(record.generation.uuidString), .double(record.terminal.lastActivityAt.timeIntervalSince1970), .data(bytes)])
                }
                if processEndObserved, managed {
                    try writeObservedProcessEndLocked(record)
                }
                if let agentObservation {
                    try recordAgentObservation(
                        mainID: agentObservation.mainID, childID: record.id,
                        previous: agentObservation.previous, current: record,
                        at: record.terminal.lastActivityAt)
                }
                if ownsTransaction { try execute("COMMIT") }
            } catch {
                if ownsTransaction { try? execute("ROLLBACK") }
                throw error
            }
        }
    }

    public func record(id: SessionRecordID) throws -> RetainedSession? {
        try lock.withLock { try decode(blobs("SELECT payload FROM records WHERE id=?", [.text(id.rawValue.uuidString)])).first }
    }

    public func record(terminalID: TerminalSessionID) throws -> RetainedSession? {
        try lock.withLock { try decode(blobs("SELECT payload FROM records WHERE terminal=?", [.text(terminalID.rawValue.uuidString)])).first }
    }

    public func page(limit: Int = 200, offset: Int = 0) throws -> [RetainedSession] {
        try lock.withLock {
            try decode(blobs("SELECT payload FROM records ORDER BY active DESC, updated DESC, id LIMIT ? OFFSET ?",
                             [.integer(Int64(max(1, min(limit, 10_000)))), .integer(Int64(max(0, offset)))]))
        }
    }

    public func count() throws -> Int { try lock.withLock { try scalar("SELECT count(*) FROM records") } }

    private static let endAndForgetKeyPrefix = "endAndForget:"

    func stageEndAndForget(_ review: HostEndAndForgetReview) throws {
        try journalTransaction(minimumLayout: .compatibility) {
            try validateEndAndForgetRecord(review.route)
            try execute("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", [
                .text(Self.endAndForgetKeyPrefix + review.route.recordID.rawValue.uuidString),
                .data(try JSONEncoder().encode(review)),
            ])
        }
    }

    func pendingEndAndForget() throws -> [HostEndAndForgetReview] {
        guard managed else { return [] }
        return try lock.withLock {
            try blobs("SELECT CAST(value AS BLOB) FROM meta WHERE key GLOB ?",
                      [.text(Self.endAndForgetKeyPrefix + "*")]).map {
                try JSONDecoder().decode(HostEndAndForgetReview.self, from: $0)
            }
        }
    }

    /// Consumes the marker atomically with the purge (or abandons it if the
    /// route transaction rolled back). No replay ever performs another End.
    func finishEndAndForget(_ review: HostEndAndForgetReview, committed: Bool) throws {
        try journalTransaction(minimumLayout: .compatibility) {
            let route = review.route
            let key = Binding.text(Self.endAndForgetKeyPrefix + route.recordID.rawValue.uuidString)
            guard let payload = try blobs("SELECT CAST(value AS BLOB) FROM meta WHERE key=?", [key]).first,
                  try JSONDecoder().decode(HostEndAndForgetReview.self, from: payload) == review else {
                throw SessionStoreError.invalidRecord
            }
            if committed {
                try validateEndAndForgetRecord(route)
                try removeRecordRows(id: route.recordID)
            }
            try execute("DELETE FROM meta WHERE key=?", [key])
        }
    }

    private func validateEndAndForgetRecord(_ route: HostRecordRoute) throws {
        guard route.current.host.hostID == hostID,
              let current = try record(id: route.recordID),
              current.terminal.id == route.current.terminalID,
              current.terminal.recordID == route.recordID,
              current.generation == route.current.host.generation,
              current.terminal.surface != .conversation,
              case .exited = current.terminal.process,
              try !isAttemptTransferred(terminalID: current.terminal.id),
              try hasObservedProcessEnd(recordID: current.id, terminalID: current.terminal.id,
                                        host: route.current.host),
              try attemptCleanup(recordID: current.id, terminalID: current.terminal.id,
                                 host: route.current.host) == .confirmed else {
            throw SessionStoreError.invalidRecord
        }
    }

    public func remove(id: SessionRecordID) throws {
        try lock.withLock {
            guard try record(id: id)?.terminal.process.isLive != true else { throw SessionStoreError.invalidRecord }
            try execute("BEGIN IMMEDIATE")
            do {
                try removeRecordRows(id: id)
                try execute("COMMIT")
            } catch { try? execute("ROLLBACK"); throw error }
        }
    }

    private func removeRecordRows(id: SessionRecordID) throws {
        let record = Binding.text(id.rawValue.uuidString)
        try execute("DELETE FROM attempts WHERE record_id=?", [record])
        try execute("DELETE FROM records WHERE id=?", [record])
    }

    public func reconcile(generation: UUID) throws {
        try lock.withLock {
            let active = try decode(blobs("SELECT payload FROM records WHERE active=1 AND generation<>?", [.text(generation.uuidString)]))
            for var record in active {
                // A durable `terminating` row is the owner-qualified record of a
                // destructive end already in flight. Restart must preserve that
                // uncertainty rather than reclassifying it as an ordinary
                // interruption that recovery could use to release its charge.
                if managed, record.terminal.surface != .conversation, record.terminal.process == .terminating {
                    try recordProcessEndIntentLocked(record)
                }
                record.terminal.recoveryHarness = record.terminal.recoveryHarness ?? record.terminal.activity.map { $0.ended ? .shell : $0.harness } ?? record.terminal.harness
                record.terminal.process = .interrupted
                record.terminal.retentionReason = .interrupted
                if var activity = record.terminal.activity {
                    activity.ended = true; activity.status.monitoring = .lost
                    activity.status.agent = .disconnected; activity.status.isStale = true
                    record.terminal.activity = activity
                }
                record.revision += 1
                try save(record)
            }
        }
    }

    private func decode(_ bytes: [Data]) throws -> [RetainedSession] {
        try bytes.map { try JSONDecoder().decode(RetainedSession.self, from: $0) }
    }

    // MARK: - Managed operations, transfers and upgrade context

    private struct UpgradeContext: Encodable {
        struct Resume: Encodable {
            let sessionID: String
            let workingDirectory: String
            let home: String
            let dataHome: String?
            let configHome: String?
            let stateHome: String?
            let databaseOverride: String?
            let profile: String?
            let reportedVersion: String?
            let configurationPath: String?
        }

        let harness: HarnessKind
        let workingDirectory: String
        let configurationPath: String?
        let resume: Resume?
        let customName: String?
        let group: GroupKey?
        let pinned: Bool
        let surface: OpenCodeSurface?
        let tabs: [HarnessSessionID]?
        let selected: HarnessSessionID?
        let conversation: HostConversationRestoration?
    }

    private static func contextFingerprint(_ record: RetainedSession, surfaceSchema: Bool,
                                           conversation: HostConversationRestoration?) throws -> String {
        let terminal = record.terminal
        let resume = terminal.openCodeResume.map { value in
            UpgradeContext.Resume(
                sessionID: value.sessionID.rawValue,
                workingDirectory: value.launch.workingDirectory,
                home: value.launch.home,
                dataHome: value.launch.dataHome,
                configHome: value.launch.configHome,
                stateHome: value.launch.stateHome,
                databaseOverride: value.launch.databaseOverride,
                profile: value.launch.profile?.rawValue,
                reportedVersion: value.launch.reportedVersion,
                configurationPath: value.configuration?.path
            )
        }
        let context = UpgradeContext(
            harness: terminal.recoveryHarness ?? terminal.harness,
            workingDirectory: terminal.workingDirectory,
            configurationPath: terminal.openCodeConfiguration?.path,
            resume: resume,
            customName: terminal.metadata?.customName,
            group: terminal.metadata?.group,
            pinned: terminal.metadata?.pinned ?? false,
            surface: surfaceSchema ? terminal.surface : nil,
            tabs: surfaceSchema ? terminal.openCodeConversationTabs : nil,
            selected: surfaceSchema ? terminal.openCodeConversationSelected : nil, conversation: conversation
        )
        if surfaceSchema { return try executionDigest(context) }
        // The old writer and importer compare this exact digest, not just the columns.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(context) else { throw SessionStoreError.invalidRecord }
        return fnv1a(bytes)
    }

    /// The exact `records` context columns the managed save path writes. The
    /// legacy-import verifier reuses this helper so its expected projection
    /// cannot drift from production.
    private struct ManagedContext {
        let revision: Int64
        let fingerprint: String
    }

    private static func managedContext(
        _ record: RetainedSession,
        previous: (revision: Int64, fingerprint: String)?, surfaceSchema: Bool,
        conversation: HostConversationRestoration? = nil
    ) throws -> ManagedContext {
        let fingerprint = try contextFingerprint(record, surfaceSchema: surfaceSchema, conversation: conversation)
        guard let previous else {
            return ManagedContext(revision: 0, fingerprint: fingerprint)
        }
        guard previous.revision >= 0, previous.revision < Int64.max else {
            throw SessionStoreError.invalidRecord
        }
        return ManagedContext(
            revision: previous.fingerprint == fingerprint
                ? previous.revision : previous.revision + 1,
            fingerprint: fingerprint)
    }

    static func operationIntent(for spec: TerminalLaunchSpec) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(spec) else { throw SessionStoreError.invalidRecord }
        return fnv1a(bytes)
    }

    private static func fnv1a(_ bytes: Data) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bytes { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return String(hash, radix: 16)
    }

    // MARK: - One-time legacy catalogue import

    /// Durable target-side identity of the exact archive imported by one legacy
    /// adoption. A complete marker is final; a pending marker is only resumable
    /// for the same adoption/digest/count.
    struct LegacyImportMarker: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable {
            case pending, complete
        }
        let adoptionID: UUID
        let targetKey: String
        let sourceDigest: String
        let recordCount: Int
        let state: State
    }

    private static let legacyImportMarkerKey = "legacyAdoption"

    func legacyImportMarker() throws -> LegacyImportMarker? {
        try lock.withLock {
            let encoded: String? = try row(
                "SELECT value FROM meta WHERE key = ?",
                [.text(Self.legacyImportMarkerKey)]
            ) { statement in
                guard let value = Self.text(statement, 0) else {
                    throw SessionStoreError.invalidRecord
                }
                return value
            }
            guard let encoded else { return nil }
            guard let data = encoded.data(using: .utf8) else {
                throw SessionStoreError.invalidRecord
            }
            do { return try JSONDecoder().decode(LegacyImportMarker.self, from: data) }
            catch { throw SessionStoreError.invalidRecord }
        }
    }

    /// Import the archived legacy rows exactly once. Records are normalized from
    /// an old process generation into retained history before the production save
    /// path runs; no route, attempt, bridge grant or live PTY is created. A marker
    /// is written before the first record so a crash can resume the exact import,
    /// and a complete marker makes a second call a pure no-op.
    @discardableResult
    func importLegacy(_ records: [RetainedSession],
                      marker: LegacyImportMarker) throws -> Int {
        try lock.withLock {
            let expected = Self.normalizedLegacyImport(records)
            guard marker.state == .pending, marker.recordCount >= 0,
                  marker.recordCount == expected.count,
                  Set(expected.map(\.id.rawValue)).count == expected.count,
                  Set(expected.map(\.terminal.id.rawValue)).count == expected.count else {
                throw SessionStoreError.invalidRecord
            }
            if let existing = try legacyImportMarker() {
                guard existing.adoptionID == marker.adoptionID,
                      existing.targetKey == marker.targetKey,
                      existing.sourceDigest == marker.sourceDigest,
                      existing.recordCount == marker.recordCount else {
                    throw SessionStoreError.invalidRecord
                }
                if existing.state == .complete {
                    try verifyStoredLegacyImport(expected, allowSubset: false)
                    return existing.recordCount
                }
            } else {
                // An unrelated pre-existing record would be overwritten by the
                // archive; never let adoption reconcile another catalogue writer's
                // data. Partial imports always have a pending marker first.
                guard try count() == 0 else { throw SessionStoreError.invalidRecord }
            }
            // A crash can leave a legitimate exact subset of the normalized rows.
            // A changed/replaced/extra row is not a resumable partial import.
            try verifyStoredLegacyImport(expected, allowSubset: true)
            try writeLegacyImportMarker(marker)
            for source in expected where try storedLegacyRecord(id: source.id) == nil {
                try save(source)
            }
            try verifyStoredLegacyImport(expected, allowSubset: false)
            let complete = LegacyImportMarker(
                adoptionID: marker.adoptionID, targetKey: marker.targetKey,
                sourceDigest: marker.sourceDigest, recordCount: marker.recordCount,
                state: .complete)
            try writeLegacyImportMarker(complete)
            return complete.recordCount
        }
    }

    /// Normalize archived legacy attempts exactly as the import persists them.
    /// Recovery and tests compare against this production normalization rather
    /// than duplicating the transformation.
    static func normalizedLegacyImport(_ records: [RetainedSession]) -> [RetainedSession] {
        records.map { source in
            var record = source
            if record.terminal.process.isLive {
                record.terminal.process = .interrupted
                record.terminal.retentionReason = .interrupted
                record.revision += 1
            }
            record.terminal.openCodeNativeTabs = nil
            record.terminal.openCodeAttention = nil
            record.terminal.openCodeResume?.launch.bridgeID = nil
            if var activity = record.terminal.activity {
                activity.ended = true
                activity.status.monitoring = .lost
                activity.status.agent = .disconnected
                activity.status.isStale = true
                record.terminal.activity = activity
            }
            return record
        }
    }

    /// Verify that the catalogue contains exactly the normalized import rows and
    /// their attempts. `allowSubset` covers the documented crash-resume case;
    /// every persisted projection column is compared through the raw row path so
    /// malformed identifiers and NULL/typed-corrupt values fail instead of being
    /// silently filtered. Existing rows must still match in decoded form.
    func verifyStoredLegacyImport(_ records: [RetainedSession],
                                  allowSubset: Bool) throws {
        try lock.withLock {
            guard managed else { throw SessionStoreError.invalidRecord }
            let expected = Self.normalizedLegacyImport(records)
            guard Set(expected.map(\.id.rawValue)).count == expected.count,
                  Set(expected.map(\.terminal.id.rawValue)).count == expected.count else {
                throw SessionStoreError.invalidRecord
            }
            let expectedByID = Dictionary(uniqueKeysWithValues: expected.map { ($0.id, $0) })
            let expectedByTerminal = Dictionary(uniqueKeysWithValues: expected.map {
                ($0.terminal.id, $0)
            })
            // Imports only save ids absent from the catalogue, so their rows are
            // first saves: the production save path writes revision 0 and the
            // fingerprint of the normalized record. A legitimate partial resume
            // keeps those exact values because the fingerprint is unchanged.
            let expectedContexts = try expected.map {
                ($0.id, try Self.managedContext($0, previous: nil, surfaceSchema: schemaVersion == 3))
            }
            let expectedContext = Dictionary(uniqueKeysWithValues: expectedContexts)

            var recordsByID: [SessionRecordID: StoredLegacyRecordRow] = [:]
            var storedTerminals: Set<TerminalSessionID> = []
            for stored in try storedLegacyRecordRows() {
                guard let wanted = expectedByID[stored.id],
                      recordsByID.updateValue(stored, forKey: stored.id) == nil,
                      storedTerminals.insert(stored.terminal).inserted,
                      stored.idText == wanted.id.rawValue.uuidString,
                      stored.terminalText == wanted.terminal.id.rawValue.uuidString,
                      stored.active == (wanted.terminal.process.isLive ? 1 : 0),
                      stored.generation == wanted.generation.uuidString,
                      stored.updated == wanted.terminal.lastActivityAt.timeIntervalSince1970,
                      try Self.decodeLegacyImportRecord(stored.payload) == wanted,
                      let context = expectedContext[wanted.id],
                      stored.contextRevision == context.revision,
                      stored.contextFingerprint == context.fingerprint else {
                    throw SessionStoreError.invalidRecord
                }
            }
            guard allowSubset || recordsByID.count == expected.count else {
                throw SessionStoreError.invalidRecord
            }

            var attemptsByTerminal: [TerminalSessionID: StoredLegacyAttemptRow] = [:]
            for stored in try storedLegacyAttemptRows() {
                guard let wanted = expectedByTerminal[stored.terminal],
                      attemptsByTerminal.updateValue(stored, forKey: stored.terminal) == nil,
                      stored.terminalText == wanted.terminal.id.rawValue.uuidString,
                      stored.recordIDText == wanted.id.rawValue.uuidString,
                      stored.recordID == wanted.id,
                      try Self.decodeLegacyImportRecord(stored.payload) == wanted else {
                    throw SessionStoreError.invalidRecord
                }
            }
            // A save transaction writes the record and attempt together. A partial
            // resume is therefore an exact subset of those pairs, never a half-row.
            guard allowSubset || attemptsByTerminal.count == expected.count,
                  Set(recordsByID.keys) == Set(attemptsByTerminal.values.map(\.recordID)),
                  storedTerminals == Set(attemptsByTerminal.keys) else {
                throw SessionStoreError.invalidRecord
            }
        }
    }

    private struct StoredLegacyRecordRow {
        let idText: String
        let id: SessionRecordID
        let terminalText: String
        let terminal: TerminalSessionID
        let active: Int64
        let generation: String
        let updated: Double
        let payload: Data
        let contextRevision: Int64
        let contextFingerprint: String

        init(statement: OpaquePointer) throws {
            idText = try SessionStore.legacyText(statement, 0)
            guard let identifier = UUID(uuidString: idText) else {
                throw SessionStoreError.invalidRecord
            }
            id = SessionRecordID(identifier)
            terminalText = try SessionStore.legacyText(statement, 1)
            guard let terminalIdentifier = UUID(uuidString: terminalText) else {
                throw SessionStoreError.invalidRecord
            }
            terminal = TerminalSessionID(terminalIdentifier)
            active = try SessionStore.legacyInteger(statement, 2)
            generation = try SessionStore.legacyText(statement, 3)
            updated = try SessionStore.legacyDouble(statement, 4)
            payload = try SessionStore.legacyBlob(statement, 5)
            contextRevision = try SessionStore.legacyInteger(statement, 6)
            contextFingerprint = try SessionStore.legacyText(statement, 7)
        }
    }

    private struct StoredLegacyAttemptRow {
        let terminalText: String
        let terminal: TerminalSessionID
        let recordIDText: String
        let recordID: SessionRecordID
        let payload: Data

        init(statement: OpaquePointer) throws {
            terminalText = try SessionStore.legacyText(statement, 0)
            guard let terminalIdentifier = UUID(uuidString: terminalText) else {
                throw SessionStoreError.invalidRecord
            }
            terminal = TerminalSessionID(terminalIdentifier)
            recordIDText = try SessionStore.legacyText(statement, 1)
            guard let identifier = UUID(uuidString: recordIDText) else {
                throw SessionStoreError.invalidRecord
            }
            recordID = SessionRecordID(identifier)
            payload = try SessionStore.legacyBlob(statement, 2)
        }
    }

    /// Raw-row readers: no `compactMap`, no affinity conversion and no NULL
    /// defaulting. Any value that the production save path could not have
    /// written makes the adoption refuse.
    private func storedLegacyRecordRows() throws -> [StoredLegacyRecordRow] {
        let query = try statement("""
            SELECT id, terminal, active, generation, updated, payload,
                   context_revision, context_fingerprint
            FROM records
            """, [])
        defer { sqlite3_finalize(query) }
        var rows: [StoredLegacyRecordRow] = []
        while true {
            switch sqlite3_step(query) {
            case SQLITE_DONE:
                return rows
            case SQLITE_ROW:
                rows.append(try StoredLegacyRecordRow(statement: query))
            default:
                throw SessionStoreError.unavailable
            }
        }
    }

    private func storedLegacyAttemptRows() throws -> [StoredLegacyAttemptRow] {
        let query = try statement("SELECT terminal, record_id, payload FROM attempts", [])
        defer { sqlite3_finalize(query) }
        var rows: [StoredLegacyAttemptRow] = []
        while true {
            switch sqlite3_step(query) {
            case SQLITE_DONE:
                return rows
            case SQLITE_ROW:
                rows.append(try StoredLegacyAttemptRow(statement: query))
            default:
                throw SessionStoreError.unavailable
            }
        }
    }

    private static func legacyText(_ statement: OpaquePointer, _ index: Int32) throws -> String {
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(statement, index) else {
            throw SessionStoreError.invalidRecord
        }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        guard let value = String(data: data, encoding: .utf8) else {
            throw SessionStoreError.invalidRecord
        }
        return value
    }

    private static func legacyInteger(_ statement: OpaquePointer, _ index: Int32) throws -> Int64 {
        guard sqlite3_column_type(statement, index) == SQLITE_INTEGER else {
            throw SessionStoreError.invalidRecord
        }
        return sqlite3_column_int64(statement, index)
    }

    private static func legacyDouble(_ statement: OpaquePointer, _ index: Int32) throws -> Double {
        guard sqlite3_column_type(statement, index) == SQLITE_FLOAT else {
            throw SessionStoreError.invalidRecord
        }
        return sqlite3_column_double(statement, index)
    }

    private static func legacyBlob(_ statement: OpaquePointer, _ index: Int32) throws -> Data {
        guard sqlite3_column_type(statement, index) == SQLITE_BLOB,
              let bytes = sqlite3_column_blob(statement, index) else {
            throw SessionStoreError.invalidRecord
        }
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0 else { throw SessionStoreError.invalidRecord }
        return Data(bytes: bytes, count: count)
    }

    private static func decodeLegacyImportRecord(_ payload: Data) throws -> RetainedSession {
        do { return try JSONDecoder().decode(RetainedSession.self, from: payload) }
        catch { throw SessionStoreError.invalidRecord }
    }

    private func storedLegacyRecord(id: SessionRecordID) throws -> RetainedSession? {
        try row("""
            SELECT active, generation, updated, payload FROM records WHERE id = ?
            """, [.text(id.rawValue.uuidString)]) { statement in
            guard let generation = Self.text(statement, 1),
                  sqlite3_column_type(statement, 3) != SQLITE_NULL,
                  let payloadBytes = sqlite3_column_blob(statement, 3) else {
                throw SessionStoreError.invalidRecord
            }
            let active = sqlite3_column_int64(statement, 0)
            let updated = sqlite3_column_double(statement, 2)
            let payload = Data(bytes: payloadBytes,
                               count: Int(sqlite3_column_bytes(statement, 3)))
            let record: RetainedSession
            do { record = try JSONDecoder().decode(RetainedSession.self, from: payload) }
            catch { throw SessionStoreError.invalidRecord }
            guard record.id == id,
                  record.terminal.recordID == id,
                  active == (record.terminal.process.isLive ? 1 : 0),
                  generation == record.generation.uuidString,
                  updated == record.terminal.lastActivityAt.timeIntervalSince1970 else {
                throw SessionStoreError.invalidRecord
            }
            return record
        }
    }

    private func writeLegacyImportMarker(_ marker: LegacyImportMarker) throws {
        let data = try JSONEncoder().encode(marker)
        guard let encoded = String(data: data, encoding: .utf8) else {
            throw SessionStoreError.invalidRecord
        }
        try execute("""
            INSERT INTO meta(key, value) VALUES(?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """, [.text(Self.legacyImportMarkerKey), .text(encoded)])
    }

    func beginOperation(id: UUID, recordID: SessionRecordID, terminalID: TerminalSessionID,
                         intent: String) throws -> CatalogueOperation {
        try lock.withLock {
            try execute("BEGIN IMMEDIATE")
            do {
                if let existing = try operation(id: id) {
                    guard existing.recordID == recordID, existing.terminalID == terminalID,
                          existing.intent == intent else { throw SessionStoreError.invalidRecord }
                    try execute("COMMIT")
                    return existing
                }
                guard try self.operation(terminalID: terminalID) == nil else {
                    throw SessionStoreError.invalidRecord
                }
                try execute("""
                    INSERT INTO catalogue_operations(operation_id, record_id, terminal_id, intent, state, session, updated)
                    VALUES(?, ?, ?, ?, 'reserved', NULL, ?)
                    """, [.text(id.uuidString), .text(recordID.rawValue.uuidString),
                          .text(terminalID.rawValue.uuidString), .text(intent),
                          .double(Date().timeIntervalSince1970)])
                try execute("COMMIT")
                return CatalogueOperation(id: id, recordID: recordID, terminalID: terminalID,
                                          intent: intent, state: .reserved, session: nil)
            } catch { try? execute("ROLLBACK"); throw error }
        }
    }

    func operation(id: UUID) throws -> CatalogueOperation? {
        try lock.withLock {
            try row("""
                SELECT operation_id, record_id, terminal_id, intent, state, session
                FROM catalogue_operations WHERE operation_id = ?
                """, [.text(id.uuidString)]) { statement in
                guard let operationID = UUID(uuidString: Self.text(statement, 0) ?? ""),
                      let recordID = UUID(uuidString: Self.text(statement, 1) ?? ""),
                      let terminalID = UUID(uuidString: Self.text(statement, 2) ?? ""),
                      let intent = Self.text(statement, 3),
                      let state = State(rawValue: Self.text(statement, 4) ?? "") else {
                    throw SessionStoreError.invalidRecord
                }
                let session: TerminalSession?
                if sqlite3_column_type(statement, 5) == SQLITE_NULL {
                    session = nil
                } else {
                    guard let bytes = sqlite3_column_blob(statement, 5) else {
                        throw SessionStoreError.invalidRecord
                    }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 5)))
                    do { session = try JSONDecoder().decode(TerminalSession.self, from: data) }
                    catch { throw SessionStoreError.invalidRecord }
                }
                return CatalogueOperation(id: operationID, recordID: SessionRecordID(recordID),
                                          terminalID: TerminalSessionID(terminalID), intent: intent,
                                          state: state, session: session)
            }
        }
    }

    private func operation(terminalID: TerminalSessionID) throws -> CatalogueOperation? {
        let id: UUID? = try row("SELECT operation_id FROM catalogue_operations WHERE terminal_id = ?",
                                [.text(terminalID.rawValue.uuidString)]) { statement in
            guard let value = Self.text(statement, 0), let id = UUID(uuidString: value) else {
                throw SessionStoreError.invalidRecord
            }
            return id
        }
        guard let id else { return nil }
        return try operation(id: id)
    }

    func operationID(terminalID: TerminalSessionID) throws -> UUID? {
        try lock.withLock {
            try row("SELECT operation_id FROM catalogue_operations WHERE terminal_id = ?",
                    [.text(terminalID.rawValue.uuidString)]) { statement in
                guard let value = Self.text(statement, 0), let id = UUID(uuidString: value) else {
                    throw SessionStoreError.invalidRecord
                }
                return id
            }
        }
    }

    func recordOperationOutcome(id: UUID, state: State, session: TerminalSession?) throws {
        try journalTransaction(minimumLayout: .compatibility) {
            try updateOperationOutcome(id: id, state: state, session: session)
        }
    }

    private func updateOperationOutcome(id: UUID, state: State, session: TerminalSession?) throws {
        try lock.withLock {
            guard let current = try operation(id: id) else { throw SessionStoreError.invalidRecord }
            if current.state == state {
                if state == .ended {
                    if let session, session.id != current.terminalID { throw SessionStoreError.invalidRecord }
                    return
                }
                if current.session == session { return }
            }
            switch state {
            case .started:
                guard current.state == .reserved, let session,
                      session.id == current.terminalID else { throw SessionStoreError.invalidRecord }
            case .unknown:
                guard current.state == .reserved || current.state == .unknown, session == nil else {
                    throw SessionStoreError.invalidRecord
                }
            case .ended:
                guard current.state != .ended else { throw SessionStoreError.invalidRecord }
                if let session, session.id != current.terminalID { throw SessionStoreError.invalidRecord }
            case .reserved:
                throw SessionStoreError.invalidRecord
            }
            let bytes = try session.map { try JSONEncoder().encode($0) }
            try execute("""
                UPDATE catalogue_operations SET state = ?, session = ?, updated = ?
                WHERE operation_id = ?
                """, [.text(state.rawValue), bytes.map { Binding.data($0) } ?? .null,
                      .double(Date().timeIntervalSince1970), .text(id.uuidString)])
        }
    }

    func markAttemptTransferred(recordID: SessionRecordID, terminalID: TerminalSessionID,
                                host: HostReference) throws {
        try lock.withLock {
            if let existing = try transferredAttempt(terminalID: terminalID) {
                guard existing == (recordID, host) else { throw SessionStoreError.invalidRecord }
                return
            }
            try execute("""
                INSERT INTO transferred_attempts(terminal, record_id, host_id, generation, transferred_at)
                VALUES(?, ?, ?, ?, ?)
                """, [.text(terminalID.rawValue.uuidString), .text(recordID.rawValue.uuidString),
                      .text(host.hostID.uuidString), .text(host.generation.uuidString),
                      .double(Date().timeIntervalSince1970)])
        }
    }

    private func transferredAttempt(terminalID: TerminalSessionID) throws -> (SessionRecordID, HostReference)? {
        try row("""
            SELECT record_id, host_id, generation FROM transferred_attempts WHERE terminal = ?
            """, [.text(terminalID.rawValue.uuidString)]) { statement in
            guard let recordID = UUID(uuidString: Self.text(statement, 0) ?? ""),
                  let hostID = UUID(uuidString: Self.text(statement, 1) ?? ""),
                  let generation = UUID(uuidString: Self.text(statement, 2) ?? "") else {
                throw SessionStoreError.invalidRecord
            }
            return (SessionRecordID(recordID), HostReference(hostID: hostID, generation: generation))
        }
    }

    func isAttemptTransferred(terminalID: TerminalSessionID) throws -> Bool {
        try lock.withLock { try transferredAttempt(terminalID: terminalID) != nil }
    }

    func upgradeContextRevision(recordID: SessionRecordID) throws -> UInt64 {
        try lock.withLock {
            guard managed, schemaVersion >= 2 else { return 0 }
            let value = try row("SELECT context_revision FROM records WHERE id = ?",
                                [.text(recordID.rawValue.uuidString)]) { statement in
                Self.integer(statement, 0) ?? -1
            }
            guard let value, value >= 0 else { throw SessionStoreError.invalidRecord }
            return UInt64(value)
        }
    }

    // MARK: - Durable source-end attempt state

    enum TransferEndState: String, Sendable {
        case pending, ended, cleanupUnconfirmed, staleReview
    }

    struct TransferEnd: Equatable, Sendable {
        let operationID: UUID
        let recordID: SessionRecordID
        let terminalID: TerminalSessionID
        let host: HostReference
        let state: TransferEndState
        let receipt: HostSourceEndReceipt?
    }

    /// Persist the exact source-end intent before the destructive call. A
    /// retried end may reuse this row only while it is still pending; it never
    /// starts a second termination or treats an unconfirmed cleanup as success.
    func beginTransferEnd(operationID: UUID, recordID: SessionRecordID,
                          terminalID: TerminalSessionID, host: HostReference) throws -> TransferEnd {
        try lock.withLock {
            try execute("BEGIN IMMEDIATE")
            do {
                if let existing = try transferEnd(operationID: operationID) {
                    guard existing.recordID == recordID, existing.terminalID == terminalID,
                          existing.host == host else { throw SessionStoreError.invalidRecord }
                    try execute("COMMIT")
                    return existing
                }
                try execute("""
                    INSERT INTO transfer_ends(operation_id, record_id, terminal_id, host_id,
                                              generation, state, receipt, updated)
                    VALUES(?, ?, ?, ?, ?, 'pending', NULL, ?)
                    """, [
                        .text(operationID.uuidString), .text(recordID.rawValue.uuidString),
                        .text(terminalID.rawValue.uuidString), .text(host.hostID.uuidString),
                        .text(host.generation.uuidString), .double(Date().timeIntervalSince1970),
                    ])
                try execute("COMMIT")
                return TransferEnd(operationID: operationID, recordID: recordID,
                                   terminalID: terminalID, host: host,
                                   state: .pending, receipt: nil)
            } catch { try? execute("ROLLBACK"); throw error }
        }
    }

    func transferEnd(operationID: UUID) throws -> TransferEnd? {
        try lock.withLock {
            try row("""
                SELECT operation_id, record_id, terminal_id, host_id, generation, state, receipt
                FROM transfer_ends WHERE operation_id = ?
                """, [.text(operationID.uuidString)]) { statement in
                guard let operation = UUID(uuidString: Self.text(statement, 0) ?? ""),
                      let record = UUID(uuidString: Self.text(statement, 1) ?? ""),
                      let terminal = UUID(uuidString: Self.text(statement, 2) ?? ""),
                      let hostID = UUID(uuidString: Self.text(statement, 3) ?? ""),
                      let generation = UUID(uuidString: Self.text(statement, 4) ?? ""),
                      let state = TransferEndState(rawValue: Self.text(statement, 5) ?? "") else {
                    throw SessionStoreError.invalidRecord
                }
                let receiptData: Data?
                if sqlite3_column_type(statement, 6) == SQLITE_NULL {
                    receiptData = nil
                } else {
                    guard let bytes = sqlite3_column_blob(statement, 6) else {
                        throw SessionStoreError.invalidRecord
                    }
                    receiptData = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 6)))
                }
                let receipt: HostSourceEndReceipt?
                if let receiptData {
                    do { receipt = try JSONDecoder().decode(HostSourceEndReceipt.self, from: receiptData) }
                    catch { throw SessionStoreError.invalidRecord }
                } else {
                    receipt = nil
                }
                return TransferEnd(operationID: operation, recordID: SessionRecordID(record),
                                   terminalID: TerminalSessionID(terminal),
                                   host: HostReference(hostID: hostID, generation: generation),
                                   state: state, receipt: receipt)
            }
        }
    }

    /// `ended` requires the acknowledged receipt and is final. An unconfirmed
    /// cleanup has no receipt and remains actionable but retryable only through
    /// an explicit review, never by assuming an absent/live-less lease is proof.
    func recordTransferEndOutcome(operationID: UUID, state: TransferEndState,
                                  receipt: HostSourceEndReceipt?) throws {
        try lock.withLock {
            guard let existing = try transferEnd(operationID: operationID) else {
                throw SessionStoreError.invalidRecord
            }
            if existing.state == .ended {
                guard state == .ended, existing.receipt == receipt else {
                    throw SessionStoreError.invalidRecord
                }
                return
            }
            guard state != .pending else { throw SessionStoreError.invalidRecord }
            if state == .ended {
                guard let receipt, receipt.operationID == operationID else {
                    throw SessionStoreError.invalidRecord
                }
            } else if receipt != nil {
                throw SessionStoreError.invalidRecord
            }
            let bytes = try receipt.map { try JSONEncoder().encode($0) }
            try execute("""
                UPDATE transfer_ends SET state = ?, receipt = ?, updated = ?
                WHERE operation_id = ?
                """, [.text(state.rawValue), bytes.map { Binding.data($0) } ?? .null,
                      .double(Date().timeIntervalSince1970), .text(operationID.uuidString)])
        }
    }

    /// Pending or unconfirmed source ends are cleanup work for retirement even
    /// after their TUI leases have disappeared. Only an ended receipt is clean.
    func hasUnresolvedTransferEnds(hostID: UUID) throws -> Bool {
        try lock.withLock {
            try scalar("""
                SELECT count(*) FROM transfer_ends
                WHERE host_id = ? AND state <> 'ended'
                """, [.text(hostID.uuidString)]) > 0
        }
    }

    // MARK: - Owner-qualified process-end provenance

    enum ProcessEndState: String, Sendable {
        case intent, observed
    }

    struct ProcessEndRecord: Equatable, Sendable {
        let recordID: SessionRecordID
        let terminalID: TerminalSessionID
        let host: HostReference
        let state: ProcessEndState
    }

    /// Read one exact attempt's provenance. A row for another record, Host or
    /// generation is a corrupt/mismatched catalogue and fails closed rather
    /// than becoming an absent row.
    func processEndRecord(recordID: SessionRecordID, terminalID: TerminalSessionID,
                          host: HostReference) throws -> ProcessEndRecord? {
        try lock.withLock {
            guard managed else { return nil }
            guard let stored = try processEndRow(terminalID: terminalID) else {
                return nil
            }
            guard stored.recordID == recordID, stored.host == host else {
                throw SessionStoreError.invalidRecord
            }
            return stored
        }
    }

    /// Persist the actual owner-observed end for an attempt whose catalogue
    /// publication may still lag the local process state. Only the owning Host
    /// calls this after its positive process callback.
    func recordObservedProcessEnd(recordID: SessionRecordID,
                                  terminalID: TerminalSessionID,
                                  host: HostReference) throws {
        try lock.withLock {
            guard managed else { throw SessionStoreError.invalidRecord }
            guard let record = try record(id: recordID),
                  record.terminal.id == terminalID,
                  record.generation == host.generation else {
                throw SessionStoreError.invalidRecord
            }
            try execute("BEGIN IMMEDIATE")
            do {
                try writeObservedProcessEndLocked(record)
                try execute("COMMIT")
            } catch { try? execute("ROLLBACK"); throw error }
        }
    }

    /// A `terminating` row is durable destructive-intent evidence. Reconcile
    /// inserts the uncertainty marker before changing the displayed projection;
    /// it never invents an observed end.
    private func recordProcessEndIntentLocked(_ record: RetainedSession) throws {
        guard managed, record.terminal.surface != .conversation, record.terminal.process == .terminating else {
            throw SessionStoreError.invalidRecord
        }
        if let existing = try processEndRow(terminalID: record.terminal.id) {
            guard existing.recordID == record.id,
                  existing.host == HostReference(hostID: hostID,
                                                 generation: record.generation) else {
                throw SessionStoreError.invalidRecord
            }
            return
        }
        try execute("""
            INSERT INTO process_end_records(
                terminal_id, record_id, host_id, generation, state, updated)
            VALUES(?, ?, ?, ?, 'intent', ?)
            """, [
                .text(record.terminal.id.rawValue.uuidString),
                .text(record.id.rawValue.uuidString),
                .text(hostID.uuidString),
                .text(record.generation.uuidString),
                .double(Date().timeIntervalSince1970),
            ])
    }

    /// Called inside the catalogue save transaction so a `.exited` row and its
    /// provenance commit together. Imported history and forged `.exited`
    /// payloads never take this path.
    private func writeObservedProcessEndLocked(_ record: RetainedSession) throws {
        guard managed, record.terminal.surface != .conversation else { throw SessionStoreError.invalidRecord }
        let terminal = record.terminal.id
        let host = HostReference(hostID: hostID, generation: record.generation)
        if let existing = try processEndRow(terminalID: terminal) {
            guard existing.recordID == record.id, existing.host == host else {
                throw SessionStoreError.invalidRecord
            }
            if existing.state == .observed { return }
        }
        try execute("""
            INSERT INTO process_end_records(
                terminal_id, record_id, host_id, generation, state, updated)
            VALUES(?, ?, ?, ?, 'observed', ?)
            ON CONFLICT(terminal_id) DO UPDATE SET
                record_id = excluded.record_id,
                host_id = excluded.host_id,
                generation = excluded.generation,
                state = 'observed',
                updated = excluded.updated
            """, [
                .text(terminal.rawValue.uuidString),
                .text(record.id.rawValue.uuidString),
                .text(host.hostID.uuidString),
                .text(host.generation.uuidString),
                .double(Date().timeIntervalSince1970),
            ])
    }

    private func processEndRow(terminalID: TerminalSessionID) throws
        -> ProcessEndRecord? {
        try row("""
            SELECT record_id, host_id, generation, state
            FROM process_end_records WHERE terminal_id = ?
            """, [.text(terminalID.rawValue.uuidString)]) { statement in
            guard let stateText = Self.text(statement, 3),
                  let state = ProcessEndState(rawValue: stateText),
                  let recordText = Self.text(statement, 0),
                  let recordID = UUID(uuidString: recordText),
                  let hostText = Self.text(statement, 1),
                  let hostID = UUID(uuidString: hostText),
                  let generationText = Self.text(statement, 2),
                  let generation = UUID(uuidString: generationText) else {
                throw SessionStoreError.invalidRecord
            }
            return ProcessEndRecord(
                recordID: SessionRecordID(recordID),
                terminalID: terminalID,
                host: HostReference(hostID: hostID, generation: generation),
                state: state)
        }
    }

    /// Read-only recovery proof requires the exact original attempt's observed
    /// row. `.exited` bytes alone, cleanup receipts and generic operation ends
    /// are not observation.
    func hasObservedProcessEnd(recordID: SessionRecordID,
                               terminalID: TerminalSessionID,
                               host: HostReference) throws -> Bool {
        try processEndRecord(recordID: recordID, terminalID: terminalID,
                             host: host)?.state == .observed
    }

    // MARK: - Durable attempt-qualified cleanup acknowledgement

    enum AttemptCleanupState: String, Sendable {
        case confirmed, unconfirmed
    }

    /// A generic catalogue `.ended` row proves only that the process is gone. It
    /// never proves that the owned execution cleanup succeeded; only this
    /// attempt-qualified acknowledgement can authorize a source-end receipt.
    func recordAttemptCleanup(recordID: SessionRecordID, terminalID: TerminalSessionID,
                              host: HostReference, state: AttemptCleanupState) throws {
        try lock.withLock {
            try execute("BEGIN IMMEDIATE")
            do {
                if let existing = try attemptCleanupRow(terminalID: terminalID) {
                    guard existing.recordID == recordID, existing.host == host else {
                        throw SessionStoreError.invalidRecord
                    }
                    if existing.state == .confirmed {
                        // A durable confirmed cleanup is final. A later unconfirmed
                        // write must not downgrade it.
                        try execute("COMMIT")
                        return
                    }
                }
                try execute("""
                    INSERT INTO transfer_attempt_cleanups(record_id, terminal_id, host_id,
                                                         generation, state, updated)
                    VALUES(?, ?, ?, ?, ?, ?)
                    ON CONFLICT(terminal_id) DO UPDATE SET
                        state = excluded.state, updated = excluded.updated
                    """, [
                        .text(recordID.rawValue.uuidString),
                        .text(terminalID.rawValue.uuidString),
                        .text(host.hostID.uuidString),
                        .text(host.generation.uuidString),
                        .text(state.rawValue),
                        .double(Date().timeIntervalSince1970),
                    ])
                try execute("COMMIT")
            } catch { try? execute("ROLLBACK"); throw error }
        }
    }

    func attemptCleanup(recordID: SessionRecordID, terminalID: TerminalSessionID,
                        host: HostReference) throws -> AttemptCleanupState? {
        try lock.withLock {
            guard let row = try attemptCleanupRow(terminalID: terminalID) else { return nil }
            guard row.recordID == recordID, row.host == host else {
                throw SessionStoreError.invalidRecord
            }
            return row.state
        }
    }

    /// Retirement keeps an unconfirmed owned cleanup visible after its lease,
    /// cache entry or process-list row has disappeared.
    func hasUnresolvedAttemptCleanups(hostID: UUID) throws -> Bool {
        try lock.withLock {
            try scalar("""
                SELECT count(*) FROM transfer_attempt_cleanups
                WHERE host_id = ? AND state = 'unconfirmed'
                """, [.text(hostID.uuidString)]) > 0
        }
    }

    private struct AttemptCleanupRow {
        let recordID: SessionRecordID
        let host: HostReference
        let state: AttemptCleanupState
    }

    private func attemptCleanupRow(terminalID: TerminalSessionID) throws -> AttemptCleanupRow? {
        try row("""
            SELECT record_id, host_id, generation, state
            FROM transfer_attempt_cleanups WHERE terminal_id = ?
            """, [.text(terminalID.rawValue.uuidString)]) { statement in
            guard let record = UUID(uuidString: Self.text(statement, 0) ?? ""),
                  let hostID = UUID(uuidString: Self.text(statement, 1) ?? ""),
                  let generation = UUID(uuidString: Self.text(statement, 2) ?? ""),
                  let state = AttemptCleanupState(rawValue: Self.text(statement, 3) ?? "") else {
                throw SessionStoreError.invalidRecord
            }
            return AttemptCleanupRow(
                recordID: SessionRecordID(record),
                host: HostReference(hostID: hostID, generation: generation),
                state: state)
        }
    }
}
