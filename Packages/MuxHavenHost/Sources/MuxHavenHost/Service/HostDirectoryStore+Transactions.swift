import Foundation
import MuxHavenCore

/// Exact owner-qualified positive PTY end for one managed attempt. It binds the
/// original record, operation, terminal and attempt generation; it carries no
/// cleanup claim and grants no maintenance or recovery authority. Only the
/// owning Host creates it after reading the durable observed catalogue row, and
/// the directory still validates it against its own route/operation state.
struct HostOwnerObservedProcessEnd: Equatable, Sendable {
    let recordID: SessionRecordID
    let operationID: UUID
    let terminal: HostedTerminalReference
}

extension HostDirectoryStore {
    // MARK: - Same-Host surface replacement

    public func surfaceReplacement(_ id: UUID) throws -> HostSurfaceReplacementState? {
        try readTransaction { try readSurfaceReplacement(id) }
    }

    private func readSurfaceReplacement(_ id: UUID) throws -> HostSurfaceReplacementState? {
        guard supportsSurfaceLifecycle else { throw HostLifecycleIssue.unsupported }
        return try row("SELECT request, prepared, phase, cleanup FROM surface_replacements WHERE operation_id = ?",
                [.text(id.uuidString)]) { statement in
            guard let phase = HostSurfaceReplacementPhase(rawValue: try text(statement, 2)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return HostSurfaceReplacementState(
                request: try decode(HostSurfaceReplacementRequest.self, from: data(statement, 0)),
                prepared: try optionalData(statement, 1).map { try decode(HostSurfaceReplacementPrepared.self, from: $0) },
                phase: phase,
                cleanup: try optionalData(statement, 3).map { try decode(HostSurfaceReplacementCleanup.self, from: $0) })
        }
    }

    private func requireSurfaceRequest(_ request: HostSurfaceReplacementRequest) throws -> HostSurfaceReplacementState {
        guard let state = try readSurfaceReplacement(request.id) else { throw HostLifecycleIssue.unavailable }
        guard state.request == request else { throw HostLifecycleIssue.wrongOwner }
        return state
    }

    private func requireSurfaceOwner(_ request: HostSurfaceReplacementRequest) throws {
        guard let runtime = try readRuntime(key: request.build),
              runtime.hostID == request.source.current.host.hostID,
              runtime.phase == .active || runtime.phase == .draining else { throw HostLifecycleIssue.wrongOwner }
        let generation = try row("SELECT executing_generation FROM runtimes WHERE key = ?",
                                 [.text(request.build.rawValue)]) { try optionalText($0, 0) } ?? nil
        guard generation == request.source.current.host.generation.uuidString else { throw HostLifecycleIssue.wrongOwner }
    }

    @discardableResult
    public func reserveSurfaceReplacement(_ request: HostSurfaceReplacementRequest) throws -> HostSurfaceReplacementState {
        try transaction {
            if let existing = try readSurfaceReplacement(request.id) {
                guard existing.request == request else { throw HostLifecycleIssue.wrongOwner }
                return existing // Exact retries inspect the retained phase; never reserve/spawn again.
            }
            guard try readOperation(id: request.id) == nil else { throw HostLifecycleIssue.wrongOwner }
            try requireSurfaceOwner(request)
            guard try readDirectory().maintenanceID == nil else { throw HostLifecycleIssue.unavailable }
            guard try readRoute(request.source.recordID) == request.source else { throw HostLifecycleIssue.staleReview }
            guard try readAttemptEndIntent(terminalID: request.source.current.terminalID) == nil,
                  try unresolvedAdmissionExists(for: request.source.current) == false else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            guard try activeOperationExists(recordID: request.source.recordID) == false,
                  try readRetirementRow(request.source.current.host.hostID) == nil else { throw HostLifecycleIssue.unavailable }
            guard let source = try operationAt(recordID: request.source.recordID,
                                               terminalID: request.source.current.terminalID.rawValue),
                  source.started, source.counted, source.state == .live,
                  source.outcomeHostID == request.source.current.host.hostID.uuidString,
                  source.outcomeGeneration == request.source.current.host.generation.uuidString else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard (try allocatedSurface(id: source.id) ?? .tui) == request.sourceSurface else { throw HostLifecycleIssue.wrongOwner }
            try validateRestoration(request.sourceContext.restoration)
            switch (request.sourceSurface, request.sourceContext.restoration) {
            case (.conversation, .openCodeConversation), (.tui, .openCode): break
            default: throw HostLifecycleIssue.recoveryUnavailable
            }
            guard try capacityCount() < Self.maximumLiveAllocations else { throw HostLifecycleIssue.capacityExceeded }
            guard try operationWithTerminal(request.replacementID.rawValue.uuidString) == nil else { throw HostLifecycleIssue.wrongOwner }
            try insertOperation(id: request.id, recordID: request.source.recordID, kind: .surfaceReplacement,
                                state: .pending, counted: true, terminalID: request.replacementID.rawValue,
                                build: request.build, activationRevision: try readDirectory().revision,
                                pinnedHostID: request.source.current.host.hostID)
            try execute("UPDATE operations SET surface = ? WHERE id = ?",
                        [.text(request.destination.rawValue), .text(request.id.uuidString)])
            try execute("INSERT INTO surface_replacements(operation_id, request, phase) VALUES(?, ?, 'reserved')",
                        [.text(request.id.uuidString), .data(try Self.encode(request))])
            return HostSurfaceReplacementState(request: request, prepared: nil, phase: .reserved, cleanup: nil)
        }
    }

    /// Must precede any external acquisition/start. An uncertain start can never
    /// later use `notStarted` to release its overlap charge.
    @discardableResult
    public func recordSurfaceReplacementStartIntent(_ request: HostSurfaceReplacementRequest) throws -> SurfaceReplacementStartAdmission {
        try transaction {
            let state = try requireSurfaceRequest(request)
            guard state.phase == .reserved else { throw HostLifecycleIssue.staleReview }
            try requireSurfaceOwner(request)
            guard let operation = try readOperation(id: request.id) else { throw HostLifecycleIssue.unavailable }
            if operation.state == .unknown { return .retainedUnknown }
            guard operation.state == .pending else { throw HostLifecycleIssue.staleReview }
            guard try readDirectory().maintenanceID == nil,
                  try readRoute(request.source.recordID) == request.source,
                  try readAttemptEndIntent(terminalID: request.source.current.terminalID) == nil else {
                throw HostLifecycleIssue.staleReview
            }
            try execute("UPDATE operations SET state = 'unknown' WHERE id = ? AND state = 'pending'",
                        [.text(request.id.uuidString)])
            return .execute
        }
    }

    public func recordSurfaceReplacementPrepared(_ request: HostSurfaceReplacementRequest,
                                                 prepared: HostSurfaceReplacementPrepared) throws {
        try transaction {
            let state = try requireSurfaceRequest(request)
            if let existing = state.prepared {
                guard existing == prepared else { throw HostLifecycleIssue.wrongOwner }
                return
            }
            guard state.phase == .reserved, prepared.replacement == request.replacementRoute.current,
                  prepared.context.recordID == request.source.recordID else { throw HostLifecycleIssue.staleReview }
            try requireSurfaceOwner(request)
            guard try readRoute(request.source.recordID) == request.source,
                  let operation = try readOperation(id: request.id), operation.state == .unknown else {
                throw HostLifecycleIssue.staleReview
            }
            try validateRestoration(prepared.context.restoration)
            switch (request.destination, prepared.context.restoration) {
            case (.conversation, .openCodeConversation), (.tui, .openCode): break
            default: throw HostLifecycleIssue.recoveryUnavailable
            }
            try execute("UPDATE surface_replacements SET prepared = ?, phase = 'prepared' WHERE operation_id = ?",
                        [.data(try Self.encode(prepared)), .text(request.id.uuidString)])
            try execute("UPDATE operations SET state = 'live', started = 1, outcome_host_id = ?, outcome_generation = ? WHERE id = ?",
                        [.text(prepared.replacement.host.hostID.uuidString), .text(prepared.replacement.host.generation.uuidString),
                         .text(request.id.uuidString)])
        }
    }

    /// The owner holds its context-mutation admission across final validation,
    /// this CAS and catalogue publication. No directory mutex spans an await and
    /// this transaction makes no cross-database atomicity claim.
    public func commitSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
                                         sourceContext: HostRecreateContext) throws -> HostRecordRoute {
        try transaction {
            let state = try requireSurfaceRequest(request)
            guard sourceContext == request.sourceContext else { throw HostLifecycleIssue.staleReview }
            let route = request.replacementRoute
            if state.phase == .committed || state.phase == .completed {
                // A retained exact retry never advances or resurrects a later route.
                guard try readRoute(request.source.recordID) == route else { throw HostLifecycleIssue.staleReview }
                return route
            }
            guard state.phase == .prepared, state.prepared != nil else { throw HostLifecycleIssue.staleReview }
            try requireSurfaceOwner(request)
            guard try readDirectory().maintenanceID == nil,
                  try readRoute(request.source.recordID) == request.source else { throw HostLifecycleIssue.staleReview }
            guard try readAttemptEndIntent(terminalID: request.source.current.terminalID) == nil,
                  try unresolvedAdmissionExists(for: request.source.current) == false else { throw HostLifecycleIssue.cleanupIncomplete }
            try execute("INSERT INTO attempts(record_id, host_id, generation, terminal_id, revision) VALUES(?, ?, ?, ?, ?)",
                        [.text(request.source.recordID.rawValue.uuidString), .text(request.source.current.host.hostID.uuidString),
                         .text(request.source.current.host.generation.uuidString), .text(request.source.current.terminalID.rawValue.uuidString),
                         .integer(try Self.integer(request.source.revision))])
            try execute("UPDATE routes SET terminal_id = ?, revision = ? WHERE record_id = ? AND terminal_id = ? AND revision = ?",
                        [.text(request.replacementID.rawValue.uuidString), .integer(try Self.integer(route.revision)),
                         .text(request.source.recordID.rawValue.uuidString), .text(request.source.current.terminalID.rawValue.uuidString),
                         .integer(try Self.integer(request.source.revision))])
            try execute("UPDATE operations SET committed = 1 WHERE id = ?", [.text(request.id.uuidString)])
            try execute("UPDATE surface_replacements SET phase = 'committed' WHERE operation_id = ?", [.text(request.id.uuidString)])
            return route
        }
    }

