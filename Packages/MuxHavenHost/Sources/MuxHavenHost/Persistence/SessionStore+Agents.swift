import Foundation
import CSQLite
import MuxHavenCore
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Host-owned durable records for local agent orchestration.
///
/// These rows are additive to the surface-3 catalogue. They carry only stable
/// record IDs, bounded display text and typed status evidence; credentials are
/// stored as digests and never as launch values.
enum AgentMemberRole: String, Sendable {
    case main, child
}

enum AgentOperationKind: String, Sendable {
    case createMain, spawn, send, answer, permit, stop
}

enum AgentOperationState: String, Sendable {
    case reserved, unknown, started, settled
}

struct AgentFamilyRow: Equatable, Sendable {
    let mainID: SessionRecordID
    let credentialHash: String
    let credentialRevision: Int64
    let hostGeneration: UUID
    let createdAt: Date
    let updatedAt: Date
}

struct AgentMemberRow: Equatable, Sendable {
    let recordID: SessionRecordID
    let mainID: SessionRecordID
    let parentID: SessionRecordID?
    let role: AgentMemberRole
    let oneShot: Bool
    let title: String
    let createdAt: Date
    let updatedAt: Date
}

struct AgentOperationRow: Equatable, Sendable {
    let operationID: UUID
    let mainID: SessionRecordID?
    let kind: AgentOperationKind
    let childID: SessionRecordID?
    let intent: String
    let state: AgentOperationState
    let credentialHash: String?
    let credentialRevision: Int64?
    let createdAt: Date
    let updatedAt: Date
}

struct StoredAgentEvent: Equatable, Sendable {
    var event: AgentOrchestrationEvent
    let mainID: SessionRecordID
    let dedupeKey: String
    let claimID: UUID?
    let claimExpiresAt: Date?
    let acknowledgedAt: Date?
}

struct AgentNoticeRow: Equatable, Sendable {
    let id: UUID
    let mainID: SessionRecordID
    let childID: SessionRecordID?
    let kind: AgentNotice.Kind
    let message: String
    let requestID: String?
    let eventID: UUID?
    let revisionKey: String?
    let dueAt: Date?
    let createdAt: Date
    let resolvedAt: Date?
    let resolution: String?
}

struct AgentPermissionBinding: Codable, Equatable, Sendable {
    let terminalID: TerminalSessionID
    let generation: UUID
    let bridgeID: UUID
    let root: HarnessSessionID
    let session: HarnessSessionID
}

enum AgentControlAdmission: Equatable, Sendable {
    /// Reserved now; the caller owns the single dispatch attempt.
    case execute
    /// The exact action is already durably settled and must not run again.
    case settled
    /// An earlier attempt crossed the dispatch boundary without a result.
    /// The caller must not retry it blindly.
    case outcomeUnknown
}

extension SessionStore {
    // MARK: - Credentials and family rows

    func agentFamily(forCredentialHash hash: String, generation: UUID) throws -> AgentFamilyRow? {
        try lock.withLock {
            guard supportsAgentOrchestration else { return nil }
            return try row("""
                SELECT main_id, credential_hash, credential_revision, host_generation, created_at, updated_at
                FROM agent_families WHERE credential_hash = ? AND host_generation = ?
                """, [.text(hash), .text(generation.uuidString)]) { try Self.agentFamilyRow($0) }
        }
    }

    func agentFamily(mainID: SessionRecordID) throws -> AgentFamilyRow? {
        try lock.withLock {
            guard supportsAgentOrchestration else { return nil }
            return try row("""
                SELECT main_id, credential_hash, credential_revision, host_generation, created_at, updated_at
                FROM agent_families WHERE main_id = ?
                """, [.text(mainID.rawValue.uuidString)]) { try Self.agentFamilyRow($0) }
        }
    }

    func agentFamilies() throws -> [AgentFamilyRow] {
        try lock.withLock {
            guard supportsAgentOrchestration else { return [] }
            return try rows("""
                SELECT main_id, credential_hash, credential_revision, host_generation, created_at, updated_at
                FROM agent_families ORDER BY created_at, main_id
                """, []) { try Self.agentFamilyRow($0) }
        }
    }

    func rotateAgentCredential(mainID: SessionRecordID, hash: String,
                               generation: UUID, at now: Date) throws {
        try agentTransaction {
            guard try scalar("SELECT count(*) FROM agent_families WHERE main_id = ?",
                             [.text(mainID.rawValue.uuidString)]) == 1 else {
                throw SessionStoreError.invalidRecord
            }
            try execute("""
                UPDATE agent_families
                SET credential_hash = ?, credential_revision = credential_revision + 1,
                    host_generation = ?, updated_at = ?
                WHERE main_id = ?
                """, [.text(hash), .text(generation.uuidString), .double(now.timeIntervalSince1970),
                       .text(mainID.rawValue.uuidString)])
        }
    }

    // MARK: - Members

    func agentMember(recordID: SessionRecordID) throws -> AgentMemberRow? {
        try lock.withLock {
            guard supportsAgentOrchestration else { return nil }
            return try agentMemberLocked(recordID)
        }
    }

    private func agentMemberLocked(_ recordID: SessionRecordID) throws -> AgentMemberRow? {
        try row("""
            SELECT record_id, main_id, parent_id, role, one_shot, title, created_at, updated_at
            FROM agent_members WHERE record_id = ?
            """, [.text(recordID.rawValue.uuidString)]) { try Self.agentMemberRow($0) }
    }

    func agentMember(terminalID: TerminalSessionID) throws -> AgentMemberRow? {
        guard let record = try record(terminalID: terminalID) else { return nil }
        return try agentMember(recordID: record.id)
    }

    func agentChildMain(_ childID: SessionRecordID) throws -> SessionRecordID? {
        try lock.withLock {
            guard supportsAgentOrchestration else { return nil }
            let main = try row("""
                SELECT main_id FROM agent_members WHERE record_id = ? AND role = 'child'
                """, [.text(childID.rawValue.uuidString)]) { statement in
                try Self.agentRecordID(statement, 0)
            }
            return main
        }
    }

    func agentChildren(mainID: SessionRecordID) throws -> [AgentMemberRow] {
        try lock.withLock {
            guard supportsAgentOrchestration else { return [] }
            return try rows("""
                SELECT record_id, main_id, parent_id, role, one_shot, title, created_at, updated_at
                FROM agent_members WHERE main_id = ? AND role = 'child'
                ORDER BY created_at, record_id
                """, [.text(mainID.rawValue.uuidString)]) { try Self.agentMemberRow($0) }
        }
    }

