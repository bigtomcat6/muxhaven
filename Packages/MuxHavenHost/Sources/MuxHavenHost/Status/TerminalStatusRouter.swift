import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore
import MuxHavenIngress

/// Durable result history carried across one Host-internal surface switch. It belongs
/// to the record, not to either terminal lifetime.
struct SurfaceStatusHistory: Sendable {
    let boundSession: HarnessSessionID?
    let lastTurnResult: AgentTurnResult?
    let attentionSequence: UInt64
}

/// One managed permission state transition observed on the terminal queue.
enum ClaudePermissionChange: Sendable, Equatable {
    /// The exact request ended; a late clear for another request is ignored.
    case cleared(UUID)
}

/// Confined to the owning terminal's serial queue.
public final class TerminalStatusRouter: @unchecked Sendable {
    private let queue: DispatchQueue
    private let session: URLSession
    private let onLifecycleTick: @Sendable (Date) -> Void
    private let onBridgeReport: @Sendable (OpenCodeBridgeSnapshot) -> Void
    private let onChange: @Sendable () -> Void
    var suppressBridgeResult: (@Sendable (OpenCodeBridgeSnapshot, OpenCodeExecutionPublications.Turn?, Bool) -> Bool)?
    private var reportedTurn: String?
    private var turnLaunch: UUID?
    private var lastResultTurn: String?
    private var settledTurns: [String] = []
    private let onOpenCodeReport: (@Sendable (OpenCodeBridgeSnapshot) -> Void)?
    private let onOpenCodeMonitoringLost: (@Sendable (UUID) -> Void)?
    private let monitorSignals: (@Sendable (OpenCodeMonitor) async -> AsyncStream<ParsedSignal>)?
    private var tracker = TerminalStatusTracker()
    private var kind: HarnessKind?
    private var capabilities: AdapterCapabilities = []
    private var ended = false
    private var terminalHasEnded = false
    private var ingressHasLost = false
    private var generation = UUID()
    public private(set) var effectiveHarness: HarnessKind?
    public var launchIdentity: UUID { generation }
    public private(set) var openCodeLaunchContext: OpenCodeLaunchContext?
    private var monitor: OpenCodeMonitor?
    private var monitoring: Task<Void, Never>?
    private var bridge: OpenCodeBridgeState?
    private var bridgeAuthoritative = false
    private var bridgeLastObserved: ContinuousClock.Instant?
    private let now: @Sendable () -> ContinuousClock.Instant
    private var bridgeTimer: DispatchSourceTimer?
    /// Verified managed Claude integration, enabled only for a Host-created
    /// dedicated launch in this terminal.
    private var managedClaude = false
    private var claudeSession: ClaudeCodeSession?
    struct ClaudeBinding: Hashable, Sendable {
        let session: HarnessSessionID
        let incarnation: UUID
    }
    private var claudeIncarnation = UUID()
    var liveClaudeBinding: ClaudeBinding? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard managedClaude, kind == .claudeCode, !ended, !terminalHasEnded, !ingressHasLost,
              let claudeSession, claudeSession.state != .ended,
              tracker.current.boundSession == claudeSession.sessionID else { return nil }
        return .init(session: claudeSession.sessionID, incarnation: claudeIncarnation)
    }
    private var claudeTranscriptRoot: URL?
    private var claudePromptID: String?
    private var claudeStoppedPromptID: String?
    private var claudeTitleFromPrompt = false
    private var claudeAwaitingSuccessor = false
    private var claudeFirstStart: (session: HarnessSessionID, source: String)?
    private var claudeTranscriptRead: (id: UUID, task: Task<Void, Never>)?
    /// At most one managed Claude question is answerable at a time. The exact
    /// request ID, accepted harness session and launch identity fence every
    /// late clear or second click.
    private var claudePermission: PendingClaudePermission?
    /// At most one typed question is answerable at a time. It shares the
    /// permission waiting status but is separate from the GUI banner.
    private var claudeQuestion: PendingClaudeQuestion?
    private let onClaudePermissionChange: (@Sendable (ClaudePermissionChange) -> Void)?

    struct PendingClaudePermission: Equatable, Sendable {
        let requestID: UUID
        let launchIdentity: UUID
        let session: HarnessSessionID
        let promptID: String?
        let request: ClaudePermissionRequest
    }

    struct PendingClaudeQuestion: Equatable, Sendable {
        let requestID: UUID
        let launchIdentity: UUID
        let session: HarnessSessionID
        let promptID: String?
        let questions: [ClaudePermissionIngress.Question]
    }

    var nativeTabs: OpenCodeNativeTabsState? { ended ? nil : bridge?.nativeTabs }
    var tabAttention: OpenCodeAttentionState? { ended ? nil : bridge?.attention }

    /// The current managed Claude snapshot, read on the owner queue.
    var managedClaudeSession: ClaudeCodeSession? {
        dispatchPrecondition(condition: .onQueue(queue))
        return claudeSession
    }
    var managedClaudePermission: PendingClaudePermission? {
        dispatchPrecondition(condition: .onQueue(queue))
        return claudePermission
    }
    var managedClaudeQuestion: PendingClaudeQuestion? {
        dispatchPrecondition(condition: .onQueue(queue))
        return claudeQuestion
    }
    /// A reviewed Claude restore is committed only after a managed SessionStart
    /// proves the initial `--resume` found the exact conversation. Later starts
    /// cannot turn a rejected startup into a successful restore.
    func claudeResumeEvidenceMatches(_ expected: HarnessSessionID) -> Bool? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let start = claudeFirstStart else { return nil }
        return start.source == "resume" && start.session == expected
    }

    /// Configures the managed marker before the harness-start event arrives.
    /// The seed is the verified snapshot carried into a replacement PTY.
    func configureManagedClaude(transcriptRoot: URL?, seed: ClaudeCodeSession?) {
        dispatchPrecondition(condition: .onQueue(queue))
        managedClaude = true
        claudeTranscriptRoot = transcriptRoot
        if let seed {
            claudeSession = seed
            claudeTitleFromPrompt = false
        }
    }

    /// Admits one GUI-answerable provider question. The provider payload is
    /// re-applied on this serial queue first, so a permission frame racing the
    /// ordinary status frame observes the same accepted session. The exact
    /// request ID and current launch identity fence a late second question.
    @discardableResult
    func offerClaudePermission(requestID: UUID, event: ClaudeManagedEvent,
                               detail: ClaudePermissionDetail, acknowledge: () -> Bool = { true }) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard managedClaude, kind == .claudeCode, !ended, !terminalHasEnded, !ingressHasLost,
              event.payload == .permissionRequest(promptID: detail.promptID) else { return false }
        guard let snapshot = claudeSession, snapshot.sessionID == detail.session,
              snapshot.state == .running || snapshot.state == .needsConfirmation else { return false }
        guard detail.promptID == claudePromptID else { return false }
        // Ordinary confirmation remains even if the GUI/helper handoff fails.
        receiveManagedClaude(event, at: Date())
        guard claudePermission?.requestID != requestID, acknowledge() else { return false }
        invalidateClaudePermission()
        let request = ClaudePermissionRequest(
            id: requestID, toolName: detail.toolName, summary: detail.summary)
        claudePermission = PendingClaudePermission(
            requestID: requestID, launchIdentity: generation, session: detail.session,
            promptID: claudePromptID, request: request)
        return true
    }

    /// Admits one typed provider question for the peer answer path. A GUI
    /// viewer is not required by this method; the caller owns whether any peer
    /// can answer. The exact socket-attempt request ID, harness session, prompt
    /// and launch identity fence every later answer.
    @discardableResult
    func offerClaudeQuestion(requestID: UUID, event: ClaudeManagedEvent,
                             detail: ClaudeQuestionDetail,
                             acknowledge: () -> Bool = { true }) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard managedClaude, kind == .claudeCode, !ended, !terminalHasEnded, !ingressHasLost,
              event.payload == .questionRequest(promptID: detail.promptID) else { return false }
        guard let snapshot = claudeSession, snapshot.sessionID == detail.session,
              snapshot.state == .running || snapshot.state == .needsConfirmation else { return false }
        guard detail.promptID == claudePromptID else { return false }
        receiveManagedClaude(event, at: Date())
        guard claudePermission?.requestID != requestID, claudeQuestion?.requestID != requestID,
              acknowledge() else { return false }
        invalidateClaudePermission()
        claudeQuestion = PendingClaudeQuestion(
            requestID: requestID, launchIdentity: generation, session: detail.session,
            promptID: claudePromptID, questions: detail.questions)
        return true
    }

    /// Redeems the first valid typed answer for this exact launch/session/
    /// question. The complete validated questions are rebuilt into the provider
    /// allow; a success is transport submission, not proof that an earlier TUI
    /// answer did not already win in Claude.
    @discardableResult
    func answerClaudeQuestion(requestID: UUID, answers: [String],
                              commit: (ClaudePermissionIngress.QuestionAnswers) -> Bool) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let pending = claudeQuestion, pending.requestID == requestID,
              pending.launchIdentity == generation,
              pending.promptID == claudePromptID,
              let snapshot = claudeSession, snapshot.sessionID == pending.session,
              !terminalHasEnded, !ingressHasLost,
              let answer = ClaudePermissionIngress.QuestionAnswers(
                questions: pending.questions, answers: answers),
              commit(answer) else { return false }
        claudeQuestion = nil
        onClaudePermissionChange?(.cleared(requestID))
        if snapshot.state == .needsConfirmation {
            claudeSession?.state = .running
            tracker.apply(.init(.status(.inputProvided), session: pending.session), at: Date())
            onChange()
        }
        return true
    }

    /// Redeems the first valid verdict for this exact launch/session/question.
    /// Clearing the confirmation state does not invent a completed turn.
    @discardableResult
    func answerClaudePermission(requestID: UUID, decision: ClaudePermissionDecision,
                                commit: () -> Bool = { true }) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let pending = claudePermission, pending.requestID == requestID,
              pending.launchIdentity == generation,
              pending.promptID == claudePromptID,
              let snapshot = claudeSession, snapshot.sessionID == pending.session,
              !terminalHasEnded, !ingressHasLost, commit() else { return false }
        claudePermission = nil
        onClaudePermissionChange?(.cleared(requestID))
        if snapshot.state == .needsConfirmation {
            claudeSession?.state = .running
            tracker.apply(.init(.status(.inputProvided), session: pending.session), at: Date())
            onChange()
        }
        _ = decision
        return true
    }

    /// Both sockets can arrive first. Only the current prompt, or the exact
    /// prompt already settled by status, can authorize the continuation.
    @discardableResult
    func receiveManagedClaudeStop(_ event: ClaudeManagedEvent) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard managedClaude, kind == .claudeCode, !ended, !terminalHasEnded, !ingressHasLost,
              claudeSession?.sessionID == event.session, claudeSession?.state != .ended,
              event.stopHookActive == false,
              case .stop(let promptID?, false) = event.payload else { return false }
        if promptID == claudePromptID { receiveManagedClaude(event, at: Date()) }
        return claudeStoppedPromptID == promptID && claudePromptID == nil
    }

    /// Drops the exact pending question. A late clear for an older request
    /// never removes a newer one.
    func clearClaudePermission(_ requestID: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        if claudePermission?.requestID == requestID {
            claudePermission = nil
            onClaudePermissionChange?(.cleared(requestID))
        }
        if claudeQuestion?.requestID == requestID {
            claudeQuestion = nil
            onClaudePermissionChange?(.cleared(requestID))
        }
    }

    @discardableResult
    private func invalidateClaudePermission() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        var cleared = false
        if let pending = claudePermission {
            claudePermission = nil
            onClaudePermissionChange?(.cleared(pending.requestID))
            cleared = true
        }
        if let pending = claudeQuestion {
            claudeQuestion = nil
            onClaudePermissionChange?(.cleared(pending.requestID))
            cleared = true
        }
        return cleared
    }

    /// The current lifetime's honestly observed result history, read on the owner queue.
    func surfaceHistory() -> SurfaceStatusHistory {
        dispatchPrecondition(condition: .onQueue(queue))
        return SurfaceStatusHistory(
            boundSession: tracker.current.boundSession,
            lastTurnResult: tracker.current.lastTurnResult,
            attentionSequence: tracker.current.attentionSequence
        )
    }

    /// Adopts a source lifetime's result only after this replacement has proved the same
    /// non-nil root binding. The bridge outcome cursor is seeded so the source's identity
    /// replay cannot become a new notification.
    func adoptSurfaceHistory(_ history: SurfaceStatusHistory) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard bridge != nil,
              let bound = tracker.current.boundSession,
              let source = history.boundSession, source == bound,
              let result = history.lastTurnResult,
              let session = result.session, session == bound else { return false }
        guard tracker.adoptSurfaceResult(result, attentionFloor: history.attentionSequence) else {
            return false
        }
        bridge?.adoptOutcome(result.outcome)
        onChange()
        return true
    }

    /// A fresh authoritative completion from the Host observer keeps the existing
    /// attention policy: a new distinct outcome is one result and one transition.
    /// Identities already recorded (including an ordinary TUI reporter's own
    /// authenticated publication or carried history) are never re-emitted.
    func publishObservedResult(_ turn: OpenCodeExecutionPublications.Turn, bridgeID: UUID) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        let result = turn.result
        guard !terminalHasEnded, !ended, bridge?.launchID == bridgeID,
              let root = result.session, let outcome = result.outcome,
              tracker.current.boundSession == root,
              tracker.current.evidence?.rootSession == root else { return false }
        if settledTurns.contains(turn.id) || tracker.current.lastTurnResult?.outcome == outcome { return true }
        rememberSettledTurn(turn.id)
        if turn.historyOnly || (reportedTurn != nil && reportedTurn != turn.id) {
            // Later work owns activity and attention, not this delayed result.
            if lastResultTurn == nil || lastResultTurn != reportedTurn {
                tracker.apply(.init(.turnResult(result), session: root), at: result.finishedAt)
                lastResultTurn = turn.id
                onChange()
            }
            return true
        }
        let event: AgentEvent = switch result.status {
        case .completed: .executionSucceeded
        case .failed: .executionFailed
        default: .executionCancelled
        }
        // The typed result keeps its exact durable outcome identity and times.
        // The status signal supplies the observation time for the badge and the
        // ordinary completion/failure attention transition. The tracker keeps the
        // already-applied typed result when its identity matches.
        tracker.apply(.init(.turnResult(result), session: root), at: result.finishedAt)
        lastResultTurn = turn.id
        tracker.apply(.init(.status(event), session: root, outcome: outcome), at: Date())
        bridge?.adoptOutcome(outcome)
        onChange()
        return tracker.current.lastTurnResult?.outcome == outcome
    }

    private func rememberSettledTurn(_ id: String) {
        settledTurns.append(id)
        if settledTurns.count > 32 { settledTurns.removeFirst() }
    }

    func setOpenCodeTabControl(bridgeID: UUID, available: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard bridge?.launchID == bridgeID else { return }
        bridge?.setTabControlAvailable(available)
        onChange()
    }
    func setOpenCodeTabPresentation(_ mode: OpenCodeTabPresentationMode) {
        bridge?.setTabPresentation(mode); onChange()
    }

    public var activity: HarnessActivity? {
        guard let kind else { return nil }
        return HarnessActivity(harness: kind, capabilities: capabilities, status: tracker.current, ended: ended)
    }

    public convenience init(queue: DispatchQueue) {
        self.init(queue: queue, session: .shared, onChange: {})
    }

    init(queue: DispatchQueue, session: URLSession,
         monitorSignals: (@Sendable (OpenCodeMonitor) async -> AsyncStream<ParsedSignal>)? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         onLifecycleTick: @escaping @Sendable (Date) -> Void = { _ in },
         onBridgeReport: @escaping @Sendable (OpenCodeBridgeSnapshot) -> Void = { _ in },
         onOpenCodeReport: (@Sendable (OpenCodeBridgeSnapshot) -> Void)? = nil,
         onOpenCodeMonitoringLost: (@Sendable (UUID) -> Void)? = nil,
         onClaudePermissionChange: @escaping @Sendable (ClaudePermissionChange) -> Void = { _ in },
         onChange: @escaping @Sendable () -> Void) {
        self.now = now
        self.onLifecycleTick = onLifecycleTick
        self.onBridgeReport = onBridgeReport
        self.queue = queue; self.session = session; self.onChange = onChange
        self.monitorSignals = monitorSignals
        self.onOpenCodeReport = onOpenCodeReport; self.onOpenCodeMonitoringLost = onOpenCodeMonitoringLost
        self.onClaudePermissionChange = onClaudePermissionChange
    }

    deinit {
        bridgeTimer?.cancel()
        monitoring?.cancel()
        claudeTranscriptRead?.task.cancel()
        if let monitor { Task { await monitor.stop() } }
    }

    public func receive(_ event: ShellIntegrationEvent, at: Date) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !terminalHasEnded, !ingressHasLost else { return }
        switch event {
        case .openCodeStart(let port, let context):
            guard context.isValid else { return }
            start(.opencode, port: port, context: context, at: at)
        case .openCodeStartV2(let context):
            guard context.isValid, context.profile?.isV2 == true,
                  context.profile?.accepts(context.reportedVersion) == true, context.bridgeID != nil else { return }
            start(.opencode, port: nil, context: context, at: at)
        case .start(let kind, let port):
            start(kind, port: port, context: nil, at: at)
        case .end(let kind, _):
            guard kind == self.kind, !ended else { return }
            stopMonitor()
            invalidateClaudePermission()
            ended = true
            if managedClaude, claudeSession != nil {
                claudeSession?.state = .ended
                claudePromptID = nil
                claudeStoppedPromptID = nil
                claudeTranscriptRead?.task.cancel()
                claudeTranscriptRead = nil
            }
            effectiveHarness = .shell
            onChange()
        }
    }

    private func start(_ kind: HarnessKind, port: Int?, context: OpenCodeLaunchContext?, at date: Date) {
        guard kind != .shell,
              kind == .opencode ? (context?.profile?.isV2 == true ? port == nil : port.map({ (1...65535).contains($0) }) == true) : port == nil else { return }
        stopMonitor()
        invalidateClaudePermission()
        openCodeLaunchContext = context
        bridge = context?.bridgeID.map { OpenCodeBridgeState(launchID: $0, profile: context?.profile ?? .v1,
            providerVersion: context?.reportedVersion) }
        bridgeAuthoritative = false; bridgeLastObserved = nil
        self.kind = kind
        effectiveHarness = kind
        ended = false
        switch kind {
        case .claudeCode: capabilities = ClaudeCodeAdapter.capabilities
        case .codexCLI: capabilities = CodexAdapter.capabilities
        case .opencode: capabilities = OpenCodeAdapter.capabilities
        case .shell: return
        }
        tracker = TerminalStatusTracker(monitoring: kind == .opencode ? .unavailable : .pushOnly,
                                        attentionSequence: tracker.current.attentionSequence)
        tracker.apply(.init(.evidence(StatusEvidence(source: evidenceSource, event: "harness.started", observedAt: date,
            ignoredReason: kind == .opencode && context?.bridgeID == nil ? .bridgeUnavailable : nil))))
        onChange()
        if let port { startMonitor(port: port, directory: context?.workingDirectory) }
        if bridge != nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in self?.checkBridgeHealth(at: .now) }
            bridgeTimer = timer; timer.resume()
        }
    }

    public func receive(_ payload: Data, from source: StatusSource, at: Date) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !terminalHasEnded, !ingressHasLost else { return }
        if source == .shellIntegration {
            guard payload.count <= 65_536, let event = try? JSONDecoder().decode(ShellIntegrationEvent.self, from: payload) else { return }
            receive(event, at: at)
            return
        }
        guard !ended else { return }
        if source == .openCodePlugin {
            receiveBridge(payload, at: at)
            return
        }
        // Managed Claude publishes a strict wire. An invalid managed frame is
        // dropped, never reinterpreted by the legacy adapter (which would turn
        // Stop into a success). A legacy/dedicated launch without the managed
        // marker keeps the existing adapter path.
        if source == .claudeCode, managedClaude {
            guard let managed = ClaudeManagedEventParser.parse(payload) else { return }
            receiveManagedClaude(managed, at: at)
            return
        }
        let signals: [ParsedSignal]
        switch (kind, source) {
        case (.claudeCode, .claudeCode): signals = ClaudeCodeAdapter.parse(payload)
        case (.codexCLI, .codex): signals = CodexAdapter.parse(payload)
        // Raw push ingress has no same-instance identity or ordered turn context.
        // OpenCode status is published exclusively by the validated live monitor.
        case (.opencode, .openCode): return
        default: return // Terminal text is never a status or attention ingress protocol.
        }
        for signal in signals { receive(signal, at: at) }
    }

    /// Typed observations only; the caller has already checked the source and active generation.
    public func receive(_ signal: ParsedSignal, at: Date) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard kind != nil, !ended, !terminalHasEnded, !ingressHasLost else { return }
        if kind == .opencode, bridgeAuthoritative { return }
        // A reopened transport is not the missing authoritative resynchronization snapshot.
        if case .monitoring(.live) = signal.signal, tracker.current.monitoring == .lost { return }
        if case .bindSession(let session) = signal.signal {
            guard managedClaude || kind == .opencode || tracker.current.boundSession == nil
                || tracker.current.boundSession == session else { return }
        } else if kind == .opencode, case .status = signal.signal, tracker.current.boundSession == nil {
            return // Busy/completion from arbitrary server sessions cannot establish a binding.
        }
        let previous = tracker.current
        tracker.apply(signal, at: at)
        if tracker.current != previous, case .evidence = signal.signal {
            // Preserve evidence supplied by a version-specific observer.
        } else if tracker.current != previous {
            let event: String
            switch signal.signal {
            case .status: event = "session.status"
            case .bindSession: event = "session.bound"
            case .monitoring: event = "monitoring.changed"
            case .attention: event = "attention"
            case .evidence: event = "observation"
            case .turnResult: event = "turn.result"
            }
            tracker.apply(.init(.evidence(StatusEvidence(source: evidenceSource, event: event, observedAt: at,
                rootSession: tracker.current.boundSession,
                ignoredReason: tracker.current.monitoring == .lost ? .monitoringGap : nil))), at: at)
        }
        if tracker.current != previous { onChange() }
    }

    /// Applies one verified managed Claude hook observation. Session identity is
    /// the authority: events from a previous session are dropped after a rebind,
    /// and a late same-session SessionStart never overwrites a first prompt.
    private func receiveManagedClaude(_ event: ClaudeManagedEvent, at date: Date) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard managedClaude, kind == .claudeCode, !ended, !terminalHasEnded, !ingressHasLost else { return }
        let previous = tracker.current
        let previousSnapshot = claudeSession
        if previousSnapshot?.state == .ended, previousSnapshot?.sessionID == event.session {
            if case .sessionStart = event.payload {} else { return }
        }
        switch event.payload {
        case .sessionStart(let source, let sessionTitle):
            if claudeFirstStart == nil { claudeFirstStart = (event.session, source) }
            applyClaudeSessionStart(event, source: source, sessionTitle: sessionTitle, at: date)
        case .userPromptSubmit(let prompt, let promptID):
            guard claudeSession?.sessionID == event.session || claudeSession == nil
                    || (claudeSession?.state == .ended && claudeAwaitingSuccessor) else { break }
            if claudeSession == nil || tracker.current.boundSession == nil
                || claudeSession?.sessionID != event.session {
                bindClaudeSession(event, title: "", state: .idle, at: date)
            }
            guard claudeSession?.sessionID == event.session else { break }
            if promptID == nil || promptID != claudePromptID { invalidateClaudePermission() }
            if claudeSession?.title.isEmpty == true, !claudeTitleFromPrompt {
                let title = ClaudeManagedEventParser.normalizedTitle(prompt)
                claudeSession?.title = title
                claudeTitleFromPrompt = !title.isEmpty
            }
            claudeSession?.transcriptPath = event.transcriptPath ?? claudeSession?.transcriptPath ?? ""
            claudeSession?.state = .running
            claudePromptID = promptID
            claudeStoppedPromptID = nil
            tracker.apply(.init(.status(.executionStarted), session: event.session), at: date)
        case .postToolUse(let promptID):
            guard claudeSession?.sessionID == event.session,
                  claudeSession?.state == .needsConfirmation,
                  let promptID, promptID == claudePromptID else { break }
            invalidateClaudePermission()
            claudeSession?.state = .running
            tracker.apply(.init(.status(.inputProvided), session: event.session), at: date)
        case .permissionRequest(let promptID), .questionRequest(let promptID):
            // Fires as the dialog opens; the permission_prompt Notification
            // below only follows if it stays open, so both may arrive.
            guard claudeSession?.sessionID == event.session,
                  claudeSession?.state == .running || claudeSession?.state == .needsConfirmation else { break }
            if let current = claudePromptID, let promptID, current != promptID { break }
            claudeSession?.state = .needsConfirmation
            tracker.apply(.init(.status(.inputRequested), session: event.session), at: date)
        case .notification(let type):
            guard claudeSession?.sessionID == event.session else { break }
            switch type {
            case "permission_prompt":
                // A permission notification after Stop/idle is stale; only an
                // active turn or an already pending confirmation may wait.
                guard claudeSession?.state == .running || claudeSession?.state == .needsConfirmation else { break }
                claudeSession?.state = .needsConfirmation
                tracker.apply(.init(.status(.inputRequested), session: event.session), at: date)
            case "idle_prompt":
                guard claudeSession?.state == .running else { break }
                invalidateClaudePermission()
                claudeSession?.state = .idle
                claudePromptID = nil
                claudeStoppedPromptID = nil
                tracker.apply(.init(.status(.resynchronized(.idle)), session: event.session), at: date)
            default:
                break
            }
        case .stop(let promptID, let hasBackgroundWork):
            guard claudeSession?.sessionID == event.session, claudeSession?.state != .ended,
                  promptID == claudePromptID else { break }
            // Missing IDs may inform ordinary status, but never prove a
            // continuation or replace a verified status-first Stop receipt.
            if promptID == nil, claudeSession?.state == .idle { break }
            // Stop invalidates this question even when background work keeps the turn running.
            invalidateClaudePermission()
            // A session paused for background work is not an idle conversation.
            guard !hasBackgroundWork else { break }
            claudeSession?.state = .idle
            claudeStoppedPromptID = promptID
            claudePromptID = nil
            tracker.apply(.init(.status(.resynchronized(.idle)), session: event.session), at: date)
        case .sessionEnd(let reason):
            // A delayed old-session end must never overwrite the current session.
            guard claudeSession?.sessionID == event.session else { break }
            invalidateClaudePermission()
            claudeSession?.state = .ended
            claudePromptID = nil
            claudeStoppedPromptID = nil
            claudeTranscriptRead?.task.cancel()
            claudeTranscriptRead = nil
            // clear/resume are mid-terminal transitions. Their SessionStart may
            // arrive before or after this end, so keep the tracker live and let
            // the successor prompt or SessionStart complete the rebind. A
            // delayed old end never marks the successor idle or unavailable.
            if reason != "clear", reason != "resume" {
                claudeAwaitingSuccessor = false
                tracker.apply(.init(.status(.resynchronized(.idle)), session: event.session), at: date)
                tracker.apply(.init(.monitoring(.unavailable), session: event.session), at: date)
            } else {
                claudeAwaitingSuccessor = true
            }
        }
        if claudeSession != previousSnapshot { onChange() }
        else if tracker.current != previous { onChange() }
    }

    private func applyClaudeSessionStart(_ event: ClaudeManagedEvent, source: String,
                                         sessionTitle: String?, at date: Date) {
        let current = claudeSession
        if let current, current.sessionID != event.session {
            // A different explicit clear/resume start is the successor's own
            // lifecycle, even when its identity arrives before the previous
            // SessionEnd. Waiting for that end loses `/clear` or a resumed
            // selection when the end is delayed or dropped. A startup/compact
            // start for another session is stale and never replaces a binding.
            guard source == "clear" || source == "resume" else { return }
            bindClaudeSession(event, title: resolvedSessionTitle(event, sessionTitle: sessionTitle),
                              state: .idle, at: date)
        } else if current?.state == .ended, claudeAwaitingSuccessor,
                  source == "clear" || source == "resume" {
            bindClaudeSession(event, title: resolvedSessionTitle(event, sessionTitle: sessionTitle),
                              state: .idle, at: date)
        } else if let current {
            // Same session, possibly a late SessionStart after UserPromptSubmit:
            // preserve a first prompt already observed and the current state.
            var updated = current
            if let transcript = event.transcriptPath { updated.transcriptPath = transcript }
            if updated.title.isEmpty {
                let title = resolvedSessionTitle(event, sessionTitle: sessionTitle)
                if !title.isEmpty { updated.title = title }
            }
            claudeSession = updated
            // A replacement PTY seeds the durable snapshot before this terminal's
            // own SessionStart. Bind the tracker only now, without resetting the
            // saved title or state.
            if tracker.current.boundSession != event.session {
                tracker.apply(.init(.bindSession(event.session), session: event.session), at: date)
            }
        } else {
            bindClaudeSession(event, title: resolvedSessionTitle(event, sessionTitle: sessionTitle),
                              state: .idle, at: date)
        }
        guard let snapshot = claudeSession, snapshot.sessionID == event.session else { return }
        if let saved = savedClaudeTitle(for: event.session) {
            claudeSession?.title = saved
            claudeTitleFromPrompt = false
        } else if source == "resume", snapshot.title.isEmpty,
                  let transcript = event.transcriptPath, let root = claudeTranscriptRoot {
            scheduleClaudeTranscriptTitleRead(session: event.session, transcript: transcript, root: root)
        }
    }

    private func savedClaudeTitle(for session: HarnessSessionID) -> String? {
        guard let saved = claudeSession, saved.sessionID == session, !saved.title.isEmpty else { return nil }
        return saved.title
    }

    private func resolvedSessionTitle(_ event: ClaudeManagedEvent, sessionTitle: String?) -> String {
        if let saved = savedClaudeTitle(for: event.session) { return saved }
        if let sessionTitle {
            let normalized = ClaudeManagedEventParser.normalizedTitle(sessionTitle)
            if !normalized.isEmpty { return normalized }
        }
        return ""
    }

    private func bindClaudeSession(_ event: ClaudeManagedEvent, title: String,
                                   state: ClaudeCodeSessionState, at date: Date) {
        invalidateClaudePermission()
        claudeTranscriptRead?.task.cancel()
        claudeTranscriptRead = nil
        claudePromptID = nil
        claudeStoppedPromptID = nil
        claudeIncarnation = UUID()
        claudeTitleFromPrompt = false
        claudeAwaitingSuccessor = false
        claudeSession = ClaudeCodeSession(
            sessionID: event.session,
            transcriptPath: event.transcriptPath ?? "",
            title: title,
            state: state
        )
        // The tracker's binding is the authority for status and sanitized evidence.
        tracker.apply(.init(.bindSession(event.session), session: event.session), at: date)
    }

    private func scheduleClaudeTranscriptTitleRead(session: HarnessSessionID, transcript: String, root: URL) {
        claudeTranscriptRead?.task.cancel()
        let id = UUID()
        let queue = queue
        let task = Task { [weak self] in
            let title = await Task.detached(priority: .utility) {
                ClaudeTranscriptTitleReader.read(transcriptPath: transcript, session: session, projectsRoot: root)
            }.value
            guard !Task.isCancelled, let title else { return }
            queue.async { [weak self] in
                guard let self, self.claudeTranscriptRead?.id == id,
                      self.claudeSession?.sessionID == session,
                      self.claudeSession?.title.isEmpty == true else { return }
                self.claudeSession?.title = title
                self.claudeTitleFromPrompt = false
                self.onChange()
            }
        }
        claudeTranscriptRead = (id, task)
    }

    public func noteUserInput() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard kind != nil, !terminalHasEnded else { return }
        if ended {
            kind = nil
            capabilities = []
            tracker = TerminalStatusTracker(attentionSequence: tracker.current.attentionSequence)
            onChange()
        } else {
            let previous = tracker.current
            tracker.noteUserInput()
            if tracker.current != previous { onChange() }
        }
    }

    public func terminalEnded() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !terminalHasEnded else { return }
        terminalHasEnded = true
        invalidateClaudePermission()
        stopMonitor()
        if managedClaude, claudeSession != nil {
            claudeSession?.state = .ended
            claudePromptID = nil
            claudeStoppedPromptID = nil
            claudeTranscriptRead?.task.cancel()
            claudeTranscriptRead = nil
        }
        if kind != nil, !ended { ended = true; onChange() }
    }

    func ingressLost() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !terminalHasEnded, !ingressHasLost else { return }
        ingressHasLost = true
        invalidateClaudePermission()
        if let bridge { onOpenCodeMonitoringLost?(bridge.launchID) }
        stopMonitor()
        tracker.apply(ParsedSignal(.monitoring(.lost)), at: Date())
        var evidence = tracker.current.evidence ?? StatusEvidence(source: evidenceSource, event: "ingress.lost")
        evidence.event = "ingress.lost"
        evidence.observedAt = Date()
        evidence.ignoredReason = .monitoringGap
        tracker.apply(.init(.evidence(evidence)))
        onChange()
    }

    private func stopMonitor() {
        bridgeTimer?.cancel(); bridgeTimer = nil
        bridge?.monitoringGap()
        generation = UUID()
        monitoring?.cancel(); monitoring = nil
        if let monitor { Task { await monitor.stop() } }
        monitor = nil
    }

    func checkBridgeHealth(at instant: ContinuousClock.Instant) {
        dispatchPrecondition(condition: .onQueue(queue))
        onLifecycleTick(Date())
        guard bridgeAuthoritative, let observed = bridgeLastObserved,
              observed.duration(to: instant) >= .seconds(15) else { return }
        bridgeLastObserved = nil
        if let bridge { onOpenCodeMonitoringLost?(bridge.launchID) }
        bridge?.monitoringGap()
        tracker.apply(.init(.monitoring(.lost)))
        var evidence = tracker.current.evidence
        evidence?.ignoredReason = .monitoringGap
        if let evidence { tracker.apply(.init(.evidence(evidence))) }
        onChange()
    }

    private func receiveBridge(_ payload: Data, at date: Date) {
        guard kind == .opencode, var bridge, payload.count <= 65_536 else { return }
        let previous = tracker.current
        let previousTabs = nativeTabs, previousAttention = tabAttention
        do {
            let report = try JSONDecoder().decode(OpenCodeBridgeSnapshot.self, from: payload)
            let signals = try bridge.apply(report, at: date)
            self.bridge = bridge
            onBridgeReport(report)
            onOpenCodeReport?(report)
            bridgeAuthoritative = true
            // A valid report proves receipt even when it cannot establish current activity.
            // Replays and malformed reports never reach this lease update.
            bridgeLastObserved = report.disposed == true ? nil : now()
            let turnID = report.sdk == "v2" ? report.turnID : nil
            if report.complete, report.disposed != true {
                if report.rootSessionID != nil { capabilities.insert(.sessionBinding) }
            }
            if report.complete, report.disposed != true {
                if report.bridgeID != turnLaunch {
                    turnLaunch = report.bridgeID
                    settledTurns.removeAll()
                    lastResultTurn = nil
                }
                reportedTurn = turnID
            }
            let result = signals.compactMap { signal -> AgentTurnResult? in
                if case .turnResult(let result) = signal.signal { return result }
                return nil
            }.first
            let announcesOutcome = signals.contains { $0.outcome != nil }
            let turn = turnID.flatMap { id in
                result.map { OpenCodeExecutionPublications.Turn(id: id, result: $0, historyOnly: !announcesOutcome) }
            }
            let deferred = suppressBridgeResult?(report, turn, announcesOutcome) == true
            let duplicate = turnID.map(settledTurns.contains) == true
            for signal in signals {
                if deferred || duplicate {
                    if case .turnResult = signal.signal { continue }
                    if signal.outcome != nil, case .status = signal.signal {
                        if deferred {
                            tracker.apply(.init(.status(.resynchronized(report.activity)), session: signal.session), at: date)
                        }
                        continue
                    }
                }
                tracker.apply(signal, at: date)
                if let id = turnID {
                    if case .turnResult = signal.signal { lastResultTurn = id }
                    if signal.outcome != nil, case .status = signal.signal { rememberSettledTurn(id) }
                }
            }
        } catch {
            let reason = (error as? OpenCodeBridgeState.Rejection)?.reason ?? .invalidSnapshot
            if [.unsupportedSchema, .invalidSnapshot].contains(reason),
               (try? JSONDecoder().decode(BridgeAttribution.self, from: payload))?.bridgeID == bridge.launchID {
                onOpenCodeMonitoringLost?(bridge.launchID)
                bridge.monitoringGap(); self.bridge = bridge
                bridgeAuthoritative = true
                tracker.apply(.init(.monitoring(.lost)), at: date)
            }
            if var evidence = tracker.current.evidence {
                let preservesHealth = tracker.current.monitoring == .lost &&
                    [.snapshotIncomplete, .monitoringGap].contains(evidence.ignoredReason) &&
                    [.staleSequence, .staleSelection, .wrongLaunch].contains(reason)
                if !preservesHealth { evidence.ignoredReason = reason }
                tracker.apply(.init(.evidence(evidence)), at: date)
            }
        }
        if tracker.current != previous || nativeTabs != previousTabs || tabAttention != previousAttention { onChange() }
    }

    private struct BridgeAttribution: Decodable { let bridgeID: UUID }

    private var evidenceSource: StatusEvidence.Source {
        switch kind {
        case .opencode: .openCodeSSE
        case .claudeCode: .claudeHook
        case .codexCLI: .codexNotify
        default: .shell
        }
    }

    private func startMonitor(port: Int, directory: String?) {
        let monitor = OpenCodeMonitor(port: port, session: session, workingDirectory: directory)
        self.monitor = monitor
        let generation = generation
        let queue = queue
        let signals = monitorSignals
        monitoring = Task { [weak self] in
            let stream = if let signals { await signals(monitor) } else { await monitor.signals() }
            for await signal in stream {
                guard !Task.isCancelled else { break }
                let application = QueuedStatusApplication()
                let applied = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        application.install(continuation)
                        queue.async { [weak self] in
                            application.apply {
                                guard let self, self.generation == generation, self.kind == .opencode,
                                      !self.ended, !self.terminalHasEnded else { return }
                                self.receive(signal, at: Date())
                            }
                        }
                    }
                } onCancel: { application.cancel() }
                if !applied { break }
            }
            await monitor.stop()
        }
    }
}

/// One outstanding queue application; cancellation never needs the terminal queue to run.
private final class QueuedStatusApplication: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var completed = false

    func install(_ value: CheckedContinuation<Bool, Never>) {
        lock.withLock {
            if completed { value.resume(returning: false) }
            else { continuation = value }
        }
    }

    func apply(_ body: () -> Void) {
        let value = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard !completed else { return nil }
            completed = true
            defer { continuation = nil }
            return continuation
        }
        guard let value else { return }
        body()
        value.resume(returning: true)
    }

    func cancel() {
        lock.withLock {
            guard !completed else { return }
            completed = true
            continuation?.resume(returning: false)
            continuation = nil
        }
    }
}
