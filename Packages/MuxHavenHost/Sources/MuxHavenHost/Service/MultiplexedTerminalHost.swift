#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// Read-only presentation evidence about the retired Host catalogues. It
/// deliberately carries only immutable Host identities: hiding a retired Host's
/// ended rows is one decision per build, independent of which catalogue pages
/// have been loaded.
public struct RetiredSessionProjection: Equatable, Sendable {
    /// Terminal rows the latest merge proved are owned by a retired Host, mapped
    /// to that Host's immutable identity, using the same routes as the rows.
    public let retiredOwners: [TerminalSessionID: UUID]
    /// Retired Hosts that retain at least one catalogue row. The clear action
    /// records these identities, so unloaded pages are covered too.
    public let hostsWithHistory: Set<UUID>

    public init(retiredOwners: [TerminalSessionID: UUID] = [:],
                hostsWithHistory: Set<UUID> = []) {
        self.retiredOwners = retiredOwners
        self.hostsWithHistory = hostsWithHistory
    }

    public static let empty = RetiredSessionProjection()
}

/// A local presentation value, not a Host wire message. Managed revisions
/// fence late actors returning an older catalogue to the same window.
public struct SessionCatalogue: Sendable {
    public var sessions: [TerminalSession]
    public let retired: RetiredSessionProjection
    public let revision: UInt64?
    public let endAndForgetCandidates: Set<TerminalSessionID>

    public init(sessions: [TerminalSession], retired: RetiredSessionProjection = .empty,
                revision: UInt64? = nil, endAndForgetCandidates: Set<TerminalSessionID> = []) {
        self.sessions = sessions
        self.retired = retired
        self.revision = revision
        self.endAndForgetCandidates = endAndForgetCandidates
    }
}

