import Foundation
import MuxHavenCore

/// Typed client failures. None of these carries a provider payload or endpoint.
enum OpenCodeConversationClientError: Error, Equatable, Sendable {
    case notStarted
    case stopped
    case noAttachment
    case ambiguousAttachment
    case unknownAttachment
    case noSelectedSession
    case staleSelection
    case foreignSession
    case unsupportedVersion(String)
    case noOlderHistory
    case unsupportedForm
    case requestNotFound
    case invalidFormValues
    case invalidPermissionReply
    case unsupportedLegacyMention
    case lost
}

/// One waiter released when the conversation's switch-readiness inputs change.
private final class ReadinessWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        let alreadyFinished = lock.withLock { () -> Bool in
            if finished { return true }
            self.continuation = continuation
            return false
        }
        if alreadyFinished { continuation.resume() }
    }

    func finish() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !finished else { return nil }
            finished = true
            let waiting = continuation
            continuation = nil
            return waiting
        }
        waiting?.resume()
    }
}

/// Host-side proof that a queued tab command still names the current attachment and
/// the layout observed when it was accepted. It is an internal seam, not a wire shape.
struct OpenCodeTabMutationAuthorization: Sendable {
    let attachmentID: UUID
    let bridgeID: UUID
    let layoutGeneration: UInt64
}

