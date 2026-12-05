import Foundation
import MuxHavenCore

/// Owns the managed Host's allocation and record-ownership checks. It consumes
/// only the shared directory, its own build key and its executing Host reference;
/// it never opens another build's catalogue or treats discovery as liveness.
public actor ManagedHostPolicy {
    /// These are owner-bound journal operations, not a second lifecycle driver.
    /// Runtime code holds context admission and owns all external effects.
    @discardableResult
    func reserveSurfaceReplacement(_ request: HostSurfaceReplacementRequest) async throws -> HostSurfaceReplacementState {
        do {
            try requireSurfaceBinding(request, currentGeneration: true)
            return try await directory.reserveSurfaceReplacement(request)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func surfaceReplacement(_ id: UUID) async throws -> HostSurfaceReplacementState? {
        do {
            guard let state = try await directory.surfaceReplacement(id) else { return nil }
            try requireSurfaceBinding(state.request, currentGeneration: false)
            return state
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    @discardableResult
    func recordSurfaceReplacementStartIntent(_ request: HostSurfaceReplacementRequest) async throws
        -> HostDirectoryStore.SurfaceReplacementStartAdmission {
        do {
            try requireSurfaceBinding(request, currentGeneration: true)
            return try await directory.recordSurfaceReplacementStartIntent(request)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func recordSurfaceReplacementPrepared(_ request: HostSurfaceReplacementRequest,
                                         prepared: HostSurfaceReplacementPrepared) async throws {
        do {
            try requireSurfaceBinding(request, currentGeneration: true)
            try await directory.recordSurfaceReplacementPrepared(request, prepared: prepared)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func commitSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
                                  sourceContext: HostRecreateContext) async throws -> HostRecordRoute {
        do {
            try requireSurfaceBinding(request, currentGeneration: true)
            return try await directory.commitSurfaceReplacement(request, sourceContext: sourceContext)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func completeSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
                                     cleanup: HostSurfaceReplacementCleanup) async throws {
        do {
            try requireSurfaceBinding(request, currentGeneration: false)
            try await directory.completeSurfaceReplacement(request, cleanup: cleanup)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func abortSurfaceReplacement(_ request: HostSurfaceReplacementRequest,
                                  cleanup: HostSurfaceReplacementCleanup) async throws {
        do {
            try requireSurfaceBinding(request, currentGeneration: false)
            try await directory.abortSurfaceReplacement(request, cleanup: cleanup)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    private func requireSurfaceBinding(_ request: HostSurfaceReplacementRequest, currentGeneration: Bool) throws {
        guard request.build == build, request.source.current.host.hostID == reference.hostID,
              !currentGeneration || request.source.current.host == reference else { throw HostLifecycleIssue.wrongOwner }
    }

    func recordConversationStop(_ receipt: HostConversationStopReceipt, cleanupConfirmed: Bool) async throws {
        do {
            guard receipt.identity.terminal.host.hostID == reference.hostID else { throw HostLifecycleIssue.wrongOwner }
            try await directory.recordConversationStop(receipt, cleanupConfirmed: cleanupConfirmed)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func conversationStop(_ identity: HostConversationStopIdentity) async throws
        -> (receipt: HostConversationStopReceipt, cleanupConfirmed: Bool)? {
        do {
            guard identity.terminal.host.hostID == reference.hostID else { throw HostLifecycleIssue.wrongOwner }
            return try await directory.conversationStop(identity)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    /// Read-only corroboration of a source owner's retained proof. Unlike the
    /// effect API this grants no authority to act on that foreign lifetime.
    func retainedConversationStop(_ identity: HostConversationStopIdentity) async throws
        -> (receipt: HostConversationStopReceipt, cleanupConfirmed: Bool)? {
        do { return try await directory.conversationStop(identity) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }
    public nonisolated let build: HostBuildKey
    public nonisolated let reference: HostReference
    private let directory: HostDirectoryStore
    nonisolated var supportsSurfaceLifecycle: Bool { directory.supportsSurfaceLifecycle }
    /// nil resolves the canonical per-user Application Support root. Tests pass
    /// a private temporary root so read-only source recovery evidence never
    /// touches personal storage.
    private let catalogueBase: URL?

    public init(directory: HostDirectoryStore, build: HostBuildKey, reference: HostReference) {
        self.directory = directory
        self.build = build
        self.reference = reference
        catalogueBase = nil
    }

    init(directory: HostDirectoryStore, build: HostBuildKey, reference: HostReference,
         catalogueBase: URL) {
        self.directory = directory
        self.build = build
        self.reference = reference
        self.catalogueBase = catalogueBase
    }

    /// Fence a new attempt before any PTY exists. The directory transaction
    /// rechecks the activation revision, so an activation racing this call
    /// linearizes either here (before the old Host drains) or rejects this call.
    public func reserveCreate(recordID: SessionRecordID, terminalID: TerminalSessionID,
                              operationID: UUID, surface: OpenCodeSurface? = nil) async throws -> HostAllocation {
        try await reserveCreate(recordID: recordID, terminalID: terminalID, operationID: operationID,
                                surface: surface, pinnedOwner: nil)
    }

    func reserveCreate(recordID: SessionRecordID, terminalID: TerminalSessionID, operationID: UUID,
                       surface: OpenCodeSurface?, pinnedOwner: HostReference?) async throws -> HostAllocation {
        do {
            if let pinnedOwner {
                guard pinnedOwner == reference else { throw HostLifecycleIssue.wrongOwner }
            } else {
                try await requireAllocation()
            }
            let revision = try await directory.snapshot().revision
            let allocation = HostAllocation(id: operationID, recordID: recordID,
                                            terminalID: terminalID, build: build,
                                            activationRevision: revision)
            try await directory.reserveCreate(allocation, surface: surface, pinnedOwner: pinnedOwner)
            return allocation
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// Durable metadata authority. The owning HostID survives a same-Host restart;
    /// the request's generation is checked by the RPC boundary and the catalogue
    /// remains the sole writer of which terminal attempt is current.
    public func validateOwner(recordID: SessionRecordID,
                              terminalID: TerminalSessionID) async throws {
        do {
            guard let route = try await directory.route(recordID) else {
                throw HostLifecycleIssue.wrongOwner
            }
            guard route.current.host.hostID == reference.hostID,
                  route.current.terminalID == terminalID else {
                throw HostLifecycleIssue.wrongOwner
            }
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// Exact executing-attempt authority for remote observation. `validateOwner` is
    /// the looser metadata boundary that deliberately follows a durable HostID
    /// across restarts; a LAN read instead proves that this exact executing
    /// generation and terminal attempt is the route's current owner. A
    /// same-Host restart, transferred attempt or re-owned record then cannot
    /// serve terminal content captured under an older authority.
    public func validateCurrentAttempt(recordID: SessionRecordID,
                                       terminalID: TerminalSessionID,
                                       generation: UUID) async throws {
        do {
            let owner = HostReference(hostID: reference.hostID, generation: generation)
            guard reference == owner else { throw HostLifecycleIssue.wrongOwner }
            let attempt = HostedTerminalReference(host: owner, terminalID: terminalID)
            guard try await directory.route(recordID)?.current == attempt else {
                throw HostLifecycleIssue.wrongOwner
            }
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// New recovery or creation work is allowed only while this exact runtime is
    /// the active, non-draining generation and no operator maintenance gate is set.
    func requireAllocation() async throws {
        do {
            let snapshot = try await directory.snapshot()
            guard snapshot.maintenanceID == nil else { throw HostLifecycleIssue.unavailable }
            guard snapshot.active == build else { throw HostLifecycleIssue.unavailable }
            guard let runtime = snapshot.runtimes.first(where: { $0.key == build }),
                  runtime.hostID == reference.hostID else {
                throw HostLifecycleIssue.invalidRuntime
            }
            guard runtime.phase == .active else { throw HostLifecycleIssue.unavailable }
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// Narrow retry lookup: the operation ID, not the in-memory server cache, is
    /// the durable identity of a managed create.
    func allocation(id: UUID) async throws
        -> (allocation: HostAllocation, outcome: HostAllocationOutcome?)? {
        do {
            return try await directory.allocation(id: id)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// Publish the first route for a managed create. A crash after the started
    /// outcome but before this commit is repaired by the same operation ID.
    func commitCreate(recordID: SessionRecordID, terminalID: TerminalSessionID,
                      operationID: UUID) async throws {
        do {
            var current = HostedTerminalReference(host: reference, terminalID: terminalID)
            if let outcome = try await directory.allocation(id: operationID)?.outcome,
               case .started(let recorded) = outcome, recorded.terminalID == terminalID {
                // Preserve the attempt's original executing generation after a restart.
                current = recorded
            }
            if let route = try await directory.route(recordID) {
                // A same-Host restart must not rewrite the old attempt's generation.
                // Durable HostID plus the current terminal is the authority.
                guard route.current.host.hostID == reference.hostID,
                      route.current.terminalID == terminalID else {
                    throw HostLifecycleIssue.wrongOwner
                }
                return
            }
            try await directory.commitRoute(
                HostRecordRoute(recordID: recordID, current: current, revision: 1),
                operationID: operationID)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// Record the exact ordinary destructive intent before any destructive PTY
    /// call. The original attempt generation survives a same-Host restart, so
    /// only the owning HostID is checked here; the directory checks the exact
    /// route/generation/operation.
    func recordAttemptEndIntent(recordID: SessionRecordID,
                                terminalID: TerminalSessionID,
                                host: HostReference) async throws {
        do {
            guard host.hostID == reference.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            try await directory.recordAttemptEndIntent(
                recordID: recordID, terminalID: terminalID, host: host)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// A terminal exit observed by its owner is an acknowledged end. Only the
    /// exact durable observation, forwarded as an owner-qualified assertion,
    /// releases the directory capacity slot and resolves a destructive intent.
    func recordOwnerObservedEnd(_ end: HostOwnerObservedProcessEnd) async throws {
        do {
            guard end.terminal.host.hostID == reference.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            try await directory.recordOwnerObservedProcessEnd(end)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    func commitEndAndForget(_ review: HostEndAndForgetReview, store: SessionStore) async throws {
        do {
            guard review.route.current.host == reference, store.hostID == reference.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            try await directory.commitEndAndForget(review) { try store.stageEndAndForget(review) }
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    func didCommitEndAndForget(_ review: HostEndAndForgetReview) async throws -> Bool {
        guard review.route.current.host.hostID == reference.hostID else {
            throw HostLifecycleIssue.wrongOwner
        }
        return try await directory.didCommitEndAndForget(review)
    }

    /// Retain the exact positive ordinary-end fact produced by this owning Host
    /// after its PTY and canonical cleanup observations. This carries no
    /// maintenance authority and never repeats an end. The original attempt's
    /// HostID must belong to this managed Host; its generation may be older than
    /// this process's current generation after a same-Host restart.
    func recordOrdinaryEnd(_ fact: HostOrdinaryEndFact) async throws {
        do {
            guard fact.terminal.host.hostID == reference.hostID else {
                throw HostLifecycleIssue.wrongOwner
            }
            try await directory.recordOrdinaryEnd(fact)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// Acknowledge the exact executing attempt. Crash repair must pass the
    /// durable attempt reference rather than this process's new generation.
    func recordStarted(operationID: UUID, terminalID: TerminalSessionID,
                       reference attempt: HostReference) async throws {
        do {
            try await directory.recordAllocationOutcome(
                id: operationID,
                outcome: .started(HostedTerminalReference(host: attempt, terminalID: terminalID)))
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    func recordUnknown(operationID: UUID) async throws {
        do {
            try await directory.recordAllocationOutcome(id: operationID, outcome: .unknown)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    func abortConversationCreateBeforeStart(_ allocation: HostAllocation) async throws {
        do {
            guard allocation.build == build else { throw HostLifecycleIssue.wrongOwner }
            try await directory.abortConversationCreateBeforeStart(allocation)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    // MARK: - Reviewed maintenance owner boundary

    /// Publish this exact executing generation from the managed startup path.
    /// The directory rechecks the registered Runtime HostID and advances the
    /// ownership lineage before any review can rely on it.
    public func publishExecutingGeneration() async throws {
        do {
            try await directory.publishExecutingGeneration(reference, build: build)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    func verifyExecutingGeneration(namespace: String) async throws {
        guard try await directory.matchesExecutingGeneration(reference, build: build, namespace: namespace) else {
            throw HostLifecycleIssue.wrongOwner
        }
    }

    #if os(macOS)
    func publishLANListener(_ endpoint: LANEndpoint, namespace: String,
                            store: RemoteAccessStore, gate: LANSharingStopGate) async throws {
        try await directory.publishLANListener(endpoint, host: reference, build: build,
                                               namespace: namespace, store: store, gate: gate)
    }
    #endif

    /// Forward the owner admission with this policy's exact Host reference. The
    /// directory remains the only authority that can return a new `.execute`.
    func admitMaintenance(
        _ request: HostMaintenanceEndRequest, executor: HostReference,
        invocationID: UUID
    ) async throws -> HostMaintenanceAdmissionDecision {
        do {
            guard executor == reference else { throw HostLifecycleIssue.wrongOwner }
            return try await directory.admitMaintenance(
                request, executor: reference, invocationID: invocationID)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    /// Publish separate PTY/cleanup facts for the exact admitted invocation.
    func recordMaintenanceEvidence(
        _ identity: HostMaintenanceEffectIdentity, invocationID: UUID,
        evidence: HostMaintenanceEvidence
    ) async throws -> HostMaintenanceEffectStatus {
        do {
            return try await directory.recordMaintenanceEvidence(
                identity, invocationID: invocationID, evidence: evidence)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    func recordMaintenanceConversationEvidence(_ identity: HostMaintenanceEffectIdentity, invocationID: UUID,
        evidence: HostMaintenanceConversationEvidence) async throws -> HostMaintenanceEffectStatus {
        do {
            return try await directory.recordMaintenanceOwnedEvidence(identity, invocationID: invocationID,
                evidence: .conversation(evidence))
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    /// Read-only durable effect status. It never admits, revokes or executes.
    func maintenanceStatus(
        _ identity: HostMaintenanceEffectIdentity
    ) async throws -> HostMaintenanceEffectStatus {
        do {
            return try await directory.maintenanceStatus(identity)
        } catch let issue as HostLifecycleIssue {
            throw Self.failure(issue)
        }
    }

    // MARK: - Lifecycle and transfer boundary

    func snapshot() async throws -> HostDirectorySnapshot {
        do { return try await directory.snapshot() }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func route(recordID: SessionRecordID) async throws -> HostRecordRoute? {
        do { return try await directory.route(recordID) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func upgradePlan(id: UUID) async throws -> HostUpgradePlan? {
        do { return try await directory.upgradePlan(id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func recoveryReview(id: UUID) async throws -> HostRecoveryReview? {
        do { return try await directory.recoveryReview(id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func lifecycleStatus(id: UUID) async throws -> HostUpgradeStatus? {
        do { return try await directory.lifecycleStatus(id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func targetOperation(id: UUID) async throws -> HostDirectoryStore.TargetOperation? {
        do { return try await directory.targetOperation(id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func operationOutcome(id: UUID) async throws -> HostAllocationOutcome? {
        do { return try await directory.operationOutcome(id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func attemptState(recordID: SessionRecordID, terminalID: TerminalSessionID) async throws
        -> HostDirectoryStore.AttemptState? {
        do { return try await directory.attemptState(recordID: recordID, terminalID: terminalID) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func sourceEnd(id: UUID) async throws -> HostSourceEndReceipt? {
        do { return try await directory.sourceEnd(operationID: id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func recordSourceEnd(_ receipt: HostSourceEndReceipt) async throws {
        do { try await directory.recordSourceEnd(receipt) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func beginTargetImport(operationID: UUID, authorization: HostRecreateAuthorization,
                           target: HostedTerminalReference) async throws {
        do {
            try await directory.beginTargetImport(operationID: operationID,
                                                  authorization: authorization, target: target)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func cancelUnstartedRecovery(id: UUID) async throws {
        do { _ = try await directory.cancelRecovery(id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func beginOrResumeRetirement(_ host: HostReference) async throws -> UInt64 {
        do {
            let revision = try await directory.snapshot().revision
            try await directory.beginOrResumeRetirement(host, expectedRevision: revision)
            return try await directory.snapshot().revision
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func finishRetirement(_ receipt: HostRetirementReceipt) async throws {
        do { try await directory.finishRetirement(receipt) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func recordRetirementReceipt(_ receipt: HostRetirementReceipt,
                                 closingLANWhen: (@Sendable (() -> Bool) -> Void)? = nil) async throws {
        do {
            guard receipt.host == reference else { throw HostLifecycleIssue.wrongOwner }
            try await directory.recordRetirementReceipt(receipt, closingLANWhen: closingLANWhen)
        }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func retirement(_ host: HostReference, onReceipt: (@Sendable () -> Void)? = nil) async throws -> HostRetirementReceipt? {
        do {
            guard host == reference else { throw HostLifecycleIssue.wrongOwner }
            return try await directory.retirement(host, onReceipt: onReceipt)
        }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    /// Target route commit is the same atomic directory transaction as a
    /// managed create. It never spawns or synthesizes a receipt.
    func commitRoute(_ route: HostRecordRoute, operationID: UUID) async throws {
        do { try await directory.commitRoute(route, operationID: operationID) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func sourceEndAdmission(_ id: UUID) async throws -> HostDirectoryStore.SourceEndAdmission? {
        do { return try await directory.sourceEndAdmission(id) }
        catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    func failUpgrade(id: UUID, expected: HostUpgradePhase, issue: HostLifecycleIssue) async throws {
        do {
            guard let status = try await directory.lifecycleStatus(id) else {
                throw HostLifecycleIssue.unavailable
            }
            try await directory.advance(
                HostUpgradeStatus(id: id, phase: .failed, source: status.source,
                                  target: status.target, issue: issue),
                expected: expected)
        } catch let issue as HostLifecycleIssue { throw Self.failure(issue) }
    }

    nonisolated func sourceCatalogueDirectory(namespace: String, build: HostBuildKey) throws -> URL {
        do {
            let base: URL
            if let catalogueBase {
                base = catalogueBase
            } else {
                base = FileManager.default.urls(
                    for: .applicationSupportDirectory, in: .userDomainMask)[0]
            }
            return try HostServicePaths.managedCatalogueDirectory(
                namespace: namespace, build: build, base: base)
        } catch {
            throw Self.failure(.storageUnavailable)
        }
    }

    private static func failure(_ issue: HostLifecycleIssue) -> TerminalHostError {
        .launchFailed(issue.rawValue)
    }
}
