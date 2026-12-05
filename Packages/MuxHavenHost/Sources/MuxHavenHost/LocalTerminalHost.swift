import Foundation
import Dispatch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore
import MuxHavenIngress

/// The outcome of carrying verified result history into a replacement lifetime.
enum SurfaceHistoryAdoption {
    case adopted
    case nothingToAdopt
    case rejected
}

/// Rechecks a source-end review after an owning await and before the next
/// destructive step. `cleanupAttempted` distinguishes the pre-cleanup admission
/// from the one after owned execution cleanup began.
typealias HostTerminationAdmission = @Sendable (_ cleanupAttempted: Bool) async throws -> Void

/// A throttled Local publication with the review-fact stamp that its recovery
/// facts actually carry. The stamp and facts are captured together.
struct HostSessionPublication: Sendable {
    let sessions: [TerminalSession]
    let sourceStamps: [TerminalSessionID: UInt64]
    /// Terminals whose owning dependency delivered the actual child-reap
    /// callback. This is provenance for durable end facts, not a display state.
    let processEndObserved: Set<TerminalSessionID>
}

public actor LocalTerminalHost: TerminalHost {
    private let buildIdentity = RuntimeBuildIdentity.current
    public func runtimeInfo() async -> HostRuntimeInfo? {
        var permissionRevision: Int?
        #if canImport(Darwin)
        if permissionIngress?.isListening == true {
            permissionRevision = HostRuntimeInfo.currentClaudePermissionRevision
        }
        #endif
        #if canImport(Darwin)
        let automationsRevision: Int? = openCodeServices == nil
            ? nil : HostRuntimeInfo.currentOpenCodeAutomationsRevision
        #else
        let automationsRevision: Int? = nil
        #endif
        return HostRuntimeInfo(buildIdentity: buildIdentity,
            openCodeLaunchRevision: HostRuntimeInfo.currentOpenCodeLaunchRevision,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, repositoryRevision: 1, worktreeRevision: 1,
            openCodeConversationRevision: 1,
            claudePermissionRevision: permissionRevision,
            // Advertise messaging only after this Host actually bound its
            // dedicated listener and published the launch environment.
            agentMessagingRevision: agentMessagingSocketURL == nil
                ? nil : HostRuntimeInfo.currentAgentMessagingRevision,
            openCodeAutomationsRevision: automationsRevision)
    }
    // MARK: - Local agent messaging

    func agentMessagingToken(for id: TerminalSessionID) -> String? {
        agentMessagingCredentials.token(for: id)
    }

    /// Read for each listing and redemption. A failed read is the safe default:
    /// permission answers stay off and questions remain available.
    private func agentMessagingPeerAnswersEnabled() -> Bool {
        Self.agentMessagingPeerAnswersEnabled(in: agentMessagingPreferences)
    }

    private static func agentMessagingPeerAnswersEnabled(in store: PreferencesStore?) -> Bool {
        store?.loadAgentMessagingPeerAnswers() == true
    }

    func agentMessagingSocketForTesting() -> URL? { agentMessagingSocketURL }
    func agentMessagingSkillForTesting() -> URL? { agentMessagingSkillURL }

    /// The terminal credential is authoritative; a malformed or mismatched
    /// supplied ID is refused instead of falling back to another terminal.
    func agentMessagingAuthorizeTerminal(id: String, credential: String)
        -> Result<TerminalSessionID, AgentMessagingSenderIssue> {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.caseInsensitiveCompare(id) == .orderedSame else {
            return .failure(.invalidTerminalIdentity)
        }
        guard !credential.isEmpty else { return .failure(.missingCredential) }
        let terminalID = TerminalSessionID(uuid)
        guard !agentChildTerminals.contains(terminalID),
              let owner = agentMessagingCredentials.terminal(for: credential), owner == terminalID,
              let record = records[terminalID], record.process.isLive,
              agentMessagingSession(terminalID)?.process.isLive == true else {
            return .failure(.invalidCredential)
        }
        return .success(terminalID)
    }

    /// Snapshot for `muxhaven-hook agents list`. It is not a reservation.
    func agentMessagingCatalogue(sender: TerminalSessionID) async -> [AgentMessagingCatalogueEntry] {
        await agentMessagingEntries(excluding: sender)
    }

    func agentMessagingResolveTarget(_ target: String, sender: TerminalSessionID) async
        -> AgentMessagingTargetResolution {
        AgentMessagingCatalogue.resolve(target, in: await agentMessagingEntries(excluding: sender))
    }

    /// Decodes transport validation, authenticates the sender again at the Host
    /// boundary, then performs exactly one list or send operation.
    func agentMessagingRespond(to request: AgentMessagingRequest) async -> AgentMessagingResponse {
        guard request.isWellFormed else {
            return .receipt(.refused("Not sent — the Host rejected an invalid request."))
        }
        let sender: TerminalSessionID
        let peer: AgentMessagingPeer?
        switch request.identity {
        case .terminal(let id, let credential):
            switch agentMessagingAuthorizeTerminal(id: id, credential: credential) {
            case .success(let terminalID):
                sender = terminalID
                if let claude = terminals[terminalID]?.claudePeerState() {
                    peer = .init(terminal: terminalID, binding: .claude(claude.binding))
                } else {
                    peer = await agentMessagingOpenCodePeer(for: terminalID)
                }
            case .failure(let issue):
                return .receipt(.refused("Not sent — \(AgentMessagingSenderIssueText.text(issue))."))
            }
        case .openCode(let sessionID, let credential):
            #if canImport(Darwin)
            guard let services = openCodeServices,
                  await services.agentMessageService(token: credential) != nil,
                  let resolved = await services.agentMessageSender(
                    token: credential, sessionID: HarnessSessionID(sessionID),
                    until: .now + .seconds(2)) else {
                return .receipt(.refused("Not sent — the OpenCode service identity could not be verified."))
            }
            guard !agentChildTerminals.contains(resolved.terminalID) else {
                return .receipt(.refused("Not sent — managed agent children do not participate in peer messaging."))
            }
            guard records[resolved.terminalID]?.process.isLive == true else {
                return .receipt(.refused("Not sent — the sender terminal is no longer live."))
            }
            sender = resolved.terminalID
            peer = .init(terminal: sender, binding: .openCode(resolved.target))
            #else
            return .receipt(.refused("Not sent — agent messaging requires macOS."))
            #endif
        }
        switch request.operation {
        case .list:
            let entries = await agentMessagingEntries(excluding: sender)
            return .listed(entries.map(\.peer))
        case .send(let target, let message):
            return await agentMessagingSendResponse(sender: sender, peer: peer, target: target, message: message)
        case .answer(let target, let requestID, let answer):
            return await agentMessagingAnswerResponse(
                sender: sender, peer: peer, target: target, requestID: requestID, answer: answer)
        }
    }

    private func agentMessagingSendResponse(sender: TerminalSessionID, peer: AgentMessagingPeer?, target: String,
                                            message: String) async -> AgentMessagingResponse {
        guard records[sender]?.process.isLive == true,
              agentMessagingSession(sender)?.process.isLive == true else {
            return agentMessagingRefused(.senderNotLive)
        }
        guard !message.isEmpty, !message.utf8.contains(0),
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return agentMessagingRefused(.invalidMessage)
        }
        guard message.utf8.count <= AgentMessagingProtocol.maximumMessageBytes else {
            return agentMessagingRefused(.messageTooLarge)
        }
        let entries = await agentMessagingEntries(excluding: nil, includePending: false)
        guard let senderEntry = entries.first(where: { $0.terminalID == sender }) else {
            return agentMessagingRefused(.invalidSender)
        }
        let targets = entries.filter { $0.terminalID != sender }
        let resolution = AgentMessagingCatalogue.resolve(target, in: targets)
        let entry: AgentMessagingCatalogueEntry
        switch resolution {
        case .notFound:
            return agentMessagingRefused(.targetNotFound)
        case .ambiguous(let candidates):
            return agentMessagingRefused(.ambiguousTarget, candidates: candidates.map(\.peer))
        case .found(let found):
            entry = found
        }
        guard let state = await agentMessagingTargetState(for: entry.terminalID, includePending: false) else {
            return agentMessagingRefused(.targetNotFound)
        }
        switch AgentMessagingPlanner.plan(state) {
        case .unsupported:
            return agentMessagingRefused(.unsupportedReceiver)
        case .refused(let refusal):
            return agentMessagingRefused(refusal)
        case .claudeQueue(let terminalID, let session):
            guard let fresh = await agentMessagingTargetState(for: terminalID, includePending: false),
                  case .claudeQueue(let currentID, let currentSession) = AgentMessagingPlanner.plan(fresh),
                  currentID == terminalID, currentSession == session else {
                return agentMessagingRefused(.claudeNotBusy)
            }
            let peerMessage: String
            do { peerMessage = try AgentMessagingCatalogue.peerMessage(sender: senderEntry, message: message) }
            catch { return agentMessagingRefused(.invalidMessage) }
            guard peerMessage.utf8.count <= ClaudeAgentMessageQueue.maximumMessageBytes else {
                return agentMessagingRefused(.claudeMessageTooLarge)
            }
            guard let claude = terminals[terminalID]?.claudePeerState(), claude.binding.session == session,
                  Self.acceptsPeerNotice(claude.agent) else { return agentMessagingRefused(.claudeNotBusy) }
            var queue = claudePeerQueue(for: terminalID, binding: claude.binding)
            guard queue.append(peerMessage, session: session) else {
                return agentMessagingRefused(.claudeQueueFull)
            }
            claudeMessageQueues[terminalID] = (claude.binding, queue)
            recordPeerSender(peer, to: .init(terminal: terminalID, binding: .claude(claude.binding)))
            return .receipt(.init(
                outcome: .queued,
                explanation: fresh.session.activity?.status.agent == .waitingForInput
                    ? AgentMessagingReceiptText.queuedClaudePending
                    : AgentMessagingReceiptText.queuedClaude))
        case .openCode(let terminalID, let root):
            // This singleton gate is shared with native conversation acquisition
            // and switching, so no view can appear between the final check and
            // dispatch, regardless of visibility.
            guard agentMessagingGate.beginDelivery(root.gateKey) else {
                return agentMessagingRefused(.nativeViewActive)
            }
            defer { agentMessagingGate.endDelivery(root.gateKey) }
            guard records[sender]?.process.isLive == true,
                  agentMessagingSession(sender)?.process.isLive == true,
                  let fresh = await agentMessagingTargetState(for: terminalID, delivery: root.gateKey,
                                                              includePending: false),
                  case .openCode(let currentID, let currentRoot) = AgentMessagingPlanner.plan(fresh),
                  currentID == terminalID, currentRoot == root else {
                return agentMessagingRefused(.openCodeNotReady)
            }
            let peerMessage: String
            do { peerMessage = try AgentMessagingCatalogue.peerMessage(sender: senderEntry, message: message) }
            catch { return agentMessagingRefused(.invalidMessage) }
            #if canImport(Darwin)
            guard let services = openCodeServices,
                  let target = await services.agentMessageTarget(for: terminalID,
                                                                generation: root.serviceGeneration),
                  target.root == root.session, target.directory == root.directory else {
                return agentMessagingRefused(.openCodeRootUnavailable)
            }
            do {
                _ = try await services.submitAgentMessage(
                    peerMessage, to: target,
                    // The security-critical delivery gate stays closed from the
                    // dispatch decision through the provider POST; the registry
                    // revalidates its exact live lease after the provider preflight.
                    admission: { .open },
                    // Stay inside the listener's bounded handler window so a
                    // slow provider read cannot report a late success.
                    until: .now + .milliseconds(1_500)
                )
            } catch OpenCodeAgentMessageError.outcomeUnknown {
                return .receipt(.init(outcome: .unknown,
                                      explanation: AgentMessagingReceiptText.unknownOpenCode))
            } catch {
                return agentMessagingRefused(.deliveryFailed)
            }
            recordPeerSender(peer, to: .init(terminal: terminalID, binding: .openCode(target)))
            return .receipt(.init(outcome: .submitted,
                                  explanation: AgentMessagingReceiptText.submittedOpenCode))
            #else
            return agentMessagingRefused(.deliveryUnavailable)
            #endif
        }
    }

    /// Answers one exact pending request. The peer never receives provider
    /// fields: the request ID selects a Host-owned binding, and the original
    /// provider input is replayed only by the helper's existing one-shot socket.
    private func agentMessagingAnswerResponse(sender: TerminalSessionID, peer: AgentMessagingPeer?, target: String,
                                              requestID: String,
                                              answer: AgentMessagingAnswer) async -> AgentMessagingResponse {
        guard records[sender]?.process.isLive == true,
              agentMessagingSession(sender)?.process.isLive == true else {
            return agentMessagingRefused(.senderNotLive)
        }
        let all = await agentMessagingEntries(excluding: nil, includePending: false)
        if case .found(let own) = AgentMessagingCatalogue.resolve(target, in: all),
           own.terminalID == sender {
            return agentMessagingRefused(.selfTarget)
        }
        let resolution = AgentMessagingCatalogue.resolve(target, in: all.filter { $0.terminalID != sender })
        let entry: AgentMessagingCatalogueEntry
        switch resolution {
        case .notFound:
            return agentMessagingRefused(.targetNotFound)
        case .ambiguous(let candidates):
            return agentMessagingRefused(.ambiguousTarget, candidates: candidates.map(\.peer))
        case .found(let found):
            entry = found
        }
        guard entry.terminalID != sender else { return agentMessagingRefused(.selfTarget) }
        guard let state = await agentMessagingTargetState(for: entry.terminalID,
                                                          includePending: false) else {
            return agentMessagingRefused(.targetNotFound)
        }
        switch AgentMessagingPlanner.plan(state) {
        case .unsupported:
            return agentMessagingRefused(.answerUnsupported)
        case .refused(let refusal):
            switch refusal {
            case .nativeViewActive, .openCodeNotReady, .openCodeRootUnavailable,
                 .openCodeMonitoringUnavailable:
                return agentMessagingRefused(.answerUnavailable)
            default:
                return agentMessagingRefused(.answerNotPending)
            }
        case .claudeQueue:
            return answerClaude(sender: sender, peer: peer, terminalID: entry.terminalID,
                                requestID: requestID, answer: answer)
        case .openCode(let terminalID, let root):
            return await answerOpenCode(sender: sender, peer: peer, terminalID: terminalID, root: root,
                                        requestID: requestID, answer: answer)
        }
    }

    private func answerClaude(sender: TerminalSessionID, peer: AgentMessagingPeer?, terminalID: TerminalSessionID,
                              requestID: String, answer: AgentMessagingAnswer) -> AgentMessagingResponse {
        #if canImport(Darwin)
        guard let owner = terminals[terminalID],
              let pending = peerClaudePending[terminalID],
              let target = owner.claudePeerState(), target.wait == pending.requestID,
              pending.requestID.uuidString.caseInsensitiveCompare(requestID) == .orderedSame,
              let live = agentMessagingSession(terminalID), live.process.isLive,
              let activity = live.activity, activity.harness == .claudeCode, !activity.ended,
              activity.status.monitoring != .lost,
              activity.status.boundSession == pending.session,
              records[sender]?.process.isLive == true,
              agentMessagingSession(sender)?.process.isLive == true else {
            if expiredClaudeRequests.contains(requestID.lowercased()) {
                return agentMessagingRefused(.answerExpired)
            }
            // A #111 permission that was admitted for the Mac viewer remains
            // human-only. Its opaque ID is not in the catalogue, so this can
            // only be reached by a caller that already guessed it.
            if let owner = terminals[terminalID],
               owner.currentClaudePermission()?.id.uuidString
                .caseInsensitiveCompare(requestID) == .orderedSame {
                return agentMessagingRefused(.answerHumanOnly)
            }
            return agentMessagingRefused(.answerNotPending)
        }
        guard let ingress = permissionIngress else {
            return agentMessagingRefused(.answerExpired)
        }
        switch (pending.answer, answer) {
        case (.question, .question(let fields)):
            // Convert against the router's immutable current question set, not
            // the ledger's earlier snapshot, and commit the exact validated
            // QuestionAnswers the router passes back. That keeps the one-shot
            // closure aligned with the live prompt even if the ledger is stale.
            guard let current = owner.currentClaudeQuestion(),
                  current.requestID == pending.requestID,
                  current.session == pending.session else {
                return agentMessagingRefused(.answerNotPending)
            }
            let currentDetail = ClaudeQuestionDetail(
                questions: current.questions, session: current.session,
                promptID: current.promptID)
            guard let converted = currentDetail.questionAnswers(from: fields.fields) else {
                return agentMessagingRefused(.answerMismatch)
            }
            let committed = owner.answerClaudeQuestion(requestID: pending.requestID,
                                                       answers: converted.answers) { currentAnswers in
                ingress.commitQuestionAnswers(pending.requestID, currentAnswers,
                                              attempt: pending.attempt)
            }
            guard committed else { return agentMessagingClaudeAnswerFailure(
                owner: owner, terminalID: terminalID, requestID: pending.requestID) }
            peerClaudePending.removeValue(forKey: terminalID)
            queueTargetAnswerNotice(responder: peer, target: .init(terminal: terminalID, binding: .claude(target.binding)))
            return .receipt(.init(outcome: .submitted,
                                  explanation: AgentMessagingReceiptText.submittedClaudeAnswer))
        case (.permission(_), .allowOnce), (.permission(_), .deny):
            let decision: ClaudePermissionDecision = answer == .allowOnce ? .allow : .deny
            let guiWait = pendingPermissions[terminalID].flatMap {
                $0.id == pending.requestID && $0.attempt == pending.attempt ? $0.watch : nil
            }
            var policyDisabled = false
            let preferences = agentMessagingPreferences
            let committed = owner.answerClaudePermission(requestID: pending.requestID,
                                                         decision: decision) {
                let commit = {
                    // The router still owns the bound wait at this point.
                    guard Self.agentMessagingPeerAnswersEnabled(in: preferences) else {
                        policyDisabled = true
                        return false
                    }
                    return ingress.commitDecision(pending.requestID, decision, attempt: pending.attempt)
                }
                if let guiWait { return guiWait.whileLive(commit) }
                return commit()
            }
            if policyDisabled { return agentMessagingRefused(.answerHumanOnly) }
            if !committed, guiWait?.isLive == false { return agentMessagingRefused(.answerNotPending) }
            guard committed else { return agentMessagingClaudeAnswerFailure(
                owner: owner, terminalID: terminalID, requestID: pending.requestID) }
            peerClaudePending.removeValue(forKey: terminalID)
            queueTargetAnswerNotice(responder: peer, target: .init(terminal: terminalID, binding: .claude(target.binding)))
            return .receipt(.init(outcome: .submitted,
                                  explanation: AgentMessagingReceiptText.submittedClaudeAnswer))
        case (.question, _), (.permission, _):
            return agentMessagingRefused(.answerMismatch)
        }
        #else
        return agentMessagingRefused(.answerUnsupported)
        #endif
    }

    /// A false commit after the router still owned the request has no bounded
    /// proof that the helper got nothing. Keep that ambiguity separate from a
    /// request that was already redeemed or expired, and never retry it here.
    private func agentMessagingClaudeAnswerFailure(owner: HostedTerminal,
                                                   terminalID: TerminalSessionID,
                                                   requestID: UUID) -> AgentMessagingResponse {
        let stillPending = owner.currentClaudePermission()?.id == requestID
            || owner.currentClaudeQuestion()?.requestID == requestID
        guard stillPending else {
            if expiredClaudeRequests.contains(requestID.uuidString.lowercased()) {
                return agentMessagingRefused(.answerExpired)
            }
            return agentMessagingRefused(.answerNotPending)
        }
        // The one write may already be on the wire. Drop the peer binding so a
        // second answer cannot replay it; the router/GUI still owns the live
        // request and the human path is unchanged.
        if peerClaudePending[terminalID]?.requestID == requestID {
            peerClaudePending.removeValue(forKey: terminalID)
        }
        expiredClaudeRequests.insert(requestID.uuidString.lowercased())
        if expiredClaudeRequests.count > 256 { expiredClaudeRequests.removeFirst() }
        return .receipt(.init(outcome: .unknown,
                              explanation: AgentMessagingReceiptText.refusal(.answerUnknown)))
    }

    /// Best-effort, content-free target attribution. The terminal whose wait
    /// was answered learns which peer submitted an answer; the responder is
    /// never sent its own notice. The wording never claims provider acceptance
    /// and never contains request, question, permission or answer data.
    private func queueTargetAnswerNotice(responder: AgentMessagingPeer?, target: AgentMessagingPeer) {
        guard let responder else { return }
        Task { await self.deliverPeerNotice(from: responder, to: target, wait: nil) }
    }

    private func recordPeerSender(_ sender: AgentMessagingPeer?, to target: AgentMessagingPeer) {
        // Questions always deliver a wait notice, so sender history is not
        // gated by the permission-answer preference.
        agentMessagingLastSenders.removeValue(forKey: target.terminal)?.permit.revoke()
        if let sender {
            agentMessagingLastSenders[target.terminal] = .init(sender: sender, target: target)
        }
    }

    private func forgetPeerNoticeState(_ id: TerminalSessionID) {
        for (target, last) in agentMessagingLastSenders where target == id || last.sender.terminal == id {
            last.permit.revoke()
            agentMessagingLastSenders.removeValue(forKey: target)
        }
        agentMessagingNotifiedWaits = agentMessagingNotifiedWaits.filter { $0.target.terminal != id }
    }

    private func notifyClaudeWaitStarted(for id: TerminalSessionID, request: UUID) {
        guard let last = agentMessagingLastSenders[id],
              let current = terminals[id]?.claudePeerState(), current.wait == request,
              last.target.binding == .claude(current.binding) else { return }
        let wait = AgentMessagingWaitNotice(last: last, request: request.uuidString)
        Task { await self.deliverPeerNotice(from: last.target, to: last.sender, wait: wait) }
    }

    private func openCodeWaitStarted(_ last: AgentMessagingLastSender) async {
        #if canImport(Darwin)
        guard case .openCode(let target) = last.target.binding,
              let services = openCodeServices,
              let pending = await services.agentMessagePending(for: target, until: .now + .milliseconds(200)),
              let request = pending.noticeID else { return }
        // A question notice is always sent. A permission wait is only advertised
        // when permission answers are currently enabled.
        if case .permission = pending, !agentMessagingPeerAnswersEnabled() { return }
        let wait = AgentMessagingWaitNotice(last: last, request: request)
        await deliverPeerNotice(from: last.target, to: last.sender, wait: wait)
        #endif
    }

    private func liveNoticePeer(_ peer: AgentMessagingPeer, receiving: Bool = false) -> Bool {
        guard !stopped, records[peer.terminal]?.process.isLive == true else { return false }
        switch peer.binding {
        case .claude(let binding):
            guard let live = terminals[peer.terminal]?.claudePeerState(), live.binding == binding else { return false }
            return !receiving || Self.acceptsPeerNotice(live.agent)
        #if canImport(Darwin)
        case .openCode(let binding):
            guard let session = agentMessagingSession(peer.terminal), session.process.isLive,
                  let activity = session.activity, activity.harness == .opencode, !activity.ended,
                  activity.status.monitoring == .live, activity.status.boundSession == binding.root else { return false }
            return !receiving || Self.acceptsPeerNotice(activity.status.agent)
        #endif
        }
    }

    /// Local checks run after the last provider suspension. Provider facts are
    /// observations, not a reservation against a user answering at the TUI.
    private func admitPeerNotice(from origin: AgentMessagingPeer, to recipient: AgentMessagingPeer,
                                 wait: AgentMessagingWaitNotice?, until deadline: ContinuousClock.Instant,
                                 delivery: AgentMessagingDeliveryGate.Root? = nil,
                                 admit: () -> Bool) async -> Bool {
        #if canImport(Darwin)
        for peer in [origin, recipient] {
            if case .openCode(let binding) = peer.binding {
                guard let services = openCodeServices,
                      await services.agentMessageTarget(for: peer.terminal,
                          generation: binding.ticket.serviceGeneration) == binding else { return false }
            }
        }
        if let wait, case .openCode(let target) = origin.binding {
            guard let services = openCodeServices,
                  await services.agentMessagePending(for: target, until: min(deadline, .now + .milliseconds(200)))?.noticeID
                    == wait.request,
                  agentMessagingSession(origin.terminal)?.activity?.status.agent == .waitingForInput else { return false }
        }
        #endif
        guard ContinuousClock.now < deadline, !Task.isCancelled,
              liveNoticePeer(origin),
              await noticeRecipientReachable(recipient, wait: wait, delivery: delivery) else { return false }
        guard let wait else { return admit() }
        guard agentMessagingLastSenders[origin.terminal]?.permit === wait.last.permit else { return false }
        if case .claude = origin.binding {
            guard let current = terminals[origin.terminal]?.claudePeerState(),
                  current.agent == .waitingForInput, current.wait?.uuidString == wait.request else { return false }
        }
        let key = AgentMessagingWaitNoticeKey(target: origin, request: wait.request)
        guard agentMessagingNotifiedWaits.count < 256, agentMessagingNotifiedWaits.insert(key).inserted else { return false }
        return admit()
    }

    /// Notices are best effort: no retry, no fan-out and never a new manual sender.
    private func deliverPeerNotice(from origin: AgentMessagingPeer, to recipient: AgentMessagingPeer,
                                   wait: AgentMessagingWaitNotice?) async {
        guard origin.terminal != recipient.terminal else { return }
        guard let entry = agentMessagingEntry(for: origin.terminal) else { return }
        let text: String
        if wait != nil {
            text = AgentMessagingWaitNoticeText.message(for: entry)
        } else {
            text = "A peer terminal submitted an answer to a pending request in this terminal. The provider may not have accepted it; the TUI may already have answered. This notice contains no request details."
        }
        guard let message = try? AgentMessagingCatalogue.peerMessage(sender: entry, message: text) else {
            return
        }
        let deadline = ContinuousClock.now + .milliseconds(1_500)
        switch recipient.binding {
        case .claude(let binding):
            _ = await admitPeerNotice(from: origin, to: recipient, wait: wait, until: deadline) {
                let append = {
                    var queue = self.claudePeerQueue(for: recipient.terminal, binding: binding)
                    guard queue.append(message, session: binding.session) else { return false }
                    self.claudeMessageQueues[recipient.terminal] = (binding, queue)
                    return true
                }
                #if canImport(Darwin)
                if case .openCode(let source) = origin.binding {
                    return source.lifetime.whileLive(append) == true
                }
                #endif
                return append()
            }
        #if canImport(Darwin)
        case .openCode(let target):
            let gate = AgentMessagingDeliveryGate.Root(generation: target.ticket.serviceGeneration, session: target.root)
            guard let services = openCodeServices, agentMessagingGate.beginDelivery(gate) else { return }
            defer { agentMessagingGate.endDelivery(gate) }
            let source: OpenCodeAgentMessageTarget?
            let claudeOrigin: (HostedTerminal, TerminalStatusRouter.ClaudeBinding)?
            switch origin.binding {
            case .openCode(let binding):
                source = binding
                claudeOrigin = nil
            case .claude(let binding):
                guard let owner = terminals[origin.terminal] else { return }
                source = nil
                claudeOrigin = (owner, binding)
            }
            _ = try? await services.submitAgentMessage(message, to: target, attributedTo: source, admission: {
                await self.admitPeerNotice(from: origin, to: recipient, wait: wait,
                                           until: deadline, delivery: gate) { true }
                    ? .open : .closed
            }, commit: { prepared in
                let submit = {
                    if let wait { try wait.last.permit.submit { prepared.submit() } }
                    else { prepared.submit() }
                }
                if let (owner, binding) = claudeOrigin {
                    guard try owner.withClaudeNoticeOrigin(binding, wait: wait.flatMap { UUID(uuidString: $0.request) },
                                                           submit: submit) else { throw OpenCodeServiceError.unavailable }
                } else { try submit() }
            }, until: deadline)
        #endif
        }
    }

    /// A waiting notice reuses ordinary manual delivery for an OpenCode last
    /// sender: the same live root, monitoring state and native-view veto apply,
    /// so a sender whose turn just completed (provider idle) is still
    /// reachable. Successful-answer notices keep their stricter recipient
    /// status rules.
    private func noticeRecipientReachable(_ peer: AgentMessagingPeer,
                                          wait: AgentMessagingWaitNotice?,
                                          delivery: AgentMessagingDeliveryGate.Root?) async -> Bool {
        guard wait != nil, case .openCode(let binding) = peer.binding else {
            return liveNoticePeer(peer, receiving: true)
        }
        guard let state = await agentMessagingTargetState(
            for: peer.terminal, delivery: delivery, includePending: false) else { return false }
        guard case .openCode(let id, let root) = AgentMessagingPlanner.plan(state),
              id == peer.terminal,
              root.session == binding.root, root.directory == binding.directory,
              root.serviceGeneration == binding.ticket.serviceGeneration,
              let services = openCodeServices,
              let target = await services.agentMessageTarget(
                for: peer.terminal, generation: root.serviceGeneration),
              target == binding else { return false }
        return true
    }

    /// Notices never write a PTY. A manually delivered waiting notice reaches a
    /// live root; a paused last manual sender can learn that its target waits.
    /// Idle Claude cannot prove an empty composer and stays unreceptive.
    private static func acceptsPeerNotice(_ agent: AgentStatus) -> Bool {
        agent == .working || agent == .retrying || agent == .waitingForInput
    }

    private func claudePeerQueue(for id: TerminalSessionID, binding: TerminalStatusRouter.ClaudeBinding)
        -> ClaudeAgentMessageQueue {
        if let queued = claudeMessageQueues[id], queued.binding == binding { return queued.queue }
        return ClaudeAgentMessageQueue(terminal: id)
    }

    /// An OpenCode TUI launch authenticates with its terminal credential but
    /// has no Claude binding. Resolve the exact live service root so a
    /// successful manual send can record this terminal as the last sender and
    /// receive a waiting notice. A shell or unsupported sender stays nil.
    private func agentMessagingOpenCodePeer(for id: TerminalSessionID) async -> AgentMessagingPeer? {
        #if canImport(Darwin)
        guard let session = agentMessagingSession(id),
              (session.recoveryHarness ?? session.activity?.harness ?? session.harness) == .opencode,
              let services = openCodeServices,
              let ticket = await services.boundTicket(for: id),
              let target = await services.agentMessageTarget(
                for: id, generation: ticket.serviceGeneration) else { return nil }
        return .init(terminal: id, binding: .openCode(target))
        #else
        return nil
        #endif
    }

    private func agentMessagingEntry(for id: TerminalSessionID) -> AgentMessagingCatalogueEntry? {
        guard let session = agentMessagingSession(id) else { return nil }
        let name = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let harness = session.recoveryHarness ?? session.activity?.harness ?? session.harness
        return .init(terminalID: id,
                     peer: .init(terminalID: id.rawValue.uuidString,
                                 shortID: AgentMessagingCatalogue.shortID(id),
                                 name: name.isEmpty ? harness.rawValue : name,
                                 harness: harness, directory: session.workingDirectory,
                                 status: .working, availability: .queues))
    }

    private func answerOpenCode(sender: TerminalSessionID, peer: AgentMessagingPeer?, terminalID: TerminalSessionID,
                                root: AgentMessagingOpenCodeRoot, requestID: String,
                                answer: AgentMessagingAnswer) async -> AgentMessagingResponse {
        #if canImport(Darwin)
        guard records[sender]?.process.isLive == true,
              agentMessagingSession(sender)?.process.isLive == true else {
            return agentMessagingRefused(.senderNotLive)
        }
        // The singleton gate is shared with native acquisition and switching.
        // No peer answer may race an owned/acquiring view or a new generation.
        guard agentMessagingGate.beginDelivery(root.gateKey) else {
            return agentMessagingRefused(.nativeViewActive)
        }
        defer { agentMessagingGate.endDelivery(root.gateKey) }
        guard let services = openCodeServices,
              let fresh = await agentMessagingTargetState(for: terminalID, delivery: root.gateKey,
                                                          includePending: false),
              case .openCode(let currentID, let currentRoot) = AgentMessagingPlanner.plan(fresh),
              currentID == terminalID, currentRoot == root,
              let target = await services.agentMessageTarget(
                for: terminalID, generation: root.serviceGeneration),
              target.root == root.session, target.directory == root.directory else {
            return agentMessagingRefused(.answerNotPending)
        }
        guard let pending = await services.agentMessagePending(
            for: target, until: .now + .milliseconds(500)) else {
            return agentMessagingRefused(.answerNotPending)
        }
        guard let pendingID = pending.requestID,
              pendingID.caseInsensitiveCompare(requestID) == .orderedSame else {
            return agentMessagingRefused(projectionIsHumanOnly(pending)
                ? .answerHumanOnly : .answerNotPending)
        }
        guard let projection = pending.pending else {
            return agentMessagingRefused(.answerNotPending)
        }
        // Refuse early when the preference is already off. The dispatch
        // admission closure repeats this read at the registry's final claim,
        // after its provider preflight, so a revoke while the answer is in
        // flight still cannot POST.
        if projection.kind == .permission, !agentMessagingPeerAnswersEnabled() {
            return agentMessagingRefused(.answerHumanOnly)
        }
        let typed: OpenCodeAgentMessageAnswer
        switch (projection.kind, answer) {
        case (.question, .question(let fields)):
            typed = .question(requestID: pendingID, fields: fields)
        case (.permission, .allowOnce):
            typed = .permission(requestID: pendingID, decision: .once)
        case (.permission, .deny):
            typed = .permission(requestID: pendingID, decision: .reject)
        default:
            return agentMessagingRefused(.answerMismatch)
        }
        guard records[sender]?.process.isLive == true,
              agentMessagingSession(sender)?.process.isLive == true else {
            return agentMessagingRefused(.senderNotLive)
        }
        do {
            _ = try await services.answerAgentMessage(
                typed, to: target,
                permissionAnswersEnabled: { [preferences = agentMessagingPreferences] in
                    Self.agentMessagingPeerAnswersEnabled(in: preferences)
                },
                until: .now + .milliseconds(1_500))
        } catch OpenCodeAgentAnswerError.permissionDisabled {
            return agentMessagingRefused(.answerHumanOnly)
        } catch OpenCodeAgentAnswerError.notPending {
            return agentMessagingRefused(.answerNotPending)
        } catch OpenCodeAgentAnswerError.invalidAnswer {
            return agentMessagingRefused(.answerMismatch)
        } catch OpenCodeAgentAnswerError.alreadySubmitted {
            return .receipt(.refused(
                AgentMessagingReceiptText.alreadySubmittedOpenCodeAnswer))
        } catch OpenCodeAgentAnswerError.outcomeUnknown {
            return .receipt(.init(outcome: .unknown,
                                  explanation: AgentMessagingReceiptText.unknownOpenCode))
        } catch let error as OpenCodeServiceError {
            switch error {
            case .unavailable, .wrongGeneration, .cancelled, .startupTimedOut:
                return agentMessagingRefused(.answerExpired)
            default:
                return agentMessagingRefused(.deliveryFailed)
            }
        } catch {
            return agentMessagingRefused(.deliveryFailed)
        }
        queueTargetAnswerNotice(
            responder: peer, target: .init(terminal: terminalID, binding: .openCode(target)))
        return .receipt(.init(outcome: .submitted,
                              explanation: AgentMessagingReceiptText.submittedOpenCodeAnswer))
        #else
        _ = sender; _ = terminalID; _ = root; _ = answer
        return agentMessagingRefused(.answerUnsupported)
        #endif
    }

    private func projectionIsHumanOnly(_ pending: OpenCodeAgentMessagePending) -> Bool {
        if case .humanOnlyPermission = pending { return true }
        return false
    }

    private func agentMessagingRefused(_ refusal: AgentMessagingRefusal,
                                       candidates: [AgentMessagingSession] = []) -> AgentMessagingResponse {
        .receipt(.refused(AgentMessagingReceiptText.refusal(refusal, candidates: candidates),
                          candidates: candidates))
    }

    private func agentMessagingEntries(excluding sender: TerminalSessionID?,
                                       includePending: Bool = true) async -> [AgentMessagingCatalogueEntry] {
        let sessions = sessions().filter { !agentChildTerminals.contains($0.id) }
        let branches = await agentMessagingBranches(for: sessions)
        var availability: [TerminalSessionID: AgentMessagingAvailability] = [:]
        var openCodePending: [TerminalSessionID: (request: AgentMessagingPending, root: AgentMessagingOpenCodeRoot,
                                                   lifetime: OpenCodePeerRootLifetime)] = [:]
        for session in sessions where session.id != sender {
            if let state = await agentMessagingTargetState(for: session.id, includePending: includePending) {
                availability[session.id] = AgentMessagingPlanner.availability(state)
                if let request = state.pendingRequest, let root = state.openCodeRoot,
                   let lifetime = state.pendingRootLifetime {
                    openCodePending[session.id] = (request, root, lifetime)
                }
            } else {
                availability[session.id] = .unreceptive
            }
        }
        // A later terminal's provider lookup can suspend after an earlier
        // permission was discovered. Apply the live gate to the whole list now.
        let permissionsEnabled = includePending && agentMessagingPeerAnswersEnabled()
        return AgentMessagingCatalogue.build(
            sessions: sessions, excluding: sender, branches: branches,
            availability: { availability[$0.id] ?? .unreceptive },
            pending: { session in
                guard includePending else { return nil }
                if let pending = openCodePending[session.id] {
                    guard let live = agentMessagingSession(session.id), live.process.isLive,
                          let activity = live.activity, activity.harness == .opencode, !activity.ended,
                          activity.status.monitoring == .live, activity.status.agent == .waitingForInput,
                          activity.status.boundSession == pending.root.session,
                          pending.lifetime.whileLive({ true }) == true,
                          agentMessagingGate.isClear(pending.root.gateKey) else { return nil }
                    return pending.request.kind == .permission && !permissionsEnabled
                        ? .humanOnlyPermission : pending.request
                }
                return agentMessagingClaudePending(for: session.id, permissionsEnabled: permissionsEnabled)
            }
        )
    }

    private func agentMessagingClaudePending(for id: TerminalSessionID,
                                            permissionsEnabled: Bool) -> AgentMessagingPending? {
        #if canImport(Darwin)
        guard let owner = terminals[id], let live = owner.claudePeerState(),
              live.agent == .waitingForInput, let wait = live.wait,
              let ingress = permissionIngress else { return nil }
        if let gui = pendingPermissions[id], gui.id == wait {
            guard gui.watch.isLive, ingress.isWaiting(wait, attempt: gui.attempt) else { return nil }
            if !permissionsEnabled || peerClaudePending[id]?.attempt != gui.attempt {
                return .humanOnlyPermission
            }
        }
        guard let peer = peerClaudePending[id], peer.requestID == wait,
              peer.session == live.binding.session,
              ingress.isWaiting(wait, attempt: peer.attempt) else { return nil }
        if case .permission = peer.answer, !permissionsEnabled { return .humanOnlyPermission }
        return peer.pending
        #else
        return nil
        #endif
    }

    private func agentMessagingTargetState(for id: TerminalSessionID,
                                           delivery: AgentMessagingDeliveryGate.Root? = nil,
                                           includePending: Bool = true) async -> AgentMessagingTargetState? {
        guard !agentChildTerminals.contains(id),
              let session = agentMessagingSession(id), session.process.isLive else { return nil }
        var root: AgentMessagingOpenCodeRoot?
        #if canImport(Darwin)
        if (session.recoveryHarness ?? session.activity?.harness ?? session.harness) == .opencode,
           let services = openCodeServices, let ticket = await services.boundTicket(for: id) {
            do {
                if let events = try await services.generationEvents(ticket),
                   let bound = await events.boundRoot(ticket) {
                    root = AgentMessagingOpenCodeRoot(session: bound.session, directory: bound.directory,
                                                      serviceGeneration: ticket.serviceGeneration)
                }
            } catch {
                root = nil
            }
        }
        #endif
        var pendingRequest: AgentMessagingPending?
        var pendingRootLifetime: OpenCodePeerRootLifetime?
        #if canImport(Darwin)
        if includePending, let root, let services = openCodeServices,
           session.activity?.status.agent == .waitingForInput,
           let target = await services.agentMessageTarget(
            for: id, generation: root.serviceGeneration),
           target.root == root.session, target.directory == root.directory,
           let pending = await services.agentMessagePending(
            for: target, until: .now + .milliseconds(200)) {
            pendingRequest = pending.pending
            pendingRootLifetime = target.lifetime
        }
        #endif
        return AgentMessagingTargetState(
            session: session,
            pendingRequest: pendingRequest,
            // A reservation prevents new ownership of this exact root. Do not
            // read it back as a competing view while revalidating the target.
            nativeViewActive: root.map { $0.gateKey != delivery && !agentMessagingGate.isClear($0.gateKey) } ?? false,
            openCodeRoot: root,
            pendingRootLifetime: pendingRootLifetime
        )
    }

    private func agentMessagingSession(_ id: TerminalSessionID) -> TerminalSession? {
        if let terminal = terminals[id] { return terminal.snapshot() }
        guard let surface = conversations[id], !surface.callbacksClosed, var record = records[id] else {
            return records[id]
        }
        let status = surface.queue.sync {
            (surface.router.activity, surface.router.nativeTabs, surface.router.tabAttention)
        }
        record.activity = status.0
        record.openCodeNativeTabs = status.1
        record.openCodeAttention = status.2
        return record
    }

    private func agentMessagingBranches(for sessions: [TerminalSession]) async -> [TerminalSessionID: String] {
        var byDirectory: [String: [TerminalSessionID]] = [:]
        for session in sessions {
            guard session.workingDirectory.hasPrefix("/") else { continue }
            byDirectory[session.workingDirectory, default: []].append(session.id)
        }
        guard !byDirectory.isEmpty else { return [:] }
        let heads = await Self.readBranchHeads(Array(byDirectory.keys))
        var branches: [TerminalSessionID: String] = [:]
        for (directory, ids) in byDirectory {
            guard let head = heads[directory] else { continue }
            for id in ids { branches[id] = head }
        }
        return branches
    }

    /// Branch is optional snapshot metadata. Cap the read so a slow or
    /// unresponsive filesystem cannot consume the listener's request budget.
    private nonisolated static func readBranchHeads(_ directories: [String]) async -> [String: String] {
        await withCheckedContinuation { continuation in
            let result = AgentMessagingBranchRead(continuation)
            DispatchQueue.global(qos: .utility).async {
                var heads: [String: String] = [:]
                for directory in directories {
                    guard let repository = RepositoryResolver.resolve(
                        launchDirectory: URL(fileURLWithPath: directory)),
                        let head = RepositoryResolver.readHead(gitDirectory: repository.gitDirectory) else { continue }
                    switch head {
                    case .branch(let name): heads[directory] = name
                    case .detached(let hash): heads[directory] = hash
                    }
                }
                result.resume(heads)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
                result.resume([:])
            }
        }
    }

    private nonisolated let repositoryService: RepositoryService
    nonisolated func cancelWorktreeCreation(_ id: UUID) async { await repositoryService.cancelWorktreeCreation(id) }
    public nonisolated func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        try await repositoryService.createWorktree(request, operationID: operationID)
    }
    public nonisolated func worktrees(at directory: String) async throws -> [GitWorktree] {
        try await repositoryService.worktrees(at: directory)
    }
    public nonisolated func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        try await repositoryService.snapshot(at: directory)
    }
    public nonisolated func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        try await repositoryService.diff(at: directory, path: path, side: side)
    }
    private var records: [TerminalSessionID: TerminalSession] = [:]
    /// The first validated bridge report for a pinned switch terminal. Bounded by live
    /// provisional switches and consumed together with the wait.
    private var firstReportSignals: [TerminalSessionID: OpenCodeFirstReportSignal] = [:]
    private struct ExecutionSwitch {
        let events: OpenCodeGenerationEvents
        let ticket: OpenCodeServiceTicket
    }
    private var executionSwitches: [UUID: ExecutionSwitch] = [:]
    private var sourceStamps: [TerminalSessionID: UInt64] = [:]
    /// Exact terminals whose real child-reap callback has been delivered. It is
    /// cleared when the terminal leaves the runtime and never inferred from a
    /// non-live projection.
    private var observedProcessEnds: Set<TerminalSessionID> = []
    private var terminals: [TerminalSessionID: HostedTerminal] = [:]
    private var observations: [TerminalSessionID: Task<Void, Never>] = [:]
    private var terminalRefreshBarrierForTesting: (@Sendable () async -> Void)?
    private var conversationAcquisitionBarrierForTesting: (@Sendable () async -> Void)?
    /// Test-only seam at catalogue section enrichment. A test can invalidate a
    /// lease or move its root while the catalogue is parked here, proving the
    /// creator snapshot is taken after row enrichment rather than before it.
    private var automationSectionEnrichmentBarrierForTesting: (@Sendable () async -> Void)?

    func setTerminalRefreshBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        terminalRefreshBarrierForTesting = barrier
    }

    func setConversationAcquisitionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        conversationAcquisitionBarrierForTesting = barrier
    }

    func setAutomationSectionEnrichmentBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        automationSectionEnrichmentBarrierForTesting = barrier
    }
    /// Conversation surfaces own no PTY. Each entry keeps the in-process client and the
    /// lease/router that make its status and explicit End match a terminal launch.
    private struct ConversationSurface {
        let client: OpenCodeConversationClient
        let router: TerminalStatusRouter
        let queue: DispatchQueue
        let ticket: OpenCodeServiceTicket
        /// Exact surface identity used to fence late callbacks after removal.
        let surfaceID: UUID
        let launchContext: OpenCodeLaunchContext
        let configuration: OpenCodeConfigurationReference?
        var tabs: [HarnessSessionID]
        var selected: HarnessSessionID?
        var callbacksClosed = false
        var contextStamp: UInt64 = 0
    }
    private var conversations: [TerminalSessionID: ConversationSurface] = [:]
    /// The agent action ledger is keyed by the caller's operation identity, not by a UI
    /// attachment. Duplicate in-flight attempts are refused; completed outcomes replay
    /// to an exact retry so a lost reply cannot duplicate a permission grant.
    private struct AgentActionLedger {
        let terminalID: TerminalSessionID
        let action: OpenCodeConversationAction
        let requiredRoot: HarnessSessionID?
        let requiredPermission: OpenCodeAttentionKey?
        var outcome: AgentActionOutcome?
    }
    private enum AgentActionOutcome {
        case applied(OpenCodeAgentActionResult)
        case failed(any Error)
    }
    private var agentActions: [UUID: AgentActionLedger] = [:]
    private var agentActionOrder: [UUID] = []
    private struct ConversationStopOperation {
        let identity: HostConversationStopIdentity
        let task: Task<HostConversationStopReceipt, any Error>
    }
    private var conversationStopOperations: [TerminalSessionID: ConversationStopOperation] = [:]
    private struct Subscriber {
        let continuation: AsyncStream<HostSessionPublication>.Continuation
        var lastEmission = ContinuousClock.now
        var dirty = false
    }
    private var subscribers: [UUID: Subscriber] = [:]
    private var publication: Task<Void, Never>?
    private var appearance: TerminalAppearance?
    #if canImport(Darwin)
    private struct PermissionWatcher {
        let watch: ClaudePermissionWatch
        let continuation: AsyncStream<ClaudePermissionRequest?>.Continuation
    }
    private var permissionWatchers: [ObjectIdentifier: PermissionWatcher] = [:]
    private var pendingPermissions: [TerminalSessionID: (id: UUID, attempt: UUID, watch: ClaudePermissionWatch)] = [:]
    #endif
    private let runtime: Result<HostRuntime, any Error>
    private let processGeneration: UUID
    private let ingress: StatusIngressServer?
    #if canImport(Darwin)
    private let permissionIngress: ClaudePermissionServer?
    #endif
    private let control: OpenCodeBridgeControlServer?
    private let controlRoutes: OpenCodeControlRoutes
    #if canImport(Darwin)
    private let openCodeServices: OpenCodeServiceRegistry?
    private let openCodeBroker: OpenCodeServiceServer?
    #endif
    private let routes: TerminalIngressRoutes
    private var stopped = false
    private let launchHook: URL?
    private let baseEnvironment: [String: String]
    private let monitorSession: URLSession
    private let loginShell: String?
    private let loginEnvironmentCapture: @Sendable (String, String, Duration) async throws -> [String: String]
    private let captureOpenCodeService: @Sendable (OpenCodeRuntime, [String: String], String) throws -> OpenCodeServiceSnapshot
    private let agentMessagingCredentials = AgentMessagingCredentials()
    private let agentMessagingGate = AgentMessagingDeliveryGate()
    private let agentMessagingBridge: AgentMessagingHostBridge
    /// The shared Host preferences file. Peer permission answers are read from
    /// this live for every listing and redemption; there is no agent-socket
    /// setter and no cached copy.
    private let agentMessagingPreferences: PreferencesStore?
    /// The exact binding a successful manual peer send targeted. Wait-start
    /// notices are only sent while that binding is still current.
    private enum AgentMessagingPeerBinding: Hashable, Sendable {
        case claude(TerminalStatusRouter.ClaudeBinding)
        #if canImport(Darwin)
        case openCode(OpenCodeAgentMessageTarget)
        #endif
    }

    private struct AgentMessagingPeer: Hashable, Sendable {
        let terminal: TerminalSessionID
        let binding: AgentMessagingPeerBinding
    }

    private struct AgentMessagingLastSender: Sendable {
        let sender: AgentMessagingPeer
        let target: AgentMessagingPeer
        let permit = AgentMessagingNoticePermit()
    }

    private struct AgentMessagingWaitNotice: Sendable {
        let last: AgentMessagingLastSender
        let request: String
    }

    /// Linearizes a newer successful manual send against the actual POST.
    /// The flag is read and written only under this lock; submit never awaits.
    final class AgentMessagingNoticePermit: @unchecked Sendable {
        private let lock = NSLock()
        private var current = true
        func revoke() { lock.withLock { current = false } }
        #if canImport(Darwin)
        func submit(_ action: () -> Void) throws {
            try lock.withLock {
                guard current else { throw OpenCodeServiceError.unavailable }
                action()
            }
        }
        #endif
    }

    private struct AgentMessagingWaitNoticeKey: Hashable {
        let target: AgentMessagingPeer
        let request: String
    }

    /// One entry per target terminal. A notice or failed send never replaces it.
    private var agentMessagingLastSenders: [TerminalSessionID: AgentMessagingLastSender] = [:]
    /// Bounded one-shot wait-start notice keys. Reaching capacity fails closed
    /// (no more notices) rather than dropping an old de-duplication key.
    private var agentMessagingNotifiedWaits: Set<AgentMessagingWaitNoticeKey> = []
    /// Exact requests a peer may answer, keyed by terminal lifetime. The router
    /// remains the source of truth for pending state; this ledger retains the
    /// socket attempt and the narrow safe permission classification.
    private var peerClaudePending: [TerminalSessionID: AgentMessagingPendingRequest] = [:]
    /// Request IDs whose helper waiter already expired or disconnected. They
    /// have no actionable peer ID in the catalogue; this only lets a late
    /// answer report "unavailable" instead of the generic already-handled state.
    private var expiredClaudeRequests: Set<String> = []
    /// Managed orchestration children are Host-owned agent surfaces, not peer
    /// terminals. The set is populated before a child record becomes visible so
    /// creation-before-publication cannot expose it, and is removed with the
    /// exact terminal lifetime.
    private var agentChildTerminals: Set<TerminalSessionID> = []
    /// The dedicated listener path is published only after a successful bind.
    /// A bind failure leaves the Host and every terminal healthy without
    /// advertising a dead endpoint.
    private var agentMessagingSocketURL: URL?
    /// Stable per-Host skill source. A per-terminal path would change the
    /// OpenCode service key and prevent service reuse.
    private var agentMessagingSkillURL: URL?
    #if canImport(Darwin)
    private var agentMessagingServer: AgentMessagingServer?
    #endif
    /// Bounded per-terminal Claude FIFOs. A queue is a receipt, never delivery.
    private var claudeMessageQueues: [TerminalSessionID: (binding: TerminalStatusRouter.ClaudeBinding, queue: ClaudeAgentMessageQueue)] = [:]
    private var locator: (shell: String, environment: [String: String], value: HarnessLocator)?
    private var lookupOwners: [UUID: HarnessLocator] = [:]
    private var stoppingIfIdle = false
    private var shutdownTask: Task<Void, Never>?
    private var shutdownAttemptsForTesting = 0
    private var deinitHandoffProbeForTesting: (@Sendable (Bool) -> Void)?
    private var pendingLaunches = 0
    private var pendingAttachments = 0
    /// Closes local attach/launch admission from the retirement obstruction check
    /// through the durable receipt and clean stop. It is cleared only when that
    /// attempt fails before the receipt becomes durable.
    private var retirementGate = false
    private var onProcessEnd: (@Sendable (TerminalSession, UInt64, Bool) -> Void)?
    /// Controlled interleaving seam after owned execution cleanup and before the
    /// exact pre-PTY admission check. It is inert unless a test installs it.
    private var cleanupAdmissionBarrier: (@Sendable () async -> Void)?
    /// Test-only external-boundary counters for owned cleanup and PTY
    /// submissions. The cleanup probe lives in the owning service registry and
    /// fires only at an actual lease removal/drain or prepared interrupt submit;
    /// the PTY probe fires only for an actually submitted termination.
    private var ptySubmissionProbe: (@Sendable (TerminalSessionID) -> Void)?
    /// Holds only the recovery-context fields of the throttled Local-to-Persistent
    /// publication while the real HostedTerminal still accepts status and process
    /// transitions. It is inert unless a test installs it.
    private var sourceFactPublicationSuspendedForTesting = false

    func setProcessEndObserver(_ observer: (@Sendable (TerminalSession, UInt64, Bool) -> Void)?) { onProcessEnd = observer }

    /// Test-only observation of the emergency deinit branch. It records whether
    /// the owner had already started explicit shutdown, never a resource state.
    func setDeinitHandoffProbeForTesting(_ probe: (@Sendable (Bool) -> Void)?) {
        deinitHandoffProbeForTesting = probe
    }

    func shutdownAttemptCountForTesting() -> Int { shutdownAttemptsForTesting }

    func setCleanupAdmissionBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        cleanupAdmissionBarrier = barrier
    }

    func setTerminationSubmissionProbeForTesting(
        ownedCleanup: (@Sendable () -> Void)?,
        pty: (@Sendable (TerminalSessionID) -> Void)?
    ) async {
        ptySubmissionProbe = pty
        #if canImport(Darwin)
        await openCodeServices?.setCleanupSubmissionProbeForTesting(ownedCleanup)
        #else
        _ = ownedCleanup
        #endif
    }

    /// Fixture-only teardown join. It detaches the owner process-end observer so
    /// a fixture cleanup cannot publish a new canonical end fact, submits a real
    /// termination for each controlled child, and waits for the owner-observed
    /// child reap. A missing terminal or a timeout stays unresolved; elapsed
    /// time is never treated as acknowledgement.
    func terminateAndJoinOwnedChildrenForTesting(
        timeout: Duration = .seconds(12)
    ) async -> [TerminalSessionID] {
        onProcessEnd = nil
        let owned = terminals
        for terminal in owned.values {
            _ = try? terminal.terminateReportingSubmission()
        }
        let ids = Set(owned.keys)
        guard !ids.isEmpty else { return [] }
        let deadline = ContinuousClock.now + timeout
        var unresolved = ids
        while ContinuousClock.now < deadline {
            unresolved = ids.filter { id in
                guard let terminal = terminals[id] else { return true }
                return !terminal.liveSourceEndState().processEndObserved
            }
            if unresolved.isEmpty { return [] }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
                    continuation.resume()
                }
            }
        }
        return unresolved.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
    }

    func setStatusPublicationSuspendedForTesting(_ suspended: Bool) {
        sourceFactPublicationSuspendedForTesting = suspended
        guard !suspended else { return }
        for id in terminals.keys { refresh(id) }
    }

    func liveSessionForTesting(_ id: TerminalSessionID) throws -> TerminalSession {
        try terminal(id).snapshot()
    }

    func sourceEndLiveState(_ id: TerminalSessionID) throws -> HostSourceEndLiveState {
        try terminal(id).liveSourceEndState()
    }

    func serviceHostGeneration() throws -> UUID { try runtime.get().generation }

    func surfaceSourceEndLiveState(_ id: TerminalSessionID) async throws -> HostSourceEndLiveState {
        if conversations[id] != nil { return try await conversationSourceEndLiveState(id) }
        return try sourceEndLiveState(id)
    }

    func surfaceSourceEndLiveStateIfPresent(_ id: TerminalSessionID) async throws -> HostSourceEndLiveState? {
        if conversations[id] != nil { return try await conversationSourceEndLiveState(id) }
        return sourceEndLiveStateIfPresent(id)
    }

    func beginSurfaceContextPublication(_ identity: HostSourceEndAdmission.Identity,
                                         expectedStamp: UInt64) async throws -> HostSourceEndCommitment {
        if conversations[identity.terminalID] != nil {
            return try await beginConversationContextPublication(identity, expectedStamp: expectedStamp)
        }
        return try terminal(identity.terminalID).beginContextPublication(identity, expectedStamp: expectedStamp)
    }

    func finishSurfaceContextPublication(_ identity: HostSourceEndAdmission.Identity) async {
        if let terminal = terminals[identity.terminalID] { terminal.finishContextPublication(identity) }
        else { await finishConversationContextPublication(identity) }
    }

    /// Explicit presence check for durable-history paths. Absence is a real
    /// answer; no storage/queue error is converted into an unknown terminal.
    func sourceEndLiveStateIfPresent(_ id: TerminalSessionID) -> HostSourceEndLiveState? {
        guard let terminal = terminals[id] else { return nil }
        return terminal.liveSourceEndState()
    }

    func observedPTYExit(_ id: TerminalSessionID) -> Bool {
        guard let live = sourceEndLiveStateIfPresent(id), live.processEndObserved,
              case .exited = live.session.process else { return false }
        return true
    }

    /// The persistent owner already validated durable exit provenance, so even
    /// an evicted PTY can still have its exact owned service lease released.
    func cleanupNaturallyExitedPTY(_ id: TerminalSessionID) async throws {
        #if canImport(Darwin)
        try await openCodeServices?.endTerminals([id])
        #endif
    }
    func armSourceEndAdmission(_ identity: HostSourceEndAdmission.Identity,
                               expectedStamp: UInt64) throws -> HostSourceEndCommitment {
        let terminal = try terminal(identity.terminalID)
        do { try terminal.armSourceEndAdmission(identity, expectedStamp: expectedStamp) }
        catch { throw SourceEndAdmissionFailure(issue: .staleReview) }
        return HostSourceEndCommitment(identity: identity,
                                       admission: terminal.sourceEndAdmissionForCommitment)
    }

    #if canImport(Darwin)
    func statusIngressSocketForTesting() -> URL? {
        guard case .success(let runtime) = runtime else { return nil }
        return runtime.socket
    }
    #endif

    public init() { self.init(configuration: HostConfiguration()) }

    public init(configuration: HostConfiguration, generation: UUID = UUID(),
                preferences: PreferencesStore? = nil) {
        self.init(configuration: configuration, monitorSession: .shared,
                  generation: generation, preferences: preferences)
    }

    /// The service passes its shared preference store so a live permission
    /// setting is read without restarting the Host.
    public init(configuration: HostConfiguration, environment: [String: String],
                generation: UUID = UUID(), preferences: PreferencesStore? = nil) {
        self.init(configuration: configuration, monitorSession: .shared,
                  generation: generation, environment: environment, preferences: preferences)
    }

    init(configuration: HostConfiguration, monitorSession: URLSession, generation: UUID = UUID(),
         environment: [String: String] = ProcessInfo.processInfo.environment,
         repositoryExecutable: URL = URL(fileURLWithPath: "/usr/bin/git"),
         loginShell: String? = nil,
         loginEnvironmentCapture: @escaping @Sendable (String, String, Duration) async throws -> [String: String] = {
             try await LocalTerminalHost.captureLoginEnvironment(shell: $0, directory: $1, deadline: $2)
         },
         captureOpenCodeService: @escaping @Sendable (OpenCodeRuntime, [String: String], String) throws -> OpenCodeServiceSnapshot = {
             try OpenCodeServiceSnapshot.capture(runtime: $0, environment: $1, workingDirectory: $2, until: .now + .seconds(2))
         },
         preferences: PreferencesStore? = nil) {
        repositoryService = RepositoryService(runner: GitCommandRunner(
            executable: repositoryExecutable, environment: environment))
        baseEnvironment = environment
        processGeneration = generation
        self.monitorSession = monitorSession
        self.loginShell = loginShell
        self.loginEnvironmentCapture = loginEnvironmentCapture
        self.captureOpenCodeService = captureOpenCodeService
        let messagingBridge = AgentMessagingHostBridge()
        self.agentMessagingBridge = messagingBridge
        self.agentMessagingPreferences = preferences
        launchHook = configuration.hookExecutable
        let controlRoutes = OpenCodeControlRoutes()
        self.controlRoutes = controlRoutes
        var controlServer: OpenCodeBridgeControlServer?
        let routes = TerminalIngressRoutes()
        self.routes = routes
        #if canImport(Darwin)
        var server: StatusIngressServer?
        var permission: ClaudePermissionServer?
        var registry: OpenCodeServiceRegistry?
        var broker: OpenCodeServiceServer?
        #else
        let server: StatusIngressServer? = nil
        #endif
        #if canImport(Darwin)
        var startedMessagingServer: AgentMessagingServer?
        #endif
        var startedMessagingSocket: URL?
        var startedSkillURL: URL?
        let runtimeResult = Result {
            let runtime = try HostRuntime(configuration: configuration, generation: generation)
            #if canImport(Darwin)
            do {
                if configuration.agentMessaging {
                    let listener = AgentMessagingServer(socketURL: runtime.agentMessagingSocket) { request in
                        await messagingBridge.handle(request)
                    }
                    do {
                        try listener.start()
                        startedMessagingServer = listener
                        startedMessagingSocket = runtime.agentMessagingSocket
                    } catch {
                        FileHandle.standardError.write(Data("MuxHaven: agent messaging unavailable; terminals continue without peer messaging\n".utf8))
                    }
                }
                if startedMessagingSocket != nil, let hook = configuration.hookExecutable,
                   ZshIntegration.validHook(hook) {
                    do {
                        let directory = runtime.root.appendingPathComponent("agent-messaging-skill", isDirectory: true)
                        let writer = try IngressDirectory(directory, create: true)
                        try writer.writePrivateFile(
                            OpenCodeAgentMessageConfiguration.skillFile(
                                in: directory, hookExecutablePath: hook.path),
                            until: .now + .seconds(1))
                        startedSkillURL = directory
                    } catch {
                        // The skill is an enhancement; messaging and Claude
                        // launches remain available without it.
                        FileHandle.standardError.write(Data("MuxHaven: OpenCode messaging skill unavailable\n".utf8))
                    }
                }
                let ingress = StatusIngressServer(socketURL: runtime.socket, onMessage: routes.receive)
                try ingress.start()
                server = ingress
                let services = OpenCodeServiceRegistry(
                    hostGeneration: runtime.generation,
                    agentMessageSocket: startedMessagingSocket)
                let serviceBroker = OpenCodeServiceServer(socketURL: runtime.openCodeServiceSocket, registry: services) { request, peer in
                    let verified = try await runtime.authorizeServiceLaunch(request, peer: peer)
                    let capture = Task.detached {
                        try captureOpenCodeService(verified, request.environment, request.workingDirectory)
                    }
                    return try await withTaskCancellationHandler { try await capture.value } onCancel: { capture.cancel() }
                }
                try serviceBroker.start()
                registry = services; broker = serviceBroker
                let control = OpenCodeBridgeControlServer(socketURL: runtime.controlSocket,
                    onMessage: controlRoutes.receive, onClose: controlRoutes.closed)
                do { try control.start(); controlServer = control }
                catch { FileHandle.standardError.write(Data("MuxHaven: OpenCode tab control unavailable; status ingress remains active\n".utf8)) }
                permission = ClaudePermissionServer(
                    socketURL: ClaudePermissionIngress.socketURL(statusSocketURL: runtime.socket))
                return runtime
            } catch {
                startedMessagingServer?.stop()
                startedMessagingServer = nil
                startedMessagingSocket = nil
                startedSkillURL = nil
                server?.stop(); server = nil; permission?.stop()
                runtime.removeAll()
                throw error
            }
            #else
            return runtime
            #endif
        }
        runtime = runtimeResult
        #if canImport(Darwin)
        agentMessagingServer = startedMessagingServer
        #endif
        agentMessagingSocketURL = startedMessagingSocket
        agentMessagingSkillURL = startedSkillURL
        ingress = server
        control = controlServer
        #if canImport(Darwin)
        openCodeServices = registry; openCodeBroker = broker
        permissionIngress = permission
        permission?.admit = { [weak self] request, attempt, acknowledge in
            await self?.admitClaudePermission(request, attempt: attempt, acknowledge: acknowledge)
        }
        permission?.onClose = { [weak self] request, attempt in
            await self?.claudePermissionConnectionClosed(request, attempt: attempt)
        }
        // A listener that exceeds the runtime path capacity is simply absent;
        // the helper then leaves the genuine TUI confirmation in place.
        try? permission?.start()
        #endif
        // All stored properties are initialized; publish the bridge last so no
        // pre-init connection can observe a half-constructed Host.
        messagingBridge.attach(self)
    }

    deinit {
        deinitHandoffProbeForTesting?(!stopped)
        // A completed explicit shutdown already joined every owned teardown.
        // An escaping cleanup task must not restart it or retain this actor.
        guard !stopped, shutdownTask == nil else { return }
        control?.stop()
        controlRoutes.removeAll()
        ingress?.stop()
        #if canImport(Darwin)
        permissionIngress?.stop()
        #endif
        #if canImport(Darwin)
        agentMessagingServer?.stop()
        #endif
        routes.removeAll()
        publication?.cancel()
        for task in observations.values { task.cancel() }
        for subscriber in subscribers.values { subscriber.continuation.finish() }
        let owned = Array(lookupOwners.values)
        if !owned.isEmpty { Task { for locator in owned { await locator.shutdown() } } }
        if case .success(let runtime) = runtime { runtime.removeAll() }

        let clients = Array(conversations.values).map(\.client)
        #if canImport(Darwin)
        // The broker's cancel handler also unlinks its socket, so hand off only
        // after the runtime walk. Capture the owned handles, never this actor.
        let broker = openCodeBroker, services = openCodeServices
        Task { for client in clients { await client.stop() }; await broker?.stop(); await services?.shutdown() }
        #else
        Task { for client in clients { await client.stop() } }
        #endif
    }

    // MARK: - Managed Claude GUI permission

    #if canImport(Darwin)
    func watchClaudePermission(_ watch: ClaudePermissionWatch) -> AsyncStream<ClaudePermissionRequest?> {
        guard !stopped, terminals[watch.terminal] != nil else {
            return AsyncStream { $0.finish() }
        }
        let pair = AsyncStream<ClaudePermissionRequest?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        permissionWatchers[ObjectIdentifier(watch)] = PermissionWatcher(watch: watch, continuation: pair.continuation)
        pair.continuation.onTermination = { [weak self] _ in
            watch.cancel()
            Task { await self?.removePermissionWatcher(watch) }
        }
        pair.continuation.yield(nil)
        return pair.stream
    }

    func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision,
                                watch: ClaudePermissionWatch) throws {
        let terminal = watch.terminal
        guard !stopped, let pending = pendingPermissions[terminal],
              pending.id == requestID, pending.watch === watch,
              let owner = terminals[terminal] else { throw TerminalHostError.notRunning }
        let ingress = permissionIngress
        let accepted = owner.answerClaudePermission(
            requestID: requestID, decision: decision,
            expectedControlEpoch: watch.controlEpoch,
            attachment: watch.attachment
        ) {
            watch.whileLive { ingress?.commitDecision(requestID, decision, attempt: pending.attempt) ?? false }
        }
        guard accepted else { throw TerminalHostError.notRunning }
        clearPermission(requestID, terminal: terminal)
    }

    private func admitClaudePermission(_ request: ClaudePermissionIngress.Request, attempt: UUID,
                                       acknowledge: @Sendable () -> Bool) async {
        let terminalID = request.envelope.terminalID
        guard !stopped, request.version == ClaudePermissionIngress.version,
              request.envelope.source == .claudeCode else { return }
        if let stop = ClaudeManagedEventParser.parse(request.envelope.payload),
           case .stop = stop.payload {
            await admitClaudeStop(stop, request: request, attempt: attempt, acknowledge: acknowledge)
            return
        }
        // AskUserQuestion and the narrow #111 permission paths share the same
        // one-shot helper socket but never redeem each other.
        if let question = ClaudeQuestionPayload.parse(request.envelope.payload) {
            await admitClaudeQuestion(question, request: request, attempt: attempt,
                                      acknowledge: acknowledge)
            return
        }
        guard let detail = ClaudePermissionPayload.parse(request.envelope.payload),
              let owner = terminals[terminalID] else { return }
        let viewer = permissionWatchers.values.first(where: {
            $0.watch.terminal == terminalID && $0.watch.isLive
        })
        // `ClaudePermissionPayload.parse` is the existing #111 Bash/Read
        // admission. When the live preference is on, any such input is
        // peer-answerable; other tools and shapes are the TUI's.
        let peerAnswersEnabled = agentMessagingPeerAnswersEnabled()
        guard viewer != nil || peerAnswersEnabled else { return }
        let event = ClaudeManagedEvent(
            session: detail.session, transcriptPath: nil,
            payload: .permissionRequest(promptID: detail.promptID))
        if let viewer {
            // Status and permission frames arrive on different sockets. Give the
            // prior prompt a bounded handoff without switching viewers or
            // retrying an ACK.
            let deadline = ContinuousClock.now + .milliseconds(140)
            while true {
                guard !stopped, viewer.watch.isLive, terminals[terminalID] === owner else { return }
                var attemptedACK = false
                if owner.offerClaudePermission(requestID: request.requestID, event: event, detail: detail,
                                               acknowledge: {
                    attemptedACK = true
                    return viewer.watch.whileLive(acknowledge)
                }) { break }
                guard !attemptedACK, ContinuousClock.now < deadline else { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            if let old = pendingPermissions[terminalID] { clearPermission(old.id, terminal: terminalID) }
            guard viewer.watch.isLive, let current = owner.currentClaudePermission(),
                  current.id == request.requestID else {
                owner.revokeClaudePermission(requestID: request.requestID)
                permissionIngress?.revoke(request.requestID, attempt: attempt)
                return
            }
            pendingPermissions[terminalID] = (current.id, attempt, viewer.watch)
            viewer.continuation.yield(current)
        } else {
            // No Mac watch: only the operator-enabled exact allowlist may be
            // admitted for a peer. The provider's original input is untouched;
            // this path only chooses whether the peer may decide it. Reject an
            // uncredentialed same-UID spoof before ACK or any router state.
            guard admitsPeerOnlyRequest(request, terminalID: terminalID) else { return }
            let deadline = ContinuousClock.now + .milliseconds(140)
            while true {
                guard !stopped, terminals[terminalID] === owner else { return }
                var attemptedACK = false
                if owner.offerClaudePermission(requestID: request.requestID, event: event,
                                               detail: detail, acknowledge: {
                    attemptedACK = true
                    guard agentMessagingPeerAnswersEnabled() else { return false }
                    return acknowledge()
                }) { break }
                guard !attemptedACK, ContinuousClock.now < deadline else {
                    owner.revokeClaudePermission(requestID: request.requestID)
                    permissionIngress?.revoke(request.requestID, attempt: attempt)
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard owner.currentClaudePermission()?.id == request.requestID else {
                owner.revokeClaudePermission(requestID: request.requestID)
                permissionIngress?.revoke(request.requestID, attempt: attempt)
                return
            }
        }
        if admitsPeerOnlyRequest(request, terminalID: terminalID) {
            // A Mac viewer keeps the ordinary #111 wait even when the frame
            // lacks a credential, but only a credential-bearing frame may add
            // the peer-answerable binding. Retain it even while the preference
            // is off: an already-admitted Bash/Read wait becomes actionable if
            // the operator later enables answers. The live preference still
            // controls the listed action/summary and redemption.
            expiredClaudeRequests.remove(request.requestID.uuidString.lowercased())
            peerClaudePending[terminalID] = AgentMessagingPendingRequest(
                terminal: terminalID, requestID: request.requestID, attempt: attempt,
                session: detail.session, promptID: detail.promptID,
                answer: .permission(detail))
            if agentMessagingPeerAnswersEnabled() {
                // A permission wait is only advertised while permission answers
                // are enabled. Question notices are not gated.
                notifyClaudeWaitStarted(for: terminalID, request: request.requestID)
            }
        }
    }

    /// Admits a typed question without requiring a Mac watch. The helper must
    /// stay connected for the complete first-writer answer, but the Mac viewer
    /// is not the authority for a question.
    /// Peer-only question/safe-permission state is created from an untrusted
    /// same-UID socket. It must prove this exact terminal launch, not just know
    /// the socket path and terminal ID. The Mac-viewer #111 path keeps its
    /// existing no-credential admission and 30-second human response.
    private func admitsPeerOnlyRequest(_ request: ClaudePermissionIngress.Request,
                                       terminalID: TerminalSessionID) -> Bool {
        guard request.isValidLaunchCredential, let credential = request.launchCredential,
              case .success(let authorized) = agentMessagingAuthorizeTerminal(
                id: terminalID.rawValue.uuidString, credential: credential),
              authorized == terminalID else { return false }
        return true
    }

    private func admitClaudeQuestion(_ detail: ClaudeQuestionDetail,
                                     request: ClaudePermissionIngress.Request, attempt: UUID,
                                     acknowledge: @Sendable () -> Bool) async {
        let terminalID = request.envelope.terminalID
        // Questions are always peer-answerable; only the permission preference
        // is optional.
        guard admitsPeerOnlyRequest(request, terminalID: terminalID),
              !stopped, let owner = terminals[terminalID] else { return }
        let event = ClaudeManagedEvent(
            session: detail.session, transcriptPath: nil,
            payload: .questionRequest(promptID: detail.promptID))
        // The status frame and the permission frame arrive on different sockets.
        // Give the prior prompt a bounded handoff without inventing a watch.
        let deadline = ContinuousClock.now + .milliseconds(140)
        while true {
            guard !stopped, terminals[terminalID] === owner else { return }
            var attemptedACK = false
            if owner.offerClaudeQuestion(requestID: request.requestID, event: event,
                                         detail: detail, acknowledge: {
                attemptedACK = true
                return acknowledge()
            }) { break }
            guard !attemptedACK, ContinuousClock.now < deadline else { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard owner.currentClaudeQuestion()?.requestID == request.requestID else { return }
        expiredClaudeRequests.remove(request.requestID.uuidString.lowercased())
        peerClaudePending[terminalID] = AgentMessagingPendingRequest(
            terminal: terminalID, requestID: request.requestID, attempt: attempt,
            session: detail.session, promptID: detail.promptID, answer: .question(detail))
        notifyClaudeWaitStarted(for: terminalID, request: request.requestID)
    }

    /// A Stop may hand one already-queued item back through the same validated
    /// permission transport. It never writes to the PTY and never answers a
    /// permission dialog. The Stop must carry this exact launch's messaging
    /// credential, and the queue must still be bound to the current live
    /// HarnessSessionID, so a forged, stale or replayed Stop stays silent.
    private func admitClaudeStop(_ event: ClaudeManagedEvent,
                                 request: ClaudePermissionIngress.Request,
                                 attempt: UUID,
                                 acknowledge: @Sendable () -> Bool) async {
        let terminalID = request.envelope.terminalID
        // A Stop continuation injects text into Claude's turn. A same-UID process
        // that only knows the socket path must not be able to dequeue a peer
        // message, so require the current launch-scoped credential for this exact
        // terminal before any ACK or queue mutation.
        guard request.isValidLaunchCredential, let launchCredential = request.launchCredential,
              case .success(let authorized) = agentMessagingAuthorizeTerminal(
                  id: terminalID.rawValue.uuidString, credential: launchCredential),
              authorized == terminalID,
              !stopped, event.stopHookActive == false,
              let owner = terminals[terminalID],
              let ingress = permissionIngress,
              var queued = claudeMessageQueues[terminalID],
              queued.queue.count > 0, queued.binding.session == event.session else { return }
        // The Host actor owns the FIFO; the terminal queue owns rebind and
        // permission state. Hold both through the continuation submission. The
        // orchestration main retains every delivered Stop prompt for this live
        // session; an ordinary managed Claude terminal keeps the #114 guard.
        let result = owner.withCurrentClaudeStopSession(event, binding: queued.binding) { isOrchestrationMain in
            guard acknowledge() else { return false }
            guard let message = queued.queue.dequeue(for: event, terminal: terminalID,
                                              isLiveLaunch: true, hasPendingRequest: false,
                                              isOrchestrationMain: isOrchestrationMain) else {
                ingress.revoke(request.requestID, attempt: attempt)
                return false
            }
            _ = ingress.commitStopContinuation(request.requestID, .init(reason: message), attempt: attempt)
            return true
        }
        if let cleared = result.clearedRequestID {
            // The authenticated Stop is the provider's own resolution of this
            // exact wait. Release the peer helper and GUI waiter with the exact
            // request; never touch a different current wait.
            if peerClaudePending[terminalID]?.requestID == cleared {
                revokePeerClaudePending(terminalID, requestID: cleared)
            }
            if pendingPermissions[terminalID]?.id == cleared {
                clearPermission(cleared, terminal: terminalID)
            }
        }
        if result.dequeued { claudeMessageQueues[terminalID] = queued }
    }

    private func claudePermissionConnectionClosed(_ request: ClaudePermissionIngress.Request, attempt: UUID) {
        let terminal = request.envelope.terminalID
        if let pending = peerClaudePending[terminal],
           pending.requestID == request.requestID, pending.attempt == attempt {
            revokePeerClaudePending(terminal, requestID: request.requestID)
            // A peer-only waiter has no #111 GUI entry to clear. Retire the
            // router's answerable wait with this exact request/attempt so the
            // catalogue and a later prompt do not keep a dead helper visible.
            terminals[terminal]?.revokeClaudePermission(requestID: request.requestID)
            expiredClaudeRequests.insert(request.requestID.uuidString.lowercased())
            if expiredClaudeRequests.count > 256 { expiredClaudeRequests.removeFirst() }
        }
        guard pendingPermissions[terminal]?.attempt == attempt else { return }
        terminals[terminal]?.revokeClaudePermission(requestID: request.requestID)
        clearPermission(request.requestID, terminal: terminal)
    }

    private func claudePermissionChanged(_ change: ClaudePermissionChange, terminal: TerminalSessionID) {
        guard case let .cleared(id) = change else { return }
        if peerClaudePending[terminal]?.requestID == id {
            revokePeerClaudePending(terminal, requestID: id)
        }
        guard pendingPermissions[terminal]?.id == id,
              terminals[terminal]?.currentClaudePermission()?.id != id,
              terminals[terminal]?.currentClaudeQuestion()?.requestID != id else { return }
        clearPermission(id, terminal: terminal)
    }

    private func clearPermission(_ requestID: UUID, terminal: TerminalSessionID) {
        if peerClaudePending[terminal]?.requestID == requestID {
            revokePeerClaudePending(terminal, requestID: requestID)
        }
        guard let pending = pendingPermissions[terminal], pending.id == requestID else { return }
        pendingPermissions.removeValue(forKey: terminal)
        permissionIngress?.revoke(requestID, attempt: pending.attempt)
        permissionWatchers[ObjectIdentifier(pending.watch)]?.continuation.yield(nil)
    }

    /// Drops an expired/superseded peer-answer waiter and releases the helper
    /// with the exact stored attempt. The server's one-shot claim makes this a
    /// no-op after a successful answer; it never changes #111's GUI path.
    private func revokePeerClaudePending(_ terminal: TerminalSessionID, requestID: UUID) {
        guard let pending = peerClaudePending.removeValue(forKey: terminal),
              pending.requestID == requestID else { return }
        permissionIngress?.revoke(requestID, attempt: pending.attempt)
    }

    func removePermissionWatcher(_ watch: ClaudePermissionWatch) {
        watch.cancel()
        permissionWatchers.removeValue(forKey: ObjectIdentifier(watch))?.continuation.finish()
        guard let pending = pendingPermissions[watch.terminal], pending.watch === watch else { return }
        terminals[watch.terminal]?.revokeClaudePermission(requestID: pending.id)
        clearPermission(pending.id, terminal: watch.terminal)
    }
    #endif

    public func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        try await create(spec, id: TerminalSessionID())
    }

    /// Ephemeral managed-Claude main launch. `claudeOrchestration` is forwarded straight
    /// to the `HostedTerminal` process seam and never enters the launch spec, catalogue
    /// record or recovery descriptor; the ordinary `create` path supplies nil.
    package func create(_ spec: TerminalLaunchSpec, id: TerminalSessionID,
                        claudeOrchestration: ClaudeAgentOrchestrationLaunch) async throws -> TerminalSession {
        guard spec.startup?.harness == .claudeCode else { throw AgentOrchestrationError.invalidRequest }
        return try await create(spec, id: id, pinned: nil, claudeOrchestration: claudeOrchestration)
    }

    func create(_ spec: TerminalLaunchSpec, id: TerminalSessionID,
                pinned: UUID? = nil, claudeOrchestration: ClaudeAgentOrchestrationLaunch? = nil) async throws -> TerminalSession {
        guard !stopped, !stoppingIfIdle else { throw TerminalHostError.launchFailed("Host has shut down") }
        guard !retirementGate else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.cleanupIncomplete.rawValue)
        }
        if let reference = spec.openCodeConfiguration { try OpenCodeConfigurationFile.validate(path: reference.path) }
        let startupArguments = try spec.startup.map(HarnessStartupArguments.init)
        do { try TerminalLimits.validate(columns: spec.columns, rows: spec.rows) }
        catch { throw TerminalHostError.invalidSize }
        guard records.values.filter({ $0.process.isLive }).count + pendingLaunches < TerminalLimits.maxLiveTerminals else {
            throw TerminalHostError.tooManyTerminals
        }
        pendingLaunches += 1
        defer { pendingLaunches -= 1 }
        var resolvedStartup: URL?
        var openCodeRuntime: OpenCodeRuntime?
        if let startup = spec.startup {
            guard startup.harness.launchCommand != nil else { throw TerminalHostError.launchFailed("Startup requires an agent harness") }
            let environment = HarnessLaunchEnvironment.make(spec, base: baseEnvironment)
            if locator?.shell != spec.executable || locator?.environment != environment {
                locator = (spec.executable, environment, HarnessLocator(shell: spec.executable, environment: environment))
            }
            let owner = UUID(), lookup = locator!.value
            lookupOwners[owner] = lookup
            defer { lookupOwners.removeValue(forKey: owner) }
            resolvedStartup = try await lookup.executable(for: startup.harness)
            if startup.harness == .opencode, let executable = resolvedStartup {
                let directory = spec.workingDirectory
                let probe = Task.detached { try OpenCodeVersionProbe.read(executable: executable,
                    environment: environment, workingDirectory: directory, until: .now + .seconds(2)) }
                openCodeRuntime = try await withTaskCancellationHandler { try await probe.value } onCancel: { probe.cancel() }
                if let expected = spec.environment["MUXHAVEN_OPENCODE_RECOVERY_PROFILE"], expected != openCodeRuntime?.profile?.rawValue {
                    let downgrade = OpenCodeLaunchProfile(rawValue: expected)?.isV2 == true && openCodeRuntime?.profile == .v1
                    throw TerminalHostError.launchFailed((downgrade ? OpenCodeRecoveryIssue.runtimeDowngrade : .runtimeTransition).rawValue)
                }
                if let expected = spec.environment["MUXHAVEN_OPENCODE_RECOVERY_VERSION"], expected != openCodeRuntime?.version {
                    throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.runtimeTransition.rawValue)
                }
                guard openCodeRuntime?.profile != nil else { throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue) }
                if let sessionID = startup.resumeSessionID, let runtime = openCodeRuntime, runtime.profile?.isV2 == true {
                    let validation = Task.detached { try OpenCodeRecovery.validateManagedResume(sessionID, runtime: runtime,
                        environment: environment, workingDirectory: directory) }
                    try await withTaskCancellationHandler { try await validation.value } onCancel: { validation.cancel() }
                }
            }
        }
        // Lookup suspends this actor; shutdown and capacity must be checked again before allocation.
        guard !stopped, !stoppingIfIdle, !Task.isCancelled else { throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down") }
        guard records.values.filter({ $0.process.isLive }).count < TerminalLimits.maxLiveTerminals else {
            throw TerminalHostError.tooManyTerminals
        }
        if let reference = spec.openCodeConfiguration { try OpenCodeConfigurationFile.validate(path: reference.path) }
        let runtime: HostRuntime
        do {
            runtime = try self.runtime.get()
            _ = try runtime.terminalDirectory(id)
        } catch { throw TerminalHostError.launchFailed("Private runtime unavailable: \(error)") }
        let report: (@Sendable (TerminalSessionID, OpenCodeBridgeSnapshot) -> Void)?
        let lost: (@Sendable (TerminalSessionID, UUID) -> Void)?
        var firstReportSignal: OpenCodeFirstReportSignal?
        #if canImport(Darwin)
        let services = openCodeServices
        if pinned != nil { firstReportSignal = OpenCodeFirstReportSignal() }
        let signal = firstReportSignal
        report = { terminal, snapshot in
            services?.observeValidated(terminalID: terminal, report: snapshot, at: .now)
            signal?.record(terminal)
        }
        lost = { terminal, bridge in services?.monitoringLost(terminalID: terminal, bridgeID: bridge) }
        #else
        report = nil; lost = nil
        #endif
        #if canImport(Darwin)
        var pinnedInstalled = false
        #endif
        #if canImport(Darwin)
        if let pinned {
            guard let services = openCodeServices,
                  let executable = openCodeRuntime?.executable.path,
                  let version = openCodeRuntime?.version else {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
            }
            do { try await services.pin(id, to: pinned, executable: executable, version: version) }
            catch {
                if (error as? OpenCodeServiceError) == .invalidRequest {
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
                }
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
            }
            pinnedInstalled = true
            // The pin is Host state. A shutdown or cancellation between the pin and
            // allocation must release it before returning.
            guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
                await services.unpin(id)
                throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down")
            }
            if let firstReportSignal { firstReportSignals[id] = firstReportSignal }
        }
        #endif
        #if canImport(Darwin)
        if let services = openCodeServices, let root = spec.startup?.resumeSessionID,
           spec.startup?.harness == .opencode, OpenCodeConversationCompatibility.supports(openCodeRuntime?.version) {
            await services.expectTUIRoot(.init(session: root, directory: spec.workingDirectory), for: id)
            guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
                await services.expectTUIRoot(nil, for: id)
                if pinnedInstalled { await services.unpin(id) }
                firstReportSignals.removeValue(forKey: id)
                runtime.removeTerminal(id)
                throw CancellationError()
            }
        }
        #endif
        // A fresh credential belongs to this exact PTY lifetime. The launch
        // environment is the only copy; it is not persisted or inherited.
        let messagingLaunch = agentMessagingSocketURL.map {
            AgentMessagingLaunch(socketURL: $0, token: agentMessagingCredentials.issue(id))
        }
        let terminal: HostedTerminal
        do { terminal = try HostedTerminal(spec: spec, appearance: appearance, id: id, runtime: runtime, routes: routes,
                                          resolvedStartup: resolvedStartup, openCodeRuntime: openCodeRuntime, startupArguments: startupArguments,
                                          launchHook: launchHook, monitorSession: monitorSession, onOpenCodeReport: report,
                                          onOpenCodeMonitoringLost: lost, baseEnvironment: baseEnvironment, control: control, controlRoutes: controlRoutes,
                                          claudeOrchestration: claudeOrchestration,
                                          agentMessaging: messagingLaunch,
                                          agentMessagingSkill: messagingLaunch == nil ? nil : agentMessagingSkillURL) }
        catch {
            agentMessagingCredentials.revoke(id)
            runtime.removeTerminal(id)
            firstReportSignals.removeValue(forKey: id)
            #if canImport(Darwin)
            await openCodeServices?.expectTUIRoot(nil, for: id)
            if pinnedInstalled { await openCodeServices?.unpin(id) }
            #endif
            throw error
        }
        let session = terminal.initialSession
        #if canImport(Darwin)
        if let services = openCodeServices { terminal.connectExecutionPublications(services.executionPublications, id: id) }
        #endif
        terminals[session.id] = terminal
        #if canImport(Darwin)
        terminal.setClaudePermissionObserver { [weak self] change, terminalID in
            Task { await self?.claudePermissionChanged(change, terminal: terminalID) }
        }
        #endif
        records[session.id] = session
        sourceStamps[session.id] = terminal.liveSourceEndState().stamp
        let changes = terminal.changes
        observations[session.id] = Task { [weak self] in
            for await _ in changes {
                guard !Task.isCancelled else { break }
                await self?.terminalRefreshBarrierForTesting?()
                await self?.refresh(session.id)
            }
        }
        changed()
        return session
    }

    public func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        try await createConversation(
            request, id: TerminalSessionID(), pinned: request.pinnedServiceGeneration)
    }

    struct PreparedConversation: Sendable {
        let hostRuntime: HostRuntime
        let runtime: OpenCodeRuntime
        let environment: [String: String]
        let snapshot: OpenCodeServiceSnapshot
        let launchContext: OpenCodeLaunchContext
    }

    /// Validation and capture only: no service reservation, lease or client exists yet.
    func prepareConversation(_ request: OpenCodeConversationRequest,
                             environment: [String: String]? = nil,
                             launchContext providedLaunchContext: OpenCodeLaunchContext? = nil,
                             agentChild: Bool = false) async throws -> PreparedConversation {
        #if canImport(Darwin)
        guard !stopped, !stoppingIfIdle else { throw TerminalHostError.launchFailed("Host has shut down") }
        guard openCodeServices != nil else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
        }
        let hostRuntime: HostRuntime
        do { hostRuntime = try runtime.get() }
        catch { throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue) }
        if let reference = request.configuration { try OpenCodeConfigurationFile.validate(path: reference.path) }
        try Self.validateConversationDirectory(request.workingDirectory)
        guard records.values.filter({ $0.process.isLive }).count + pendingLaunches < TerminalLimits.maxLiveTerminals else {
            throw TerminalHostError.tooManyTerminals
        }
        pendingLaunches += 1
        defer { pendingLaunches -= 1 }

        let shell = loginShell ?? TerminalLaunchSpec.loginShell(workingDirectory: request.workingDirectory).executable
        var executionEnvironment: [String: String]
        if let environment {
            // A saved recovery environment: apply the same rules as the PTY recovery
            // path so a saved absence is not replaced by the Host's inherited storage
            // selectors, and the selected configuration wins.
            executionEnvironment = HarnessLaunchEnvironment.conversation(
                base: baseEnvironment, saved: environment, configuration: request.configuration
            )
        } else if URL(fileURLWithPath: shell).lastPathComponent == "zsh" {
            do {
                let captured = try await loginEnvironmentCapture(shell, request.workingDirectory, .seconds(10))
                executionEnvironment = HarnessLaunchEnvironment.conversation(
                    base: captured, saved: nil, configuration: request.configuration
                )
            } catch {
                throw TerminalHostError.launchFailed("The OpenCode login environment could not be captured")
            }
        } else {
            executionEnvironment = HarnessLaunchEnvironment.conversation(
                base: baseEnvironment, saved: nil, configuration: request.configuration
            )
        }
        if !agentChild, let agentMessagingSkillURL {
            // Inject before the snapshot so the service key includes the stable
            // Host-owned skill path and concurrent terminals keep sharing a core.
            // Managed agent children are not peers and never receive the skill.
            OpenCodeAgentMessageConfiguration.injectSkill(
                path: agentMessagingSkillURL.path, into: &executionEnvironment)
        }
        guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
            throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down")
        }

        let locator = HarnessLocator(shell: shell, environment: executionEnvironment)
        let executable: URL
        do {
            executable = try await locator.executable(for: .opencode)
        } catch {
            await locator.shutdown()
            throw error
        }
        await locator.shutdown()
        guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
            throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down")
        }

        let runtime: OpenCodeRuntime
        do {
            runtime = try await withCheckedThrowingContinuation { continuation in
                // Keep blocking probe I/O off the cooperative pool; cancellation
                // still waits for the probe's owned-child cleanup before resuming.
                let worker = Thread {
                    do {
                        let runtime = try OpenCodeVersionProbe.read(executable: executable, environment: executionEnvironment,
                            workingDirectory: request.workingDirectory, until: .now + .seconds(2))
                        continuation.resume(returning: runtime)
                    } catch { continuation.resume(throwing: error) }
                }
                worker.name = "muxhaven-opencode-version-probe"
                worker.start()
            }
        }
        catch { throw TerminalHostError.launchFailed("OpenCode could not be identified") }
        guard OpenCodeConversationCompatibility.supports(runtime.version) else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
        }
        guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
            throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down")
        }

        let snapshot: OpenCodeServiceSnapshot
        do {
            snapshot = try captureOpenCodeService(runtime, executionEnvironment, request.workingDirectory)
        } catch {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.preparationFailed.rawValue)
        }

        var launchContext = providedLaunchContext ?? OpenCodeLaunchContext.capture(
            directory: request.workingDirectory, environment: executionEnvironment
        )
        launchContext.profile = runtime.profile
        launchContext.reportedVersion = runtime.version
        guard launchContext.isValid else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.preparationFailed.rawValue)
        }
        if let pinned = request.pinnedServiceGeneration {
            // Fail before a managed create records a durable allocation when the
            // caller's exact service generation has already drained or restarted.
            guard let service = await openCodeServices?.automationServiceRuntime(pinned),
                  service.version == runtime.version else {
                throw TerminalHostError.launchFailed(
                    OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
            }
            guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
                throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down")
            }
        }
        return PreparedConversation(hostRuntime: hostRuntime, runtime: runtime,
            environment: executionEnvironment, snapshot: snapshot, launchContext: launchContext)
        #else
        throw TerminalHostError.launchFailed("Conversation surfaces require macOS")
        #endif
    }

    func createConversation(_ request: OpenCodeConversationRequest, id: TerminalSessionID,
                            tabs: [HarnessSessionID] = [], selected: HarnessSessionID? = nil,
                            environment: [String: String]? = nil,
                            launchContext providedLaunchContext: OpenCodeLaunchContext? = nil,
                            pinned: UUID? = nil,
                            prepared: PreparedConversation? = nil,
                            agentChild: Bool = false,
                            freshAgentRoot: Bool = true) async throws -> TerminalSession {
        #if canImport(Darwin)
        if agentChild { agentChildTerminals.insert(id) }
        var installed = false
        defer { if agentChild && !installed { agentChildTerminals.remove(id) } }
        let preparation: PreparedConversation
        if let prepared { preparation = prepared }
        else {
            preparation = try await prepareConversation(request, environment: environment,
                launchContext: providedLaunchContext, agentChild: agentChild)
        }
        guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
            throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down")
        }
        guard let services = openCodeServices else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
        }
        guard records.values.filter({ $0.process.isLive }).count + pendingLaunches < TerminalLimits.maxLiveTerminals else {
            throw TerminalHostError.tooManyTerminals
        }
        pendingLaunches += 1
        defer { pendingLaunches -= 1 }
        let hostRuntime = preparation.hostRuntime, runtime = preparation.runtime
        let executionEnvironment = preparation.environment, snapshot = preparation.snapshot
        let launchContext = preparation.launchContext

        let surfaceID = UUID()
        let ticket = try await services.reserveConversation(
            terminalID: id, surfaceID: surfaceID, snapshot: snapshot, pinned: pinned,
            agentChild: agentChild, at: .now
        )
        do {
            let endpoint = try await services.bindConversation(ticket)
            let generationEvents = try await services.generationEvents(ticket)
            if let selected, generationEvents != nil {
                do { try await services.bindExecutionRoot(selected, ticket: ticket) }
                catch is CancellationError { throw CancellationError() }
                catch { throw TerminalHostError.launchFailed("The OpenCode conversation root could not be verified") }
            }
            let initialPresentation = try await services.takePresentation(ticket)
            guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
                throw TerminalHostError.launchFailed("Launch cancelled or Host has shut down")
            }
            _ = try hostRuntime.terminalDirectory(id)
            let variables = OpenCodeLoginEnvironment.sessionVariables(executionEnvironment)
            let queue = DispatchQueue(label: "muxhaven.opencode-conversation")
            let router = TerminalStatusRouter(
                queue: queue,
                session: monitorSession,
                onOpenCodeReport: { report in
                    services.observeValidated(terminalID: id, report: report, at: .now)
                },
                onOpenCodeMonitoringLost: { bridgeID in
                    // Mark the shared-service claim incomplete without ending the surface:
                    // the client owns its own reconnect path.
                    services.monitoringLost(terminalID: id, bridgeID: bridgeID)
                },
                onChange: { [weak self] in
                    guard let host = self else { return }
                    Task { await host.publishConversationRouterState(id) }
                }
            )
            var statusContext = launchContext
            statusContext.bridgeID = surfaceID
            queue.sync {
                let publications = services.executionPublications
                router.suppressBridgeResult = { [weak publications] report, turn, announcesOutcome in
                    publications?.suppress(.init(terminalID: id, bridgeID: report.bridgeID), report: report,
                                            turn: turn, announcesOutcome: announcesOutcome) == true
                }
                router.receive(.openCodeStartV2(context: statusContext), at: Date())
                router.setOpenCodeTabControl(bridgeID: surfaceID, available: true)
            }
            services.executionPublications.install(id) { [weak router] launch, result in
                queue.sync { router?.publishObservedResult(result, bridgeID: launch.bridgeID) ?? false }
            }

            let client = OpenCodeConversationClient(
                terminalID: id,
                surfaceID: surfaceID,
                version: runtime.version ?? "",
                directory: request.workingDirectory,
                variables: variables,
                transport: OpenCodeV2HTTPTransport(endpoint: endpoint, session: monitorSession),
                serviceTicket: ticket,
                generationEvents: generationEvents,
                initialPresentation: initialPresentation,
                messagingGate: agentMessagingGate,
                bindExecutionRoot: { root, fresh in try await services.bindExecutionRoot(root, ticket: ticket, fresh: fresh) },
                onReport: { report in
                    queue.async {
                        do {
                            let payload = try JSONEncoder().encode(report)
                            router.receive(payload, from: .openCodePlugin, at: Date())
                        } catch {
                            FileHandle.standardError.write(Data("MuxHaven: conversation status could not be encoded\n".utf8))
                        }
                    }
                },
                onLost: { [weak self] in
                    guard let host = self else { return }
                    Task { await host.conversationLost(id, surfaceID: surfaceID) }
                },
                onTabs: { [weak self] tabs, selected, stamp in
                    guard let host = self else { return }
                    Task { await host.conversationTabsChanged(id, surfaceID: surfaceID, tabs: tabs, selected: selected, stamp: stamp) }
                }
            )
            let surface = ConversationSurface(
                client: client, router: router, queue: queue, ticket: ticket,
                surfaceID: surfaceID,
                launchContext: launchContext, configuration: request.configuration,
                tabs: tabs, selected: selected
            )
            conversations[id] = surface
            do {
                try await client.start(tabs: tabs, selected: selected)
                if agentChild, freshAgentRoot {
                    let (root, stamp) = try await client.initializeAgentRoot()
                    conversationTabsChanged(id, surfaceID: surfaceID, tabs: [root], selected: root, stamp: stamp)
                }
            } catch {
                await client.stop()
                queue.sync { router.terminalEnded() }
                // A loss may already have removed and released this exact provisional
                // surface. Never remove another surface that reused this ID.
                if conversations[id]?.surfaceID == surfaceID {
                    conversations.removeValue(forKey: id)
                }
                do { try await services.release(ticket) } catch {
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedCleanupUnconfirmed.rawValue)
                }
                if case OpenCodeConversationClientError.unsupportedVersion = error {
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
                }
                // Option loading is presentation-only and may absorb a cancellation;
                // never turn that into a launched running record.
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                throw TerminalHostError.launchFailed("The OpenCode conversation could not start")
            }
            guard !stopped, !stoppingIfIdle, !Task.isCancelled else {
                await client.stop()
                queue.sync { router.terminalEnded() }
                if conversations[id]?.surfaceID == surfaceID {
                    conversations.removeValue(forKey: id)
                }
                do { try await services.release(ticket) } catch {
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedCleanupUnconfirmed.rawValue)
                }
                if Task.isCancelled { throw CancellationError() }
                throw TerminalHostError.launchFailed("Host has shut down")
            }
            // The startup must still own this exact provisional surface. A loss during
            // a suspension has already stopped and released it; publishing the stale
            // local handle would resurrect a record with no attachable client or lease.
            guard let current = conversations[id], current.surfaceID == surfaceID else {
                if Task.isCancelled { throw CancellationError() }
                throw TerminalHostError.launchFailed("The OpenCode conversation could not start")
            }
            let status = queue.sync { (router.activity, router.nativeTabs, router.tabAttention) }
            var session = TerminalSession(
                id: id, title: "OpenCode", workingDirectory: request.workingDirectory,
                harness: .opencode, activity: status.0, process: .running,
                openCodeConfiguration: request.configuration, metadata: request.metadata,
                openCodeResume: current.selected.map { resumeContext(current, selected: $0) },
                surface: .conversation,
                openCodeConversationTabs: current.tabs,
                openCodeConversationSelected: current.selected
            )
            session.openCodeNativeTabs = status.1
            session.openCodeAttention = status.2
            records[id] = session
            installed = true
            changed()
            return session
        } catch {
            if !installed {
                do { try await services.release(ticket) } catch {
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedCleanupUnconfirmed.rawValue)
                }
            }
            throw error
        }
        #else
        throw TerminalHostError.launchFailed("Conversation surfaces require macOS")
        #endif
    }

    /// Waits for the pinned replacement's first accepted bridge report. The signal is
    /// consumed even on timeout or cancellation; the caller owns provisional cleanup.
    func waitForOpenCodeReport(_ id: TerminalSessionID, timeout: Duration) async throws {
        guard let signal = firstReportSignals[id] else { throw HostFailureDiagnostics.notRunning("waitForOpenCodeReport.signalMissing", terminal: id) }
        defer {
            signal.reset(id)
            firstReportSignals.removeValue(forKey: id)
        }
        try await signal.wait(id, until: ContinuousClock.now + timeout)
    }

    func waitForOpenCodeSelection(_ id: TerminalSessionID, selected: HarnessSessionID,
                                  timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            if let session = terminals[id]?.snapshot(),
               session.activity?.status.boundSession == selected,
               session.activity?.status.monitoring == .live {
                return
            }
            guard ContinuousClock.now < deadline else {
                throw TerminalHostError.launchFailed("The OpenCode TUI did not bind the selected session")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func surfaceResultSession(_ id: TerminalSessionID) -> HarnessSessionID? {
        surfaceHistory(id)?.lastTurnResult?.session
    }

    /// Tab commands need the bridge control peer and a complete native snapshot.
    func waitForOpenCodeTabControl(_ id: TerminalSessionID, timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            if let state = terminals[id]?.currentNativeTabs(),
               state.snapshot.complete, state.controlsAvailable {
                return
            }
            guard ContinuousClock.now < deadline else {
                throw TerminalHostError.launchFailed("The OpenCode TUI tab controls were not ready")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func openCodeTabs(_ id: TerminalSessionID) throws -> OpenCodeNativeTabsState? {
        try terminal(id).currentNativeTabs()
    }

    func performSystemTabOperation(_ id: TerminalSessionID, bridgeID: UUID,
                                   layoutGeneration: UInt64,
                                   operation: OpenCodeTabOperation) async throws {
        do {
            try await terminal(id).performSystemTabOperation(
                bridgeID: bridgeID, layoutGeneration: layoutGeneration, operation: operation
            )
        } catch let error as OpenCodeTabError {
            throw TerminalHostError.openCodeTabs(error)
        }
    }

    var baseCLIConfiguration: String? {
        baseEnvironment["OPENCODE_CLI_CONFIG_CONTENT"]
    }

    func openCodeLaunchContext(_ id: TerminalSessionID) -> OpenCodeLaunchContext? {
        if let surface = conversations[id] { return surface.launchContext }
        return terminals[id]?.currentOpenCodeLaunchContext()
    }

    func openCodeConversationReady(_ id: TerminalSessionID, selected: HarnessSessionID?,
                                   timeout: Duration = .seconds(15)) async -> Bool {
        guard let surface = conversations[id] else { return false }
        return await surface.client.waitUntilReadyForSwitch(selected: selected, timeout: timeout)
    }

    func conversationSourceEndLiveState(_ id: TerminalSessionID) async throws -> HostSourceEndLiveState {
        guard let surface = conversations[id], !surface.callbacksClosed, let record = records[id] else {
            throw SourceEndAdmissionFailure(issue: .staleReview)
        }
        let context = await surface.client.sourceContext()
        guard conversations[id]?.surfaceID == surface.surfaceID, conversations[id]?.callbacksClosed == false else {
            throw SourceEndAdmissionFailure(issue: .staleReview)
        }
        var session = record
        session.openCodeConversationTabs = context.tabs
        session.openCodeConversationSelected = context.selected
        if let selected = context.selected { session.openCodeResume = resumeContext(surface, selected: selected) }
        return HostSourceEndLiveState(session: session, stamp: context.stamp, processEndObserved: false)
    }

    func beginConversationContextPublication(_ identity: HostSourceEndAdmission.Identity,
                                              expectedStamp: UInt64) async throws -> HostSourceEndCommitment {
        guard let surface = conversations[identity.terminalID], !surface.callbacksClosed else {
            throw SourceEndAdmissionFailure(issue: .staleReview)
        }
        let commitment = try await surface.client.beginContextPublication(identity, expectedStamp: expectedStamp)
        guard conversations[identity.terminalID]?.surfaceID == surface.surfaceID,
              conversations[identity.terminalID]?.callbacksClosed == false, !stopped else {
            await surface.client.finishContextPublication(identity)
            throw SourceEndAdmissionFailure(issue: .staleReview)
        }
        return commitment
    }

    func finishConversationContextPublication(_ identity: HostSourceEndAdmission.Identity) async {
        await conversations[identity.terminalID]?.client.finishContextPublication(identity)
    }

    func conversationServiceTicket(_ id: TerminalSessionID) async throws -> OpenCodeServiceTicket {
        guard let surface = conversations[id], !surface.callbacksClosed else { throw HostLifecycleIssue.sourceEndUnconfirmed }
        #if canImport(Darwin)
        guard let services = openCodeServices else { throw HostLifecycleIssue.sourceEndUnconfirmed }
        try await services.assertConversationCommitment(surface.ticket)
        guard conversations[id]?.surfaceID == surface.surfaceID, conversations[id]?.callbacksClosed == false else {
            throw HostLifecycleIssue.sourceEndUnconfirmed
        }
        return surface.ticket
        #else
        throw HostLifecycleIssue.sourceEndUnconfirmed
        #endif
    }

    /// The Persistent owner must journal this exact identity before calling.
    /// This seam does not create a PTY end observation or durable cleanup intent.
    func stopConversation(_ identity: HostConversationStopIdentity,
                          commitment: HostSourceEndCommitment? = nil) async throws -> HostConversationStopReceipt {
        let id = identity.terminal.terminalID
        if let previous = conversationStopOperations[id] {
            guard previous.identity == identity else { throw HostLifecycleIssue.wrongOwner }
            return try await previous.task.value
        }
        guard let surface = conversations[id], surface.ticket == identity.ticket,
              surface.surfaceID == identity.ticket.launch.bridgeID,
              identity.terminal.host.generation == identity.ticket.hostGeneration else {
            throw HostLifecycleIssue.wrongOwner
        }
        #if canImport(Darwin)
        guard let services = openCodeServices else { throw HostLifecycleIssue.sourceEndUnconfirmed }
        let task = Task {
            try await services.assertConversationCommitment(surface.ticket)
            guard conversations[id]?.surfaceID == surface.surfaceID, conversations[id]?.callbacksClosed == false else {
                throw HostLifecycleIssue.sourceEndUnconfirmed
            }
            conversations[id]?.callbacksClosed = true
            let receipt: HostConversationStopReceipt
            do { receipt = try await surface.client.stop(acknowledging: identity, commitment: commitment) }
            catch {
                if !(await surface.client.actionAdmissionClosed), conversations[id]?.surfaceID == surface.surfaceID {
                    conversations[id]?.callbacksClosed = false
                }
                throw error
            }
            // All queued router work precedes this fence. Local callbacks also
            // check callbacksClosed, so a delayed actor hop cannot revive state.
            surface.queue.sync { surface.router.terminalEnded() }
            try await services.releaseConversation(receipt, commitment: commitment)
            guard conversations[id]?.surfaceID == surface.surfaceID else { throw HostLifecycleIssue.sourceEndUnconfirmed }
            conversations.removeValue(forKey: id)
            await services.unpin(id)
            if var record = records[id] {
                record.process = .exited(code: nil)
                if var activity = record.activity { activity.ended = true; record.activity = activity }
                received(record)
            }
            return receipt
        }
        conversationStopOperations[id] = ConversationStopOperation(identity: identity, task: task)
        do { return try await task.value }
        catch {
            // No effect was submitted if admission stayed open. Permit a fresh
            // reviewed operation; uncertain effects retain their original task.
            if conversations[id]?.surfaceID == surface.surfaceID, conversations[id]?.callbacksClosed == false,
               conversationStopOperations[id]?.identity == identity {
                conversationStopOperations.removeValue(forKey: id)
            }
            throw error
        }
        #else
        throw HostLifecycleIssue.sourceEndUnconfirmed
        #endif
    }

    /// Carries the record's verified result history into the exact provisional lifetime
    /// on the same pinned generation, under the replacement owner's queue, before the
    /// catalogue commit. `nothingToAdopt` means the source has no result yet.
    func adoptSurfaceHistory(from sourceID: TerminalSessionID, into replacementID: TerminalSessionID,
                             generation: UUID, selected: HarnessSessionID?) async -> SurfaceHistoryAdoption {
        guard let sourceHistory = surfaceHistory(sourceID) else { return .rejected }
        guard let result = sourceHistory.lastTurnResult else { return .nothingToAdopt }
        // A result belongs to its own session. Switching a different tab must not
        // reject the switch or transplant an unrelated result onto the new surface.
        if result.session != selected { return .nothingToAdopt }
        #if canImport(Darwin)
        guard let services = openCodeServices,
              await services.generation(for: sourceID) == generation,
              await services.generation(for: replacementID) == generation else { return .rejected }
        #else
        _ = generation
        #endif
        if let terminal = terminals[replacementID] {
            return terminal.adoptSurfaceHistory(sourceHistory) ? .adopted : .rejected
        }
        if let surface = conversations[replacementID] {
            let adopted = surface.queue.sync {
                surface.router.adoptSurfaceHistory(sourceHistory)
            }
            guard adopted else { return .rejected }
            // Publish the owner-confirmed status before the catalogue commit reads it.
            let status = surface.queue.sync {
                (surface.router.activity, surface.router.nativeTabs, surface.router.tabAttention)
            }
            if var record = records[replacementID] {
                record.activity = status.0
                record.openCodeNativeTabs = status.1
                record.openCodeAttention = status.2
                record.lastActivityAt = Date()
                records[replacementID] = record
                received(record)
            }
            return .adopted
        }
        return .rejected
    }

    private func surfaceHistory(_ id: TerminalSessionID) -> SurfaceStatusHistory? {
        if let terminal = terminals[id] { return terminal.surfaceHistory() }
        if let surface = conversations[id] {
            return surface.queue.sync { surface.router.surfaceHistory() }
        }
        return nil
    }

    func serviceGeneration(_ id: TerminalSessionID) async -> UUID? {
        #if canImport(Darwin)
        return await openCodeServices?.generation(for: id)
        #else
        return nil
        #endif
    }

    /// Protects the source root while the switch stages execution handoff. The
    /// caller also reserves the replacement's intended root once it is known.
    @discardableResult
    func stageExecutionSwitch(_ operation: UUID, source: TerminalSessionID,
                              replacement: TerminalSessionID) async -> Bool {
        #if canImport(Darwin)
        guard !stopped, executionSwitches[operation] == nil else { return false }
        agentMessagingGate.beginResolution(operation)
        var staged = false
        defer {
            if !staged { agentMessagingGate.endOwnership(operation) }
        }
        guard let services = openCodeServices, let ticket = await services.boundTicket(for: source) else { return true }
        agentMessagingGate.beginResolution(operation, generation: ticket.serviceGeneration)
        let events = try? await services.generationEvents(ticket)
        let bound = await events?.boundRoot(ticket)
        let session = surfaceSession(source)
        var roots = Set<HarnessSessionID>()
        if let bound { roots.insert(bound.session) }
        if session?.surface == .conversation,
           let selected = session?.openCodeConversationSelected ?? session?.openCodeResume?.sessionID {
            roots.insert(selected)
        }
        if case .session(let selected) = session?.openCodeNativeTabs?.snapshot.route { roots.insert(selected) }
        guard agentMessagingGate.resolve(operation, generation: ticket.serviceGeneration, sessions: roots) else { return false }
        if let events, bound != nil {
            guard await events.stage(operation, source: ticket, replacement: replacement) else { return false }
            executionSwitches[operation] = ExecutionSwitch(events: events, ticket: ticket)
        }
        staged = true
        return true
        #else
        return false
        #endif
    }

    func reserveSwitchRoot(_ root: HarnessSessionID, generation: UUID, operation: UUID) -> Bool {
        !stopped && agentMessagingGate.include(root, generation: generation, in: operation)
    }

    nonisolated func endSwitchMessagingReservation(_ operation: UUID) {
        agentMessagingGate.endOwnership(operation)
    }

    func settleExecutionSwitch(_ operation: UUID, recipient: TerminalSessionID?) async {
        #if canImport(Darwin)
        guard let execution = executionSwitches.removeValue(forKey: operation) else { return }
        let target: OpenCodeServiceTicket?
        if let recipient, surfaceSession(recipient)?.process.isLive == true {
            target = await openCodeServices?.boundTicket(for: recipient)
        } else { target = nil }
        let services = openCodeServices
        await execution.events.settle(operation, source: execution.ticket, target: target) { ticket in
            await services?.boundTicket(for: ticket.launch.terminalID) == ticket
        }
        if let recipient, conversations[recipient] != nil {
            publishConversationRouterState(recipient)
        } else if let recipient, let terminal = terminals[recipient] {
            received(terminal.snapshot())
        }
        #endif
    }

    /// The live terminal queue snapshot, not the publication-lagged catalogue copy.
    func surfaceSession(_ id: TerminalSessionID) -> TerminalSession? {
        terminals[id]?.snapshot() ?? records[id]
    }

    func unpin(_ id: TerminalSessionID) async {
        #if canImport(Darwin)
        await openCodeServices?.unpin(id)
        #endif
    }

    /// Releases the broker reservation and lease, then terminates the PTY without
    /// entering the End path. A late client-exit callback therefore cannot interrupt
    /// the healthy core.
    public func retire(_ id: TerminalSessionID) async throws {
        let terminal = try terminal(id)
        var cleanupFailure: (any Error)?
        #if canImport(Darwin)
        do { try await openCodeBroker?.retire(terminalID: id) }
        catch { cleanupFailure = error }
        #endif
        try terminal.terminate()
        received(terminal.snapshot())
        await unpin(id)
        if cleanupFailure != nil {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedCleanupUnconfirmed.rawValue)
        }
    }

    func waitForRetiredPTY(_ id: TerminalSessionID) async throws -> HostSourceEndLiveState {
        for _ in 0..<90 {
            let state = try sourceEndLiveState(id)
            if state.processEndObserved, case .exited = state.session.process { return state }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw HostLifecycleIssue.sourceEndUnconfirmed
    }

    /// Text-only bracketed paste. Embedded escape and control injection is removed so
    /// the draft cannot close the paste or drive the TUI as terminal controls.
    public func pasteDraft(_ text: String, into id: TerminalSessionID) throws {
        guard !text.isEmpty else { return }
        var sanitized = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.value == 0x09 || scalar.value == 0x0A { sanitized.append(scalar); continue }
            if scalar.value >= 0x20 && !(0x7F...0x9F).contains(scalar.value) { sanitized.append(scalar) }
        }
        guard !sanitized.isEmpty else { return }
        let bytes = Array("\u{1B}[200~".utf8) + Array(String(sanitized).utf8) + Array("\u{1B}[201~".utf8)
        try terminal(id).pasteInput(bytes)
    }

    public func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        guard !stopped, !retirementGate else { throw TerminalHostError.stillRunning }
        guard let surface = conversations[id] else { throw HostFailureDiagnostics.notRunning("attachConversation.surfaceMissing", terminal: id) }
        guard !surface.callbacksClosed else { throw TerminalHostError.notRunning }
        let acquisition = UUID()
        agentMessagingGate.beginResolution(acquisition, generation: surface.ticket.serviceGeneration)
        defer { agentMessagingGate.endOwnership(acquisition) }
        pendingAttachments += 1
        defer { pendingAttachments -= 1 }
        await conversationAcquisitionBarrierForTesting?()
        let attachment = try await surface.client.attach(resolving: acquisition)
        guard !stopped, !retirementGate, conversations[id]?.surfaceID == surface.surfaceID,
              conversations[id]?.callbacksClosed == false else {
            await surface.client.detach(attachment.id)
            throw TerminalHostError.stillRunning
        }
        return attachment
    }

    public func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID,
                                          requestSequence: UInt64, action: OpenCodeConversationAction) async throws {
        try await performConversationAction(id, attachmentID: attachmentID, requestSequence: requestSequence,
                                            action: action, admitSend: nil)
    }

    func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID, requestSequence: UInt64,
                                   action: OpenCodeConversationAction,
                                   admitSend: (@Sendable () throws -> Void)?) async throws {
        guard let surface = conversations[id] else { throw HostFailureDiagnostics.notRunning("conversationAction.surfaceMissing", terminal: id, attachment: attachmentID) }
        if admitSend != nil, surface.callbacksClosed { throw TerminalHostError.notRunning }
        try await surface.client.perform(action, requestSequence: requestSequence, attachmentID: attachmentID,
                                         admitSend: admitSend)
    }

    /// A credential-scoped caller with no UI attachment. `authorize` belongs to the
    /// owning Host's takeover admission. For permission/form replies the client invokes it
    /// only after the live provider read, then rechecks the exact request and ownership
    /// state once more before dispatch. The UI action path above is intentionally
    /// unchanged and keeps its existing `allowAlways` behavior.
    public func performAgentAction(
        _ action: OpenCodeConversationAction,
        for terminalID: TerminalSessionID,
        operationID: UUID,
        requiredRoot: HarnessSessionID? = nil,
        requiredPermission: OpenCodeAttentionKey? = nil,
        authorize: @escaping @Sendable () async throws -> Void
    ) async throws -> OpenCodeAgentActionResult {
        guard !stopped, !retirementGate else { throw TerminalHostError.stillRunning }
        guard let surface = conversations[terminalID], !surface.callbacksClosed else {
            throw HostFailureDiagnostics.notRunning("conversationAgentAction.surfaceMissing", terminal: terminalID)
        }
        if let existing = agentActions[operationID] {
            guard existing.terminalID == terminalID, existing.action == action,
                  existing.requiredRoot == requiredRoot,
                  existing.requiredPermission == requiredPermission else {
                throw OpenCodeAgentActionError.operationMismatch
            }
            guard let outcome = existing.outcome else {
                throw OpenCodeAgentActionError.operationInFlight
            }
            switch outcome {
            case .applied(let result): return result
            case .failed(let error): throw error
            }
        }
        agentActions[operationID] = AgentActionLedger(
            terminalID: terminalID, action: action,
            requiredRoot: requiredRoot, requiredPermission: requiredPermission, outcome: nil
        )
        agentActionOrder.append(operationID)
        trimAgentActionLedger()
        do {
            let result = try await surface.client.performAgentAction(
                action, requiredRoot: requiredRoot, requiredPermission: requiredPermission, authorize: authorize)
            agentActions[operationID]?.outcome = .applied(result)
            return result
        } catch {
            agentActions[operationID]?.outcome = .failed(error)
            throw error
        }
    }

    /// Bounds replay state without evicting an operation that is still awaiting its
    /// provider boundary. In-flight records are few and leave as soon as they settle.
    private func trimAgentActionLedger() {
        while agentActionOrder.count > 64 {
            guard let index = agentActionOrder.firstIndex(where: { agentActions[$0]?.outcome != nil }) else {
                return
            }
            let expired = agentActionOrder.remove(at: index)
            agentActions[expired] = nil
        }
    }

    public func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID,
                                       messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        guard let surface = conversations[id] else { throw HostFailureDiagnostics.notRunning("conversationToolDetail.surfaceMissing", terminal: id) }
        return try await surface.client.toolDetail(session, messageID: messageID, toolID: toolID)
    }

    public func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws {
        guard let surface = conversations[id] else { throw HostFailureDiagnostics.notRunning("loadOlderConversation.surfaceMissing", terminal: id) }
        try await surface.client.loadOlder(session)
    }

    public func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] {
        guard let surface = conversations[id] else { throw HostFailureDiagnostics.notRunning("conversationFiles.surfaceMissing", terminal: id) }
        return try await surface.client.findFiles(query: query)
    }

    public func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        #if canImport(Darwin)
        return await openCodeAutomation(request, hostID: processGeneration,
                                        hostGeneration: processGeneration)
        #else
        return .failure(.unsupportedHost)
        #endif
    }

    #if canImport(Darwin)
    /// The owner-facing entry point. `hostID` is supplied by the persistent
    /// catalogue wrapper; standalone Local use keeps the process generation as a
    /// private placeholder host identity.
    func openCodeAutomation(_ request: OpenCodeAutomationRequest, hostID: UUID,
                            hostGeneration: UUID) async -> OpenCodeAutomationResponse {
        guard !stopped else { return .failure(.cancelled) }
        guard let services = openCodeServices else { return .failure(.unsupportedHost) }
        switch request {
        case .catalogue(let scope):
            return await automationCatalogue(scope, services: services, hostID: hostID,
                                             hostGeneration: hostGeneration)
        case .item(let reference):
            guard let service = await automationService(reference.service, hostID: hostID,
                                                        hostGeneration: hostGeneration,
                                                        services: services),
                  let workflow = await automationWorkflow(service: service, services: services) else {
                return .failure(.staleService)
            }
            return await enrichAutomationResponse(await workflow.item(reference),
                                                  service: service, services: services)
        case .create(let create):
            guard let service = await automationService(create.service, hostID: hostID,
                                                        hostGeneration: hostGeneration,
                                                        services: services),
                  let workflow = await automationWorkflow(service: service, services: services) else {
                return .failure(.staleService)
            }
            return await enrichAutomationResponse(await workflow.create(create),
                                                  service: service, services: services)
        case .pause(let reference), .resume(let reference), .delete(let reference):
            guard let service = await automationService(reference.service, hostID: hostID,
                                                        hostGeneration: hostGeneration,
                                                        services: services),
                  let workflow = await automationWorkflow(service: service, services: services) else {
                return .failure(.staleService)
            }
            let response: OpenCodeAutomationResponse
            switch request {
            case .pause: response = await workflow.pause(reference)
            case .resume: response = await workflow.resume(reference)
            default: response = await workflow.delete(reference)
            }
            return await enrichAutomationResponse(response, service: service, services: services)
        case .replace(let replacement):
            guard let service = await automationService(replacement.original.service,
                                                        hostID: hostID,
                                                        hostGeneration: hostGeneration,
                                                        services: services),
                  let workflow = await automationWorkflow(service: service, services: services) else {
                return .failure(.staleService)
            }
            return await enrichAutomationResponse(await workflow.replace(replacement),
                                                  service: service, services: services)
        case .reconcile(let reconcile):
            guard let service = await automationService(reconcile.original.service,
                                                        hostID: hostID,
                                                        hostGeneration: hostGeneration,
                                                        services: services),
                  await automationService(reconcile.replacement.service, hostID: hostID,
                                          hostGeneration: hostGeneration,
                                          services: services) != nil,
                  let workflow = await automationWorkflow(service: service, services: services) else {
                return .failure(.staleService)
            }
            return await enrichAutomationResponse(await workflow.reconcile(reconcile),
                                                  service: service, services: services)
        }
    }

    private func automationCatalogue(_ scope: OpenCodeAutomationScope,
                                     services: OpenCodeServiceRegistry,
                                     hostID: UUID,
                                     hostGeneration: UUID) async -> OpenCodeAutomationResponse {
        let runtimes = await services.automationServiceRuntimes()
        var sections: [OpenCodeAutomationServiceSection] = []
        for runtime in runtimes {
            let service = OpenCodeAutomationService(
                hostID: hostID, hostGeneration: hostGeneration,
                serviceGeneration: runtime.generation, version: runtime.version,
                serverDirectory: runtime.workingDirectory)
            let workflow = automationWorkflow(service: service, runtime: runtime, services: services)
            let section = await workflow.catalogue(scope: scope)
            sections.append(await enrichAutomationSection(
                section, service: service, scope: scope, services: services))
        }
        let host = OpenCodeAutomationHost(hostID: hostID, hostGeneration: hostGeneration)
        return .catalogue(.init(
            scope: scope, hosts: [.init(host: host, supported: true)],
            services: sections, observedAt: Date()))
    }

    private func automationService(_ requested: OpenCodeAutomationService,
                                   hostID: UUID,
                                   hostGeneration: UUID,
                                   services: OpenCodeServiceRegistry) async -> OpenCodeAutomationService? {
        guard requested.hostID == hostID, requested.hostGeneration == hostGeneration,
              let runtime = await services.automationServiceRuntime(requested.serviceGeneration),
              runtime.version == requested.version else { return nil }
        return OpenCodeAutomationService(
            hostID: hostID, hostGeneration: hostGeneration,
            serviceGeneration: runtime.generation, version: runtime.version,
            serverDirectory: runtime.workingDirectory)
    }

    private func automationWorkflow(
        service: OpenCodeAutomationService,
        runtime: OpenCodeAutomationServiceRuntime,
        services: OpenCodeServiceRegistry
    ) -> OpenCodeAutomationWorkflow {
        let transport = OpenCodeAutomationHTTPClient(
            endpoint: runtime.endpoint, session: monitorSession)
        return OpenCodeAutomationWorkflow(
            service: service, transport: transport,
            isCurrent: { await services.isAutomationServiceCurrent(service.serviceGeneration) },
            validateScope: { [weak self] creator, directory, requireFolderMatch in
                guard let self else {
                    return OpenCodeAutomationScopeValidation(directory: directory,
                                                             failure: .unavailable)
                }
                return await self.validateAutomationScope(
                    creator: creator, directory: directory,
                    requireFolderMatch: requireFolderMatch,
                    service: service, services: services)
            })
    }

    private func automationWorkflow(
        service: OpenCodeAutomationService,
        services: OpenCodeServiceRegistry
    ) async -> OpenCodeAutomationWorkflow? {
        guard let runtime = await services.automationServiceRuntime(service.serviceGeneration),
              runtime.version == service.version else { return nil }
        return automationWorkflow(service: service, runtime: runtime, services: services)
    }

    private func validateAutomationScope(
        creator: HarnessSessionID?, directory: String?,
        requireFolderMatch: Bool,
        service: OpenCodeAutomationService,
        services: OpenCodeServiceRegistry
    ) async -> OpenCodeAutomationScopeValidation {
        let root = if let creator {
            await services.automationRoot(
                serviceGeneration: service.serviceGeneration, session: creator)
        } else {
            nil as OpenCodeAutomationJumpTarget?
        }
        return Self.resolveAutomationScope(
            creator: creator, directory: directory,
            managedRoot: root, requireFolderMatch: requireFolderMatch)
    }

    /// The provider lets a creator session override a body directory. A managed
    /// creator therefore supplies the directory. Creation ignores a supplied
    /// folder (the editor may show the service folder); replacement requires the
    /// row's exact folder so an edit cannot silently move the automation. Without
    /// a creator, an absolute folder is required.
    static func resolveAutomationScope(
        creator: HarnessSessionID?, directory: String?,
        managedRoot: OpenCodeAutomationJumpTarget?,
        requireFolderMatch: Bool
    ) -> OpenCodeAutomationScopeValidation {
        if creator != nil {
            guard let managedRoot else {
                return .init(directory: directory, failure: .unsupportedAuthoring(.creatorScope))
            }
            if requireFolderMatch, let directory,
               canonicalAutomationDirectory(directory)
                != canonicalAutomationDirectory(managedRoot.directory) {
                return .init(directory: nil, failure: .unsupportedAuthoring(.creatorScope))
            }
            return .init(directory: managedRoot.directory)
        }
        guard let directory = directory.flatMap(canonicalAutomationDirectory) else {
            return .init(directory: nil, failure: .unsupportedAuthoring(.invalidDirectory))
        }
        return .init(directory: directory)
    }

    private static func canonicalAutomationDirectory(_ value: String) -> String? {
        guard value.hasPrefix("/"), !value.utf8.contains(0), value.utf8.count <= 8_192 else {
            return nil
        }
        return URL(fileURLWithPath: value).standardizedFileURL.path
    }

    private func enrichAutomationSection(
        _ section: OpenCodeAutomationServiceSection,
        service: OpenCodeAutomationService,
        scope: OpenCodeAutomationScope,
        services: OpenCodeServiceRegistry
    ) async -> OpenCodeAutomationServiceSection {
        if let barrier = automationSectionEnrichmentBarrierForTesting { await barrier() }
        var rows: [OpenCodeAutomationRow] = []
        for row in section.rows {
            rows.append(await enrichAutomationRow(row, service: service, services: services))
        }
        // Creator choices are part of the same observation as the rows, so the
        // snapshot follows every row await. Taking them earlier could preserve a
        // lease or root that was released or moved while the rows resolved.
        let creators = if section.availability == .enabled, section.failure == nil {
            await services.automationCreatorCandidates(
                serviceGeneration: service.serviceGeneration)
        } else {
            [] as [OpenCodeAutomationJumpTarget]
        }
        return .init(service: service, availability: section.availability,
                     automationCommandAvailable: section.automationCommandAvailable,
                     rows: rows, failure: section.failure,
                     creators: automationCreatorJumps(
                        in: section, scope: scope, candidates: creators))
    }

    /// Creator choices are Host-proven live local managed roots in an enabled,
    /// otherwise successful section. A directory scope is normalized and matched
    /// exactly; `.all` keeps every service-scoped candidate. Row availability
    /// never suppresses a creator, so a zero-row service remains authorable.
    func automationCreatorJumps(
        in section: OpenCodeAutomationServiceSection,
        scope: OpenCodeAutomationScope,
        candidates: [OpenCodeAutomationJumpTarget]
    ) -> [OpenCodeAutomationJump] {
        guard section.availability == .enabled, section.failure == nil else { return [] }
        let directory = scope.directory.flatMap(Self.canonicalAutomationDirectory)
        guard scope.directory == nil || directory != nil else { return [] }
        return candidates.compactMap { target in
            if let directory, target.directory != directory { return nil }
            guard agentMessagingSession(target.terminalID)?.process.isLive == true else {
                return nil
            }
            return OpenCodeAutomationJump(
                serviceGeneration: section.service.serviceGeneration,
                terminalID: target.terminalID, session: target.session,
                directory: target.directory)
        }
    }

    private func enrichAutomationResponse(
        _ response: OpenCodeAutomationResponse,
        service: OpenCodeAutomationService,
        services: OpenCodeServiceRegistry
    ) async -> OpenCodeAutomationResponse {
        switch response {
        case .item(let row):
            return .item(await enrichAutomationRow(row, service: service, services: services))
        case .mutation(let result):
            let row = if let value = result.row {
                await enrichAutomationRow(value, service: service, services: services)
            } else {
                nil as OpenCodeAutomationRow?
            }
            return .mutation(.init(service: result.service,
                                   automationID: result.automationID,
                                   row: row, outcome: result.outcome))
        case .replacement(let result):
            let replacementRow = if let value = result.replacementRow {
                await enrichAutomationRow(value, service: service, services: services)
            } else {
                nil as OpenCodeAutomationRow?
            }
            let originalState = await enrichAutomationState(
                result.originalState, service: service, services: services)
            let replacementState = if let value = result.replacementState {
                await enrichAutomationState(value, service: service, services: services)
            } else {
                nil as OpenCodeAutomationObservedState?
            }
            return .replacement(.init(
                original: result.original, replacement: result.replacement,
                replacementRow: replacementRow, outcome: result.outcome,
                originalState: originalState, replacementState: replacementState))
        case .catalogue, .failure:
            return response
        }
    }

    private func enrichAutomationState(
        _ state: OpenCodeAutomationObservedState,
        service: OpenCodeAutomationService,
        services: OpenCodeServiceRegistry
    ) async -> OpenCodeAutomationObservedState {
        guard case .present(let row) = state else { return state }
        return .present(await enrichAutomationRow(row, service: service, services: services))
    }

    private func enrichAutomationRow(
        _ row: OpenCodeAutomationRow,
        service: OpenCodeAutomationService,
        services: OpenCodeServiceRegistry
    ) async -> OpenCodeAutomationRow {
        var row = row
        row.creatorJump = await automationJump(
            for: row.creator, directory: row.directory,
            service: service, services: services)
        row.recipientJump = await automationJump(
            for: row.recipient, directory: row.directory,
            service: service, services: services)
        return row
    }

    private func automationJump(
        for session: HarnessSessionID?,
        directory: String,
        service: OpenCodeAutomationService,
        services: OpenCodeServiceRegistry
    ) async -> OpenCodeAutomationJump? {
        guard let session,
              let target = await services.automationJump(
                serviceGeneration: service.serviceGeneration,
                session: session, directory: directory),
              agentMessagingSession(target.terminalID)?.process.isLive == true else { return nil }
        return .init(serviceGeneration: service.serviceGeneration,
                     terminalID: target.terminalID, session: target.session,
                     directory: target.directory)
    }
    #endif

    private func publishConversationRouterState(_ id: TerminalSessionID) {
        guard let surface = conversations[id], !surface.callbacksClosed else { return }
        let status = surface.queue.sync {
            (surface.router.activity, surface.router.nativeTabs, surface.router.tabAttention)
        }
        conversationStatusChanged(id, surfaceID: surface.surfaceID,
                                  activity: status.0, tabs: status.1, attention: status.2)
    }

    private func conversationStatusChanged(_ id: TerminalSessionID, surfaceID: UUID,
                                           activity: HarnessActivity?,
                                           tabs: OpenCodeNativeTabsState?,
                                           attention: OpenCodeAttentionState?) {
        // Fence to the exact surface generation: a late callback from a removed or
        // replaced surface can never revive an ended record.
        guard conversations[id]?.surfaceID == surfaceID, conversations[id]?.callbacksClosed == false,
              var record = records[id] else { return }
        record.activity = activity
        record.openCodeNativeTabs = tabs
        record.openCodeAttention = attention
        record.lastActivityAt = Date()
        received(record)
    }

    private func conversationTabsChanged(_ id: TerminalSessionID, surfaceID: UUID,
                                         tabs: [HarnessSessionID], selected: HarnessSessionID?, stamp: UInt64) {
        guard var surface = conversations[id], surface.surfaceID == surfaceID, !surface.callbacksClosed,
              stamp >= surface.contextStamp else { return }
        surface.tabs = tabs
        surface.selected = selected
        surface.contextStamp = stamp
        conversations[id] = surface
        sourceStamps[id] = stamp
        guard var record = records[id] else { return }
        record.openCodeConversationTabs = tabs
        record.openCodeConversationSelected = selected
        if let selected { record.openCodeResume = resumeContext(surface, selected: selected) }
        record.lastActivityAt = Date()
        received(record, stamp: stamp)
    }

    /// A client reports permanent loss: its core is gone or its identity can no longer
    /// be verified. Stop the runtime and release the lease without End (a lost core has
    /// no proven exclusive root to interrupt), then publish a non-live record whose
    /// saved identity remains recoverable.
    private func conversationLost(_ id: TerminalSessionID, surfaceID: UUID) async {
        guard let surface = conversations[id], surface.surfaceID == surfaceID, !surface.callbacksClosed else { return }
        conversations.removeValue(forKey: id)
        #if canImport(Darwin)
        if let services = openCodeServices {
            services.monitoringLost(terminalID: id, bridgeID: surfaceID)
            do { try await services.release(surface.ticket) } catch {
                FileHandle.standardError.write(Data("MuxHaven: conversation lease release after loss was unconfirmed\n".utf8))
            }
        }
        #endif
        // A lost provisional startup can be parked in a presentation read owned
        // by its caller. Release the lost service first so that read can drain;
        // this loss path never produces an acknowledged conversation stop.
        await surface.client.stop()
        surface.queue.sync { surface.router.terminalEnded() }
        guard var record = records[id] else { return }
        var activity = record.activity ?? HarnessActivity(
            harness: .opencode, capabilities: OpenCodeAdapter.capabilities,
            status: TerminalStatus(agent: .idle, monitoring: .lost), ended: true
        )
        activity.ended = true
        activity.status.monitoring = .lost
        record.activity = activity
        record.process = .interrupted
        record.lastActivityAt = Date()
        received(record)
    }

    /// Rollback for a provisional surface that never reached the catalogue: stop the
    /// client, end its router and release the lease without End. Returns whether the
    /// shared-service release was confirmed.
    @discardableResult
    func discardConversation(_ id: TerminalSessionID) async -> Bool {
        agentChildTerminals.remove(id)
        guard let surface = conversations.removeValue(forKey: id) else { return true }
        await surface.client.stop()
        surface.queue.sync { surface.router.terminalEnded() }
        records.removeValue(forKey: id)
        changed()
        await unpin(id)
        #if canImport(Darwin)
        guard let services = openCodeServices else { return true }
        do {
            try await services.release(surface.ticket)
            return true
        } catch {
            FileHandle.standardError.write(Data("MuxHaven: provisional conversation cleanup was unconfirmed\n".utf8))
            return false
        }
        #else
        return true
        #endif
    }

    private func resumeContext(_ surface: ConversationSurface, selected: HarnessSessionID) -> OpenCodeResumeContext {
        var launch = surface.launchContext
        launch.bridgeID = nil
        return OpenCodeResumeContext(
            sessionID: selected, launch: launch,
            configuration: surface.configuration, evidence: .lastPrompt
        )
    }

    private nonisolated static func validateConversationDirectory(_ directory: String) throws {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0), directory.utf8.count <= 8_192 else {
            throw TerminalHostError.launchFailed("The OpenCode conversation directory is invalid")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw TerminalHostError.launchFailed("The OpenCode conversation directory is unavailable")
        }
    }

    /// The account's login zsh is captured once per new surface. The worker owns the transient
    /// PTY, the child and the environment pipe; callers only observe cancellation.
    nonisolated static func captureLoginEnvironment(shell: String, directory: String,
                                                    deadline: Duration) async throws -> [String: String] {
        try await OpenCodeLoginEnvironment.capture(shell: shell, directory: directory, deadline: deadline)
    }
    enum RetirementObstruction: Equatable, Sendable {
        case liveTerminals, pendingLaunches, attachments, cleanupIncomplete
    }

    /// Retirement is not a list-then-stop race. The caller sets the directory's
    /// allocation gate first; this inspection then reports actual local work,
    /// including a client still viewing an ended screen and unconfirmed cleanup.
    func retirementObstruction() async -> RetirementObstruction? {
        guard !stoppingIfIdle, pendingLaunches == 0 else { return .pendingLaunches }
        guard conversations.isEmpty else { return .liveTerminals }
        guard records.values.allSatisfy({ !$0.process.isLive }) else { return .liveTerminals }
        guard pendingAttachments == 0, terminals.values.allSatisfy({ !$0.hasAttachments }) else {
            return .attachments
        }
        #if canImport(Darwin)
        if let openCodeServices, await openCodeServices.hasPendingCleanup() {
            return .cleanupIncomplete
        }
        #endif
        return nil
    }

    /// Atomically close local attach/launch admission and recheck every local
    /// obstruction before a retirement receipt can be persisted. The gate stays
    /// closed through the stop so an ended screen cannot gain a new attachment
    /// between the check and teardown. `ownsGate` is false when resuming an
    /// already-authorized retirement; that caller must not reopen admission.
    func admitRetirement() async -> (obstruction: RetirementObstruction?, ownsGate: Bool) {
        let ownsGate = !retirementGate
        if !stopped { retirementGate = true }
        guard !stopped else { return (nil, ownsGate) }
        return (await retirementObstruction(), ownsGate)
    }

    func releaseRetirementAdmission(ifOwned ownsGate: Bool) {
        guard ownsGate, !stopped else { return }
        retirementGate = false
    }

    #if canImport(Darwin)
    func openCodeServicesForTesting() -> OpenCodeServiceRegistry? { openCodeServices }

    func openCodeBrokerForTesting() -> OpenCodeServiceServer? { openCodeBroker }
    #endif

    /// First, reversible half of an idle stop. Local admission stays closed after
    /// this returns, and that return is the commit point: nothing destructive has
    /// happened yet, so a throw leaves the live local owner and every LAN-held view
    /// untouched. Callers must complete with `stopAfterIdleAdmission()`.
    func admitIdleStop(onCommit: @Sendable () -> Void = {}) async throws {
        guard !stoppingIfIdle, pendingLaunches == 0,
              conversations.isEmpty,
              records.values.allSatisfy({ !$0.process.isLive }),
              pendingAttachments == 0,
              terminals.values.allSatisfy({ !$0.hasAttachments }) else {
            throw TerminalHostError.stillRunning
        }
        stoppingIfIdle = true
        do { try await repositoryService.prepareForIdleStop() }
        catch RepositoryProblem.busy { stoppingIfIdle = false; throw TerminalHostError.stillRunning }
        catch { stoppingIfIdle = false; throw error }
        onCommit()
    }

    /// Completes a committed idle stop. Only call after `admitIdleStop()` returned.
    /// `stoppingIfIdle` stays closed through the shutdown, exactly as the previous
    /// single-function form's `defer` did, so a late launch cannot slip into teardown.
    func stopAfterIdleAdmission() async {
        defer { stoppingIfIdle = false }
        await shutdown()
    }

    func stopIfIdle() async throws {
        try await admitIdleStop()
        await stopAfterIdleAdmission()
    }

    /// Releases terminal owners (which retain their safe process reapers) and the instance runtime.
    /// One published task owns the complete teardown. Concurrent and repeated
    /// callers join that same task; `stopped` alone is never completion.
    public func shutdown() async {
        shutdownAttemptsForTesting += 1
        if let shutdownTask { await shutdownTask.value; return }
        guard !stopped else { return }
        stopped = true
        for last in agentMessagingLastSenders.values { last.permit.revoke() }
        agentMessagingLastSenders.removeAll()
        agentMessagingNotifiedWaits.removeAll()
        let task = Task { await self.performShutdown() }
        shutdownTask = task
        await task.value
    }

    private func performShutdown() async {
        control?.stop()
        controlRoutes.removeAll()
        #if canImport(Darwin)
        agentMessagingServer?.stop()
        agentMessagingServer = nil
        #endif
        agentMessagingSocketURL = nil
        ingress?.stop()
        #if canImport(Darwin)
        for watcher in Array(permissionWatchers.values) { removePermissionWatcher(watcher.watch) }
        permissionIngress?.stop()
        #endif
        for operation in conversationStopOperations.values { _ = await operation.task.result }
        for surface in conversations.values {
            await surface.client.stop()
            surface.queue.sync { surface.router.terminalEnded() }
        }
        conversations.removeAll()
        #if canImport(Darwin)
        await openCodeBroker?.stop()
        await openCodeServices?.shutdown()
        #endif
        routes.removeAll()
        publication?.cancel()
        publication = nil
        for task in observations.values { task.cancel() }
        observations.removeAll()
        agentMessagingCredentials.removeAll()
        claudeMessageQueues.removeAll()
        peerClaudePending.removeAll()
        expiredClaudeRequests.removeAll()
        terminals.removeAll()
        records.removeAll()
        for subscriber in subscribers.values { subscriber.continuation.finish() }
        subscribers.removeAll()
        if case .success(let runtime) = runtime { runtime.removeAll() }
        let owned = Array(lookupOwners.values)
        let repositories = repositoryService
        async let repositoryCleanup: Void = repositories.shutdown()
        for locator in owned { await locator.shutdown() }
        await repositoryCleanup
        lookupOwners.removeAll()
    }

    public func sessions() -> [TerminalSession] {
        records.values.sorted { $0.createdAt < $1.createdAt }
    }

    /// Read the PTY owners and native conversation surfaces directly; the catalogue
    /// can lag their current activity. Native conversations have no PTY, so the
    /// keep-awake controller must read them here or a delayed bus publication could
    /// drop the prevent-sleep assertion while work is still active.
    package func ownedSessionSnapshots() -> [TerminalSession] {
        var result: [TerminalSession] = []
        result.reserveCapacity(terminals.count + conversations.count)
        for terminal in terminals.values { result.append(terminal.snapshot()) }
        for (id, surface) in conversations {
            guard !surface.callbacksClosed, var record = records[id] else { continue }
            let status = surface.queue.sync {
                (surface.router.activity, surface.router.nativeTabs, surface.router.tabAttention)
            }
            record.activity = status.0
            record.openCodeNativeTabs = status.1
            record.openCodeAttention = status.2
            result.append(record)
        }
        return result
    }

    public func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        guard !retirementGate else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.cleanupIncomplete.rawValue)
        }
        pendingAttachments += 1
        defer { pendingAttachments -= 1 }
        return try await terminal(id).attachAwaitingPresentation(openCodeNativeTabsRevision: nil)
    }

    public func attach(_ id: TerminalSessionID, openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
        guard !retirementGate else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.cleanupIncomplete.rawValue)
        }
        pendingAttachments += 1
        defer { pendingAttachments -= 1 }
        return try await terminal(id).attachAwaitingPresentation(openCodeNativeTabsRevision: openCodeNativeTabsRevision)
    }

    /// Network-read-only attachment for the LAN gateway. The terminal still owns its
    /// PTY, grid and metadata; this attachment only observes canonical presentation.
    func attachPassive(_ id: TerminalSessionID, expected: HostedTerminal,
                       retireOnReset: Bool,
                       onEnd: @escaping @Sendable () -> Void) throws -> TerminalAttachment {
        guard !retirementGate else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.cleanupIncomplete.rawValue)
        }
        guard try terminal(id) === expected else { throw TerminalHostError.unknownTerminal }
        pendingAttachments += 1
        defer { pendingAttachments -= 1 }
        return try expected.attachPassive(retireOnReset: retireOnReset, onEnd: onEnd)
    }
    public func performOpenCodeTabOperation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                            layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws {
        try Task.checkCancellation()
        // A conversation surface owns its tabs in the client, never through the PTY bridge.
        // The RPC layer has already checked the caller's controller attachment; here the
        // local seam still verifies attachment ownership and the current layout fence, and
        // the client repeats both checks at its mutation boundary to cover cancellation
        // and control/layout races while the command was queued.
        if let surface = conversations[id] {
            guard await surface.client.ownsAttachment(attachmentID) else {
                throw TerminalHostError.openCodeTabs(.cancelled)
            }
            guard let state = surface.queue.sync(execute: { surface.router.nativeTabs }),
                  state.bridgeID == bridgeID, state.snapshot.layoutGeneration == layoutGeneration,
                  state.snapshot.complete, state.controlsAvailable else {
                throw TerminalHostError.openCodeTabs(.staleTarget)
            }
            do {
                try await surface.client.perform(operation, authorization: .init(
                    attachmentID: attachmentID, bridgeID: bridgeID, layoutGeneration: layoutGeneration
                ))
            }
            catch is CancellationError { throw TerminalHostError.openCodeTabs(.cancelled) }
            catch let error as OpenCodeTabError { throw TerminalHostError.openCodeTabs(error) }
            return
        }
        do { try await terminal(id).performTabOperation(attachmentID: attachmentID, bridgeID: bridgeID, layoutGeneration: layoutGeneration, operation: operation) }
        catch let error as OpenCodeTabError { throw TerminalHostError.openCodeTabs(error) }
    }
    public func setOpenCodeTabsPresentation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                           layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) async throws {
        // A conversation surface is already native: there is no TUI tab bar to hide.
        // Its presentation acknowledgement still verifies the exact attachment and layout.
        if let surface = conversations[id] {
            guard await surface.client.ownsAttachment(attachmentID) else {
                throw TerminalHostError.openCodeTabs(.cancelled)
            }
            guard let state = surface.queue.sync(execute: { surface.router.nativeTabs }),
                  state.bridgeID == bridgeID,
                  state.snapshot.layoutGeneration >= layoutGeneration else {
                throw TerminalHostError.openCodeTabs(.cancelled)
            }
            return
        }
        do { try terminal(id).setTabsPresentation(attachmentID: attachmentID, bridgeID: bridgeID, layoutGeneration: layoutGeneration, reportSequence: reportSequence, ready: ready) }
        catch let error as OpenCodeTabError { throw TerminalHostError.openCodeTabs(error) }
    }

    public func detach(_ attachmentID: UUID) async {
        for terminal in terminals.values { terminal.detach(attachmentID) }
        for surface in conversations.values {
            await surface.client.detach(attachmentID)
        }
    }

    public func setAppearance(_ appearance: TerminalAppearance) {
        guard self.appearance != appearance else { return }
        self.appearance = appearance
        for terminal in terminals.values { terminal.setAppearance(appearance) }
    }

    public func setFocus(_ attachmentID: UUID, focused: Bool) {
        for terminal in terminals.values { terminal.setFocus(attachmentID, focused: focused) }
    }

    public func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        try await terminal(id).sendInput(bytes)
    }

    public func resize(_ id: TerminalSessionID, columns: Int, rows: Int) throws {
        try terminal(id).resize(columns: columns, rows: rows)
    }

    public func terminate(_ id: TerminalSessionID) async throws { try await terminateForQuit([id]) }

    public func terminateForQuit(_ ids: [TerminalSessionID]) async throws {
        try await terminateForQuit(ids, admission: nil)
    }

    func terminateForQuit(_ ids: [TerminalSessionID],
                          admission: HostTerminationAdmission?,
                          commitment: HostSourceEndCommitment? = nil) async throws {
        let owned = try ids.compactMap { id -> HostedTerminal? in
            if conversations[id] != nil { return nil }
            return try terminal(id)
        }
        var failure: (any Error)?
        #if canImport(Darwin)
        if let openCodeServices {
            do {
                try await openCodeServices.endTerminals(Set(ids), commitment: commitment)
            }
            catch let rejection as SourceEndAdmissionFailure { throw rejection }
            catch { failure = TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedCleanupUnconfirmed.rawValue) }
        }
        #endif
        // Revalidate after the owned-execution await, before either surface is stopped.
        if let barrier = cleanupAdmissionBarrier { await barrier() }
        if let admission { try await admission(true) }
        // Even an unconfirmed server cleanup must end the explicitly selected surfaces.
        for id in ids {
            if let surface = conversations[id] {
                await surface.client.stop()
                surface.queue.sync { surface.router.terminalEnded() }
                conversations.removeValue(forKey: id)
                if var record = records[id] {
                    record.process = .exited(code: nil)
                    if var activity = record.activity {
                        activity.ended = true
                        record.activity = activity
                    }
                    record.lastActivityAt = Date()
                    received(record)
                }
                continue
            }
        }
        // Even an unconfirmed server cleanup must end the explicitly selected TUIs.
        for terminal in owned {
            do {
                if let commitment,
                   commitment.identity.terminalID == terminal.snapshot().id {
                    // The precheck and State.terminate run in one terminal queue
                    // turn, so no accepted fact change can slip between them.
                    try terminal.terminateAdmitted(commitment.identity)
                } else {
                    let identifier = terminal.snapshot().id
                    if try terminal.terminateReportingSubmission() {
                        ptySubmissionProbe?(identifier)
                    }
                }
                let live = terminal.liveSourceEndState()
                received(live.session, stamp: live.stamp)
            }
            catch is HostSourceEndAdmission.Rejection {
                throw SourceEndAdmissionFailure(issue: .staleReview)
            }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    public func forget(_ id: TerminalSessionID) throws {
        guard let record = records[id] else { throw TerminalHostError.unknownTerminal }
        guard !record.process.isLive else { throw TerminalHostError.stillRunning }
        remove(id)
        changed()
    }

    func forgetObservedPTYIfPresent(_ id: TerminalSessionID) throws {
        guard records[id] != nil else { return }
        guard observedPTYExit(id) else { throw TerminalHostError.stillRunning }
        remove(id)
        changed()
    }

    public func preview(_ id: TerminalSessionID, lines: Int) throws -> [String] {
        try terminal(id).preview(lines: lines)
    }

    /// Bounded wait for fresh managed `--resume` evidence. It never gates
    /// ordinary attach, input, or a fresh launch; only an explicit Claude restore
    /// uses it before publishing its replacement route.
    func awaitManagedClaudeResume(_ id: TerminalSessionID,
                                  expected: HarnessSessionID,
                                  until deadline: ContinuousClock.Instant) async -> Bool {
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return false }
            guard let session = records[id], session.process.isLive else { return false }
            if let matches = terminals[id]?.managedClaudeResumeEvidenceMatches(expected) {
                return matches
            }
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { return false }
        }
        return false
    }
    /// The live owner's snapshot, not the asynchronously published record. The
    /// reviewed Claude import uses this after fresh hook evidence.
    func liveSession(_ id: TerminalSessionID) -> TerminalSession? {
        terminals[id]?.snapshot()
    }

    public func sessionUpdates() -> AsyncStream<[TerminalSession]> {
        let publications = sessionPublications()
        return AsyncStream { continuation in
            let task = Task {
                for await publication in publications {
                    continuation.yield(publication.sessions)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func sessionPublications() -> AsyncStream<HostSessionPublication> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<HostSessionPublication>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        continuation.yield(publicationSnapshot())
        subscribers[id] = Subscriber(continuation: continuation)
        return stream
    }

    private func publicationSnapshot() -> HostSessionPublication {
        let snapshot = sessions()
        var stamps: [TerminalSessionID: UInt64] = [:]
        for session in snapshot { stamps[session.id] = sourceStamps[session.id] ?? 0 }
        return HostSessionPublication(sessions: snapshot, sourceStamps: stamps,
                                      processEndObserved: observedProcessEnds)
    }

    func currentSessionPublication() -> HostSessionPublication { publicationSnapshot() }

    /// Fixture-only deterministic publication of the current Local snapshot.
    /// It uses the same payload and subscriber continuations as the throttled
    /// production emission; the throttle is skipped only to place one
    /// publication at a bounded point in a controlled test.
    func flushSessionPublicationsForTesting() {
        let snapshot = publicationSnapshot()
        for id in Array(subscribers.keys) {
            guard var subscriber = subscribers[id] else { continue }
            subscriber.continuation.yield(snapshot)
            subscriber.lastEmission = .now
            subscriber.dirty = false
            subscribers[id] = subscriber
        }
    }

    /// Fixture-only end of Local publication delivery. The owning Persistent
    /// owner still awaits its consumer task; finishing the stream only makes
    /// that join deterministic instead of relying on stream cancellation timing.
    func finishSessionPublicationsForTesting() {
        publication?.cancel()
        publication = nil
        for subscriber in subscribers.values { subscriber.continuation.finish() }
        subscribers.removeAll()
    }

    /// Narrow PTY boundary for admitted remote/local control. Never exposes a
    /// second process owner; the serial `HostedTerminal` queue remains final.
    func remoteControlTerminal(_ id: TerminalSessionID) throws -> any RemoteControlTerminal {
        try terminal(id)
    }

    private func terminal(_ id: TerminalSessionID) throws -> HostedTerminal {
        if let terminal = terminals[id] { return terminal }
        if conversations[id] != nil { throw HostFailureDiagnostics.notRunning("terminal.conversationHasNoPTY", terminal: id) }
        throw TerminalHostError.unknownTerminal
    }

    private func refresh(_ id: TerminalSessionID) {
        // Read the latest state on its queue, not a potentially stale callback payload.
        guard let terminal = terminals[id] else { return }
        let live = terminal.liveSourceEndState()
        guard sourceFactPublicationSuspendedForTesting,
              var published = records[id] else {
            received(live.session, stamp: live.stamp)
            return
        }
        // Keep the reviewed recovery target delayed while process/status facts
        // still flow. This models the throttled production publication without
        // manufacturing a terminal fact or advancing its fact stamp.
        published.process = live.session.process
        published.title = live.session.title
        published.lastActivityAt = live.session.lastActivityAt
        published.activity = live.session.activity
        published.retentionReason = live.session.retentionReason
        published.retentionWarning = live.session.retentionWarning
        published.openCodeNativeTabs = live.session.openCodeNativeTabs
        published.openCodeAttention = live.session.openCodeAttention
        published.metadata = live.session.metadata
        received(published, stamp: sourceStamps[id] ?? live.stamp)
    }

    func received(_ session: TerminalSession) {
        received(session, stamp: sourceStamps[session.id] ?? 0)
    }

    func received(_ session: TerminalSession, stamp: UInt64) {
        guard let previous = records[session.id] else { return }
        if previous == session {
            if stamp >= (sourceStamps[session.id] ?? 0) { sourceStamps[session.id] = stamp }
            return
        }
        if let previousStamp = sourceStamps[session.id], stamp < previousStamp {
            // A delayed observation never replaces newer reviewed recovery
            // facts. Status/process facts can still advance.
            var merged = session
            merged.harness = previous.harness
            merged.recoveryHarness = previous.recoveryHarness
            merged.workingDirectory = previous.workingDirectory
            merged.openCodeConfiguration = previous.openCodeConfiguration
            merged.harnessSessionID = previous.harnessSessionID
            merged.openCodeResume = previous.openCodeResume
            records[session.id] = merged
        } else {
            records[session.id] = session
            sourceStamps[session.id] = stamp
        }
        guard let current = records[session.id] else { return }
        if previous.activity?.status.agent != .waitingForInput,
           current.activity?.status.agent == .waitingForInput,
           current.activity?.harness == .opencode,
           let last = agentMessagingLastSenders[session.id] {
            Task { await self.openCodeWaitStarted(last) }
        }
        if previous.process.isLive, !current.process.isLive {
            agentMessagingCredentials.revoke(session.id)
            claudeMessageQueues.removeValue(forKey: session.id)
            peerClaudePending.removeValue(forKey: session.id)
            forgetPeerNoticeState(session.id)
            #if canImport(Darwin)
            openCodeServices?.executionPublications.retire(session.id)
            #endif
            let observed = terminals[session.id]?
                .liveSourceEndState().processEndObserved == true
            if observed { observedProcessEnds.insert(session.id) }
            onProcessEnd?(current, sourceStamps[session.id] ?? stamp, observed)
        }
        if !current.process.isLive, case .success(let runtime) = runtime { runtime.removeTerminal(current.id) }
        let ended = records.values.filter { !$0.process.isLive }.sorted {
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt < $1.lastActivityAt }
            return $0.createdAt < $1.createdAt
        }
        for old in ended.prefix(max(0, ended.count - TerminalLimits.retainedEndedRecords)) { remove(old.id) }
        changed()
    }

    private func remove(_ id: TerminalSessionID) {
        agentChildTerminals.remove(id)
        agentMessagingCredentials.revoke(id)
        claudeMessageQueues.removeValue(forKey: id)
        peerClaudePending.removeValue(forKey: id)
        forgetPeerNoticeState(id)
        controlRoutes.remove(id)
        routes.remove(id)
        observations.removeValue(forKey: id)?.cancel()
        firstReportSignals.removeValue(forKey: id)
        terminals.removeValue(forKey: id)
        conversations.removeValue(forKey: id)
        records.removeValue(forKey: id)
        #if canImport(Darwin)
        if let services = openCodeServices {
            services.executionPublications.retire(id)
            Task { await services.unpin(id) }
        }
        #endif
        sourceStamps.removeValue(forKey: id)
        observedProcessEnds.remove(id)
        #if canImport(Darwin)
        let staleWatchers = permissionWatchers.values.filter { $0.watch.terminal == id }
        for watcher in staleWatchers { removePermissionWatcher(watcher.watch) }
        #endif
        if case .success(let runtime) = runtime { runtime.removeTerminal(id) }
    }

    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }

    private func changed() {
        for id in subscribers.keys { subscribers[id]?.dirty = true }
        schedulePublication()
    }

    private func schedulePublication() {
        guard publication == nil,
              let deadline = subscribers.values.filter(\.dirty).map({ $0.lastEmission + .milliseconds(250) }).min() else { return }
        publication = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.publish()
        }
    }

    private func publish() {
        publication = nil
        let now = ContinuousClock.now
        let snapshot = publicationSnapshot()
        for id in Array(subscribers.keys) {
            guard var subscriber = subscribers[id], subscriber.dirty,
                  now - subscriber.lastEmission >= .milliseconds(250) else { continue }
            subscriber.continuation.yield(snapshot)
            subscriber.lastEmission = now
            subscriber.dirty = false
            subscribers[id] = subscriber
        }
        schedulePublication()
    }
}