    // MARK: - Operations

    func agentOperation(_ operationID: UUID) throws -> AgentOperationRow? {
        try lock.withLock {
            guard supportsAgentOrchestration else { return nil }
            return try agentOperationLocked(operationID)
        }
    }

    @discardableResult
    func beginAgentMain(operationID: UUID, intent: String, credentialHash: String,
                        credentialRevision: Int64, generation: UUID,
                        at now: Date) throws -> AgentOperationRow {
        try agentTransaction {
            if let existing = try agentOperationLocked(operationID) {
                guard existing.kind == .createMain, existing.intent == intent else {
                    throw SessionStoreError.invalidRecord
                }
                // A reserved intent never dispatched may adopt a fresh token.
                // A started/settled intent must keep the credential its process
                // already received.
                if existing.state == .reserved {
                    try execute("""
                        UPDATE agent_operations SET credential_hash = ?, credential_revision = ?,
                            updated_at = ? WHERE operation_id = ? AND state = 'reserved'
                        """, [.text(credentialHash), .integer(credentialRevision),
                               .double(now.timeIntervalSince1970), .text(operationID.uuidString)])
                }
                return try agentOperationLocked(operationID) ?? existing
            }
            try execute("""
                INSERT INTO agent_operations(operation_id, main_id, kind, child_id, intent, state,
                    credential_hash, credential_revision, created_at, updated_at)
                VALUES(?, NULL, 'createMain', NULL, ?, 'reserved', ?, ?, ?, ?)
                """, [.text(operationID.uuidString), .text(intent), .text(credentialHash),
                       .integer(credentialRevision), .double(now.timeIntervalSince1970),
                       .double(now.timeIntervalSince1970)])
            guard let value = try agentOperationLocked(operationID) else {
                throw SessionStoreError.unavailable
            }
            return value
        }
    }

