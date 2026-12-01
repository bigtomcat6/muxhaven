#if os(macOS)
import Foundation
import MuxHavenCore

/// One ordinary attention transition held back until the current agent family
/// snapshot can say whether the session is a Host-owned child.
struct DeferredAgentAnnouncement {
    let transition: AttentionTransition
    let subject: NotificationSubject
    let muted: Bool
}

/// A clicked approval notice. The child and request are durable identities;
/// routing waits for the stable child record and, for OpenCode, the exact
/// attached request instead of falling back to an older pending item.
struct AgentPendingApprovalNavigation {
    let childID: SessionRecordID
    let requestID: String?
    let parentID: SessionRecordID
    var routedTerminalID: TerminalSessionID?
}

/// Local agent orchestration (revision 1): one Host-owned main terminal, the
/// children it owns, and durable notices. The Host owns every process and
/// authority decision; this model only projects what it reports and forwards
/// explicit user actions. No code here infers completion or failure.
@MainActor
extension AppModel {
    // MARK: Support

    var readsAgentFamily: Bool { agentOrchestrationSupport || usesOwnerScopedAgentFamily }

    /// Reads the active local Host's exact capability. An absent or unknown
    /// revision keeps every action and notice frame out of the app.
    func refreshAgentOrchestrationSupport() async {
        let info = await agentClient.runtimeInfo()
        guard !Task.isCancelled else { return }
        updateAgentOrchestrationSupport(info?.supportsAgentOrchestration == true)
    }

    /// Starts or stops the feature's polling and clears its projection without
    /// touching any other session, route or notification policy.
    func updateAgentOrchestrationSupport(_ supported: Bool) {
        guard supported != agentOrchestrationSupport else { return }
        agentOrchestrationSupport = supported
        if readsAgentFamily {
            startAgentOrchestrationPolling()
            scheduleAgentFamilyRefresh()
        } else {
            stopAgentOrchestrationPolling()
            agentFamily = nil
            agentOrchestrationProblem = nil
            agentKnownChildTerminals.removeAll()
            agentClassifiedSessionIDs.removeAll()
            agentPendingApprovalNavigation = nil
            // Every held ordinary announcement belongs to a session this
            // revision no longer classifies; deliver it like an old Host.
            flushDeferredAgentAnnouncements()
        }
    }