/// One-shot branch-read handoff. The first result (data or the bounded deadline)
/// resumes the continuation; a late filesystem result is discarded.
private final class AgentMessagingBranchRead: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String: String], Never>?

    init(_ continuation: CheckedContinuation<[String: String], Never>) {
        self.continuation = continuation
    }

    func resume(_ heads: [String: String]) {
        let waiting = lock.withLock { () -> CheckedContinuation<[String: String], Never>? in
            let waiting = continuation
            continuation = nil
            return waiting
        }
        waiting?.resume(returning: heads)
    }
}

/// One-shot first accepted report signal for a pinned surface switch. The lock owns the
/// waiter and early result; the class is Sendable so the terminal queue can record
/// synchronously without a per-report Task.
final class OpenCodeFirstReportSignal: @unchecked Sendable {
    private final class Waiter: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, any Error>?
        private var outcome: Result<Void, any Error>?
        func install(_ continuation: CheckedContinuation<Void, any Error>) {
            let ready: Result<Void, any Error>?
            lock.lock()
            if let outcome { ready = outcome } else { self.continuation = continuation; ready = nil }
            lock.unlock()
            if let ready { continuation.resume(with: ready) }
        }
        func finish(_ result: Result<Void, any Error>) {
            let waiting: CheckedContinuation<Void, any Error>?
            lock.lock()
            guard outcome == nil else { lock.unlock(); return }
            outcome = result
            waiting = continuation; continuation = nil
            lock.unlock()
            waiting?.resume(with: result)
        }
    }

    private let lock = NSLock()
    private var seen: Set<TerminalSessionID> = []
    private var waiters: [TerminalSessionID: Waiter] = [:]

    func record(_ id: TerminalSessionID) {
        let waiter: Waiter?
        lock.lock()
        seen.insert(id)
        waiter = waiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.finish(.success(()))
    }

    func wait(_ id: TerminalSessionID, until deadline: ContinuousClock.Instant) async throws {
        let waiter = Waiter()
        if lock.withLock({ seen.contains(id) }) { return }
        let installed = lock.withLock {
            if waiters[id] == nil { waiters[id] = waiter; return true }
            return false
        }
        guard installed else { throw TerminalHostError.stillRunning }
        let timeout = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            waiter.finish(.failure(TerminalHostError.launchFailed("The replacement OpenCode TUI did not report within 15 seconds")))
            self.remove(id, waiter)
        }
        defer { timeout.cancel(); remove(id, waiter) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.install(continuation)
            }
        } onCancel: {
            waiter.finish(.failure(CancellationError()))
            self.remove(id, waiter)
        }
    }

    func reset(_ id: TerminalSessionID) {
        lock.lock()
        seen.remove(id)
        waiters.removeValue(forKey: id)
        lock.unlock()
    }

    private func remove(_ id: TerminalSessionID, _ waiter: Waiter) {
        lock.lock()
        if waiters[id] === waiter { waiters.removeValue(forKey: id) }
        lock.unlock()
    }
}

