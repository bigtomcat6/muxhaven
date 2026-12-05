import Foundation
import MuxHavenCore

/// The logical request that owns a cached Host operation ID. Recovery and surface
/// switching share one bounded idempotence cache, so their kinds must never alias.
enum HostOperationRequest: Equatable, Sendable {
    case recovery(terminalID: TerminalSessionID, configuration: OpenCodeConfigurationReference?,
                  target: OpenCodeResumeContext?, newConversation: Bool)
    case switchSurface(terminalID: TerminalSessionID, target: OpenCodeSurface, draft: String?)
}

/// Retains the owner's asynchronous process-end observations so a fixture can
/// join them before terminating a controlled child. Ordering and observation
/// semantics are identical to the untracked task it replaces; only the handle
/// is retained until the callback completes.
final class OwnerProcessEndObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]

    func schedule(_ body: @escaping @Sendable () async -> Void) {
        lock.lock()
        let id = UUID()
        let task = Task {
            await body()
            self.finish(id)
        }
        tasks[id] = task
        lock.unlock()
    }

    private func finish(_ id: UUID) {
        lock.lock()
        tasks.removeValue(forKey: id)
        lock.unlock()
    }

    func joinAll() async {
        while true {
            let snapshot = lock.withLock { Array(tasks.values) }
            guard !snapshot.isEmpty else { return }
            for task in snapshot { await task.value }
        }
    }
}