/// One conversation surface. It owns the event subscription, read scheduling,
/// explicit location context and tab list. Transcript rows enter only through
/// authoritative HTTP reads; events are bounded invalidations.
actor OpenCodeConversationClient {
    private let terminalID: TerminalSessionID
    private let surfaceID: UUID
    private let version: String
    private let directory: String
    private let variables: [String: String]?
    private let transport: any OpenCodeV2Transport
    private let generationEvents: OpenCodeGenerationEvents?
    private var initialPresentation: AsyncThrowingStream<OpenCodeV2Inbound, any Error>?
    private let bindExecutionRoot: (@Sendable (HarnessSessionID, Bool) async throws -> Void)?
    private let serviceTicket: OpenCodeServiceTicket?
    private let messagingGate: AgentMessagingDeliveryGate?
    private let sourceAdmission = HostSourceEndAdmission()
    private var reviewedContext: OpenCodeV2SessionContext?
    private var contextRefreshDeferred = false
    private var deferredContextEvents: [OpenCodeV2Event] = []
    private var deferredContextOverflow = false
    private let onReport: @Sendable (OpenCodeBridgeSnapshot) -> Void
    private let onLost: @Sendable () -> Void
    private let onTabs: @Sendable ([HarnessSessionID], HarnessSessionID?, UInt64) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    /// A separate heartbeat sleeper and monotonic clock. Status freshness must not
    /// depend on the presentation/reconnect sleep seam, whose tests drive time.
    private let heartbeatSleep: @Sendable (Duration) async throws -> Void
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant

    private let homeLocation: OpenCodeLocationContext

    private var tabList: [HarnessSessionID] = [] {
        didSet { if tabList != oldValue { sourceAdmission.contextChanged() } }
    }
    private var closedTabs: [HarnessSessionID] = []
    private var selectedTab: HarnessSessionID? {
        didSet { if selectedTab != oldValue { sourceAdmission.contextChanged() } }
    }
    private var shownChild: HarnessSessionID? {
        didSet { if shownChild != oldValue { sourceAdmission.contextChanged() } }
    }

    private var selectionGeneration: UInt64 = 1
    private var subscriptionGeneration: UInt64 = 0
    private var hydrationGeneration: UInt64 = 0

    private var status: OpenCodeConversationStatus
    private var familySessions: [OpenCodeBridgeSnapshot.Session] = []
    private var familyIDs: Set<String> = []
    /// Roots created or forked by this client. The successful response is
    /// ownership proof even when the provider event raced ahead of it; this set
    /// keeps that proof across an in-flight family snapshot's commit.
    private var ownedRoots: Set<String> = []
    private var activeSessions: Set<String> = []
    private var permissionsByMember: [String: [OpenCodePendingPermission]] = [:]
    private var formsByMember: [String: [OpenCodePendingForm]] = [:]
    private var statusHydrated = false
    private var statusSyncPending = false
    private var transportGap = false
    private var windowSyncPending = false

    private var projection: OpenCodeConversationProjection?
    private var projectionSession: HarnessSessionID?
    /// Identity of the current projection instance. The inbox refresh is presentation
    /// only and may complete after a detach/reattach or a selection round trip; its
    /// response may commit only while this exact projection still owns the queue.
    private var projectionIdentity: UInt64 = 0
    private var currentLocation: OpenCodeLocationContext?
    private var options = OpenCodeConversationOptions()
    private var environmentSessions: Set<HarnessSessionID> = []

    private var attachments: [UUID: AttachmentState] = [:]
    private var processedSequences: [UUID: Set<UInt64>] = [:]
    private var guiTakeoverRevision: UInt64 = 0
    private var pendingState: OpenCodeConversationState?
    private var publishSequence: UInt64 = 0
    private var backgroundHint = false
    private var backgroundHintStarted: Date?

    private var started = false
    private var stopped = false
    private var stopTask: Task<Void, Never>?
    private var positiveStopIdentity: HostConversationStopIdentity?
    private var positiveStopReceipt: HostConversationStopReceipt?
    /// Actor-owned tasks remain registered until their final actor callback,
    /// including cancelled/replaced reads whose transport ignores cancellation.
    private var ownedTasks: [UUID: Task<Void, Never>] = [:]
    private var ownedCalls: Set<UUID> = []
    private var callDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var lost = false
    private var lostReported = false
    private var reconnectAttempt = 0
    /// Monotonic receipt of the last authenticated upstream bytes on the current
    /// subscription. Timers never advance it; hydration reads do not extend it.
    private var lastUpstreamActivity: ContinuousClock.Instant?
    private var heartbeatTask: Task<Void, Never>?
    private var publishPending = false

    private var eventTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var hydrationTasks: [Task<Void, Never>] = []
    private var readTask: Task<Void, Never>?
    private var readEpoch: UInt64 = 0
    private var flushTask: Task<Void, Never>?
    private var displayTask: Task<Void, Never>?
    /// Switch-readiness waiters are one-shot; a state change releases all of them to
    /// re-evaluate the same predicate.
    private var readinessWaiters: [UUID: ReadinessWaiter] = [:]

    private var hydrating = 0
    /// A read in the current hydration generation failed. A concurrent family
    /// commit must not declare monitoring healthy after that failure.
    private var hydrationFailed = false
    private var hydrationBuffer: [OpenCodeV2Event] = []
    /// Deletions observed while member reads are in flight. Those events are
    /// buffered for ordered replay, so membership commits check this small
    /// structural set before admitting a late response.
    private var deletedDuringHydration: Set<String> = []

    private var refreshPending = false
    private var contextReadPending = false
    private var inboxRefreshTask: Task<Void, Never>?
    private var inboxRefreshPending: HarnessSessionID?
    private var inboxRefreshToken: UUID?
    /// Incremented for every observed revert event. A context response captured
    /// against an older revision cannot clear a newer fence.
    private var contextRevision: UInt64 = 0

    private struct AttachmentState {
        let controlling: Bool
        let continuation: AsyncStream<OpenCodeConversationUpdate>.Continuation
    }

    private enum ReadMode {
        case provider
        case refresh
    }

    init(
        terminalID: TerminalSessionID,
        surfaceID: UUID,
        version: String,
        directory: String,
        variables: [String: String]?,
        transport: any OpenCodeV2Transport,
        serviceTicket: OpenCodeServiceTicket? = nil,
        generationEvents: OpenCodeGenerationEvents? = nil,
        initialPresentation: AsyncThrowingStream<OpenCodeV2Inbound, any Error>? = nil,
        messagingGate: AgentMessagingDeliveryGate? = nil,
        bindExecutionRoot: (@Sendable (HarnessSessionID, Bool) async throws -> Void)? = nil,
        onReport: @escaping @Sendable (OpenCodeBridgeSnapshot) -> Void,
        onLost: @escaping @Sendable () -> Void,
        onTabs: @escaping @Sendable ([HarnessSessionID], HarnessSessionID?, UInt64) -> Void,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() },
        heartbeatSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.terminalID = terminalID
        self.surfaceID = surfaceID
        self.version = version
        self.directory = directory
        self.variables = variables
        self.transport = transport
        self.serviceTicket = serviceTicket
        self.messagingGate = messagingGate
        self.generationEvents = generationEvents
        self.initialPresentation = initialPresentation
        self.bindExecutionRoot = bindExecutionRoot
        self.onReport = onReport
        self.onLost = onLost
        self.onTabs = onTabs
        self.sleep = sleep
        self.now = now
        self.heartbeatSleep = heartbeatSleep
        self.monotonicNow = monotonicNow
        self.homeLocation = OpenCodeLocationContext(owner: .home, directory: directory)
        self.status = OpenCodeConversationStatus(surfaceID: surfaceID, version: version)
    }

    // MARK: - Lifecycle

    func start(tabs: [HarnessSessionID], selected: HarnessSessionID?) async throws {
        let call = try beginOwnedCall()
        defer { finishOwnedCall(call) }
        let mutation = try sourceAdmission.beginContextMutation()
        defer { sourceAdmission.finishContextMutation(mutation) }
        guard !started, !stopped else { throw stopped ? OpenCodeConversationClientError.stopped : OpenCodeConversationClientError.notStarted }
        started = true
        startHeartbeat()
        self.tabList = Self.unique(tabs)
        selectedTab = selected.flatMap { self.tabList.contains($0) ? $0 : nil }
        shownChild = nil
        publishTabs()

        let hydration = beginHydration()
        await beginSubscription()
        do {
            let reported = try await transport.info()
            guard reported == version else {
                await reportLost()
                throw OpenCodeConversationClientError.unsupportedVersion(reported)
            }
        } catch let error as OpenCodeConversationClientError {
            await reportLost()
            throw error
        } catch {
            await reportLost()
            throw error
        }

        guard !stopped else { throw OpenCodeConversationClientError.stopped }
        updateStatusTabs(report: false)
        let task = makeOwnedTask { [weak self] in
            guard let self else { return }
            await self.hydrateStatus(generation: hydration)
        }
        hydrationTasks.append(task)
        await task.value
        hydrationTasks.removeAll { $0 == task }

        guard !lost else { throw OpenCodeConversationClientError.lost }
        guard !stopped else { throw OpenCodeConversationClientError.stopped }

        if let selectedTab {
            await prepareContextAndOptions(for: selectedTab, resetOnFailure: true)
        } else {
            currentLocation = homeLocation
            await loadHomeOptions()
        }

        if !attachments.isEmpty {
            await prepareProjection(readInitialWindow: true)
        } else {
            queuePresentation()
        }
        // Option loading is presentation-only and absorbs cancellation; the surface
        // start must still reject a cancelled caller, and a client permanently lost or
        // stopped during a suspension, before publishing anything.
        if Task.isCancelled { throw CancellationError() }
        guard !lost else { throw OpenCodeConversationClientError.lost }
        guard !stopped else { throw OpenCodeConversationClientError.stopped }
    }

    var actionAdmissionClosed: Bool { stopped }

    private func beginOwnedCall() throws -> UUID {
        guard !stopped else { throw OpenCodeConversationClientError.stopped }
        let id = UUID()
        ownedCalls.insert(id)
        return id
    }

    private func finishOwnedCall(_ id: UUID) {
        ownedCalls.remove(id)
        guard ownedCalls.isEmpty else { return }
        let waiters = callDrainWaiters
        callDrainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func joinOwnedCalls() async {
        guard !ownedCalls.isEmpty else { return }
        await withCheckedContinuation { callDrainWaiters.append($0) }
    }

    private func makeOwnedTask(
        _ operation: @escaping @isolated(any) @Sendable () async -> Void
    ) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [weak self] in
            if !Task.isCancelled { await operation() }
            await self?.ownedTaskFinished(id)
        }
        ownedTasks[id] = task
        if stopped { task.cancel() }
        return task
    }

    private func ownedTaskFinished(_ id: UUID) { ownedTasks.removeValue(forKey: id) }

    /// Cancellation closes admission immediately, but is not quiescence. Every
    /// caller joins the same drain, even when its own task has been cancelled.
    func stop() async {
        if let stopTask { await stopTask.value; return }
        stopped = true
        if positiveStopIdentity == nil { sourceAdmission.contextChanged() }
        let tasks = Array(ownedTasks.values)
        for task in tasks { task.cancel() }
        signalReadiness()
        heartbeatTask?.cancel()
        heartbeatTask = nil
        eventTask?.cancel()
        eventTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        hydrationTasks.forEach { $0.cancel() }
        hydrationTasks.removeAll()
        readEpoch &+= 1
        readTask?.cancel()
        readTask = nil
        flushTask?.cancel()
        flushTask = nil
        displayTask?.cancel()
        displayTask = nil
        invalidateInboxRefresh()
        for attachment in attachments.values {
            attachment.continuation.finish()
        }
        attachments.removeAll()
        processedSequences.removeAll()
        hydrationBuffer.removeAll()
        hydrating = 0
        projection = nil
        projectionSession = nil
        projectionIdentity &+= 1
        pendingState = nil
        let drain = Task {
            for task in tasks { await task.value }
            await self.joinOwnedCalls()
            // A caller already suspended at closure can finish scheduling a
            // cancelled child. Join it too, rather than treating cancellation
            // or the first task snapshot as completion.
            while !self.ownedTasks.isEmpty {
                let remaining = Array(self.ownedTasks.values)
                for task in remaining { task.cancel() }
                for task in remaining { await task.value }
            }
            self.messagingGate?.endOwnership(self.surfaceID)
        }
        stopTask = drain
        await drain.value
    }

    /// This receipt acknowledges only the exact client lifetime, not canonical
    /// execution cleanup. Local must validate and release the bound service
    /// commitment separately; durable intent belongs to the Persistent caller.
    func stop(acknowledging identity: HostConversationStopIdentity,
              commitment: HostSourceEndCommitment? = nil) async throws -> HostConversationStopReceipt {
        guard identity.terminal.terminalID == terminalID, identity.ticket == serviceTicket,
              identity.ticket.launch.bridgeID == surfaceID,
              identity.ticket.hostGeneration == identity.terminal.host.generation else {
            throw HostLifecycleIssue.wrongOwner
        }
        try commitment?.assertMatches(identity)
        if let positiveStopIdentity {
            guard positiveStopIdentity == identity else { throw HostLifecycleIssue.wrongOwner }
        } else {
            guard started, !stopped, !lost else { throw HostLifecycleIssue.sourceEndUnconfirmed }
            guard !sourceAdmission.hasContextPublication || commitment != nil else {
                throw SourceEndAdmissionFailure(issue: .staleReview)
            }
            try commitment?.assertAdmitted()
            positiveStopIdentity = identity
        }
        await stop()
        if let positiveStopReceipt { return positiveStopReceipt }
        let receipt = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: stopped,
            ownedWorkQuiesced: ownedCalls.isEmpty && ownedTasks.isEmpty, callbacksFenced: stopped)
        positiveStopReceipt = receipt
        return receipt
    }

    // MARK: - Attachments

    func attach(resolving acquisition: UUID) throws -> OpenCodeConversationAttachment {
        guard started, !stopped else { throw TerminalHostError.notRunning }
        if let messagingGate, let serviceTicket {
            guard messagingGate.resolve(surfaceID, generation: serviceTicket.serviceGeneration,
                                        sessions: Set(tabList), replacing: acquisition) else {
                throw TerminalHostError.stillRunning
            }
        }
        return attach()
    }

    /// Hidden tabs still own views. Update the shared gate on this actor before
    /// changing membership so an async Host publication cannot miss a new tab.
    private func updateMessagingRoots(_ tabs: [HarnessSessionID]) throws {
        guard !attachments.isEmpty, let messagingGate, let serviceTicket else { return }
        guard messagingGate.resolve(surfaceID, generation: serviceTicket.serviceGeneration,
                                    sessions: Set(tabs)) else { throw OpenCodeTabError.unavailable }
    }

    func attach() -> OpenCodeConversationAttachment {
        let id = UUID()
        let (stream, continuation) = AsyncStream<OpenCodeConversationUpdate>.makeStream()
        guard !stopped else {
            continuation.finish()
            return OpenCodeConversationAttachment(id: id, terminalID: terminalID, controlling: false, updates: stream)
        }
        attachments[id] = AttachmentState(controlling: true, continuation: continuation)
        // A private baseline must not consume a sequence unseen by existing viewers.
        continuation.yield(.snapshot(sequence: publishSequence, currentState()))
        startFlushLoop()
        if started, !stopped, projection == nil {
            displayTask?.cancel()
            displayTask = makeOwnedTask { [weak self] in
                guard let self else { return }
                if let session = await self.displayedSession {
                    await self.prepareContextAndOptions(
                        for: session, resetOnFailure: self.currentLocation == nil
                    )
                } else {
                    await self.setHomeLocationAndOptions()
                }
                await self.prepareProjection(readInitialWindow: true)
            }
        }
        return OpenCodeConversationAttachment(
            id: id,
            terminalID: terminalID,
            controlling: true,
            updates: stream
        )
    }

    /// Whether this exact attachment still belongs to the surface. Tab and presentation
    /// dispatch uses it in addition to the RPC controller check.
    func ownsAttachment(_ id: UUID) -> Bool { attachments[id] != nil }

    func detach(_ id: UUID) {
        guard let attachment = attachments.removeValue(forKey: id) else { return }
        attachment.continuation.finish()
        processedSequences[id] = nil
        if attachments.isEmpty {
            messagingGate?.endOwnership(surfaceID)
            pendingState = nil
            flushTask?.cancel()
            flushTask = nil
            readEpoch &+= 1
            readTask?.cancel()
            readTask = nil
            displayTask?.cancel()
            displayTask = nil
            invalidateInboxRefresh()
            projection = nil
            projectionSession = nil
            projectionIdentity &+= 1
            options = OpenCodeConversationOptions()
            currentLocation = selectedTab == nil ? homeLocation : nil
            backgroundHint = false
            backgroundHintStarted = nil
        }
    }

    // MARK: - Tabs

    func tabs() -> (list: [HarnessSessionID], selected: HarnessSessionID?) {
        (tabList, selectedTab)
    }

    /// Captured in one actor turn; queued Local tab callbacks are not review proof.
    func sourceContext() -> (tabs: [HarnessSessionID], selected: HarnessSessionID?, stamp: UInt64) {
        (tabList, selectedTab, sourceAdmission.currentStamp)
    }

    func beginContextPublication(_ identity: HostSourceEndAdmission.Identity,
                                 expectedStamp: UInt64) throws -> HostSourceEndCommitment {
        guard !stopped, !lost, identity.terminalID == terminalID,
              serviceTicket?.hostGeneration == identity.generation,
              !(contextReadPending && selectedTab != nil) else { throw SourceEndAdmissionFailure(issue: .staleReview) }
        try sourceAdmission.beginContextPublication(identity, expectedStamp: expectedStamp)
        return HostSourceEndCommitment(identity: identity, admission: sourceAdmission)
    }

    func finishContextPublication(_ identity: HostSourceEndAdmission.Identity) {
        // A stale finisher must not unfreeze another operation's owner state.
        guard sourceAdmission.finishContextPublication(identity) else { return }
        let events = deferredContextEvents
        deferredContextEvents.removeAll()
        for event in events { process(event) }
        if deferredContextOverflow {
            deferredContextOverflow = false
            sourceAdmission.contextChanged()
            contextReadPending = selectedTab != nil
            contextRefreshDeferred = true
            transportGap = true
            statusSyncPending = true
            status.gap()
            scheduleReconnect()
        }
        if contextRefreshDeferred, let session = displayedSession {
            contextRefreshDeferred = false
            refreshContextAfterEvent(for: session)
        }
    }

    /// Proof that the current subscription is established and the selected context was
    /// read before the Host replaces a TUI with this conversation surface. A task handle
    /// alone is not proof: the current generation must have an authenticated upstream
    /// receipt and a complete hydration/replay/status barrier.
    func isReadyForSwitch(selected: HarnessSessionID?) -> Bool {
        guard authorityComplete else { return false }
        guard selectedTab == selected, tabList == Self.unique(tabList) else { return false }
        if let selected {
            return !contextReadPending && currentLocation?.owner == .session(selected)
        }
        return currentLocation == homeLocation
    }

    /// Waits for the same proof on the current generation, bounded by the caller's
    /// deadline and cancellation. No timer or start return advances the authority.
    func waitUntilReadyForSwitch(selected: HarnessSessionID?, timeout: Duration) async -> Bool {
        guard !stopped else { return false }
        let call = UUID()
        ownedCalls.insert(call)
        defer { finishOwnedCall(call) }
        let deadline = ContinuousClock.now + timeout
        while true {
            if isReadyForSwitch(selected: selected) { return true }
            guard started, !stopped, !lost, !Task.isCancelled else { return false }
            // A completed selected-context read that failed is a definitive refusal, not
            // a reason to wait for an unrelated event.
            if !contextReadPending, let selected,
               currentLocation?.owner != .session(selected) {
                return false
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let id = UUID(), waiter = ReadinessWaiter()
            readinessWaiters[id] = waiter
            let changed = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { continuation in
                            waiter.install(continuation)
                        }
                    } onCancel: {
                        waiter.finish()
                    }
                    return true
                }
                group.addTask {
                    do { try await Task.sleep(for: remaining) } catch { return false }
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                waiter.finish()
                return first
            }
            readinessWaiters.removeValue(forKey: id)
            if changed, isReadyForSwitch(selected: selected) { return true }
        }
    }

    private func signalReadiness() {
        guard !readinessWaiters.isEmpty else { return }
        let waiters = readinessWaiters.values
        readinessWaiters.removeAll()
        for waiter in waiters { waiter.finish() }
    }

    func perform(_ operation: OpenCodeTabOperation) async throws {
        try Task.checkCancellation()
        try await performMutation(operation)
    }

    /// Revalidates at the actor mutation boundary, after the RPC cancellation/control
    /// checks may have raced with attachment, control or layout changes.
    func perform(
        _ operation: OpenCodeTabOperation,
        authorization: OpenCodeTabMutationAuthorization
    ) async throws {
        try Task.checkCancellation()
        guard attachments[authorization.attachmentID] != nil else {
            throw OpenCodeTabError.cancelled
        }
        guard let report = lastAttentionReport,
              report.bridgeID == authorization.bridgeID,
              let tabs = report.nativeTabs,
              tabs.layoutGeneration == authorization.layoutGeneration,
              report.complete, tabs.complete else {
            throw OpenCodeTabError.staleTarget
        }
        try await performMutation(operation)
    }

    private func performMutation(_ operation: OpenCodeTabOperation) async throws {
        let call = try beginOwnedCall()
        defer { finishOwnedCall(call) }
        let mutation = try sourceAdmission.beginContextMutation()
        defer { sourceAdmission.finishContextMutation(mutation) }
        switch operation {
        case .new:
            selectedTab = nil
            shownChild = nil
            invalidateSelection(clearProjection: true)
            publishTabs()
            currentLocation = homeLocation
            await loadHomeOptions()
            updateStatusTabs()
            queuePresentation()
        case .select(let id):
            guard tabList.contains(id) else { throw OpenCodeTabError.staleTarget }
            if selectedTab == id, shownChild == nil { return }
            selectedTab = id
            shownChild = nil
            invalidateSelection(clearProjection: true)
            publishTabs()
            updateStatusTabs()
            await prepareContextAndOptions(for: id, resetOnFailure: true)
            await prepareProjection(readInitialWindow: true)
        case .close(let id):
            guard let index = tabList.firstIndex(of: id) else { throw OpenCodeTabError.staleTarget }
            try updateMessagingRoots(tabList.filter { $0 != id })
            tabList.remove(at: index)
            closedTabs.append(id)
            if selectedTab == id {
                selectedTab = tabList.isEmpty ? nil : tabList[min(index, tabList.count - 1)]
                shownChild = nil
                invalidateSelection(clearProjection: true)
                if let selectedTab {
                    await prepareContextAndOptions(for: selectedTab, resetOnFailure: true)
                    await prepareProjection(readInitialWindow: true)
                } else {
                    currentLocation = homeLocation
                    await loadHomeOptions()
                }
            }
            publishTabs()
            updateStatusTabs()
            queuePresentation()
        case .move(let sessionID, let before):
            guard let index = tabList.firstIndex(of: sessionID) else { throw OpenCodeTabError.staleTarget }
            tabList.remove(at: index)
            let destination = before.flatMap { tabList.firstIndex(of: $0) } ?? tabList.count
            tabList.insert(sessionID, at: destination)
            publishTabs()
            updateStatusTabs()
        case .reopen:
            guard let reopened = closedTabs.last else { throw OpenCodeTabError.unavailable }
            if !tabList.contains(reopened) {
                try updateMessagingRoots(tabList + [reopened])
                tabList.append(reopened)
            }
            closedTabs.removeLast()
            selectedTab = reopened
            shownChild = nil
            invalidateSelection(clearProjection: true)
            publishTabs()
            updateStatusTabs()
            await prepareContextAndOptions(for: reopened, resetOnFailure: true)
            await prepareProjection(readInitialWindow: true)
        case .open(let id):
            // A TUI switch opens roots this GUI already knows. It is the only membership
            // addition here that never creates a provider conversation.
            guard !tabList.contains(id) else { throw OpenCodeTabError.unavailable }
            try updateMessagingRoots(tabList + [id])
            tabList.append(id)
            publishTabs()
            updateStatusTabs()
            scheduleMemberHydration(id: id.rawValue, parentID: nil)
        case .focusAttention(let navigation):
            try await focusAttention(navigation)
        }
    }

    // MARK: - Actions

    func perform(_ action: OpenCodeConversationAction, requestSequence: UInt64) async throws {
        guard let attachmentID = attachments.count == 1 ? attachments.keys.first : nil else {
            throw attachments.isEmpty
                ? OpenCodeConversationClientError.noAttachment
                : OpenCodeConversationClientError.ambiguousAttachment
        }
        try await perform(action, requestSequence: requestSequence, attachmentID: attachmentID)
    }

    /// The attachment-aware entry point Task 10 uses after authorization. The sequence
    /// ledger is scoped to this attachment, never to the whole surface.
    func perform(
        _ action: OpenCodeConversationAction,
        requestSequence: UInt64,
        attachmentID: UUID,
        admitSend: (@Sendable () throws -> Void)? = nil
    ) async throws {
        try await performAction(action, attachment: (attachmentID, requestSequence), admitSend: admitSend)
    }

    /// A credential-scoped agent caller has no UI attachment. It still passes the same
    /// surface selection/root checks and the shipped permission hard gate, but never
    /// enters an attachment's sequence ledger. Sends reauthorize at each prepared
    /// POST. Permission/form replies authorize after the live request read and
    /// recheck the exact request when the authorizer returns.
    func performAgentAction(
        _ action: OpenCodeConversationAction,
        requiredRoot: HarnessSessionID? = nil,
        requiredPermission: OpenCodeAttentionKey? = nil,
        authorize: @escaping @Sendable () async throws -> Void
    ) async throws -> OpenCodeAgentActionResult {
        let call = try beginOwnedCall()
        defer { finishOwnedCall(call) }
        guard started, !stopped else { throw OpenCodeAgentActionError.notRunning }
        guard let session = displayedSession else { throw OpenCodeAgentActionError.noSelectedSession }
        if let requiredRoot, selectedTab != requiredRoot || (requiredPermission == nil && session != requiredRoot) {
            throw OpenCodeAgentActionError.foreignSession
        }
        if let requiredPermission {
            guard case .replyPermission(let id, _, _) = action,
                  requiredPermission == .init(bridgeID: surfaceID, kind: .permission, requestID: id, sessionID: session) else {
                throw OpenCodeAgentActionError.foreignSession
            }
        }
        guard ownsAgentActionSession(session) else { throw OpenCodeAgentActionError.foreignSession }
        let selection = selectionGeneration
        let subscription = subscriptionGeneration

        switch action {
        case .send:
            let revision = guiTakeoverRevision
            // Keep preflight authority before environment/root preparation, which
            // can itself call the provider. The POST still needs final admission.
            try await authorize()
            try Task.checkCancellation()
            guard started, !stopped, !lost, selection == selectionGeneration,
                  subscription == subscriptionGeneration, displayedSession == session,
                  ownsAgentActionSession(session) else { throw OpenCodeAgentActionError.foreignSession }
            guard revision == guiTakeoverRevision else { throw AgentOrchestrationError.userInControl }
            let mutation = try sourceAdmission.beginContextMutation()
            defer { sourceAdmission.finishContextMutation(mutation) }
            try Task.checkCancellation()
            try await prepareSend(session, createdNow: false)
            _ = try await transport.perform(action, session: session, submitSend: { submit in
                try await self.submitAgentSend(session: session, selection: selection, subscription: subscription,
                                               takeoverRevision: revision, authorize: authorize, submit: submit)
            })
            return .applied
        case .replyPermission(let id, let decision, let message):
            return try await performAgentPermissionAction(
                id: id, decision: decision, message: message, session: session,
                selection: selection, subscription: subscription, authorize: authorize
            )
        case .replyForm(let id, let values):
            return try await performAgentFormAction(
                id: id, values: values, cancel: false, session: session,
                selection: selection, subscription: subscription, authorize: authorize
            )
        case .cancelForm(let id):
            return try await performAgentFormAction(
                id: id, values: [:], cancel: true, session: session,
                selection: selection, subscription: subscription, authorize: authorize
            )
        default:
            try await authorize()
            try Task.checkCancellation()
            guard started, !stopped, !lost,
                  selection == selectionGeneration,
                  subscription == subscriptionGeneration,
                  displayedSession == session,
                  ownsAgentActionSession(session) else {
                throw OpenCodeAgentActionError.foreignSession
            }
            try await performAction(action)
            return .applied
        }
    }

    private func submitAgentSend(session: HarnessSessionID, selection: UInt64, subscription: UInt64,
                                 takeoverRevision: UInt64, authorize: @Sendable () async throws -> Void,
                                 submit: @Sendable () -> Void) async throws {
        try Task.checkCancellation()
        try await authorize()
        try Task.checkCancellation()
        guard started, !stopped, !lost, selection == selectionGeneration,
              subscription == subscriptionGeneration, displayedSession == session,
              ownsAgentActionSession(session) else { throw OpenCodeAgentActionError.foreignSession }
        // The durable authorizer can suspend. A GUI takeover during that gap
        // still wins; this recheck and starting the prepared POST share one actor turn.
        guard takeoverRevision == guiTakeoverRevision else { throw AgentOrchestrationError.userInControl }
        submit()
    }

    /// The exact live pending request, not the presentation projection, is the policy
    /// input. The provider read is the only suspension before the final authorizer; when
    /// it returns, the actor rechecks selection/root authority, the exact request and the
    /// request cache without yielding again before dispatch. A concurrent answer can
    /// still race the provider itself; in that case the typed 404 becomes
    /// `stalePermission` rather than a fabricated success.
    private func performAgentPermissionAction(
        id: String,
        decision: OpenCodePermissionDecision,
        message: String?,
        session: HarnessSessionID,
        selection: UInt64,
        subscription: UInt64,
        authorize: @Sendable () async throws -> Void
    ) async throws -> OpenCodeAgentActionResult {
        let wasCached = permissionsByMember[session.rawValue]?.contains { $0.id == id } ?? false
        let permissions = try await transport.permissions(session: session)
        try Task.checkCancellation()
        guard started, !stopped, !lost,
              selection == selectionGeneration,
              subscription == subscriptionGeneration,
              displayedSession == session,
              ownsAgentActionSession(session) else {
            throw OpenCodeAgentActionError.foreignSession
        }
        // The transport read is a suspension. An authenticated `permission.replied`
        // event can be applied while its response is in flight, so a request that was
        // cached before the read and is gone afterwards is stale even if the delayed
        // response still contains it.
        if wasCached, !(permissionsByMember[session.rawValue]?.contains { $0.id == id } ?? false) {
            throw OpenCodeAgentActionError.stalePermission(requestID: id)
        }
        guard let permission = permissions.first(where: { $0.id == id }) else {
            throw OpenCodeAgentActionError.stalePermission(requestID: id)
        }
        guard permission.sessionID == session else {
            throw OpenCodeAgentActionError.requestSessionMismatch(permission.sessionID.rawValue)
        }
        let permitted: OpenCodePermissionDecision
        switch OpenCodeAgentActionGate.evaluate(.replyPermission(id: id, decision: decision, message: message),
                                                 permission: permission) {
        case .allow(let decision): permitted = decision
        case .gate(let reason): throw OpenCodeAgentActionError.gated(permission: permission, reason: reason)
        }
        // Final user-control/takeover admission, after the authoritative live read and
        // immediately before dispatch. It may suspend; the state/cache recheck below is
        // the last gate before the provider request leaves.
        try await authorize()
        try Task.checkCancellation()
        guard started, !stopped, !lost,
              selection == selectionGeneration,
              subscription == subscriptionGeneration,
              displayedSession == session,
              ownsAgentActionSession(session) else {
            throw OpenCodeAgentActionError.foreignSession
        }
        if wasCached, !(permissionsByMember[session.rawValue]?.contains { $0.id == id } ?? false) {
            throw OpenCodeAgentActionError.stalePermission(requestID: id)
        }
        do {
            _ = try await transport.perform(
                .replyPermission(id: id, decision: permitted, message: message),
                session: session
            )
        } catch OpenCodeV2TransportError.httpStatus(404) {
            if subscription == subscriptionGeneration { clearPermission(id: id, session: session) }
            throw OpenCodeAgentActionError.stalePermission(requestID: id)
        }
        // The authenticated `permission.replied` event owns the clear. This path does
        // not optimistically remove the request or its attention.
        return .permissionApplied(permission)
    }

    /// Agent form replies use the same authoritative live-request and final-admission
    /// rules as permissions. A provider 404 is a stale request, never a successful local
    /// action; the GUI form path retains its existing behavior.
    private func performAgentFormAction(
        id: String,
        values: [String: OpenCodeFormValue],
        cancel: Bool,
        session: HarnessSessionID,
        selection: UInt64,
        subscription: UInt64,
        authorize: @Sendable () async throws -> Void
    ) async throws -> OpenCodeAgentActionResult {
        let wasCached = formsByMember[session.rawValue]?.contains { $0.id == id } ?? false
        let forms = try await transport.forms(session: session)
        try Task.checkCancellation()
        guard started, !stopped, !lost,
              selection == selectionGeneration,
              subscription == subscriptionGeneration,
              displayedSession == session,
              ownsAgentActionSession(session) else {
            throw OpenCodeAgentActionError.foreignSession
        }
        if wasCached, !(formsByMember[session.rawValue]?.contains { $0.id == id } ?? false) {
            throw OpenCodeAgentActionError.staleForm(requestID: id)
        }
        guard let form = forms.first(where: { $0.id == id }), form.owner == .session(session) else {
            throw OpenCodeAgentActionError.staleForm(requestID: id)
        }
        guard case .supported(let fields) = form.presentation else {
            throw OpenCodeAgentActionError.unsupportedForm
        }
        if !cancel { try Self.validateFormValues(values, fields: fields) }

        try await authorize()
        try Task.checkCancellation()
        guard started, !stopped, !lost,
              selection == selectionGeneration,
              subscription == subscriptionGeneration,
              displayedSession == session,
              ownsAgentActionSession(session) else {
            throw OpenCodeAgentActionError.foreignSession
        }
        if wasCached, !(formsByMember[session.rawValue]?.contains { $0.id == id } ?? false) {
            throw OpenCodeAgentActionError.staleForm(requestID: id)
        }
        do {
            if cancel {
                _ = try await transport.perform(.cancelForm(id: id), session: session)
            } else {
                _ = try await transport.perform(.replyForm(id: id, values: values), session: session)
            }
        } catch OpenCodeV2TransportError.httpStatus(404) {
            clearForm(id: id, owner: .session(session))
            throw OpenCodeAgentActionError.staleForm(requestID: id)
        }
        return .applied
    }

    private func ownsAgentActionSession(_ session: HarnessSessionID) -> Bool {
        guard let selectedTab else { return false }
        return session == selectedTab || isAuthorizedFamilyMember(session.rawValue)
    }

    private func performAction(_ action: OpenCodeConversationAction,
                               attachment: (id: UUID, sequence: UInt64)? = nil,
                               admitSend: (@Sendable () throws -> Void)? = nil) async throws {
        guard !stopped else { throw OpenCodeConversationClientError.stopped }
        if let attachment {
            guard attachments[attachment.id] != nil else { throw OpenCodeConversationClientError.unknownAttachment }
            // The provider uses structured mentions. Reject legacy string mentions before
            // the sequence ledger or any mutation.
            if case .send(_, let files, _) = action, files.contains(where: { $0.mention != nil }) {
                throw OpenCodeConversationClientError.unsupportedLegacyMention
            }
            guard !processedSequences[attachment.id, default: []].contains(attachment.sequence) else { return }
            if case .send = action, admitSend != nil { try Task.checkCancellation() }
            processedSequences[attachment.id, default: []].insert(attachment.sequence)
        }
        let call = try beginOwnedCall()
        defer { finishOwnedCall(call) }
        let mutation = try sourceAdmission.beginContextMutation()
        defer { sourceAdmission.finishContextMutation(mutation) }
        switch action {
        case .refresh(let sessionID, let generation):
            try await requestRefresh(sessionID: sessionID, generation: generation)
        case .showSession(let child):
            try await showSession(child)
        case .send:
            if let admitSend {
                try admitSend()
                guiTakeoverRevision &+= 1
            }
            try await send(action)
        case .fork:
            guard let session = displayedSession else {
                throw OpenCodeConversationClientError.noSelectedSession
            }
            guard let created = try await transport.perform(action, session: session) else {
                throw OpenCodeConversationClientError.staleSelection
            }
            try await openForkedTab(created)
        case .replyPermission(let id, let decision, let message):
            try await replyPermission(id: id, decision: decision, message: message)
        case .replyForm(let id, let values):
            try await replyForm(id: id, values: values)
        case .cancelForm(let id):
            try await cancelForm(id: id)
        default:
            guard let session = displayedSession else {
                throw OpenCodeConversationClientError.noSelectedSession
            }
            if case .revert = action {
                contextRevision &+= 1
                sourceAdmission.contextChanged()
            }
            _ = try await transport.perform(action, session: session)
            if case .revert = action {
                contextReadPending = true
            }
        }
    }

    // MARK: - Sending and environment

    /// Called only while the new surface is still private. Register a fresh,
    /// verified execution root before the Host can dispatch its first task.
    func initializeAgentRoot() async throws -> (HarnessSessionID, UInt64) {
        guard started, !stopped, !lost, tabList.isEmpty, selectedTab == nil,
              generationEvents != nil, let bindExecutionRoot else {
            throw OpenCodeAgentActionError.foreignSession
        }
        guard try await createHomeSession(), let root = selectedTab else {
            throw OpenCodeAgentActionError.noSelectedSession
        }
        try await bindExecutionRoot(root, true)
        guard !stopped, !lost, displayedSession == root, tabList == [root] else {
            throw OpenCodeAgentActionError.foreignSession
        }
        return (root, sourceAdmission.currentStamp)
    }

    private func send(_ action: OpenCodeConversationAction) async throws {
        guard case .send = action else { return }
        let home = displayedSession == nil
        let session: HarnessSessionID
        let createdNow: Bool
        if home {
            createdNow = try await createHomeSession()
            guard let created = selectedTab else {
                throw OpenCodeConversationClientError.staleSelection
            }
            session = created
        } else {
            createdNow = false
            guard let displayedSession else {
                throw OpenCodeConversationClientError.noSelectedSession
            }
            session = displayedSession
        }

        try await prepareSend(session, createdNow: createdNow)
        _ = try await transport.perform(action, session: session)

        if home {
            await prepareContextAndOptions(for: session, resetOnFailure: false)
            await prepareProjection(readInitialWindow: true)
        }
    }

    private func prepareSend(_ session: HarnessSessionID, createdNow: Bool) async throws {
        try await ensureEnvironment(session)
        if generationEvents != nil, session == selectedTab {
            // Only a newly created root can bind before its first prompt without a durable watermark.
            try await bindExecutionRoot?(session, createdNow)
            try Task.checkCancellation()
            guard !stopped, session == displayedSession, session == selectedTab else {
                throw OpenCodeConversationClientError.staleSelection
            }
        }
    }

    @discardableResult
    private func createHomeSession() async throws -> Bool {
        guard selectedTab == nil else { return false }
        let created = try await transport.create(location: homeLocation)
        guard !stopped else { throw OpenCodeConversationClientError.stopped }
        let appended = !tabList.contains(created)
        if appended {
            try updateMessagingRoots(tabList + [created])
            tabList.append(created)
        }
        selectedTab = created
        shownChild = nil
        invalidateSelection(clearProjection: true)
        // The create response itself proves ownership. Register before any
        // provider event can be judged against an incomplete tab/family set.
        registerOwnedRoot(created)
        if appended {
            publishTabs()
            updateStatusTabs()
            currentLocation = nil
            await ensureProjectionExists(for: created)
        } else {
            updateStatusTabs()
        }
        scheduleMemberHydration(id: created.rawValue, parentID: nil)
        return true
    }

    private func ensureEnvironment(_ session: HarnessSessionID) async throws {
        guard !stopped else { throw OpenCodeConversationClientError.stopped }
        guard let variables, !variables.isEmpty,
              !environmentSessions.contains(session) else { return }
        try await transport.setEnvironment(session, variables)
        guard !stopped else { throw OpenCodeConversationClientError.stopped }
        environmentSessions.insert(session)
    }

    private func openForkedTab(_ created: HarnessSessionID) async throws {
        guard !stopped else { throw OpenCodeConversationClientError.stopped }
        if !tabList.contains(created) {
            try updateMessagingRoots(tabList + [created])
            tabList.append(created)
        }
        selectedTab = created
        shownChild = nil
        invalidateSelection(clearProjection: true)
        registerOwnedRoot(created)
        publishTabs()
        updateStatusTabs()
        scheduleMemberHydration(id: created.rawValue, parentID: nil)
        await prepareContextAndOptions(for: created, resetOnFailure: true)
        await prepareProjection(readInitialWindow: true)
    }

    /// A successful create/fork response owns its root without waiting for the
    /// provider's `session.created` event, which can arrive before the response.
    /// Ancestry and request caches are filled by the same member hydration path
    /// used for event-discovered children.
    private func registerOwnedRoot(_ id: HarnessSessionID) {
        let raw = id.rawValue
        ownedRoots.insert(raw)
        if !familyIDs.contains(raw) {
            familyIDs.insert(raw)
            familySessions.append(.init(id: raw, parentID: nil))
        }
        status.registerOwnedRoot(.init(id: raw, parentID: nil))
    }

    // MARK: - Requests

    private func replyPermission(
        id: String,
        decision: OpenCodePermissionDecision,
        message: String?
    ) async throws {
        guard let session = displayedSession,
              let projection,
              let permission = projection.state.bottom.permission,
              permission.id == id,
              permission.sessionID == session else {
            throw OpenCodeConversationClientError.requestNotFound
        }
        if decision == .always, !permission.allowAlways {
            throw OpenCodeConversationClientError.invalidPermissionReply
        }
        let subscription = subscriptionGeneration
        do {
            _ = try await transport.perform(
                .replyPermission(id: id, decision: decision, message: message),
                session: session
            )
        } catch OpenCodeV2TransportError.httpStatus(404) {
            if subscription == subscriptionGeneration { clearPermission(id: id, session: session) }
            return
        }
    }

    private func replyForm(id: String, values: [String: OpenCodeFormValue]) async throws {
        guard let session = displayedSession,
              let projection,
              let form = projection.state.bottom.form,
              form.id == id,
              form.owner == .session(session) else {
            throw OpenCodeConversationClientError.requestNotFound
        }
        guard case .supported(let fields) = form.presentation else {
            throw OpenCodeConversationClientError.unsupportedForm
        }
        try Self.validateFormValues(values, fields: fields)
        do {
            _ = try await transport.perform(
                .replyForm(id: id, values: values), session: session
            )
        } catch OpenCodeV2TransportError.httpStatus(404) {
            clearForm(id: id, owner: .session(session))
            return
        }
    }

    private func cancelForm(id: String) async throws {
        guard let session = displayedSession,
              let projection,
              let form = projection.state.bottom.form,
              form.id == id,
              form.owner == .session(session) else {
            throw OpenCodeConversationClientError.requestNotFound
        }
        guard case .supported = form.presentation else {
            throw OpenCodeConversationClientError.unsupportedForm
        }
        do {
            _ = try await transport.perform(.cancelForm(id: id), session: session)
        } catch OpenCodeV2TransportError.httpStatus(404) {
            clearForm(id: id, owner: .session(session))
            return
        }
    }

    private func clearPermission(id: String, session: HarnessSessionID) {
        // A 404 reply is authoritative for this request. Remove the cache entry
        // too, so dropping and re-creating the projection cannot reseed it.
        if var requests = permissionsByMember[session.rawValue] {
            requests.removeAll { $0.id == id }
            permissionsByMember[session.rawValue] = requests
        }
        if status.clearPermission(id: id, session: session) { publishReport() }
        guard projectionSession == session, var projection else { return }
        let updates = projection.clearPermission(id: id)
        self.projection = projection
        if !updates.isEmpty { queuePresentation() }
    }

    private func clearForm(id: String, owner: OpenCodeFormOwner) {
        if case .session(let session) = owner, var forms = formsByMember[session.rawValue] {
            forms.removeAll { $0.id == id }
            formsByMember[session.rawValue] = forms
        }
        guard var projection else { return }
        let updates = projection.clearFormRequest(id: id, owner: owner)
        self.projection = projection
        if !updates.isEmpty { queuePresentation() }
    }

    private static func validateFormValues(
        _ values: [String: OpenCodeFormValue],
        fields: [OpenCodeFormField]
    ) throws {
        let byKey = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0) })
        for key in values.keys where byKey[key] == nil {
            throw OpenCodeConversationClientError.invalidFormValues
        }
        for field in fields {
            guard let value = values[field.key] else {
                if field.required { throw OpenCodeConversationClientError.invalidFormValues }
                continue
            }
            switch (field.type, value) {
            case (.string, .text), (.boolean, .bool):
                break
            case (.multiselect, .choices(let chosen)):
                let allowed = Set((field.options ?? []).map(\.value))
                if chosen.contains(where: { !allowed.contains($0) }) {
                    throw OpenCodeConversationClientError.invalidFormValues
                }
            default:
                throw OpenCodeConversationClientError.invalidFormValues
            }
        }
    }

    // MARK: - Refresh and reads

    private func requestRefresh(
        sessionID: HarnessSessionID,
        generation: UInt64
    ) async throws {
        guard let session = displayedSession, session == sessionID,
              generation == selectionGeneration else {
            throw OpenCodeConversationClientError.staleSelection
        }
        if readTask != nil {
            refreshPending = true
            guard var projection else { return }
            _ = projection.requestRefresh(generation: generation)
            self.projection = projection
            return
        }
        guard var projection else { return }
        let target = projection.requestRefresh(generation: generation)
        self.projection = projection
        guard let target else { return }
        refreshPending = false
        _ = spawnRead(target, mode: .refresh)
    }

    private func showSession(_ child: HarnessSessionID?) async throws {
        guard selectedTab != nil else {
            if child == nil { return }
            throw OpenCodeConversationClientError.noSelectedSession
        }
        if shownChild == child { return }
        if let child, child != selectedTab, !isAuthorizedFamilyMember(child.rawValue) {
            throw OpenCodeConversationClientError.foreignSession
        }
        selectionGeneration &+= 1
        shownChild = child
        invalidateSelection(clearProjection: true)
        guard let session = displayedSession else { return }
        await prepareContextAndOptions(for: session, resetOnFailure: true)
        await prepareProjection(readInitialWindow: true)
    }

    func loadOlder(_ session: HarnessSessionID) async throws {
        let call = try beginOwnedCall()
        defer { finishOwnedCall(call) }
        guard let displayedSession, displayedSession == session, let projection else {
            throw OpenCodeConversationClientError.staleSelection
        }
        guard readTask == nil else {
            throw OpenCodeConversationProjectionError.readAlreadyInFlight
        }
        guard let target = projection.nextOlderReadTarget else {
            throw OpenCodeConversationClientError.noOlderHistory
        }
        guard let task = spawnRead(target, mode: .provider) else {
            throw OpenCodeConversationProjectionError.readAlreadyInFlight
        }
        await task.value
    }

    func toolDetail(
        _ session: HarnessSessionID,
        messageID: String,
        toolID: String
    ) async throws -> OpenCodeToolDetail {
        let call = try beginOwnedCall()
        defer { finishOwnedCall(call) }
        // A stale family entry survives a closed tab, so membership is checked
        // against the current tab roots rather than the raw discovered set.
        guard session == selectedTab || isAuthorizedFamilyMember(session.rawValue) else {
            throw OpenCodeConversationClientError.foreignSession
        }
        return try await transport.toolDetail(
            session, messageID: messageID, toolID: toolID
        )
    }

    func findFiles(query: String) async throws -> [String] {
        let call = try beginOwnedCall()
        defer { finishOwnedCall(call) }
        guard let currentLocation else {
            throw OpenCodeConversationClientError.staleSelection
        }
        return try await transport.findFiles(query: query, location: currentLocation)
    }

    // MARK: - Projection and location

    private var displayedSession: HarnessSessionID? {
        shownChild ?? selectedTab
    }

    private func invalidateSelection(clearProjection: Bool) {
        selectionGeneration &+= 1
        readEpoch &+= 1
        readTask?.cancel()
        readTask = nil
        invalidateInboxRefresh()
        refreshPending = false
        backgroundHint = false
        backgroundHintStarted = nil
        contextReadPending = true
        if clearProjection {
            projection = nil
            projectionSession = nil
        }
        projectionIdentity &+= 1
        options = OpenCodeConversationOptions()
    }

    private func ensureProjectionExists(for session: HarnessSessionID) async {
        guard projection == nil || projectionSession != session else { return }
        let family = familyIDs.isEmpty ? [session.rawValue] : familyIDs
        do {
            // The owning runtime release selects its observed rate contract;
            // a newer Host must not reinterpret an older session's timing.
            var created = try OpenCodeConversationProjection.create(
                session: session,
                family: family,
                selectionGeneration: selectionGeneration,
                runtimeVersion: version
            )
            _ = created.updateSubscriptionGeneration(subscriptionGeneration)
            projection = created
            projectionSession = session
            projectionIdentity &+= 1
            applyHydratedRequestsToProjection()
        } catch {
            projection = nil
            projectionSession = nil
            projectionIdentity &+= 1
        }
    }

    private func applyHydratedRequestsToProjection() {
        guard var projection, let session = displayedSession else { return }
        let permissions = (permissionsByMember[session.rawValue] ?? [])
            .filter { $0.sessionID == session }
            .sorted { $0.id < $1.id }
        let forms = (formsByMember[session.rawValue] ?? [])
            .filter { $0.owner == .session(session) }
        let updates = projection.hydrateRequests(
            permission: permissions.first,
            forms: forms
        )
        self.projection = projection
        if !updates.isEmpty { queuePresentation() }
    }

    private func prepareProjection(readInitialWindow: Bool) async {
        guard !attachments.isEmpty, !stopped, let session = displayedSession else {
            queuePresentation()
            return
        }
        await ensureProjectionExists(for: session)
        queuePresentation()
        // Preparing or replacing the projection is a selection/reattach boundary: the
        // composer queue must come from provider facts, not from a later inbox event.
        scheduleInboxRefresh(session)
        guard readInitialWindow, readTask == nil, projection != nil else { return }
        guard let task = spawnRead(.window, mode: .provider) else { return }
        await task.value
    }

    @discardableResult
    private func prepareContextAndOptions(
        for session: HarnessSessionID,
        resetOnFailure: Bool
    ) async -> Bool {
        defer { signalReadiness() }
        let selection = selectionGeneration
        let subscription = subscriptionGeneration
        let capturedContextRevision = contextRevision
        if !attachments.isEmpty, displayedSession == session {
            await ensureProjectionExists(for: session)
        }
        if resetOnFailure {
            currentLocation = nil
            options = OpenCodeConversationOptions()
        }
        do {
            let context = try await transport.sessionContext(session)
            // A revert observed during the read invalidates this round: an older
            // Session.Info response must not clear the displayed fence.
            guard selection == selectionGeneration,
                  subscription == subscriptionGeneration,
                  capturedContextRevision == self.contextRevision else {
                return false
            }
            guard accept(context: context, for: session) else { return false }
            await loadOptions(for: context.location, selection: selection, subscription: subscription)
            contextReadPending = false
            return true
        } catch {
            guard selection == selectionGeneration, subscription == subscriptionGeneration else {
                return false
            }
            if resetOnFailure { currentLocation = nil }
            contextReadPending = false
            return false
        }
    }

    @discardableResult
    private func accept(
        context: OpenCodeV2SessionContext,
        for session: HarnessSessionID
    ) -> Bool {
        // The response must belong to the displayed selection and, when a
        // projection is present, to that projection's session. A reconnect for
        // a displayed child can never apply a root context to the child.
        guard context.location.owner == .session(session),
              displayedSession == session, !stopped else { return false }
        guard !sourceAdmission.hasContextPublication else {
            contextRefreshDeferred = true
            return false
        }
        if reviewedContext != context {
            reviewedContext = context
            sourceAdmission.contextChanged()
            publishTabs()
        }
        if let projectionSession, projectionSession != session { return false }
        if currentLocation?.directory != context.location.directory {
            options = OpenCodeConversationOptions()
        }
        currentLocation = context.location
        guard var projection else { return true }
        let updates = projection.reconcileSessionContext(context)
        self.projection = projection
        if !updates.isEmpty { queuePresentation() }
        return true
    }

    private func loadHomeOptions() async {
        options = OpenCodeConversationOptions()
        await loadOptions(
            for: homeLocation,
            selection: selectionGeneration,
            subscription: subscriptionGeneration
        )
    }

    private func setHomeLocationAndOptions() async {
        currentLocation = homeLocation
        await loadHomeOptions()
    }

    private func loadOptions(
        for location: OpenCodeLocationContext,
        selection: UInt64,
        subscription: UInt64
    ) async {
        do {
            let agents = try await transport.agents(location: location)
            let models = try await transport.models(location: location)
            let commands = try await transport.commands(location: location)
            guard selection == selectionGeneration,
                  subscription == subscriptionGeneration,
                  currentLocation == location else { return }
            options = .init(agents: agents, models: models, commands: commands)
            queuePresentation()
        } catch is CancellationError {
            return
        } catch {
            // Options are presentation only. The last successful context remains,
            // and no server default is substituted.
        }
    }

    private func refreshContextAfterEvent(for session: HarnessSessionID) {
        contextReadPending = true
        let selection = selectionGeneration
        let subscription = subscriptionGeneration
        displayTask?.cancel()
        displayTask = makeOwnedTask { [weak self] in
            guard let self else { return }
            await self.prepareContextAndOptionsAfterEvent(
                for: session, selection: selection, subscription: subscription
            )
        }
    }

    private func prepareContextAndOptionsAfterEvent(
        for session: HarnessSessionID,
        selection: UInt64,
        subscription: UInt64
    ) async {
        let capturedContextRevision = contextRevision
        do {
            let context = try await transport.sessionContext(session)
            guard selection == selectionGeneration,
                  subscription == subscriptionGeneration,
                  capturedContextRevision == self.contextRevision,
                  displayedSession == session else { return }
            guard accept(context: context, for: session) else { return }
            await loadOptions(for: context.location, selection: selection, subscription: subscription)
            guard !stopped, selection == selectionGeneration,
                  subscription == subscriptionGeneration,
                  capturedContextRevision == self.contextRevision else { return }
            contextReadPending = false
            signalReadiness()
        } catch {
            return
        }
    }

    // MARK: - Subscription and reconnect

    deinit {
        // The actor releases its owner only while it is not waiting, so an
        // unstopped client reaches deinit when callers drop it. Cancel every
        // owned stream/task here; otherwise the event subscription and 50 ms
        // flush loop outlive all external references.
        heartbeatTask?.cancel()
        eventTask?.cancel()
        reconnectTask?.cancel()
        hydrationTasks.forEach { $0.cancel() }
        readTask?.cancel()
        flushTask?.cancel()
        displayTask?.cancel()
        inboxRefreshTask?.cancel()
        for task in ownedTasks.values { task.cancel() }
        for attachment in attachments.values {
            attachment.continuation.finish()
        }
    }

    private func beginSubscription() async {
        subscriptionGeneration &+= 1
        if var projection {
            _ = projection.updateSubscriptionGeneration(subscriptionGeneration)
            self.projection = projection
        }
        let generation = subscriptionGeneration
        // Retire the old reader before creating the next stream so a late receipt
        // cannot outlive its generation handle.
        eventTask?.cancel()
        eventTask = nil
        lastUpstreamActivity = nil
        signalReadiness()
        let stream: AsyncThrowingStream<OpenCodeV2Inbound, any Error>
        if let initialPresentation {
            stream = initialPresentation
            self.initialPresentation = nil
        } else {
            stream = await generationEvents?.presentation() ?? transport.events()
        }
        guard !stopped, !lost, subscriptionGeneration == generation else { return }
        // `self` is bound per inbound event, never across the stream wait: the
        // subscription lives until stop/drop, and a guard before the loop would
        // retain the actor forever.
        eventTask = makeOwnedTask { [weak self] in
            var overflowed = false
            do {
                for try await inbound in stream {
                    if Task.isCancelled { return }
                    guard let self else { return }
                    switch inbound {
                    case .event(let event):
                        await self.receive(event, subscriptionGeneration: generation)
                    case .activity:
                        await self.receiveActivity(subscriptionGeneration: generation)
                    case .registered:
                        break
                    case .overflow:
                        overflowed = true
                        break
                    }
                    if overflowed { break }
                }
            } catch is CancellationError {
                return
            } catch {
                // A terminated stream is a transport gap. Reconnect checks /api/info.
            }
            if Task.isCancelled { return }
            guard let self else { return }
            await self.subscriptionEnded(generation: generation)
        }
    }

    /// A receipt on the authenticated stream (an event or an SSE comment). Only the
    /// current subscription generation counts; a late old-generation receipt cannot
    /// clear an outstanding gap or poison the new stream.
    private func receiveActivity(subscriptionGeneration: UInt64) async {
        guard !stopped, !lost, subscriptionGeneration == self.subscriptionGeneration else { return }
        lastUpstreamActivity = monotonicNow()
        signalReadiness()
        if authorityComplete { publishReport() }
    }

    private func subscriptionEnded(generation: UInt64) async {
        guard !stopped, !lost, generation == subscriptionGeneration else { return }
        eventTask = nil
        // The old subscription's read can still be parked in a noncooperative
        // transport. Release its client slot now; its ticket is invalidated by
        // markGap/generation changes and it can never finish current work.
        readEpoch &+= 1
        readTask?.cancel()
        readTask = nil
        transportGap = true
        windowSyncPending = displayedSession != nil
        statusSyncPending = true
        status.gap()
        if var projection {
            _ = projection.markGap()
            self.projection = projection
        }
        publishReport()
        queuePresentation()
        scheduleReconnect()
        signalReadiness()
    }

    private func scheduleReconnect() {
        guard !stopped, !lost else { return }
        reconnectTask?.cancel()
        // The backoff wait must not retain the owner: a dropped client would
        // otherwise keep reconnecting. Bind the actor only after the sleep.
        let sleep = self.sleep
        let attempt = reconnectAttempt
        reconnectAttempt += 1
        reconnectTask = makeOwnedTask { [weak self, sleep] in
            do {
                try await sleep(Self.reconnectDelay(attempt: attempt))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.performReconnectAttempt()
        }
    }

    private func performReconnectAttempt() async {
        guard !stopped, !lost else { return }
        await beginSubscription()
        do {
            let reported = try await transport.info()
            guard reported == version else {
                await reportLost()
                return
            }
        } catch {
            await reportLost()
            return
        }
        contextReadPending = true
        let hydration = beginHydration()
        let task = makeOwnedTask { [weak self] in
            guard let self else { return }
            await self.hydrateStatus(generation: hydration)
        }
        hydrationTasks.append(task)
        await task.value
        hydrationTasks.removeAll { $0 == task }
        guard !stopped, !lost else { return }

        if let session = displayedSession {
            await prepareContextAndOptions(for: session, resetOnFailure: false)
        } else {
            currentLocation = homeLocation
            await loadHomeOptions()
        }
        if !attachments.isEmpty {
            await prepareProjection(readInitialWindow: true)
        } else {
            queuePresentation()
        }
    }

    private static func reconnectDelay(attempt: Int) -> Duration {
        switch attempt {
        case 0: return .milliseconds(500)
        case 1: return .milliseconds(1_000)
        case 2: return .milliseconds(2_000)
        default: return .milliseconds(5_000)
        }
    }

    private func reportLost() async {
        guard !lostReported, !stopped else { return }
        lostReported = true
        lost = true
        heartbeatTask?.cancel()
        heartbeatTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        eventTask?.cancel()
        eventTask = nil
        hydrationTasks.forEach { $0.cancel() }
        hydrationTasks.removeAll()
        readEpoch &+= 1
        readTask?.cancel()
        readTask = nil
        transportGap = true
        windowSyncPending = true
        statusSyncPending = true
        status.gap()
        publishReport()
        queuePresentation()
        onLost()
        signalReadiness()
    }

    private func beginHydration() -> UInt64 {
        hydrationGeneration &+= 1
        hydrating += 1
        hydrationFailed = false
        statusSyncPending = true
        return hydrationGeneration
    }

    private func hydrateStatus(generation: UInt64) async {
        defer { finishHydration(generation: generation) }
        let snapshotTabs = tabList
        var discovered: [OpenCodeBridgeSnapshot.Session] = []
        var seen: Set<String> = []
        do {
            for tab in snapshotTabs {
                let members = try await transport.sessionFamily(tab)
                for member in members where seen.insert(member.id).inserted {
                    discovered.append(member)
                }
            }
            let active = snapshotTabs.isEmpty ? [] : try await transport.active()
            var permissions: [String: [OpenCodePendingPermission]] = [:]
            var forms: [String: [OpenCodePendingForm]] = [:]
            for member in discovered.sorted(by: { $0.id < $1.id }) {
                let session = HarnessSessionID(member.id)
                let readPermissions = try await transport.permissions(session: session)
                permissions[member.id] = readPermissions.filter {
                    $0.sessionID.rawValue == member.id
                }
                let readForms = try await transport.forms(session: session)
                forms[member.id] = readForms.filter {
                    $0.owner == .session(session)
                }
            }
            guard generation == hydrationGeneration, !stopped else { return }
            mergeOwnedRoots(
                into: &discovered,
                seen: &seen,
                permissions: &permissions,
                forms: &forms
            )
            familySessions = discovered
            familyIDs = seen
            activeSessions = Set(active).intersection(seen)
            permissionsByMember = permissions
            formsByMember = forms
            let allPermissions = permissions.values.flatMap { $0 }
            let allForms = forms.values.flatMap { $0 }
            status.hydrate(
                family: discovered,
                active: activeSessions,
                permissions: allPermissions,
                forms: allForms
            )
            if hydrationFailed {
                // A concurrent member read (for example the new root's request
                // hydration) already proved monitoring incomplete.
                status.gap()
                statusHydrated = false
                statusSyncPending = true
            } else {
                statusHydrated = true
                statusSyncPending = false
            }
            applyHydratedRequestsToProjection()
            publishReport()
            maybeFinishSync()
        } catch is CancellationError {
            return
        } catch {
            guard generation == hydrationGeneration, !stopped else { return }
            hydrationFailed = true
            statusHydrated = false
            status.gap()
            statusSyncPending = true
            publishReport()
        }
    }

    private func finishHydration(generation: UInt64) {
        hydrating = max(0, hydrating - 1)
        guard hydrating == 0, generation == hydrationGeneration, !stopped else { return }
        let buffered = hydrationBuffer
        hydrationBuffer.removeAll()
        deletedDuringHydration.removeAll()
        for event in buffered {
            process(event)
        }
        if publishPending { publishReport() }
        signalReadiness()
    }

    /// A create/fork response can register a root while an earlier family
    /// snapshot is in flight. That snapshot cannot prove the new root absent,
    /// so retain response-owned roots and their committed request caches.
    private func mergeOwnedRoots(
        into discovered: inout [OpenCodeBridgeSnapshot.Session],
        seen: inout Set<String>,
        permissions: inout [String: [OpenCodePendingPermission]],
        forms: inout [String: [OpenCodePendingForm]]
    ) {
        for id in ownedRoots.sorted()
        where tabList.contains(HarnessSessionID(id))
            && !seen.contains(id)
            && !deletedDuringHydration.contains(id) {
            seen.insert(id)
            discovered.append(.init(id: id, parentID: nil))
            if let cached = permissionsByMember[id] { permissions[id] = cached }
            if let cached = formsByMember[id] { forms[id] = cached }
        }
    }

    private func maybeFinishSync() {
        guard !windowSyncPending, !statusSyncPending else { return }
        let clearedGap = transportGap
        transportGap = false
        reconnectAttempt = 0
        queuePresentation()
        if clearedGap { publishReport() }
        signalReadiness()
    }

    // MARK: - Event ingestion

    private func receive(_ event: OpenCodeV2Event, subscriptionGeneration: UInt64) async {
        guard !stopped, subscriptionGeneration == self.subscriptionGeneration else { return }
        lastUpstreamActivity = monotonicNow()
        signalReadiness()
        if hydrating > 0, case .session(.deleted(let id)) = event.data {
            // A member read may still be about to commit before this deletion;
            // status replay is buffered, so record the structural fact now.
            deletedDuringHydration.insert(id)
        }
        if hydrating > 0, Self.isHydrationBuffered(event) {
            hydrationBuffer.append(event)
            return
        }
        process(event)
        if case .inbox = event.data, let owner = event.sessionID.map(HarnessSessionID.init),
           owner == displayedSession {
            // The event carries only an inbox identity. Re-read the provider's
            // structured user+queue list so the composer can cancel exactly what it
            // shows; a failed read keeps the previous list rather than inventing.
            // The read is presentation-only and must not hold the sole SSE reader.
            scheduleInboxRefresh(owner)
        }
    }

    private static func isHydrationBuffered(_ event: OpenCodeV2Event) -> Bool {
        switch event.data {
        case .permissionAsked, .permissionReplied, .formCreated, .formReplied,
             .formCancelled, .execution, .retry:
            return true
        case .step(let step):
            return step.kind == .started
        case .session(.created), .session(.deleted):
            return true
        default:
            return false
        }
    }

    private func process(_ event: OpenCodeV2Event) {
        guard !stopped else { return }
        if sourceAdmission.hasContextPublication {
            switch event.data {
            case .selection, .revert:
                if deferredContextEvents.count < 256 { deferredContextEvents.append(event) }
                else { deferredContextOverflow = true }
                return
            default: break
            }
        }
        // Keep the owner/session request caches aligned with the same structural
        // event stream that status applies. They seed a later projection, so an
        // answered request must not be resurrected by an attach.
        updateRequestCaches(for: event)
        let reportDue = status.apply(event)
        let owner = event.sessionID.map(HarnessSessionID.init)
        updateActiveSet(for: event)
        if reportDue {
            publishReport()
        }

        if case .session(.created(let id, let parentID, _)) = event.data,
           !familyIDs.contains(id) {
            let ownedRoot = tabList.contains(HarnessSessionID(id))
            let authorizedParent = parentID.map(isAuthorizedFamilyMember) ?? false
            if ownedRoot || authorizedParent {
                scheduleMemberHydration(id: id, parentID: parentID)
            }
        }
        if case .session(.deleted(let id)) = event.data {
            familyIDs.remove(id)
            familySessions.removeAll { $0.id == id }
            ownedRoots.remove(id)
            permissionsByMember[id] = nil
            formsByMember[id] = nil
            activeSessions.remove(id)
            pruneOrphanedFamily()
        }

        if var projection {
            let invalidation = projection.receive(
                event, selectionGeneration: selectionGeneration
            )
            self.projection = projection
            if !invalidation.updates.isEmpty { queuePresentation() }
            if let read = invalidation.read {
                _ = spawnRead(read, mode: .provider)
            }
        }

        if case .selection(.location(let sessionID, _)) = event.data,
           owner?.rawValue == sessionID,
           owner == displayedSession {
            sourceAdmission.contextChanged()
            publishTabs()
            currentLocation = nil
            options = OpenCodeConversationOptions()
            refreshContextAfterEvent(for: HarnessSessionID(sessionID))
        }
        if case .revert = event.data, owner == displayedSession {
            contextRevision &+= 1
            sourceAdmission.contextChanged()
            publishTabs()
            contextReadPending = true
        }
        queuePresentation()
    }

    /// Best-effort presentation refresh: a read failure must not fabricate or clear
    /// a queued prompt, and it never proves completion. The refresh is coalesced and
    /// owns a separate task, so a held provider GET cannot block SSE ingestion.
    private func scheduleInboxRefresh(_ session: HarnessSessionID) {
        guard !stopped, !lost, let projection, displayedSession == session else { return }
        guard inboxRefreshTask == nil else {
            // An in-flight read may have captured an earlier queue; run exactly one
            // follow-up for the most recent observed request.
            inboxRefreshPending = session
            return
        }
        let token = UUID()
        inboxRefreshToken = token
        let identity = projectionIdentity
        let generation = selectionGeneration
        let subscription = subscriptionGeneration
        inboxRefreshTask = makeOwnedTask { [weak self] in
            guard let self else { return }
            await self.runInboxRefresh(
                session,
                token: token,
                identity: identity,
                selection: generation,
                subscription: subscription
            )
        }
    }

    private func invalidateInboxRefresh() {
        inboxRefreshTask?.cancel()
        inboxRefreshTask = nil
        inboxRefreshToken = nil
        inboxRefreshPending = nil
    }

    private func runInboxRefresh(
        _ session: HarnessSessionID,
        token: UUID,
        identity: UInt64,
        selection: UInt64,
        subscription: UInt64
    ) async {
        defer { finishInboxRefresh(token: token) }
        guard !stopped, !lost else { return }
        let queued: [OpenCodeQueuedPrompt]
        do {
            queued = try await transport.inbox(session)
        } catch {
            // Keep the last observed queue; a later event or prepare retries.
            return
        }
        guard !stopped, !lost,
              selection == selectionGeneration,
              subscription == subscriptionGeneration,
              identity == projectionIdentity,
              displayedSession == session,
              var projection, projectionSession == session else { return }
        let updates = projection.setQueued(queued)
        self.projection = projection
        if !updates.isEmpty { queuePresentation() }
    }

    private func finishInboxRefresh(token: UUID) {
        guard inboxRefreshToken == token else { return }
        inboxRefreshTask = nil
        inboxRefreshToken = nil
        guard let pending = inboxRefreshPending else { return }
        inboxRefreshPending = nil
        scheduleInboxRefresh(pending)
    }

    /// Structural request replay for the per-member caches. Only requests owned
    /// by a discovered session in this family are cached; global and unknown
    /// owners stay presentation-only and never enter the composer seed.
    private func updateRequestCaches(for event: OpenCodeV2Event) {
        switch event.data {
        case .permissionAsked(let request):
            let member = request.sessionID
            guard familyIDs.contains(member) else { return }
            var requests = permissionsByMember[member] ?? []
            guard !requests.contains(where: { $0.id == request.id }) else { return }
            requests.append(request.pendingPermission)
            permissionsByMember[member] = requests
        case .permissionReplied(let reply):
            let member = reply.sessionID
            guard var requests = permissionsByMember[member] else { return }
            let before = requests.count
            requests.removeAll { $0.id == reply.requestID }
            guard requests.count != before else { return }
            permissionsByMember[member] = requests
        case .formCreated(let created):
            guard case .session(let owner) = created.form.owner,
                  familyIDs.contains(owner.rawValue) else { return }
            var forms = formsByMember[owner.rawValue] ?? []
            guard !forms.contains(where: { $0.id == created.form.id }) else { return }
            forms.append(created.form)
            formsByMember[owner.rawValue] = forms
        case .formReplied(let reply):
            guard case .session(let owner) = reply.owner else { return }
            removeCachedForm(id: reply.formID, member: owner.rawValue)
        case .formCancelled(let cancelled):
            guard case .session(let owner) = cancelled.owner else { return }
            removeCachedForm(id: cancelled.formID, member: owner.rawValue)
        default:
            break
        }
    }

    private func removeCachedForm(id: String, member: String) {
        guard var forms = formsByMember[member] else { return }
        let before = forms.count
        forms.removeAll { $0.id == id }
        guard forms.count != before else { return }
        formsByMember[member] = forms
    }

    private func updateActiveSet(for event: OpenCodeV2Event) {
        switch event.data {
        case .execution(let execution):
            switch execution.outcome {
            case .started: activeSessions.insert(execution.sessionID)
            case .succeeded, .failed, .interrupted: activeSessions.remove(execution.sessionID)
            }
        case .step(let step) where step.kind == .started:
            activeSessions.insert(step.sessionID)
        default:
            break
        }
    }

    private func scheduleMemberHydration(id: String, parentID: String?) {
        guard statusHydrated, !stopped, !lost else { return }
        let isOwnedRoot = tabList.contains(HarnessSessionID(id))
        guard isOwnedRoot || (parentID.map(isAuthorizedFamilyMember) ?? false) else { return }
        let generation = hydrationGeneration
        let subscription = subscriptionGeneration
        let member = HarnessSessionID(id)
        let task = makeOwnedTask { [weak self] in
            guard let self else { return }
            await self.hydrateMember(
                member,
                parentID: parentID,
                generation: generation,
                subscription: subscription
            )
        }
        hydrationTasks.append(task)
    }

    /// The verified family contract. A member is authorized only while the family
    /// discovered from an owned tab links it, through known parent links, to a
    /// root that a current tab still belongs to. An unknown, orphaned, or
    /// closed-tab session is never a member, regardless of what a creation event
    /// claims.
    private func isAuthorizedFamilyMember(_ id: String) -> Bool {
        guard let root = familyRoot(of: id) else { return false }
        return tabList.contains { familyRoot(of: $0.rawValue) == root }
    }

    private func familyRoot(of id: String) -> String? {
        var cursor = id
        var seen: Set<String> = []
        while let member = familySessions.first(where: { $0.id == cursor }) {
            guard seen.insert(cursor).inserted else { return nil }
            guard let parent = member.parentID else { return cursor }
            guard familyIDs.contains(parent) else { return nil }
            cursor = parent
        }
        return nil
    }

    /// A deletion can orphan descendants whose only verified ancestry was the
    /// removed session. Drop them together with their cached requests; a later
    /// reconnect rediscovery can re-authorize them.
    private func pruneOrphanedFamily() {
        let orphaned = familyIDs.filter { !isAuthorizedFamilyMember($0) }
        guard !orphaned.isEmpty else { return }
        familyIDs.subtract(orphaned)
        familySessions.removeAll { orphaned.contains($0.id) }
        for id in orphaned {
            permissionsByMember[id] = nil
            formsByMember[id] = nil
            activeSessions.remove(id)
        }
        // Status receives the same deletion events through its own replay; it is
        // not re-hydrated here, which would falsely mark monitoring healthy.
    }

    private func hydrateMember(
        _ member: HarnessSessionID,
        parentID: String?,
        generation: UInt64,
        subscription: UInt64
    ) async {
        let ancestryVerified = { [self] in
            if let parentID {
                guard !deletedDuringHydration.contains(parentID) else { return false }
                return self.isAuthorizedFamilyMember(parentID)
            }
            return self.tabList.contains(member)
        }
        guard generation == hydrationGeneration,
              subscription == subscriptionGeneration,
              !deletedDuringHydration.contains(member.rawValue),
              !stopped, !lost,
              ancestryVerified() else { return }
        hydrating += 1
        defer { finishHydration(generation: generation) }
        do {
            let permissions = try await transport.permissions(session: member)
            guard generation == hydrationGeneration,
                  subscription == subscriptionGeneration,
                  !deletedDuringHydration.contains(member.rawValue),
                  !stopped, !lost,
                  ancestryVerified() else { return }
            let forms = try await transport.forms(session: member)
            guard generation == hydrationGeneration,
                  subscription == subscriptionGeneration,
                  !deletedDuringHydration.contains(member.rawValue),
                  !stopped, !lost,
                  ancestryVerified() else { return }
            // Membership is committed only after the reads and only while the
            // claimed parent still verifies against the transport-discovered
            // family. A deleted/foreign root cannot be granted by a late reply.
            permissionsByMember[member.rawValue] = permissions.filter {
                $0.sessionID == member
            }
            formsByMember[member.rawValue] = forms.filter {
                $0.owner == .session(member)
            }
            if !familyIDs.contains(member.rawValue) {
                familySessions.append(.init(id: member.rawValue, parentID: parentID))
                familyIDs.insert(member.rawValue)
            }
            status.hydrate(
                family: familySessions,
                active: activeSessions,
                permissions: permissionsByMember.values.flatMap { $0 },
                forms: formsByMember.values.flatMap { $0 }
            )
            if hydrationFailed { status.gap() }
            if member == displayedSession {
                applyHydratedRequestsToProjection()
            }
            publishReport()
        } catch is CancellationError {
            return
        } catch {
            guard generation == hydrationGeneration,
                  subscription == subscriptionGeneration,
                  !stopped else { return }
            hydrationFailed = true
            statusHydrated = false
            status.gap()
            statusSyncPending = true
            publishReport()
        }
    }

    // MARK: - Read scheduling

    @discardableResult
    private func spawnRead(
        _ target: OpenCodeConversationReadTarget,
        mode: ReadMode
    ) -> Task<Void, Never>? {
        guard !stopped, projection != nil, readTask == nil else { return nil }
        readEpoch &+= 1
        let epoch = readEpoch
        let task = makeOwnedTask { [weak self] in
            guard let self else { return }
            await self.runRead(target, mode: mode, epoch: epoch)
        }
        readTask = task
        return task
    }

    private func runRead(
        _ target: OpenCodeConversationReadTarget,
        mode: ReadMode,
        epoch: UInt64
    ) async {
        switch mode {
        case .provider:
            await runProviderRead(target)
        case .refresh:
            await runRefreshReads(start: target)
        }
        // A disconnected generation's parked read owns no current slot and must
        // not start follow-up work after it finally returns.
        guard readEpoch == epoch else { return }
        readTask = nil
        if refreshPending, !stopped {
            refreshPending = false
            if var projection {
                _ = projection.requestRefresh(generation: selectionGeneration)
                self.projection = projection
            }
            _ = spawnRead(.window, mode: .refresh)
        }
    }

    private func runProviderRead(_ first: OpenCodeConversationReadTarget) async {
        let outcome = await performRead(first, needsContext: contextReadPending)
        guard !Task.isCancelled, !stopped else { return }

        if refreshPending {
            refreshPending = false
            await runRefreshReads(start: .window)
            return
        }
        guard case .applied(_, _, let followUp) = outcome, let followUp else { return }
        _ = await performRead(followUp, needsContext: false)
    }

    private func runRefreshReads(start: OpenCodeConversationReadTarget) async {
        var target: OpenCodeConversationReadTarget? = start
        var windowReads = 0
        var messageReads: [String: Int] = [:]
        var nextRound = false

        while let current = target {
            let needsContext = {
                if case .window = current { return windowReads == 0 }
                return false
            }()
            let outcome = await performRead(current, needsContext: needsContext)
            if Task.isCancelled || stopped { return }
            switch current {
            case .window: windowReads += 1
            case .message(let id): messageReads[id, default: 0] += 1
            case .older: break
            }

            if refreshPending {
                refreshPending = false
                nextRound = true
                break
            }
            guard case .applied(_, _, let followUp) = outcome else { break }
            if let followUp {
                let followOutcome = await performRead(followUp, needsContext: false)
                if Task.isCancelled || stopped { return }
                switch followUp {
                case .window: windowReads += 1
                case .message(let id): messageReads[id, default: 0] += 1
                case .older: break
                }
                if refreshPending {
                    refreshPending = false
                    nextRound = true
                    break
                }
                if case .applied(_, _, let third) = followOutcome, third != nil {
                    // The reducer returns a third target only for a queued refresh,
                    // which is handled above. Never chain a completion-driven read.
                }
            }

            guard var projection else { break }
            target = projection.nextDirtyReadTarget(
                excludingMessages: Set(messageReads.keys),
                excludingWindow: true
            )
            self.projection = projection
        }

        if nextRound, !stopped {
            await runRefreshReads(start: .window)
        }
    }

    private func performRead(
        _ target: OpenCodeConversationReadTarget,
        needsContext: Bool
    ) async -> OpenCodeConversationReadOutcome {
        guard !stopped, !Task.isCancelled, let session = displayedSession,
              var projection else { return .stale }
        let selection = selectionGeneration
        let subscription = subscriptionGeneration

        if needsContext {
            let resolved = await prepareContextAndOptions(
                for: session, resetOnFailure: false
            )
            guard resolved else { return failRead(target, selection: selection, subscription: subscription) }
            guard selection == selectionGeneration,
                  subscription == subscriptionGeneration,
                  displayedSession == session else { return .stale }
            projection = self.projection ?? projection
        }

        guard let ticket = try? projection.beginRead(
            target: target,
            generation: selection,
            subscriptionGeneration: subscription
        ) else {
            return .stale
        }
        // Publish the active ticket before awaiting the HTTP body, so events that
        // arrive during the read update the same projection instance.
        self.projection = projection

        let result: OpenCodeConversationReadResult
        do {
            switch target {
            case .message(let messageID):
                result = .message(try await transport.message(
                    session, messageID: messageID
                ))
            case .window:
                result = .window(try await transport.messages(
                    session, cursor: nil, limit: 100
                ))
            case .older(let cursor):
                result = .older(try await transport.messages(
                    session, cursor: cursor, limit: 100
                ))
            }
        } catch is CancellationError {
            return .stale
        } catch {
            result = .failure
        }

        guard selection == selectionGeneration,
              subscription == subscriptionGeneration,
              displayedSession == session,
              var current = self.projection else { return .stale }
        let outcome = current.finishRead(ticket: ticket, result: result)
        self.projection = current
        switch outcome {
        case .applied(_, _, _):
            if case .window = target {
                windowSyncPending = false
                maybeFinishSync()
            }
        case .failed:
            break
        case .stale:
            break
        }
        if !Task.isCancelled, !stopped {
            queuePresentation()
        }
        return outcome
    }

    private func failRead(
        _ target: OpenCodeConversationReadTarget,
        selection: UInt64,
        subscription: UInt64
    ) -> OpenCodeConversationReadOutcome {
        guard var projection,
              let ticket = try? projection.beginRead(
                  target: target,
                  generation: selection,
                  subscriptionGeneration: subscription
              ) else { return .stale }
        let outcome = projection.finishRead(ticket: ticket, result: .failure)
        self.projection = projection
        if !Task.isCancelled, !stopped { queuePresentation() }
        return outcome
    }

    // MARK: - Presentation

    private func currentState() -> OpenCodeConversationState {
        var state: OpenCodeConversationState
        if let projection {
            state = projection.state
        } else if let session = displayedSession {
            state = OpenCodeConversationState(
                sessionID: session,
                location: currentLocation,
                parent: shownChild == nil ? nil : selectedTab,
                options: options,
                selectionGeneration: selectionGeneration
            )
        } else {
            state = OpenCodeConversationState(
                sessionID: nil,
                location: currentLocation ?? homeLocation,
                options: options,
                selectionGeneration: selectionGeneration
            )
        }
        state.location = currentLocation ?? (displayedSession == nil ? homeLocation : nil)
        state.options = options
        state.parent = shownChild == nil ? nil : selectedTab
        state.selectionGeneration = selectionGeneration
        state.bottom.backgroundHint = backgroundHint
        if transportGap {
            state.gap = true
        }
        return state
    }

    private func queuePresentation() {
        guard !stopped, !attachments.isEmpty else { return }
        pendingState = currentState()
        startFlushLoop()
    }

    private func startFlushLoop() {
        guard flushTask == nil, !attachments.isEmpty else { return }
        // The loop must not retain the actor across its wait, or dropping the
        // owner would never release resources. Only the actor hop after each
        // tick briefly binds it.
        let sleep = self.sleep
        flushTask = makeOwnedTask { [weak self, sleep] in
            while !Task.isCancelled {
                do {
                    try await sleep(.milliseconds(50))
                } catch {
                    return
                }
                guard let self else { return }
                let count = await self.flushTickAndCount()
                if count == 0 { return }
            }
        }
    }

    private func flushTickAndCount() -> Int {
        flushTick()
        return attachments.count
    }

    private func flushTick() {
        updateBackgroundHint()
        guard !attachments.isEmpty, let state = pendingState else { return }
        pendingState = nil
        let update = OpenCodeConversationUpdate.snapshot(
            sequence: nextPublishSequence(), state
        )
        for attachment in attachments.values {
            attachment.continuation.yield(update)
        }
    }

    private func updateBackgroundHint() {
        guard let projection else {
            if backgroundHint {
                backgroundHint = false
                pendingState = currentState()
            }
            backgroundHintStarted = nil
            return
        }
        let running = projection.state.entries.contains { entry in
            switch entry.kind {
            case .tool(let tool):
                return tool.display == .shell
                    && (tool.state == .running || tool.state == .streaming)
            case .subagent(let row):
                return row.state == .running || row.state == .streaming
            default:
                return false
            }
        }
        if running {
            if backgroundHintStarted == nil {
                backgroundHintStarted = now()
            } else if !backgroundHint,
                      let started = backgroundHintStarted,
                      now().timeIntervalSince(started) >= 3 {
                backgroundHint = true
                pendingState = currentState()
            }
        } else {
            backgroundHintStarted = nil
            if backgroundHint {
                backgroundHint = false
                pendingState = currentState()
            }
        }
    }

    private func nextPublishSequence() -> UInt64 {
        publishSequence &+= 1
        return publishSequence
    }

    // MARK: - Status and tabs

    private func updateStatusTabs(report: Bool = true) {
        let models = tabList.map {
            OpenCodeNativeTab(
                sessionID: $0,
                title: $0.rawValue,
                active: $0 == selectedTab,
                busy: false,
                attention: false
            )
        }
        status.setTabs(models, route: selectedTab.map { .session($0) } ?? .home,
                       canCreate: started && !stopped && !lost, closedTabs: closedTabs)
        if report { publishReport() }
    }

    /// The current subscription is established and authoritative only when every
    /// liveness/consistency condition holds. The 5 s timer may publish this state but
    /// never advances the upstream timestamp or marks a gap complete.
    private var authorityComplete: Bool {
        guard started, !stopped, !lost, eventTask != nil else { return false }
        guard hydrating == 0, !hydrationFailed, statusHydrated,
              !statusSyncPending, !transportGap else { return false }
        guard let last = lastUpstreamActivity else { return false }
        return monotonicNow() - last < .seconds(45)
    }

    /// Publishes a report. Only an authoritative current-generation graph may produce a
    /// complete report. A real transport/integrity gap reports immediately but incomplete;
    /// an ordinary in-flight resynchronization is deferred rather than manufacturing a
    /// false loss, and a no-op is discarded before a report sequence is consumed.
    private func publishReport() {
        guard !stopped, !lost else { return }
        guard authorityComplete else {
            if transportGap || !status.isHealthy {
                publishPending = false
                emit(status.report(completeOverride: false))
                return
            }
            publishPending = true
            return
        }
        publishPending = false
        emit(status.report())
    }

    private func emit(_ report: OpenCodeBridgeSnapshot) {
        guard !stopped else { return }
        lastAttentionReport = report
        onReport(report)
    }

    private func publishTabs() {
        guard !stopped else { return }
        onTabs(tabList, selectedTab, sourceAdmission.currentStamp)
    }

    private func startHeartbeat() {
        guard heartbeatTask == nil else { return }
        let sleep = heartbeatSleep
        heartbeatTask = makeOwnedTask { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(.seconds(5)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                await self.heartbeatTick()
            }
        }
    }

    private func heartbeatTick() async {
        guard started, !stopped, !lost, eventTask != nil else { return }
        if let last = lastUpstreamActivity, monotonicNow() - last >= .seconds(45) {
            expireUpstreamActivity()
            return
        }
        guard authorityComplete else { return }
        publishReport()
    }

    /// Real upstream evidence expired: follow the existing gap/reconnect path. The
    /// current reader is retired before its handle is dropped; a late old-generation
    /// receipt is rejected by the subscription-generation guard.
    private func expireUpstreamActivity() {
        guard !stopped, !lost, !transportGap else { return }
        eventTask?.cancel()
        eventTask = nil
        lastUpstreamActivity = nil
        readEpoch &+= 1
        readTask?.cancel()
        readTask = nil
        transportGap = true
        windowSyncPending = displayedSession != nil
        statusSyncPending = true
        status.gap()
        if var projection {
            _ = projection.markGap()
            self.projection = projection
        }
        publishReport()
        queuePresentation()
        scheduleReconnect()
        signalReadiness()
    }

    private var lastAttentionReport: OpenCodeBridgeSnapshot?

    /// Navigates to the exact request identity the caller selected. Request keys carry the
    /// owner session, so a child request must display that child under its root rather than
    /// the first tab that happens to carry attention.
    private func focusAttention(_ navigation: OpenCodeAttentionNavigation) async throws {
        guard let report = lastAttentionReport,
              report.bridgeID == navigation.bridgeID,
              navigation.key.bridgeID == report.bridgeID,
              let attention = report.tabAttention,
              attention.complete, attention.scopeGeneration == navigation.scopeGeneration,
              let target = attention.requests.first(where: {
                  $0.id == navigation.key.requestID
                      && $0.kind == navigation.key.kind
                      && $0.sessionID == navigation.key.sessionID.rawValue
              }),
              let root = tabList.first(where: { $0.rawValue == target.rootSessionID }) else {
            throw OpenCodeTabError.staleTarget
        }
        let owner = navigation.key.sessionID
        let child: HarnessSessionID? = owner == root ? nil : owner
        if let child,
           !isAuthorizedFamilyMember(child.rawValue) || familyRoot(of: child.rawValue) != root.rawValue {
            throw OpenCodeTabError.staleTarget
        }
        if selectedTab == root, shownChild == child { return }
        selectedTab = root
        shownChild = child
        invalidateSelection(clearProjection: true)
        publishTabs()
        updateStatusTabs()
        await prepareContextAndOptions(for: child ?? root, resetOnFailure: true)
        await prepareProjection(readInitialWindow: true)
    }

    private static func unique(_ tabs: [HarnessSessionID]) -> [HarnessSessionID] {
        var seen: Set<HarnessSessionID> = []
        return tabs.filter { seen.insert($0).inserted }
    }
}