    @discardableResult
    func settleAgentMain(operationID: UUID, mainID: SessionRecordID, session: RetainedSession,
                         generation: UUID, at now: Date) throws -> AgentFamilyRow {
        guard session.terminal.recordID == mainID else {
            throw SessionStoreError.invalidRecord
        }
        return try agentTransaction {
            guard let operation = try agentOperationLocked(operationID),
                  operation.kind == .createMain, operation.mainID == nil || operation.mainID == mainID,
                  operation.state == .reserved || operation.state == .unknown ||
                    operation.state == .started || operation.state == .settled,
                  let hash = operation.credentialHash,
                  let revision = operation.credentialRevision else {
                throw SessionStoreError.invalidRecord
            }
            if let existing = try agentFamilyLocked(mainID) {
                guard existing.credentialHash == hash || operation.state == .settled else {
                    throw SessionStoreError.invalidRecord
                }
                try execute("""
                    UPDATE agent_operations SET main_id = ?, state = 'settled', updated_at = ?
                    WHERE operation_id = ?
                    """, [.text(mainID.rawValue.uuidString), .double(now.timeIntervalSince1970),
                           .text(operationID.uuidString)])
                return existing
            }
            try execute("""
                INSERT INTO agent_families(main_id, credential_hash, credential_revision,
                    host_generation, created_at, updated_at)
                VALUES(?, ?, ?, ?, ?, ?)
                """, [.text(mainID.rawValue.uuidString), .text(hash), .integer(revision),
                       .text(generation.uuidString), .double(now.timeIntervalSince1970),
                       .double(now.timeIntervalSince1970)])
            try execute("""
                INSERT INTO agent_members(record_id, main_id, parent_id, role, one_shot, title,
                    created_at, updated_at)
                VALUES(?, ?, NULL, 'main', 0, ?, ?, ?)
                """, [.text(mainID.rawValue.uuidString), .text(mainID.rawValue.uuidString),
                       .text(Self.agentTitle(session.terminal.title, fallback: "Agent main")),
                       .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970)])
            try execute("""
                UPDATE agent_operations SET main_id = ?, state = 'settled', updated_at = ?
                WHERE operation_id = ?
                """, [.text(mainID.rawValue.uuidString), .double(now.timeIntervalSince1970),
                       .text(operationID.uuidString)])
            guard let family = try agentFamilyLocked(mainID) else {
                throw SessionStoreError.unavailable
            }
            return family
        }
    }

    func failAgentOperation(_ operationID: UUID, state: AgentOperationState = .unknown,
                            at now: Date) throws {
        guard state == .unknown || state == .settled else {
            throw SessionStoreError.invalidRecord
        }
        try agentTransaction {
            guard let operation = try agentOperationLocked(operationID) else {
                throw SessionStoreError.invalidRecord
            }
            if operation.state == .settled { return }
            try execute("UPDATE agent_operations SET state = ?, updated_at = ? WHERE operation_id = ?",
                        [.text(state.rawValue), .double(now.timeIntervalSince1970),
                         .text(operationID.uuidString)])
        }
    }

    /// Atomically reserves this exact command once. A retry after a dispatched
    /// attempt never becomes permission to run it again.
    func admitAgentControl(operationID: UUID, mainID: SessionRecordID,
                           kind: AgentOperationKind, childID: SessionRecordID,
                           intent: String, at now: Date) throws -> AgentControlAdmission {
        guard kind != .createMain, kind != .spawn else {
            throw SessionStoreError.invalidRecord
        }
        return try agentTransaction {
            if let existing = try agentOperationLocked(operationID) {
                guard existing.kind == kind, existing.mainID == mainID,
                      existing.childID == childID, existing.intent == intent else {
                    throw SessionStoreError.invalidRecord
                }
                switch existing.state {
                case .settled: return .settled
                case .started, .unknown: return .outcomeUnknown
                case .reserved:
                    try execute("""
                        UPDATE agent_operations SET state = 'unknown', updated_at = ?
                        WHERE operation_id = ? AND state = 'reserved'
                        """, [.double(now.timeIntervalSince1970), .text(operationID.uuidString)])
                    return .execute
                }
            }
            try execute("""
                INSERT INTO agent_operations(operation_id, main_id, kind, child_id, intent, state,
                    credential_hash, credential_revision, created_at, updated_at)
                VALUES(?, ?, ?, ?, ?, 'unknown', NULL, NULL, ?, ?)
                """, [.text(operationID.uuidString), .text(mainID.rawValue.uuidString),
                       .text(kind.rawValue), .text(childID.rawValue.uuidString), .text(intent),
                       .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970)])
            return .execute
        }
    }

    /// Settles one successful targeted control and treats this member's
    /// unresolved events observed before the operation. Only this child's rows
    /// and only failure notices are resolved; other members are untouched.
    func settleAgentControl(operationID: UUID, mainID: SessionRecordID,
                            childID: SessionRecordID, before now: Date) throws {
        try agentTransaction {
            guard let operation = try agentOperationLocked(operationID),
                  operation.mainID == mainID, operation.childID == childID,
                  operation.state == .unknown || operation.state == .settled else {
                throw SessionStoreError.invalidRecord
            }
            try execute("UPDATE agent_operations SET state = 'settled', updated_at = ? WHERE operation_id = ?",
                        [.double(now.timeIntervalSince1970), .text(operationID.uuidString)])
            try resolveAgentMemberEventsLocked(mainID: mainID, childID: childID, before: now,
                                               resolution: "control", at: now)
            try resolveAgentFailureNoticesLocked(childID: childID, before: now,
                                                 resolution: "control", at: now)
        }
    }

    @discardableResult
    func beginAgentSpawn(operationID: UUID, mainID: SessionRecordID, intent: String,
                         at now: Date) throws -> AgentControlAdmission {
        try agentTransaction {
            if let existing = try agentOperationLocked(operationID) {
                guard existing.kind == .spawn, existing.mainID == mainID,
                      existing.intent == intent else {
                    throw SessionStoreError.invalidRecord
                }
                switch existing.state {
                case .settled: return .settled
                case .started, .unknown: return .outcomeUnknown
                case .reserved:
                    try execute("""
                        UPDATE agent_operations SET state = 'unknown', updated_at = ?
                        WHERE operation_id = ? AND state = 'reserved'
                        """, [.double(now.timeIntervalSince1970), .text(operationID.uuidString)])
                    return .execute
                }
            }
            try execute("""
                INSERT INTO agent_operations(operation_id, main_id, kind, child_id, intent, state,
                    credential_hash, credential_revision, created_at, updated_at)
                VALUES(?, ?, 'spawn', NULL, ?, 'unknown', NULL, NULL, ?, ?)
                """, [.text(operationID.uuidString), .text(mainID.rawValue.uuidString), .text(intent),
                       .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970)])
            return .execute
        }
    }

    /// Writes one exact child member row inside the caller's transaction, or
    /// verifies the existing row is exactly that child of that family. Record
    /// publication and spawn settlement share this one row shape.
    func recordAgentChildMemberLocked(mainID: SessionRecordID, childID: SessionRecordID,
                                      title: String, at now: Date) throws {
        guard try agentMemberLocked(mainID)?.role == .main else {
            throw SessionStoreError.invalidRecord
        }
        if let existing = try agentMemberLocked(childID) {
            guard existing.mainID == mainID, existing.role == .child, existing.oneShot,
                  existing.parentID == mainID else { throw SessionStoreError.invalidRecord }
            return
        }
        try execute("""
            INSERT INTO agent_members(record_id, main_id, parent_id, role, one_shot, title,
                created_at, updated_at)
            VALUES(?, ?, ?, 'child', 1, ?, ?, ?)
            """, [.text(childID.rawValue.uuidString), .text(mainID.rawValue.uuidString),
                   .text(mainID.rawValue.uuidString),
                   .text(Self.agentTitle(title, fallback: "Agent child")),
                   .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970)])
    }

    /// Publication already holds the catalogue journal; the nested agent
    /// transaction joins it so the record and role commit together.
    func recordAgentChildMember(mainID: SessionRecordID, childID: SessionRecordID,
                                title: String, at now: Date) throws {
        try agentTransaction {
            try recordAgentChildMemberLocked(mainID: mainID, childID: childID,
                                             title: title, at: now)
        }
    }

    @discardableResult
    func settleAgentSpawn(operationID: UUID, mainID: SessionRecordID,
                          session: RetainedSession, at now: Date) throws -> SessionRecordID {
        guard let childID = session.terminal.recordID else {
            throw SessionStoreError.invalidRecord
        }
        return try agentTransaction {
            guard let operation = try agentOperationLocked(operationID),
                  operation.kind == .spawn, operation.mainID == mainID,
                  operation.state == .unknown || operation.state == .settled else {
                throw SessionStoreError.invalidRecord
            }
            try recordAgentChildMemberLocked(
                mainID: mainID, childID: childID,
                title: Self.agentTitle(session.terminal.title, fallback: "Agent child"), at: now)
            guard try agentChildMainLocked(childID) == mainID else {
                throw SessionStoreError.invalidRecord
            }
            try execute("""
                UPDATE agent_operations SET child_id = ?, state = 'settled', updated_at = ?
                WHERE operation_id = ?
                """, [.text(childID.rawValue.uuidString), .double(now.timeIntervalSince1970),
                       .text(operationID.uuidString)])
            return childID
        }
    }

    // MARK: - Control ownership

    func agentTakeover(childID: SessionRecordID) throws -> Bool {
        try lock.withLock {
            guard supportsAgentOrchestration else { return false }
            return try row("SELECT takeover FROM agent_control WHERE child_id = ?",
                           [.text(childID.rawValue.uuidString)]) {
                (Self.integer($0, 0) ?? 0) != 0
            } ?? false
        }
    }

    func setAgentTakeover(childID: SessionRecordID, mainID: SessionRecordID,
                          takeover: Bool, at now: Date) throws {
        try agentTransaction {
            guard try agentChildMainLocked(childID) == mainID else {
                throw SessionStoreError.invalidRecord
            }
            try execute("""
                INSERT INTO agent_control(child_id, main_id, takeover, updated_at)
                VALUES(?, ?, ?, ?)
                ON CONFLICT(child_id) DO UPDATE SET
                    main_id = excluded.main_id, takeover = excluded.takeover,
                    updated_at = excluded.updated_at
                """, [.text(childID.rawValue.uuidString), .text(mainID.rawValue.uuidString),
                       .integer(takeover ? 1 : 0), .double(now.timeIntervalSince1970)])
        }
    }

    // MARK: - Events and claims

    func claimAgentEvent(mainID: SessionRecordID, operationID: UUID,
                         lease: TimeInterval, at now: Date) throws -> StoredAgentEvent? {
        try agentTransaction {
            // The exact retry for a live claim always returns that same event.
            if let claimed = try row("""
                SELECT event_id, child_id, kind, observed_at, detail, request_id, result, dedupe_key,
                       claim_id, claim_expires_at, acknowledged_at, main_id
                FROM agent_events
                WHERE main_id = ? AND claim_id = ? AND acknowledged_at IS NULL
                  AND claim_expires_at > ?
                ORDER BY observed_at, event_id LIMIT 1
                """, [.text(mainID.rawValue.uuidString), .text(operationID.uuidString),
                       .double(now.timeIntervalSince1970)],
                { try Self.storedAgentEvent($0) }) {
                return claimed
            }
            guard let candidate = try row("""
                SELECT event_id, child_id, kind, observed_at, detail, request_id, result, dedupe_key,
                       claim_id, claim_expires_at, acknowledged_at, main_id
                FROM agent_events
                WHERE main_id = ? AND acknowledged_at IS NULL
                  AND (claim_id IS NULL OR claim_expires_at IS NULL OR claim_expires_at <= ?)
                ORDER BY observed_at, event_id LIMIT 1
                """, [.text(mainID.rawValue.uuidString), .double(now.timeIntervalSince1970)],
                { try Self.storedAgentEvent($0) }) else {
                return nil
            }
            try execute("""
                UPDATE agent_events SET claim_id = ?, claim_expires_at = ?
                WHERE event_id = ? AND acknowledged_at IS NULL
                  AND (claim_id IS NULL OR claim_expires_at IS NULL OR claim_expires_at <= ?)
                """, [.text(operationID.uuidString),
                       .double(now.addingTimeInterval(lease).timeIntervalSince1970),
                       .text(candidate.event.id.uuidString), .double(now.timeIntervalSince1970)])
            guard let database, sqlite3_changes(database) == 1 else {
                throw SessionStoreError.unavailable
            }
            var event = candidate.event
            event.claimID = operationID
            return StoredAgentEvent(
                event: event, mainID: candidate.mainID,
                dedupeKey: candidate.dedupeKey, claimID: operationID,
                claimExpiresAt: now.addingTimeInterval(lease),
                acknowledgedAt: nil)
        }
    }

    /// Exact idempotent ACK. A repeated ACK for the same live claim succeeds;
    /// an expired, foreign or unknown claim changes nothing.
    func acknowledgeAgentEvent(mainID: SessionRecordID, eventID: UUID,
                               claimID: UUID, at now: Date) throws -> Bool {
        try agentTransaction {
            let value = try row("""
                SELECT claim_id, claim_expires_at, acknowledged_at
                FROM agent_events WHERE event_id = ? AND main_id = ?
                """, [.text(eventID.uuidString), .text(mainID.rawValue.uuidString)]) { statement -> (UUID?, Date?, Date?) in
                let rawClaim = Self.text(statement, 0)
                let claim = rawClaim.flatMap(UUID.init(uuidString:))
                let expires = Self.integer(statement, 1).map { Date(timeIntervalSince1970: Double($0)) }
                let rawAck = Self.integer(statement, 2)
                return (claim, expires, rawAck.map { Date(timeIntervalSince1970: Double($0)) })
            }
            guard let value else { return false }
            if value.2 != nil {
                return value.0 == claimID
            }
            guard value.0 == claimID, let expires = value.1, expires > now else {
                return false
            }
            try execute("""
                UPDATE agent_events SET acknowledged_at = ?, resolved_by = 'acknowledge'
                WHERE event_id = ? AND claim_id = ? AND acknowledged_at IS NULL
                """, [.double(now.timeIntervalSince1970), .text(eventID.uuidString),
                       .text(claimID.uuidString)])
            // The ACK is only the delivery receipt. A notice or timer is
            // treated by an exact targeted status/control, never by this write.
            guard let database else { throw SessionStoreError.unavailable }
            return sqlite3_changes(database) == 1
        }
    }

    func agentEvents(mainID: SessionRecordID, limit: Int = 200) throws -> [StoredAgentEvent] {
        try lock.withLock {
            guard supportsAgentOrchestration else { return [] }
            return try rows("""
                SELECT event_id, child_id, kind, observed_at, detail, request_id, result, dedupe_key,
                       claim_id, claim_expires_at, acknowledged_at, main_id
                FROM agent_events WHERE main_id = ? ORDER BY observed_at, event_id LIMIT ?
                """, [.text(mainID.rawValue.uuidString), .integer(Int64(max(1, min(limit, 1_000))))],
                { try Self.storedAgentEvent($0) })
        }
    }

    /// The exact permission escalation rides the latest unacknowledged waiting
    /// event for that child. Replacing the provider request resolves the old
    /// gate; the new request is a new, durable hard gate.
    @discardableResult
    func recordAgentPermission(childID: SessionRecordID, requestID: String,
                               toolName: String, summary: String,
                               binding: AgentPermissionBinding? = nil,
                               at now: Date) throws -> UUID {
        guard !requestID.isEmpty, requestID.utf8.count <= 512 else {
            throw SessionStoreError.invalidRecord
        }
        return try agentTransaction {
            guard let mainID = try agentChildMainLocked(childID),
                  let current = try record(id: childID), current.terminal.process.isLive,
                  binding.map({ $0.terminalID == current.terminal.id && $0.generation == current.generation }) ?? true else {
                throw SessionStoreError.invalidRecord
            }
            let bound: String
            if let binding {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                bound = String(decoding: try encoder.encode(binding), as: UTF8.self)
            } else { bound = "" }
            // The request survives delivery ACK and pruning of the event/notice.
            if let existing = try row("""
                SELECT event_id FROM agent_requests WHERE child_id = ? AND request_id = ? AND binding = ?
                """, [.text(childID.rawValue.uuidString), .text(requestID), .text(bound)],
                { try Self.agentUUID($0, 0) }) { return existing }
            let detail = Self.agentBounded("\(toolName): \(summary)", limit: 8_192)
            let dedupe = "permission:" + (try Self.agentDigest(bound + ":" + requestID))
            if binding == nil {
                // The injected, policy-less adapter supplies a single request at a time.
                for request in try agentRequestRows(childID).filter({ $0.binding == nil }) {
                    try resolveAgentPermissionLocked(eventID: request.eventID, resolution: "replaced", at: now)
                }
            }
            let waiting = try row("""
                SELECT event_id FROM agent_events
                WHERE main_id = ? AND child_id = ? AND kind = 'waiting'
                  AND acknowledged_at IS NULL AND claim_id IS NULL
                  AND terminal_id = ? AND host_generation = ?
                ORDER BY observed_at DESC, event_id DESC LIMIT 1
                """, [.text(mainID.rawValue.uuidString), .text(childID.rawValue.uuidString),
                       .text(current.terminal.id.rawValue.uuidString), .text(current.generation.uuidString)],
                { try Self.agentUUID($0, 0) })
            let eventID: UUID
            if let waiting {
                eventID = waiting
                try execute("""
                    UPDATE agent_events SET kind = 'permission', observed_at = ?, detail = ?,
                        request_id = ?, dedupe_key = ?
                    WHERE event_id = ?
                    """, [.double(now.timeIntervalSince1970), .text(detail), .text(requestID),
                           .text(dedupe), .text(waiting.uuidString)])
            } else {
                eventID = UUID()
                try insertAgentEventLocked(
                    eventID: eventID, mainID: mainID, childID: childID, kind: "permission",
                    observedAt: now, detail: detail, requestID: requestID, result: nil,
                    dedupeKey: dedupe, terminalID: current.terminal.id,
                    generation: current.generation, at: now)
            }
            try execute("""
                INSERT INTO agent_requests(child_id, request_id, binding, event_id, main_id, kind,
                    tool, detail, created_at, resolved_at, resolution)
                VALUES(?, ?, ?, ?, ?, 'permission', ?, ?, ?, NULL, NULL)
                """, [.text(childID.rawValue.uuidString), .text(requestID), .text(bound),
                       .text(eventID.uuidString), .text(mainID.rawValue.uuidString),
                       .text(Self.agentBounded(toolName, limit: 256)), .text(detail),
                       .double(now.timeIntervalSince1970)])
            _ = try insertAgentNoticeLocked(
                mainID: mainID, childID: childID, kind: .approvalRequired,
                message: Self.agentBounded("Approval required: \(toolName)", limit: 1_024),
                requestID: requestID, eventID: eventID, revisionKey: dedupe,
                dueAt: now, at: now)
            try pruneAgentEventsLocked(mainID: mainID)
            return eventID
        }
    }

    func resolveAgentPermission(childID: SessionRecordID, requestID: String,
                                resolution: String, at now: Date) throws {
        guard resolution == "acknowledged" || resolution == "replaced" ||
              resolution == "control" || resolution == "status" else {
            throw SessionStoreError.invalidRecord
        }
        try agentTransaction {
            for request in try agentRequestRows(childID).filter({ $0.id == requestID && $0.binding == nil }) {
                try resolveAgentPermissionLocked(eventID: request.eventID, resolution: resolution, at: now)
            }
        }
    }

    func recordAgentPermissionProjection(_ record: RetainedSession,
                                         attention: OpenCodeAttentionState,
                                         tabs: OpenCodeNativeTabsState) throws {
        guard record.terminal.surface == .conversation, record.terminal.process.isLive,
              attention.complete, tabs.snapshot.complete, attention.bridgeID == tabs.bridgeID,
              try agentChildMainLocked(record.id) != nil else { return }
        let roots = Set(tabs.snapshot.tabs.map(\.sessionID))
        let targets = attention.targets.filter { $0.key.kind == .permission && roots.contains($0.rootSessionID) }
        let keys = Set(targets.map(\.key))
        let now = record.terminal.lastActivityAt
        for request in try agentRequestRows(record.id) {
            guard let binding = request.binding else { continue }
            let sameAttempt = binding.terminalID == record.terminal.id && binding.generation == record.generation
                && binding.bridgeID == attention.bridgeID
            let key = OpenCodeAttentionKey(bridgeID: binding.bridgeID, kind: .permission,
                                           requestID: request.id, sessionID: binding.session)
            // A closed tab is outside the observation scope, not an answered request.
            if !sameAttempt || (roots.contains(binding.root) && !keys.contains(key)) {
                try resolveAgentPermissionLocked(eventID: request.eventID, resolution: "replaced", at: now)
            }
        }
        for target in targets {
            guard target.key.bridgeID == attention.bridgeID else { continue }
            let binding = AgentPermissionBinding(terminalID: record.terminal.id, generation: record.generation,
                bridgeID: attention.bridgeID, root: target.rootSessionID, session: target.key.sessionID)
            _ = try recordAgentPermission(childID: record.id, requestID: target.key.requestID,
                                          toolName: "OpenCode", summary: "Permission required", binding: binding, at: now)
        }
    }

    private func resolveAgentPermissionLocked(eventID: UUID, resolution: String, at now: Date) throws {
        let values: [Binding] = [.double(now.timeIntervalSince1970), .text(resolution), .text(eventID.uuidString)]
        try execute("""
            UPDATE agent_events SET acknowledged_at = ?, resolved_by = ?
            WHERE event_id = ? AND acknowledged_at IS NULL
            """, values)
        try execute("UPDATE agent_requests SET resolved_at = ?, resolution = ? WHERE event_id = ? AND resolved_at IS NULL", values)
        try execute("UPDATE agent_notices SET resolved_at = ?, resolution = ? WHERE event_id = ? AND resolved_at IS NULL", values)
    }

    private func agentRequestRows(_ childID: SessionRecordID) throws
        -> [(id: String, eventID: UUID, binding: AgentPermissionBinding?)] {
        try rows("""
            SELECT request_id, event_id, binding FROM agent_requests
            WHERE child_id = ? AND kind = 'permission' AND resolved_at IS NULL
            ORDER BY created_at, event_id
            """, [.text(childID.rawValue.uuidString)]) { statement in
            guard let id = Self.text(statement, 0), let raw = Self.text(statement, 2) else {
                throw SessionStoreError.invalidRecord
            }
            let binding = raw.isEmpty ? nil : try JSONDecoder().decode(AgentPermissionBinding.self, from: Data(raw.utf8))
            return (id, try Self.agentUUID(statement, 1), binding)
        }
    }

    func agentPendingRequest(childID: SessionRecordID, requestID: String) throws -> Bool {
        try lock.withLock { try agentRequestRows(childID).contains { $0.id == requestID } }
    }

    func agentPendingPermissions(childID: SessionRecordID, terminalID: TerminalSessionID,
                                 generation: UUID) throws -> [(id: String, binding: AgentPermissionBinding?)] {
        try lock.withLock {
            try agentRequestRows(childID).compactMap { row in
                if let binding = row.binding,
                   binding.terminalID != terminalID || binding.generation != generation { return nil }
                return (row.id, row.binding)
            }
        }
    }

    // MARK: - Notices

    @discardableResult
    func insertAgentNotice(mainID: SessionRecordID, childID: SessionRecordID?,
                           kind: AgentNotice.Kind, message: String, requestID: String? = nil,
                           eventID: UUID? = nil, revisionKey: String? = nil,
                           dueAt: Date? = nil, at now: Date) throws -> UUID {
        try agentTransaction {
            try insertAgentNoticeLocked(
                mainID: mainID, childID: childID, kind: kind,
                message: Self.agentBounded(message, limit: 8_192), requestID: requestID,
                eventID: eventID, revisionKey: revisionKey,
                dueAt: dueAt ?? now, at: now)
        }
    }

    func agentNotices(mainID: SessionRecordID? = nil, includeResolved: Bool = false,
                      at now: Date) throws -> [AgentNoticeRow] {
        try lock.withLock {
            guard supportsAgentOrchestration else { return [] }
            var sql = """
                SELECT notice_id, main_id, child_id, kind, message, request_id, event_id,
                       revision_key, due_at, created_at, resolved_at, resolution
                FROM agent_notices
                WHERE (kind <> 'unhandledFailure' OR due_at IS NULL OR due_at <= ?)
                """
            var bindings: [Binding] = [.double(now.timeIntervalSince1970)]
            if let mainID {
                sql += " AND main_id = ?"
                bindings.append(.text(mainID.rawValue.uuidString))
            }
            if !includeResolved { sql += " AND resolved_at IS NULL" }
            sql += " ORDER BY created_at, notice_id"
            return try rows(sql, bindings) { try Self.agentNoticeRow($0) }
        }
    }

    func resolveAgentNotice(id: UUID, resolution: String, at now: Date) throws {
        try agentTransaction {
            try execute("""
                UPDATE agent_notices SET resolved_at = ?, resolution = ?
                WHERE notice_id = ? AND resolved_at IS NULL
                """, [.double(now.timeIntervalSince1970), .text(resolution),
                       .text(id.uuidString)])
        }
    }

    // MARK: - Durable event production

    /// Called inside the canonical catalogue transaction. Only child members
    /// produce events, and only accepted typed transitions from
    /// `AttentionTransition.between` enter the queue.
    func recordAgentObservation(mainID: SessionRecordID, childID: SessionRecordID,
                                previous: TerminalSession?, current: RetainedSession,
                                at now: Date) throws {
        guard supportsAgentOrchestration else { return }
        let transitions = AttentionTransition.between(previous, current.terminal)
        for transition in transitions {
            let kind: AgentOrchestrationEvent.Kind
            switch transition.kind {
            case .waitingForInput: kind = .waiting
            case .completed: kind = .completed
            case .failed: kind = .failed
            case .attention: kind = .attention
            }
            let result = kind == .completed || kind == .failed
                ? current.terminal.activity?.status.lastTurnResult : nil
            let dedupe = try Self.agentTransitionKey(
                kind: kind, transition: transition,
                status: current.terminal.activity?.status, result: result,
                current: current)
            let detail: String
            switch kind {
            case .completed: detail = "Child completed a turn"
            case .failed: detail = "Child turn failed"
            case .waiting: detail = "Child is waiting for input"
            case .permission: detail = "Child needs permission"
            case .attention: detail = "Child reported attention"
            }
            let eventID = UUID()
            let inserted = try insertAgentEventLocked(
                eventID: eventID, mainID: mainID, childID: childID, kind: kind.rawValue,
                observedAt: now, detail: detail, requestID: nil,
                result: result, dedupeKey: dedupe,
                terminalID: current.terminal.id, generation: current.generation, at: now)
            guard inserted else { continue }
            if kind == .failed {
                _ = try insertAgentNoticeLocked(
                    mainID: mainID, childID: childID, kind: .unhandledFailure,
                    message: "A child agent failed and has not been handled",
                    requestID: nil, eventID: eventID, revisionKey: dedupe,
                    dueAt: now.addingTimeInterval(600), at: now)
            }
        }
    }

    // MARK: - Transactions and row mapping

    func agentTransaction<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard managed, schemaVersion == 3, agentSchemaPresent else {
                throw SessionStoreError.incompatibleSchema
            }
            guard let database else { throw SessionStoreError.unavailable }
            let ownsTransaction = sqlite3_get_autocommit(database) != 0
            if ownsTransaction { try execute("BEGIN IMMEDIATE") }
            do {
                let value = try body()
                if ownsTransaction { try execute("COMMIT") }
                return value
            } catch {
                if ownsTransaction { try? execute("ROLLBACK") }
                throw error
            }
        }
    }

    private func agentOperationLocked(_ operationID: UUID) throws -> AgentOperationRow? {
        try row("""
            SELECT operation_id, main_id, kind, child_id, intent, state,
                   credential_hash, credential_revision, created_at, updated_at
            FROM agent_operations WHERE operation_id = ?
            """, [.text(operationID.uuidString)]) { statement in
            guard let kind = AgentOperationKind(rawValue: Self.text(statement, 2) ?? ""),
                  let state = AgentOperationState(rawValue: Self.text(statement, 5) ?? "") else {
                throw SessionStoreError.invalidRecord
            }
            return AgentOperationRow(
                operationID: try Self.agentUUID(statement, 0),
                mainID: try Self.agentOptionalRecordID(statement, 1),
                kind: kind,
                childID: try Self.agentOptionalRecordID(statement, 3),
                intent: Self.text(statement, 4) ?? "",
                state: state,
                credentialHash: Self.text(statement, 6),
                credentialRevision: Self.integer(statement, 7),
                createdAt: try Self.agentDate(statement, 8),
                updatedAt: try Self.agentDate(statement, 9))
        }
    }

    private func agentFamilyLocked(_ mainID: SessionRecordID) throws -> AgentFamilyRow? {
        try row("""
            SELECT main_id, credential_hash, credential_revision, host_generation, created_at, updated_at
            FROM agent_families WHERE main_id = ?
            """, [.text(mainID.rawValue.uuidString)]) { try Self.agentFamilyRow($0) }
    }

    private func agentChildMainLocked(_ childID: SessionRecordID) throws -> SessionRecordID? {
        try row("""
            SELECT main_id FROM agent_members WHERE record_id = ? AND role = 'child'
            """, [.text(childID.rawValue.uuidString)]) { try Self.agentRecordID($0, 0) }
    }

    @discardableResult
    private func insertAgentEventLocked(eventID: UUID?, mainID: SessionRecordID,
                                        childID: SessionRecordID, kind: String,
                                        observedAt: Date, detail: String?, requestID: String?,
                                        result: AgentTurnResult?, dedupeKey: String,
                                        terminalID: TerminalSessionID?,
                                        generation: UUID?, at now: Date) throws -> Bool {
        let id = eventID ?? UUID()
        let encodedResult: Binding
        if let result {
            encodedResult = .data(try JSONEncoder().encode(result))
        } else {
            encodedResult = .null
        }
        try execute("""
            INSERT OR IGNORE INTO agent_events(event_id, main_id, child_id, kind, observed_at,
                detail, request_id, result, dedupe_key, terminal_id, host_generation,
                claim_id, claim_expires_at, acknowledged_at, resolved_by, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, NULL, ?)
            """, [.text(id.uuidString), .text(mainID.rawValue.uuidString),
                   .text(childID.rawValue.uuidString), .text(kind),
                   .double(observedAt.timeIntervalSince1970),
                   detail.map(Binding.text) ?? .null,
                   requestID.map(Binding.text) ?? .null,
                   encodedResult,
                   .text(dedupeKey),
                   terminalID.map { .text($0.rawValue.uuidString) } ?? .null,
                   generation.map { .text($0.uuidString) } ?? .null,
                   .double(now.timeIntervalSince1970)])
        guard let database else { throw SessionStoreError.unavailable }
        return sqlite3_changes(database) == 1
    }

    @discardableResult
    private func insertAgentNoticeLocked(mainID: SessionRecordID,
                                         childID: SessionRecordID?, kind: AgentNotice.Kind,
                                         message: String, requestID: String?,
                                         eventID: UUID?, revisionKey: String?,
                                         dueAt: Date, at now: Date) throws -> UUID {
        let existing: UUID?
        if kind == .userRequested, childID == nil {
            existing = try row("""
                SELECT notice_id FROM agent_notices
                WHERE main_id = ? AND child_id IS NULL AND kind = 'userRequested'
                  AND message = ? AND resolved_at IS NULL
                """, [.text(mainID.rawValue.uuidString), .text(message)],
                { try Self.agentUUID($0, 0) })
        } else if let childID, kind == .approvalRequired {
            existing = try row("""
                SELECT notice_id FROM agent_notices
                WHERE main_id = ? AND child_id = ? AND kind = 'approvalRequired'
                  AND request_id = ? AND revision_key IS ? AND resolved_at IS NULL
                """, [.text(mainID.rawValue.uuidString), .text(childID.rawValue.uuidString),
                       requestID.map(Binding.text) ?? .null, revisionKey.map(Binding.text) ?? .null],
                       { try Self.agentUUID($0, 0) })
        } else {
            existing = nil
        }
        if let existing { return existing }
        let id = UUID()
        try execute("""
            INSERT INTO agent_notices(notice_id, main_id, child_id, kind, message, request_id,
                event_id, revision_key, due_at, created_at, resolved_at, resolution)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL)
            """, [.text(id.uuidString), .text(mainID.rawValue.uuidString),
                   childID.map { .text($0.rawValue.uuidString) } ?? .null,
                   .text(kind.rawValue), .text(message),
                   requestID.map(Binding.text) ?? .null,
                   eventID.map { .text($0.uuidString) } ?? .null,
                   revisionKey.map(Binding.text) ?? .null,
                   .double(dueAt.timeIntervalSince1970), .double(now.timeIntervalSince1970)])
        return id
    }

    private func resolveAgentMemberEventsLocked(mainID: SessionRecordID,
                                                childID: SessionRecordID,
                                                before now: Date, resolution: String,
                                                at date: Date) throws {
        try execute("""
            UPDATE agent_events SET acknowledged_at = ?, resolved_by = ?
            WHERE main_id = ? AND child_id = ? AND acknowledged_at IS NULL
              AND observed_at <= ?
            """, [.double(date.timeIntervalSince1970), .text(resolution),
                   .text(mainID.rawValue.uuidString), .text(childID.rawValue.uuidString),
                   .double(now.timeIntervalSince1970)])
    }

    private func resolveAgentFailureNoticesLocked(childID: SessionRecordID,
                                                  before now: Date, resolution: String,
                                                  at date: Date) throws {
        try execute("""
            UPDATE agent_notices SET resolved_at = ?, resolution = ?
            WHERE child_id = ? AND kind = 'unhandledFailure' AND resolved_at IS NULL
              AND (event_id IS NULL OR event_id IN (
                  SELECT event_id FROM agent_events WHERE child_id = ? AND observed_at <= ?
              ))
            """, [.double(date.timeIntervalSince1970), .text(resolution),
                   .text(childID.rawValue.uuidString), .text(childID.rawValue.uuidString),
                   .double(now.timeIntervalSince1970)])
    }

    private func resolveAgentFailureNoticesLocked(eventID: UUID, resolution: String,
                                                  at now: Date) throws {
        try execute("""
            UPDATE agent_notices SET resolved_at = ?, resolution = ?
            WHERE event_id = ? AND kind = 'unhandledFailure' AND resolved_at IS NULL
            """, [.double(now.timeIntervalSince1970), .text(resolution),
                   .text(eventID.uuidString)])
    }

    private func pruneAgentEventsLocked(mainID: SessionRecordID) throws {
        try execute("""
            DELETE FROM agent_events
            WHERE main_id = ? AND acknowledged_at IS NOT NULL AND event_id NOT IN (
                SELECT event_id FROM agent_events WHERE main_id = ?
                ORDER BY observed_at DESC, event_id DESC LIMIT 500
            )
            """, [.text(mainID.rawValue.uuidString), .text(mainID.rawValue.uuidString)])
        try execute("""
            DELETE FROM agent_notices
            WHERE main_id = ? AND resolved_at IS NOT NULL AND notice_id NOT IN (
                SELECT notice_id FROM agent_notices WHERE main_id = ?
                ORDER BY created_at DESC, notice_id DESC LIMIT 100
            )
            """, [.text(mainID.rawValue.uuidString), .text(mainID.rawValue.uuidString)])
    }

    func resolveAgentMemberEvents(mainID: SessionRecordID, childID: SessionRecordID,
                                  before now: Date, resolution: String, at date: Date) throws {
        try agentTransaction {
            try resolveAgentMemberEventsLocked(mainID: mainID, childID: childID,
                                               before: now, resolution: resolution, at: date)
            if resolution == "status" {
                try resolveAgentFailureNoticesLocked(childID: childID, before: now,
                                                     resolution: resolution, at: date)
            }
        }
    }

    // MARK: - Row helpers

    private static func agentFamilyRow(_ statement: OpaquePointer) throws -> AgentFamilyRow {
        guard let generation = UUID(uuidString: text(statement, 3) ?? "") else {
            throw SessionStoreError.invalidRecord
        }
        return AgentFamilyRow(
            mainID: try agentRecordID(statement, 0),
            credentialHash: text(statement, 1) ?? "",
            credentialRevision: integer(statement, 2) ?? 0,
            hostGeneration: generation,
            createdAt: try agentDate(statement, 4),
            updatedAt: try agentDate(statement, 5))
    }

    private static func agentMemberRow(_ statement: OpaquePointer) throws -> AgentMemberRow {
        guard let role = AgentMemberRole(rawValue: text(statement, 3) ?? "") else {
            throw SessionStoreError.invalidRecord
        }
        return AgentMemberRow(
            recordID: try agentRecordID(statement, 0),
            mainID: try agentRecordID(statement, 1),
            parentID: try agentOptionalRecordID(statement, 2),
            role: role,
            oneShot: (integer(statement, 4) ?? 0) != 0,
            title: text(statement, 5) ?? "",
            createdAt: try agentDate(statement, 6),
            updatedAt: try agentDate(statement, 7))
    }

    private static func agentNoticeRow(_ statement: OpaquePointer) throws -> AgentNoticeRow {
        guard let kind = AgentNotice.Kind(rawValue: text(statement, 3) ?? "") else {
            throw SessionStoreError.invalidRecord
        }
        return AgentNoticeRow(
            id: try agentUUID(statement, 0),
            mainID: try agentRecordID(statement, 1),
            childID: try agentOptionalRecordID(statement, 2),
            kind: kind,
            message: text(statement, 4) ?? "",
            requestID: text(statement, 5),
            eventID: text(statement, 6).flatMap(UUID.init(uuidString:)),
            revisionKey: text(statement, 7),
            dueAt: integer(statement, 8).map { Date(timeIntervalSince1970: Double($0)) },
            createdAt: Date(timeIntervalSince1970: Double(integer(statement, 9) ?? 0)),
            resolvedAt: integer(statement, 10).map { Date(timeIntervalSince1970: Double($0)) },
            resolution: text(statement, 11))
    }

    private static func storedAgentEvent(_ statement: OpaquePointer) throws -> StoredAgentEvent {
        guard let kind = AgentOrchestrationEvent.Kind(rawValue: text(statement, 2) ?? "") else {
            throw SessionStoreError.invalidRecord
        }
        let result: AgentTurnResult?
        if let bytes = sqlite3_column_blob(statement, 6) {
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 6)))
            result = try JSONDecoder().decode(AgentTurnResult.self, from: data)
        } else {
            result = nil
        }
        let event = AgentOrchestrationEvent(
            id: try agentUUID(statement, 0),
            claimID: text(statement, 8).flatMap(UUID.init(uuidString:)),
            childID: try agentRecordID(statement, 1),
            kind: kind,
            observedAt: Date(timeIntervalSince1970: Double(integer(statement, 3) ?? 0)),
            detail: text(statement, 4),
            requestID: text(statement, 5),
            result: result)
        return StoredAgentEvent(
            event: event,
            mainID: try agentRecordID(statement, 11),
            dedupeKey: text(statement, 7) ?? "",
            claimID: text(statement, 8).flatMap(UUID.init(uuidString:)),
            claimExpiresAt: integer(statement, 9).map { Date(timeIntervalSince1970: Double($0)) },
            acknowledgedAt: integer(statement, 10).map { Date(timeIntervalSince1970: Double($0)) })
    }

    private static func agentRecordID(_ statement: OpaquePointer, _ index: Int32) throws -> SessionRecordID {
        guard let raw = text(statement, index),
              let uuid = UUID(uuidString: raw), uuid.uuidString == raw else {
            throw SessionStoreError.invalidRecord
        }
        return SessionRecordID(uuid)
    }

    private static func agentOptionalRecordID(_ statement: OpaquePointer, _ index: Int32) throws -> SessionRecordID? {
        guard text(statement, index) != nil else { return nil }
        return try agentRecordID(statement, index)
    }

    private static func agentUUID(_ statement: OpaquePointer, _ index: Int32) throws -> UUID {
        guard let raw = text(statement, index),
              let uuid = UUID(uuidString: raw), uuid.uuidString == raw else {
            throw SessionStoreError.invalidRecord
        }
        return uuid
    }

    private static func agentDate(_ statement: OpaquePointer, _ index: Int32) throws -> Date {
        guard let value = integer(statement, index) else {
            throw SessionStoreError.invalidRecord
        }
        return Date(timeIntervalSince1970: Double(value))
    }

    static func agentDigest(_ value: String) throws -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        #else
        throw SessionStoreError.unavailable
        #endif
    }

    private static func agentTransitionKey(kind: AgentOrchestrationEvent.Kind,
                                           transition: AttentionTransition,
                                           status: TerminalStatus?,
                                           result: AgentTurnResult?,
                                           current: RetainedSession) throws -> String {
        let millis = Int64((current.terminal.lastActivityAt.timeIntervalSince1970 * 1_000).rounded())
        let binding = "\(current.terminal.id.rawValue.uuidString):\(current.generation.uuidString)"
        switch kind {
        case .completed, .failed:
            if let result {
                let outcome = try agentDigest(result.outcome ?? "")
                let finished = Int64((result.finishedAt.timeIntervalSince1970 * 1_000).rounded())
                return "\(kind.rawValue):\(result.status.rawValue):\(outcome):\(finished)"
            }
            return "\(kind.rawValue):\(millis)"
        case .waiting, .permission:
            let since = status?.since.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) } ?? millis
            let target = try agentAttentionTarget(transition.openCodeTarget)
            return "\(kind.rawValue):\(binding):\(since):\(status?.attentionSequence ?? 0):\(target)"
        case .attention:
            let target = try agentAttentionTarget(transition.openCodeTarget)
            return "attention:\(binding):\(status?.attentionSequence ?? 0):\(target)"
        }
    }

    /// The exact accepted request target, not only its terminal snapshot. Two
    /// requests admitted from one snapshot must never share event identity.
    private static func agentAttentionTarget(_ target: OpenCodeAttentionNavigation?) throws -> String {
        guard let target else { return "-" }
        let value = "\(target.key.kind.rawValue):\(target.key.sessionID.rawValue):\(target.key.requestID)"
        return try agentDigest(value)
    }

    private static func agentTitle(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return agentBounded(trimmed.isEmpty ? fallback : trimmed, limit: 200)
    }

    private static func agentBounded(_ value: String, limit: Int) -> String {
        guard value.utf8.count > limit else { return value }
        var result = ""
        for character in value {
            let next = String(character)
            if result.utf8.count + next.utf8.count > limit { break }
            result += next
        }
        return result
    }

    /// Multi-row convenience matching `row`'s strict single-row semantics.
    private func rows<T>(_ sql: String, _ bindings: [Binding] = [],
                         _ mapping: (OpaquePointer) throws -> T) throws -> [T] {
        let statement = try statement(sql, bindings)
        defer { sqlite3_finalize(statement) }
        var values: [T] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return values }
            guard status == SQLITE_ROW else { throw SessionStoreError.unavailable }
            values.append(try mapping(statement))
        }
    }
}