/// Durable workbench catalogue around the actual PTY owner. A GUI is only an attachment.
public actor PersistentTerminalHost: AgentOrchestratingHost {
    private nonisolated let allowsUnmanagedSurfaces: Bool
    nonisolated var allowsSurfaceOperations: Bool {
        policy.map { $0.supportsSurfaceLifecycle && store.schemaVersion >= 3 } ?? allowsUnmanagedSurfaces
    }

    public nonisolated var agentOrchestrationRevision: Int? {
        guard store.supportsAgentOrchestration, agentLaunchAdapter != nil,
              agentControlPerformer != nil, agentSocketURL != nil else { return nil }
        return HostRuntimeInfo.currentAgentOrchestrationRevision
    }

    public func runtimeInfo() async -> HostRuntimeInfo? {
        let info = await local.runtimeInfo()
        return HostRuntimeInfo(buildIdentity: info?.buildIdentity, hostID: hostID, generation: generation, openCodeLaunchRevision: info?.openCodeLaunchRevision, openCodeTabAttentionRevision: info?.openCodeTabAttentionRevision, openCodeNativeTabsRevision: info?.openCodeNativeTabsRevision, openCodeSharedServiceRevision: info?.openCodeSharedServiceRevision, repositoryRevision: info?.repositoryRevision, worktreeRevision: info?.worktreeRevision, openCodeConversationRevision: allowsSurfaceOperations ? info?.openCodeConversationRevision : nil, hostLifecycleRevision: hostLifecycleRevision, recordTransferRevision: recordTransferRevision, maintenanceRevision: maintenanceRevision, surfaceLifecycleRevision: policy != nil && allowsSurfaceOperations ? HostRuntimeInfo.currentSurfaceLifecycleRevision : nil, endAndForgetRevision: policy != nil ? HostRuntimeInfo.currentEndAndForgetRevision : nil, claudeRecoveryRevision: policy != nil ? HostRuntimeInfo.currentClaudeRecoveryRevision : nil, claudePermissionRevision: info?.claudePermissionRevision, agentOrchestrationRevision: agentOrchestrationRevision, agentMessagingRevision: info?.agentMessagingRevision, openCodeAutomationsRevision: info?.openCodeAutomationsRevision,
            pinnedAutomationDraftRevision: allowsSurfaceOperations && info?.supportsOpenCodeAutomations == true
                ? HostRuntimeInfo.currentPinnedAutomationDraftRevision : nil)
    }
    public func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        #if canImport(Darwin)
        return await local.openCodeAutomation(request, hostID: hostID,
                                              hostGeneration: generation)
        #else
        return .failure(.unsupportedHost)
        #endif
    }

    nonisolated func cancelWorktreeCreation(_ id: UUID) async { await local.cancelWorktreeCreation(id) }
    public nonisolated func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        try await local.createWorktree(request, operationID: operationID)
    }
    public nonisolated func worktrees(at directory: String) async throws -> [GitWorktree] {
        try await local.worktrees(at: directory)
    }
    public nonisolated func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        try await local.repositorySnapshot(at: directory)
    }
    public nonisolated func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        try await local.repositoryDiff(at: directory, path: path, side: side)
    }
    let local: LocalTerminalHost
    let launchPreferences: PreferencesStore?
    let store: SessionStore
    let recoveryValidator: @Sendable (OpenCodeResumeContext, OpenCodeConfigurationReference?) async throws -> Void
    /// Ephemeral production launch/action seams for local agent orchestration.
    /// Both are opt-in; a Host without them never advertises revision 1.
    nonisolated let agentLaunchAdapter: AgentClaudeLaunchAdapter?
    nonisolated let agentControlPerformer: AgentControlPerformer?
    nonisolated let agentSocketURL: URL?
    nonisolated let agentHelperExecutable: URL?
    nonisolated let agentCredentialGenerator: @Sendable () -> String
    nonisolated let agentNow: @Sendable () -> Date
    var agentCreateOperations: [UUID: Task<TerminalSession, any Error>] = [:]
    var agentCreateOperationDates: [UUID: Date] = [:]
    /// Controlled seam after a managed child's catalogue record is durably
    /// published and before its spawn operation settles the child role. It is
    /// inert unless a test installs it.
    var agentChildPublicationBarrier: (@Sendable (SessionRecordID) async throws -> Void)?
    public nonisolated let generation: UUID
    public nonisolated let hostID: UUID
    /// The one control authority for this exact owner generation. Sharing stays
    /// off until the pinned managed owner explicitly enables it; a restarted or
    /// successor owner starts with no attachments, grants or pending requests.
    nonisolated let accessCoordinator: HostAccessCoordinator
    #if os(macOS)
    nonisolated let lanStopGate: LANSharingStopGate
    private var lanSharing: LANSharingService?

    /// Called only by the authenticated managed serve path after publication.
    /// Refuses once a stop has committed its fence, so idle stop and retirement
    /// cannot race a new LAN start.
    package func startLANSharing(ownership: HostServiceOwnership, directory: URL) async {
        guard policy != nil, !stopped, !lanStopGate.isClosed, lanSharing == nil else { return }
        let service = LANSharingService(host: self, ownership: ownership, directory: directory)
        lanSharing = service
        await service.start()
        // A stop that committed its fence while start was suspended wins: tear down
        // whatever this start opened instead of leaving authority behind it.
        if stopped || lanStopGate.isClosed {
            await service.stop()
            if lanSharing === service { lanSharing = nil }
        }
    }

    package func stopLANSharing() async {
        fenceLANAuthority()
        await lanSharing?.stop()
        lanSharing = nil
    }

    /// Read-only exact-owner LAN status. It never constructs the service, opens
    /// the namespace inbound store or activates identity; a missing prerequisite
    /// is reported as unavailable instead of being created by a status read.
    func lanSharingStatus() async -> LANSharingStatus {
        guard policy != nil, !stopped, !lanStopGate.isClosed, let lanSharing else {
            return LANSharingStatus(availability: .unavailable,
                                    problem: String(describing: DeviceAdministrationError.unavailable))
        }
        return await lanSharing.status()
    }

    /// Explicit local-owner sharing authorization. The RPC boundary has already
    /// proved the verified Unix peer and exact request generation; the service
    /// repeats the exact executing-generation, durable policy, live numeric
    /// address and trusted-identity checks before opening any namespace
    /// resource. No listener is started in this checkpoint.
    func authorizeLANSharing(_ selection: LANSharingSelection) async throws -> LANSharingStatus {
        guard policy != nil, !stopped, !lanStopGate.isClosed, let lanSharing else {
            throw DeviceAdministrationError.unavailable
        }
        return try await lanSharing.authorize(
            selection, owner: HostReference(hostID: hostID, generation: generation))
    }

    /// Committed-stop fence. A caller that has irreversibly committed to stopping
    /// calls this before its first awaited teardown: startup is closed, the
    /// coordinator's remote-view gate is flipped, and the opened store's inbound
    /// admission is closed, all without suspending.
    nonisolated func fenceLANAuthority() {
        lanStopGate.closeWhen { true }
    }

    /// Test-only attach with an explicit owner authorization so the lifecycle fence can
    /// be exercised end to end. Production has no such caller and stays dormant.
    func startLANSharingForTesting(ownership: HostServiceOwnership, directory: URL,
                                   authorization: LANSharingAuthorization? = nil,
                                   identityProvider: @escaping @Sendable (String) throws -> DeviceTLSIdentity,
                                   validateBinding: @escaping @Sendable (LANSharingPolicy) throws -> Void
                                      = LANSharingService.productionValidateBinding) async {
        guard policy != nil, !stopped, !lanStopGate.isClosed, lanSharing == nil else { return }
        let service = LANSharingService(host: self, ownership: ownership, directory: directory,
                                        authorization: authorization,
                                        identityProvider: identityProvider,
                                        validateBinding: validateBinding)
        lanSharing = service
        await service.start()
        if stopped || lanStopGate.isClosed {
            await service.stop()
            if lanSharing === service { lanSharing = nil }
        }
    }

    /// Test observation of the committed LAN startup fence. It is set synchronously
    /// before the awaited teardown and never cleared for this Host lifetime.
    var lanSharingClosedForTesting: Bool { lanStopGate.isClosed }
    /// Test observation of the attached service so a lifecycle test can inspect the
    /// exact tenure the Host owns. Production code never reads it.
    var lanSharingForTesting: LANSharingService? { lanSharing }
    #endif
    /// Non-nil only for a managed runtime that enforces directory ownership.
    public nonisolated let policy: ManagedHostPolicy?
    public nonisolated var hostLifecycleRevision: Int? {
        policy == nil ? nil : HostRuntimeInfo.currentHostLifecycleRevision
    }
    public nonisolated var recordTransferRevision: Int? {
        policy == nil ? nil : HostRuntimeInfo.currentRecordTransferRevision
    }
    /// Advertised only by the managed owner that enforces the complete reviewed
    /// maintenance contract. Unmanaged/local/synthetic peers remain nil.
    public nonisolated var maintenanceRevision: Int? {
        policy == nil ? nil : HostRuntimeInfo.currentMaintenanceRevision
    }
    var known: [TerminalSessionID: RetainedSession] = [:]
    /// Monotonic stamps of the recovery facts this writer last persisted. A
    /// delayed Local publication below this watermark cannot roll them back.
    var sourceEndPublicationStamps: [TerminalSessionID: UInt64] = [:]
    var recovering: Set<SessionRecordID> = []
    var operations: [UUID: Task<TerminalSession, any Error>] = [:]
    var operationDates: [UUID: Date] = [:]
    /// Switch-only bookkeeping: record exclusion, source-id aliases for End, and the
    /// bounded idempotence cache shared with recovery.
    var switchOperations: [SessionRecordID: UUID] = [:]
    var operationRecords: [UUID: SessionRecordID] = [:]
    var switchContexts: [UUID: (recordID: SessionRecordID, sourceID: TerminalSessionID)] = [:]
    /// The committed successor of one switch. Consulted only while resolving an End that
    /// was admitted during that same active operation, never as a post-completion alias.
    var switchSuccessors: [UUID: TerminalSessionID] = [:]
    var managedSurfaceRequests: [UUID: HostSurfaceReplacementRequest] = [:]
    var managedSurfaceStamps: [UUID: UInt64] = [:]
    /// One catalogue-read reconciliation of already committed replacements whose
    /// publication failed. Its exact completion task is installed in `operations`
    /// so an explicit retry or End joins rather than duplicates it.
    var surfaceReconciliationTask: Task<Void, Never>?
    /// Published journals whose exact operation this process already completed.
    /// The local journal has no terminal phase after publication; this set keeps
    /// a finished switch from re-reading the directory on every catalogue read.
    var completedPublishedSurfaceOperations: Set<UUID> = []
    var pendingSurfacePublications: Set<SessionRecordID> = []
    var managedSurfacePublicationBarrier: (@Sendable (TerminalSessionID) async throws -> Void)?
    var managedSurfaceReservationBarrier: (@Sendable (HostSurfaceReplacementRequest) async throws -> Void)?

    func setManagedSurfaceReservationBarrierForTesting(_ barrier: (@Sendable (HostSurfaceReplacementRequest) async throws -> Void)?) {
        managedSurfaceReservationBarrier = barrier
    }

    func setManagedSurfacePublicationBarrierForTesting(_ barrier: (@Sendable (TerminalSessionID) async throws -> Void)?) {
        managedSurfacePublicationBarrier = barrier
    }
    /// Records owned by an admitted End through resolution and local cleanup.
    var endingRecords: Set<SessionRecordID> = []
    /// The exact logical request behind a cached operation ID. A shared cache is
    /// idempotent only for the same request; a conflicting reuse must not return a
    /// different lifetime's result.
    var operationRequests: [UUID: HostOperationRequest] = [:]
    var createOperations: [UUID: (spec: TerminalLaunchSpec, task: Task<TerminalSession, any Error>, date: Date)] = [:]
    var conversationCreateOperations: [UUID: (request: OpenCodeConversationRequest,
        agentChildMain: SessionRecordID?, task: Task<TerminalSession, any Error>)] = [:]
    struct UpgradeEndFlight {
        let token: UUID
        let plan: HostUpgradePlan
        let task: Task<HostSourceEndReceipt, any Error>
    }
    /// Owner-side join for duplicate source-end requests. Independent GUI
    /// facades and directory actors still reach this one Host owner; a second
    /// observer must join the exact in-flight end instead of failing the shared
    /// operation while the first executor still owns the fence.
    var upgradeEndFlights: [UUID: UpgradeEndFlight] = [:]
    /// Counts callers that joined an already held flight. Test-only visibility
    /// for the join boundary; it does not affect owner decisions.
    var upgradeEndJoinCount = 0
    struct UpgradeImportFlight {
        let token: UUID
        let authorization: HostRecreateAuthorization
        let task: Task<HostUpgradeStatus, any Error>
    }
    /// The target Host owns at most one spawn/publication for an operation. A
    /// duplicate import joins the exact authorization already in flight.
    var upgradeImportFlights: [UUID: UpgradeImportFlight] = [:]
    var upgradeImportJoinCount = 0
    /// Test-only submission counts for the original destructive end and the
    /// original target spawn. Incremented once per owning submission attempt,
    /// never by duplicate joiners.
    var originalEndSubmissionCount = 0
    var originalImportSpawnCount = 0
    struct MaintenanceFlight {
        let token: UUID
        let request: HostMaintenanceEndRequest
        let task: Task<HostMaintenanceEffectStatus, any Error>
    }
    /// Per-effect owner execution. It is installed before the first await so an
    /// equal duplicate joins this exact invocation; a durable admission is still
    /// the cross-process fence after a crash or reopen.
    var maintenanceFlights: [UUID: MaintenanceFlight] = [:]
    struct MaintenanceMutationPermit: Equatable {
        let identity: HostMaintenanceEffectIdentity
        let invocationID: UUID
    }
    /// Exact-attempt mutation exclusion. It is acquired before ownership awaits
    /// and retained through evidence publication or an explicit uncertain exit.
    var maintenanceMutationPermits: [SessionRecordID: MaintenanceMutationPermit] = [:]
    var maintenancePreAdmissionBarrier: (@Sendable () async -> Void)?
    var maintenancePostAdmissionBarrier: (@Sendable () async -> Void)?
    /// A managed create owns its first durable route publication before an
    /// observed exit may acknowledge the operation as ended.
    var pendingInitialPublication: Set<TerminalSessionID> = []
    var deferredFinalizations: [TerminalSessionID: TerminalSession] = [:]
    struct PendingImportPublication {
        let operationID: UUID
        let context: HostRecreateContext
        let source: HostRecordRoute
    }
    var pendingImportPublications: [TerminalSessionID: PendingImportPublication] = [:]
    var managedInitialPublicationBarrier: (@Sendable () async -> Void)?
    /// Controlled interleaving seam between the LAN attach's passive presenter
    /// and its final managed-owner recheck. It is inert unless a test installs it.
    var managedRemoteAttachBarrier: (@Sendable (TerminalAttachment) async throws -> Void)?
    /// Controlled interleaving seam between a LAN preview's canonical screen read
    /// and its final exact-attempt recheck. It is inert unless a test installs it.
    var managedRemotePreviewBarrier: (@Sendable () async throws -> Void)?
    private var managedMutationValidationBarrier: (@Sendable () async -> Void)?
    private var managedFinalizationBarrier: (@Sendable (TerminalSessionID) async -> Void)?
    private var managedFinalizationWriteBarrier: (@Sendable () async -> Void)?
    private var shutdownBarrierForTesting: (@Sendable () async -> Void)?
    /// Controlled interleaving seam between a committed stop's LAN fence and its
    /// awaited local teardown. It is inert unless a test installs it.
    var lanFenceBarrierForTesting: (@Sendable () async -> Void)?
    private var managedPublicationBarrier: (@Sendable () async -> Void)?
    private var managedPublicationCompletionBarrier: (@Sendable () async -> Void)?
    /// Controlled interleaving seam between a stale publication's live-owner
    /// read and its commit. It is inert unless a test installs it.
    private var managedPublicationOwnerReadBarrier: (@Sendable () async -> Void)?
    /// Controlled interleaving seam between the durable-ended presence check
    /// and its receipt. It is inert unless a test installs it.
    var managedDurableHistoryPresenceBarrier: (@Sendable () async -> Void)?
    /// Controlled interleaving seam between a stale finalization's live-owner
    /// read and its commit. It is inert unless a test installs it.
    private var managedFinalizationPresenceBarrier: (@Sendable () async -> Void)?
    /// Controlled interleaving seam after the direct reconcile owner read and
    /// before that observation is persisted. It is inert unless installed.
    var managedSourceFactsReadBarrier: (@Sendable () async -> Void)?
    /// Controlled seam after the ordinary destructive intent is durable and
    /// before its terminating projection is persisted. It is inert unless a
    /// test installs it.
    var managedTerminateIntentBarrier: (@Sendable () async -> Void)?
    var managedSourceEndPreAdmissionBarrier: (@Sendable () async -> Void)?
    var managedSourceEndPostAdmissionBarrier: (@Sendable () async -> Void)?
    var managedSourceEndOwnerAdmissionBarrier: (@Sendable () async -> Void)?
    var managedImportStartBarrier: (@Sendable (TerminalSessionID) async throws -> Void)?
    var managedImportPublicationBarrier: (@Sendable (TerminalSessionID) async throws -> Void)?
    var managedRetirementReceiptBarrier: (@Sendable () async -> Void)?
    var managedRetirementPostReceiptBarrier: (@Sendable () async throws -> Void)?
    /// Blocks metadata/session mutations for the one record admitted to a
    /// source-end transfer. It is set from the final admission check until the
    /// destructive call and its postcheck have completed.
    var sourceEndFence: SessionRecordID?
    /// Serializes retirement calls that suspend across directory/database work.
    /// A concurrent caller is refused rather than sharing a half-finished teardown.
    var retirementInProgress = false
    private var observation: Task<Void, Never>?
    /// Single published teardown operation. Concurrent/repeated shutdown calls
    /// join this exact task rather than returning after a partial prefix.
    private var shutdownTask: Task<Void, Never>?
    /// Controlled schedule point immediately before already-queued process-end
    /// callbacks are joined by the fixture quiescence path. It is inert unless a
    /// test installs it.
    private var processEndObservationDrainBarrier: (@Sendable () async -> Void)?
    let processEndObservations = OwnerProcessEndObservations()
    private var subscribers: [UUID: AsyncStream<[TerminalSession]>.Continuation] = [:]
    private var historyLimit = 200
    private var lastCatalogue: [TerminalSession]
    var stopped = false

    public init(local: LocalTerminalHost, store: SessionStore, generation: UUID = UUID(), launchPreferences: PreferencesStore? = nil,
                policy: ManagedHostPolicy? = nil, allowsUnmanagedSurfaces: Bool = true,
                recoveryValidator: @escaping @Sendable (OpenCodeResumeContext, OpenCodeConfigurationReference?) async throws -> Void = PersistentTerminalHost.validateNativeRecovery,
                agentLaunchAdapter: AgentClaudeLaunchAdapter? = nil,
                agentControlPerformer: AgentControlPerformer? = nil,
                agentSocketURL: URL? = nil,
                agentHelperExecutable: URL? = nil,
                agentCredentialGenerator: @escaping @Sendable () -> String = AgentOrchestrationRuntime.generateCredential,
                agentNow: @escaping @Sendable () -> Date = { Date() }) throws {
        self.launchPreferences = launchPreferences
        self.recoveryValidator = recoveryValidator
        self.agentLaunchAdapter = agentLaunchAdapter
        self.agentControlPerformer = agentControlPerformer
        self.agentSocketURL = agentSocketURL
        self.agentHelperExecutable = agentHelperExecutable
        self.agentCredentialGenerator = agentCredentialGenerator
        self.agentNow = agentNow
        self.local = local; self.store = store; self.generation = generation; hostID = store.hostID
        self.policy = policy
        self.allowsUnmanagedSurfaces = allowsUnmanagedSurfaces
        accessCoordinator = HostAccessCoordinator(
            owner: HostReference(hostID: store.hostID, generation: generation))
        #if os(macOS)
        lanStopGate = LANSharingStopGate(access: accessCoordinator)
        #endif
        try store.reconcile(generation: generation)
        lastCatalogue = try store.page().map(\.terminal)
        // A new Host generation never accepts a credential minted by the prior
        // owner. Unresolved rows keep their identity; the restored main receives
        // a fresh token at its next launch.
        if store.supportsAgentOrchestration {
            for family in try store.agentFamilies() where family.hostGeneration != generation {
                let hash = try AgentOrchestrationRuntime.credentialHash(agentCredentialGenerator())
                try store.rotateAgentCredential(mainID: family.mainID, hash: hash,
                                                generation: generation, at: agentNow())
            }
        }
    }

    deinit { observation?.cancel() }

    /// Controlled interleaving seam for the immediate-exit and duplicate-owner
    /// regressions. It is inert unless a test installs it.
    func setManagedInitialPublicationBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedInitialPublicationBarrier = barrier
    }
    /// Controlled interleaving seam between the LAN attach's passive presenter
    /// and its final managed-owner recheck. It is inert unless a test installs it.
    func setManagedRemoteAttachBarrierForTesting(_ barrier: (@Sendable (TerminalAttachment) async throws -> Void)?) {
        managedRemoteAttachBarrier = barrier
    }
    /// Controlled interleaving seam between a LAN preview's canonical screen read
    /// and its final exact-attempt recheck. It is inert unless a test installs it.
    func setManagedRemotePreviewBarrierForTesting(_ barrier: (@Sendable () async throws -> Void)?) {
        managedRemotePreviewBarrier = barrier
    }

    /// Controlled seam between a managed child's durable record publication and
    /// the spawn settlement that used to attach its role. It is inert unless a
    /// test installs it.
    func setAgentChildPublicationBarrierForTesting(
        _ barrier: (@Sendable (SessionRecordID) async throws -> Void)?
    ) {
        agentChildPublicationBarrier = barrier
    }

    /// Controlled interleaving seam between managed ownership validation and the
    /// latest-record reload. It is inert unless a test installs it.
    func setManagedMutationValidationBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedMutationValidationBarrier = barrier
    }

    /// Controlled interleaving seam at the start of process finalization. The
    /// real runtime may evict an ended record before this independently scheduled
    /// callback runs. It is inert unless a test installs it.
    func setManagedFinalizationBarrierForTesting(_ barrier: (@Sendable (TerminalSessionID) async -> Void)?) {
        managedFinalizationBarrier = barrier
    }

    /// Controlled seam after finalization has passed writer admission and before
    /// it commits catalogue/directory facts. Shutdown must join this writer.
    func setManagedFinalizationWriteBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedFinalizationWriteBarrier = barrier
    }

    /// Controlled seam after explicit shutdown closes writer admission and
    /// before it joins the observation consumer and process-end writers.
    func setShutdownBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        shutdownBarrierForTesting = barrier
    }

    /// Controlled seam while the fixture drains already-scheduled process-end
    /// callbacks. It is inert unless a test installs it.
    func setProcessEndObservationDrainBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        processEndObservationDrainBarrier = barrier
    }

    /// Controlled interleaving seam before/after a throttled Local publication is
    /// applied. It is inert unless a test installs it.
    func setManagedPublicationBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedPublicationBarrier = barrier
    }

    func setManagedPublicationCompletionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedPublicationCompletionBarrier = barrier
    }

    /// Controlled interleaving seam after a stale publication has read the live
    /// owner facts and before it persists them. It is inert unless a test
    /// installs it.
    func setManagedPublicationOwnerReadBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedPublicationOwnerReadBarrier = barrier
    }

    /// Controlled interleaving seam while a durable ended-history receipt is
    /// being evaluated after its presence check. It is inert unless a test
    /// installs it.
    func setManagedDurableHistoryPresenceBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedDurableHistoryPresenceBarrier = barrier
    }

    func setManagedFinalizationPresenceBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedFinalizationPresenceBarrier = barrier
    }

    func setManagedSourceFactsReadBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedSourceFactsReadBarrier = barrier
    }

    func setManagedTerminateIntentBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedTerminateIntentBarrier = barrier
    }

    /// Controlled interleaving seams around the exact source-end admission. They
    /// are inert unless a test installs them.
    func setManagedSourceEndPreAdmissionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedSourceEndPreAdmissionBarrier = barrier
    }

    func setManagedSourceEndPostAdmissionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedSourceEndPostAdmissionBarrier = barrier
    }

    /// Controlled interleaving seam after the managed owner await and before the
    /// destructive admission. It is inert unless a test installs it.
    func setManagedSourceEndOwnerAdmissionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedSourceEndOwnerAdmissionBarrier = barrier
    }

    /// Controlled interleaving seams for target import publication. They are
    /// inert unless a test installs them.
    func setManagedImportStartBarrierForTesting(_ barrier: (@Sendable (TerminalSessionID) async throws -> Void)?) {
        managedImportStartBarrier = barrier
    }

    func setManagedImportPublicationBarrierForTesting(_ barrier: (@Sendable (TerminalSessionID) async throws -> Void)?) {
        managedImportPublicationBarrier = barrier
    }

    /// Controlled interleaving seams around the durable maintenance admission.
    /// They are inert unless a test installs them.
    func setMaintenancePreAdmissionBarrierForTesting(
        _ barrier: (@Sendable () async -> Void)?
    ) {
        maintenancePreAdmissionBarrier = barrier
    }

    func setMaintenancePostAdmissionBarrierForTesting(
        _ barrier: (@Sendable () async -> Void)?
    ) {
        maintenancePostAdmissionBarrier = barrier
    }

    func maintenanceFlightCountForTesting() -> Int { maintenanceFlights.count }

    /// In-flight source-end/import owner flights. Fixture teardown must join
    /// these before it can treat child completion as conclusive; the count is an
    /// observation of existing state, not a new cancellation path.
    func upgradeFlightCountsForTesting() -> (end: Int, import: Int, endJoins: Int, importJoins: Int) {
        (upgradeEndFlights.count, upgradeImportFlights.count,
         upgradeEndJoinCount, upgradeImportJoinCount)
    }

    func upgradeSubmissionCountsForTesting() -> (end: Int, importSpawn: Int) {
        (originalEndSubmissionCount, originalImportSpawnCount)
    }

    /// Fixture teardown joins the exact owner invocations before it touches the
    /// controlled children or their paths. It never cancels an admitted flight.
    func joinMaintenanceFlightsForTesting() async {
        let flights = Array(maintenanceFlights.values)
        for flight in flights { _ = try? await flight.task.value }
    }

    /// Fixture teardown joins already-started source-end/import owner flights so
    /// a cancelled or abandoned caller cannot leave local teardown work behind a
    /// path deletion. Callers register their tasks in the fixture; this only
    /// awaits the exact flights the owner already tracks.
    func joinUpgradeFlightsForTesting() async {
        let ends = Array(upgradeEndFlights.values)
        let imports = Array(upgradeImportFlights.values)
        for flight in ends { _ = try? await flight.task.value }
        for flight in imports { _ = try? await flight.task.value }
    }

    /// Controlled interleaving seam while the retirement decision is being
    /// persisted. It is inert unless a test installs it.
    func setManagedRetirementReceiptBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        managedRetirementReceiptBarrier = barrier
    }

    /// Controlled fault seam immediately after the retirement receipt is durable
    /// and before the local teardown. It is inert unless a test installs it.
    func setManagedRetirementPostReceiptBarrierForTesting(_ barrier: (@Sendable () async throws -> Void)?) {
        managedRetirementPostReceiptBarrier = barrier
    }

    /// Controlled interleaving seam between a committed stop's LAN fence and the
    /// awaited local teardown, so a test can prove the fence landed first.
    func setLANFenceBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        lanFenceBarrierForTesting = barrier
    }

    func hasSourceEndFenceForTesting() -> Bool { sourceEndFence != nil }
    func sourceEndWatermarkForTesting(_ id: TerminalSessionID) -> UInt64 {
        sourceEndPublicationStamps[id] ?? 0
    }

    /// Test visibility for the known-record cache; the durable catalogue remains
    /// the authoritative record set.
    func retainedTerminalIDsForTesting() -> Set<TerminalSessionID> { Set(known.keys) }
    func deferredFinalizationIDsForTesting() -> Set<TerminalSessionID> {
        Set(deferredFinalizations.keys)
    }

    func observeIfNeeded() {
        guard observation == nil, !stopped else { return }
        observation = Task { [weak self, local] in
            for await publication in await local.sessionPublications() {
                guard !Task.isCancelled else { break }
                await self?.received(publication)
            }
        }
    }

    /// Fixture-only quiescence. It detaches the owner process-end callback and
    /// joins the Local publication consumer and every already-scheduled
    /// process-end observation before a fixture terminates its own controlled
    /// child. Local's real child-reap state is untouched; production shutdown
    /// and normal publication semantics are unchanged.
    func quiesceObservationWritersForTesting() async {
        await local.setProcessEndObserver(nil)
        await local.finishSessionPublicationsForTesting()
        observation?.cancel()
        if let observation { await observation.value }
        // Keep the completed handle installed while already-queued process-end
        // callbacks drain. A queued `finalized` callback publishes, and
        // `publish` -> `sessions` -> `observeIfNeeded` would otherwise start a
        // new consumer that can observe the fixture-only child termination.
        if let barrier = processEndObservationDrainBarrier { await barrier() }
        await processEndObservations.joinAll()
        observation = nil
    }

    public func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        observeIfNeeded()
        if policy != nil { return try await create(spec, operationID: UUID()) }
        return try await spawn(spec, replacing: nil, reserved: nil)
    }

    /// Managed RPC retry identity. The request ID survives a lost reply, GUI
    /// reconnect and Host restart; it is never replaced with a fresh operation.
    public func create(_ spec: TerminalLaunchSpec, operationID: UUID) async throws -> TerminalSession {
        guard conversationCreateOperations[operationID] == nil else { throw HostLifecycleIssue.staleReview }
        observeIfNeeded()
        guard policy != nil else { return try await spawn(spec, replacing: nil, reserved: nil) }
        createOperations = createOperations.filter { $0.value.date.timeIntervalSinceNow > -120 }
        if let existing = createOperations[operationID] {
            guard existing.spec == spec else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
            return try await existing.task.value
        }
        guard createOperations.count < 2_048 else { throw TerminalHostError.tooManyTerminals }
        let task = Task { try await self.managedCreate(spec, operationID: operationID) }
        createOperations[operationID] = (spec, task, Date())
        do { return try await task.value }
        catch {
            // A failed task is never reused as if it were a durable success; a
            // retry consults the catalogue/directory intent instead.
            createOperations.removeValue(forKey: operationID)
            throw error
        }
    }

    func managedCreate(_ requested: TerminalLaunchSpec, operationID: UUID,
                               agentLaunch: HostAgentLaunch? = nil) async throws -> TerminalSession {
        guard let policy else { return try await spawn(requested, replacing: nil, reserved: nil) }
        let intent = try SessionStore.operationIntent(for: requested)
        if let existing = try store.operation(id: operationID) {
            guard existing.intent == intent else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
            switch existing.state {
            case .started:
                // A restart repairs the attempt that actually started. The
                // durable catalogue record carries the original executing
                // generation; the new process's generation is never substituted.
                let directoryOutcome = try await policy.allocation(id: operationID)?.outcome
                if case .ended = directoryOutcome {
                    if let current = try store.record(terminalID: existing.terminalID)?.terminal {
                        return current
                    }
                    if var session = existing.session {
                        if session.process.isLive {
                            session.process = .interrupted
                            session.retentionReason = .interrupted
                            session.retentionWarning = "The saved terminal attempt could not be confirmed"
                        }
                        return session
                    }
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
                }
                let attempt: HostReference
                if case .started(let recorded) = directoryOutcome {
                    attempt = recorded.host
                } else if let recorded = try durableAttemptReference(terminalID: existing.terminalID) {
                    attempt = recorded
                } else {
                    // Without a durable catalogue attempt there is no proof of
                    // which generation owned this process. Retain uncertainty
                    // instead of inventing a new attempt.
                    if directoryOutcome == nil {
                        do { try await policy.recordUnknown(operationID: operationID) }
                        catch { /* The original uncertainty is the actionable failure. */ }
                    }
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.targetOutcomeUnknown.rawValue)
                }
                try await publishInitialManagedAttempt(
                    recordID: existing.recordID, terminalID: existing.terminalID,
                    operationID: operationID,
                    session: try store.record(terminalID: existing.terminalID)?.terminal ?? existing.session,
                    attempt: attempt, catalogueStarted: true)
                if let current = try store.record(terminalID: existing.terminalID)?.terminal {
                    return current
                }
                if var session = existing.session {
                    if session.process.isLive {
                        session.process = .interrupted
                        session.retentionReason = .interrupted
                        session.retentionWarning = "The saved terminal attempt could not be confirmed"
                    }
                    return session
                }
                throw TerminalHostError.launchFailed(HostLifecycleIssue.targetOutcomeUnknown.rawValue)
            case .reserved, .unknown:
                throw TerminalHostError.launchFailed(HostLifecycleIssue.targetOutcomeUnknown.rawValue)
            case .ended:
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
        }
        // A directory reservation without a catalogue intent can only be the
        // remainder of an interrupted process-start. Adopt its identities so the
        // retry stays unknown instead of generating a different attempt.
        if let abandoned = try await policy.allocation(id: operationID) {
            _ = try store.beginOperation(id: operationID, recordID: abandoned.allocation.recordID,
                                         terminalID: abandoned.allocation.terminalID, intent: intent)
            do { try store.recordOperationOutcome(id: operationID, state: .unknown, session: nil) }
            catch { /* The unknown intent is already safe; the original failure is reported. */ }
            throw TerminalHostError.launchFailed(HostLifecycleIssue.targetOutcomeUnknown.rawValue)
        }

        let recordID = SessionRecordID(), terminalID = TerminalSessionID()
        _ = try store.beginOperation(id: operationID, recordID: recordID, terminalID: terminalID,
                                     intent: intent)
        do {
            _ = try await policy.reserveCreate(recordID: recordID, terminalID: terminalID,
                                               operationID: operationID)
        } catch {
            // The directory transaction is atomic: no capacity slot exists when
            // reservation fails. Retire this intent so it cannot suggest a spawn.
            do { try store.recordOperationOutcome(id: operationID, state: .ended, session: nil) }
            catch { /* Preserve the reservation failure that the client can act on. */ }
            throw error
        }
        return try await spawn(requested, replacing: nil,
                               reserved: (recordID, terminalID, operationID),
                               agentLaunch: agentLaunch)
    }

    /// The durable catalogue record was written before local process creation.
    /// Its generation is the exact attempt that produced the catalogue started
    /// outcome, including after a Host restart.
    private func durableAttemptReference(terminalID: TerminalSessionID) throws -> HostReference? {
        guard let record = try store.record(terminalID: terminalID) else { return nil }
        return HostReference(hostID: hostID, generation: record.generation)
    }

    /// Publish the first managed route before an observed exit may end the
    /// operation. `catalogueStarted` is true on restart repair, where the
    /// catalogue already contains the exact started attempt.
    private func publishInitialManagedAttempt(recordID: SessionRecordID,
                                              terminalID: TerminalSessionID,
                                              operationID: UUID,
                                              session: TerminalSession?,
                                              attempt: HostReference,
                                              catalogueStarted: Bool) async throws {
        guard let policy else { return }
        if !catalogueStarted {
            guard let session else { throw SessionStoreError.invalidRecord }
            try store.recordOperationOutcome(id: operationID, state: .started,
                                             session: operationSession(session))
        }
        try await policy.recordStarted(operationID: operationID, terminalID: terminalID,
                                       reference: attempt)
        if let barrier = managedInitialPublicationBarrier { await barrier() }
        try await policy.commitCreate(recordID: recordID, terminalID: terminalID,
                                      operationID: operationID)
        pendingInitialPublication.remove(terminalID)
        if let final = deferredFinalizations.removeValue(forKey: terminalID) {
            await endManagedAttempt(terminalID, current: final)
        }
    }

    func spawn(_ requested: TerminalLaunchSpec, replacing old: RetainedSession?,
               reserved: (recordID: SessionRecordID, terminalID: TerminalSessionID, operationID: UUID)? = nil,
               pinned: UUID? = nil, agentLaunch: HostAgentLaunch? = nil) async throws -> TerminalSession {
        guard !stopped else { throw HostFailureDiagnostics.notRunning("create.stopped", generation: generation, stopped: stopped) }
        await local.setProcessEndObserver { [weak self, processEndObservations] final, stamp, observed in
            processEndObservations.schedule { [weak self] in
                await self?.finalized(final, stamp: stamp, processEndObserved: observed)
            }
        }
        var spec = requested
        if let launchPreferences { spec.shellIntegrationEnabled = launchPreferences.load().shellIntegration }
        if let reference = spec.openCodeConfiguration { try OpenCodeConfigurationFile.validate(path: reference.path) }
        let id = reserved?.terminalID ?? TerminalSessionID()
        let intent = TerminalSession(id: id, title: spec.title, workingDirectory: spec.workingDirectory,
            harness: spec.startup?.harness ?? spec.harness, openCodeConfiguration: spec.openCodeConfiguration,
            recordID: reserved?.recordID ?? old?.id, metadata: old?.terminal.metadata, openCodeResume: old?.terminal.openCodeResume,
            claudeCodeSession: spec.claudeCodeSession)
        var record = RetainedSession(id: reserved?.recordID ?? old?.id ?? SessionRecordID(), generation: generation, terminal: intent,
                                     revision: (old?.revision ?? 0) + 1)
        try persist(record)
        known[id] = record
        if reserved != nil {
            pendingInitialPublication.insert(id)
            deferredFinalizations.removeValue(forKey: id)
        }
        let creationRevision = record.revision
        let created: TerminalSession
        do {
            if let agentLaunch {
                guard let agentLaunchAdapter else {
                    throw AgentOrchestrationError.unsupported
                }
                created = try await agentLaunchAdapter(spec, id, agentLaunch.orchestration)
            } else {
                created = try await local.create(spec, id: id, pinned: pinned)
            }
        } catch {
            pendingInitialPublication.remove(id)
            deferredFinalizations.removeValue(forKey: id)
            record.terminal.process = .failedToStart(reason: "The terminal could not be started")
            record.terminal.retentionReason = .failedToStart
            known[id] = record
            var outcomeWarning: String?
            if let reserved {
                do { try store.recordOperationOutcome(id: reserved.operationID, state: .unknown, session: nil) }
                catch { outcomeWarning = "The terminal's allocation outcome could not be saved" }
                do { try await policy?.recordUnknown(operationID: reserved.operationID) }
                catch { outcomeWarning = "The terminal's allocation outcome could not be saved" }
            }
            if let outcomeWarning { record.terminal.retentionWarning = outcomeWarning }
            do { try persist(record) }
            catch { record.terminal.retentionWarning = "Recovery information could not be saved" }
            publish()
            throw error
        }
        record = known[id] ?? record
        // The process may have exited before this actor resumed. A newer
        // retained/finalized record must not be replaced by the initial running
        // snapshot returned by the local create call.
        if record.revision == creationRevision {
            record.terminal = projected(created, previous: record.terminal)
            record.revision += 1
            do { try persist(record) }
            catch { record.terminal.retentionWarning = "Recovery information could not be saved" }
        }
        known[id] = record
        if let old { known.removeValue(forKey: old.terminal.id) }
        publish()
        if let reserved {
            do {
                try await publishInitialManagedAttempt(
                    recordID: reserved.recordID, terminalID: id, operationID: reserved.operationID,
                    session: record.terminal,
                    attempt: HostReference(hostID: hostID, generation: record.generation),
                    catalogueStarted: false)
            } catch {
                // The live terminal remains owned and visible. A retry queries
                // the durable outcome instead of spawning a second process.
                if var visible = known[id] {
                    visible.terminal.retentionWarning = "The terminal's allocation outcome could not be saved"
                    known[id] = visible
                    publish()
                }
                throw error
            }
        }
        return known[id]?.terminal ?? record.terminal
    }

    func persist(_ record: RetainedSession,
                 processEndObserved: Bool = false,
                 reconcileAgentPermissions: Bool = false) throws {
        var safe = record
        // OSC titles may contain a shell command. Only explicit custom names are durable.
        safe.terminal.title = safe.terminal.harness.launchCommand ?? "Shell"
        safe.terminal.retentionWarning = nil
        safe.terminal.openCodeNativeTabs = nil
        safe.terminal.openCodeAttention = nil
        // Attention text may include a tool command or provider error; keep only its sequence/status.
        safe.terminal.activity?.status.attention = nil
        if reconcileAgentPermissions, store.supportsAgentOrchestration,
           let attention = record.terminal.openCodeAttention,
           let tabs = record.terminal.openCodeNativeTabs,
           try store.agentChildMain(record.id) != nil {
            try store.agentTransaction {
                try store.save(safe, processEndObserved: processEndObserved)
                try store.recordAgentPermissionProjection(record, attention: attention, tabs: tabs)
            }
        } else {
            try store.save(safe, processEndObserved: processEndObserved)
        }
    }

    /// The managed operation table stores only catalogue identity/metadata; never
    /// attention text, live tabs or the ephemeral title a program can set.
    func operationSession(_ terminal: TerminalSession) -> TerminalSession {
        var safe = terminal
        safe.title = safe.harness.launchCommand ?? "Shell"
        safe.retentionWarning = nil
        safe.openCodeNativeTabs = nil
        safe.openCodeAttention = nil
        // Current status/result/attention belongs to the live catalogue and
        // status history, never to a durable operation row.
        safe.activity = nil
        return safe
    }

    func projected(_ current: TerminalSession, previous: TerminalSession) -> TerminalSession {
        var result = current
        result.recordID = previous.recordID
        result.harness = previous.harness
        // The terminal owner already qualifies admitted shutdown in its snapshot.
        result.recoveryHarness = current.recoveryHarness ?? previous.recoveryHarness
        result.metadata = previous.metadata ?? SessionMetadata()
        result.retentionReason = previous.retentionReason
        // A replacement PTY receives its own verified snapshot; falling back to
        // the previous record would resurrect a conversation the user did not
        // explicitly restore.
        result.claudeCodeSession = current.claudeCodeSession
        result.openCodeConversationTabs = current.openCodeConversationTabs ?? previous.openCodeConversationTabs
        // An observed native tab list makes nil authoritative Home, even when empty.
        result.openCodeConversationSelected = current.surface == .conversation && current.openCodeConversationTabs != nil
            ? current.openCodeConversationSelected
            : current.openCodeConversationSelected ?? previous.openCodeConversationSelected
        if current.activity?.harness == .opencode, current.activity?.ended == false, current.harnessSessionID == nil {
            result.openCodeResume = current.openCodeResume
        } else { result.openCodeResume = current.openCodeResume ?? previous.openCodeResume }
        result.metadata?.read.observe(current.activity, previous: previous.activity, at: Date())
        if !result.process.isLive, result.retentionReason == nil { result.retentionReason = .naturalExit }
        return result
    }

    func finalized(_ current: TerminalSession, stamp: UInt64,
                   processEndObserved: Bool) async {
        guard !stopped else { return }
        if let barrier = managedFinalizationBarrier { await barrier(current.id) }
        guard !stopped else { return }
        if let barrier = managedFinalizationWriteBarrier { await barrier() }
        if known[current.id] == nil {
            // The runtime keeps only a bounded ended-record cache, so the known
            // entry can disappear while this callback is queued. Reload the
            // exact durable managed attempt instead of dropping the
            // authoritative end. Nonmanaged catalogues have no operation row
            // and already persisted the end through `received`.
            guard policy != nil, let durable = await finalizationRecord(current) else { return }
            known[current.id] = durable
        }
        var observation = SourceFactObservation(
            session: current, stamp: stamp,
            processEndObserved: processEndObserved)
        var preserveReviewedFacts = false
        if stamp < (sourceEndPublicationStamps[current.id] ?? 0) {
            if let live = await local.sourceEndLiveStateIfPresent(current.id) {
                observation = SourceFactObservation(
                    session: live.session, stamp: live.stamp,
                    processEndObserved: live.processEndObserved)
            } else {
                preserveReviewedFacts = true
            }
            if let barrier = managedFinalizationPresenceBarrier { await barrier() }
            // The owner/presence read suspended this writer. A later turn may
            // have committed newer facts; keep this observation only while it
            // still covers that watermark.
            if observation.stamp < (sourceEndPublicationStamps[current.id] ?? 0) {
                preserveReviewedFacts = true
            }
        }
        let record: RetainedSession
        do {
            guard let committed = try commitSourceFactObservation(
                observation, terminalID: current.id,
                preserveReviewedFacts: preserveReviewedFacts) else { return }
            record = committed
        } catch {
            // A storage failure must not claim the end was recorded. Preserve the
            // visible intent and keep the operation/capacity unresolved.
            guard var visible = known[current.id] else { return }
            visible.terminal.process = current.process
            visible.terminal.retentionReason = current.retentionReason ?? visible.terminal.retentionReason
            visible.terminal.retentionWarning = "Recovery information could not be saved"
            known[current.id] = visible; publish()
            holdFinalizationIfPublishing(current)
            return
        }
        publish()
        guard holdFinalizationIfPublishing(current) == false else { return }
        await endManagedAttempt(current.id, current: record.terminal)
    }

    /// One owner or publication observation of a terminal, with the fact stamp
    /// that observation actually carries.
    struct SourceFactObservation: Sendable {
        let session: TerminalSession
        let stamp: UInt64
        /// True only for the actual owner child-reap observation; a publication
        /// of a non-live projection is not proof.
        let processEndObserved: Bool
    }

    /// Merges one observation into the LATEST durable record and commits it in
    /// this single synchronous turn. Callers reload nothing themselves: the
    /// durable row is read here, after every suspension, so a record or
    /// watermark captured before an await can never be written back.
    ///
    /// Invariants:
    /// - the publication watermark never decreases;
    /// - an observation below the current watermark only contributes its
    ///   status/process facts, never reviewed recovery facts;
    /// - durable metadata (the catalogue's authority) is never replaced by a
    ///   publication or owner snapshot.
    @discardableResult
    func commitSourceFactObservation(_ observation: SourceFactObservation,
                                     terminalID: TerminalSessionID,
                                     preserveReviewedFacts: Bool = false) throws -> RetainedSession? {
        guard var record = try store.record(terminalID: terminalID) else {
            known.removeValue(forKey: terminalID)
            return nil
        }
        guard record.terminal.id == terminalID else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        // No later publication can make the same observed PTY lifetime live
        // again. In particular a queued snapshot cannot undo a reconciled exit
        // while its directory commit or catalogue purge is in flight.
        if policy != nil, case .exited = record.terminal.process,
           observation.session.process.isLive,
           try store.hasObservedProcessEnd(recordID: record.id, terminalID: terminalID,
               host: HostReference(hostID: hostID, generation: record.generation)) {
            return record
        }
        let watermark = sourceEndPublicationStamps[terminalID] ?? 0
        let stale = preserveReviewedFacts || observation.stamp < watermark
        var facts = observation.session
        if stale { facts = preservingSourceEndFacts(in: facts, from: record.terminal) }
        var next = projected(facts, previous: record.terminal)
        if stale { next = preservingSourceEndFacts(in: next, from: record.terminal) }
        let latestReport = known[terminalID]?.terminal.openCodeNativeTabs
        let currentReport = next.openCodeNativeTabs
        let olderReport = latestReport.map { latest in
            currentReport.map { $0.bridgeID != latest.bridgeID || $0.reportSequence < latest.reportSequence } ?? true
        } ?? false
        if olderReport, next.process.isLive {
            next.openCodeNativeTabs = latestReport
            next.openCodeAttention = known[terminalID]?.terminal.openCodeAttention
        }
        if pendingSurfacePublications.contains(record.id), pendingInitialPublication.contains(terminalID), next.process.isLive {
            // Local observations are not the replacement's final service authorization.
            next.process = record.terminal.process
            next.retentionReason = record.terminal.retentionReason
        }
        sourceEndPublicationStamps[terminalID] = max(watermark, observation.stamp)
        guard next != record.terminal else { return record }
        record.terminal = next
        record.revision += 1
        do {
            try persist(record, processEndObserved: observation.processEndObserved,
                        reconcileAgentPermissions: !stale && !olderReport && record.generation == generation)
        } catch {
            record.terminal.retentionWarning = "Recovery information could not be saved"
            known[terminalID] = record
            publish()
            throw error
        }
        known[terminalID] = record
        return record
    }

    private enum ManagedEndBinding: Equatable {
        case catalogue(SessionStore.CatalogueOperation)
        case replacement(SessionStore.SurfaceReplacementAttempt)

        var operationID: UUID {
            switch self {
            case .catalogue(let operation): operation.id
            case .replacement(let attempt): attempt.request.id
            }
        }
    }

    /// A surface successor has its own allocation, not a catalogue create
    /// operation. Corroborate both journals and the exact current route before
    /// forwarding an owner observation to the directory's transactional arbiter.
    private func managedEndBinding(_ record: RetainedSession) async throws -> ManagedEndBinding? {
        guard record.terminal.recordID == record.id,
              try !store.isAttemptTransferred(terminalID: record.terminal.id) else { return nil }
        if let id = try store.operationID(terminalID: record.terminal.id) {
            guard let operation = try store.operation(id: id), operation.recordID == record.id,
                  operation.terminalID == record.terminal.id else { return nil }
            return .catalogue(operation)
        }
        guard let policy,
              let allocation = try await policy.attemptState(recordID: record.id, terminalID: record.terminal.id),
              let localAttempt = try store.surfaceReplacementAttempt(allocation.operationID),
              localAttempt.phase == .published,
              var state = try await policy.surfaceReplacement(allocation.operationID) else { return nil }
        let request = localAttempt.request
        let terminal = HostedTerminalReference(
            host: HostReference(hostID: hostID, generation: record.generation), terminalID: record.terminal.id)
        guard request.id == allocation.operationID, request.build == policy.build,
              request.source.recordID == record.id, request.replacementID == record.terminal.id,
              request.replacementRoute.current == terminal,
              request.destination == (record.terminal.surface ?? .tui),
              state.request == request, let prepared = localAttempt.prepared,
              state.prepared == prepared, prepared.replacement == terminal,
              prepared.context.recordID == record.id else { return nil }
        if state.phase == .committed {
            // Join the already-owned, cancellation-independent source cleanup;
            // a failed or missing completion must retain both charges.
            guard let completion = operations[request.id] else { return nil }
            _ = try await completion.value
            guard let completed = try await policy.surfaceReplacement(request.id) else { return nil }
            state = completed
        }
        guard state.phase == .completed, state.request == request, state.prepared == prepared,
              try await policy.route(recordID: record.id) == request.replacementRoute,
              let latest = try store.record(terminalID: terminal.terminalID),
              latest.id == record.id, latest.generation == record.generation,
              try store.surfaceReplacementAttempt(request.id) == localAttempt,
              try !store.isAttemptTransferred(terminalID: terminal.terminalID) else { return nil }
        switch allocation.outcome {
        case .started(let owner): guard owner == terminal else { return nil }
        case .ended: break // The journals/route still bind the exact original owner.
        case .unknown, nil: return nil
        }
        return .replacement(localAttempt)
    }

    /// Reload finalization state from the catalogue when the bounded runtime
    /// cache no longer has the record. A pending first publication keeps its
    /// identity until that route commits; afterwards the operation, record,
    /// owner and transferred-attempt marker must all still describe this exact
    /// attempt. Failures leave the operation/capacity unresolved rather than
    /// claiming a successful end.
    private func finalizationRecord(_ current: TerminalSession) async -> RetainedSession? {
        do {
            guard let durable = try store.record(terminalID: current.id),
                  durable.terminal.id == current.id,
                  durable.terminal.recordID == durable.id,
                  let binding = try await managedEndBinding(durable),
                  try store.isAttemptTransferred(terminalID: current.id) == false else { return nil }
            if pendingInitialPublication.contains(current.id) {
                // The route and directory started outcome may not exist yet.
                // Preserve the exit until publication acknowledges that start.
                guard durable.generation == generation else { return nil }
                return durable
            }
            guard let policy else { return nil }
            if case .catalogue = binding {
                guard let outcome = try await policy.operationOutcome(id: binding.operationID) else { return nil }
                switch outcome {
                case .started(let reference):
                    // The durable attempt generation, not this process's current
                    // generation, is authoritative across a same-Host restart.
                    guard reference.terminalID == current.id,
                          reference.host.hostID == hostID,
                          reference.host.generation == durable.generation else { return nil }
                case .ended:
                    return nil
                case .unknown:
                    break
                }
            }
            try await validateManagedOwner(durable.id, current.id)
            guard let latest = try store.record(terminalID: current.id),
                  latest.id == durable.id,
                  latest.terminal.id == current.id,
                  latest.generation == durable.generation,
                  try await managedEndBinding(latest) == binding,
                  try store.isAttemptTransferred(terminalID: current.id) == false else { return nil }
            return latest
        } catch {
            // A storage/directory failure is not an acknowledged end. The
            // catalogue operation and counted directory slot remain visible
            // until an authoritative finalization can be established.
            return nil
        }
    }

    /// An observed exit is retained until the managed create has durably
    /// published its first route. Ending before that would release capacity and
    /// leave a catalogue record with no route to validate metadata or forget.
    @discardableResult
    private func holdFinalizationIfPublishing(_ current: TerminalSession) -> Bool {
        guard pendingInitialPublication.contains(current.id) else { return false }
        deferredFinalizations[current.id] = current
        return true
    }

    /// Metadata authority is the durable owning Host plus the catalogue's current
    /// attempt. A transferred attempt is refused even before its route changes.
    private func validateManagedOwner(_ recordID: SessionRecordID, _ terminalID: TerminalSessionID) async throws {
        guard let policy else { return }
        try await policy.validateOwner(recordID: recordID, terminalID: terminalID)
        if try store.isAttemptTransferred(terminalID: terminalID) {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
    }

    func requireManagedOwner(for id: TerminalSessionID) async throws {
        guard policy != nil else { return }
        guard let record = try known[id] ?? store.record(terminalID: id) else {
            throw TerminalHostError.unknownTerminal
        }
        try await validateManagedOwner(record.id, id)
    }
    /// Exact durable-attempt proof shared by LAN attach and preview. Local
    /// metadata may follow a HostID across restarts, so the looser
    /// `requireManagedOwner` is not enough before terminal content is observed.
    /// An unmanaged host has no durable attempt to prove.
    func requireRemoteAttempt(recordID: SessionRecordID?,
                              for id: TerminalSessionID) async throws {
        guard let policy else { return }
        guard let recordID else { throw TerminalHostError.unknownTerminal }
        do {
            // The durable record is read first: removing a live record is not a
            // catalogue transaction, so its absence must fail as unknownTerminal
            // rather than leak the directory's lower-level store error.
            guard let durable = try store.record(terminalID: id),
                  durable.id == recordID, durable.generation == generation,
                  durable.terminal.id == id, durable.terminal.recordID == recordID,
                  try !store.isAttemptTransferred(terminalID: id) else {
                throw TerminalHostError.unknownTerminal
            }
            try await policy.validateCurrentAttempt(recordID: recordID,
                                                    terminalID: id, generation: generation)
        } catch let issue as TerminalHostError {
            throw issue
        } catch {
            // A missing or re-owned route surfaces as the directory's lower-level
            // error; remote observation only exposes an unavailable attempt.
            throw TerminalHostError.unknownTerminal
        }
    }

    /// The owner observed the process end. That acknowledged outcome releases the
    /// directory slot; a storage failure remains visible on the retained record.
    func endManagedAttempt(_ id: TerminalSessionID, current: TerminalSession) async {
        guard let policy else { return }
        do {
            guard let record = try store.record(terminalID: id),
                   record.terminal.id == id,
                   let binding = try await managedEndBinding(record) else { return }
            let attempt = HostReference(hostID: hostID, generation: record.generation)
            // The durable observed row, not the current projection, is the
            // owner's positive evidence. A bare `.exited` projection or a
            // missing row leaves the operation and its charge unresolved.
            guard try store.hasObservedProcessEnd(
                recordID: record.id, terminalID: id, host: attempt) else {
                return
            }
            if case .catalogue = binding {
                try store.recordOperationOutcome(id: binding.operationID, state: .ended,
                                                 session: operationSession(current))
            }
            try await policy.recordOwnerObservedEnd(HostOwnerObservedProcessEnd(
                recordID: record.id, operationID: binding.operationID,
                terminal: HostedTerminalReference(host: attempt, terminalID: id)))
        } catch {
            if var visible = known[id] {
                visible.terminal.retentionWarning = "The terminal's allocation outcome could not be saved"
                known[id] = visible
                publish()
            }
        }
    }

    /// Retain exact positive ordinary-end proof for the original attempt. This
    /// runs only after the caller observed the real PTY end and persisted
    /// canonical confirmed cleanup. A missing operation or a non-clean attempt
    /// produces no fact; a directory/storage failure is surfaced rather than
    /// converted into a visible success.
    func publishOrdinaryEndFact(recordID: SessionRecordID,
                                        terminalID: TerminalSessionID,
                                        generation: UUID) async throws {
        guard let policy else { return }
        guard let record = try store.record(terminalID: terminalID), record.id == recordID,
              record.generation == generation,
              let binding = try await managedEndBinding(record) else {
            return
        }
        let host = HostReference(hostID: hostID, generation: generation)
        guard try store.attemptCleanup(recordID: recordID, terminalID: terminalID,
                                       host: host) == .confirmed,
              try store.hasObservedProcessEnd(recordID: recordID,
                                              terminalID: terminalID,
                                              host: host) else {
            return
        }
        if let record = try store.record(terminalID: terminalID), record.id == recordID {
            // A normal single End observes the end before its final catalogue
            // publication turn. Record the durable operation end first; this is
            // idempotent when finalization already ran.
            await endManagedAttempt(terminalID, current: record.terminal)
        }
        try await policy.recordOrdinaryEnd(HostOrdinaryEndFact(
            recordID: recordID, operationID: binding.operationID,
            terminal: HostedTerminalReference(host: host, terminalID: terminalID)))
    }

    private func received(_ publication: HostSessionPublication) async {
        guard !stopped else { return }
        if let barrier = managedPublicationBarrier { await barrier() }
        for published in publication.sessions {
            guard known[published.id] != nil else { continue }
            var observation = SourceFactObservation(
                session: published, stamp: publication.sourceStamps[published.id] ?? 0,
                processEndObserved: publication.processEndObserved.contains(published.id))
            var preserveReviewedFacts = false
            do {
                if observation.stamp < (sourceEndPublicationStamps[published.id] ?? 0) {
                    // The publication predates facts already reconciled from the
                    // owner. Prefer the owner's current facts; otherwise retain the
                    // exact recovery target while keeping its valid status/process.
                    if let live = try await local.surfaceSourceEndLiveStateIfPresent(published.id) {
                        observation = SourceFactObservation(
                            session: live.session, stamp: live.stamp,
                            processEndObserved: live.processEndObserved)
                    } else {
                        preserveReviewedFacts = true
                    }
                    if let barrier = managedPublicationOwnerReadBarrier { await barrier() }
                    if observation.stamp < (sourceEndPublicationStamps[published.id] ?? 0) {
                        preserveReviewedFacts = true
                    }
                }
                _ = try commitSourceFactObservation(
                    observation, terminalID: published.id,
                    preserveReviewedFacts: preserveReviewedFacts)
            } catch {
                if var visible = known[published.id] {
                    visible.terminal.retentionWarning = "Recovery information could not be saved"
                    known[published.id] = visible
                }
            }
        }
        let present = Set(publication.sessions.map(\.id))
        known = known.filter { present.contains($0.key) || $0.value.terminal.process.isLive || $0.value.terminal.retentionWarning != nil }
        publish()
        if let barrier = managedPublicationCompletionBarrier { await barrier() }
    }

    /// The reviewed recovery target fields. A stale publication may carry valid
    /// status/process facts, but never replaces these newer owner facts.
    private func preservingSourceEndFacts(in session: TerminalSession,
                                          from source: TerminalSession) -> TerminalSession {
        var result = session
        result.harness = source.harness
        result.recoveryHarness = source.recoveryHarness
        result.workingDirectory = source.workingDirectory
        result.openCodeConfiguration = source.openCodeConfiguration
        result.harnessSessionID = source.harnessSessionID
        result.openCodeResume = source.openCodeResume
        result.claudeCodeSession = source.claudeCodeSession
        result.surface = source.surface
        result.openCodeConversationTabs = source.openCodeConversationTabs
        result.openCodeConversationSelected = source.openCodeConversationSelected
        return result
    }

    public func sessions() -> [TerminalSession] {
        observeIfNeeded()
        scheduleCommittedSurfaceReconciliation()
        do {
            var result: [TerminalSession] = []
            for offset in stride(from: 0, to: historyLimit, by: 200) {
                let page = try store.page(limit: min(200, historyLimit - offset), offset: offset)
                result += page.map {
                    var terminal = known[$0.terminal.id]?.terminal ?? $0.terminal
                    if pendingSurfacePublications.contains($0.id) { terminal.process = .unavailable }
                    return terminal
                }
                if page.count < 200 { break }
            }
            lastCatalogue = result
            return result.sorted { $0.createdAt < $1.createdAt }
        } catch {
            return lastCatalogue.map { session in
                var warned = session; warned.retentionWarning = "The saved catalogue is unavailable"; return warned
            }
        }
    }

    public func sessionUpdates() -> AsyncStream<[TerminalSession]> {
        observeIfNeeded()
        let id = UUID(), pair = AsyncStream<[TerminalSession]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = pair.continuation
        pair.continuation.yield(sessions())
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return pair.stream
    }

    private func unsubscribe(_ id: UUID) { subscribers.removeValue(forKey: id) }
    func publish() { let value = sessions(); for subscriber in subscribers.values { subscriber.yield(value) } }

    public func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        guard let initial = try known[id] ?? store.record(terminalID: id) else {
            throw TerminalHostError.unknownTerminal
        }
        var record = try await mutationRecordAfterOwnershipValidation(initial, id: id)
        var metadata = record.terminal.metadata ?? SessionMetadata()
        mutation.apply(to: &metadata, activity: record.terminal.activity)
        guard metadata != record.terminal.metadata else { return }
        record.terminal.metadata = metadata; record.revision += 1
        try persist(record)
        if known[id] != nil { known[id] = record }
        publish()
    }

    public func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws {
        guard let initial = try store.record(terminalID: id) else {
            throw TerminalHostError.unknownTerminal
        }
        var record = try await mutationRecordAfterOwnershipValidation(initial, id: id)
        record.terminal.metadata = metadata; record.revision += 1
        try persist(record)
        if known[id] != nil { known[id] = record }
        publish()
    }

    /// A locally admitted maintenance execution owns this exact attempt until
    /// its outcome is published. The permit excludes conflicting mutations,
    /// recovery, upgrade and forget calls; unrelated records stay independent.
    func requireNoMaintenanceMutation(
        recordID: SessionRecordID,
        allowing permit: MaintenanceMutationPermit? = nil
    ) throws {
        if let existing = maintenanceMutationPermits[recordID], existing != permit {
            throw TerminalHostError.launchFailed(
                HostLifecycleIssue.cleanupIncomplete.rawValue)
        }
    }

    /// Revalidate every selected exact attempt. A missing record for any selected
    /// terminal fails the whole operation; it never degrades to a bare-ID or
    /// partial-batch fallback.
    private func requireSelectedAttemptsUnmodified(
        _ ids: [TerminalSessionID],
        allowing permit: MaintenanceMutationPermit?
    ) throws {
        for id in ids {
            guard let record = try known[id] ?? store.record(terminalID: id) else {
                throw TerminalHostError.notRunning
            }
            try requireNoMaintenanceMutation(recordID: record.id, allowing: permit)
        }
    }

    /// Ownership validation suspends across actor/SQLite work. The source-end
    /// fence and exact maintenance permit are also checked again after every
    /// suspension: a mutation that began before admission must not resume and
    /// replace the context that admission already reviewed.
    private func mutationRecordAfterOwnershipValidation(_ initial: RetainedSession,
                                                        id: TerminalSessionID) async throws -> RetainedSession {
        guard policy != nil else { return initial }
        guard sourceEndFence != initial.id else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        try requireNoMaintenanceMutation(recordID: initial.id)
        try await validateManagedOwner(initial.id, id)
        guard sourceEndFence != initial.id else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        try requireNoMaintenanceMutation(recordID: initial.id)
        if let barrier = managedMutationValidationBarrier { await barrier() }
        guard sourceEndFence != initial.id else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        try requireNoMaintenanceMutation(recordID: initial.id)
        guard let latest = try store.record(terminalID: id), latest.id == initial.id,
              latest.terminal.id == id else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        if try store.isAttemptTransferred(terminalID: id) {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        return latest
    }

    public func terminate(_ id: TerminalSessionID) async throws {
        var admitted: Set<SessionRecordID> = []
        defer { endingRecords.subtract(admitted) }
        let targets = try await resolveEndTargets([id], admitted: &admitted)
        guard let target = targets.first else { throw HostFailureDiagnostics.notRunning("terminate.noTarget", terminal: id, generation: generation) }
        try await terminateResolved(target)
    }

    /// Cancels and joins an in-flight switch for each requested record, then resolves the
    /// exact durable terminal lifetime that End must target. A committed successor is
    /// never discarded; a cancelled provisional switch releases its lease in the task.
    private func resolveEndTargets(_ ids: [TerminalSessionID],
                                   admitted: inout Set<SessionRecordID>) async throws -> [TerminalSessionID] {
        var targets: [TerminalSessionID] = []
        for id in ids {
            let recordID: SessionRecordID
            if let record = known[id] {
                recordID = record.id
            } else if let context = switchContexts.values.first(where: { $0.sourceID == id }) {
                recordID = context.recordID
            } else if let record = try store.record(terminalID: id) {
                recordID = record.id
            } else {
                throw HostFailureDiagnostics.notRunning("resolveEndTargets.recordMissing", terminal: id, generation: generation)
            }
            // Claim the record before the first suspension. A duplicate End must not
            // steal or remove this fence while the active switch is cancelled and joined.
            let claimed = endingRecords.insert(recordID).inserted
            guard claimed else { throw TerminalHostError.stillRunning }
            // The outer End releases only its own admissions, including partial resolution
            // failures, after all local cleanup and durable updates have finished.
            admitted.insert(recordID)

            var active: (operationID: UUID, task: Task<TerminalSession, any Error>)?
            if let operationID = switchOperations[recordID], let task = operations[operationID] {
                active = (operationID, task)
                task.cancel()
                let result = await task.result
                if switchSuccessors[operationID] != nil, case .failure(let error) = result {
                    // Committed ownership cannot resolve End until its independently
                    // owned finalization confirms source cleanup. Retain failures.
                    throw error
                }
            }
            guard let resolved = try store.record(id: recordID) else { throw HostFailureDiagnostics.notRunning("resolveEndTargets.durableMissing", terminal: id, generation: generation) }
            let targetID: TerminalSessionID
            if let active {
                if let successor = switchSuccessors[active.operationID] {
                    // Only the exact committed successor of the operation that was active
                    // when End was admitted may be targeted, never a later lifetime.
                    guard resolved.terminal.id == successor else { throw HostFailureDiagnostics.notRunning("resolveEndTargets.successorMismatch", request: active.operationID, terminal: id, generation: generation, state: resolved.terminal.process) }
                    targetID = successor
                } else {
                    // Cancelled before its commit: only the captured source lifetime remains.
                    guard resolved.terminal.id == id else { throw HostFailureDiagnostics.notRunning("resolveEndTargets.cancelledSourceMismatch", request: active.operationID, terminal: id, generation: generation, state: resolved.terminal.process) }
                    targetID = id
                }
            } else {
                // No active context: resolve only the client's exact durable lifetime.
                guard resolved.terminal.id == id else { throw HostFailureDiagnostics.notRunning("resolveEndTargets.lifetimeMismatch", terminal: id, generation: generation, state: resolved.terminal.process) }
                targetID = id
            }
            let live = await local.surfaceSession(targetID)
            guard live?.process.isLive == true else { throw HostFailureDiagnostics.notRunning("resolveEndTargets.notLive", terminal: targetID, generation: generation, state: live?.process) }
            if !targets.contains(targetID) { targets.append(targetID) }
        }
        return targets
    }

    func terminateResolved(_ id: TerminalSessionID, acceptingNaturalPTYExit: Bool = false) async throws {
        guard sourceEndFence == nil else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.cleanupIncomplete.rawValue)
        }
        try await requireManagedOwner(for: id)
        if let policy, let conversation = try store.record(terminalID: id), conversation.terminal.surface == .conversation {
            try await endManagedConversation(conversation, reason: .userEnded, policy: policy)
            return
        }
        let attempt: RetainedSession?
        if let policy {
            attempt = try known[id] ?? store.record(terminalID: id)
            guard let attempt else { throw TerminalHostError.unknownTerminal }
            try requireNoMaintenanceMutation(recordID: attempt.id)
            let host = HostReference(hostID: hostID, generation: attempt.generation)
            if try store.attemptCleanup(
                recordID: attempt.id, terminalID: id, host: host) == .unconfirmed {
                // The owned execution cleanup already failed for this exact
                // attempt. An empty lease/cache on retry is not affirmative
                // proof; keep the failure sticky. The local end is still
                // submitted so an explicitly requested TUI ends, but it can
                // never be promoted to `.confirmed`.
                try? await local.terminate(id)
                throw TerminalHostError.launchFailed(
                    HostLifecycleIssue.sourceEndUnconfirmed.rawValue)
            }
            // Persist the exact ordinary destructive intent before the only
            // destructive local call. A crash or indeterminate handoff can
            // never turn this attempt into ordinary interrupted history.
            do {
                try await policy.recordAttemptEndIntent(
                    recordID: attempt.id, terminalID: id, host: host)
            } catch {
                // The exact callback may have ended the allocation before the
                // intent transaction. The composed caller will verify the exit
                // and revalidate route/cleanup before doing any deletion.
                if acceptingNaturalPTYExit, await local.observedPTYExit(id) { return }
                throw error
            }
            try requireNoMaintenanceMutation(recordID: attempt.id)
            if let barrier = managedTerminateIntentBarrier { await barrier() }
            try requireNoMaintenanceMutation(recordID: attempt.id)
            if acceptingNaturalPTYExit {
                if await local.observedPTYExit(id) { return }
                try requireNoMaintenanceMutation(recordID: attempt.id)
                guard sourceEndFence == nil else { throw HostLifecycleIssue.cleanupIncomplete }
                // The callback may have caught up during the owner read.
                if known[id]?.terminal.process.isLive != true { return }
            }
        } else {
            attempt = nil
        }
        do {
            try markEnding(id, reason: .userEnded)
        } catch {
            // The durable intent is shared by every caller for this attempt.
            // One caller's local projection/persistence failure cannot prove
            // that no other caller executed or still owns the destructive step.
            // Retain the uncertainty; only an actual owner-observed end resolves
            // it. The availability cost is an unresolved charge until then.
            throw error
        }
        if let attempt {
            // Persist the owned-cleanup intent before the destructive PTY step.
            // A cleanup failure leaves this exact attempt unconfirmed and cannot
            // authorize a later historical replacement.
            try store.recordAttemptCleanup(
                recordID: attempt.id, terminalID: id,
                host: HostReference(hostID: hostID, generation: attempt.generation),
                state: .unconfirmed)
        }
        try await local.terminate(id)
        if let attempt {
            // `local.terminate` submits the destructive step; it returns while
            // the PTY is still `.terminating`. Confirmation requires the actual
            // owner-observed end, never the submission.
            if acceptingNaturalPTYExit {
                let live = try await local.waitForRetiredPTY(id)
                try commitSourceFactObservation(SourceFactObservation(
                    session: live.session, stamp: live.stamp, processEndObserved: true), terminalID: id)
            } else {
                guard await terminalEndAcknowledged([id]) else {
                    throw TerminalHostError.launchFailed("Some terminals are still ending")
                }
            }
            try store.recordObservedProcessEnd(
                recordID: attempt.id, terminalID: id,
                host: HostReference(hostID: hostID, generation: attempt.generation))
            try store.recordAttemptCleanup(
                recordID: attempt.id, terminalID: id,
                host: HostReference(hostID: hostID, generation: attempt.generation),
                state: .confirmed)
            try await publishOrdinaryEndFact(
                recordID: attempt.id, terminalID: id,
                generation: attempt.generation)
        }
    }

    /// An ended terminal must be positively present and non-live. A missing
    /// cache row, an empty list or a still-`.terminating` process is not an end.
    private func terminalEndAcknowledged(_ ids: [TerminalSessionID],
                                         attempts: Int = 90) async -> Bool {
        for _ in 0..<attempts {
            let ended = Set(await local.sessions()
                .filter { !$0.process.isLive }.map(\.id))
            if ids.allSatisfy({ ended.contains($0) }) { return true }
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return false }
        }
        return false
    }

    func markEnding(_ id: TerminalSessionID, reason: SessionRetentionReason) throws {
        guard var record = known[id], record.terminal.process.isLive else { throw HostFailureDiagnostics.notRunning("markEnding.notLive", terminal: id, generation: generation, state: known[id]?.terminal.process) }
        if sourceEndFence != record.id {
            record.terminal.recoveryHarness = record.terminal.recoveryHarness ?? record.terminal.activity.map { $0.ended ? .shell : $0.harness } ?? record.terminal.harness
        }
        record.terminal.retentionReason = reason; record.revision += 1
        try persist(record); known[id] = record
    }

    public func terminateForQuit(_ ids: [TerminalSessionID]) async throws {
        var admitted: Set<SessionRecordID> = []
        defer { endingRecords.subtract(admitted) }
        let targets = try await resolveEndTargets(ids, admitted: &admitted)
        guard targets.allSatisfy({ known[$0]?.terminal.process.isLive == true }) else { throw HostFailureDiagnostics.notRunning("terminateForQuit.targetsNotLive", generation: generation, count: targets.count) }
        guard sourceEndFence == nil else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.cleanupIncomplete.rawValue)
        }
        for id in targets {
            let record = try known[id] ?? store.record(terminalID: id)
            if let record { try requireNoMaintenanceMutation(recordID: record.id) }
        }
        try await terminateForQuitAdmitted(targets)
        guard policy != nil else { return }
        // The quit path publishes only after its shared owner loop observed the
        // selected PTYs non-live and persisted canonical confirmed cleanup.
        for id in targets {
            guard let record = try store.record(terminalID: id) else { continue }
            guard record.terminal.surface != .conversation else { continue }
            try await publishOrdinaryEndFact(
                recordID: record.id, terminalID: id,
                generation: record.generation)
        }
    }

    /// The source-end admission holds the record's mutation fence across this
    /// call. It still performs the normal owner/attempt and cleanup checks.
    func terminateForQuitAdmitted(_ ids: [TerminalSessionID],
                                   admission: HostTerminationAdmission? = nil,
                                   commitment: HostSourceEndCommitment? = nil,
                                    maintenancePermit: MaintenanceMutationPermit? = nil) async throws {
        if let policy {
            let conversationIDs = ids.filter { known[$0]?.terminal.surface == .conversation }
            if !conversationIDs.isEmpty {
                // Validate the selected batch before effects; processless clients
                // never enter the PTY observation loop below.
                guard admission == nil, commitment == nil, maintenancePermit == nil else {
                    throw HostLifecycleIssue.wrongOwner
                }
                for id in ids {
                    try await requireManagedOwner(for: id)
                    guard let record = known[id], record.terminal.process.isLive else { throw TerminalHostError.notRunning }
                    try requireNoMaintenanceMutation(recordID: record.id)
                }
                for id in conversationIDs {
                    guard let record = known[id] else { throw TerminalHostError.notRunning }
                    try await endManagedConversation(record, reason: .quit, policy: policy)
                }
                let ptyIDs = ids.filter { !conversationIDs.contains($0) }
                if !ptyIDs.isEmpty { try await terminateForQuitAdmitted(ptyIDs) }
                return
            }
        }
        guard ids.allSatisfy({ known[$0]?.terminal.process.isLive == true }) else { throw TerminalHostError.notRunning }
        for id in ids {
            try await requireManagedOwner(for: id)
            if policy != nil, let record = try known[id] ?? store.record(terminalID: id) {
                try requireNoMaintenanceMutation(recordID: record.id,
                                                 allowing: maintenancePermit)
            }
        }
        // Ownership validation suspends on the directory actor. The caller's
        // exact review is rechecked after that await and before any destructive
        // intent or cleanup starts.
        if let barrier = managedSourceEndOwnerAdmissionBarrier { await barrier() }
        if let admission { try await admission(false) }
        if policy != nil {
            try requireSelectedAttemptsUnmodified(ids, allowing: maintenancePermit)
        }
        if policy != nil, admission == nil, commitment == nil {
            for id in ids {
                guard let record = known[id] else { throw TerminalHostError.notRunning }
                try await policy?.recordAttemptEndIntent(
                    recordID: record.id, terminalID: id,
                    host: HostReference(hostID: hostID,
                                        generation: record.generation))
            }
            if let barrier = managedTerminateIntentBarrier { await barrier() }
        }
        // The intent write and the test seam suspend this actor. Revalidate every
        // exact selected attempt again, then enter the synchronous destructive
        // prefix without another await. A permit installed while this call was
        // suspended must refuse the whole batch, not fall back to a bare ID.
        if policy != nil {
            try requireSelectedAttemptsUnmodified(ids, allowing: maintenancePermit)
        }
        for id in ids {
            try markEnding(id, reason: .quit)
        }
        var uncertainCleanup: Set<TerminalSessionID> = []
        if policy != nil {
            for id in ids {
                guard let record = known[id] else { throw TerminalHostError.notRunning }
                let host = HostReference(hostID: hostID, generation: record.generation)
                if try store.attemptCleanup(
                    recordID: record.id, terminalID: id, host: host) == .unconfirmed {
                    uncertainCleanup.insert(id)
                }
                // Persist the attempt intent immediately before the destructive
                // call. A crash or cleanup failure leaves an unresolved
                // acknowledgement that no later operation can turn into a
                // successful receipt.
                try store.recordAttemptCleanup(
                    recordID: record.id, terminalID: id, host: host,
                    state: .unconfirmed)
            }
        }
        var cleanupFailure: (any Error)?
        do { try await local.terminateForQuit(ids, admission: admission,
                                              commitment: commitment) }
        catch let failure as SourceEndAdmissionFailure { throw failure }
        catch { cleanupFailure = error }
        // An unconfirmed shared-service cleanup must still end the explicitly
        // selected TUI and persist that acknowledged partial end. It only fails
        // to issue a successful source-end receipt.
        for _ in 0..<90 {
            let snapshot = await local.sessions()
            await received(await local.currentSessionPublication())
            let ended = Set(snapshot.filter { !$0.process.isLive }.map(\.id))
            // Every selected terminal must be present and observed non-live.
            // A missing cache row or an empty list is not an acknowledged end.
            if ids.allSatisfy({ ended.contains($0) }) {
                if policy != nil {
                    for id in ids {
                        guard let record = known[id] else { throw TerminalHostError.notRunning }
                        try store.recordObservedProcessEnd(
                            recordID: record.id, terminalID: id,
                            host: HostReference(hostID: hostID,
                                                generation: record.generation))
                    }
                }
                if policy != nil, cleanupFailure == nil {
                    for id in ids where !uncertainCleanup.contains(id) {
                        let record: RetainedSession
                        if let cached = known[id] { record = cached }
                        else if let durable = try store.record(terminalID: id) { record = durable }
                        else { throw TerminalHostError.notRunning }
                        try store.recordAttemptCleanup(
                            recordID: record.id, terminalID: id,
                            host: HostReference(hostID: hostID, generation: record.generation),
                            state: .confirmed)
                    }
                }
                for id in ids {
                    guard var record = known[id], !record.terminal.process.isLive else { throw HostFailureDiagnostics.notRunning("terminateForQuit.recordStillLive", terminal: id, generation: generation, state: known[id]?.terminal.process) }
                    try persist(record)
                    record.terminal.retentionWarning = nil; known[id] = record
                    await endManagedAttempt(id, current: record.terminal)
                }
                publish()
                if let cleanupFailure { throw cleanupFailure }
                if !uncertainCleanup.isEmpty {
                    throw TerminalHostError.launchFailed(
                        HostLifecycleIssue.sourceEndUnconfirmed.rawValue)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        HostFailureDiagnostics.record("terminateForQuit.deadline", generation: generation, count: ids.count)
        if let cleanupFailure { throw cleanupFailure }
        throw TerminalHostError.launchFailed("Some terminals are still ending")
    }

    public func forget(_ id: TerminalSessionID) async throws {
        guard let record = try store.record(terminalID: id) else { throw TerminalHostError.unknownTerminal }
        guard sourceEndFence != record.id else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        try requireNoMaintenanceMutation(recordID: record.id)
        guard !record.terminal.process.isLive, !recovering.contains(record.id),
              !endingRecords.contains(record.id) else { throw TerminalHostError.stillRunning }
        try await validateManagedOwner(record.id, id)
        try requireNoMaintenanceMutation(recordID: record.id)
        guard !endingRecords.contains(record.id) else { throw TerminalHostError.stillRunning }
        try store.remove(id: record.id)
        if await local.sessions().contains(where: { $0.id == id }) { try await local.forget(id) }
        known.removeValue(forKey: id); publish()
    }

    public func loadMoreHistory() async { historyLimit += 200; publish() }
    public func moreHistoryAvailable() async -> Bool { (try? store.count()).map { $0 > historyLimit } ?? false }
    public func stopIfIdle() async throws {
        guard sourceEndFence == nil else { throw TerminalHostError.stillRunning }
        guard recovering.isEmpty else { throw TerminalHostError.stillRunning }
        #if os(macOS)
        // Refused idle stops leave LAN alone. Commit its fence on the local
        // owner before returning across the actor boundary.
        try await local.admitIdleStop { [lanStopGate] in lanStopGate.closeWhen { true } }
        if let barrier = lanFenceBarrierForTesting { await barrier() }
        await local.stopAfterIdleAdmission()
        #else
        try await local.stopIfIdle()
        #endif
        await shutdown()
    }
    public func shutdown() async {
        if let shutdownTask { await shutdownTask.value; return }
        #if os(macOS)
        fenceLANAuthority()
        #endif
        stopped = true
        let task = Task { await self.performShutdown() }
        shutdownTask = task
        await task.value
    }

    private func performShutdown() async {
        #if os(macOS)
        await stopLANSharing()
        #endif
        // Join every owned create/recover/switch. A cancelled switch removes its
        // provisional lease and PTY before this actor stops the local owner.
        let pending = Array(operations.values) + createOperations.values.map(\.task)
            + conversationCreateOperations.values.map(\.task)
            + Array(agentCreateOperations.values)
        for task in pending { task.cancel() }
        for task in pending { _ = await task.result }
        // A catalogue-read reconciliation may still be finishing the completion
        // joined through `operations`; never close Local before it returns.
        if let surfaceReconciliationTask { await surfaceReconciliationTask.value }
        surfaceReconciliationTask = nil
        let imports = Array(upgradeImportFlights.values)
        let ends = Array(upgradeEndFlights.values)
        for flight in imports { flight.task.cancel() }
        for flight in ends { flight.task.cancel() }
        for flight in imports { _ = await flight.task.result }
        for flight in ends { _ = await flight.task.result }
        upgradeImportFlights.removeAll()
        upgradeEndFlights.removeAll()
        recovering.removeAll()
        operations.removeAll()
        createOperations.removeAll()
        conversationCreateOperations.removeAll()
        agentCreateOperations.removeAll()
        agentCreateOperationDates.removeAll()
        operationDates.removeAll()
        operationRecords.removeAll()
        operationRequests.removeAll()
        completedPublishedSurfaceOperations.removeAll()
        switchOperations.removeAll()
        switchContexts.removeAll()
        switchSuccessors.removeAll()
        endingRecords.removeAll()
        if let barrier = shutdownBarrierForTesting { await barrier() }
        // Close writer admission first: `stopped` is already set and the owner
        // callback is detached, so no new process-end writer can be registered.
        // Then retain and join the publication consumer and every writer already
        // tracked by the process-end callback tracker in this same operation.
        observation?.cancel()
        let consumer = observation
        observation = nil
        await local.setProcessEndObserver(nil)
        for subscriber in subscribers.values { subscriber.finish() }; subscribers.removeAll()
        await consumer?.value
        await processEndObservations.joinAll()
        // An admitted owner execution is joined before its Local boundary is
        // closed. Losing this actor or its in-memory map never grants another
        // executor; the durable admission remains the cross-process fence.
        let flights = Array(maintenanceFlights.values)
        for flight in flights { flight.task.cancel() }
        for flight in flights { _ = try? await flight.task.value }
        maintenanceFlights.removeAll()
        maintenanceMutationPermits.removeAll()
        // Stop serving admitted control before the PTY owner closes. No grant,
        // pending request or attachment survives this exact owner generation.
        await accessCoordinator.invalidateGeneration()
        await local.shutdown()
    }

    /// Reuses the same managed-owner admission as attach, then returns the
    /// attachment-only PTY boundary. No raw PTY or process reference escapes.
    func remoteControlTerminal(_ id: TerminalSessionID) async throws -> any RemoteControlTerminal {
        try await requireManagedOwner(for: id)
        return try await local.remoteControlTerminal(id)
    }

    func previewRemote(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        // The local preview has no managed-route requirement; LAN cannot use that fallback.
        guard policy != nil, !stopped,
              let record = try known[id] ?? store.record(terminalID: id) else {
            throw TerminalHostError.unknownTerminal
        }
        // A LAN reader proves the same exact executing generation and current
        // durable attempt as passive attach, before it captures the screen.
        try await requireRemoteAttempt(recordID: record.id, for: id)
        guard !stopped else { throw TerminalHostError.unknownTerminal }
        let text = try await local.preview(id, lines: lines)
        // The record can be forgotten or its route re-owned while the canonical
        // screen is read. Re-read the exact authority so a capture cannot outlive
        // the durable attempt that authorized it.
        if let barrier = managedRemotePreviewBarrier { try await barrier() }
        try await requireRemoteAttempt(recordID: record.id, for: id)
        guard !stopped else { throw TerminalHostError.unknownTerminal }
        return text
    }

    public func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        try await requireManagedOwner(for: id)
        return try await local.attach(id)
    }
    public func attach(_ id: TerminalSessionID, openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
        try await requireManagedOwner(for: id)
        return try await local.attach(id, openCodeNativeTabsRevision: openCodeNativeTabsRevision)
    }
    public func performOpenCodeTabOperation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws {
        try await local.performOpenCodeTabOperation(id, attachmentID: attachmentID, bridgeID: bridgeID, layoutGeneration: layoutGeneration, operation: operation)
    }
    public func setOpenCodeTabsPresentation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) async throws {
        try await local.setOpenCodeTabsPresentation(id, attachmentID: attachmentID, bridgeID: bridgeID, layoutGeneration: layoutGeneration, reportSequence: reportSequence, ready: ready)
    }
    public func detach(_ id: UUID) async { await local.detach(id) }
    public func setFocus(_ id: UUID, focused: Bool) async { await local.setFocus(id, focused: focused) }
    #if canImport(Darwin)
    func watchClaudePermission(_ watch: ClaudePermissionWatch) async -> AsyncStream<ClaudePermissionRequest?> {
        await local.watchClaudePermission(watch)
    }
    func removeClaudePermissionWatch(_ watch: ClaudePermissionWatch) async {
        await local.removePermissionWatcher(watch)
    }
    func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision,
                                watch: ClaudePermissionWatch) async throws {
        try await local.answerClaudePermission(requestID, decision: decision, watch: watch)
        // Direct GUI approval is exempt from takeover. It still resolves the
        // exact hard-gate notice for this child request; no optimistic clear.
        if let record = try store.record(terminalID: watch.terminal),
           let member = try store.agentMember(recordID: record.id),
           member.role == .child {
            try store.resolveAgentPermission(childID: member.recordID,
                                             requestID: requestID.uuidString,
                                             resolution: "acknowledged", at: agentNow())
        }
    }
    #endif
    public func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        // A direct GUI write to an agent child is a persistent user takeover.
        // It is committed before the local dispatch and shares this actor's
        // admission with credential-scoped controls.
        if let record = try store.record(terminalID: id),
           let member = try store.agentMember(recordID: record.id),
           member.role == .child {
            try store.setAgentTakeover(childID: member.recordID, mainID: member.mainID,
                                       takeover: true, at: agentNow())
        }
        try await local.sendInput(bytes, to: id)
    }
    public func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws { try await local.resize(id, columns: columns, rows: rows) }
    public func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { try await local.preview(id, lines: lines) }
    public func setAppearance(_ appearance: TerminalAppearance) async { await local.setAppearance(appearance) }
}
