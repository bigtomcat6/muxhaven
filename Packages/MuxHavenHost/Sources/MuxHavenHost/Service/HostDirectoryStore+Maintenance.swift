import Foundation
import MuxHavenCore

/// Deterministic, test-only storage fault points. They are invoked at the real
/// transaction boundaries so a test can observe committed ambiguity or rollback.
enum HostMaintenanceFaultPoint: Equatable, Sendable {
    case admissionAfterCommit
    case revocationBeforeCommit
    case recordResultBeforeCommit
}

extension HostDirectoryStore {
    // MARK: - Public reads

    /// All current route attempts, including detached terminals, hidden windows
    /// and records whose process already ended. Allocation does not advance the
    /// directory revision, so this set is pinned explicitly by a review.
    public func currentTerminals() throws -> [HostedTerminalReference] {
        try readTransaction {
            try readAllRoutes().values.map(\.current).sorted {
                $0.terminalID.rawValue.uuidString < $1.terminalID.rawValue.uuidString
            }
        }
    }

    /// Positive owner evidence for one attempt. A route or a quiet socket is not
    /// enough; only an ended operation acknowledges an end.
    public func terminalEndState(_ reference: HostedTerminalReference) throws
        -> HostTerminalEndState {
        try readTransaction {
            guard let operation = try operationWithTerminal(
                reference.terminalID.rawValue.uuidString) else {
                return .missing
            }
            switch operation.state {
            case .ended:
                return .ended
            case .live:
                guard operation.started,
                      operation.outcomeHostID == reference.host.hostID.uuidString,
                      operation.outcomeGeneration == reference.host.generation.uuidString else {
                    return .unresolved
                }
                return .active
            case .pending, .unknown, .sourceEnded:
                return .unresolved
            }
        }
    }

    // MARK: - Publication generation evidence

    /// Persist the exact managed owner generation observed by its startup path.
    /// A changed value advances directory revision and therefore invalidates a
    /// review lineage; a nil value remains unknown, never permission.
    public func publishExecutingGeneration(_ host: HostReference,
                                           build: HostBuildKey) throws {
        try transaction {
            guard let runtime = try readRuntime(key: build),
                  runtime.hostID == host.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard runtime.phase != .retired, runtime.phase != .retiring else {
                throw HostLifecycleIssue.invalidRuntime
            }
            if try readExecutingGeneration(key: build) == host { return }
            let directory = try readDirectory()
            try execute(
                "UPDATE runtimes SET executing_generation = ? WHERE key = ?",
                [.text(host.generation.uuidString), .text(build.rawValue)])
            let revision = try Self.increment(directory.revision)
            try execute("UPDATE directory SET revision = ? WHERE id = 1",
                        [.integer(try Self.integer(revision))])
        }
    }

    public func executingGeneration(build: HostBuildKey) throws -> HostReference? {
        try readTransaction { try readExecutingGeneration(key: build) }
    }

    func matchesExecutingGeneration(_ host: HostReference, build: HostBuildKey, namespace: String) throws -> Bool {
        try readTransaction { try isExecutingGeneration(host, build: build, namespace: namespace) }
    }

    #if os(macOS)
    /// A read snapshot (or actor isolation alone) cannot exclude a writer on
    /// another SQLite connection. Reserve the writer through the in-memory
    /// publication, in the same directory → LAN order as retirement.
    func publishLANListener(_ endpoint: LANEndpoint, host: HostReference, build: HostBuildKey,
                            namespace: String, store: RemoteAccessStore, gate: LANSharingStopGate) throws {
        try transaction {
            guard try isExecutingGeneration(host, build: build, namespace: namespace) else {
                throw HostLifecycleIssue.wrongOwner
            }
            try gate.publishBind(endpoint, for: store)
        }
    }
    #endif

    private func isExecutingGeneration(_ host: HostReference, build: HostBuildKey, namespace: String) throws -> Bool {
        guard let runtime = try readRuntime(key: build), runtime.namespace == namespace,
              runtime.phase != .retired else { return false }
        return try readExecutingGeneration(key: build) == host
    }

    func readExecutingGeneration(key: HostBuildKey) throws -> HostReference? {
        let fetched = try row(
            "SELECT host_id, executing_generation FROM runtimes WHERE key = ?",
            [.text(key.rawValue)]) { statement in
                let hostID = try uuid(statement, 0)
                let generation = try optionalText(statement, 1)
                return (hostID, generation)
            }
        guard let fetched else { return nil }
        guard let generation = fetched.1 else { return nil }
        guard let parsed = UUID(uuidString: generation) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return HostReference(hostID: fetched.0, generation: parsed)
    }

    // MARK: - Ordinary end facts

    /// Retain exact positive proof published by the owning Host after it
    /// observed the PTY end and persisted canonical confirmed attempt cleanup.
    /// The directory validates identity/binding only; it never observes a PTY,
    /// opens a catalogue or treats a generic operation end as cleanup.
    func recordOrdinaryEnd(_ fact: HostOrdinaryEndFact) throws {
        try transaction {
            guard let route = try readRoute(fact.recordID),
                  route.current == fact.terminal,
                  let operation = try operationAt(
                    recordID: fact.recordID,
                    terminalID: fact.terminal.terminalID.rawValue),
                  operation.id == fact.operationID.uuidString,
                  operation.state == .ended,
                  operation.outcomeHostID == fact.terminal.host.hostID.uuidString,
                  operation.outcomeGeneration == fact.terminal.host.generation.uuidString else {
                throw HostLifecycleIssue.wrongOwner
            }
            if let existing = try readOrdinaryEndFact(
                terminalID: fact.terminal.terminalID) {
                guard existing == fact else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return
            }
            try execute("""
                INSERT INTO ordinary_end_facts(
                    terminal_id, record_id, operation_id, host_id, generation,
                    pty, cleanup, proof, updated)
                VALUES(?, ?, ?, ?, ?, 'ended', 'confirmed',
                       'ownerObservedPTYAndCleanup', ?)
                """, [
                    .text(fact.terminal.terminalID.rawValue.uuidString),
                    .text(fact.recordID.rawValue.uuidString),
                    .text(fact.operationID.uuidString),
                    .text(fact.terminal.host.hostID.uuidString),
                    .text(fact.terminal.host.generation.uuidString),
                    .double(Date().timeIntervalSince1970),
                ])
            // A positive owner fact resolves the exact destructive intent in
            // the same transaction. No weaker end observation reaches here.
            try execute("""
                DELETE FROM attempt_end_intents
                WHERE terminal_id = ? AND record_id = ? AND operation_id = ?
                  AND host_id = ? AND generation = ?
                """, [
                    .text(fact.terminal.terminalID.rawValue.uuidString),
                    .text(fact.recordID.rawValue.uuidString),
                    .text(fact.operationID.uuidString),
                    .text(fact.terminal.host.hostID.uuidString),
                    .text(fact.terminal.host.generation.uuidString),
                ])
        }
    }