    public func completeSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
                                           cleanup: HostSurfaceReplacementCleanup) throws {
        try transaction {
            let state = try requireSurfaceRequest(request)
            if state.phase == .completed {
                guard state.cleanup == cleanup else { throw HostLifecycleIssue.wrongOwner }; return
            }
            guard state.phase == .committed else { throw HostLifecycleIssue.staleReview }
            try validateSurfaceCleanup(request, cleanup: cleanup, source: true)
            guard let source = try operationAt(recordID: request.source.recordID,
                                               terminalID: request.source.current.terminalID.rawValue) else { throw HostLifecycleIssue.wrongOwner }
            try execute("UPDATE operations SET counted = 0, state = 'ended', ownership = 0 WHERE id = ?", [.text(source.id)])
            try execute("UPDATE operations SET ownership = 0 WHERE id = ?", [.text(request.id.uuidString)])
            try execute("UPDATE surface_replacements SET phase = 'completed', cleanup = ? WHERE operation_id = ?",
                        [.data(try Self.encode(cleanup)), .text(request.id.uuidString)])
        }
    }

    public func abortSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
                                        cleanup: HostSurfaceReplacementCleanup) throws {
        try transaction {
            let state = try requireSurfaceRequest(request)
            if state.phase == .aborted {
                guard state.cleanup == cleanup else { throw HostLifecycleIssue.wrongOwner }; return
            }
            guard state.phase == .reserved || state.phase == .prepared else { throw HostLifecycleIssue.staleReview }
            try validateSurfaceCleanup(request, cleanup: cleanup, source: false)
            guard try readRoute(request.source.recordID) == request.source else { throw HostLifecycleIssue.staleReview }
            try execute("UPDATE operations SET counted = 0, state = 'ended', ownership = 0 WHERE id = ?", [.text(request.id.uuidString)])
            try execute("UPDATE surface_replacements SET phase = 'aborted', cleanup = ? WHERE operation_id = ?",
                        [.data(try Self.encode(cleanup)), .text(request.id.uuidString)])
        }
    }

    private func validateSurfaceCleanup(_ request: HostSurfaceReplacementRequest,
                                        cleanup: HostSurfaceReplacementCleanup, source: Bool) throws {
        let terminal = source ? request.source.current : request.replacementRoute.current
        guard let allocation = try operationAt(recordID: request.source.recordID, terminalID: terminal.terminalID.rawValue),
              let allocationID = UUID(uuidString: allocation.id) else { throw HostLifecycleIssue.wrongOwner }
        let surface = source ? request.sourceSurface : request.destination
        switch cleanup {
        case .notStarted:
            guard !source, !allocation.started, allocation.state == .pending else { throw HostLifecycleIssue.cleanupIncomplete }
        case .pty(let fact):
            guard surface == .tui, fact.recordID == request.source.recordID, fact.terminal == terminal,
                  fact.operationID == allocationID else { throw HostLifecycleIssue.wrongOwner }
        case .conversation(let receipt, let cleanupState):
            guard surface == .conversation, cleanupState == .confirmed else { throw HostLifecycleIssue.cleanupIncomplete }
            let identity = receipt.identity
            guard identity.recordID == request.source.recordID, identity.allocationID == allocationID,
                  identity.operationID == request.id, identity.terminal == terminal,
                  identity.purpose == (source ? .replacementRelease : .provisionalDiscard) else { throw HostLifecycleIssue.wrongOwner }
            try writeConversationStop(receipt, cleanupConfirmed: true)
        }
    }

    private func writeConversationStop(_ receipt: HostConversationStopReceipt, cleanupConfirmed: Bool) throws {
        let identity = receipt.identity
        let bindings: [Binding] = [.text(identity.allocationID.uuidString), .text(identity.operationID.uuidString),
                                   .text(identity.purpose.rawValue)]
        let existing: (HostConversationStopReceipt, String)? = try row(
            "SELECT receipt, cleanup FROM conversation_stops WHERE allocation_id = ? AND operation_id = ? AND purpose = ?",
            bindings) { (try decode(HostConversationStopReceipt.self, from: data($0, 0)), try text($0, 1)) }
        if let existing {
            guard existing.0 == receipt else { throw HostLifecycleIssue.wrongOwner }
            if cleanupConfirmed, existing.1 != "confirmed" {
                try execute("UPDATE conversation_stops SET cleanup = 'confirmed' WHERE allocation_id = ? AND operation_id = ? AND purpose = ?", bindings)
            }
        } else {
            try execute("INSERT INTO conversation_stops(allocation_id, operation_id, purpose, receipt, cleanup) VALUES(?, ?, ?, ?, ?)",
                        bindings + [.data(try Self.encode(receipt)), .text(cleanupConfirmed ? "confirmed" : "unconfirmed")])
        }
    }

    public func conversationStop(_ identity: HostConversationStopIdentity) throws
        -> (receipt: HostConversationStopReceipt, cleanupConfirmed: Bool)? {
        try readTransaction { try readConversationStop(identity) }
    }

    private func readConversationStop(_ identity: HostConversationStopIdentity) throws
        -> (receipt: HostConversationStopReceipt, cleanupConfirmed: Bool)? {
        guard supportsSurfaceLifecycle else { throw HostLifecycleIssue.unsupported }
        return try row("SELECT receipt, cleanup FROM conversation_stops WHERE allocation_id = ? AND operation_id = ? AND purpose = ?",
                [.text(identity.allocationID.uuidString), .text(identity.operationID.uuidString), .text(identity.purpose.rawValue)]) {
            let receipt = try decode(HostConversationStopReceipt.self, from: data($0, 0))
            try receipt.validate(expected: identity)
            return (receipt, try text($0, 1) == "confirmed")
        }
    }

    /// The policy forwards only the owning catalogue's affirmative client and
    /// canonical cleanup acknowledgement. This never writes PTY end facts.
    public func recordConversationStop(_ receipt: HostConversationStopReceipt, cleanupConfirmed: Bool) throws {
        guard supportsSurfaceLifecycle else { throw HostLifecycleIssue.unsupported }
        try transaction {
            let identity = receipt.identity
            guard let operation = try readOperation(id: identity.allocationID),
                  operation.recordID == identity.recordID.rawValue.uuidString,
                  operation.terminalID == identity.terminal.terminalID.rawValue.uuidString,
                  operation.outcomeHostID == identity.terminal.host.hostID.uuidString,
                  operation.outcomeGeneration == identity.terminal.host.generation.uuidString else { throw HostLifecycleIssue.wrongOwner }
            guard try allocatedSurface(id: operation.id) == .conversation else { throw HostLifecycleIssue.wrongOwner }
            switch identity.purpose {
            case .replacementRelease:
                throw HostLifecycleIssue.unsupported // Only complete/abort may release overlap capacity.
            case .provisionalDiscard:
                guard operation.kind != .surfaceReplacement, !operation.committed,
                      identity.operationID == identity.allocationID,
                      try readRoute(identity.recordID)?.current != identity.terminal else { throw HostLifecycleIssue.wrongOwner }
            case .userEnd:
                guard identity.operationID == identity.allocationID,
                      try readRoute(identity.recordID)?.current == identity.terminal else { throw HostLifecycleIssue.wrongOwner }
                if let previous = try readConversationStop(identity), previous.cleanupConfirmed {
                    guard previous.receipt == receipt else { throw HostLifecycleIssue.wrongOwner }; return
                }
                guard let intent = try readAttemptEndIntent(terminalID: identity.terminal.terminalID),
                      intent.operationID == identity.allocationID, intent.recordID == identity.recordID,
                      intent.terminal == identity.terminal else { throw HostLifecycleIssue.sourceEndUnconfirmed }
            case .upgrade:
                guard let plan = try readUpgrade(identity.operationID)?.plan,
                      plan.route.recordID == identity.recordID, plan.route.current == identity.terminal,
                      try readSourceEndAdmission(identity.operationID) != nil else { throw HostLifecycleIssue.wrongOwner }
            case .maintenance:
                let matching = try scalar("SELECT count(*) FROM maintenance_effects WHERE effect_id = ? AND record_id = ? AND host_id = ? AND generation = ? AND terminal_id = ? AND admission = 'admitted'",
                    [.text(identity.operationID.uuidString), .text(identity.recordID.rawValue.uuidString),
                     .text(identity.terminal.host.hostID.uuidString), .text(identity.terminal.host.generation.uuidString),
                     .text(identity.terminal.terminalID.rawValue.uuidString)])
                guard matching == 1 else { throw HostLifecycleIssue.wrongOwner }
            }
            try writeConversationStop(receipt, cleanupConfirmed: cleanupConfirmed)
            if (identity.purpose == .userEnd || identity.purpose == .provisionalDiscard), cleanupConfirmed {
                try execute("UPDATE operations SET state = 'ended', counted = 0, ownership = 0 WHERE id = ?",
                            [.text(identity.allocationID.uuidString)])
                if let intent = try readAttemptEndIntent(terminalID: identity.terminal.terminalID) { try deleteAttemptEndIntent(intent) }
            }
        }
    }

    // MARK: - Creation, source end and routing

    public func reserveCreate(_ allocation: HostAllocation, surface: OpenCodeSurface? = nil) throws {
        try reserveCreate(allocation, surface: surface, pinnedOwner: nil)
    }

    func reserveCreate(_ allocation: HostAllocation, surface: OpenCodeSurface?, pinnedOwner: HostReference?) throws {
        guard supportsSurfaceLifecycle || surface != .conversation else { throw HostLifecycleIssue.unsupported }
        let surface = supportsSurfaceLifecycle ? surface : nil
        try transaction {
            _ = try Self.integer(allocation.activationRevision)
            let directory = try readDirectory()
            // Maintenance admission belongs to the same transaction as the
            // activation-revision CAS and capacity check. A gate written after a
            // policy snapshot must not admit a PTY allocation.
            guard directory.maintenanceID == nil else { throw HostLifecycleIssue.unavailable }
            guard directory.revision == allocation.activationRevision else {
                throw HostLifecycleIssue.staleReview
            }
            guard let runtime = try readRuntime(key: allocation.build) else {
                throw HostLifecycleIssue.unavailable
            }
            if let pinnedOwner {
                guard surface == .conversation,
                      runtime.phase == .active || runtime.phase == .draining,
                      try readExecutingGeneration(key: allocation.build) == pinnedOwner else {
                    throw HostLifecycleIssue.wrongOwner
                }
            } else {
                guard let active = directory.active else { throw HostLifecycleIssue.unavailable }
                guard active == allocation.build else { throw HostLifecycleIssue.staleReview }
                guard runtime.phase == .active else { throw HostLifecycleIssue.unavailable }
            }

            if let existing = try readOperation(id: allocation.id) {
                guard existing.kind == .create,
                      existing.recordID == allocation.recordID.rawValue.uuidString,
                      existing.terminalID == allocation.terminalID.rawValue.uuidString,
                      existing.build == allocation.build.rawValue,
                      existing.activationRevision == allocation.activationRevision,
                      try allocatedSurface(id: existing.id) == surface else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard !existing.committed else { throw HostLifecycleIssue.staleReview }
                guard existing.state != .ended else { throw HostLifecycleIssue.staleReview }
                guard !existing.started, existing.state == (surface == .conversation ? .pending : .live) else {
                    throw HostLifecycleIssue.targetOutcomeUnknown
                }
                return
            }

            guard try readRoute(allocation.recordID) == nil else { throw HostLifecycleIssue.wrongOwner }
            guard try liveAllocationExists(recordID: allocation.recordID) == false else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard try capacityCount() < Self.maximumLiveAllocations else {
                throw HostLifecycleIssue.capacityExceeded
            }
            try execute("""
                INSERT INTO operations(id, record_id, kind, ownership, state, counted, started,
                                       terminal_id, build, activation_revision, committed)
                VALUES(?, ?, 'create', 1, ?, 1, 0, ?, ?, ?, 0)
                """, [
                    .text(allocation.id.uuidString),
                    .text(allocation.recordID.rawValue.uuidString),
                    .text(surface == .conversation ? "pending" : "live"),
                    .text(allocation.terminalID.rawValue.uuidString),
                    .text(allocation.build.rawValue),
                    .integer(try Self.integer(allocation.activationRevision)),
                ])
            if let surface {
                try execute("UPDATE operations SET surface = ? WHERE id = ?",
                            [.text(surface.rawValue), .text(allocation.id.uuidString)])
            }
        }
    }

    /// A conversation reservation has no possible lifetime until its durable
    /// `.unknown` start-intent fence. This path is unavailable after that fence;
    /// lease absence or an uncertain start never qualifies.
    public func abortConversationCreateBeforeStart(_ allocation: HostAllocation) throws {
        guard supportsSurfaceLifecycle else { throw HostLifecycleIssue.unsupported }
        try transaction {
            guard let operation = try readOperation(id: allocation.id), operation.kind == .create,
                  operation.recordID == allocation.recordID.rawValue.uuidString,
                  operation.terminalID == allocation.terminalID.rawValue.uuidString,
                  operation.build == allocation.build.rawValue,
                  operation.activationRevision == allocation.activationRevision,
                  try allocatedSurface(id: operation.id) == .conversation,
                  !operation.started, !operation.committed else { throw HostLifecycleIssue.wrongOwner }
            if operation.state == .ended { return }
            guard operation.state == .pending else { throw HostLifecycleIssue.cleanupIncomplete }
            try execute("UPDATE operations SET state = 'ended', counted = 0, ownership = 0 WHERE id = ?", [.text(operation.id)])
        }
    }

    public func recordAllocationOutcome(id: UUID, outcome: HostAllocationOutcome) throws {
        try transaction {
            try recordAllocationOutcomeLocked(id: id, outcome: outcome,
                                              ownerObservedEnd: nil)
        }
    }

    /// The owner-qualified positive end. The caller (the owning Host through its
    /// policy) has already verified the exact durable catalogue observation. The
    /// directory validates the assertion against its own operation/route/attempt
    /// binding; it never opens a foreign catalogue or observes a process.
    func recordOwnerObservedProcessEnd(_ end: HostOwnerObservedProcessEnd) throws {
        try transaction {
            try recordAllocationOutcomeLocked(id: end.operationID, outcome: .ended,
                                              ownerObservedEnd: end)
        }
    }

    /// The route removal is the commit point. Stage the catalogue replay marker
    /// under this write lock, but never delete catalogue data before commit.
    func commitEndAndForget(_ review: HostEndAndForgetReview,
                            stageCatalogue: @Sendable () throws -> Void) throws {
        try transaction {
            guard let route = try readRoute(review.route.recordID),
                  route == review.route,
                  try isEndedOriginalCreate(route),
                  try readAttemptEndIntent(terminalID: route.current.terminalID) == nil,
                  try liveAllocationExists(recordID: route.recordID) == false,
                  try unresolvedAdmissionExists(for: route.current) == false else {
                throw HostLifecycleIssue.staleReview
            }
            try stageCatalogue()
            try execute("""
                DELETE FROM routes
                WHERE record_id = ? AND host_id = ? AND generation = ?
                  AND terminal_id = ? AND revision = ?
                """, [
                    .text(route.recordID.rawValue.uuidString),
                    .text(route.current.host.hostID.uuidString),
                    .text(route.current.host.generation.uuidString),
                    .text(route.current.terminalID.rawValue.uuidString),
                    .integer(try Self.integer(route.revision)),
                ])
            try execute("DELETE FROM attempts WHERE record_id = ?",
                        [.text(route.recordID.rawValue.uuidString)])
        }
    }

    func didCommitEndAndForget(_ review: HostEndAndForgetReview) throws -> Bool {
        try readTransaction {
            if try readRoute(review.route.recordID) != nil { return false }
            // Only the forget commit removes a route. Its create operation stays
            // committed (so even a retried create cannot republish that route).
            guard try isEndedOriginalCreate(review.route) else {
                throw HostLifecycleIssue.staleReview
            }
            return true
        }
    }

    private func isEndedOriginalCreate(_ route: HostRecordRoute) throws -> Bool {
        guard route.revision == 1,
              let operation = try operationAt(recordID: route.recordID,
                                              terminalID: route.current.terminalID.rawValue) else { return false }
        return operation.kind == .create && operation.committed && operation.started
            && !operation.counted && !operation.ownership && operation.state == .ended
            && operation.outcomeHostID == route.current.host.hostID.uuidString
            && operation.outcomeGeneration == route.current.host.generation.uuidString
    }

    private func recordAllocationOutcomeLocked(
        id: UUID, outcome: HostAllocationOutcome,
        ownerObservedEnd: HostOwnerObservedProcessEnd?
    ) throws {
        guard let operation = try readOperation(id: id) else {
            throw HostLifecycleIssue.unavailable
        }
        if operation.kind == .surfaceReplacement,
           try readSurfaceReplacement(id)?.phase != .completed { throw HostLifecycleIssue.cleanupIncomplete }
        if case .ended = outcome {
            try recordAllocationEndLocked(operation: operation,
                                          ownerObservedEnd: ownerObservedEnd)
            return
        }
        guard let terminalID = operation.terminalID, let build = operation.build else {
            throw HostLifecycleIssue.wrongOwner
        }
        if operation.state == .ended { throw HostLifecycleIssue.staleReview }
        switch outcome {
        case .started(let reference):
            guard reference.terminalID.rawValue.uuidString == terminalID else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard let runtime = try readRuntime(hostID: reference.host.hostID) else {
                throw HostLifecycleIssue.invalidRuntime
            }
            guard runtime.key.rawValue == build else { throw HostLifecycleIssue.wrongOwner }
            if operation.started {
                guard operation.outcomeHostID == reference.host.hostID.uuidString,
                      operation.outcomeGeneration == reference.host.generation.uuidString else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return
            }
            guard !operation.committed, operation.state == .live || operation.state == .unknown else {
                throw HostLifecycleIssue.staleReview
            }
            // A create relinquishes the ownership fence once its route is
            // publishable. Upgrade/recovery keep it until commitRoute so a
            // second reservation cannot enter between target start and route.
            let releasesOwnership = operation.kind == .create
            try execute("""
                UPDATE operations
                SET state = 'live', started = 1, ownership = \(releasesOwnership ? 0 : 1),
                    outcome_host_id = ?, outcome_generation = ?
                WHERE id = ?
                """, [
                    .text(reference.host.hostID.uuidString),
                    .text(reference.host.generation.uuidString),
                    .text(id.uuidString),
                ])
        case .unknown:
            let surface = try allocatedSurface(id: operation.id)
            guard !operation.started, !operation.committed,
                  operation.state == .live || operation.state == .unknown
                    || (operation.state == .pending && surface == .conversation) else {
                throw HostLifecycleIssue.staleReview
            }
            try execute("UPDATE operations SET state = 'unknown', ownership = 1 WHERE id = ?",
                        [.text(id.uuidString)])
        case .ended:
            break
        }
    }

    /// A destructive ordinary-end intent is unresolved until the owner observes
    /// the end. A generic ended outcome must not release the original charge or
    /// transfer it to a successor; only the exact owner-qualified assertion may
    /// atomically resolve it.
    private func recordAllocationEndLocked(
        operation: OperationRow,
        ownerObservedEnd: HostOwnerObservedProcessEnd?
    ) throws {
        guard try allocatedSurface(id: operation.id) != .conversation else { throw HostLifecycleIssue.sourceEndUnconfirmed }
        let replacementID: UUID? = try row(
            "SELECT id FROM operations WHERE record_id = ? AND kind = 'surfaceReplacement' AND ownership = 1",
            [.text(operation.recordID)]) {
                guard let id = UUID(uuidString: try text($0, 0)) else { throw HostLifecycleIssue.incompatibleSchema }
                return id
            }
        if replacementID != nil { throw HostLifecycleIssue.cleanupIncomplete }
        guard let terminalText = operation.terminalID,
              let terminalUUID = UUID(uuidString: terminalText),
              operation.build != nil else {
            throw HostLifecycleIssue.wrongOwner
        }
        let terminal = TerminalSessionID(terminalUUID)
        let intent = try readAttemptEndIntent(terminalID: terminal)
        if let end = ownerObservedEnd {
            try validate(ownerObservedEnd: end, operation: operation)
            if let intent {
                guard intent.recordID == end.recordID,
                      intent.operationID == end.operationID,
                      intent.terminal == end.terminal else {
                    throw HostLifecycleIssue.wrongOwner
                }
            }
        } else if intent != nil {
            throw HostLifecycleIssue.cleanupIncomplete
        }
        if operation.state == .ended {
            if let intent, ownerObservedEnd != nil {
                try deleteAttemptEndIntent(intent)
            }
            return
        }
        if let intent, ownerObservedEnd != nil {
            try deleteAttemptEndIntent(intent)
        }
        // A shared upgrade/recovery reservation has no separate counted row
        // until commit. Transfer an acknowledged source slot to that pending
        // operation in the same transaction so no unrelated create can consume
        // it before target work.
        if let claimant = try capacityClaimant(recordID: operation.recordID,
                                               source: operation) {
            try execute("UPDATE operations SET counted = 1 WHERE id = ?",
                        [.text(claimant.id)])
        }
        try execute("UPDATE operations SET state = 'ended', counted = 0, ownership = 0 WHERE id = ?",
                    [.text(operation.id)])
    }

    private func validate(ownerObservedEnd end: HostOwnerObservedProcessEnd,
                          operation: OperationRow) throws {
        guard let route = try readRoute(end.recordID),
              route.recordID == end.recordID,
              route.current == end.terminal,
              operation.recordID == end.recordID.rawValue.uuidString,
              operation.id == end.operationID.uuidString,
              operation.terminalID == end.terminal.terminalID.rawValue.uuidString,
              operation.started,
              operation.outcomeHostID == end.terminal.host.hostID.uuidString,
              operation.outcomeGeneration == end.terminal.host.generation.uuidString else {
            throw HostLifecycleIssue.wrongOwner
        }
    }

    private func deleteAttemptEndIntent(_ intent: AttemptEndIntent) throws {
        try execute("""
            DELETE FROM attempt_end_intents
            WHERE terminal_id = ? AND record_id = ? AND operation_id = ?
              AND host_id = ? AND generation = ?
            """, [
                .text(intent.terminal.terminalID.rawValue.uuidString),
                .text(intent.recordID.rawValue.uuidString),
                .text(intent.operationID.uuidString),
                .text(intent.terminal.host.hostID.uuidString),
                .text(intent.terminal.host.generation.uuidString),
            ])
    }

    public func recordSourceEnd(_ receipt: HostSourceEndReceipt) throws {
        try requireSupportedRestoration(receipt.context.restoration)
        guard supportsSurfaceLifecycle || receipt.conversationStop == nil else { throw HostLifecycleIssue.unsupported }
        try transaction {
            try receipt.validateExecutionKind()
            guard let operation = try readOperation(id: receipt.operationID) else {
                throw HostLifecycleIssue.unavailable
            }
            guard operation.kind == .upgrade else { throw HostLifecycleIssue.unsupported }
            guard let recordID = UUID(uuidString: operation.recordID),
                  let route = try readRoute(SessionRecordID(recordID)) else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard route.current == receipt.source else { throw HostLifecycleIssue.wrongOwner }
            if let stop = receipt.conversationStop {
                guard let source = try operationAt(recordID: route.recordID, terminalID: route.current.terminalID.rawValue),
                      source.id == stop.identity.allocationID.uuidString,
                      try readConversationStop(stop.identity)?.cleanupConfirmed == true else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
            }
            _ = try Self.integer(receipt.context.sourceRevision)
            guard receipt.context.recordID == route.recordID else {
                throw HostLifecycleIssue.staleReview
            }
            guard let upgrade = try readUpgrade(receipt.operationID) else {
                throw HostLifecycleIssue.unavailable
            }
            // A source-end receipt must echo the reviewed plan context exactly.
            // sourceRevision is a context counter (Task 5), not route ownership.
            guard receipt.context == upgrade.plan.context else { throw HostLifecycleIssue.staleReview }
            guard upgrade.status.source == receipt.source else { throw HostLifecycleIssue.wrongOwner }
            switch upgrade.status.phase {
            case .endingSource, .sourceEnded, .authorizedRecovery, .importingTarget, .startingTarget:
                break
            default:
                throw HostLifecycleIssue.staleReview
            }
            if let existing = try readSourceEnd(receipt.operationID) {
                guard existing == receipt else { throw HostLifecycleIssue.staleReview }
                return
            }
            try execute("INSERT INTO source_ends(operation_id, record_id, receipt) VALUES(?, ?, ?)", [
                .text(receipt.operationID.uuidString),
                .text(route.recordID.rawValue.uuidString),
                .data(try Self.encode(receipt)),
            ])
            try execute("""
                UPDATE operations SET state = 'sourceEnded'
                WHERE record_id = ? AND terminal_id = ? AND state IN ('live', 'unknown')
                """, [
                    .text(route.recordID.rawValue.uuidString),
                    .text(route.current.terminalID.rawValue.uuidString),
                ])
        }
    }

    public func commitRoute(_ route: HostRecordRoute, operationID: UUID) throws {
        try transaction {
            guard let operation = try readOperation(id: operationID) else {
                throw HostLifecycleIssue.unavailable
            }
            guard operation.recordID == route.recordID.rawValue.uuidString else {
                throw HostLifecycleIssue.wrongOwner
            }
            _ = try Self.integer(route.revision)
            let existing = try readRoute(route.recordID)
            if operation.committed {
                guard existing == route,
                      operation.terminalID == route.current.terminalID.rawValue.uuidString else {
                    throw HostLifecycleIssue.staleReview
                }
                return
            }
            let expectedRevision = try Self.increment(existing?.revision ?? 0)
            guard route.revision == expectedRevision else { throw HostLifecycleIssue.staleReview }
            if let existing, existing.current.terminalID == route.current.terminalID {
                throw HostLifecycleIssue.wrongOwner
            }
            if try operationWithTerminal(route.current.terminalID.rawValue.uuidString).map({ $0.id != operation.id }) ?? false {
                throw HostLifecycleIssue.wrongOwner
            }

            let directory = try readDirectory()
            switch operation.kind {
            case .surfaceReplacement:
                throw HostLifecycleIssue.unsupported // Only the exact context-qualified CAS may publish this kind.
            case .create:
                guard existing == nil else { throw HostLifecycleIssue.staleReview }
                guard operation.started, operation.counted, operation.state == .live else {
                    throw operation.state == .unknown || operation.state == .pending
                        ? HostLifecycleIssue.targetOutcomeUnknown : HostLifecycleIssue.staleReview
                }
                guard operation.outcomeHostID == route.current.host.hostID.uuidString,
                      operation.outcomeGeneration == route.current.host.generation.uuidString else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard operation.terminalID == route.current.terminalID.rawValue.uuidString,
                      let build = operation.build,
                      let runtime = try readRuntime(hostID: route.current.host.hostID),
                      runtime.key.rawValue == build else {
                    throw HostLifecycleIssue.wrongOwner
                }
                try markCommitted(operationID: operationID, route: route, build: runtime.key,
                                  revision: directory.revision)
            case .upgrade:
                guard let existing, let upgrade = try readUpgrade(operationID),
                      existing == upgrade.plan.route else { throw HostLifecycleIssue.staleReview }
                guard upgrade.status.phase == .startingTarget else { throw HostLifecycleIssue.staleReview }
                guard upgrade.status.target == nil || upgrade.status.target == route.current else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard try readSourceEnd(operationID) != nil else {
                    throw HostLifecycleIssue.sourceEndUnconfirmed
                }
                guard let target = try readRuntime(key: upgrade.plan.target),
                      target.hostID == route.current.host.hostID,
                      target.phase == .ready || target.phase == .active || target.phase == .draining else {
                    throw HostLifecycleIssue.wrongOwner
                }
                // A confirmed source-end receipt is the Task 8 authority for
                // this exact source transfer. Without one, an unresolved
                // ordinary destructive intent is never successor authority.
                if try readSourceEnd(operationID) == nil,
                   try readAttemptEndIntent(
                    terminalID: existing.current.terminalID) != nil {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                try transferCapacity(operation: operation, source: existing.current)
                let status = HostUpgradeStatus(id: operationID, phase: .committed,
                                               source: upgrade.status.source, target: route.current, issue: nil)
                try writeUpgrade(UpgradeRow(plan: upgrade.plan, status: status))
                try setImportedSurface(operationID: operationID, restoration: upgrade.plan.context.restoration)
                try markCommitted(operationID: operationID, route: route, build: upgrade.plan.target,
                                  revision: directory.revision)
            case .recovery:
                guard let existing, let review = try readReview(operationID),
                      review.route == existing,
                      review.observedOwner == existing.current.host,
                      review.context.recordID == route.recordID else {
                    throw HostLifecycleIssue.staleReview
                }
                guard let target = try readRuntime(hostID: route.current.host.hostID),
                      target.phase == .ready || target.phase == .active || target.phase == .draining else {
                    throw HostLifecycleIssue.invalidRuntime
                }
                guard try readAttemptEndIntent(
                    terminalID: existing.current.terminalID) == nil else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                // The committed original route is still the only owner of this
                // attempt while a maintenance admission remains unresolved. The
                // successor may not replace it or transfer its capacity charge.
                guard try unresolvedAdmissionExists(for: existing.current) == false else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                try transferCapacity(operation: operation, source: existing.current)
                try setImportedSurface(operationID: operationID, restoration: review.context.restoration)
                try markCommitted(operationID: operationID, route: route, build: target.key,
                                  revision: directory.revision)
            }
            if let existing {
                try execute("""
                    INSERT INTO attempts(record_id, host_id, generation, terminal_id, revision)
                    VALUES(?, ?, ?, ?, ?)
                    """, [
                        .text(existing.recordID.rawValue.uuidString),
                        .text(existing.current.host.hostID.uuidString),
                        .text(existing.current.host.generation.uuidString),
                        .text(existing.current.terminalID.rawValue.uuidString),
                        .integer(try Self.integer(existing.revision)),
                    ])
            }
            try execute("""
                INSERT INTO routes(record_id, host_id, generation, terminal_id, revision)
                VALUES(?, ?, ?, ?, ?)
                ON CONFLICT(record_id) DO UPDATE SET
                    host_id = excluded.host_id,
                    generation = excluded.generation,
                    terminal_id = excluded.terminal_id,
                    revision = excluded.revision
                """, [
                    .text(route.recordID.rawValue.uuidString),
                    .text(route.current.host.hostID.uuidString),
                    .text(route.current.host.generation.uuidString),
                    .text(route.current.terminalID.rawValue.uuidString),
                    .integer(try Self.integer(route.revision)),
                ])
        }
    }

    /// Legacy allocations omit surface and remain PTY. A typed read must still
    /// bind the exact current route and its original owner before classifying it.
    public func allocatedSurface(for route: HostRecordRoute) throws -> OpenCodeSurface? {
        try readTransaction {
            guard try readRoute(route.recordID) == route,
                  let operation = try operationAt(recordID: route.recordID,
                    terminalID: route.current.terminalID.rawValue),
                  operation.outcomeHostID == route.current.host.hostID.uuidString,
                  operation.outcomeGeneration == route.current.host.generation.uuidString else {
                throw HostLifecycleIssue.staleReview
            }
            return try allocatedSurface(id: operation.id)
        }
    }

    private func allocatedSurface(id: String) throws -> OpenCodeSurface? {
        guard supportsSurfaceLifecycle else { return nil }
        let value: String? = try row("SELECT surface FROM operations WHERE id = ?", [.text(id)]) {
            try optionalText($0, 0)
        } ?? nil
        guard let value else { return nil }
        guard let surface = OpenCodeSurface(rawValue: value) else { throw HostLifecycleIssue.incompatibleSchema }
        return surface
    }

    private func setImportedSurface(operationID: UUID, restoration: HostRestoration) throws {
        try requireSupportedRestoration(restoration)
        guard supportsSurfaceLifecycle else { return }
        let surface: OpenCodeSurface
        switch restoration {
        case .openCodeConversation: surface = .conversation
        case .openCode, .shell, .freshHarness, .claudeCode: surface = .tui
        }
        try execute("UPDATE operations SET surface = ? WHERE id = ?", [.text(surface.rawValue), .text(operationID.uuidString)])
    }

    // MARK: - Upgrade and recovery reservations

    public func reserveUpgrade(_ plan: HostUpgradePlan) throws {
        try requireSupportedRestoration(plan.context.restoration)
        try transaction {
            guard try readDirectory().maintenanceID == nil else {
                throw HostLifecycleIssue.unavailable
            }
            if let existing = try readOperation(id: plan.id) {
                guard existing.kind == .upgrade,
                      let upgrade = try readUpgrade(plan.id), upgrade.plan == plan else {
                    throw HostLifecycleIssue.wrongOwner
                }
                // failed/cancelled are terminal in schema 1; Task 8 owns an explicit
                // retry transition. Replaying one must not reclaim newer ownership.
                guard upgrade.status.phase != .committed,
                      upgrade.status.phase != .failed,
                      upgrade.status.phase != .cancelled else {
                    throw HostLifecycleIssue.staleReview
                }
                guard existing.state == .pending, !existing.started, !existing.committed else {
                    throw HostLifecycleIssue.staleReview
                }
                guard try readRoute(plan.route.recordID) == plan.route else {
                    throw HostLifecycleIssue.staleReview
                }
                // Replay must not reacquire a successor while the exact attempt
                // still carries an unresolved maintenance admission.
                guard try unresolvedAdmissionExists(for: plan.route.current) == false else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                guard try otherActiveOperationExists(recordID: plan.route.recordID,
                                                     excluding: plan.id) == false else {
                    throw HostLifecycleIssue.wrongOwner
                }
                try execute("UPDATE operations SET ownership = 1 WHERE id = ?", [.text(plan.id.uuidString)])
                return
            }
            _ = try Self.integer(plan.route.revision)
            _ = try Self.integer(plan.context.sourceRevision)
            guard let route = try readRoute(plan.route.recordID) else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard route == plan.route else { throw HostLifecycleIssue.staleReview }
            // A destructive ordinary-end intent on this exact attempt is not a
            // retryable source end and cannot be converted into upgrade
            // authority by a caller that observed only Host disappearance.
            guard try readAttemptEndIntent(
                terminalID: route.current.terminalID) == nil else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            // A retained maintenance admission on this exact source attempt is
            // unresolved ownership; an upgrade reservation may not supersede it.
            guard try unresolvedAdmissionExists(for: route.current) == false else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            // The route revision is ownership CAS. The context's own source counter
            // is opaque here and is validated by the reviewed plan/receipt identity.
            guard plan.context.recordID == route.recordID else {
                throw HostLifecycleIssue.staleReview
            }
            try validateRestoration(plan.context.restoration)
            guard let target = try readRuntime(key: plan.target),
                  target.phase == .ready || target.phase == .active else {
                throw HostLifecycleIssue.unavailable
            }
            guard let source = try readRuntime(hostID: route.current.host.hostID) else {
                throw HostLifecycleIssue.unavailable
            }
            guard source.namespace == target.namespace else { throw HostLifecycleIssue.wrongOwner }
            guard source.key != plan.target else { throw HostLifecycleIssue.unsupported }
            guard try activeOperationExists(recordID: route.recordID) == false else {
                throw HostLifecycleIssue.wrongOwner
            }
            let sourceSlot = try readCountedAllocation(recordID: route.recordID,
                                                       terminalID: route.current.terminalID.rawValue.uuidString)
            let counted = sourceSlot == nil
            if counted, try capacityCount() >= Self.maximumLiveAllocations {
                throw HostLifecycleIssue.capacityExceeded
            }
            let status = HostUpgradeStatus(id: plan.id, phase: .prepared, source: route.current,
                                           target: nil, issue: nil)
            try insertOperation(id: plan.id, recordID: route.recordID, kind: .upgrade, state: .pending,
                                counted: counted, terminalID: nil, build: plan.target,
                                activationRevision: nil)
            try writeUpgrade(UpgradeRow(plan: plan, status: status))
        }
    }

    public func reserveRecovery(_ review: HostRecoveryReview) throws {
        try requireSupportedRestoration(review.context.restoration)
        try transaction {
            guard try readDirectory().maintenanceID == nil else {
                throw HostLifecycleIssue.unavailable
            }
            if let existing = try readOperation(id: review.id) {
                guard existing.kind == .recovery,
                      let saved = try readReview(review.id), saved == review else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard !existing.committed, existing.state == .pending, !existing.started else {
                    throw HostLifecycleIssue.staleReview
                }
                guard try readRoute(review.route.recordID) == review.route else {
                    throw HostLifecycleIssue.staleReview
                }
                guard review.observedOwner == review.route.current.host else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard try readAttemptEndIntent(
                    terminalID: review.route.current.terminalID) == nil else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                // A retained maintenance admission for the exact attempt keeps
                // its ownership and charge even when a destructive catalogue
                // intent never committed before the owner disappeared. Replay
                // must not reacquire a successor from that uncertainty.
                guard try unresolvedAdmissionExists(
                    for: review.route.current) == false else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                guard try otherActiveOperationExists(recordID: review.route.recordID,
                                                     excluding: review.id) == false else {
                    throw HostLifecycleIssue.wrongOwner
                }
                try execute("UPDATE operations SET ownership = 1 WHERE id = ?", [.text(review.id.uuidString)])
                return
            }
            _ = try Self.integer(review.route.revision)
            _ = try Self.integer(review.context.sourceRevision)
            guard let route = try readRoute(review.route.recordID) else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard route == review.route else { throw HostLifecycleIssue.staleReview }
            guard review.observedOwner == route.current.host else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard review.context.recordID == route.recordID else {
                throw HostLifecycleIssue.staleReview
            }
            // A destructive ordinary-end intent on the exact source attempt
            // keeps the original identity and charge unresolved. Recovery must
            // not turn Host disappearance into a successor authorization.
            guard try readAttemptEndIntent(
                terminalID: route.current.terminalID) == nil else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            // A maintenance admission committed before any catalogue intent is
            // still unresolved original ownership. Never mint a new recovery
            // reservation or pin a recipient for that exact attempt.
            guard try unresolvedAdmissionExists(for: route.current) == false else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            try validateRestoration(review.context.restoration)
            guard try activeOperationExists(recordID: route.recordID) == false else {
                throw HostLifecycleIssue.wrongOwner
            }
            // Pin the recipient while it is allocation-authorized. A later
            // default switch must neither retarget this operation nor make a
            // merely-ready runtime eligible.
            let currentDirectory = try readDirectory()
            guard let active = currentDirectory.active,
                  let target = try readRuntime(key: active),
                  target.phase == .active else {
                throw HostLifecycleIssue.invalidRuntime
            }
            guard let source = try readRuntime(hostID: route.current.host.hostID),
                  source.namespace == target.namespace else {
                throw HostLifecycleIssue.wrongOwner
            }
            let sourceSlot = try readCountedAllocation(recordID: route.recordID,
                                                       terminalID: route.current.terminalID.rawValue.uuidString)
            let counted = sourceSlot == nil
            if counted, try capacityCount() >= Self.maximumLiveAllocations {
                throw HostLifecycleIssue.capacityExceeded
            }
            try insertOperation(id: review.id, recordID: route.recordID, kind: .recovery, state: .pending,
                                counted: counted, terminalID: nil, build: target.key,
                                activationRevision: nil, pinnedHostID: target.hostID)
            try execute("INSERT INTO reviews(id, record_id, review) VALUES(?, ?, ?)", [
                .text(review.id.uuidString),
                .text(route.recordID.rawValue.uuidString),
                .data(try Self.encode(review)),
            ])
        }
    }

    /// Durably admit one possible source-end submission. Admission is created
    /// only from the exact current operation/plan/route/source and, for a retry,
    /// the already-consumed exact validation instance. It is idempotent for the
    /// same admitted operation; a changed plan/route/context or a pending/failed
    /// retry instance is never admitted. The row is never revoked or rewritten.
    func admitSourceEnd(_ plan: HostUpgradePlan) throws -> SourceEndAdmission {
        try transaction {
            guard let operation = try readOperation(id: plan.id),
                  operation.kind == .upgrade,
                  let upgrade = try readUpgrade(plan.id),
                  upgrade.plan == plan else {
                throw HostLifecycleIssue.wrongOwner
            }
            let status = upgrade.status
            guard status.phase == .endingSource,
                  status.source == plan.route.current,
                  try readRoute(plan.route.recordID) == plan.route,
                  try readSourceEnd(plan.id) == nil else {
                throw HostLifecycleIssue.staleReview
            }
            if let validation = try readRetryValidation(plan.id) {
                guard validation.state == .consumed, status.issue == nil else {
                    throw HostLifecycleIssue.staleReview
                }
            } else {
                guard status.issue == nil else { throw HostLifecycleIssue.staleReview }
            }
            if let existing = try readSourceEndAdmission(plan.id) {
                guard existing.recordID == plan.route.recordID,
                      existing.host == plan.route.current.host,
                      existing.terminalID == plan.route.current.terminalID,
                      existing.contextRevision == plan.context.sourceRevision else {
                    throw HostLifecycleIssue.staleReview
                }
                return existing
            }
            let admission = SourceEndAdmission(
                token: UUID(), recordID: plan.route.recordID,
                host: plan.route.current.host,
                terminalID: plan.route.current.terminalID,
                contextRevision: plan.context.sourceRevision)
            try execute("""
                INSERT INTO source_end_admissions(
                    operation_id, token, record_id, host_id, generation,
                    terminal_id, context_revision)
                VALUES(?, ?, ?, ?, ?, ?, ?)
                """, [
                    .text(plan.id.uuidString),
                    .text(admission.token.uuidString),
                    .text(admission.recordID.rawValue.uuidString),
                    .text(admission.host.hostID.uuidString),
                    .text(admission.host.generation.uuidString),
                    .text(admission.terminalID.rawValue.uuidString),
                    .integer(try Self.integer(admission.contextRevision)),
                ])
            return admission
        }
    }

    /// Explicitly reopen one failed upgrade. This is deliberately separate from
    /// `reserveUpgrade`: replaying a failed plan must not silently reacquire
    /// ownership, and status queries never call this transition. A pinned but
    /// unresolved target attempt stays failed/targetOutcomeUnknown and can never
    /// authorize a second spawn.
    public func retryUpgrade(_ plan: HostUpgradePlan) throws -> HostUpgradeStatus {
        try transaction {
            guard let operation = try readOperation(id: plan.id),
                  operation.kind == .upgrade,
                  let upgrade = try readUpgrade(plan.id),
                  upgrade.plan == plan else {
                throw HostLifecycleIssue.wrongOwner
            }
            let current = upgrade.status
            guard current.phase == .failed else {
                guard current.phase != .cancelled else { throw HostLifecycleIssue.staleReview }
                return current
            }
            guard try readRoute(plan.route.recordID) == plan.route else {
                throw HostLifecycleIssue.staleReview
            }
            guard try otherActiveOperationExists(recordID: plan.route.recordID,
                                                 excluding: plan.id) == false else {
                throw HostLifecycleIssue.wrongOwner
            }
            let sourceEnd = try readSourceEnd(plan.id)
            // Once a source-end call may have been submitted under durable
            // admission, no failed/reopened successor is authorized while the
            // exact result is unknown. A committed receipt is separate proof and
            // still supports the existing end/target reconciliation path.
            if sourceEnd == nil, try readSourceEndAdmission(plan.id) != nil {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            let next: HostUpgradeStatus
            if let terminalText = operation.terminalID,
               let terminalID = UUID(uuidString: terminalText),
               let hostID = operation.outcomeHostID.flatMap(UUID.init(uuidString:)),
               let generation = operation.outcomeGeneration.flatMap(UUID.init(uuidString:)) {
                guard sourceEnd != nil else { throw HostLifecycleIssue.staleReview }
                guard operation.state != .unknown else {
                    throw HostLifecycleIssue.targetOutcomeUnknown
                }
                next = HostUpgradeStatus(
                    id: plan.id, phase: .startingTarget, source: current.source,
                    target: HostedTerminalReference(
                        host: HostReference(hostID: hostID, generation: generation),
                        terminalID: TerminalSessionID(terminalID)),
                    issue: nil)
            } else if sourceEnd != nil {
                next = HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                         source: current.source, target: nil, issue: nil)
            } else {
                // A receipt-less reopen must not end the live source until the
                // destination has been validated for THIS retry. The failure
                // issue is retained as the visible marker, while every reopen
                // also receives a new private token so a stale validation cannot
                // consume a later retry that repeats the same plan/phase/issue.
                guard let marker = current.issue else {
                    throw HostLifecycleIssue.staleReview
                }
                try execute("""
                    INSERT INTO retry_validations(operation_id, token, state)
                    VALUES(?, ?, 'pending')
                    ON CONFLICT(operation_id) DO UPDATE SET
                        token = excluded.token,
                        state = 'pending'
                    """, [
                        .text(plan.id.uuidString),
                        .text(UUID().uuidString),
                    ])
                next = HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                         source: current.source, target: nil,
                                         issue: marker)
            }
            try execute("UPDATE operations SET ownership = 1 WHERE id = ?",
                        [.text(plan.id.uuidString)])
            try writeUpgrade(UpgradeRow(plan: upgrade.plan, status: next))
            return next
        }
    }

    /// Consume the explicit-retry target-validation identity after the caller has
    /// validated the pinned destination. This is a durable CAS on the exact
    /// token: it clears the retained issue only from that instance's receipt-less
    /// `endingSource` reopen. A stale success can never consume a later retry, and
    /// an already-consumed exact instance can be joined without a second grant.
    func confirmUpgradeRetryTarget(_ plan: HostUpgradePlan,
                                   token: UUID) throws -> UpgradeRetryDecision {
        try transaction {
            guard let operation = try readOperation(id: plan.id),
                  operation.kind == .upgrade,
                  let upgrade = try readUpgrade(plan.id),
                  upgrade.plan == plan,
                  let validation = try readRetryValidation(plan.id),
                  validation.token == token else {
                return .stale
            }
            let status = upgrade.status
            switch validation.state {
            case .consumed:
                return status.issue == nil && Self.canJoinConsumedRetry(status.phase)
                    ? .joined : .stale
            case .failed:
                return .stale
            case .pending:
                guard status.phase == .endingSource,
                      status.issue != nil,
                      try readSourceEnd(plan.id) == nil else {
                    return .stale
                }
                try writeUpgrade(UpgradeRow(
                    plan: upgrade.plan,
                    status: HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                              source: status.source, target: status.target,
                                              issue: nil)))
                try writeRetryValidation(plan.id, token: token, state: .consumed)
                return .consumed
            }
        }
    }

    /// Atomically fail the exact retry instance. A winner that already consumed
    /// the same token is never overwritten into `.failed`; the loser can only
    /// join that owner operation or report a stale decision. A different/newer
    /// retry instance is untouched.
    func failUpgradeRetry(_ plan: HostUpgradePlan, token: UUID,
                          issue: HostLifecycleIssue) throws -> UpgradeRetryDecision {
        try transaction {
            guard let operation = try readOperation(id: plan.id),
                  operation.kind == .upgrade,
                  let upgrade = try readUpgrade(plan.id),
                  upgrade.plan == plan,
                  let validation = try readRetryValidation(plan.id),
                  validation.token == token else {
                return .stale
            }
            let status = upgrade.status
            switch validation.state {
            case .consumed:
                return status.issue == nil && Self.canJoinConsumedRetry(status.phase)
                    ? .joined : .stale
            case .failed:
                return .stale
            case .pending:
                guard status.phase == .endingSource,
                      status.issue != nil,
                      try readSourceEnd(plan.id) == nil else {
                    return .stale
                }
                try writeUpgrade(UpgradeRow(
                    plan: upgrade.plan,
                    status: HostUpgradeStatus(id: plan.id, phase: .failed,
                                              source: status.source, target: status.target,
                                              issue: issue)))
                try writeRetryValidation(plan.id, token: token, state: .failed)
                return .failed
            }
        }
    }

    private static func canJoinConsumedRetry(_ phase: HostUpgradePhase) -> Bool {
        switch phase {
        case .endingSource, .sourceEnded, .authorizedRecovery, .importingTarget,
             .startingTarget, .committed:
            return true
        case .prepared, .failed, .cancelled:
            return false
        }
    }

    /// A recovery reservation may be cancelled before it pins a target attempt.
    /// Once a target identity exists, cancellation retains the visible outcome;
    /// it never terminates or resurrects the replacement process.
    public func cancelRecovery(_ id: UUID) throws -> HostUpgradeStatus {
        try transaction {
            if let upgrade = try readUpgrade(id) { return upgrade.status }
            guard let operation = try readOperation(id: id), operation.kind == .recovery,
                  let review = try readReview(id),
                  let buildText = operation.build,
                  let build = try? HostBuildKey(rawValue: buildText) else {
                throw HostLifecycleIssue.unavailable
            }
            guard !operation.committed, !operation.started,
                  operation.terminalID == nil, operation.state == .pending else {
                guard let status = try readLifecycleStatus(id) else {
                    throw HostLifecycleIssue.unavailable
                }
                return status
            }
            let plan = HostUpgradePlan(id: id, route: review.route, target: build,
                                       context: review.context)
            let status = HostUpgradeStatus(id: id, phase: .cancelled,
                                           source: review.route.current,
                                           target: nil, issue: nil)
            try execute("""
                UPDATE operations SET state = 'ended', counted = 0, ownership = 0
                WHERE id = ?
                """, [.text(id.uuidString)])
            try writeUpgrade(UpgradeRow(plan: plan, status: status))
            return status
        }
    }

    public func advance(_ status: HostUpgradeStatus, expected: HostUpgradePhase) throws {
        try transaction {
            guard let upgrade = try readUpgrade(status.id) else { throw HostLifecycleIssue.unavailable }
            let current = upgrade.status
            guard current.phase == expected else { throw HostLifecycleIssue.staleReview }
            guard status.source == current.source else { throw HostLifecycleIssue.wrongOwner }
            guard current.phase != .committed else { throw HostLifecycleIssue.unsupported }
            if current.phase == status.phase {
                // A duplicate observer of the same exact operation observes
                // progress, not an invalid phase self-transition. FULL source,
                // target and issue equality is required, including a nil CURRENT
                // target: absence of a pinned target is not permission to attach
                // one. It must not acquire or release ownership or rewrite the
                // row.
                guard status.target == current.target,
                      status.issue == current.issue else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return
            }
            if let target = current.target, status.target != target {
                throw HostLifecycleIssue.wrongOwner
            }
            if let target = status.target {
                guard target.terminalID != current.source.terminalID else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard let runtime = try readRuntime(hostID: target.host.hostID) else {
                    throw HostLifecycleIssue.invalidRuntime
                }
                guard runtime.key == upgrade.plan.target else { throw HostLifecycleIssue.wrongOwner }
            }
            guard Self.allowedTransition(from: current.phase, to: status.phase) else {
                throw HostLifecycleIssue.unsupported
            }
            if Self.requiresSourceEnd(status.phase), try readSourceEnd(status.id) == nil {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            // A durable admission makes the source-end uncertainty sticky. The
            // only allowed successor is the one admitted owner call joining its
            // receipt; a failed/reopenable phase would authorize a second
            // destructive request before the first can no longer arrive.
            if current.phase == .endingSource, status.phase == .failed,
               try readSourceEnd(status.id) == nil,
               try readSourceEndAdmission(status.id) != nil {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            try writeUpgrade(UpgradeRow(plan: upgrade.plan, status: status))
            if current.phase == .prepared, status.phase == .failed || status.phase == .cancelled {
                guard let operation = try readOperation(id: status.id) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                if operation.counted, operation.state == .pending {
                    try execute("UPDATE operations SET counted = 0, state = 'ended', ownership = 0 WHERE id = ?",
                                [.text(status.id.uuidString)])
                } else {
                    try execute("UPDATE operations SET ownership = 0 WHERE id = ?", [.text(status.id.uuidString)])
                }
            }
        }
    }

    // MARK: - Lifecycle handoff

    func upgradePlan(_ id: UUID) throws -> HostUpgradePlan? {
        try readTransaction { try readUpgrade(id)?.plan }
    }

    /// Diagnostics for durable upgrades even when their owner cannot publish a
    /// catalogue row. Recovery-only operations without an upgrade row are not included.
    func retainedUpgrades() throws -> [(recordID: SessionRecordID, status: HostUpgradeStatus)] {
        try readTransaction {
            let upgrades = try rows("SELECT id, record_id, plan, status FROM upgrades ORDER BY id") { statement in
                let id = try uuid(statement, 0)
                let recordID = SessionRecordID(try uuid(statement, 1))
                let row = try decodeUpgrade(id, plan: data(statement, 2), status: data(statement, 3))
                guard row.plan.route.recordID == recordID else { throw HostLifecycleIssue.incompatibleSchema }
                return (recordID: recordID, status: row.status)
            }
            return upgrades.filter { $0.status.phase != .cancelled && $0.status.phase != .committed }
        }
    }

    /// Narrow durable lookup for reopening a record's retained replacement. A
    /// cancelled pre-effect plan is not authority and is returned only when no
    /// pending/failed/committed operation exists. The newest non-cancelled row
    /// wins because a later cancelled attempt cannot erase an earlier retained
    /// operation's source-end or target outcome.
    public func retainedUpgrade(recordID: SessionRecordID) throws
        -> (plan: HostUpgradePlan, status: HostUpgradeStatus)? {
        try readTransaction {
            let ids = try rows(
                "SELECT id FROM upgrades WHERE record_id = ? ORDER BY rowid DESC",
                [.text(recordID.rawValue.uuidString)]
            ) { statement in
                UUID(uuidString: try text(statement, 0))
            }
            var cancelled: UpgradeRow?
            for id in ids {
                guard let id, let row = try readUpgrade(id) else { continue }
                if row.status.phase != .cancelled {
                    return (row.plan, row.status)
                }
                if cancelled == nil { cancelled = row }
            }
            guard let cancelled else { return nil }
            return (cancelled.plan, cancelled.status)
        }
    }

    func recoveryReview(_ id: UUID) throws -> HostRecoveryReview? {
        try readTransaction { try readReview(id) }
    }

    func lifecycleStatus(_ id: UUID) throws -> HostUpgradeStatus? {
        try readTransaction { try readLifecycleStatus(id) }
    }

    func retryValidation(_ id: UUID) throws -> RetryValidation? {
        try readTransaction { try readRetryValidation(id) }
    }

    func sourceEndAdmission(_ id: UUID) throws -> SourceEndAdmission? {
        try readTransaction { try readSourceEndAdmission(id) }
    }

    func targetOperation(_ id: UUID) throws -> TargetOperation? {
        try readTransaction {
            guard let operation = try readOperation(id: id) else { return nil }
            return try Self.targetOperation(operation)
        }
    }

    /// Any managed operation's owner-acknowledged outcome. Target upgrade and
    /// recovery rows use this just like a create, so an observed target exit can
    /// release the exact capacity slot after route commit.
    func operationOutcome(_ id: UUID) throws -> HostAllocationOutcome? {
        try readTransaction {
            guard let operation = try readOperation(id: id) else {
                throw HostLifecycleIssue.unavailable
            }
            return try Self.outcome(of: operation)
        }
    }

    /// Exact attempt evidence used by retained-history recovery. It is keyed by
    /// the route's record and terminal, so a client cannot choose an unrelated
    /// ended operation.
    func attemptState(recordID: SessionRecordID, terminalID: TerminalSessionID) throws
        -> AttemptState? {
        try readTransaction {
            guard let operation = try operationAt(recordID: recordID,
                                                  terminalID: terminalID.rawValue),
                  let id = UUID(uuidString: operation.id) else { return nil }
            return AttemptState(operationID: id, kind: operation.kind, state: operation.state,
                                outcome: try Self.outcome(of: operation))
        }
    }

    private static func outcome(of operation: OperationRow) throws -> HostAllocationOutcome? {
        if operation.state == .ended { return .ended }
        if operation.state == .unknown { return .unknown }
        guard operation.started, let terminalID = operation.terminalID,
              let terminal = UUID(uuidString: terminalID),
              let hostID = operation.outcomeHostID.flatMap(UUID.init(uuidString:)),
              let generation = operation.outcomeGeneration.flatMap(UUID.init(uuidString:)) else {
            return nil
        }
        return .started(HostedTerminalReference(
            host: HostReference(hostID: hostID, generation: generation),
            terminalID: TerminalSessionID(terminal)))
    }

    /// Pin the target attempt before any local process effect. The caller has
    /// already corroborated the authorization; this transaction rechecks the
    /// reviewed plan/review, route, source-end receipt, runtime and phase.
    func beginTargetImport(operationID: UUID, authorization: HostRecreateAuthorization,
                           target: HostedTerminalReference) throws {
        try transaction {
            guard let operation = try readOperation(id: operationID),
                  let recordID = UUID(uuidString: operation.recordID).map(SessionRecordID.init) else {
                throw HostLifecycleIssue.unavailable
            }
            let requestedBuild = try operation.build.map { try HostBuildKey(rawValue: $0) }
            guard let requestedBuild,
                  let targetRuntime = try readRuntime(hostID: target.host.hostID) else {
                throw HostLifecycleIssue.invalidRuntime
            }
            guard targetRuntime.key == requestedBuild,
                  targetRuntime.hostID == target.host.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard targetRuntime.phase == .active || targetRuntime.phase == .draining else {
                throw HostLifecycleIssue.invalidRuntime
            }
            let route = try readRoute(recordID)
            switch authorization {
            case .ended(let receipt):
                guard operation.kind == .upgrade else { throw HostLifecycleIssue.unsupported }
                guard let upgrade = try readUpgrade(operationID) else {
                    throw HostLifecycleIssue.unavailable
                }
                let plan = upgrade.plan
                guard receipt.operationID == operationID,
                      receipt.source == plan.route.current,
                      receipt.context == plan.context,
                      upgrade.status.source == receipt.source,
                      try readSourceEnd(operationID) == receipt else {
                    throw HostLifecycleIssue.staleReview
                }
                guard targetRuntime.key == plan.target else {
                    throw HostLifecycleIssue.wrongOwner
                }
                guard target.host.hostID == targetRuntime.hostID else {
                    throw HostLifecycleIssue.wrongOwner
                }
                try setImportedSurface(operationID: operationID, restoration: receipt.context.restoration)
                if operation.terminalID != nil {
                    guard operation.terminalID == target.terminalID.rawValue.uuidString,
                          operation.outcomeHostID == target.host.hostID.uuidString,
                          operation.outcomeGeneration == target.host.generation.uuidString else {
                        throw HostLifecycleIssue.wrongOwner
                    }
                    return
                }
                guard let current = route, current == plan.route else {
                    throw HostLifecycleIssue.staleReview
                }
                switch upgrade.status.phase {
                case .sourceEnded, .authorizedRecovery, .importingTarget:
                    break
                default:
                    throw upgrade.status.phase == .committed
                        ? HostLifecycleIssue.staleReview : HostLifecycleIssue.sourceEndUnconfirmed
                }
                guard target.terminalID != plan.route.current.terminalID,
                      !operation.started, !operation.committed,
                      operation.state == .pending else {
                    throw HostLifecycleIssue.targetOutcomeUnknown
                }
                let revision = try readDirectory().revision
                try execute("""
                    UPDATE operations
                    SET terminal_id = ?, build = ?, activation_revision = ?, state = 'live',
                        outcome_host_id = ?, outcome_generation = ?
                    WHERE id = ? AND terminal_id IS NULL
                    """, [
                        .text(target.terminalID.rawValue.uuidString),
                        .text(plan.target.rawValue),
                        .integer(try Self.integer(revision)),
                        .text(target.host.hostID.uuidString),
                        .text(target.host.generation.uuidString),
                        .text(operationID.uuidString),
                    ])
                guard let updated = try readOperation(id: operationID),
                      updated.terminalID == target.terminalID.rawValue.uuidString,
                      updated.state == .live else {
                    throw HostLifecycleIssue.wrongOwner
                }
                let status = HostUpgradeStatus(id: operationID, phase: .startingTarget,
                                               source: upgrade.status.source, target: target,
                                               issue: nil)
                try writeUpgrade(UpgradeRow(plan: plan, status: status))
            case .reviewedRecovery(let review):
                guard operation.kind == .recovery else { throw HostLifecycleIssue.unsupported }
                guard try readReview(operationID) == review else {
                    throw HostLifecycleIssue.wrongOwner
                }
                try setImportedSurface(operationID: operationID, restoration: review.context.restoration)
                guard let current = route, current == review.route,
                      review.observedOwner == current.current.host,
                      review.context.recordID == recordID else {
                    throw HostLifecycleIssue.staleReview
                }
                guard try readAttemptEndIntent(
                    terminalID: current.current.terminalID) == nil else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                // A `.reviewedRecovery` import may only pin a target when the
                // exact original attempt no longer carries an unresolved
                // maintenance admission. This covers both the first pin and the
                // duplicate-return path above, because it runs before either.
                guard try unresolvedAdmissionExists(for: current.current) == false else {
                    throw HostLifecycleIssue.cleanupIncomplete
                }
                // The recipient was pinned when this operation was admitted. It
                // must be the exact runtime/host, not whichever runtime happens to
                // be active when the import first arrives.
                guard operation.outcomeHostID == target.host.hostID.uuidString,
                      targetRuntime.key == requestedBuild,
                      targetRuntime.hostID == target.host.hostID,
                      target.terminalID != current.current.terminalID,
                      let sourceRuntime = try readRuntime(hostID: current.current.host.hostID) else {
                    throw HostLifecycleIssue.wrongOwner
                }
                if target.host.hostID == current.current.host.hostID {
                    guard targetRuntime.key == sourceRuntime.key else {
                        throw HostLifecycleIssue.wrongOwner
                    }
                    // A confirmed interruption on the same build requires a new
                    // executing generation. An ended attempt may be recreated on
                    // the still-active generation that owns its history.
                    if review.reason == .interrupted {
                        guard target.host.generation != current.current.host.generation else {
                            throw HostLifecycleIssue.wrongOwner
                        }
                    }
                } else {
                    guard targetRuntime.key != sourceRuntime.key else {
                        throw HostLifecycleIssue.wrongOwner
                    }
                }
                if operation.terminalID != nil {
                    guard operation.terminalID == target.terminalID.rawValue.uuidString,
                          operation.outcomeHostID == target.host.hostID.uuidString,
                          operation.outcomeGeneration == target.host.generation.uuidString else {
                        throw HostLifecycleIssue.wrongOwner
                    }
                    return
                }
                guard !operation.started, !operation.committed,
                      operation.state == .pending else {
                    throw HostLifecycleIssue.targetOutcomeUnknown
                }
                let revision = try readDirectory().revision
                try execute("""
                    UPDATE operations
                    SET terminal_id = ?, build = ?, activation_revision = ?, state = 'live',
                        outcome_host_id = ?, outcome_generation = ?
                    WHERE id = ? AND terminal_id IS NULL
                    """, [
                        .text(target.terminalID.rawValue.uuidString),
                        .text(targetRuntime.key.rawValue),
                        .integer(try Self.integer(revision)),
                        .text(target.host.hostID.uuidString),
                        .text(target.host.generation.uuidString),
                        .text(operationID.uuidString),
                    ])
                guard let updated = try readOperation(id: operationID),
                      updated.terminalID == target.terminalID.rawValue.uuidString,
                      updated.state == .live else {
                    throw HostLifecycleIssue.wrongOwner
                }
            }
        }
    }

    private func readLifecycleStatus(_ id: UUID) throws -> HostUpgradeStatus? {
        if let upgrade = try readUpgrade(id) { return upgrade.status }
        guard let operation = try readOperation(id: id), operation.kind == .recovery,
              let review = try readReview(id) else { return nil }
        let target: HostedTerminalReference?
        if let terminalText = operation.terminalID, let terminal = UUID(uuidString: terminalText),
           let hostID = operation.outcomeHostID.flatMap(UUID.init(uuidString:)),
           let generation = operation.outcomeGeneration.flatMap(UUID.init(uuidString:)) {
            target = HostedTerminalReference(
                host: HostReference(hostID: hostID, generation: generation),
                terminalID: TerminalSessionID(terminal))
        } else {
            target = nil
        }
        let source = review.route.current
        if let target, let route = try readRoute(review.route.recordID),
           route.current == target {
            return HostUpgradeStatus(id: id, phase: .committed, source: source,
                                     target: target, issue: nil)
        }
        if operation.state == .unknown {
            return HostUpgradeStatus(id: id, phase: .failed, source: source,
                                     target: target, issue: .targetOutcomeUnknown)
        }
        if operation.state == .ended {
            return HostUpgradeStatus(id: id, phase: .failed, source: source,
                                     target: target, issue: .cleanupIncomplete)
        }
        if operation.started || target != nil {
            return HostUpgradeStatus(id: id, phase: .startingTarget, source: source,
                                     target: target, issue: nil)
        }
        return HostUpgradeStatus(id: id, phase: .authorizedRecovery, source: source,
                                 target: nil, issue: nil)
    }

    static func targetOperation(_ operation: OperationRow) throws -> TargetOperation {
        guard let id = UUID(uuidString: operation.id),
              let recordID = UUID(uuidString: operation.recordID).map(SessionRecordID.init) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        let terminalID = try operation.terminalID.map {
            guard let value = UUID(uuidString: $0) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return TerminalSessionID(value)
        }
        let build: HostBuildKey?
        if let text = operation.build {
            guard let value = try? HostBuildKey(rawValue: text) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            build = value
        } else {
            build = nil
        }
        let pinned: HostedTerminalReference?
        if let terminalID,
           let hostID = operation.outcomeHostID.flatMap(UUID.init(uuidString:)),
           let generation = operation.outcomeGeneration.flatMap(UUID.init(uuidString:)) {
            pinned = HostedTerminalReference(
                host: HostReference(hostID: hostID, generation: generation),
                terminalID: terminalID)
        } else {
            pinned = nil
        }
        return TargetOperation(
            id: id, kind: operation.kind, recordID: recordID,
            ownership: operation.ownership, state: operation.state,
            counted: operation.counted, started: operation.started,
            committed: operation.committed, terminalID: terminalID, build: build,
            pinnedTarget: pinned,
            outcome: operation.started ? pinned : nil)
    }

    // MARK: - Retirement

    /// Retry an already-gated retirement without resurrecting the runtime or
    /// re-running its capacity fence. A different intent is never substituted.
    func beginOrResumeRetirement(_ host: HostReference, expectedRevision: UInt64) throws {
        try transaction {
            _ = try Self.integer(expectedRevision)
            let directory = try readDirectory()
            guard directory.revision == expectedRevision else {
                throw HostLifecycleIssue.staleReview
            }
            guard let runtime = try readRuntime(hostID: host.hostID) else {
                throw HostLifecycleIssue.unavailable
            }
            try requireRetirable(runtime, directory: directory)
            if let existing = try readRetirementRow(host.hostID) {
                guard existing.intent == host, existing.receipt == nil,
                      runtime.phase == .retiring else {
                    throw HostLifecycleIssue.unavailable
                }
                return
            }
            guard runtime.phase == .draining || runtime.phase == .ready else {
                throw HostLifecycleIssue.wrongOwner
            }
            try beginRetirementLocked(host: host, runtime: runtime, directory: directory)
        }
    }

    public func beginRetirement(_ host: HostReference, expectedRevision: UInt64) throws {
        try transaction {
            _ = try Self.integer(expectedRevision)
            let directory = try readDirectory()
            guard directory.revision == expectedRevision else { throw HostLifecycleIssue.staleReview }
            guard let runtime = try readRuntime(hostID: host.hostID) else {
                throw HostLifecycleIssue.unavailable
            }
            try requireRetirable(runtime, directory: directory)
            guard runtime.phase == .draining || runtime.phase == .ready else {
                throw HostLifecycleIssue.wrongOwner
            }
            if try readRetirementRow(host.hostID) != nil {
                throw HostLifecycleIssue.wrongOwner
            }
            try beginRetirementLocked(host: host, runtime: runtime, directory: directory)
        }
    }

    /// Active/default ownership and the current reviewed/claimed update target
    /// are separate exclusions. Both are re-read inside the admission/resumption
    /// transaction before any retirement row or phase change exists.
    private func requireRetirable(_ runtime: HostRuntimeRecord,
                                  directory: DirectoryRow) throws {
        guard directory.active != runtime.key else {
            throw HostLifecycleIssue.wrongOwner
        }
        guard try selectedMaintenanceTargetLocked() != runtime.key else {
            throw HostLifecycleIssue.cleanupIncomplete
        }
    }

    private func beginRetirementLocked(host: HostReference, runtime: HostRuntimeRecord,
                                       directory: DirectoryRow) throws {
        guard try countedAllocations(build: runtime.key) == 0 else {
            throw HostLifecycleIssue.wrongOwner
        }
        guard try activeOperations(routedTo: host.hostID) == 0 else {
            throw HostLifecycleIssue.wrongOwner
        }
        let revision = try Self.increment(directory.revision)
        try execute("INSERT INTO retirements(host_id, intended_revision, intent, receipt) VALUES(?, ?, ?, NULL)", [
            .text(host.hostID.uuidString),
            .integer(try Self.integer(revision)),
            .data(try Self.encode(host)),
        ])
        try execute("UPDATE runtimes SET phase = 'retiring' WHERE key = ?", [.text(runtime.key.rawValue)])
        try execute("UPDATE directory SET revision = ? WHERE id = 1",
                    [.integer(try Self.integer(revision))])
    }

    /// Persist the retirement decision before any real teardown. A lost transport
    /// reply can then query this exact receipt instead of inferring a stop from a
    /// disconnected socket.
    public func recordRetirementReceipt(_ receipt: HostRetirementReceipt) throws {
        try transaction {
            guard let existing = try readRetirementRow(receipt.host.hostID) else {
                throw HostLifecycleIssue.unavailable
            }
            guard existing.intent == receipt.host else { throw HostLifecycleIssue.wrongOwner }
            if let saved = existing.receipt {
                guard saved == receipt else { throw HostLifecycleIssue.staleReview }
                return
            }
            _ = try Self.integer(receipt.directoryRevision)
            let directory = try readDirectory()
            guard directory.revision == receipt.directoryRevision else {
                throw HostLifecycleIssue.staleReview
            }
            guard let runtime = try readRuntime(hostID: receipt.host.hostID),
                  runtime.phase == .retiring else {
                throw HostLifecycleIssue.unavailable
            }
            guard try countedAllocations(build: runtime.key) == 0,
                  try activeOperations(routedTo: receipt.host.hostID) == 0 else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            try execute("UPDATE retirements SET receipt = ? WHERE host_id = ?", [
                .data(try Self.encode(receipt)),
                .text(receipt.host.hostID.uuidString),
            ])
        }
    }

    public func finishRetirement(_ receipt: HostRetirementReceipt) throws {
        try transaction {
            guard let existing = try readRetirementRow(receipt.host.hostID) else {
                throw HostLifecycleIssue.unavailable
            }
            guard existing.intent == receipt.host else { throw HostLifecycleIssue.wrongOwner }
            if let saved = existing.receipt, saved != receipt {
                throw HostLifecycleIssue.staleReview
            }
            _ = try Self.integer(receipt.directoryRevision)
            let directory = try readDirectory()
            guard let runtime = try readRuntime(hostID: receipt.host.hostID) else {
                throw HostLifecycleIssue.unavailable
            }
            if runtime.phase == .retired {
                guard existing.receipt == receipt else { throw HostLifecycleIssue.staleReview }
                return
            }
            guard runtime.phase == .retiring else { throw HostLifecycleIssue.unavailable }
            if existing.receipt == nil {
                guard directory.revision == receipt.directoryRevision else {
                    throw HostLifecycleIssue.staleReview
                }
            }
            guard try countedAllocations(build: runtime.key) == 0,
                  try activeOperations(routedTo: receipt.host.hostID) == 0 else {
                throw HostLifecycleIssue.cleanupIncomplete
            }
            let revision = try Self.increment(directory.revision)
            try execute("UPDATE runtimes SET phase = 'retired' WHERE key = ?", [.text(runtime.key.rawValue)])
            try execute("UPDATE retirements SET receipt = ? WHERE host_id = ?", [
                .data(try Self.encode(receipt)),
                .text(receipt.host.hostID.uuidString),
            ])
            try execute("UPDATE directory SET revision = ? WHERE id = 1",
                        [.integer(try Self.integer(revision))])
        }
    }

    /// Restore a retired bundled runtime after an earlier reconnect retired it
    /// while no owner was active. This is deliberately narrower than
    /// `register`: only a retired row of the same immutable identity is
    /// eligible, no owner may be active, and a completed adoption must prove the
    /// legacy source is closed. The immutable adoption target is not required:
    /// the current bundled publication may already be a newer build.
    ///
    /// The caller holds the retired owner's original instance lock, which is
    /// the same lock the guarded unregister/delete sequence acquires. It is
    /// revalidated immediately before the writes so an in-flight retirement
    /// cannot delete this bundle between the caller's check and this
    /// transaction. The stale executing generation is cleared: activation must
    /// observe a generation published by the restarted runtime, never the
    /// retired one. The stale receipt is removed with the phase change so a
    /// later ordinary retirement can be admitted.
    package func restoreRetiredBundledRuntime(
        _ runtime: HostRuntimeRecord,
        lock ownership: HostServiceOwnership,
        expectedRevision: UInt64
    ) throws -> HostRuntimeRecord {
        try transaction {
            try ownership.validateOriginalIdentity()
            _ = try Self.integer(expectedRevision)
            let directory = try readDirectory()
            guard directory.revision == expectedRevision else {
                throw HostLifecycleIssue.staleReview
            }
            guard directory.active == nil, directory.maintenanceID == nil else {
                throw HostLifecycleIssue.invalidRuntime
            }
            // A claimed review protects its own target. A retired target is an
            // inconsistent protection set and refuses the restore; it is never
            // revived to launder that review.
            guard try selectedMaintenanceTargetLocked() != runtime.key else {
                throw HostLifecycleIssue.invalidRuntime
            }
            guard let adoption = try readLegacyAdoption(),
                  adoption.phase == .adopted,
                  let existing = try readRuntime(key: runtime.key),
                  existing.hostID == runtime.hostID,
                  existing.namespace == runtime.namespace,
                  existing.bundleRelativePath == runtime.bundleRelativePath,
                  existing.phase == .retired else {
                throw HostLifecycleIssue.invalidRuntime
            }
            try ownership.validateOriginalIdentity()
            let revision = try Self.increment(directory.revision)
            try execute("DELETE FROM retirements WHERE host_id = ?",
                        [.text(existing.hostID.uuidString)])
            try execute(
                "UPDATE runtimes SET phase = 'ready', executing_generation = NULL WHERE key = ?",
                [.text(existing.key.rawValue)])
            try execute("UPDATE directory SET revision = ? WHERE id = 1",
                        [.integer(try Self.integer(revision))])
            return HostRuntimeRecord(
                key: existing.key, hostID: existing.hostID, namespace: existing.namespace,
                bundleRelativePath: existing.bundleRelativePath, phase: .ready)
        }
    }

    // MARK: - Reviewed full update

    public func retirementReceipts() throws -> [HostRetirementReceipt] {
        try readTransaction {
            try rows("SELECT receipt FROM retirements WHERE receipt IS NOT NULL", []) {
                try decode(HostRetirementReceipt.self, from: data($0, 0))
            }
        }
    }

    func readAllOperations() throws -> [OperationRow] {
        try rows("""
            SELECT id, record_id, kind, ownership, state, counted, started, terminal_id, build,
                   activation_revision, outcome_host_id, outcome_generation, committed
            FROM operations ORDER BY id
            """, [], operationRow)
    }

    // MARK: - Internal records

    func readDirectory() throws -> DirectoryRow {
        let fetched = try row(
            "SELECT revision, active_key, maintenance_id, selection_channel FROM directory WHERE id = 1",
            []
        ) { statement in
            let revision: UInt64 = try Self.unsigned(integer(statement, 0))
            let activeText = try optionalText(statement, 1)
            let active: HostBuildKey?
            if let activeText {
                guard let key = try? HostBuildKey(rawValue: activeText) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                active = key
            } else {
                active = nil
            }
            let maintenanceText = try optionalText(statement, 2)
            let maintenanceID: UUID?
            if let maintenanceText {
                guard let identifier = UUID(uuidString: maintenanceText) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                maintenanceID = identifier
            } else {
                maintenanceID = nil
            }
            return DirectoryRow(revision: revision, active: active,
                                selectionChannel: try optionalText(statement, 3),
                                maintenanceID: maintenanceID)
        }
        guard let row = fetched else { throw HostLifecycleIssue.incompatibleSchema }
        return row
    }

    func readRuntime(key: HostBuildKey) throws -> HostRuntimeRecord? {
        try readRuntime(whereClause: "key = ?", binding: .text(key.rawValue))
    }

    func readRuntime(hostID: UUID) throws -> HostRuntimeRecord? {
        try readRuntime(whereClause: "host_id = ?", binding: .text(hostID.uuidString))
    }

    private func readRuntime(whereClause: String, binding: Binding) throws -> HostRuntimeRecord? {
        try row("""
            SELECT key, host_id, namespace, bundle_relative_path, phase
            FROM runtimes WHERE \(whereClause)
            """, [binding]) { statement in
            guard let key = try? HostBuildKey(rawValue: try text(statement, 0)),
                  let hostID = UUID(uuidString: try text(statement, 1)),
                  let phase = HostRuntimePhase(rawValue: try text(statement, 4)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return HostRuntimeRecord(key: key, hostID: hostID, namespace: try text(statement, 2),
                                     bundleRelativePath: try text(statement, 3), phase: phase)
        }
    }

    func readHighest(channel: String) throws -> HostDistributionOrder? {
        try row("""
            SELECT channel, major, minor, patch, build
            FROM distribution_orders WHERE channel = ?
            """, [.text(channel)]) { statement in
            HostDistributionOrder(
                channel: try text(statement, 0),
                major: try Self.unsigned(integer(statement, 1)),
                minor: try Self.unsigned(integer(statement, 2)),
                patch: try Self.unsigned(integer(statement, 3)),
                build: try Self.unsigned(integer(statement, 4))
            )
        }
    }

    func writeHighest(_ order: HostDistributionOrder, key: HostBuildKey) throws {
        try execute("""
            INSERT INTO distribution_orders(channel, major, minor, patch, build, key)
            VALUES(?, ?, ?, ?, ?, ?)
            ON CONFLICT(channel) DO UPDATE SET
                major = excluded.major,
                minor = excluded.minor,
                patch = excluded.patch,
                build = excluded.build,
                key = excluded.key
            """, [
                .text(order.channel),
                .integer(try Self.integer(order.major)),
                .integer(try Self.integer(order.minor)),
                .integer(try Self.integer(order.patch)),
                .integer(try Self.integer(order.build)),
                .text(key.rawValue),
            ])
    }

    func readRoute(_ record: SessionRecordID) throws -> HostRecordRoute? {
        try row("""
            SELECT host_id, generation, terminal_id, revision
            FROM routes WHERE record_id = ?
            """, [.text(record.rawValue.uuidString)]) { statement in
            HostRecordRoute(
                recordID: record,
                current: HostedTerminalReference(
                    host: HostReference(
                        hostID: try uuid(statement, 0),
                        generation: try uuid(statement, 1)
                    ),
                    terminalID: TerminalSessionID(try uuid(statement, 2))
                ),
                revision: try Self.unsigned(integer(statement, 3))
            )
        }
    }

    func readUpgrade(_ id: UUID) throws -> UpgradeRow? {
        try row("SELECT plan, status FROM upgrades WHERE id = ?",
                [.text(id.uuidString)]) { statement in
            try decodeUpgrade(id, plan: data(statement, 0), status: data(statement, 1))
        }
    }

    private func decodeUpgrade(_ id: UUID, plan planData: Data, status statusData: Data) throws -> UpgradeRow {
        let plan = try decode(HostUpgradePlan.self, from: planData)
        let status = try decode(HostUpgradeStatus.self, from: statusData)
        guard plan.id == id, status.id == id, status.source == plan.route.current else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        return UpgradeRow(plan: plan, status: status)
    }

    func writeUpgrade(_ upgrade: UpgradeRow) throws {
        try execute("""
            INSERT INTO upgrades(id, record_id, plan, status)
            VALUES(?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET plan = excluded.plan, status = excluded.status
            """, [
                .text(upgrade.plan.id.uuidString),
                .text(upgrade.plan.route.recordID.rawValue.uuidString),
                .data(try Self.encode(upgrade.plan)),
                .data(try Self.encode(upgrade.status)),
            ])
    }

    func readRetryValidation(_ id: UUID) throws -> RetryValidation? {
        try row("SELECT token, state FROM retry_validations WHERE operation_id = ?",
                [.text(id.uuidString)]) { statement in
            guard let token = UUID(uuidString: try text(statement, 0)),
                  let state = RetryValidation.State(rawValue: try text(statement, 1)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return RetryValidation(token: token, state: state)
        }
    }

    private func readSourceEndAdmission(_ id: UUID) throws -> SourceEndAdmission? {
        try row("""
            SELECT token, record_id, host_id, generation, terminal_id, context_revision
            FROM source_end_admissions WHERE operation_id = ?
            """, [.text(id.uuidString)]) { statement in
            SourceEndAdmission(
                token: try uuid(statement, 0),
                recordID: SessionRecordID(try uuid(statement, 1)),
                host: HostReference(hostID: try uuid(statement, 2),
                                    generation: try uuid(statement, 3)),
                terminalID: TerminalSessionID(try uuid(statement, 4)),
                contextRevision: try Self.unsigned(integer(statement, 5)))
        }
    }

    private func writeRetryValidation(_ id: UUID, token: UUID,
                                      state: RetryValidation.State) throws {
        try execute("""
            UPDATE retry_validations SET state = ?
            WHERE operation_id = ? AND token = ?
            """, [
                .text(state.rawValue),
                .text(id.uuidString),
                .text(token.uuidString),
            ])
    }

    func readSourceEnd(_ operationID: UUID) throws -> HostSourceEndReceipt? {
        try row("SELECT receipt FROM source_ends WHERE operation_id = ?",
                [.text(operationID.uuidString)]) { statement in
            let receipt = try decode(HostSourceEndReceipt.self, from: data(statement, 0))
            guard receipt.operationID == operationID else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return receipt
        }
    }

    func readReview(_ id: UUID) throws -> HostRecoveryReview? {
        try row("SELECT review FROM reviews WHERE id = ?",
                [.text(id.uuidString)]) { statement in
            let review = try decode(HostRecoveryReview.self, from: data(statement, 0))
            guard review.id == id else { throw HostLifecycleIssue.incompatibleSchema }
            return review
        }
    }

    func readOperation(id: UUID) throws -> OperationRow? {
        try readOperation(whereClause: "id = ?", binding: .text(id.uuidString))
    }

    func operationAt(recordID: SessionRecordID, terminalID: UUID) throws -> OperationRow? {
        try readOperation(whereClause: "record_id = ? AND terminal_id = ?", bindings: [
            .text(recordID.rawValue.uuidString), .text(terminalID.uuidString),
        ])
    }

    func operationWithTerminal(_ terminalID: String) throws -> OperationRow? {
        try readOperation(whereClause: "terminal_id = ?", binding: .text(terminalID))
    }

    private func readOperation(whereClause: String, binding: Binding) throws -> OperationRow? {
        try readOperation(whereClause: whereClause, bindings: [binding])
    }

    private func readOperation(whereClause: String, bindings: [Binding]) throws -> OperationRow? {
        try row("""
            SELECT id, record_id, kind, ownership, state, counted, started, terminal_id, build,
                   activation_revision, outcome_host_id, outcome_generation, committed
            FROM operations WHERE \(whereClause)
            """, bindings, operationRow)
    }

    func operationRow(_ statement: OpaquePointer) throws -> OperationRow {
        guard let kind = OperationKind(rawValue: try text(statement, 2)),
              supportsSurfaceLifecycle || kind != .surfaceReplacement,
              let state = AllocationState(rawValue: try text(statement, 4)) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        let activation = try optionalInteger(statement, 9)
        return OperationRow(
            id: try text(statement, 0),
            recordID: try text(statement, 1),
            kind: kind,
            ownership: try integer(statement, 3) != 0,
            state: state,
            counted: try integer(statement, 5) != 0,
            started: try integer(statement, 6) != 0,
            terminalID: try optionalText(statement, 7),
            build: try optionalText(statement, 8),
            activationRevision: try activation.map { try Self.unsigned($0) },
            outcomeHostID: try optionalText(statement, 10),
            outcomeGeneration: try optionalText(statement, 11),
            committed: try integer(statement, 12) != 0
        )
    }

    func liveAllocationExists(recordID: SessionRecordID) throws -> Bool {
        try scalar("""
            SELECT count(*) FROM operations
            WHERE record_id = ? AND state IN ('pending', 'live', 'unknown', 'sourceEnded')
            """, [.text(recordID.rawValue.uuidString)]) > 0
    }

    func activeOperationExists(recordID: SessionRecordID) throws -> Bool {
        try scalar("SELECT count(*) FROM operations WHERE record_id = ? AND ownership = 1",
                   [.text(recordID.rawValue.uuidString)]) > 0
    }

    func otherActiveOperationExists(recordID: SessionRecordID, excluding id: UUID) throws -> Bool {
        try scalar("SELECT count(*) FROM operations WHERE record_id = ? AND ownership = 1 AND id <> ?",
                   [.text(recordID.rawValue.uuidString), .text(id.uuidString)]) > 0
    }

    func readCountedAllocation(recordID: SessionRecordID, terminalID: String) throws -> OperationRow? {
        guard let terminal = UUID(uuidString: terminalID) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        guard let operation = try operationAt(recordID: recordID, terminalID: terminal) else {
            return nil
        }
        return operation.counted && operation.state != .ended ? operation : nil
    }

    // MARK: - One-time legacy adoption

    public func legacyAdoption() throws -> LegacyAdoptionRow? {
        try readTransaction { try readLegacyAdoptionRow() }
    }

    /// One atomic read of the durable managed origin. Callers decide selection
    /// from this value before resolving any pre-managed endpoint, so a damaged
    /// legacy lock cannot block an authenticated managed owner.
    public func managedOrigin() throws -> ManagedOrigin {
        try readTransaction {
            let adoption = try readLegacyAdoptionRow()
            return ManagedOrigin(
                isCleanBootstrap: supportsSurfaceLifecycle && adoption == nil,
                adoption: adoption)
        }
    }

    private func readLegacyAdoptionRow() throws -> LegacyAdoptionRow? {
        try row("""
            SELECT adoption_id, phase, target_key, source_host_id, source_record_count,
                   archive_path, archive_sha256, archive_size
            FROM legacy_adoption WHERE id = 1
            """, []) { statement in
            guard let id = UUID(uuidString: try text(statement, 0)),
                  let phase = LegacyAdoptionPhase(rawValue: try text(statement, 1)),
                  let target = try? HostBuildKey(rawValue: try text(statement, 2)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let sourceHost: UUID?
            if let value = try optionalText(statement, 3) {
                guard let parsed = UUID(uuidString: value) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                sourceHost = parsed
            } else {
                sourceHost = nil
            }
            let rawCount: Int64 = try integer(statement, 4)
            let count: UInt = try Self.unsigned(rawCount)
            guard count <= UInt(Int.max) else { throw HostLifecycleIssue.incompatibleSchema }
            let archiveSize = try optionalInteger(statement, 7)
            guard archiveSize.map({ $0 >= 0 }) ?? true else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return LegacyAdoptionRow(
                id: id, phase: phase, target: target, sourceHostID: sourceHost,
                sourceRecordCount: Int(count),
                archiveRelativePath: try optionalText(statement, 5),
                archiveSHA256: try optionalText(statement, 6),
                archiveSize: archiveSize)
        }
    }

    /// Persist the decision and allocation gate before any archive/import effect.
    /// A different adoption or a directory that already has managed work is never
    /// merged into the legacy source.
    func beginLegacyAdoption(id: UUID, target: HostRuntimeRecord,
                             sourceHostID: UUID?, sourceRecordCount: Int) throws -> LegacyAdoptionRow {
        try transaction {
            guard sourceRecordCount >= 0, sourceRecordCount <= Int.max else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let directory = try readDirectory()
            if let existing = try readLegacyAdoption() {
                guard existing.id == id, existing.target == target.key else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return existing
            }
            guard directory.maintenanceID == nil else { throw HostLifecycleIssue.unavailable }
            guard directory.active == nil || directory.active == target.key else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard try scalar("SELECT count(*) FROM operations") == 0 else {
                throw HostLifecycleIssue.wrongOwner
            }
            // The target catalogue must be empty for the legacy import. A stale
            // route without a record would otherwise become imported authority.
            guard try scalar("SELECT count(*) FROM routes") == 0 else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard let registered = try readRuntime(key: target.key),
                  registered.hostID == target.hostID,
                  registered.namespace == target.namespace,
                  registered.phase != .retired, registered.phase != .retiring else {
                throw HostLifecycleIssue.invalidRuntime
            }
            let sourceBinding: Binding
            if let sourceHostID {
                sourceBinding = .text(sourceHostID.uuidString)
            } else {
                sourceBinding = .null
            }
            let updated = Date().timeIntervalSince1970
            try execute("""
                INSERT INTO legacy_adoption(
                    id, adoption_id, phase, target_key, source_host_id,
                    source_record_count, archive_path, archive_sha256, archive_size, updated)
                VALUES(1, ?, 'prepared', ?, ?, ?, NULL, NULL, NULL, ?)
                """, [
                    .text(id.uuidString), .text(target.key.rawValue),
                    sourceBinding,
                    .integer(Int64(sourceRecordCount)),
                    .double(updated),
                ])
            let revision = try Self.increment(directory.revision)
            try execute("UPDATE directory SET revision = ?, maintenance_id = ? WHERE id = 1",
                        [.integer(try Self.integer(revision)), .text(id.uuidString)])
            return LegacyAdoptionRow(
                id: id, phase: .prepared, target: target.key,
                sourceHostID: sourceHostID, sourceRecordCount: sourceRecordCount,
                archiveRelativePath: nil, archiveSHA256: nil, archiveSize: nil)
        }
    }

    /// Record a completed consistent archive. The same values are idempotent;
    /// changed bytes or a different phase are never accepted.
    func recordLegacyArchive(id: UUID, relativePath: String?, sha256: String?,
                             size: Int64?, sourceHostID: UUID?, recordCount: Int) throws
        -> LegacyAdoptionRow {
        try transaction {
            guard let row = try readLegacyAdoption(), row.id == id else {
                throw HostLifecycleIssue.unavailable
            }
            guard recordCount >= 0, sourceHostID == row.sourceHostID,
                  recordCount == row.sourceRecordCount else {
                throw HostLifecycleIssue.staleReview
            }
            switch row.phase {
            case .prepared:
                try execute("""
                    UPDATE legacy_adoption
                    SET phase = 'archived', archive_path = ?, archive_sha256 = ?,
                        archive_size = ?, updated = ?
                    WHERE id = 1 AND adoption_id = ?
                    """, [
                        Self.binding(relativePath), Self.binding(sha256),
                        Self.binding(size), .double(Date().timeIntervalSince1970),
                        .text(id.uuidString),
                    ])
                return LegacyAdoptionRow(
                    id: row.id, phase: .archived, target: row.target,
                    sourceHostID: row.sourceHostID, sourceRecordCount: row.sourceRecordCount,
                    archiveRelativePath: relativePath, archiveSHA256: sha256, archiveSize: size)
            case .archived, .sentinelPublished, .imported, .adopted:
                guard row.archiveRelativePath == relativePath,
                      row.archiveSHA256 == sha256, row.archiveSize == size else {
                    throw HostLifecycleIssue.staleReview
                }
                return row
            }
        }
    }

    func recordLegacySentinelPublished(id: UUID) throws -> LegacyAdoptionRow {
        try transaction {
            guard var row = try readLegacyAdoption(), row.id == id else {
                throw HostLifecycleIssue.unavailable
            }
            switch row.phase {
            case .prepared:
                throw HostLifecycleIssue.staleReview
            case .archived:
                try execute("""
                    UPDATE legacy_adoption SET phase = 'sentinelPublished', updated = ?
                    WHERE id = 1 AND adoption_id = ?
                    """, [.double(Date().timeIntervalSince1970), .text(id.uuidString)])
                row = LegacyAdoptionRow(
                    id: row.id, phase: .sentinelPublished, target: row.target,
                    sourceHostID: row.sourceHostID, sourceRecordCount: row.sourceRecordCount,
                    archiveRelativePath: row.archiveRelativePath,
                    archiveSHA256: row.archiveSHA256, archiveSize: row.archiveSize)
                return row
            case .sentinelPublished, .imported, .adopted:
                return row
            }
        }
    }

    func recordLegacyImported(id: UUID) throws -> LegacyAdoptionRow {
        try transaction {
            guard var row = try readLegacyAdoption(), row.id == id else {
                throw HostLifecycleIssue.unavailable
            }
            switch row.phase {
            case .prepared, .archived:
                throw HostLifecycleIssue.staleReview
            case .sentinelPublished:
                try execute("""
                    UPDATE legacy_adoption SET phase = 'imported', updated = ?
                    WHERE id = 1 AND adoption_id = ?
                    """, [.double(Date().timeIntervalSince1970), .text(id.uuidString)])
                row = LegacyAdoptionRow(
                    id: row.id, phase: .imported, target: row.target,
                    sourceHostID: row.sourceHostID, sourceRecordCount: row.sourceRecordCount,
                    archiveRelativePath: row.archiveRelativePath,
                    archiveSHA256: row.archiveSHA256, archiveSize: row.archiveSize)
                return row
            case .imported, .adopted:
                return row
            }
        }
    }

    /// Bind the imported records' historical directory authority. A route is
    /// routing/ownership identity, not a live allocation: this writes no
    /// operation, attempt, end receipt or cleanup proof.
    func bindLegacyRecordRoutes(id: UUID, target: HostRuntimeRecord,
                                routes: [HostRecordRoute]) throws {
        try transaction {
            guard let row = try readLegacyAdoption(), row.id == id else {
                throw HostLifecycleIssue.unavailable
            }
            if row.phase == .imported || row.phase == .adopted {
                try verifyLegacyRecordRoutes(row: row, target: target, routes: routes)
                return
            }
            guard row.phase == .sentinelPublished else {
                throw HostLifecycleIssue.staleReview
            }
            guard try readDirectory().maintenanceID == id else {
                throw HostLifecycleIssue.staleReview
            }
            guard row.target == target.key,
                  let registered = try readRuntime(key: target.key),
                  registered.hostID == target.hostID,
                  registered.namespace == target.namespace,
                  registered.phase != .retired, registered.phase != .retiring else {
                throw HostLifecycleIssue.invalidRuntime
            }
            let expected = try expectedLegacyRoutes(routes, target: target)
            guard expected.count == row.sourceRecordCount else {
                throw HostLifecycleIssue.staleReview
            }
            let existing = try readAllRoutes()
            if existing.isEmpty {
                for route in routes.sorted(by: { $0.recordID.rawValue.uuidString
                    < $1.recordID.rawValue.uuidString }) {
                    try execute("""
                        INSERT INTO routes(record_id, host_id, generation, terminal_id, revision)
                        VALUES(?, ?, ?, ?, ?)
                        """, [
                            .text(route.recordID.rawValue.uuidString),
                            .text(route.current.host.hostID.uuidString),
                            .text(route.current.host.generation.uuidString),
                            .text(route.current.terminalID.rawValue.uuidString),
                            .integer(try Self.integer(route.revision)),
                        ])
                }
            } else if existing != expected {
                throw HostLifecycleIssue.wrongOwner
            }
        }
    }

    func validateLegacyRecordRoutes(id: UUID, target: HostRuntimeRecord,
                                    routes: [HostRecordRoute]) throws {
        try readTransaction {
            guard let row = try readLegacyAdoption(), row.id == id else {
                throw HostLifecycleIssue.unavailable
            }
            guard row.phase == .imported || row.phase == .adopted else {
                throw HostLifecycleIssue.staleReview
            }
            if row.phase == .imported, try readDirectory().maintenanceID != id {
                throw HostLifecycleIssue.staleReview
            }
            try verifyLegacyRecordRoutes(row: row, target: target, routes: routes)
        }
    }

    private func verifyLegacyRecordRoutes(row: LegacyAdoptionRow,
                                          target: HostRuntimeRecord,
                                          routes: [HostRecordRoute]) throws {
        guard row.target == target.key else { throw HostLifecycleIssue.wrongOwner }
        let expected = try expectedLegacyRoutes(routes, target: target)
        guard expected.count == row.sourceRecordCount,
              try readAllRoutes() == expected else {
            throw HostLifecycleIssue.staleReview
        }
    }

    private func expectedLegacyRoutes(_ routes: [HostRecordRoute],
                                      target: HostRuntimeRecord) throws
        -> [SessionRecordID: HostRecordRoute] {
        var values: [SessionRecordID: HostRecordRoute] = [:]
        var terminals: Set<TerminalSessionID> = []
        for route in routes {
            guard route.revision == 1,
                  route.current.host.hostID == target.hostID,
                  values[route.recordID] == nil,
                  terminals.insert(route.current.terminalID).inserted else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            values[route.recordID] = route
        }
        return values
    }

    func readAllRoutes() throws -> [SessionRecordID: HostRecordRoute] {
        let routes = try rows("""
            SELECT record_id, host_id, generation, terminal_id, revision
            FROM routes ORDER BY record_id
            """, []) { statement in
            let recordID = SessionRecordID(try uuid(statement, 0))
            return HostRecordRoute(
                recordID: recordID,
                current: HostedTerminalReference(
                    host: HostReference(hostID: try uuid(statement, 1),
                                        generation: try uuid(statement, 2)),
                    terminalID: TerminalSessionID(try uuid(statement, 3))),
                revision: try Self.unsigned(integer(statement, 4)))
        }
        var values: [SessionRecordID: HostRecordRoute] = [:]
        for route in routes {
            guard values[route.recordID] == nil else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            values[route.recordID] = route
        }
        return values
    }

    /// Final marker and allocation-gate release are one transaction. The
    /// expected imported routes are compared in the same transaction so a
    /// conflicting directory row cannot be committed after validation.
    func commitLegacyAdoption(id: UUID,
                              expectedRoutes: [HostRecordRoute]) throws -> LegacyAdoptionRow {
        try transaction {
            guard var row = try readLegacyAdoption(), row.id == id else {
                throw HostLifecycleIssue.unavailable
            }
            if row.phase == .adopted { return row }
            guard row.phase == .imported else { throw HostLifecycleIssue.staleReview }
            guard let target = try readRuntime(key: row.target) else {
                throw HostLifecycleIssue.invalidRuntime
            }
            try verifyLegacyRecordRoutes(row: row, target: target, routes: expectedRoutes)
            let directory = try readDirectory()
            guard directory.maintenanceID == id else { throw HostLifecycleIssue.staleReview }
            let revision = try Self.increment(directory.revision)
            try execute("UPDATE legacy_adoption SET phase = 'adopted', updated = ? WHERE id = 1",
                        [.double(Date().timeIntervalSince1970)])
            try execute("UPDATE directory SET revision = ?, maintenance_id = NULL WHERE id = 1",
                        [.integer(try Self.integer(revision))])
            row = LegacyAdoptionRow(
                id: row.id, phase: .adopted, target: row.target,
                sourceHostID: row.sourceHostID, sourceRecordCount: row.sourceRecordCount,
                archiveRelativePath: row.archiveRelativePath,
                archiveSHA256: row.archiveSHA256, archiveSize: row.archiveSize)
            return row
        }
    }

    private static func binding(_ value: String?) -> Binding {
        value.map { .text($0) } ?? .null
    }

    private static func binding(_ value: Int64?) -> Binding {
        value.map { .integer($0) } ?? .null
    }

    func readLegacyAdoption() throws -> LegacyAdoptionRow? {
        try row("""
            SELECT adoption_id, phase, target_key, source_host_id, source_record_count,
                   archive_path, archive_sha256, archive_size
            FROM legacy_adoption WHERE id = 1
            """, []) { statement in
            guard let id = UUID(uuidString: try text(statement, 0)),
                  let phase = LegacyAdoptionPhase(rawValue: try text(statement, 1)),
                  let target = try? HostBuildKey(rawValue: try text(statement, 2)) else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            let sourceHost: UUID?
            if let value = try optionalText(statement, 3) {
                guard let parsed = UUID(uuidString: value) else {
                    throw HostLifecycleIssue.incompatibleSchema
                }
                sourceHost = parsed
            } else {
                sourceHost = nil
            }
            let rawCount: Int64 = try integer(statement, 4)
            let count: UInt = try Self.unsigned(rawCount)
            guard count <= UInt(Int.max) else { throw HostLifecycleIssue.incompatibleSchema }
            let archiveSize = try optionalInteger(statement, 7)
            guard archiveSize.map({ $0 >= 0 }) ?? true else {
                throw HostLifecycleIssue.incompatibleSchema
            }
            return LegacyAdoptionRow(
                id: id, phase: phase, target: target, sourceHostID: sourceHost,
                sourceRecordCount: Int(count),
                archiveRelativePath: try optionalText(statement, 5),
                archiveSHA256: try optionalText(statement, 6),
                archiveSize: archiveSize)
        }
    }
}

extension HostDirectoryStore {
    /// The owning upgrade/recovery reservation that shares `source`'s counted
    /// slot, if any. Only a pending, uncounted operation is a valid claimant.
    func capacityClaimant(recordID: String, source: OperationRow) throws -> OperationRow? {
        guard source.counted, let terminalID = source.terminalID,
              let recordUUID = UUID(uuidString: recordID) else { return nil }
        guard let owner = try readOperation(
            whereClause: "record_id = ? AND ownership = 1 AND id <> ?",
            bindings: [.text(recordID), .text(source.id)]
        ) else { return nil }
        guard owner.state == .pending, !owner.counted, !owner.started, !owner.committed,
              let ownerID = UUID(uuidString: owner.id) else { return nil }
        let route: HostRecordRoute
        switch owner.kind {
        case .upgrade:
            guard let upgrade = try readUpgrade(ownerID) else { return nil }
            route = upgrade.plan.route
        case .recovery:
            guard let review = try readReview(ownerID) else { return nil }
            route = review.route
        case .create, .surfaceReplacement:
            return nil
        }
        guard route.recordID == SessionRecordID(recordUUID),
              route.current.terminalID.rawValue.uuidString == terminalID,
              try readRoute(route.recordID) == route else { return nil }
        if let hostID = source.outcomeHostID, let generation = source.outcomeGeneration {
            guard route.current.host.hostID.uuidString == hostID,
                  route.current.host.generation.uuidString == generation else { return nil }
        }
        return owner
    }

    func insertOperation(id: UUID, recordID: SessionRecordID, kind: OperationKind,
                         state: AllocationState, counted: Bool, terminalID: UUID?,
                         build: HostBuildKey?, activationRevision: UInt64?,
                         pinnedHostID: UUID? = nil) throws {
        let terminal: Binding = terminalID.map { .text($0.uuidString) } ?? .null
        let buildBinding: Binding = build.map { .text($0.rawValue) } ?? .null
        let pinnedHost: Binding = pinnedHostID.map { .text($0.uuidString) } ?? .null
        let activation: Binding
        if let activationRevision {
            activation = .integer(try Self.integer(activationRevision))
        } else {
            activation = .null
        }
        try execute("""
            INSERT INTO operations(id, record_id, kind, ownership, state, counted, started,
                                   terminal_id, build, activation_revision, outcome_host_id, committed)
            VALUES(?, ?, ?, 1, ?, ?, 0, ?, ?, ?, ?, 0)
            """, [
                .text(id.uuidString),
                .text(recordID.rawValue.uuidString),
                .text(kind.rawValue),
                .text(state.rawValue),
                .integer(counted ? 1 : 0),
                terminal,
                buildBinding,
                activation,
                pinnedHost,
            ])
    }

    func markCommitted(operationID: UUID, route: HostRecordRoute,
                       build: HostBuildKey, revision: UInt64) throws {
        try execute("""
            UPDATE operations
            SET terminal_id = ?, build = ?, activation_revision = ?, state = 'live',
                counted = 1, started = 1, committed = 1, ownership = 0
            WHERE id = ?
            """, [
                .text(route.current.terminalID.rawValue.uuidString),
                .text(build.rawValue),
                .integer(try Self.integer(revision)),
                .text(operationID.uuidString),
            ])
    }

    func transferCapacity(operation: OperationRow, source: HostedTerminalReference) throws {
        guard let recordID = UUID(uuidString: operation.recordID) else {
            throw HostLifecycleIssue.incompatibleSchema
        }
        if let sourceAllocation = try operationAt(recordID: SessionRecordID(recordID),
                                                  terminalID: source.terminalID.rawValue),
           sourceAllocation.counted, sourceAllocation.state != .ended {
            try execute("UPDATE operations SET state = 'ended', counted = 0 WHERE id = ?",
                        [.text(sourceAllocation.id)])
        } else if !operation.counted {
            guard try capacityCount() < Self.maximumLiveAllocations else {
                throw HostLifecycleIssue.capacityExceeded
            }
        }
    }

    func capacityCount() throws -> Int {
        Int(try scalar("""
            SELECT count(*) FROM operations
            WHERE counted = 1 AND state IN ('pending', 'live', 'unknown', 'sourceEnded')
            """))
    }

    func countedAllocations(build: HostBuildKey) throws -> Int {
        Int(try scalar("""
            SELECT count(*) FROM operations
            WHERE counted = 1 AND state IN ('pending', 'live', 'unknown', 'sourceEnded') AND build = ?
            """, [.text(build.rawValue)]))
    }

    func activeOperations(routedTo hostID: UUID) throws -> Int {
        Int(try scalar("""
            SELECT count(*) FROM operations o
            JOIN routes r ON r.record_id = o.record_id
            WHERE o.ownership = 1 AND r.host_id = ?
            """, [.text(hostID.uuidString)]))
    }

    struct RetirementRow {
        let intent: HostReference
        let receipt: HostRetirementReceipt?
    }

    func readRetirementRow(_ hostID: UUID) throws -> RetirementRow? {
        try row("SELECT intent, receipt FROM retirements WHERE host_id = ?",
                [.text(hostID.uuidString)]) { statement in
            let intent = try decode(HostReference.self, from: data(statement, 0))
            let receiptData = try optionalData(statement, 1)
            let receipt: HostRetirementReceipt?
            if let receiptData {
                receipt = try decode(HostRetirementReceipt.self, from: receiptData)
            } else {
                receipt = nil
            }
            return RetirementRow(intent: intent, receipt: receipt)
        }
    }

    func validateRestoration(_ restoration: HostRestoration) throws {
        try requireSupportedRestoration(restoration)
        switch restoration {
        case .shell(let directory):
            guard Self.isSafeDirectory(directory) else { throw HostLifecycleIssue.recoveryUnavailable }
        case .openCode(let context):
            guard context.isValid else { throw HostLifecycleIssue.recoveryUnavailable }
        case .openCodeConversation(let context):
            _ = try HostConversationRestoration(launch: context.launch, configuration: context.configuration,
                                                tabs: context.tabs, selected: context.selected)
        case .freshHarness(_, let directory, let configuration):
            guard Self.isSafeDirectory(directory) else { throw HostLifecycleIssue.recoveryUnavailable }
            if let configuration {
                guard Self.isSafeDirectory(configuration.path) else {
                    throw HostLifecycleIssue.recoveryUnavailable
                }
            }
        case .claudeCode(let session, let directory):
            // A reviewed Claude restore carries one bounded UUID-shaped session
            // and a safe working directory. The target's claudeRecoveryRevision
            // gate already refused older decoders; this check keeps the payload
            // itself well-formed for storage and launch.
            guard session.hasResumableIdentity, Self.isSafeDirectory(directory) else {
                throw HostLifecycleIssue.recoveryUnavailable
            }
        }
    }

    private func requireSupportedRestoration(_ restoration: HostRestoration) throws {
        if !supportsSurfaceLifecycle, case .openCodeConversation = restoration {
            throw HostLifecycleIssue.unsupported
        }
    }

    static func isSafeDirectory(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 8_192 && !value.contains("\0")
    }

    static func allowedTransition(from: HostUpgradePhase, to: HostUpgradePhase) -> Bool {
        switch (from, to) {
        case (.prepared, .endingSource), (.prepared, .failed), (.prepared, .cancelled),
             (.endingSource, .sourceEnded), (.endingSource, .failed),
             (.sourceEnded, .authorizedRecovery), (.sourceEnded, .importingTarget),
             (.sourceEnded, .failed), (.sourceEnded, .cancelled),
             (.authorizedRecovery, .importingTarget), (.authorizedRecovery, .failed),
             (.authorizedRecovery, .cancelled),
             (.importingTarget, .startingTarget), (.importingTarget, .failed),
             (.startingTarget, .failed):
            true
        default:
            false
        }
    }

    static func requiresSourceEnd(_ phase: HostUpgradePhase) -> Bool {
        switch phase {
        case .sourceEnded, .authorizedRecovery, .importingTarget, .startingTarget:
            true
        default:
            false
        }
    }
}