    private func startAgentOrchestrationPolling() {
        guard agentPollTask == nil else { return }
        agentPollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard let self, self.readsAgentFamily else { return }
                await self.refreshAgentFamily()
            }
        }
    }

    func stopAgentOrchestrationPolling() {
        agentPollTask?.cancel()
        agentPollTask = nil
        agentScheduledRefresh?.cancel()
        agentScheduledRefresh = nil
        agentRefreshQueued = false
    }

    /// Catalogue changes are the Host's signal that main or child terminals
    /// appeared, changed or ended. Coalesce them into one snapshot read.
    func agentCatalogueChanged() {
        guard readsAgentFamily else { return }
        if usesOwnerScopedAgentFamily { startAgentOrchestrationPolling() }
        let live = Set(sessions.map(\.id))
        agentKnownChildTerminals.formIntersection(live)
        agentClassifiedSessionIDs.formIntersection(live)
        reconcileAgentApprovalNavigation()
        scheduleAgentFamilyRefresh()
    }

    func scheduleAgentFamilyRefresh() {
        guard readsAgentFamily, agentScheduledRefresh == nil else { return }
        agentScheduledRefresh = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.readsAgentFamily else { return }
            self.agentScheduledRefresh = nil
            await self.refreshAgentFamily()
        }
    }

    /// One snapshot request at a time. A request made while another is in
    /// flight coalesces into one follow-up instead of applying out of order.
    func refreshAgentFamily() async {
        guard readsAgentFamily, !Task.isCancelled else { return }
        guard !agentRefreshInFlight else {
            agentRefreshQueued = true
            return
        }
        agentRefreshInFlight = true
        defer {
            agentRefreshInFlight = false
            if agentRefreshQueued {
                agentRefreshQueued = false
                scheduleAgentFamilyRefresh()
            }
        }
        do {
            // Sessions added while this request is in flight remain
            // unclassified even if the response predates their catalogue row.
            let catalogueIDs = Set(sessions.map(\.id))
            let snapshot = try await agentClient.snapshot()
            guard !Task.isCancelled else { return }
            applyAgentFamily(snapshot, catalogueIDs: catalogueIDs)
        } catch AgentOrchestrationError.unsupported where !usesOwnerScopedAgentFamily {
            updateAgentOrchestrationSupport(false)
            flushDeferredAgentAnnouncements()
        } catch {
            guard !Task.isCancelled else { return }
            agentOrchestrationProblem = Strings.agentOrchestrationUnavailable
            // Keep held transitions until a snapshot can prove their
            // membership. Treating an unknown child as unrelated would leak
            // the ordinary notice this feature exists to suppress.
        }
    }

    /// A terminal this window created through an ordinary launch path is proven
    /// not to be a Host-owned agent child: children are allocated inside the
    /// Host's orchestration path and never adopted here. Recording that proof
    /// keeps the session out of the snapshot hold, so a family query that fails
    /// on an unrelated Host cannot leave (and later lose) its ordinary alert.
    func noteOrdinarySessionAdopted(_ id: TerminalSessionID) {
        guard readsAgentFamily else { return }
        agentClassifiedSessionIDs.insert(id)
        // A catalogue update can arrive between the Host's create returning and
        // this adoption, holding a transition for a session that is now proven
        // ordinary. Release it instead of waiting for a snapshot that may fail.
        flushDeferredAgentAnnouncements()
    }

    func applyAgentFamily(_ snapshot: AgentFamilySnapshot, catalogueIDs: Set<TerminalSessionID>? = nil) {
        guard readsAgentFamily else { return }
        agentFamily = snapshot
        agentOrchestrationProblem = snapshot.hasUnavailableOwners == true ? Strings.agentOrchestrationUnavailable : nil
        let live = Set(sessions.map(\.id))
        let children = Set(snapshot.children.compactMap(\.terminalID))
        let childRecords = Set(snapshot.children.map(\.childID))
        agentKnownChildTerminals.formUnion(children)
        agentKnownChildTerminals.formUnion(sessions.compactMap { session in
            guard let record = session.recordID, childRecords.contains(record) else { return nil }
            return session.id
        })
        agentKnownChildTerminals.formIntersection(live)
        let scope = catalogueIDs ?? live
        if let classified = snapshot.classifiedTerminalIDs {
            agentClassifiedSessionIDs.formUnion(classified.intersection(scope))
        } else if !usesOwnerScopedAgentFamily {
            agentClassifiedSessionIDs.formUnion(scope)
        }
        agentClassifiedSessionIDs.formIntersection(live)
        deliverAgentNotices(snapshot.notices)
        acknowledgePendingAgentNotices()
        reconcileAgentApprovalNavigation()
        flushDeferredAgentAnnouncements()
    }

    // MARK: Projection

    func agentSession(recordID: SessionRecordID) -> TerminalSession? {
        let matches = visibleSessions.filter { $0.recordID == recordID }
        return matches.first(where: \.process.isLive) ?? matches.first
    }

    func agentMainSession(for recordID: SessionRecordID) -> TerminalSession? {
        agentSession(recordID: recordID)
    }

    func agentChildStatus(forTerminalID id: TerminalSessionID) -> AgentChildStatus? {
        agentFamily?.children.first { $0.terminalID == id }
    }

    func agentChildStatus(for recordID: SessionRecordID) -> AgentChildStatus? {
        agentFamily?.children.first { $0.childID == recordID }
    }

    /// The terminal currently carrying this child record. A snapshot may still
    /// name a previous terminal lifetime after a restore; the stable record wins.
    func agentTerminalSession(for child: AgentChildStatus) -> TerminalSession? {
        if let stable = agentSession(recordID: child.childID) { return stable }
        guard let terminalID = child.terminalID else { return nil }
        return session(terminalID)
    }

    /// The current display name for a child row, even before the snapshot has
    /// replaced its terminal after a restore.
    func agentChildName(_ child: AgentChildStatus) -> String {
        if let session = agentTerminalSession(for: child) { return displayName(session) }
        let title = AttentionText.sanitize(child.title)
        return title.isEmpty ? Strings.agentChildren : title
    }

    func agentChild(for session: TerminalSession) -> AgentChildStatus? {
        guard let family = agentFamily else { return nil }
        if let recordID = session.recordID,
           let byRecord = family.children.first(where: { $0.childID == recordID }) {
            return byRecord
        }
        return family.children.first { $0.terminalID == session.id }
    }

    /// Children shown under their main in the sidebar. A child whose main is
    /// absent keeps its ordinary row so it stays reachable.
    func agentChildren(of main: TerminalSession) -> [AgentChildStatus] {
        guard let recordID = main.recordID,
              agentFamily?.mainIDs.contains(recordID) == true else { return [] }
        return agentFamily?.children.filter { $0.parentID == recordID } ?? []
    }

    func agentMainRecordID(for session: TerminalSession) -> SessionRecordID? {
        guard let recordID = session.recordID,
              agentFamily?.mainIDs.contains(recordID) == true else { return nil }
        return recordID
    }

    func agentHasActiveChild(forMainRecordID id: SessionRecordID) -> Bool {
        agentFamily?.children.contains { $0.parentID == id && $0.isActive } ?? false
    }

    /// Every terminal lifetime of a child record is hidden from its ordinary
    /// sidebar position; one child row is drawn under the stable main instead.
    func isPlacedAgentChild(_ session: TerminalSession) -> Bool {
        guard let child = agentChild(for: session),
              agentMainSession(for: child.parentID) != nil else { return false }
        return true
    }

    // MARK: Actions

    /// Starts one Host-owned local main. The action is hidden unless the active
    /// Host advertised exactly revision 1; the Host still refuses on its own.
    func newAgentMain() async {
        guard !updatingBackgroundHost else { launchError = Strings.hostUpdating; return }
        await refreshAgentOrchestrationSupport()
        guard agentOrchestrationSupport else {
            launchError = Strings.agentOrchestrationUnsupported
            return
        }
        let directory = suggestedDirectory.path
        let request = AgentMainLaunchRequest(workingDirectory: directory)
        do {
            let created = try await agentClient.createMain(request, operationID: UUID())
            guard !Task.isCancelled else { return }
            adopt(created, launchedIn: directory, agentManaged: true)
            scheduleAgentFamilyRefresh()
        } catch {
            launchError = agentStartFailure(error)
        }
    }

    func openAgentChild(_ child: AgentChildStatus) {
        if let requestID = child.pendingApprovalID {
            beginAgentApproval(childID: child.childID, requestID: requestID, parentID: child.parentID)
            return
        }
        guard let session = agentTerminalSession(for: child) else {
            agentOrchestrationProblem = Strings.agentChildUnavailable
            scheduleAgentFamilyRefresh()
            return
        }
        openAgentChildTerminal(session.id)
    }

    /// Opens the existing child terminal/conversation by route only. It never
    /// starts a new OpenCode conversation, focuses an unrelated oldest request,
    /// or takes over the OpenCode tab bar.
    private func openAgentChildTerminal(_ terminalID: TerminalSessionID) {
        guard let session = session(terminalID) else {
            agentOrchestrationProblem = Strings.agentChildUnavailable
            scheduleAgentFamilyRefresh()
            return
        }
        cancelOpenCodeTabIntent()
        route = .session(terminalID)
        rememberSessionSelection(session)
        showExistingAgentConversation(terminalID)
    }

    /// Starts from the durable child record. While the family snapshot is
    /// unknown this still finds the child's terminal in the catalogue and never
    /// falls back to the main session or an older pending request.
    func beginAgentApproval(childID: SessionRecordID, requestID: String?, parentID: SessionRecordID) {
        agentPendingApprovalNavigation = AgentPendingApprovalNavigation(
            childID: childID, requestID: requestID, parentID: parentID)
        reconcileAgentApprovalNavigation()
        scheduleAgentFamilyRefresh()
    }

    /// Resolves an approval click after the stable child record, its current
    /// terminal and (for OpenCode) the exact attached request become known.
    func reconcileAgentApprovalNavigation() {
        guard readsAgentFamily, var pending = agentPendingApprovalNavigation else { return }
        // A user who moved elsewhere after the click is not pulled back when
        // the delayed attachment arrives.
        if let routed = pending.routedTerminalID, route != .session(routed) {
            agentPendingApprovalNavigation = nil
            return
        }
        guard let session = agentSession(recordID: pending.childID) else {
            scheduleAgentFamilyRefresh()
            return
        }
        guard session.process.isLive else { return }
        if route != .session(session.id) {
            cancelOpenCodeTabIntent()
            route = .session(session.id)
            rememberSessionSelection(session)
        }
        pending.routedTerminalID = session.id
        agentPendingApprovalNavigation = pending

        guard let requestID = pending.requestID else {
            agentPendingApprovalNavigation = nil
            return
        }
        // The managed Claude permission banner owns its exact request on the
        // child's own page. Nothing else is focused here.
        guard session.currentHarness == .opencode else {
            agentPendingApprovalNavigation = nil
            return
        }
        guard openCodeTabsAttachments[session.id] != nil,
              let attention = session.openCodeAttention,
              attention.complete, attention.navigationAvailable else {
            // Wait for the attachment/attention projection; never substitute
            // the oldest unrelated pending request.
            scheduleAgentFamilyRefresh()
            return
        }
        guard let target = attention.targets.first(where: { $0.key.requestID == requestID }) else {
            scheduleAgentFamilyRefresh()
            return
        }
        agentPendingApprovalNavigation = nil
        openAttention(session.id, preferred: OpenCodeAttentionNavigation(
            bridgeID: attention.bridgeID, scopeGeneration: attention.scopeGeneration,
            key: target.key))
    }

    /// A child terminal can host an existing OpenCode conversation. Once its
    /// conversation attachment exists, use the existing `showSession` action
    /// instead of opening a new conversation or taking over the tab bar.
    private func showExistingAgentConversation(_ terminalID: TerminalSessionID) {
        guard let session = session(terminalID), session.surface == .conversation,
              let target = session.openCodeConversationSelected ?? session.openCodeResume?.sessionID else { return }
        let conversation = conversationModel(for: terminalID)
        guard conversation.attachmentID != nil, conversation.state?.sessionID != target else { return }
        Task { await conversation.showSession(target) }
    }

    /// Returns ownership to the main recorded by the Host, then follows that
    /// stable record to its current terminal lifetime. This is not an OpenCode
    /// tab or control-grant operation.
    func returnAgentChildToMain(_ child: AgentChildStatus) async {
        guard agentOrchestrationSupport else { return }
        do {
            try await agentClient.returnControl(child: child.childID)
        } catch {
            agentOrchestrationProblem = Strings.agentReturnControlFailed
            return
        }
        if let main = agentMainSession(for: child.parentID) {
            open(main.id)
        } else {
            await refreshSessionCatalogue()
            if let main = agentMainSession(for: child.parentID) {
                open(main.id)
            } else {
                agentOrchestrationProblem = Strings.agentMainUnavailable
            }
        }
        scheduleAgentFamilyRefresh()
    }

    func openAgentNotice(_ notice: AgentNotice) {
        showWindow?()
        switch notice.kind {
        case .userRequested:
            openAgentMain(recordID: notice.parentID)
        case .approvalRequired:
            guard let childID = notice.childID else {
                openAgentMain(recordID: notice.parentID)
                return
            }
            beginAgentApproval(childID: childID, requestID: notice.requestID, parentID: notice.parentID)
        case .unhandledFailure:
            if let childID = notice.childID,
               let session = agentSession(recordID: childID) {
                openAgentChildTerminal(session.id)
            } else if let childID = notice.childID,
                      let child = agentChildStatus(for: childID),
                      let session = agentTerminalSession(for: child) {
                openAgentChildTerminal(session.id)
            } else {
                openAgentMain(recordID: notice.parentID)
            }
        }
    }

    private func openAgentMain(recordID: SessionRecordID) {
        if let main = agentMainSession(for: recordID) {
            open(main.id)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.refreshSessionCatalogue()
            if let main = self.agentMainSession(for: recordID) {
                self.open(main.id)
            } else {
                self.agentOrchestrationProblem = Strings.agentMainUnavailable
            }
        }
    }

    // MARK: Notices

    /// A notice is delivered at most once per app run. Acknowledgement is sent
    /// only after the notification request was accepted; failure keeps the
    /// durable notice pending for a later snapshot, and no agent action waits
    /// for this app receipt.
    private func deliverAgentNotices(_ notices: [AgentNotice]) {
        guard !notices.isEmpty else { return }
        notifier.requestPermissionIfNeeded()
        for notice in notices.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard !agentNoticeIsMuted(notice),
                  !agentApprovalIsVisible(notice),
                  !agentAcknowledgedNotices.contains(notice.id),
                  !agentDeliveringNotices.contains(notice.id) else { continue }
            agentDeliveringNotices.insert(notice.id)
            let subject = agentNoticeSubject(notice)
            notifier.notifyAgentNotice(
                notice, title: subject.title, subtitle: subject.subtitle, body: subject.body
            ) { [weak self] accepted in
                guard let self else { return }
                self.agentDeliveringNotices.remove(notice.id)
                guard accepted else { return }
                self.agentAcknowledgedNotices.insert(notice.id)
                self.agentPendingNoticeAcks.insert(notice.id)
                self.acknowledgePendingAgentNotices()
            }
        }
    }

    /// The existing group mute applies to orchestration notices too. Visibility
    /// never suppresses an explicit Host notice: the main may still be selected
    /// when the agent asks for the user.
    private func agentNoticeIsMuted(_ notice: AgentNotice) -> Bool {
        guard let main = agentMainSession(for: notice.parentID),
              let group = store.entries[main.id]?.group else { return false }
        return isMuted(group)
    }

    /// An approval already shown by its exact child page does not create a
    /// second notification. An existing notification for the same durable
    /// notice remains clickable; this only avoids a duplicate while visible.
    private func agentApprovalIsVisible(_ notice: AgentNotice) -> Bool {
        guard notice.kind == .approvalRequired, windowIsKey, windowIsVisible,
              let childID = notice.childID,
              let session = agentSession(recordID: childID),
              route == .session(session.id), session.process.isLive else { return false }
        guard session.currentHarness == .opencode else { return true }
        guard let requestID = notice.requestID,
              let attention = session.openCodeAttention,
              attention.complete, attention.navigationAvailable,
              let target = attention.targets.first(where: { $0.key.requestID == requestID }) else {
            return false
        }
        if session.surface == .conversation {
            let selected = session.openCodeConversationSelected ?? session.openCodeResume?.sessionID
            return selected == target.key.sessionID
        }
        return session.openCodeNativeTabs?.snapshot.route == .session(target.key.sessionID)
    }

    private func agentNoticeSubject(_ notice: AgentNotice) -> (title: String, subtitle: String?, body: String) {
        let parent = agentMainSession(for: notice.parentID)
        let child = notice.childID.flatMap(agentChildStatus(for:))
        let title = Strings.agentNoticeTitle(notice.kind)
        let subtitle = parent.map(displayName)
            ?? child.map(agentChildName)
        let message = notice.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = message.isEmpty ? Strings.agentNoticeFallback(notice.kind) : message
        return (title, subtitle, body)
    }

    private func acknowledgePendingAgentNotices() {
        guard readsAgentFamily else { return }
        for id in agentPendingNoticeAcks where !agentAcknowledgingNotices.contains(id) {
            agentAcknowledgingNotices.insert(id)
            let client = agentClient
            Task { [weak self] in
                do {
                    try await client.acknowledgeNotice(id: id)
                    guard let self else { return }
                    self.agentAcknowledgingNotices.remove(id)
                    self.agentPendingNoticeAcks.remove(id)
                } catch {
                    guard let self else { return }
                    self.agentAcknowledgingNotices.remove(id)
                    if let orchestrationError = error as? AgentOrchestrationError,
                       orchestrationError == .unsupported {
                        self.updateAgentOrchestrationSupport(false)
                    }
                }
            }
        }
    }

    // MARK: Deferred ordinary notices

    /// Delivers held ordinary transitions only after the snapshot classified
    /// the session. Children are dropped entirely; a main yields only its
    /// waiting transition while any of its children is active, and unrelated
    /// sessions keep the existing policy.
    func flushDeferredAgentAnnouncements() {
        guard !agentDeferredAnnouncements.isEmpty else { return }
        let deferred = agentDeferredAnnouncements
        agentDeferredAnnouncements.removeAll()
        let children = agentKnownChildTerminals
            .union(agentFamily?.children.compactMap(\.terminalID) ?? [])
        var remaining: [TerminalSessionID: [DeferredAgentAnnouncement]] = [:]
        for (id, entries) in deferred {
            guard let session = session(id) else { continue }
            guard !children.contains(id), agentChild(for: session) == nil else { continue }
            if readsAgentFamily, !agentClassifiedSessionIDs.contains(id) {
                remaining[id] = entries
                continue
            }
            if let main = agentMainRecordID(for: session), agentHasActiveChild(forMainRecordID: main) {
                for entry in entries where entry.transition.kind != .waitingForInput {
                    announceDeferred(entry, session: session)
                }
            } else {
                for entry in entries {
                    announceDeferred(entry, session: session)
                }
            }
        }
        agentDeferredAnnouncements = remaining
    }

    private func agentStartFailure(_ error: Error) -> String {
        guard let error = error as? AgentOrchestrationError else {
            return Strings.agentMainStartFailed
        }
        switch error {
        case .unsupported: return Strings.agentOrchestrationUnsupported
        case .unavailable: return Strings.agentOrchestrationUnavailable
        case .invalidCredential, .notOwned, .userInControl, .approvalRequired, .invalidRequest:
            return Strings.agentMainStartFailed
        }
    }
}
#endif