    private func readOrdinaryEndFact(terminalID: TerminalSessionID) throws
        -> HostOrdinaryEndFact? {
        try row("""
            SELECT record_id, operation_id, host_id, generation, terminal_id,
                   pty, cleanup, proof
            FROM ordinary_end_facts WHERE terminal_id = ?
            """, [.text(terminalID.rawValue.uuidString)]) { statement in
            guard try text(statement, 5) == "ended",
                  try text(statement, 6) == "confirmed",
                  try text(statement, 7) == "ownerObservedPTYAndCleanup" else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let storedTerminal = TerminalSessionID(try uuid(statement, 4))
            guard storedTerminal == terminalID else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return HostOrdinaryEndFact(
                recordID: SessionRecordID(try uuid(statement, 0)),
                operationID: try uuid(statement, 1),
                terminal: HostedTerminalReference(
                    host: HostReference(hostID: try uuid(statement, 2),
                                        generation: try uuid(statement, 3)),
                    terminalID: storedTerminal))
        }
    }

    /// Exact retained positive fact for the current route attempt. A fact for a
    /// superseded route or a different original generation does not match.
    private func ordinaryEndFact(for route: HostRecordRoute) throws
        -> HostOrdinaryEndFact? {
        guard let fact = try readOrdinaryEndFact(
                terminalID: route.current.terminalID),
              fact.recordID == route.recordID,
              fact.terminal == route.current,
              let operation = try operationAt(
                recordID: route.recordID,
                terminalID: route.current.terminalID.rawValue),
              operation.id == fact.operationID.uuidString,
              operation.state == .ended,
              operation.outcomeHostID == fact.terminal.host.hostID.uuidString,
              operation.outcomeGeneration == fact.terminal.host.generation.uuidString else {
            return nil
        }
        return fact
    }

    /// Exact destructive ordinary-end intent. It is written by the owning Host
    /// before any destructive local call, survives restart and is distinct from
    /// a generic operation end or cleanup receipt.
    struct AttemptEndIntent: Equatable, Sendable {
        let recordID: SessionRecordID
        let operationID: UUID
        let terminal: HostedTerminalReference
    }

    func recordAttemptEndIntent(recordID: SessionRecordID,
                                terminalID: TerminalSessionID,
                                host: HostReference) throws {
        try transaction {
            guard let route = try readRoute(recordID),
                  route.current == HostedTerminalReference(host: host,
                                                           terminalID: terminalID),
                  let operation = try operationAt(
                    recordID: recordID,
                    terminalID: terminalID.rawValue),
                  let operationID = UUID(uuidString: operation.id),
                  operation.state != .ended else {
                throw HostLifecycleIssue.wrongOwner
            }
            if let existing = try readAttemptEndIntent(terminalID: terminalID) {
                guard existing.recordID == recordID,
                      existing.operationID == operationID,
                      existing.terminal == route.current else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return
            }
            try execute("""
                INSERT INTO attempt_end_intents(
                    terminal_id, record_id, operation_id, host_id, generation,
                    updated)
                VALUES(?, ?, ?, ?, ?, ?)
                """, [
                    .text(terminalID.rawValue.uuidString),
                    .text(recordID.rawValue.uuidString),
                    .text(operationID.uuidString),
                    .text(host.hostID.uuidString),
                    .text(host.generation.uuidString),
                    .double(Date().timeIntervalSince1970),
                ])
        }
    }