/// GUI-side facade over every retained Host build.
///
/// Ownership is qualified by the private Host directory, never by a terminal
/// UUID or a build hash alone. New work goes to the directory's active runtime;
/// existing work always returns to the Host that owns the attempt. Retired
/// builds are read only, and a failed candidate never causes an automatic
/// fallback creation on an older build.
///
/// Synchronization: all state is actor-isolated. Peer, directory and store reads
/// are awaited before state is recomputed; each merge is synchronous, so a
/// catalogue is never published half-updated. `lifecycleEpoch` closes admission
/// for work that began before `disconnect()`, and `mergeEpoch` prevents an older
/// overlapping merge from committing after a newer route read.
public actor MultiplexedTerminalHost: TerminalHost {
    /// One successfully handshaken owner. The negotiated identity is kept next to
    /// the discovery record so a reused socket cannot masquerade as that build.
    struct Connected {
        let record: HostRuntimeRecord
        let peer: any HostLifecyclePeer
        var info: HostRuntimeInfo
    }

    struct Connecting {
        let token: UUID
        let task: Task<Connected, any Error>
    }

    /// A cold catalogue read did not admit the candidate. Keep its exact cause
    /// for availability without weakening the existing new-work admission block.
    private struct CatalogueAdmissionFailure: Error {
        let cause: any Error
    }

    /// A hot-path route proven by the directory's current attempt, not a
    /// timed guess. It is only consumed by `sendInput` and is revalidated before
    /// every dispatch.
    struct DirectLiveRoute {
        let recordID: SessionRecordID
        let key: HostBuildKey
        let hostID: UUID
        let generation: UUID
        let revision: UInt64
    }

    struct SendTarget {
        let key: HostBuildKey
        let hostID: UUID
    }

    struct RowOwner {
        let key: HostBuildKey
        let session: TerminalSession
    }

    struct Merged {
        var sessions: [TerminalSession] = []
        var endAndForgetCandidates: Set<TerminalSessionID> = []
        /// Current-attempt or legacy rows addressable by a control operation.
        var owners: [TerminalSessionID: HostBuildKey] = [:]
        /// Every non-conflicting row, including superseded attempts. Directory
        /// route validation still decides whether an operation is current.
        var rows: [TerminalSessionID: RowOwner] = [:]
        /// Terminals two owners both claimed. They stay refused, never resolved
        /// by picking one UUID.
        var conflicting: Set<TerminalSessionID> = []
        var problems: [HostBuildKey: String] = [:]
        /// The directory selection and phases from the same snapshot this
        /// merge read. Presentation never combines them with a newer snapshot
        /// or a live connection cache.
        var active: HostBuildKey?
        var phases: [HostBuildKey: HostRuntimePhase] = [:]
        /// Owners this merge positively proved reachable and mutually
        /// identified. The absence of a problem alone is not health evidence.
        var healthyOwners: Set<HostBuildKey> = []
        /// Owners whose recorded problem is a lost connection, not an identity,
        /// schema, storage or other Host-wide refusal.
        var unreachableOwners: Set<HostBuildKey> = []
        /// Exact visible attempts read from verified retired catalogues.
        var retiredOwners: [TerminalSessionID: UUID] = [:]
        /// Retired builds with at least one retained catalogue row. One identity
        /// covers every page, so the clear action never depends on a loaded window.
        var retiredHostsWithHistory: Set<UUID> = []
        /// Directory-wide read failure. No managed row is published as current
        /// while this is set.
        var problem: String?
    }

    struct ReadOnlyPage {
        let sessions: [TerminalSession]
        let hasMore: Bool
        /// Set when the read-only storage could not be opened or read. The
        /// caller keeps its last valid visible page and reports unknown
        /// exhaustion instead of publishing empty/exhausted history.
        let problem: String?
    }

    struct MergeComputation {
        var merged = Merged()
        var lastKnown: [HostBuildKey: [TerminalSession]] = [:]
        var problems: [HostBuildKey: String] = [:]
        var clearProblems: Set<HostBuildKey> = []
        var retiredMore: [HostBuildKey: Bool] = [:]
        var logicalCreatedAt: [SessionRecordID: Date] = [:]
    }

    enum RouteAccess {
        /// A live PTY operation: the route's exact executing generation must be
        /// the generation the owner is executing now.
        case currentLive
        /// Durable logical metadata on the current attempt. A process restart
        /// changes the executing generation but not the reviewed record.
        case currentDurable
        /// Read-only history: preview and forget may address a retained attempt
        /// through its own owner without making it current work.
        case historicalRead
    }

    let directory: HostDirectoryStore
    let connect: @Sendable (HostRuntimeRecord) async throws -> any HostLifecyclePeer
    /// Canonical Application Support root for read-only retired catalogues.
    /// Tests pass a private temporary root, like `ManagedHostPolicy` does.
    let catalogueBase: URL
    /// Fresh-harness preflight lookup for the coordinators this facade creates
    /// during record recovery. Production leaves it nil and the coordinator uses
    /// the user's login shell; tests supply a controlled private lookup.
    let harnessLookup: HostRecordUpgradeCoordinator.HarnessLookup?
    let resolveOpenCodeVersion: (@Sendable (TerminalLaunchSpec) async -> String?)?

    var connected: [HostBuildKey: Connected] = [:]
    var connecting: [HostBuildKey: Connecting] = [:]
    /// Last catalogue each owner reported. It keeps rows visible while that owner
    /// is unavailable and feeds read-only retired history.
    var lastKnown: [HostBuildKey: [TerminalSession]] = [:]
    var problems: [HostBuildKey: String] = [:]
    /// Last authoritative live attempt per terminal. It only short-circuits the
    /// all-owner catalogue merge on the input hot path; the directory route,
    /// owner phase, peer identity and executing generation are still verified.
    var directLiveRoutes: [TerminalSessionID: DirectLiveRoute] = [:]
    var attachmentRoutes: [UUID: MultiplexedAttachmentRoute] = [:]
    var conversationAttachmentRoutes: [UUID: MultiplexedConversationAttachmentRoute] = [:]
    var subscriptions: [HostBuildKey: Task<Void, Never>] = [:]
    var subscribers: [UUID: AsyncStream<[TerminalSession]>.Continuation] = [:]
    private var catalogueUpdatePending = false
    var retiredLimits: [HostBuildKey: Int] = [:]
    var retiredHasMore: Set<HostBuildKey> = []
    /// Set when the selected candidate could not be reached or was refused. New
    /// work stays closed until the user explicitly accepts the older selection.
    var newWorkBlock: String?
    var stopped = false
    /// Monotonic admission generation. Every connect or attach result is checked
    /// against it after each await; disconnect advances it exactly once.
    var lifecycleEpoch: UInt64 = 0
    /// Newest merge start. A merge that is superseded before committing its
    /// caches returns the newer result instead of publishing older rows.
    var mergeEpoch: UInt64 = 0
    var latestMerge: (epoch: UInt64, merged: Merged)?
    /// Earliest observed creation time per logical record. It keeps catalogue
    /// position stable when a transfer creates a new PTY with a later `createdAt`.
    var logicalCreatedAt: [SessionRecordID: Date] = [:]
    /// Appearance applies to later connections too, without waking a retired build.
    var storedAppearance: TerminalAppearance?
    /// Controlled interleaving seam immediately after a completed connection is
    /// published and before any caller receives it. Inert unless a test installs
    /// it.
    var admissionPublicationBarrierForTesting: (@Sendable () async -> Void)?
    /// In-flight lifecycle effect per operation. A second coordinator instance
    /// sharing this facade joins the exact effect rather than re-issuing it.
    private struct LifecycleFlight {
        let token: UUID
        let task: Task<HostUpgradeStatus, any Error>
    }
    private var lifecycleFlights: [UUID: LifecycleFlight] = [:]

    public init(directory: HostDirectoryStore,
                connect: @escaping @Sendable (HostRuntimeRecord) async throws -> any HostLifecyclePeer) {
        self.init(directory: directory, catalogueBase: FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0],
                  connect: connect)
    }

    init(directory: HostDirectoryStore, catalogueBase: URL,
         harnessLookup: HostRecordUpgradeCoordinator.HarnessLookup? = nil,
         resolveOpenCodeVersion: (@Sendable (TerminalLaunchSpec) async -> String?)? = nil,
         connect: @escaping @Sendable (HostRuntimeRecord) async throws -> any HostLifecyclePeer) {
        self.directory = directory
        self.connect = connect
        self.catalogueBase = catalogueBase
        self.harnessLookup = harnessLookup
        self.resolveOpenCodeVersion = resolveOpenCodeVersion
    }

    // MARK: - Runtime summaries and the new-work boundary

    /// The active/new-terminal summary, as for a single-peer Host.
    public func runtimeInfo() async -> HostRuntimeInfo? {
        guard !stopped,
              let snapshot = try? await directory.snapshot(),
              let active = snapshot.active,
              let record = snapshot.runtimes.first(where: { $0.key == active }),
              record.phase != .retired,
              let entry = try? await owner(for: record) else {
            return nil
        }
        return await healthyInfo(for: record, entry: entry)
    }

    /// The executing info of the Host that owns this terminal's current attempt.
    public func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? {
        guard !stopped, let snapshot = try? await directory.snapshot() else { return nil }
        let merged = await merge(snapshot: snapshot)
        guard !stopped,
              let key = merged.owners[terminal],
              merged.problems[key] == nil,
              let record = snapshot.runtimes.first(where: { $0.key == key }),
              record.phase != .retired,
              let entry = connected[key] else { return nil }
        return await healthyInfo(for: record, entry: entry)
    }

    /// Every registered runtime in build-key order, with reachability instead of
    /// a silent omission.
    public func runtimeSummaries() async -> [HostRuntimeSummary] {
        guard !stopped, let snapshot = try? await directory.snapshot() else { return [] }
        let merged = await merge(snapshot: snapshot)
        var counts: [HostBuildKey: Int] = [:]
        for session in merged.sessions where session.process.isLive {
            guard let key = merged.owners[session.id] else { continue }
            counts[key, default: 0] += 1
        }
        return snapshot.runtimes
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { record in
                let problem = merged.problems[record.key]
                return HostRuntimeSummary(
                    runtime: record,
                    info: problem == nil && record.phase != .retired
                        ? connected[record.key]?.info : nil,
                    liveCount: counts[record.key] ?? 0,
                    problem: problem)
            }
    }

    public func newWorkProblem() async -> String? { newWorkBlock }

    /// The explicit user choice that re-opens new work on the retained selection.
    public func acceptSelectedRuntimeForNewWork() async {
        newWorkBlock = nil
    }

    /// A candidate that failed authentication, start approval, handshake or
    /// capability verification leaves the current owner selected. New work waits
    /// for the user's explicit acceptance of that older owner.
    public func blockNewWorkForHostCandidate(_ reason: String) async {
        guard !stopped else { return }
        newWorkBlock = reason
    }

    // MARK: - Catalogue

    /// Never return an uncommitted computation to presentation, even when an
    /// overlapping read exhausted the merge's bounded retry.
    public func sessionCatalogue() async -> SessionCatalogue? {
        guard !stopped, let snapshot = try? await directory.snapshot() else { return nil }
        _ = await merge(snapshot: snapshot)
        return latestSessionCatalogue()
    }

    /// Row-stream updates are wakeups for the local presentation consumer.
    /// Capture both inputs without suspending or independently rereading routes.
    public func latestSessionCatalogue() -> SessionCatalogue? {
        guard !stopped, let latest = latestMerge else { return nil }
        return SessionCatalogue(sessions: latest.merged.sessions, retired: RetiredSessionProjection(
            retiredOwners: latest.merged.retiredOwners,
            hostsWithHistory: latest.merged.retiredHostsWithHistory), revision: latest.epoch,
            endAndForgetCandidates: latest.merged.endAndForgetCandidates)
    }

    public func sessions() async -> [TerminalSession] {
        guard !stopped, let snapshot = try? await directory.snapshot() else { return [] }
        return await merge(snapshot: snapshot).sessions
    }

    /// Catalogue only connected, non-retired owners. A mutation routes by the
    /// service reference's Host ID, Host generation and service generation; a
    /// changed preferred Host never redirects it.
    public func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        guard !stopped else { return .failure(.cancelled) }
        if case .catalogue(let scope) = request {
            return await automationCatalogue(scope: scope)
        }
        guard let service = request.service else { return .failure(.staleService) }
        let matches = connected.values.filter {
            $0.info.hostID == service.hostID
                && $0.info.generation == service.hostGeneration
                && $0.info.supportsOpenCodeAutomations
        }
        guard matches.count == 1, let entry = matches.first else {
            return .failure(.staleService)
        }
        let response = await entry.peer.openCodeAutomation(request)
        guard !stopped else { return .failure(.cancelled) }
        return Self.validateAutomationResponse(response, for: service)
    }

    private func automationCatalogue(scope: OpenCodeAutomationScope) async -> OpenCodeAutomationResponse {
        var hosts: [OpenCodeAutomationHostStatus] = []
        var services: [OpenCodeAutomationServiceSection] = []
        for entry in connected.values.sorted(by: { $0.record.key.rawValue < $1.record.key.rawValue }) {
            guard let hostID = entry.info.hostID, let hostGeneration = entry.info.generation else { continue }
            let host = OpenCodeAutomationHost(hostID: hostID, hostGeneration: hostGeneration)
            guard entry.info.supportsOpenCodeAutomations else {
                hosts.append(.init(host: host, supported: false, failure: .unsupportedHost))
                continue
            }
            let response = await entry.peer.openCodeAutomation(.catalogue(scope))
            guard !stopped else { return .catalogue(.empty(scope: scope)) }
            // A reused socket must still identify the same executing owner after
            // the await; a replacement Host's catalogue is not merged into it.
            guard let live = await entry.peer.runtimeInfo(),
                  live.hostID == hostID, live.generation == hostGeneration else {
                hosts.append(.init(host: host, supported: true, failure: .unavailable))
                continue
            }
            switch response {
            case .catalogue(let catalogue):
                guard catalogue.scope == scope else {
                    hosts.append(.init(host: host, supported: true, failure: .invalidResponse))
                    continue
                }
                let matchingHosts = catalogue.hosts.filter {
                    $0.host.hostID == hostID && $0.host.hostGeneration == hostGeneration
                }
                let matchingServices = catalogue.services.filter {
                    $0.service.hostID == hostID && $0.service.hostGeneration == hostGeneration
                }
                if matchingHosts.isEmpty {
                    hosts.append(.init(host: host, supported: true,
                                       failure: matchingServices.isEmpty ? .invalidResponse : nil))
                } else {
                    hosts.append(contentsOf: matchingHosts)
                }
                services.append(contentsOf: matchingServices)
            case .failure(let failure):
                hosts.append(.init(host: host, supported: true, failure: failure))
            default:
                hosts.append(.init(host: host, supported: true, failure: .invalidResponse))
            }
        }
        var seenHosts: Set<UUID> = []
        var seenServices: Set<UUID> = []
        return .catalogue(.init(
            scope: scope,
            hosts: hosts.filter { seenHosts.insert($0.host.hostGeneration).inserted },
            services: services.filter { seenServices.insert($0.service.serviceGeneration).inserted },
            observedAt: Date()))
    }

    private static func validateAutomationResponse(
        _ response: OpenCodeAutomationResponse,
        for service: OpenCodeAutomationService
    ) -> OpenCodeAutomationResponse {
        func matches(_ candidate: OpenCodeAutomationService) -> Bool {
            candidate.hostID == service.hostID
                && candidate.hostGeneration == service.hostGeneration
                && candidate.serviceGeneration == service.serviceGeneration
        }
        switch response {
        case .catalogue:
            return .failure(.invalidResponse)
        case .item, .failure:
            return response
        case .mutation(let result):
            return matches(result.service) ? response : .failure(.invalidResponse)
        case .replacement(let result):
            guard matches(result.original.service) else { return .failure(.invalidResponse) }
            if let replacement = result.replacement, !matches(replacement.service) {
                return .failure(.invalidResponse)
            }
            return response
        }
    }

    public func sessionUpdates() -> AsyncStream<[TerminalSession]> {
        guard !stopped else {
            return AsyncStream { $0.finish() }
        }
        let id = UUID()
        let pair = AsyncStream<[TerminalSession]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        // Yield the last committed catalogue synchronously. The refresh task
        // below still reconciles, but a caller that immediately disconnects has
        // already received the documented initial catalogue.
        if let latest = latestMerge {
            pair.continuation.yield(latest.merged.sessions)
        }
        Task { [weak self] in
            await self?.catalogueChanged()
        }
        return pair.stream
    }

    private func unsubscribe(_ id: UUID) { subscribers.removeValue(forKey: id) }

    func yieldCatalogueRows(_ sessions: [TerminalSession]) {
        guard !stopped else { return }
        for subscriber in subscribers.values { subscriber.yield(sessions) }
    }

    public func availabilityProblem() async -> String? {
        if let newWorkBlock { return newWorkBlock }
        guard !stopped else { return nil }
        guard let snapshot = try? await directory.snapshot() else {
            return "The Host directory is unavailable; saved task state is not confirmed"
        }
        let merged = await merge(snapshot: snapshot)
        // A candidate failure can be recorded while the merge above suspends.
        // It closes new work and must still win when the caller resumes.
        if let newWorkBlock { return newWorkBlock }
        if let problem = merged.problem { return problem }
        // The selected build always wins. An unreachable build that is already
        // retiring is local detail for Settings, not a reason to present the
        // selected Host as disconnected or to withhold recovery.
        if let active = merged.active, let problem = merged.problems[active] {
            return problem
        }
        return globalAvailabilityProblems(merged).first
    }

    /// Per-build problems that still describe the Host as a whole. A lost
    /// connection to a non-selected `.retiring` build is scoped only when the
    /// same merge positively proved the selected build healthy. Identity,
    /// schema, storage and other failures remain global; missing evidence
    /// fails safe. `runtimeSummaries()` keeps the scoped detail.
    private func globalAvailabilityProblems(_ merged: Merged) -> [String] {
        guard let active = merged.active,
              merged.phases[active] == .active,
              merged.problems[active] == nil,
              merged.healthyOwners.contains(active) else {
            return merged.problems.values.sorted()
        }
        return merged.problems.filter { key, _ in
            guard key != active else { return true }
            guard merged.phases[key] == .retiring,
                  merged.unreachableOwners.contains(key) else { return true }
            return false
        }.values.sorted()
    }

    /// Extends each reachable owner's own history window and every read-only
    /// retired store's page, so no owner starves another.
    public func loadMoreHistory() async {
        guard !stopped, let snapshot = try? await directory.snapshot() else { return }
        let retired = Set(snapshot.runtimes.filter { $0.phase == .retired }.map(\.key))
        for (key, entry) in connected where !retired.contains(key) {
            await entry.peer.loadMoreHistory()
        }
        for key in retired {
            retiredLimits[key] = (retiredLimits[key] ?? 200) + 200
        }
        await catalogueChanged()
    }

    public func moreHistoryAvailable() async -> Bool {
        guard !stopped, let snapshot = try? await directory.snapshot() else { return false }
        let retired = Set(snapshot.runtimes.filter { $0.phase == .retired }.map(\.key))
        for (key, entry) in connected where !retired.contains(key) {
            if await entry.peer.moreHistoryAvailable() { return true }
        }
        return !retiredHasMore.isEmpty
    }

    // MARK: - Launch, recovery and repository work

    public func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        let peer = try await newWorkPeer()
        do {
            let created = try await peer.create(spec)
            await catalogueChanged()
            return created
        } catch {
            recordNewWorkFailure(error)
            throw error
        }
    }

    public func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        try await createConversation(request, operationID: UUID())
    }

    public func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession {
        guard request.pinnedServiceGeneration == nil else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
        }
        let peer = try await newWorkPeer()
        guard await peer.runtimeInfo()?.supportsSurfaceLifecycle == true else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        guard !stopped else { throw TerminalHostError.notRunning }
        try Task.checkCancellation()
        do {
            // Only the managed owner allocates and publishes the route. The
            // facade never invents ownership from a successful client response.
            let created = try await peer.createConversation(request, operationID: operationID)
            await catalogueChanged()
            return created
        } catch {
            recordNewWorkFailure(error)
            throw error
        }
    }

    public func createPinnedAutomationDraft(in folder: String, service: OpenCodeAutomationService,
                                            operationID: UUID) async throws -> TerminalSession {
        let stale = TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
        let epoch = lifecycleEpoch
        let matches = connected.values.filter {
            $0.info.hostID == service.hostID && $0.info.generation == service.hostGeneration
        }
        guard !stopped, matches.count == 1, let entry = matches.first,
              let info = await healthyInfo(for: entry.record, entry: entry),
              info.generation == service.hostGeneration else { throw stale }
        guard info.supportsPinnedAutomationDraft, info.supportsSurfaceLifecycle else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
        }
        let intendedOwner = HostReference(hostID: service.hostID, generation: service.hostGeneration)
        guard try await directory.executingGeneration(build: entry.record.key) == intendedOwner else { throw stale }
        let snapshot = try await directory.snapshot()
        guard !stopped, lifecycleEpoch == epoch, snapshot.maintenanceID == nil,
              let record = snapshot.runtimes.first(where: { $0.key == entry.record.key && $0.hostID == service.hostID }),
              record.phase == .active || record.phase == .draining else { throw stale }
        try Task.checkCancellation()
        // The remote repeats negotiation on the actual channel used to send.
        let created = try await entry.peer.createPinnedAutomationDraft(in: folder, service: service, operationID: operationID)
        await catalogueChanged()
        return created
    }

    // MARK: - Local agent orchestration

    /// Creation is new work and always goes to the active runtime. Commands
    /// without a child address the active runtime's main; commands that name a
    /// child return to that child's durable record owner. UI acknowledgements
    /// are resolved through the owner that reports the notice.
    public func createAgentMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession {
        let peer = try await newWorkPeer()
        guard await peer.runtimeInfo()?.supportsAgentOrchestration == true else {
            throw AgentOrchestrationError.unsupported
        }
        guard !stopped else { throw AgentOrchestrationError.unavailable }
        do {
            let created = try await peer.createAgentMain(request, operationID: operationID)
            await catalogueChanged()
            return created
        } catch {
            recordNewWorkFailure(error)
            throw error
        }
    }

    public func agentCommand(_ command: AgentCommand, credential: String,
                             operationID: UUID) async throws -> AgentCommandReply {
        guard !stopped else { throw AgentOrchestrationError.unavailable }
        let peer: any HostLifecyclePeer
        switch command {
        case .send(let child, _), .answer(let child, _, _), .permit(let child, _, _),
             .stop(let child), .status(let child):
            peer = try await agentChildOwner(for: child)
        case .spawn, .list, .wait, .acknowledgeEvent, .notifyUser:
            peer = try await agentMainPeer()
        }
        let reply = try await peer.agentCommand(command, credential: credential, operationID: operationID)
        switch command {
        case .spawn, .stop:
            await catalogueChanged()
        default:
            break
        }
        return reply
    }

    public func agentUI(_ request: AgentUIRequest) async throws -> AgentFamilySnapshot {
        guard !stopped else { throw AgentOrchestrationError.unavailable }
        switch request {
        case .snapshot:
            return try await mergedAgentSnapshot()
        case .returnControl(let child):
            let peer = try await agentChildOwner(for: child)
            return try await peer.agentUI(request)
        case .acknowledgeNotice(let id):
            return try await acknowledgeAgentNotice(id)
        }
    }

    private func agentMainPeer() async throws -> any HostLifecyclePeer {
        let peer = try await newWorkPeer()
        guard await peer.runtimeInfo()?.supportsAgentOrchestration == true else {
            throw AgentOrchestrationError.unsupported
        }
        guard !stopped else { throw AgentOrchestrationError.unavailable }
        return peer
    }

    private func agentChildOwner(for child: SessionRecordID) async throws -> any HostLifecyclePeer {
        let route: HostRecordRoute?
        do { route = try await directory.route(child) }
        catch { throw AgentOrchestrationError.unavailable }
        guard let route else { throw AgentOrchestrationError.notOwned }
        let peer = try await routedPeer(for: route.current.terminalID, access: .currentLive)
        guard await peer.runtimeInfo()?.supportsAgentOrchestration == true else {
            throw AgentOrchestrationError.unsupported
        }
        guard !stopped else { throw AgentOrchestrationError.unavailable }
        return peer
    }

    /// Use the directory's live owners; a family read must not wake a build.
    private func agentSnapshotOwners() async throws -> [HostRuntimeRecord] {
        let snapshot = try await directory.snapshot()
        guard !stopped else { throw AgentOrchestrationError.unavailable }
        return snapshot.runtimes.filter {
            $0.phase != .retired && ($0.key == snapshot.active || $0.phase == .draining || connected[$0.key] != nil)
        }.sorted { $0.key.rawValue < $1.key.rawValue }
    }

    private func agentSnapshot(for record: HostRuntimeRecord) async throws
        -> (family: AgentFamilySnapshot, peer: any HostLifecyclePeer) {
        guard let entry = connected[record.key], let info = await healthyInfo(for: record, entry: entry) else {
            throw AgentOrchestrationError.unavailable
        }
        // A verified old hello with no feature is not the same as a missing
        // hello, an unrecognized revision, or a failed supported request.
        if info.agentOrchestrationRevision == nil { return (AgentFamilySnapshot(), entry.peer) }
        guard info.supportsAgentOrchestration else { throw AgentOrchestrationError.unsupported }
        let family = try await entry.peer.agentUI(.snapshot)
        guard let after = await healthyInfo(for: record, entry: entry),
              after.generation == info.generation, after.supportsAgentOrchestration else {
            throw AgentOrchestrationError.unavailable
        }
        return (family, entry.peer)
    }

    private func mergedAgentSnapshot() async throws -> AgentFamilySnapshot {
        // Capture routes before any family request: a child appearing during
        // the read must not be classified using an earlier family reply.
        let catalogue = latestMerge?.merged
        var merged = AgentFamilySnapshot()
        var classified = Set<TerminalSessionID>()
        var unavailable = catalogue?.problem != nil
        var mainIDs = Set<SessionRecordID>()
        var children = Set<SessionRecordID>()
        var notices = Set<UUID>()
        var rowsByOwner: [HostBuildKey: [TerminalSessionID]] = [:]
        if let catalogue, catalogue.problem == nil {
            for session in catalogue.sessions where session.process != .unavailable {
                if let key = catalogue.owners[session.id], catalogue.problems[key] == nil {
                    rowsByOwner[key, default: []].append(session.id)
                }
            }
        }
        for record in try await agentSnapshotOwners() {
            guard !stopped else { throw AgentOrchestrationError.unavailable }
            if catalogue?.problems[record.key] != nil { unavailable = true }
            let snapshot: AgentFamilySnapshot
            do { snapshot = try await agentSnapshot(for: record).family }
            catch {
                try Task.checkCancellation()
                unavailable = true
                continue
            }
            classified.formUnion(rowsByOwner[record.key] ?? [])
            for id in snapshot.mainIDs where mainIDs.insert(id).inserted {
                merged.mainIDs.append(id)
            }
            for child in snapshot.children where children.insert(child.childID).inserted {
                merged.children.append(child)
            }
            for notice in snapshot.notices where notices.insert(notice.id).inserted {
                merged.notices.append(notice)
            }
        }
        guard !stopped else { throw AgentOrchestrationError.unavailable }
        merged.classifiedTerminalIDs = classified
        merged.hasUnavailableOwners = unavailable
        merged.notices.sort { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        return merged
    }

    private func acknowledgeAgentNotice(_ id: UUID) async throws -> AgentFamilySnapshot {
        var unavailable = false
        for record in try await agentSnapshotOwners() {
            let owner: (family: AgentFamilySnapshot, peer: any HostLifecyclePeer)
            do { owner = try await agentSnapshot(for: record) }
            catch {
                try Task.checkCancellation()
                unavailable = true
                continue
            }
            guard !stopped else { throw AgentOrchestrationError.unavailable }
            guard owner.family.notices.contains(where: { $0.id == id }) else { continue }
            return try await owner.peer.agentUI(.acknowledgeNotice(id: id))
        }
        throw unavailable ? AgentOrchestrationError.unavailable : AgentOrchestrationError.invalidRequest
    }

    public func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID,
                                       messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        let owner = try await conversationOwner(for: id)
        let detail = try await owner.peer.conversationToolDetail(id, session: session, messageID: messageID, toolID: toolID)
        try await validateConversationOwner(for: id, key: owner.key, host: owner.host)
        return detail
    }

    public func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws {
        let owner = try await conversationOwner(for: id)
        try await owner.peer.loadOlderConversation(id, session: session)
        try await validateConversationOwner(for: id, key: owner.key, host: owner.host)
    }

    public func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] {
        let owner = try await conversationOwner(for: id)
        let files = try await owner.peer.conversationFiles(id, query: query)
        try await validateConversationOwner(for: id, key: owner.key, host: owner.host)
        return files
    }

    public func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface,
                              operationID: UUID, draft: String?) async throws -> TerminalSession {
        // A lost reply or a failed post-CAS catalogue publication can leave the
        // source row superseded while the operation is already committed. Resolve
        // that exact recorded operation first, exactly as recovery resolves its
        // durable review, instead of rejecting the old terminal ID as stale.
        let stored: HostSurfaceReplacementState?
        do { stored = try await directory.surfaceReplacement(operationID) }
        catch {
            throw TerminalHostError.launchFailed(
                (Self.lifecycleIssue(error) ?? .storageUnavailable).rawValue)
        }
        if let stored, stored.phase == .committed || stored.phase == .completed {
            let owner = try await committedSurfaceSwitchOwner(
                stored, source: id, target: target, draft: draft)
            let replacement = try await owner.peer.switchSurface(
                id, to: target, operationID: operationID, draft: draft)
            await catalogueChanged()
            return replacement
        }
        let owner = try await conversationOwner(for: id, requiresSurfaceLifecycle: true)
        let replacement = try await owner.peer.switchSurface(id, to: target, operationID: operationID, draft: draft)
        await catalogueChanged()
        return replacement
    }

    /// The exact owner of an already committed surface replacement. This path is
    /// limited to the recorded operation, its source terminal, destination and
    /// request fingerprint, and the current route/generation. Ordinary attach,
    /// preview and control still require a terminal to be the current attempt.
    private func committedSurfaceSwitchOwner(_ stored: HostSurfaceReplacementState,
        source: TerminalSessionID, target: OpenCodeSurface, draft: String?)
        async throws -> (peer: any HostLifecyclePeer, key: HostBuildKey) {
        let request = stored.request
        guard request.source.current.terminalID == source,
              request.destination == target,
              request.requestFingerprint == (try SessionStore.surfaceRequestFingerprint(
                operationID: request.id, destination: target,
                restoration: request.sourceContext.restoration, draft: draft)) else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
        }
        let route: HostRecordRoute?
        do { route = try await directory.route(request.source.recordID) }
        catch {
            throw TerminalHostError.launchFailed(
                (Self.lifecycleIssue(error) ?? .storageUnavailable).rawValue)
        }
        guard let route, route == request.replacementRoute else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
        }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch {
            throw TerminalHostError.launchFailed(
                (Self.lifecycleIssue(error) ?? .storageUnavailable).rawValue)
        }
        guard let record = snapshot.runtimes.first(where: { $0.key == request.build }),
              record.phase != .retired,
              record.hostID == route.current.host.hostID else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        let entry: Connected
        do { entry = try await owner(for: record) }
        catch {
            throw TerminalHostError.launchFailed(
                (Self.lifecycleIssue(error) ?? .unavailable).rawValue)
        }
        guard let info = await entry.peer.runtimeInfo(),
              info.hostID == route.current.host.hostID,
              info.generation == route.current.host.generation,
              info.buildIdentity?.hostBuild?.key == record.key,
              info.supportsConversation, info.supportsSurfaceLifecycle else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        // Both the recorded operation and the route it committed must still be
        // exact after the owner connection and capability reads.
        let currentState: HostSurfaceReplacementState?
        let currentRoute: HostRecordRoute?
        do {
            currentState = try await directory.surfaceReplacement(request.id)
            currentRoute = try await directory.route(request.source.recordID)
        } catch {
            throw TerminalHostError.launchFailed(
                (Self.lifecycleIssue(error) ?? .storageUnavailable).rawValue)
        }
        guard !stopped, currentState == stored, currentRoute == route else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
        }
        try Task.checkCancellation()
        return (entry.peer, record.key)
    }

    func conversationOwner(for id: TerminalSessionID, requiresSurfaceLifecycle: Bool = false) async throws
        -> (peer: any HostLifecyclePeer, key: HostBuildKey, host: HostReference) {
        try Task.checkCancellation()
        let owner = try await routedOwner(for: id, access: .currentLive)
        guard let info = await owner.peer.runtimeInfo(), info.supportsConversation,
              let hostID = info.hostID, let generation = info.generation else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        if requiresSurfaceLifecycle, !info.supportsSurfaceLifecycle {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        let host = HostReference(hostID: hostID, generation: generation)
        let current = try await routedOwner(for: id, access: .currentLive, expectedHost: host)
        guard !stopped, current.key == owner.key else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        try Task.checkCancellation()
        return (current.peer, current.key, host)
    }

    func validateConversationOwner(for id: TerminalSessionID, key: HostBuildKey, host: HostReference) async throws {
        let current = try await routedOwner(for: id, access: .currentLive, expectedHost: host)
        guard current.key == key, !stopped else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        try Task.checkCancellation()
    }

    public func recover(_ id: TerminalSessionID,
                        configuration: OpenCodeConfigurationReference?,
                        operationID: UUID,
                        target: OpenCodeResumeContext?,
                        newConversation: Bool) async throws -> TerminalSession {
        // A lost reply or a same-build partial publication can remove the old
        // CURRENT row before the caller retries. Resolve and validate the bound
        // durable operation/review first; never mint a second source context or
        // target attempt merely because the old visible row disappeared.
        let storedReview: HostRecoveryReview?
        do { storedReview = try await directory.recoveryReview(operationID) }
        catch {
            throw TerminalHostError.launchFailed(
                (Self.lifecycleIssue(error) ?? .storageUnavailable).rawValue)
        }
        if let storedReview {
            guard storedReview.route.current.terminalID == id else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
            do {
                try validateStoredRecoveryRequest(
                    storedReview, configuration: configuration,
                    target: target, newConversation: newConversation)
                return try await completeRecovery(review: storedReview)
            } catch {
                recordNewWorkFailure(error)
                throw error
            }
        }

        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
        let merged = await merge(snapshot: snapshot)
        guard let row = merged.rows[id] else { throw TerminalHostError.unknownTerminal }
        guard let recordID = row.session.recordID else {
            // A legacy/unrouted row has no directory transfer identity. Only an
            // owner that advertises lifecycle/transfer can express a fresh
            // Claude/Codex; an old Host must be refused before its recovery
            // fallback turns that request into a new OpenCode conversation.
            if newConversation, target == nil {
                let requested = row.session.recoveryHarness ?? row.session.harness
                if requested == .claudeCode || requested == .codexCLI {
                    guard let record = snapshot.runtimes.first(where: { $0.key == row.key }) else {
                        throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
                    }
                    let entry = try await owner(for: record)
                    guard entry.info.supportsHostLifecycle,
                          entry.info.supportsRecordTransfer else {
                        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
                    }
                    if requested == .claudeCode, !entry.info.supportsClaudeRecovery {
                        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
                    }
                }
            }
            let peer = try await newWorkPeer()
            guard let active = snapshot.active,
                  let current = try await currentOwnerKey(for: id, snapshot: snapshot),
                  current == active else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
            do {
                let recovered = try await peer.recover(id, configuration: configuration,
                                                       operationID: operationID, target: target,
                                                       newConversation: newConversation)
                await catalogueChanged()
                return recovered
            } catch {
                recordNewWorkFailure(error)
                throw error
            }
        }
        guard !row.session.process.isLive else {
            throw TerminalHostError.stillRunning
        }
        // Existing stored reviews were resolved above and may continue their
        // lost-reply query. A NEW record-backed preparation is new work and must
        // wait for the user's explicit retained-runtime choice before reserving,
        // reviewing or spawning anything.
        if let newWorkBlock {
            throw TerminalHostError.launchFailed(newWorkBlock)
        }
        let restoration = try await recoveryRestoration(
            for: row.session, configuration: configuration,
            target: target, newConversation: newConversation)
        let coordinator = HostRecordUpgradeCoordinator(
            directory: directory, peers: self, catalogueBase: catalogueBase,
            harnessLookup: harnessLookup, resolveOpenCodeVersion: resolveOpenCodeVersion)
        do {
            let review = try await coordinator.prepareRecovery(
                recordID: recordID, restoration: restoration, operationID: operationID)
            return try await completeRecovery(review: review, coordinator: coordinator)
        } catch {
            recordNewWorkFailure(error)
            throw error
        }
    }

    private func completeRecovery(review: HostRecoveryReview,
                                  coordinator: HostRecordUpgradeCoordinator? = nil) async throws
        -> TerminalSession {
        let coordinator = coordinator ?? HostRecordUpgradeCoordinator(
            directory: directory, peers: self, catalogueBase: catalogueBase,
            harnessLookup: harnessLookup, resolveOpenCodeVersion: resolveOpenCodeVersion)
        let status = try await coordinator.recover(review)
        await catalogueChanged()
        guard let target = status.target else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.targetOutcomeUnknown.rawValue)
        }
        let visible = await sessions()
        guard let restored = visible.first(where: {
            $0.recordID == review.route.recordID && $0.id == target.terminalID
        }) else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.targetOutcomeUnknown.rawValue)
        }
        return restored
    }

    /// The public request is an idempotency key only for its exact terminal and
    /// destination. A reused operation ID with another terminal or a different
    /// explicit choice is refused before any source context is prepared.
    private func validateStoredRecoveryRequest(
        _ review: HostRecoveryReview,
        configuration: OpenCodeConfigurationReference?,
        target: OpenCodeResumeContext?,
        newConversation: Bool
    ) throws {
        switch review.context.restoration {
        case .freshHarness(_, let directory, let storedConfiguration):
            guard newConversation else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
            if var target {
                target.launch.bridgeID = nil
                guard target.launch.workingDirectory == directory else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
                }
            }
            // The same precedence used by `recoveryRestoration`: the explicit
            // override wins over the form target's saved configuration. Compare
            // the resulting effective configuration with the committed request,
            // never the losing target value against the stored override.
            guard (configuration ?? target?.configuration) == storedConfiguration else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
        case .openCode(let stored):
            guard !newConversation else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
            if var target {
                target.launch.bridgeID = nil
                var expected = stored
                expected.launch.bridgeID = nil
                guard target.sessionID == expected.sessionID,
                      target.launch == expected.launch else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
                }
            }
            guard (configuration ?? target?.configuration) == stored.configuration else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
        case .openCodeConversation(let stored):
            guard !newConversation || (stored.tabs.isEmpty && stored.selected == nil) else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
            if var target {
                target.launch.bridgeID = nil
                guard target.launch == stored.launch,
                      newConversation || target.sessionID == stored.selected else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
                }
            }
            guard (configuration ?? target?.configuration) == stored.configuration else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
        case .shell:
            guard !newConversation, target == nil else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
        case .claudeCode(let stored, _):
            // A reviewed Claude restore has no OpenCode target/configuration and
            // cannot be combined with a fresh-conversation request.
            guard !newConversation, target == nil, configuration == nil,
                  stored.hasResumableIdentity else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
        }
    }

    func recoveryRestoration(
        for session: TerminalSession,
        configuration: OpenCodeConfigurationReference?,
        target: OpenCodeResumeContext?,
        newConversation: Bool
    ) async throws -> HostRestoration {
        let harness = session.recoveryHarness ?? session.harness
        if session.surface == .conversation {
            var launch: OpenCodeLaunchContext
            if let target { launch = target.launch }
            else if let resume = session.openCodeResume { launch = resume.launch }
            else {
                // Untouched Home has no resume ID. Read its owner-qualified
                // durable launch context instead of inventing a conversation.
                guard let recordID = session.recordID,
                      let route = try await directory.route(recordID),
                      route.current.terminalID == session.id,
                      let runtime = try await directory.snapshot().runtimes.first(where: {
                          $0.hostID == route.current.host.hostID
                      }) else { throw HostLifecycleIssue.recoveryUnavailable }
                let url = try HostServicePaths.managedCatalogueDirectory(
                    namespace: runtime.namespace, build: runtime.key, base: catalogueBase)
                let store = try SessionStore(directory: url, readOnly: true, managed: true,
                    namespace: runtime.namespace)
                guard store.hostID == runtime.hostID,
                      try store.recordForRoute(route).terminal.id == session.id,
                      let saved = try store.conversationRestoration(terminalID: session.id) else {
                    throw HostLifecycleIssue.recoveryUnavailable
                }
                launch = saved.launch
            }
            launch.bridgeID = nil
            var tabs = newConversation ? [] : (session.openCodeConversationTabs ?? [])
            var selected = newConversation ? nil : session.openCodeConversationSelected
            if let target, !newConversation {
                if session.openCodeResume.map({
                    PersistentTerminalHost.compatibleStorage($0.launch, launch)
                }) != true { tabs = [] }
                if !tabs.contains(target.sessionID) { tabs.append(target.sessionID) }
                selected = target.sessionID
            }
            return .openCodeConversation(try HostConversationRestoration(launch: launch,
                configuration: configuration ?? target?.configuration, tabs: tabs, selected: selected))
        }
        if newConversation {
            // An explicit OpenCode form target selects a fresh OpenCode TUI even
            // when the record was originally Claude/Codex and this is its earlier
            // OpenCode form. Without a target the fresh-session action keeps the
            // record's original managed harness. An empty conversation ID is
            // valid here: no resume identity is invented.
            if let target {
                return .freshHarness(.opencode,
                                     directory: target.launch.workingDirectory,
                                     configuration: configuration ?? target.configuration)
            }
            return .freshHarness(harness, directory: session.workingDirectory,
                                 configuration: configuration)
        }
        if var explicit = target {
            explicit.launch.bridgeID = nil
            if let configuration { explicit.configuration = configuration }
            return .openCode(explicit)
        }
        switch harness {
        case .shell:
            return .shell(directory: session.workingDirectory)
        case .opencode:
            guard var resume = session.openCodeResume, resume.isValid else {
                throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.invalidTarget.rawValue)
            }
            resume.launch.bridgeID = nil
            resume.configuration = configuration
            return .openCode(resume)
        case .claudeCode:
            guard let snapshot = session.claudeCodeSession,
                  snapshot.hasResumableIdentity else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.recoveryUnavailable.rawValue)
            }
            return .claudeCode(snapshot, directory: session.workingDirectory)
        case .codexCLI:
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
    }

    public func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        try await newWorkPeer().createWorktree(request, operationID: operationID)
    }

    public func worktrees(at directory: String) async throws -> [GitWorktree] {
        try await newWorkPeer().worktrees(at: directory)
    }

    public func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        try await newWorkPeer().repositorySnapshot(at: directory)
    }

    public func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        try await newWorkPeer().repositoryDiff(at: directory, path: path, side: side)
    }

    // MARK: - Per-terminal routing

    public func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        try await routedPeer(for: id, access: .currentDurable).mutateMetadata(id, mutation: mutation)
        await catalogueChanged()
    }

    public func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws {
        try await routedPeer(for: id, access: .currentDurable).updateMetadata(id, metadata: metadata)
        await catalogueChanged()
    }

    public func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        let target = try await sendTarget(for: id)
        // Recheck actor-local authority after the resolver or peer awaits. The
        // owner RPC still validates terminal ownership; these checks prevent a
        // known-stale dispatch without claiming an atomic route lock.
        guard !stopped else { throw TerminalHostError.notRunning }
        guard !Task.isCancelled else { throw CancellationError() }
        if latestMerge?.merged.conflicting.contains(id) == true {
            directLiveRoutes.removeValue(forKey: id)
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        guard let current = connected[target.key],
              current.record.hostID == target.hostID,
              current.info.hostID == target.hostID,
              current.info.buildIdentity?.hostBuild?.key == target.key else {
            directLiveRoutes.removeValue(forKey: id)
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        try await current.peer.sendInput(bytes, to: id)
    }

    public func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        try await routedPeer(for: id, access: .currentLive).resize(id, columns: columns, rows: rows)
    }

    public func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        try await routedPeer(for: id, access: .historicalRead).preview(id, lines: lines)
    }

    public func terminate(_ id: TerminalSessionID) async throws {
        try await routedPeer(for: id, access: .currentLive).terminate(id)
        await catalogueChanged()
    }

    /// Each owner ends only its own reviewed set, in stable build order.
    public func terminateForQuit(_ ids: [TerminalSessionID]) async throws {
        var grouped: [HostBuildKey: [TerminalSessionID]] = [:]
        for id in ids {
            let owner = try await routedOwner(for: id, access: .currentLive)
            grouped[owner.key, default: []].append(id)
        }
        for (key, owned) in grouped.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            guard let peer = connected[key]?.peer else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
            }
            try await peer.terminateForQuit(owned)
        }
        await catalogueChanged()
    }

    public func forget(_ id: TerminalSessionID) async throws {
        try await routedPeer(for: id, access: .historicalRead).forget(id)
        await catalogueChanged()
    }

    /// Reviews only the exact current owner/route for the combined action. An
    /// owner that does not advertise the capability returns nil; no other owner
    /// or historical route is substituted.
    public func reviewEndAndForget(_ id: TerminalSessionID) async throws -> HostEndAndForgetReview? {
        guard !stopped else { throw TerminalHostError.notRunning }
        let owner = try await routedOwner(for: id, access: .currentLive)
        guard let info = await owner.peer.runtimeInfo(), info.supportsEndAndForget,
              !stopped else { return nil }
        guard let review = try await owner.peer.reviewEndAndForget(id) else { return nil }
        guard review.route.current.terminalID == id,
              let route = try await directory.route(review.route.recordID),
              route == review.route else {
            throw TerminalHostError.endAndForget(.staleReview)
        }
        guard let after = await owner.peer.runtimeInfo(),
              after.hostID == review.route.current.host.hostID,
              after.generation == review.route.current.host.generation,
              after.supportsEndAndForget, !stopped else {
            throw TerminalHostError.endAndForget(.staleReview)
        }
        return review
    }

    public func endAndForget(_ review: HostEndAndForgetReview) async throws {
        guard !stopped else { throw TerminalHostError.notRunning }
        let owner = try await reviewedOwner(for: review.route)
        guard let info = await owner.peer.runtimeInfo(),
              info.hostID == review.route.current.host.hostID,
              info.generation == review.route.current.host.generation,
              info.supportsEndAndForget, !stopped else {
            throw TerminalHostError.endAndForget(.unsupported)
        }
        guard let route = try await directory.route(review.route.recordID),
              route == review.route else {
            throw TerminalHostError.endAndForget(.staleReview)
        }
        do {
            try await owner.peer.endAndForget(review)
        } catch {
            await catalogueChanged()
            throw error
        }
        await catalogueChanged()
    }

    /// Resolve the exact owner from the reviewed route rather than the current
    /// history page. A row that scrolled out of the page must not become a
    /// different-owner or successor execution.
    private func reviewedOwner(for route: HostRecordRoute) async throws
        -> (peer: any HostLifecyclePeer, key: HostBuildKey) {
        guard !stopped else { throw TerminalHostError.notRunning }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
        guard !stopped,
              let record = snapshot.runtimes.first(where: {
                  $0.hostID == route.current.host.hostID && $0.phase != .retired
              }) else {
            throw TerminalHostError.endAndForget(.staleReview)
        }
        let entry: Connected
        do { entry = try await owner(for: record) }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue) }
        guard !stopped,
              let info = await entry.peer.runtimeInfo(),
              info.hostID == route.current.host.hostID,
              info.generation == route.current.host.generation,
              info.buildIdentity?.hostBuild?.key == record.key,
              info.supportsEndAndForget else {
            throw TerminalHostError.endAndForget(.staleReview)
        }
        guard let current = try await directory.route(route.recordID),
              current == route, !stopped else {
            throw TerminalHostError.endAndForget(.staleReview)
        }
        return (entry.peer, record.key)
    }

    public func takeControl(_ id: TerminalSessionID) async throws {
        try await routedPeer(for: id, access: .currentLive).takeControl(id)
        for (virtual, route) in attachmentRoutes where route.terminal == id {
            attachmentRoutes[virtual]?.controlling = true
        }
        for (virtual, route) in conversationAttachmentRoutes where route.terminal == id {
            conversationAttachmentRoutes[virtual]?.controlling = true
        }
    }

    public func setAppearance(_ appearance: TerminalAppearance) async {
        guard !stopped else { return }
        // Only runtimes this client already holds a connection to and whose
        // CURRENT directory phase is still manageable: a retired build is never
        // started, awakened or mutated just to receive client appearance. A
        // runtime that connects later receives the stored value in `admit`.
        storedAppearance = appearance
        guard let snapshot = try? await directory.snapshot(), !stopped else { return }
        let manageable = Set(snapshot.runtimes.filter { $0.phase != .retired }.map(\.key))
        for (key, entry) in connected where manageable.contains(key) {
            guard !stopped else { return }
            await entry.peer.setAppearance(appearance)
        }
    }

    // MARK: - Connections

    /// Controlled interleaving seam after a completed connection is published
    /// and before its first caller resumes. It is inert unless a test installs
    /// it.
    func setAdmissionPublicationBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        admissionPublicationBarrierForTesting = barrier
    }

    /// Upgrade coordination hook: the one connection for this build, created at
    /// most once even under concurrent callers.
    func peer(for key: HostBuildKey) async throws -> any HostLifecyclePeer {
        guard !stopped else { throw TerminalHostError.notRunning }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
        guard let record = snapshot.runtimes.first(where: { $0.key == key }) else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        // The coordination hook is not an alternate wake path for retired work.
        guard record.phase != .retired else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        return try await owner(for: record).peer
    }

    /// Run at most one durable lifecycle effect for an operation at a time. The
    /// effect itself owns persistence; this only prevents two windows sharing the
    /// same facade from issuing duplicate source-end/import calls.
    func coordinateLifecycleOperation(
        _ id: UUID,
        _ body: @escaping @Sendable () async throws -> HostUpgradeStatus
    ) async throws -> HostUpgradeStatus {
        if let existing = lifecycleFlights[id] {
            return try await existing.task.value
        }
        let token = UUID()
        let task = Task { try await body() }
        lifecycleFlights[id] = LifecycleFlight(token: token, task: task)
        do {
            let value = try await task.value
            if lifecycleFlights[id]?.token == token {
                lifecycleFlights.removeValue(forKey: id)
            }
            return value
        } catch {
            if lifecycleFlights[id]?.token == token {
                lifecycleFlights.removeValue(forKey: id)
            }
            throw error
        }
    }

    func owner(for record: HostRuntimeRecord) async throws -> Connected {
        guard !stopped else { throw TerminalHostError.notRunning }
        // The central retired admission guard. Every peer path (including the
        // upgrade coordination hook) passes through here before a connection can
        // be created or reused; a retired build is catalogue-only.
        guard record.phase != .retired else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        let epoch = lifecycleEpoch
        if let existing = connected[record.key] {
            guard existing.record.hostID == record.hostID else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
            }
            try Self.validateIdentity(record: record, info: existing.info)
            return existing
        }
        if let inFlight = connecting[record.key] {
            // The connect task performs its own admission, including the stored
            // appearance await. Joiners can never observe a peer published after
            // teardown: this await is followed by a fresh lifecycle check.
            let value = try await inFlight.task.value
            return try admitted(value, epoch: epoch)
        }

        let token = UUID()
        let task = Task<Connected, any Error> { [weak self, connect] in
            guard let self else { throw TerminalHostError.notRunning }
            guard await self.connectionIsCurrent(epoch) else { throw TerminalHostError.notRunning }
            let peer = try await connect(record)
            guard await self.connectionIsCurrent(epoch) else {
                await peer.disconnect()
                throw TerminalHostError.notRunning
            }
            // Read a lazy client's hello/list result and its exact cause in one
            // turn. A nil runtimeInfo() alone cannot diagnose a failed hello.
            let info: HostRuntimeInfo?
            let failure: (any Error)?
            if let remote = peer as? RemoteTerminalHost {
                let result = await remote.readCatalogue()
                info = result.info
                failure = result.failure
            } else {
                _ = await peer.sessions()
                guard await self.connectionIsCurrent(epoch) else {
                    await peer.disconnect()
                    throw TerminalHostError.notRunning
                }
                info = await peer.runtimeInfo()
                failure = nil
            }
            guard await self.connectionIsCurrent(epoch) else {
                await peer.disconnect()
                throw TerminalHostError.notRunning
            }
            guard let info else {
                let cause: any Error
                if let failure { cause = failure }
                else {
                    let detail = await peer.availabilityProblem() ?? HostLifecycleIssue.unavailable.rawValue
                    cause = TerminalHostError.launchFailed(detail)
                }
                await peer.disconnect()
                if Task.isCancelled || cause is CancellationError { throw CancellationError() }
                throw CatalogueAdmissionFailure(cause: cause)
            }
            // A build hash, bundle path or socket is not identity authority.
            // A newly opened socket is closed on every rejection path.
            do { try Self.validateIdentity(record: record, info: info) }
            catch {
                await peer.disconnect()
                throw error
            }
            return try await self.admit(Connected(record: record, peer: peer, info: info),
                                        for: record, token: token, epoch: epoch)
        }
        connecting[record.key] = Connecting(token: token, task: task)
        let value: Connected
        do {
            value = try await task.value
        } catch {
            if connecting[record.key]?.token == token {
                connecting.removeValue(forKey: record.key)
            }
            if !stopped, lifecycleEpoch == epoch { problems[record.key] = Self.describe(error) }
            throw error
        }
        return try admitted(value, epoch: epoch)
    }

    /// Rejects a caller that resumed after its connection was published but is
    /// no longer current, or that has been cancelled while waiting. The shared
    /// admitted peer is never disconnected: other callers and later work own it.
    /// A cancelled caller is a caller-local refusal, not a candidate transport
    /// failure, and must not record an owner problem or block new work.
    private func admitted(_ value: Connected, epoch: UInt64) throws -> Connected {
        guard !stopped, lifecycleEpoch == epoch else { throw TerminalHostError.notRunning }
        guard !Task.isCancelled else { throw CancellationError() }
        return value
    }

    /// Installs a completed connection only while its admission generation is
    /// current. The stored appearance is applied before publication; every await
    /// after the first guard is followed by a fresh cancellation/stopped/epoch
    /// check. A peer that is not installed is closed exactly once.
    private func admit(_ value: Connected, for record: HostRuntimeRecord,
                       token: UUID, epoch: UInt64) async throws -> Connected {
        guard !stopped, lifecycleEpoch == epoch, !Task.isCancelled else {
            await value.peer.disconnect()
            throw TerminalHostError.notRunning
        }
        if let existing = connected[record.key] {
            if connecting[record.key]?.token == token {
                connecting.removeValue(forKey: record.key)
            }
            return existing
        }
        do { try Self.validateIdentity(record: record, info: value.info) }
        catch {
            await value.peer.disconnect()
            throw error
        }
        if let storedAppearance {
            await value.peer.setAppearance(storedAppearance)
            guard !stopped, lifecycleEpoch == epoch, !Task.isCancelled else {
                await value.peer.disconnect()
                if connecting[record.key]?.token == token {
                    connecting.removeValue(forKey: record.key)
                }
                throw TerminalHostError.notRunning
            }
        }
        guard !stopped, lifecycleEpoch == epoch, !Task.isCancelled else {
            await value.peer.disconnect()
            throw TerminalHostError.notRunning
        }
        connected[record.key] = value
        if connecting[record.key]?.token == token {
            connecting.removeValue(forKey: record.key)
        }
        problems[record.key] = nil
        if let barrier = admissionPublicationBarrierForTesting { await barrier() }
        // A caller may only receive the value after the final publication
        // boundary. On teardown the peer is already closed by `disconnect` (it
        // was published), so a failed admission must not close it a second time.
        guard !stopped, lifecycleEpoch == epoch else { throw TerminalHostError.notRunning }
        return value
    }

    private func connectionIsCurrent(_ epoch: UInt64) -> Bool {
        !stopped && lifecycleEpoch == epoch
    }

    private static func validateIdentity(record: HostRuntimeRecord,
                                         info: HostRuntimeInfo) throws {
        guard info.hostID == record.hostID else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        // The directory key is the immutable Host input manifest, not a bundle
        // path or socket. A reused endpoint owned by another build must fail.
        guard info.buildIdentity?.hostBuild?.key == record.key else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        guard info.generation != nil else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.invalidRuntime.rawValue)
        }
    }

    private func healthyInfo(for record: HostRuntimeRecord,
                             entry: Connected) async -> HostRuntimeInfo? {
        guard record.phase != .retired, !stopped,
              await entry.peer.availabilityProblem() == nil else { return nil }
        guard !stopped else { return nil }
        guard let info = await entry.peer.runtimeInfo(),
              info.hostID == record.hostID,
              info.buildIdentity?.hostBuild?.key == record.key,
              !stopped else { return nil }
        problems[record.key] = nil
        return info
    }

    private func newWorkPeer() async throws -> any HostLifecyclePeer {
        guard !stopped else { throw TerminalHostError.notRunning }
        if let newWorkBlock {
            throw TerminalHostError.launchFailed(newWorkBlock)
        }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
        guard snapshot.maintenanceID == nil else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        guard let active = snapshot.active,
              let record = snapshot.runtimes.first(where: { $0.key == active }),
              record.phase != .retired else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        do {
            let peer = try await owner(for: record).peer
            guard !stopped else { throw TerminalHostError.notRunning }
            // Include the cached-owner path: a cancelled caller must not start
            // a PTY after admission merely because the connection was already
            // installed. Cancellation is caller-local and never a candidate
            // transport failure.
            guard !Task.isCancelled else { throw CancellationError() }
            return peer
        } catch {
            recordNewWorkFailure(error)
            if error is CatalogueAdmissionFailure {
                throw TerminalHostError.launchFailed(Self.describe(error))
            }
            throw error
        }
    }

    func recordNewWorkFailure(_ error: any Error) {
        guard !stopped else { return }
        if error is CatalogueAdmissionFailure {
            newWorkBlock = Self.describe(error)
            return
        }
        switch Self.lifecycleIssue(error) {
        case .unavailable, .invalidRuntime, .wrongOwner, .incompatibleSchema:
            newWorkBlock = Self.describe(error)
        case nil:
            if case .notRunning = error as? TerminalHostError { newWorkBlock = Self.describe(error) }
        default:
            break
        }
    }

    // MARK: - Disconnect

    /// Releases every stream, grant and connection. It never terminates a PTY
    /// and never stops a Host. Pending connect/attach work is cancelled and
    /// fenced by `lifecycleEpoch`; teardown never waits for a peer that ignores
    /// cancellation.
    public func disconnect() async {
        guard !stopped else { return }
        stopped = true
        lifecycleEpoch &+= 1

        for task in subscriptions.values { task.cancel() }
        subscriptions.removeAll()
        for route in attachmentRoutes.values {
            route.task?.cancel()
            route.continuation.finish()
        }
        attachmentRoutes.removeAll()
        directLiveRoutes.removeAll()
        let conversations = conversationAttachmentRoutes
        conversationAttachmentRoutes.removeAll()
        for route in conversations.values {
            route.task?.cancel()
            route.continuation.finish()
        }
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers.removeAll()
        for entry in connecting.values { entry.task.cancel() }
        connecting.removeAll()

        let existing = connected
        connected.removeAll()
        latestMerge = nil
        for route in conversations.values { await route.peer.detach(route.real) }
        for entry in existing.values { await entry.peer.disconnect() }
    }

    // MARK: - Catalogue merge

    private func currentOwnerKey(for terminal: TerminalSessionID,
                                 snapshot: HostDirectorySnapshot) async throws -> HostBuildKey? {
        if let key = attachmentRoutes.values.first(where: { $0.terminal == terminal })?.key {
            return key
        }
        let merged = await merge(snapshot: snapshot)
        return merged.owners[terminal]
    }

    /// The input-only fast path. Returning from the direct branch still performs
    /// the caller's final pre-dispatch checks; nil asks for the existing full
    /// resolver and never precedes an input send on an unproven route.
    private func sendTarget(for terminal: TerminalSessionID) async throws -> SendTarget {
        if let direct = try await directSendTarget(for: terminal) {
            return direct
        }
        directLiveRoutes.removeValue(forKey: terminal)
        let owner = try await routedOwner(for: terminal, access: .currentLive,
                                          cacheLiveRoute: true)
        guard !stopped else { throw TerminalHostError.notRunning }
        guard let entry = connected[owner.key] else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        return SendTarget(key: owner.key, hostID: entry.record.hostID)
    }

    private func directSendTarget(for terminal: TerminalSessionID) async throws -> SendTarget? {
        guard let cached = directLiveRoutes[terminal] else { return nil }
        // A collision already observed by a merge stays refused. The direct
        // route is a hot-path shortcut, never identity authority over a
        // conflicting terminal UUID.
        if latestMerge?.merged.conflicting.contains(terminal) == true {
            directLiveRoutes.removeValue(forKey: terminal)
            return nil
        }
        guard let entry = connected[cached.key],
              entry.record.key == cached.key,
              entry.record.hostID == cached.hostID,
              entry.info.hostID == cached.hostID,
              entry.info.buildIdentity?.hostBuild?.key == cached.key else {
            directLiveRoutes.removeValue(forKey: terminal)
            return nil
        }

        // Only the owning peer is consulted, and only for local availability
        // and its current executing identity. This keeps the generation fence
        // without reading any owner's catalogue.
        guard await entry.peer.availabilityProblem() == nil,
              let live = await entry.peer.runtimeInfo(),
              live.hostID == cached.hostID,
              live.buildIdentity?.hostBuild?.key == cached.key,
              let generation = live.generation,
              generation == cached.generation else {
            directLiveRoutes.removeValue(forKey: terminal)
            return nil
        }

        // The peer awaits above are a real invalidation window. Re-read the
        // authoritative owner phase and per-record route afterwards, then make
        // sure the same admitted connection is still installed.
        guard try await directRouteIsCurrent(cached, terminal: terminal) else {
            directLiveRoutes.removeValue(forKey: terminal)
            return nil
        }
        guard let current = connected[cached.key],
              current.record.key == cached.key,
              current.record.hostID == cached.hostID,
              current.info.hostID == cached.hostID,
              current.info.buildIdentity?.hostBuild?.key == cached.key else {
            directLiveRoutes.removeValue(forKey: terminal)
            return nil
        }
        guard !stopped else { throw TerminalHostError.notRunning }
        guard !Task.isCancelled else { throw CancellationError() }
        return SendTarget(key: cached.key, hostID: cached.hostID)
    }

    /// Re-read the directory's owner phase and route after the owner peer
    /// awaits. `snapshot()` and `route(_:)` are separate existing reads; the
    /// directory has no combined primitive. The owner RPC remains the final
    /// terminal-ownership authority, so this narrows the race without claiming
    /// an atomic route lock.
    private func directRouteIsCurrent(_ cached: DirectLiveRoute,
                                      terminal: TerminalSessionID) async throws -> Bool {
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { return false }
        guard !stopped else { throw TerminalHostError.notRunning }
        guard let record = snapshot.runtimes.first(where: { $0.key == cached.key }),
              record.hostID == cached.hostID,
              record.phase != .retired else { return false }

        let route: HostRecordRoute?
        do { route = try await directory.route(cached.recordID) }
        catch { return false }
        guard !stopped else { throw TerminalHostError.notRunning }
        guard let route else { return false }
        return route.revision == cached.revision
            && route.current.terminalID == terminal
            && route.current.host.hostID == cached.hostID
            && route.current.host.generation == cached.generation
    }

    /// Resolves one terminal to its owning Host and revalidates the directory
    /// route. A current-attempt operation fails closed when another build now
    /// owns the record; `historicalRead` additionally permits a read-only
    /// preview/forget of a retained older attempt by its own owner. Retired
    /// owners are branched before any connection is created.
    func routedPeer(for terminal: TerminalSessionID,
                    allowHistoricalRead: Bool = false) async throws -> any HostLifecyclePeer {
        try await routedPeer(for: terminal,
                             access: allowHistoricalRead ? .historicalRead : .currentLive)
    }

    func routedPeer(for terminal: TerminalSessionID,
                    access: RouteAccess) async throws -> any HostLifecyclePeer {
        try await routedOwner(for: terminal, access: access).peer
    }

    func routedOwner(for terminal: TerminalSessionID,
                     allowHistoricalRead: Bool = false) async throws
        -> (peer: any HostLifecyclePeer, key: HostBuildKey) {
        try await routedOwner(for: terminal,
                              access: allowHistoricalRead ? .historicalRead : .currentLive)
    }

    func routedOwner(for terminal: TerminalSessionID,
                     access: RouteAccess, expectedHost: HostReference? = nil,
                     cacheLiveRoute: Bool = false) async throws
        -> (peer: any HostLifecyclePeer, key: HostBuildKey) {
        guard !stopped else { throw TerminalHostError.notRunning }
        let snapshot: HostDirectorySnapshot
        do { snapshot = try await directory.snapshot() }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
        guard !stopped else { throw TerminalHostError.notRunning }

        let merged = await merge(snapshot: snapshot)
        guard !stopped else { throw TerminalHostError.notRunning }
        if merged.conflicting.contains(terminal) {
            // Conflicting discovery identities are refused, not resolved.
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        guard let row = merged.rows[terminal],
              let record = snapshot.runtimes.first(where: { $0.key == row.key }) else {
            throw TerminalHostError.unknownTerminal
        }
        // A retired build is a read-only catalogue. It is never started or
        // connected merely to serve a preview, forget or any incoming control.
        guard record.phase != .retired else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        let entry: Connected
        do { entry = try await owner(for: record) }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue) }
        guard !stopped else { throw TerminalHostError.notRunning }

        guard let recordID = row.session.recordID else {
            // Legacy/unrouted rows are owned by the single Host reporting them;
            // the Host still applies its own ownership checks.
            if let expectedHost {
                guard let live = await entry.peer.runtimeInfo(),
                      live.hostID == expectedHost.hostID, live.generation == expectedHost.generation else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
                }
                guard !stopped else { throw TerminalHostError.notRunning }
            }
            return (peer: entry.peer, key: row.key)
        }
        let route: HostRecordRoute?
        do { route = try await directory.route(recordID) }
        catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
        guard !stopped else { throw TerminalHostError.notRunning }
        guard let route else {
            // No committed attempt is current work. A retained row may still be
            // addressed read-only through the only owner that reports it.
            guard access == .historicalRead else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
            }
            return (peer: entry.peer, key: row.key)
        }
        if route.current.terminalID == terminal, route.current.host.hostID == record.hostID {
            if access == .currentLive {
                // Use the owner's current executing identity, not the identity
                // captured when the connection was first established.
                guard await entry.peer.availabilityProblem() == nil,
                      let live = await entry.peer.runtimeInfo(),
                      live.hostID == record.hostID,
                      live.buildIdentity?.hostBuild?.key == record.key,
                      let generation = live.generation,
                      generation == route.current.host.generation,
                      expectedHost.map({ $0 == route.current.host }) ?? true else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
                }
                guard !stopped else { throw TerminalHostError.notRunning }
                if expectedHost != nil {
                    let current: HostRecordRoute?
                    do { current = try await directory.route(recordID) }
                    catch { throw TerminalHostError.launchFailed(HostLifecycleIssue.storageUnavailable.rawValue) }
                    guard current == route else {
                        throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
                    }
                    guard !stopped else { throw TerminalHostError.notRunning }
                }
                if cacheLiveRoute {
                    directLiveRoutes[terminal] = DirectLiveRoute(
                        recordID: recordID, key: row.key, hostID: record.hostID,
                        generation: route.current.host.generation,
                        revision: route.revision)
                }
            }
            return (peer: entry.peer, key: row.key)
        }
        guard access == .historicalRead,
              route.current.host.hostID != record.hostID else {
            // The visible row is no longer this attempt: refuse input, attach and
            // metadata with a wrong-owner failure instead of writing to old work.
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        return (peer: entry.peer, key: row.key)
    }

    /// One row per logical record: the directory's current attempt wins, older
    /// attempts stay as history without replaying their attention or tabs. When
    /// the current attempt's own row has not arrived, an explicit unavailable
    /// projection keeps the logical record and never substitutes a source row.
    func mergeRows(_ catalogues: [(key: HostBuildKey, hostID: UUID,
                                   rows: [TerminalSession], retired: Bool)],
                   routes: [SessionRecordID: HostRecordRoute],
                   routesAvailable: Bool,
                   into computation: inout MergeComputation) {
        var ownersByTerminal: [TerminalSessionID: HostBuildKey] = [:]
        var conflicts: Set<TerminalSessionID> = []
        for catalogue in catalogues {
            for session in catalogue.rows {
                if let existing = ownersByTerminal[session.id], existing != catalogue.key {
                    conflicts.insert(session.id)
                } else {
                    ownersByTerminal[session.id] = catalogue.key
                }
            }
        }
        computation.merged.conflicting = conflicts

        var order = logicalCreatedAt
        var current: [SessionRecordID: (key: HostBuildKey, session: TerminalSession)] = [:]
        var templates: [SessionRecordID: (key: HostBuildKey, session: TerminalSession)] = [:]
        var legacy: [(key: HostBuildKey, session: TerminalSession)] = []
        let buildByHostID = Dictionary(uniqueKeysWithValues: catalogues.map { ($0.hostID, $0.key) })

        for catalogue in catalogues {
            for session in catalogue.rows {
                if let recordID = session.recordID {
                    if let existing = order[recordID] {
                        order[recordID] = min(existing, session.createdAt)
                    } else {
                        order[recordID] = session.createdAt
                    }
                }
                guard !conflicts.contains(session.id) else { continue }
                computation.merged.rows[session.id] = RowOwner(key: catalogue.key,
                                                               session: session)
                guard let recordID = session.recordID else {
                    legacy.append((catalogue.key, session))
                    continue
                }
                guard routesAvailable, let route = routes[recordID] else {
                    // Never infer a current attempt from catalogue presence. A
                    // retired catalogue's own durable rows are still history.
                    if catalogue.retired {
                        legacy.append((catalogue.key, session))
                    }
                    continue
                }
                if session.id == route.current.terminalID,
                   route.current.host.hostID == catalogue.hostID {
                    if current[recordID] == nil {
                        current[recordID] = (catalogue.key, session)
                    }
                } else if let existing = templates[recordID] {
                    if session.lastActivityAt > existing.session.lastActivityAt {
                        templates[recordID] = (catalogue.key, session)
                    }
                } else {
                    templates[recordID] = (catalogue.key, session)
                }
            }
        }

        for entry in legacy {
            computation.merged.sessions.append(entry.session)
            computation.merged.owners[entry.session.id] = entry.key
        }
        for (_, entry) in current {
            computation.merged.sessions.append(entry.session)
            computation.merged.owners[entry.session.id] = entry.key
        }
        for (recordID, route) in routes where current[recordID] == nil {
            guard let template = templates[recordID] else { continue }
            let owner = buildByHostID[route.current.host.hostID] ?? template.key
            let projection = unavailableCurrent(route: route, template: template.session,
                                                createdAt: order[recordID] ?? template.session.createdAt)
            computation.merged.sessions.append(projection)
            computation.merged.owners[projection.id] = owner
            computation.merged.rows[projection.id] = RowOwner(key: owner, session: projection)
        }

        computation.logicalCreatedAt = order
        computation.merged.sessions.sort {
            let left = $0.recordID.flatMap { order[$0] } ?? $0.createdAt
            let right = $1.recordID.flatMap { order[$0] } ?? $1.createdAt
            if left != right { return left < right }
            return $0.id.rawValue.uuidString < $1.id.rawValue.uuidString
        }
    }

    private func unavailableCurrent(route: HostRecordRoute, template: TerminalSession,
                                    createdAt: Date) -> TerminalSession {
        var projection = TerminalSession(
            id: route.current.terminalID,
            title: template.title,
            workingDirectory: template.workingDirectory,
            harness: template.harness,
            process: .unavailable,
            createdAt: createdAt,
            lastActivityAt: createdAt,
            openCodeConfiguration: template.openCodeConfiguration,
            recordID: route.recordID,
            metadata: template.metadata)
        // Attempt-local live facts never transfer to a new attempt.
        projection.openCodeAttention = nil
        projection.openCodeNativeTabs = nil
        projection.openCodeResume = nil
        projection.harnessSessionID = nil
        projection.activity = nil
        projection.retentionReason = nil
        projection.retentionWarning = "The current terminal attempt is unavailable from its Host"
        return projection
    }

    func merge(snapshot initial: HostDirectorySnapshot) async -> Merged {
        var snapshot = initial
        for _ in 0..<3 {
            mergeEpoch &+= 1
            let epoch = mergeEpoch
            let computation = await computeMerge(snapshot: snapshot)
            guard !stopped else { return Merged() }
            if epoch == mergeEpoch {
                return resolveMerge(computation, epoch: epoch)
            }
            if let latest = latestMerge, latest.epoch > epoch {
                return latest.merged
            }
            guard let fresh = try? await directory.snapshot() else {
                return resolveMerge(computation, epoch: epoch)
            }
            snapshot = fresh
        }
        // Bounded retry: a continuously superseded read must not spin forever.
        // The final computation participates in the same epoch/latest-result
        // rule; it can never publish an older projection over a newer commit.
        mergeEpoch &+= 1
        let epoch = mergeEpoch
        let computation = await computeMerge(snapshot: snapshot)
        return resolveMerge(computation, epoch: epoch)
    }

    /// Commits only the newest computation. A superseded computation returns
    /// the newer committed result when one exists; otherwise the caller may use
    /// its own read but this method does not publish it or replace the caches.
    private func resolveMerge(_ computation: MergeComputation, epoch: UInt64) -> Merged {
        guard !stopped else { return Merged() }
        if epoch == mergeEpoch {
            commit(computation, epoch: epoch)
            return computation.merged
        }
        if let latest = latestMerge, latest.epoch > epoch { return latest.merged }
        return computation.merged
    }

    private func commit(_ computation: MergeComputation, epoch: UInt64) {
        for (key, rows) in computation.lastKnown { lastKnown[key] = rows }
        for (key, problem) in computation.problems { problems[key] = problem }
        for key in computation.clearProblems { problems.removeValue(forKey: key) }
        for (key, more) in computation.retiredMore {
            if more { retiredHasMore.insert(key) } else { retiredHasMore.remove(key) }
        }
        for (recordID, createdAt) in computation.logicalCreatedAt {
            if let existing = logicalCreatedAt[recordID] {
                logicalCreatedAt[recordID] = min(existing, createdAt)
            } else {
                logicalCreatedAt[recordID] = createdAt
            }
        }
        latestMerge = (epoch: epoch, merged: computation.merged)
        // If a publish-triggering read was superseded, the winning commit
        // still wakes the stream. Never emit its losing computation instead.
        if catalogueUpdatePending {
            catalogueUpdatePending = false
            yieldCatalogueRows(computation.merged.sessions)
        }
    }

    private func computeMerge(snapshot: HostDirectorySnapshot) async -> MergeComputation {
        var computation = MergeComputation()
        computation.merged.active = snapshot.active
        for record in snapshot.runtimes {
            computation.merged.phases[record.key] = record.phase
        }
        let ordered = snapshot.runtimes.sorted { $0.key.rawValue < $1.key.rawValue }
        var catalogues: [(key: HostBuildKey, hostID: UUID,
                          rows: [TerminalSession], retired: Bool)] = []
        var capableOwners: [HostBuildKey: HostReference] = [:]
        for record in ordered {
            guard !stopped else { break }
            if record.phase == .retired {
                let page = readOnlyCatalogue(record, limit: retiredLimits[record.key] ?? 200)
                if let problem = page.problem {
                    // A failed read-only open/page is an owner-local problem,
                    // not empty history and not exhaustion. Keep the last valid
                    // visible page and leave `hasMore` unknown (true).
                    computation.problems[record.key] = problem
                    computation.merged.problems[record.key] = problem
                    let retained = lastKnown[record.key] ?? page.sessions
                    if !retained.isEmpty {
                        computation.merged.retiredHostsWithHistory.insert(record.hostID)
                    }
                    computation.lastKnown[record.key] = retained
                    computation.retiredMore[record.key] = true
                    catalogues.append((record.key, record.hostID, retained, true))
                } else {
                    if !page.sessions.isEmpty {
                        computation.merged.retiredHostsWithHistory.insert(record.hostID)
                    }
                    computation.lastKnown[record.key] = page.sessions
                    computation.retiredMore[record.key] = page.hasMore
                    computation.clearProblems.insert(record.key)
                    catalogues.append((record.key, record.hostID, page.sessions, true))
                }
                continue
            }
            let outcome = await readOwner(record)
            computation.lastKnown[record.key] = outcome.rows
            if let problem = outcome.problem {
                computation.problems[record.key] = problem
                computation.merged.problems[record.key] = problem
                if outcome.unreachable {
                    computation.merged.unreachableOwners.insert(record.key)
                }
            } else {
                computation.clearProblems.insert(record.key)
                if outcome.info != nil {
                    computation.merged.healthyOwners.insert(record.key)
                }
                if let info = outcome.info, info.supportsEndAndForget, let generation = info.generation {
                    capableOwners[record.key] = HostReference(hostID: record.hostID, generation: generation)
                }
            }
            catalogues.append((record.key, record.hostID, outcome.rows, false))
        }

        var recordIDs: [SessionRecordID] = []
        var seen: Set<SessionRecordID> = []
        for catalogue in catalogues {
            for session in catalogue.rows {
                guard let recordID = session.recordID, seen.insert(recordID).inserted else { continue }
                recordIDs.append(recordID)
            }
        }
        var routes: [SessionRecordID: HostRecordRoute] = [:]
        var routesAvailable = true
        do { routes = try await directory.routes(for: recordIDs) }
        catch {
            routesAvailable = false
            computation.merged.problem = Self.describe(error)
        }
        guard !stopped else { return computation }
        mergeRows(catalogues, routes: routes, routesAvailable: routesAvailable,
                  into: &computation)
        if routesAvailable {
            // Use the owner hello and route already read for this catalogue,
            // not the Host selected for new work or an RPC per context menu.
            for session in computation.merged.sessions where session.process.isLive && session.surface != .conversation {
                guard let recordID = session.recordID, let route = routes[recordID],
                      route.revision == 1, route.current.terminalID == session.id,
                      let key = computation.merged.owners[session.id],
                      capableOwners[key] == route.current.host else { continue }
                computation.merged.endAndForgetCandidates.insert(session.id)
            }
            for catalogue in catalogues where catalogue.retired && computation.merged.problems[catalogue.key] == nil {
                for session in computation.merged.sessions where computation.merged.owners[session.id] == catalogue.key {
                    guard let record = session.recordID, session.retentionWarning == nil,
                          !session.process.isLive, session.process != .unavailable else { continue }
                    if let route = routes[record],
                       route.current.host.hostID != catalogue.hostID || route.current.terminalID != session.id {
                        continue
                    }
                    computation.merged.retiredOwners[session.id] = catalogue.hostID
                }
            }
        }
        return computation
    }

    private func readOwner(_ record: HostRuntimeRecord) async
        -> (rows: [TerminalSession], problem: String?, info: HostRuntimeInfo?,
            unreachable: Bool) {
        do {
            let entry = try await owner(for: record)
            guard !stopped else {
                return ([], HostLifecycleIssue.unavailable.rawValue, nil, false)
            }
            let rows: [TerminalSession]
            let info: HostRuntimeInfo?
            if let remote = entry.peer as? RemoteTerminalHost {
                let result = await remote.readCatalogue()
                if let error = result.failure {
                    return (result.rows, Self.describe(error), nil, error is HostEndpointUnavailable)
                }
                rows = result.rows
                info = result.info
            } else {
                rows = await entry.peer.sessions()
                if let problem = await entry.peer.availabilityProblem() {
                    return (rows, problem, nil, false)
                }
                info = await entry.peer.runtimeInfo()
            }
            guard !stopped else {
                return (rows, HostLifecycleIssue.unavailable.rawValue, nil, false)
            }
            guard let info else {
                return (rows, HostLifecycleIssue.unavailable.rawValue, nil, false)
            }
            do { try Self.validateIdentity(record: record, info: info) }
            catch { return (rows, Self.describe(error), nil, false) }
            if connected[record.key] != nil { connected[record.key]?.info = info }
            return (rows, nil, info, false)
        } catch {
            let cause = (error as? CatalogueAdmissionFailure)?.cause ?? error
            return (lastKnown[record.key] ?? [], Self.describe(cause), nil,
                    cause is HostEndpointUnavailable)
        }
    }

    /// Bounded read-only pages. The window grows by successive 200-row reads.
    /// Exhaustion is the next-row probe, never a failed count; a storage failure
    /// reports unknown exhaustion so it can never read as "done".
    func readOnlyCatalogue(_ record: HostRuntimeRecord, limit: Int) -> ReadOnlyPage {
        let failure = HostLifecycleIssue.storageUnavailable.rawValue
        guard let url = try? HostServicePaths.managedCatalogueDirectory(
                namespace: record.namespace, build: record.key, base: catalogueBase),
              let store = try? SessionStore(directory: url, readOnly: true, managed: true,
                                            namespace: record.namespace),
              store.hostID == record.hostID else {
            return ReadOnlyPage(sessions: [], hasMore: true, problem: failure)
        }
        let target = max(1, limit)
        var rows: [TerminalSession] = []
        var offset = 0
        while offset < target {
            let pageSize = min(200, target - offset)
            let page: [RetainedSession]
            do { page = try store.page(limit: pageSize, offset: offset) }
            catch {
                return ReadOnlyPage(sessions: rows, hasMore: true, problem: failure)
            }
            rows += page.map(\.terminal)
            if page.count < pageSize {
                return ReadOnlyPage(sessions: rows, hasMore: false, problem: nil)
            }
            offset += page.count
        }
        // A bounded next-row probe distinguishes a full window from a complete
        // catalogue without relying on a separate count that could fail alone.
        do {
            let next = try store.page(limit: 1, offset: offset)
            return ReadOnlyPage(sessions: rows, hasMore: !next.isEmpty, problem: nil)
        } catch {
            return ReadOnlyPage(sessions: rows, hasMore: true, problem: failure)
        }
    }

    // MARK: - Subscription upkeep

    func catalogueChanged() async {
        guard !stopped, let snapshot = try? await directory.snapshot() else { return }
        ensureSubscriptions(snapshot: snapshot)
        await refreshCatalogueAndPublish(snapshot)
    }

    private func refreshCatalogueAndPublish(_ snapshot: HostDirectorySnapshot) async {
        catalogueUpdatePending = true
        _ = await merge(snapshot: snapshot)
    }

    func ensureSubscriptions(snapshot: HostDirectorySnapshot) {
        guard !stopped, !subscribers.isEmpty else { return }
        let manageable = snapshot.runtimes.filter { $0.phase != .retired }
        let live = Set(manageable.map(\.key))
        for (key, task) in subscriptions where !live.contains(key) {
            task.cancel()
            subscriptions.removeValue(forKey: key)
        }
        for record in manageable where subscriptions[record.key] == nil {
            subscriptions[record.key] = Task { [weak self] in
                guard let self else { return }
                await self.consumeOwnerUpdates(record)
            }
        }
    }

    /// One cancellable task per owner. It owns its stream and reconnects without
    /// creating a second terminal.
    func consumeOwnerUpdates(_ record: HostRuntimeRecord) async {
        while !Task.isCancelled, !stopped {
            guard let entry = try? await owner(for: record) else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let stream = await entry.peer.sessionUpdates()
            for await rows in stream {
                guard !Task.isCancelled, !stopped else { break }
                lastKnown[record.key] = rows
                problems[record.key] = nil
                if let snapshot = try? await directory.snapshot() {
                    await refreshCatalogueAndPublish(snapshot)
                }
            }
            if Task.isCancelled || stopped { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private static func describe(_ error: any Error) -> String {
        if let issue = lifecycleIssue(error) { return issue.rawValue }
        let cause = (error as? CatalogueAdmissionFailure)?.cause ?? error
        if case .launchFailed(let reason) = cause as? TerminalHostError { return reason }
        return HostLifecycleIssue.unavailable.rawValue
    }

    nonisolated static func lifecycleIssue(_ error: any Error) -> HostLifecycleIssue? {
        let error = (error as? CatalogueAdmissionFailure)?.cause ?? error
        if let issue = error as? HostLifecycleIssue { return issue }
        guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
        return HostLifecycleIssue(rawValue: raw)
    }

    // MARK: - Attachment storage used by the +Attachments extension

    func routedTerminal(_ id: TerminalSessionID) async throws
        -> (any HostLifecyclePeer, HostBuildKey) {
        let owner = try await routedOwner(for: id, access: .currentLive)
        return (owner.peer, owner.key)
    }

    func connectedOwner(_ key: HostBuildKey) -> Connected? { connected[key] }

    func storeAttachment(_ virtual: UUID, key: HostBuildKey, terminal: TerminalSessionID,
                         real: UUID, controlling: Bool,
                         continuation: AsyncStream<PresentationUpdate>.Continuation) {
        attachmentRoutes[virtual] = MultiplexedAttachmentRoute(
            key: key, terminal: terminal, real: real, controlling: controlling,
            continuation: continuation)
    }

    func storeAttachmentTask(_ task: Task<Void, Never>, for virtual: UUID) {
        attachmentRoutes[virtual]?.task = task
    }
}

/// A client-side grant owned by the facade. The owner's real child attachment ID,
/// bridge and layout generation never leave the Host boundary.
struct MultiplexedAttachmentRoute: Sendable {
    let key: HostBuildKey
    let terminal: TerminalSessionID
    let real: UUID
    var controlling: Bool
    let continuation: AsyncStream<PresentationUpdate>.Continuation
    var task: Task<Void, Never>?
}
#endif