/// Ingress callbacks enqueue directly, without independent Tasks that could reorder messages.
final class TerminalIngressRoutes: @unchecked Sendable {
    private let lock = NSLock()
    private var receivers: [TerminalSessionID: TerminalIngressMailbox] = [:]

    @discardableResult
    func insert(_ id: TerminalSessionID, queue: DispatchQueue,
                receive: @escaping @Sendable (StatusIngressMessage) -> Void,
                lost: @escaping @Sendable () -> Void) -> TerminalIngressMailbox {
        let mailbox = TerminalIngressMailbox(queue: queue, receive: receive, lost: lost)
        lock.withLock { receivers.updateValue(mailbox, forKey: id)?.stop() }
        return mailbox
    }

    func receive(_ message: StatusIngressMessage) {
        lock.withLock { receivers[message.terminalID]?.enqueue(message) }
    }

    func remove(_ id: TerminalSessionID) { lock.withLock { receivers.removeValue(forKey: id)?.stop() } }
    func removeAll() { lock.withLock { for receiver in receivers.values { receiver.stop() }; receivers.removeAll() } }
}

/// Includes active delivery in the budget; at most one weak drain closure is queued.
final class TerminalIngressMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let receive: @Sendable (StatusIngressMessage) -> Void
    private let lost: @Sendable () -> Void
    private var pending: [StatusIngressMessage] = []
    private var bytes = 0
    private var scheduled = false
    private var overflowed = false
    private var stopped = false

    init(queue: DispatchQueue, receive: @escaping @Sendable (StatusIngressMessage) -> Void,
         lost: @escaping @Sendable () -> Void) {
        self.queue = queue; self.receive = receive; self.lost = lost
    }

    var retained: (messages: Int, bytes: Int) { lock.withLock { (pending.count, bytes) } }

    func enqueue(_ message: StatusIngressMessage) {
        lock.withLock {
            guard !stopped, !overflowed else { return }
            // Reuse the ingress peer/message limits, not an unbounded Dispatch mailbox.
            if pending.count == 16 || message.payload.count > StatusIngressMessage.maximumEncodedBytes - bytes {
                overflowed = true
            } else {
                pending.append(message)
                bytes += message.payload.count
            }
            if !scheduled { schedule() }
        }
    }

    private func schedule() {
        scheduled = true
        queue.async { [weak self] in self?.drain() }
    }

    private func drain() {
        for _ in 0..<16 {
            guard let message = lock.withLock({ stopped ? nil : pending.first }) else { break }
            receive(message)
            lock.withLock {
                if !stopped { pending.removeFirst(); bytes -= message.payload.count }
            }
        }
        let reportLoss = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            if !pending.isEmpty { schedule(); return false }
            scheduled = false
            if overflowed { stopped = true; return true }
            return false
        }
        if reportLoss { lost() }
    }

    func stop() { lock.withLock { stopped = true; pending.removeAll(); bytes = 0 } }
}