    func readAttemptEndIntent(terminalID: TerminalSessionID) throws
        -> AttemptEndIntent? {
        try row("""
            SELECT record_id, operation_id, host_id, generation
            FROM attempt_end_intents WHERE terminal_id = ?
            """, [.text(terminalID.rawValue.uuidString)]) { statement in
            guard let recordID = UUID(uuidString: try text(statement, 0)),
                  let operationID = UUID(uuidString: try text(statement, 1)),
                  let hostID = UUID(uuidString: try text(statement, 2)),
                  let generation = UUID(uuidString: try text(statement, 3)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return AttemptEndIntent(
                recordID: SessionRecordID(recordID),
                operationID: operationID,
                terminal: HostedTerminalReference(
                    host: HostReference(hostID: hostID, generation: generation),
                    terminalID: terminalID))
        }
    }

    // MARK: - Review preparation

    /// Capture the actual directory active/channel/high-water authority, every
    /// route binding and the current revision in one read transaction. The
    /// controller supplies only the verified target identity/publication; it
    /// cannot fabricate inaccessible directory selection fields.
    public func reviewMaintenance(
        target: HostBuildKey, targetHost: HostReference,
        publication: HostMaintenancePublicationIdentity
    ) throws -> HostUpdateReview {
        try readTransaction {
            let directory = try readDirectory()
            guard directory.maintenanceID == nil else {
                throw HostLifecycleIssue.unavailable
            }
            guard let active = directory.active,
                  let activeRuntime = try readRuntime(key: active),
                  activeRuntime.phase == .active else {
                throw HostLifecycleIssue.unavailable
            }
            guard let targetRuntime = try readRuntime(key: target),
                  targetRuntime.phase != .retired, targetRuntime.phase != .retiring else {
                throw HostLifecycleIssue.invalidRuntime
            }
            guard publication.build == target,
                  publication.namespace == targetRuntime.namespace,
                  publication.bundleRelativePath == targetRuntime.bundleRelativePath,
                  targetHost.hostID == targetRuntime.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            // The target generation must already be published by its owning
            // startup path. An unknown generation is not a weaker approval.
            guard let executing = try readExecutingGeneration(key: target) else {
                throw HostLifecycleIssue.unavailable
            }
            guard executing == targetHost else {
                throw HostLifecycleIssue.staleReview
            }
            let selectionOrder: HostDistributionOrder?
            if let channel = directory.selectionChannel {
                guard let highest = try readHighest(channel: channel) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                selectionOrder = highest
            } else {
                selectionOrder = nil
            }

            let routes = try readAllRoutes()
            let historical = try authenticatedHistoricalTerminals()
            var attempts: [HostMaintenanceReviewedAttempt] = []
            for route in routes.values.sorted(by: {
                $0.current.terminalID.rawValue.uuidString
                    < $1.current.terminalID.rawValue.uuidString
            }) {
                let operation = try operationWithTerminal(
                    route.current.terminalID.rawValue.uuidString)
                let prior = try priorMaintenanceEffect(
                    for: route.current, excludingReview: nil)
                let effectID: UUID?
                switch operation?.state {
                case .ended:
                    // A generic operation end is not owned-cleanup proof. An
                    // exact completed maintenance effect or exact owner-published
                    // ordinary-end fact may classify this attempt as history.
                    guard !prior.unresolved else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                    let ordinary = try ordinaryEndFact(for: route)
                    let conversation = try hasOrdinaryConversationEnd(for: route)
                    guard prior.completed || ordinary != nil || conversation else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                    effectID = nil
                case nil:
                    guard historical.contains(route.current),
                          !prior.unresolved else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                    effectID = nil
                case .some:
                    guard !prior.completed else {
                        throw HostLifecycleIssue.staleReview
                    }
                    effectID = UUID()
                }
                attempts.append(HostMaintenanceReviewedAttempt(route: route,
                                                               effectID: effectID))
            }
            do {
                try HostUpdateReview.validate(attempts)
            } catch {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let authority = HostMaintenanceAuthority(
                active: active, selectionChannel: directory.selectionChannel,
                selectionOrder: selectionOrder, targetHost: targetHost,
                publication: publication)
            return HostUpdateReview(
                id: UUID(), directoryRevision: directory.revision,
                attempts: attempts, target: target, authority: authority)
        }
    }

    private func authenticatedHistoricalTerminals() throws -> Set<HostedTerminalReference> {
        guard let adoption = try readLegacyAdoption(),
              adoption.phase == .imported || adoption.phase == .adopted,
              let runtime = try readRuntime(key: adoption.target) else {
            return []
        }
        return Set(try readAllRoutes().values.compactMap { route in
            guard route.revision == 1,
                  route.current.host.hostID == runtime.hostID else {
                return nil
            }
            return route.current
        })
    }

    // MARK: - Driver and admission

    /// Atomically install the review/gate and grant the single driver. A
    /// duplicate caller observes even when it supplies the same UUID.
    public func claimMaintenance(_ review: HostUpdateReview,
                                 driverID: UUID) throws -> HostMaintenanceClaim {
        try transaction {
            let directory = try readDirectory()
            if let stored = try readStoredReview(id: review.id) {
                guard stored.review == review else {
                    throw HostLifecycleIssue.wrongOwner
                }
                if try readDriver(reviewID: review.id) != nil {
                    return .observer(try maintenanceSummary(stored))
                }
                if !stored.authorityActive {
                    return .observer(try maintenanceSummary(stored))
                }
                // Active authority without a driver is an inconsistent store,
                // not an opportunity to mint a second grant.
                throw HostLifecycleIssue.staleReview
            }
            guard directory.maintenanceID == nil else {
                throw HostLifecycleIssue.unavailable
            }
            guard directory.revision == review.directoryRevision else {
                throw HostLifecycleIssue.staleReview
            }
            try validateReviewAuthority(review, directory: directory,
                                        missingActive: .unavailable)
            try validateReviewedAttempts(review)
            let authorizedRevision = try Self.increment(directory.revision)
            try execute("""
                INSERT INTO update_reviews(
                    id, review, authorized_revision, authority_active,
                    target_activated, result, updated)
                VALUES(?, ?, ?, 1, 0, NULL, ?)
                """, [
                    .text(review.id.uuidString),
                    .data(try Self.encode(review)),
                    .integer(try Self.integer(authorizedRevision)),
                    .double(Date().timeIntervalSince1970),
                ])
            try execute("""
                INSERT INTO maintenance_drivers(review_id, driver_id) VALUES(?, ?)
                """, [.text(review.id.uuidString), .text(driverID.uuidString)])
            try execute("""
                UPDATE directory SET revision = ?, maintenance_id = ? WHERE id = 1
                """, [
                    .integer(try Self.integer(authorizedRevision)),
                    .text(review.id.uuidString),
                ])
            return .driver(driverID)
        }
    }

    /// Give `.execute` only to the exact owner invocation that commits a new
    /// durable admission. Existing rows, revocations and duplicates observe.
    func admitMaintenance(
        _ request: HostMaintenanceEndRequest, executor: HostReference,
        invocationID: UUID
    ) throws -> HostMaintenanceAdmissionDecision {
        var inserted = false
        let decision = try transaction {
            guard let stored = try readStoredReview(id: request.identity.reviewID),
                  let attempt = stored.review.attempts.first(where: {
                      $0.effectID == request.identity.effectID
                  }),
                  let effectID = attempt.effectID,
                  attempt.route.recordID == request.identity.recordID,
                  attempt.route.current == request.identity.terminal,
                  executor == request.identity.terminal.host,
                  let driver = try readDriver(reviewID: stored.review.id),
                  driver == request.driverID else {
                throw HostLifecycleIssue.wrongOwner
            }
            if let existing = try readEffectRow(effectID: effectID) {
                guard existing.status.identity == request.identity else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return HostMaintenanceAdmissionDecision.observe(existing.status)
            }
            let directory = try readDirectory()
            guard stored.authorityActive,
                  directory.maintenanceID == stored.review.id,
                  directory.revision == stored.authorizedRevision else {
                throw HostLifecycleIssue.staleReview
            }
            try validateReviewAuthority(stored.review, directory: directory,
                                        missingActive: .staleReview)
            try validateReviewedAttempts(stored.review)
            guard try unresolvedAdmissionExists(for: request.identity.terminal) == false else {
                throw HostLifecycleIssue.wrongOwner
            }
            let emptyIssues: [HostLifecycleIssue] = []
            try execute("""
                INSERT INTO maintenance_effects(
                    effect_id, review_id, record_id, host_id, generation, terminal_id,
                    admission, executor_host_id, executor_generation, invocation_id,
                    pty, cleanup, cleanup_issue, issues, evidence_revision, updated)
                VALUES(?, ?, ?, ?, ?, ?, 'admitted', ?, ?, ?, 'unconfirmed',
                       'unconfirmed', NULL, ?, 0, ?)
                """, [
                    .text(effectID.uuidString),
                    .text(stored.review.id.uuidString),
                    .text(request.identity.recordID.rawValue.uuidString),
                    .text(request.identity.terminal.host.hostID.uuidString),
                    .text(request.identity.terminal.host.generation.uuidString),
                    .text(request.identity.terminal.terminalID.rawValue.uuidString),
                    .text(executor.hostID.uuidString),
                    .text(executor.generation.uuidString),
                    .text(invocationID.uuidString),
                    .data(try Self.encode(emptyIssues)),
                    .double(Date().timeIntervalSince1970),
                ])
            inserted = true
            return HostMaintenanceAdmissionDecision.execute(invocationID)
        }
        if inserted {
            // The insert is committed. A throw here models a lost
            // acknowledgement; the caller must query rather than assume it won.
            try maintenanceFault?(.admissionAfterCommit)
        }
        return decision
    }

    /// Any unresolved admission for the exact original attempt. A maintenance
    /// admission can commit before a destructive catalogue intent exists, so
    /// successor work must consult this retained effect table rather than only
    /// `attempt_end_intents`. A completed (PTY ended + cleanup confirmed) effect
    /// is history and does not fence an unrelated later attempt.
    func unresolvedAdmissionExists(for terminal: HostedTerminalReference) throws -> Bool {
        try priorMaintenanceEffect(for: terminal, excludingReview: nil).unresolved
    }

    private struct PriorMaintenanceEvidence {
        let unresolved: Bool
        let completed: Bool
    }

    /// Prior reviews for the exact attempt. The current review is excluded so
    /// its own admitted/completed effect does not conflict with activation.
    private func priorMaintenanceEffect(
        for terminal: HostedTerminalReference, excludingReview reviewID: UUID?
    ) throws -> PriorMaintenanceEvidence {
        var bindings: [Binding] = [
            .text(terminal.host.hostID.uuidString),
            .text(terminal.host.generation.uuidString),
            .text(terminal.terminalID.rawValue.uuidString),
        ]
        let exclusion: String
        if let reviewID {
            exclusion = " AND review_id <> ?"
            bindings.append(.text(reviewID.uuidString))
        } else {
            exclusion = ""
        }
        let ids = try rows("""
            SELECT effect_id
            FROM maintenance_effects
            WHERE host_id = ? AND generation = ? AND terminal_id = ?\(exclusion)
            """, bindings) { try uuid($0, 0) }
        var unresolved = false, completed = false
        for id in ids {
            guard let row = try readEffectRow(effectID: id), row.status.identity.terminal == terminal else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            guard row.status.admission == .admitted else { continue }
            if row.status.hasConfirmedOwnedExecution { completed = true }
            else { unresolved = true }
        }
        return PriorMaintenanceEvidence(unresolved: unresolved, completed: completed)
    }

    // MARK: - Evidence and status

    /// Read-only status. A reviewed effect without an admission row is
    /// `.notAdmitted`; an unknown review/effect identity fails visibly.
    public func maintenanceStatus(
        _ identity: HostMaintenanceEffectIdentity
    ) throws -> HostMaintenanceEffectStatus {
        try readTransaction {
            guard let stored = try readStoredReview(id: identity.reviewID),
                  let attempt = stored.review.attempts.first(where: {
                      $0.effectID == identity.effectID
                  }),
                  attempt.route.recordID == identity.recordID,
                  attempt.route.current == identity.terminal else {
                throw HostLifecycleIssue.wrongOwner
            }
            if let row = try readEffectRow(effectID: identity.effectID) {
                guard row.status.identity == identity else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return row.status
            }
            return HostMaintenanceEffectStatus(
                identity: identity, admission: .notAdmitted,
                pty: .unconfirmed, cleanup: .unconfirmed, issues: [],
                evidenceRevision: 0)
        }
    }

    /// Only the admitted owner invocation publishes facts. Facts merge
    /// monotonically and never change directory selection lineage.
    func recordMaintenanceEvidence(
        _ identity: HostMaintenanceEffectIdentity, invocationID: UUID,
        evidence: HostMaintenanceEvidence
    ) throws -> HostMaintenanceEffectStatus {
        try recordMaintenanceOwnedEvidence(identity, invocationID: invocationID, evidence: .pty(evidence))
    }

    func recordMaintenanceOwnedEvidence(
        _ identity: HostMaintenanceEffectIdentity, invocationID: UUID,
        evidence owned: HostMaintenanceOwnedEvidence
    ) throws -> HostMaintenanceEffectStatus {
        if !supportsSurfaceLifecycle, case .conversation = owned { throw HostLifecycleIssue.unsupported }
        return try transaction {
            guard let row = try readEffectRow(effectID: identity.effectID),
                  row.status.identity == identity,
                  row.status.admission == .admitted,
                  row.invocationID == invocationID else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard row.status.evidenceRevision < UInt64.max else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let evidence: HostMaintenanceEvidence
            let conversation: HostMaintenanceConversationEvidence?
            switch owned {
            case .pty(let pty):
                guard try !maintenanceUsesConversation(identity) else { throw HostLifecycleIssue.wrongOwner }
                evidence = pty
                conversation = nil
            case .conversation(let supplied):
                guard try maintenanceUsesConversation(identity),
                      let retained = try maintenanceConversationEvidence(identity, cleanup: supplied.cleanup, issues: supplied.issues),
                      retained.stop == supplied.stop else { throw HostLifecycleIssue.sourceEndUnconfirmed }
                conversation = retained
                evidence = HostMaintenanceEvidence(pty: .unconfirmed, cleanup: supplied.cleanup, issues: supplied.issues)
            }
            var pty = row.status.pty
            if pty != .ended { pty = evidence.pty }
            var cleanup = row.status.cleanup
            if case .unconfirmed = cleanup {
                switch evidence.cleanup {
                case .unconfirmed: break
                case .confirmed: cleanup = .confirmed
                case .failed(let issue): cleanup = .failed(issue)
                }
            }
            var issues = row.status.issues
            for issue in evidence.issues where !issues.contains(issue) {
                issues.append(issue)
            }
            let revision = row.status.evidenceRevision + 1
            let cleanupText: String
            let cleanupIssue: Binding
            switch cleanup {
            case .unconfirmed:
                cleanupText = "unconfirmed"
                cleanupIssue = .null
            case .confirmed:
                cleanupText = "confirmed"
                cleanupIssue = .null
            case .failed(let issue):
                cleanupText = "failed"
                cleanupIssue = .text(issue.rawValue)
            }
            try execute("""
                UPDATE maintenance_effects
                SET pty = ?, cleanup = ?, cleanup_issue = ?, issues = ?,
                    evidence_revision = ?, updated = ?
                WHERE effect_id = ? AND invocation_id = ? AND admission = 'admitted'
                """, [
                    .text(pty.rawValue), .text(cleanupText), cleanupIssue,
                    .data(try Self.encode(issues)), .integer(try Self.integer(revision)),
                    .double(Date().timeIntervalSince1970),
                    .text(identity.effectID.uuidString),
                    .text(invocationID.uuidString),
                ])
            if let conversation, cleanup == .confirmed {
                try execute("UPDATE operations SET state = 'ended', counted = 0, ownership = 0 WHERE id = ?",
                    [.text(conversation.stop.identity.allocationID.uuidString)])
            }
            return HostMaintenanceEffectStatus(
                identity: identity, admission: .admitted, pty: pty,
                cleanup: cleanup, issues: issues, evidenceRevision: revision,
                conversation: try conversation.map { try HostMaintenanceConversationEvidence(stop: $0.stop, cleanup: cleanup, issues: issues) })
        }
    }

    // MARK: - Revocation and activation

    /// Revoke every unadmitted effect and clear the gate atomically. Admitted
    /// executions are never cancelled by this transition. Repeating the call
    /// after release only reads back the retained maintenance summary.
    public func revokeMaintenance(_ reviewID: UUID) throws -> HostUpdateMaintenance {
        try transaction {
            guard let stored = try readStoredReview(id: reviewID) else {
                throw HostLifecycleIssue.staleReview
            }
            guard stored.authorityActive else {
                return try maintenanceSummary(stored)
            }
            let directory = try readDirectory()
            guard directory.maintenanceID == reviewID else {
                throw HostLifecycleIssue.staleReview
            }
            for attempt in stored.review.attempts {
                guard let effectID = attempt.effectID else { continue }
                if let existing = try readEffectRow(effectID: effectID) {
                    guard existing.status.identity.reviewID == reviewID else {
                        throw HostLifecycleIssue.incompatibleSchema
                    }
                    continue
                }
                let emptyIssues: [HostLifecycleIssue] = []
                try execute("""
                    INSERT INTO maintenance_effects(
                        effect_id, review_id, record_id, host_id, generation, terminal_id,
                        admission, executor_host_id, executor_generation, invocation_id,
                        pty, cleanup, cleanup_issue, issues, evidence_revision, updated)
                    VALUES(?, ?, ?, ?, ?, ?, 'revokedBeforeAdmission', NULL, NULL,
                           NULL, 'unconfirmed', 'unconfirmed', NULL, ?, 0, ?)
                    """, [
                        .text(effectID.uuidString),
                        .text(reviewID.uuidString),
                        .text(attempt.route.recordID.rawValue.uuidString),
                        .text(attempt.route.current.host.hostID.uuidString),
                        .text(attempt.route.current.host.generation.uuidString),
                        .text(attempt.route.current.terminalID.rawValue.uuidString),
                        .data(try Self.encode(emptyIssues)),
                        .double(Date().timeIntervalSince1970),
                    ])
            }
            try execute("""
                UPDATE update_reviews SET authority_active = 0, updated = ? WHERE id = ?
                """, [.double(Date().timeIntervalSince1970), .text(reviewID.uuidString)])
            let revision = try Self.increment(directory.revision)
            try execute("""
                UPDATE directory SET revision = ?, maintenance_id = NULL WHERE id = 1
                """, [.integer(try Self.integer(revision))])
            try maintenanceFault?(.revocationBeforeCommit)
            guard let updated = try readStoredReview(id: reviewID) else {
                throw HostLifecycleIssue.staleReview
            }
            return try maintenanceSummary(updated)
        }
    }

    /// Final target selection from the stored review lineage and affirmative
    /// per-effect facts. It never reads a fresh snapshot revision for its CAS.
    public func activateMaintenanceTarget(_ reviewID: UUID,
                                          driverID: UUID) throws {
        try transaction {
            guard let stored = try readStoredReview(id: reviewID),
                  stored.authorityActive else {
                throw HostLifecycleIssue.staleReview
            }
            let directory = try readDirectory()
            guard directory.maintenanceID == reviewID,
                  directory.revision == stored.authorizedRevision else {
                throw HostLifecycleIssue.staleReview
            }
            guard try readDriver(reviewID: reviewID) == driverID else {
                throw HostLifecycleIssue.wrongOwner
            }
            try validateReviewAuthority(stored.review, directory: directory,
                                        missingActive: .staleReview)
            try validateReviewedAttempts(stored.review)
            for attempt in stored.review.attempts {
                guard let effectID = attempt.effectID else { continue }
                guard let effect = try readEffectRow(effectID: effectID),
                      effect.status.identity.reviewID == reviewID,
                      effect.status.admission == .admitted,
                       effect.status.hasConfirmedOwnedExecution,
                      effect.status.cleanup == .confirmed else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
            }
            guard let targetRuntime = try readRuntime(key: stored.review.target),
                  targetRuntime.phase != .retired, targetRuntime.phase != .retiring else {
                throw HostLifecycleIssue.invalidRuntime
            }
            if !stored.targetActivated {
                try execute("""
                    UPDATE update_reviews SET target_activated = 1, updated = ?
                    WHERE id = ?
                    """, [
                        .double(Date().timeIntervalSince1970),
                        .text(reviewID.uuidString),
                    ])
            }
            let changed = directory.active != stored.review.target
                || directory.selectionChannel != nil
            guard changed else { return }
            if let previous = directory.active, previous != stored.review.target {
                try execute("""
                    UPDATE runtimes SET phase = 'draining'
                    WHERE key = ? AND phase IN ('active', 'ready')
                    """, [.text(previous.rawValue)])
            }
            try execute("UPDATE runtimes SET phase = 'active' WHERE key = ?",
                        [.text(stored.review.target.rawValue)])
            let revision = try Self.increment(directory.revision)
            try execute("""
                UPDATE directory SET revision = ?, active_key = ?, selection_channel = NULL
                WHERE id = 1
                """, [
                    .integer(try Self.integer(revision)),
                    .text(stored.review.target.rawValue),
                ])
        }
    }

    /// The current update target protected from retirement. The directory owns
    /// this definition: an active reviewed gate or pending adoption protects
    /// its stored target. Without a gate, the newest durably claimed review by
    /// insertion order protects its target, even before an aggregate exists.
    /// Inconsistent authority fails closed.
    public func selectedMaintenanceTarget() throws -> HostBuildKey? {
        try readTransaction { try selectedMaintenanceTargetLocked() }
    }

    func selectedMaintenanceTargetLocked() throws -> HostBuildKey? {
        let directory = try readDirectory()
        if let id = directory.maintenanceID {
            if let adoption = try readLegacyAdoption(), adoption.id == id,
               adoption.phase != .adopted {
                guard let runtime = try readRuntime(key: adoption.target),
                      runtime.phase != .retired, runtime.phase != .retiring else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                return adoption.target
            }
            guard let stored = try readStoredReview(id: id),
                  stored.authorityActive,
                  let runtime = try readRuntime(key: stored.review.target),
                  runtime.phase != .retired,
                  runtime.phase != .retiring else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return stored.review.target
        }
        let newestID = try row(
            "SELECT id FROM update_reviews ORDER BY rowid DESC LIMIT 1", []
        ) { statement in
            try uuid(statement, 0)
        }
        guard let id = newestID else { return nil }
        guard try readDriver(reviewID: id) != nil,
              let stored = try readStoredReview(id: id),
              let runtime = try readRuntime(key: stored.review.target),
              runtime.phase != .retired, runtime.phase != .retiring else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return stored.review.target
    }

    /// One finite read-only snapshot of retained revoked or completed reviews,
    /// oldest insertion first. Live in-progress authority is not history: a
    /// review claimed after recovery but before this read must not be observed,
    /// refreshed or named by the connection pass. The caller may refresh
    /// aggregates but cannot mint authority from an unclaimed review or a later
    /// claim outside this snapshot.
    public func retainedMaintenanceReviews() throws -> [HostUpdateMaintenance] {
        try readTransaction {
            let ids = try rows(
                "SELECT id FROM update_reviews ORDER BY rowid ASC", []
            ) { statement in
                try uuid(statement, 0)
            }
            return try ids.compactMap { id in
                guard let stored = try readStoredReview(id: id) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                guard !stored.authorityActive || stored.targetActivated else {
                    return nil
                }
                return try maintenanceSummary(stored)
            }
        }
    }

    // MARK: - Maintenance summary and results

    /// The active review, or nil when no reviewed gate is set. Adoption owns its
    /// own gate and is never exposed as reviewed maintenance.
    public func maintenance() throws -> HostUpdateMaintenance? {
        try readTransaction {
            guard let id = try readDirectory().maintenanceID,
                  let stored = try readStoredReview(id: id) else {
                return nil
            }
            return try maintenanceSummary(stored)
        }
    }

    /// Read-only canonical projection for the exact same review. It never
    /// consults the active allocation gate, selection, target availability or
    /// owner reachability, and it never mutates the review/authority rows.
    /// A different review with the same UUID is an identity mismatch, not an
    /// observer of the stored review.
    public func maintenanceResult(for review: HostUpdateReview,
                                  fallbackIssue: HostLifecycleIssue? = nil) throws
        -> HostUpdateResult? {
        try readTransaction {
            guard let stored = try readStoredReview(id: review.id) else {
                return nil
            }
            guard stored.review == review else {
                throw HostLifecycleIssue.wrongOwner
            }
            return try canonicalResult(stored, fallbackIssue: fallbackIssue)
        }
    }

    /// Combine the stored aggregate, exact effect evidence and the durable
    /// activation fact without reading a global "last result" row. Revoked or
    /// missing effects remain unresolved; confirmed effects are ended.
    private func canonicalResult(_ stored: StoredReview,
                                 fallbackIssue: HostLifecycleIssue? =
                                     nil) throws -> HostUpdateResult {
        let fallback = fallbackIssue ?? .cleanupIncomplete
        let evidence = try aggregateEvidence(for: stored.review)
        var revoked: [HostUpdateIssue] = []
        for attempt in stored.review.attempts {
            guard let effectID = attempt.effectID else { continue }
            let terminal = attempt.route.current
            let identity = HostMaintenanceEffectIdentity(
                reviewID: stored.review.id, effectID: effectID,
                recordID: attempt.route.recordID, terminal: terminal)
            guard let row = try readEffectRow(effectID: effectID) else {
                revoked.append(HostUpdateIssue(
                    owner: terminal.host, build: nil, terminal: terminal,
                    issue: fallback))
                continue
            }
            guard row.status.identity == identity else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            guard row.status.admission != .admitted else { continue }
            revoked.append(HostUpdateIssue(
                owner: terminal.host, build: nil, terminal: terminal,
                issue: row.status.issues.first ?? fallback))
        }
        let incoming = HostUpdateResult(
            reviewID: stored.review.id, target: stored.review.target,
            ended: [], retired: [], targetActivated: false,
            unresolved: revoked)
        return Self.merge(existing: stored.result, incoming: incoming,
                          evidence: evidence,
                          targetActivated: stored.targetActivated)
    }

    /// Newest review that has an aggregate. Late evidence for an older review
    /// only updates that review's row; it never becomes the newest review.
    public func lastUpdateResult() throws -> HostUpdateResult? {
        try readTransaction {
            let values = try rows("""
                SELECT result FROM update_reviews
                WHERE result IS NOT NULL ORDER BY rowid DESC LIMIT 1
                """, []) { statement in
                try optionalData(statement, 0)
            }
            guard let first = values.first, let bytes = first else { return nil }
            return try decode(HostUpdateResult.self, from: bytes)
        }
    }

    /// Persist aggregate progress, including after the gate cleared. Positive
    /// facts are derived from the exact reviewed effects and the durable
    /// activation fact; the caller cannot mint completion by assertion.
    public func recordUpdateResult(_ result: HostUpdateResult) throws {
        try transaction {
            guard let stored = try readStoredReview(id: result.reviewID),
                  stored.review.target == result.target,
                  result.unresolved.allSatisfy({ issue in
                      issue.terminal.map { stored.review.terminals.contains($0) } ?? true
                  }) else {
                throw HostLifecycleIssue.wrongOwner
            }
            // Task 5 owns the complete unregister/unmap/remove proof. Until
            // then no retirement claim has a responsible directory fact.
            guard result.retired.isEmpty else {
                throw HostLifecycleIssue.unsupported
            }
            guard Set(result.ended).isSubset(of: Set(stored.review.terminals)) else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard !result.targetActivated || stored.targetActivated else {
                throw HostLifecycleIssue.wrongOwner
            }
            let evidence = try aggregateEvidence(for: stored.review)
            let allowedEnded = Set(stored.result?.ended ?? []).union(evidence.confirmed)
            guard Set(result.ended).isSubset(of: allowedEnded) else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            let merged = Self.merge(
                existing: stored.result, incoming: result,
                evidence: evidence, targetActivated: stored.targetActivated)
            try maintenanceFault?(.recordResultBeforeCommit)
            try execute("""
                UPDATE update_reviews SET result = ?, updated = ? WHERE id = ?
                """, [
                    .data(try Self.encode(merged)),
                    .double(Date().timeIntervalSince1970),
                    .text(result.reviewID.uuidString),
                ])
        }
    }

    private struct AggregateEvidence {
        let confirmed: Set<HostedTerminalReference>
        // An owner-published diagnostic for an incomplete effect. The generic
        // cleanup fallback is used only when the owner published none.
        let incomplete: [HostedTerminalReference: HostLifecycleIssue]
        let failed: [HostedTerminalReference: HostLifecycleIssue]
    }

    private func aggregateEvidence(for review: HostUpdateReview) throws
        -> AggregateEvidence {
        var confirmed: Set<HostedTerminalReference> = []
        var incomplete: [HostedTerminalReference: HostLifecycleIssue] = [:]
        var failed: [HostedTerminalReference: HostLifecycleIssue] = [:]
        for attempt in review.attempts {
            guard let effectID = attempt.effectID else { continue }
            let expected = HostMaintenanceEffectIdentity(
                reviewID: review.id, effectID: effectID,
                recordID: attempt.route.recordID, terminal: attempt.route.current)
            guard let row = try readEffectRow(effectID: effectID) else { continue }
            guard row.status.identity == expected else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            guard row.status.admission == .admitted else { continue }
            if row.status.hasConfirmedOwnedExecution, row.status.cleanup == .confirmed {
                confirmed.insert(attempt.route.current)
            } else if case .failed(let issue) = row.status.cleanup {
                failed[attempt.route.current] = issue
            } else {
                incomplete[attempt.route.current] =
                    row.status.issues.first ?? .cleanupIncomplete
            }
        }
        return AggregateEvidence(confirmed: confirmed, incomplete: incomplete,
                                 failed: failed)
    }

    private static func merge(existing: HostUpdateResult?,
                              incoming: HostUpdateResult,
                              evidence: AggregateEvidence,
                              targetActivated: Bool) -> HostUpdateResult {
        let ended = Set(existing?.ended ?? []).union(evidence.confirmed)
        var unresolved: [HostUpdateIssue] = []

        func append(_ issue: HostUpdateIssue) {
            if let terminal = issue.terminal, evidence.confirmed.contains(terminal) {
                return
            }
            if unresolved.contains(where: { sameIdentity($0, issue) }) {
                return
            }
            unresolved.append(issue)
        }

        for issue in existing?.unresolved ?? [] { append(issue) }
        for issue in incoming.unresolved { append(issue) }
        for (terminal, issue) in evidence.failed {
            append(HostUpdateIssue(owner: terminal.host, build: nil,
                                   terminal: terminal, issue: issue))
        }
        for (terminal, issue) in evidence.incomplete {
            append(HostUpdateIssue(owner: terminal.host, build: nil,
                                   terminal: terminal, issue: issue))
        }
        return sorted(HostUpdateResult(
            reviewID: incoming.reviewID, target: incoming.target,
            ended: Array(ended), retired: [],
            targetActivated: targetActivated, unresolved: unresolved))
    }

    private static func sameIdentity(_ lhs: HostUpdateIssue,
                                     _ rhs: HostUpdateIssue) -> Bool {
        if let left = lhs.terminal, let right = rhs.terminal {
            return left == right && lhs.issue == rhs.issue
        }
        return lhs == rhs
    }

    private static func sorted(_ result: HostUpdateResult) -> HostUpdateResult {
        HostUpdateResult(
            reviewID: result.reviewID, target: result.target,
            ended: result.ended.sorted {
                $0.terminalID.rawValue.uuidString < $1.terminalID.rawValue.uuidString
            },
            retired: result.retired.sorted { $0.rawValue < $1.rawValue },
            targetActivated: result.targetActivated,
            unresolved: result.unresolved.sorted(by: issueOrder))
    }

    private static func issueOrder(_ lhs: HostUpdateIssue,
                                   _ rhs: HostUpdateIssue) -> Bool {
        let left = (lhs.build?.rawValue ?? "",
                    lhs.terminal?.terminalID.rawValue.uuidString ?? "",
                    lhs.issue.rawValue)
        let right = (rhs.build?.rawValue ?? "",
                     rhs.terminal?.terminalID.rawValue.uuidString ?? "",
                     rhs.issue.rawValue)
        return left < right
    }

    // MARK: - Test seam

    func setMaintenanceFaultForTesting(
        _ fault: (@Sendable (HostMaintenanceFaultPoint) throws -> Void)?
    ) {
        maintenanceFault = fault
    }

    // MARK: - Private validation and row mapping

    private struct StoredReview {
        let review: HostUpdateReview
        let authorizedRevision: UInt64
        let authorityActive: Bool
        let targetActivated: Bool
        let result: HostUpdateResult?
    }

    private struct EffectRow {
        let status: HostMaintenanceEffectStatus
        let invocationID: UUID?
    }

    private func readStoredReview(id: UUID) throws -> StoredReview? {
        try row("""
            SELECT review, authorized_revision, authority_active,
                   target_activated, result
            FROM update_reviews WHERE id = ?
            """, [.text(id.uuidString)]) { statement in
            let review = try decode(HostUpdateReview.self, from: data(statement, 0))
            guard review.id == id else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let authorized: UInt64 = try Self.unsigned(integer(statement, 1))
            let activeValue = try integer(statement, 2)
            guard activeValue == 0 || activeValue == 1 else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let activatedValue = try integer(statement, 3)
            guard activatedValue == 0 || activatedValue == 1 else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let result = try optionalData(statement, 4).map {
                try decode(HostUpdateResult.self, from: $0)
            }
            return StoredReview(review: review, authorizedRevision: authorized,
                                authorityActive: activeValue == 1,
                                targetActivated: activatedValue == 1,
                                result: result)
        }
    }

    private func readDriver(reviewID: UUID) throws -> UUID? {
        try row("SELECT driver_id FROM maintenance_drivers WHERE review_id = ?",
                [.text(reviewID.uuidString)]) { statement in
            try uuid(statement, 0)
        }
    }

    private func readEffectRow(effectID: UUID) throws -> EffectRow? {
        try row("""
            SELECT effect_id, review_id, record_id, host_id, generation, terminal_id,
                   admission, executor_host_id, executor_generation, invocation_id,
                   pty, cleanup, cleanup_issue, issues, evidence_revision
            FROM maintenance_effects WHERE effect_id = ?
            """, [.text(effectID.uuidString)]) { statement in
            let storedEffectID = try uuid(statement, 0)
            let reviewID = try uuid(statement, 1)
            let recordID = SessionRecordID(try uuid(statement, 2))
            let host = HostReference(hostID: try uuid(statement, 3),
                                     generation: try uuid(statement, 4))
            let terminalID = TerminalSessionID(try uuid(statement, 5))
            guard storedEffectID == effectID,
                  let admission = HostMaintenanceAdmissionState(
                    rawValue: try text(statement, 6)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let executorHostID = try optionalUUID(statement, 7)
            let executorGeneration = try optionalUUID(statement, 8)
            let invocationID = try optionalUUID(statement, 9)
            guard (executorHostID == nil) == (executorGeneration == nil) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let executor: HostReference?
            if let executorHostID, let executorGeneration {
                executor = HostReference(hostID: executorHostID,
                                         generation: executorGeneration)
            } else {
                executor = nil
            }
            guard (admission == .admitted) == (executor != nil && invocationID != nil) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            guard let pty = HostMaintenancePTYState(
                rawValue: try text(statement, 10)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let cleanupText = try text(statement, 11)
            let cleanupIssueText = try optionalText(statement, 12)
            let cleanup: HostMaintenanceCleanupState
            switch cleanupText {
            case "unconfirmed":
                guard cleanupIssueText == nil else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                cleanup = .unconfirmed
            case "confirmed":
                guard cleanupIssueText == nil else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                cleanup = .confirmed
            case "failed":
                guard let raw = cleanupIssueText,
                      let issue = HostLifecycleIssue(rawValue: raw) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                cleanup = .failed(issue)
            default:
                throw HostLifecycleIssue.incompatibleSchema
            }
            let issues = try decode([HostLifecycleIssue].self, from: data(statement, 13))
            let evidenceRevision: UInt64 = try Self.unsigned(integer(statement, 14))
            let identity = HostMaintenanceEffectIdentity(
                reviewID: reviewID, effectID: storedEffectID, recordID: recordID,
                terminal: HostedTerminalReference(host: host, terminalID: terminalID))
            let conversation = try maintenanceConversationEvidence(identity, cleanup: cleanup, issues: issues)
            if try maintenanceUsesConversation(identity), pty != .unconfirmed {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return EffectRow(
                status: HostMaintenanceEffectStatus(
                    identity: identity, admission: admission, pty: pty,
                    cleanup: cleanup, issues: issues,
                    evidenceRevision: evidenceRevision, conversation: conversation),
                invocationID: invocationID)
        }
    }

    private func maintenanceUsesConversation(_ identity: HostMaintenanceEffectIdentity) throws -> Bool {
        guard supportsSurfaceLifecycle else { return false }
        guard let operation = try operationAt(recordID: identity.recordID,
            terminalID: identity.terminal.terminalID.rawValue) else { return false }
        return try row("SELECT surface FROM operations WHERE id = ?", [.text(operation.id)]) { statement in
            guard let raw = try optionalText(statement, 0) else { return false }
            guard let surface = OpenCodeSurface(rawValue: raw) else { throw HostLifecycleIssue.incompatibleSchema }
            return surface == .conversation
        } ?? false
    }

    private func hasOrdinaryConversationEnd(for route: HostRecordRoute) throws -> Bool {
        guard supportsSurfaceLifecycle else { return false }
        guard let operation = try operationAt(recordID: route.recordID,
            terminalID: route.current.terminalID.rawValue), operation.state == .ended,
              let allocationID = UUID(uuidString: operation.id) else { return false }
        return try row("SELECT receipt, cleanup FROM conversation_stops WHERE allocation_id = ? AND operation_id = ? AND purpose = ?",
            [.text(operation.id), .text(operation.id), .text(HostConversationStopPurpose.userEnd.rawValue)]) { statement in
            let stop = try decode(HostConversationStopReceipt.self, from: data(statement, 0))
            guard stop.identity.recordID == route.recordID, stop.identity.terminal == route.current,
                  stop.identity.allocationID == allocationID, stop.identity.operationID == allocationID,
                  stop.identity.purpose == .userEnd else { throw HostLifecycleIssue.wrongOwner }
            return try text(statement, 1) == "confirmed"
        } ?? false
    }

    private func maintenanceConversationEvidence(_ identity: HostMaintenanceEffectIdentity,
        cleanup: HostMaintenanceCleanupState, issues: [HostLifecycleIssue]) throws -> HostMaintenanceConversationEvidence? {
        guard try maintenanceUsesConversation(identity),
              let operation = try operationAt(recordID: identity.recordID,
                terminalID: identity.terminal.terminalID.rawValue),
              let allocationID = UUID(uuidString: operation.id) else { return nil }
        return try row("SELECT receipt, cleanup FROM conversation_stops WHERE allocation_id = ? AND operation_id = ? AND purpose = ?",
            [.text(allocationID.uuidString), .text(identity.effectID.uuidString), .text(HostConversationStopPurpose.maintenance.rawValue)]) { statement in
            let stop = try decode(HostConversationStopReceipt.self, from: data(statement, 0))
            guard stop.identity.recordID == identity.recordID, stop.identity.terminal == identity.terminal,
                  stop.identity.allocationID == allocationID, stop.identity.operationID == identity.effectID,
                  stop.identity.purpose == .maintenance else {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            let canonicalCleanup = try text(statement, 1)
            guard canonicalCleanup == "confirmed" || canonicalCleanup == "unconfirmed",
                  cleanup != .confirmed || canonicalCleanup == "confirmed" else {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            return try HostMaintenanceConversationEvidence(stop: stop, cleanup: cleanup, issues: issues)
        }
    }

    private func optionalUUID(_ statement: OpaquePointer,
                              _ index: Int32) throws -> UUID? {
        guard let value = try optionalText(statement, index) else { return nil }
        guard let parsed = UUID(uuidString: value) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return parsed
    }

    private func maintenanceSummary(_ stored: StoredReview) throws
        -> HostUpdateMaintenance {
        var statuses: [HostMaintenanceEffectStatus] = []
        for attempt in stored.review.attempts {
            guard let effectID = attempt.effectID else { continue }
            let identity = HostMaintenanceEffectIdentity(
                reviewID: stored.review.id, effectID: effectID,
                recordID: attempt.route.recordID,
                terminal: attempt.route.current)
            if let row = try readEffectRow(effectID: effectID) {
                guard row.status.identity == identity else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                statuses.append(row.status)
            } else {
                statuses.append(HostMaintenanceEffectStatus(
                    identity: identity, admission: .notAdmitted,
                    pty: .unconfirmed, cleanup: .unconfirmed, issues: [],
                    evidenceRevision: 0))
            }
        }
        statuses.sort {
            $0.identity.effectID.uuidString < $1.identity.effectID.uuidString
        }
        return HostUpdateMaintenance(
            review: stored.review, authorityActive: stored.authorityActive,
            statuses: statuses, result: stored.result)
    }

    private func validateReviewAuthority(
        _ review: HostUpdateReview, directory: DirectoryRow,
        missingActive: HostLifecycleIssue
    ) throws {
        guard review.authority.active == directory.active,
              review.authority.selectionChannel == directory.selectionChannel else {
            throw HostLifecycleIssue.staleReview
        }
        if let channel = directory.selectionChannel {
            guard let highest = try readHighest(channel: channel),
                  highest == review.authority.selectionOrder else {
                throw HostLifecycleIssue.staleReview
            }
        } else {
            guard review.authority.selectionOrder == nil else {
                throw HostLifecycleIssue.staleReview
            }
        }
        guard let activeRuntime = try readRuntime(key: review.authority.active),
              activeRuntime.phase == .active else {
            throw missingActive
        }
        guard let targetRuntime = try readRuntime(key: review.target),
              targetRuntime.phase != .retired,
              targetRuntime.phase != .retiring else {
            throw HostLifecycleIssue.invalidRuntime
        }
        guard review.authority.publication.build == review.target,
              review.authority.publication.namespace == targetRuntime.namespace,
              review.authority.publication.bundleRelativePath
                == targetRuntime.bundleRelativePath,
              review.authority.targetHost.hostID == targetRuntime.hostID else {
            throw HostLifecycleIssue.staleReview
        }
        // Only an affirmative persisted generation equal to the reviewed target
        // identity may unlock claim, admission or activation. Nil is unknown.
        guard let executing = try readExecutingGeneration(key: review.target),
              executing == review.authority.targetHost else {
            throw HostLifecycleIssue.staleReview
        }
    }

    /// Revalidate the immutable route/operation binding and relevant pending
    /// work in the same transaction as a claim, admission or activation.
    private func validateReviewedAttempts(_ review: HostUpdateReview) throws {
        do {
            try HostUpdateReview.validate(review.attempts)
        } catch {
            throw HostLifecycleIssue.staleReview
        }
        let routes = try readAllRoutes()
        guard routes.count == review.attempts.count else {
            throw HostLifecycleIssue.staleReview
        }
        let historical = try authenticatedHistoricalTerminals()
        var effectByTerminal: [TerminalSessionID: UUID] = [:]
        for attempt in review.attempts {
            guard routes[attempt.route.recordID] == attempt.route else {
                throw HostLifecycleIssue.staleReview
            }
            let operation = try operationWithTerminal(
                attempt.route.current.terminalID.rawValue.uuidString)
            let prior = try priorMaintenanceEffect(
                for: attempt.route.current, excludingReview: review.id)
            switch attempt.effectID {
            case .none:
                guard !prior.unresolved else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                if let operation {
                    guard operation.state == .ended else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                    let ordinary = try ordinaryEndFact(for: attempt.route)
                    let conversation = try hasOrdinaryConversationEnd(for: attempt.route)
                    guard prior.completed || ordinary != nil || conversation else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                } else {
                    guard historical.contains(attempt.route.current) else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                }
            case .some(let effectID):
                guard operation != nil, !prior.completed else {
                    throw HostLifecycleIssue.staleReview
                }
                // Positive end facts on an unchanged reviewed attempt do not
                // expand the set. Admission/activation still require the exact
                // effect evidence; an ordinary end is not permission.
                effectByTerminal[attempt.route.current.terminalID] = effectID
            }
        }
        let reviewedTerminals = Set(review.terminals.map { $0.terminalID.rawValue.uuidString })
        for operation in try readAllOperations() {
            switch operation.state {
            case .ended:
                continue
            case .unknown:
                throw HostLifecycleIssue.targetOutcomeUnknown
            case .pending, .sourceEnded:
                throw HostLifecycleIssue.cleanupIncomplete
            case .live:
                guard operation.committed, !operation.ownership, operation.started,
                      let terminalID = operation.terminalID,
                      let terminalUUID = UUID(uuidString: terminalID),
                      reviewedTerminals.contains(terminalID),
                      effectByTerminal[TerminalSessionID(terminalUUID)] != nil,
                      let recordUUID = UUID(uuidString: operation.recordID),
                      let route = routes[SessionRecordID(recordUUID)],
                      route.current.terminalID.rawValue.uuidString == terminalID else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                if let host = operation.outcomeHostID,
                   let generation = operation.outcomeGeneration {
                    guard route.current.host.hostID.uuidString == host,
                          route.current.host.generation.uuidString == generation else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                }
                if let buildText = operation.build {
                    guard let build = try? HostBuildKey(rawValue: buildText),
                          let runtime = try readRuntime(key: build),
                          runtime.phase != .retired else {
                        throw HostLifecycleIssue.cleanupIncomplete
                    }
                }
            }
        }
    }
}
