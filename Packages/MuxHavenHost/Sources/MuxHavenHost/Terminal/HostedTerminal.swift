import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore
import MuxHavenIngress
import SwiftTerm
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The exact wait a resolving Stop retired, plus whether one queued item was
/// committed. A cleared wait is returned even when the queue is empty so the
/// Host can release its helper/watch with the exact request identity.
struct ClaudeStopDequeueResult: Equatable {
    let dequeued: Bool
    let clearedRequestID: UUID?
}

/// The unchecked boundary is this serial queue; no emulator or process reference escapes it.
final class HostedTerminal: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MuxHaven.hosted-terminal")
    private var state: State?
    private let sourceEndAdmission: HostSourceEndAdmission
    let changes: AsyncStream<Void>
    let initialSession: TerminalSession
    typealias Write = @Sendable ([UInt8], @escaping @Sendable (Result<Int, LocalProcessError>) -> Void) -> Void

    init(spec: TerminalLaunchSpec, appearance: TerminalAppearance? = nil, id: TerminalSessionID = TerminalSessionID(), runtime: HostRuntime? = nil, routes: TerminalIngressRoutes? = nil,
         resolvedStartup: URL? = nil, openCodeRuntime: OpenCodeRuntime? = nil, startupArguments: HarnessStartupArguments? = nil,
         launchHook: URL? = nil, monitorSession: URLSession = .shared,
         onOpenCodeReport: (@Sendable (TerminalSessionID, OpenCodeBridgeSnapshot) -> Void)? = nil,
         onOpenCodeMonitoringLost: (@Sendable (TerminalSessionID, UUID) -> Void)? = nil, baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
         control: OpenCodeBridgeControlServer? = nil, controlRoutes: OpenCodeControlRoutes? = nil,
         agentMessaging: AgentMessagingLaunch? = nil, agentMessagingSkill: URL? = nil,
         write: Write? = nil) throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = stream
        let queue = queue
        let sourceEndAdmission = HostSourceEndAdmission()
        self.sourceEndAdmission = sourceEndAdmission
        let launched = try queue.sync {
            let state = try State(spec: spec, queue: queue, changes: continuation, appearance: appearance, id: id, runtime: runtime, routes: routes,
                                  resolvedStartup: resolvedStartup, openCodeRuntime: openCodeRuntime, startupArguments: startupArguments,
                                  launchHook: launchHook, monitorSession: monitorSession, onOpenCodeReport: onOpenCodeReport,
                                  onOpenCodeMonitoringLost: onOpenCodeMonitoringLost, baseEnvironment: baseEnvironment, control: control, controlRoutes: controlRoutes,
                                  sourceEndAdmission: sourceEndAdmission, agentMessaging: agentMessaging,
                                  agentMessagingSkill: agentMessagingSkill)
            return (state, state.session)
        }
        state = launched.0
        state?.write = write
        initialSession = launched.1
    }

    deinit {
        // The last input closure can release us on this queue; never synchronously join it.
        let state = state
        queue.async { state?.finish() }
    }

    func snapshot() -> TerminalSession { queue.sync { state!.session } }

    /// Deterministic test access on the terminal's own serial queue. It never
    /// escapes the state; tests use it only to interleave attach/detach with the
    /// production queue and to inspect the exact attachment records.
    func withStateForTesting<T>(_ body: (State) throws -> T) rethrows -> T {
        try queue.sync { try body(state!) }
    }

    /// The canonical emulator grid for a read-only remote attach. The Host, not a viewer,
    /// owns these dimensions; remote viewers never resize the PTY. Invalid dimensions are
    /// reported as nil rather than substituted, so the caller fails visibly.
    func currentGrid() -> TerminalGrid? {
        queue.sync {
            guard let state else { return nil }
            let size = state.getWindowSize()
            return try? TerminalGrid(columns: Int(size.ws_col), rows: Int(size.ws_row))
        }
    }

    /// Fresh managed resume evidence for the reviewed conversation. The target
    /// waits for this outside attach/input; a seeded snapshot or launch argument
    /// alone never proves that `--resume` found the session.
    func managedClaudeResumeEvidenceMatches(_ expected: HarnessSessionID) -> Bool? {
        queue.sync { state?.statusRouter.claudeResumeEvidenceMatches(expected) ?? nil }
    }
    func attach(openCodeNativeTabsRevision: Int? = nil) -> TerminalAttachment { queue.sync { state!.attach(openCodeNativeTabsRevision: openCodeNativeTabsRevision) } }
    /// A read-only observer for a network viewer. It renders the Host's canonical
    /// presentation but never enters the local OpenCode tab-presentation negotiation,
    /// takes focus or changes the local grid/metadata. A separately approved control
    /// grant still addresses this exact attachment through the shared coordinator.
    func attachPassive(onEnd: @escaping @Sendable () -> Void) throws -> TerminalAttachment {
        try queue.sync { try state!.attachPassive(onEnd: onEnd) }
    }
    func attachAwaitingPresentation(openCodeNativeTabsRevision revision: Int?) async throws -> TerminalAttachment {
        let id = UUID(), cancellation = OpenCodeTabCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !cancellation.isCancelled, let state else {
                        continuation.resume(throwing: revision == 1 ? TerminalHostError.openCodeTabs(.unavailable) : HostFailureDiagnostics.notRunning("attach.stateOrCancellation", terminal: initialSession.id, attachment: id)); return
                    }
                    _ = state.attach(id: id, openCodeNativeTabsRevision: revision) { continuation.resume(with: $0) }
                }
            }
        } onCancel: {
            cancellation.cancel()
            queue.async { [weak self] in self?.state?.detach(id) }
        }
    }
    func setTabsPresentation(attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) throws {
        try queue.sync {
            guard let state, let attachment = state.attachments[attachmentID], attachment.admitted else { throw OpenCodeTabError.cancelled }
            guard attachment.openCodeNativeTabsRevision == 1 else { throw OpenCodeTabError.unsupported }
            state.setTabsPresentation(attachmentID, bridgeID: bridgeID, layoutGeneration: layoutGeneration, reportSequence: reportSequence, ready: ready)
        }
    }
    func detach(_ id: UUID) { queue.sync { state!.detach(id) } }
    func setFocus(_ id: UUID, focused: Bool) { queue.sync { state!.setFocus(id, focused: focused) } }

    /// Synchronously fences future admitted input, then discards queued bytes
    /// for the previous epoch. An already submitted kernel write still reports
    /// its own result and is never replayed.
    func controlInputBarrier(epoch: UUID?, attachment: UUID?, bounded: Bool = true,
                             remoteAdmission: RemoteEffectAdmission? = nil) {
        queue.sync {
            state?.controlInputBarrier(epoch: epoch, attachment: attachment,
                                       bounded: bounded, remoteAdmission: remoteAdmission)
        }
    }

    /// Preserves the exact control epoch at a presentation cut while discarding queued
    /// predecessor-lane input. Focus and the monotone sequence stay unchanged.
    func cutControlInput(epoch: UUID, attachment: UUID,
                         remoteAdmission: RemoteEffectAdmission? = nil) {
        queue.sync {
            state?.cutControlInput(epoch: epoch, attachment: attachment,
                                   remoteAdmission: remoteAdmission)
        }
    }

    /// Test-only evidence for the exact epoch/attachment gate used by the
    /// permission verdict commit. The production commit reads the same state
    /// inside its terminal-queue turn.
    func controlIsCurrentForTesting(epoch: UUID, attachment: UUID) -> Bool {
        queue.sync {
            state?.controlIsCurrent(epoch: epoch, attachment: attachment) ?? false
        }
    }

    func admitControlInput(epoch: UUID, attachment: UUID, event: RemoteInputEvent,
                           completion: (@Sendable (Result<Void, any Error>) -> Void)? = nil) throws {
        try queue.sync {
            guard let state else { throw TerminalHostError.notRunning }
            try state.admitControlInput(epoch: epoch, attachment: attachment,
                                        event: event, completion: completion)
        }
    }
    func setClaudePermissionObserver(
        _ observer: (@Sendable (ClaudePermissionChange, TerminalSessionID) -> Void)?
    ) {
        queue.sync { state?.claudePermissionObserver = observer }
    }
    @discardableResult
    func offerClaudePermission(requestID: UUID, event: ClaudeManagedEvent,
                               detail: ClaudePermissionDetail, acknowledge: () -> Bool) -> Bool {
        queue.sync {
            guard let state else { return false }
            return state.statusRouter.offerClaudePermission(
                requestID: requestID, event: event, detail: detail, acknowledge: acknowledge)
        }
    }
    func currentClaudePermission() -> ClaudePermissionRequest? {
        queue.sync { state?.statusRouter.managedClaudePermission?.request }
    }
    func currentClaudeQuestion() -> TerminalStatusRouter.PendingClaudeQuestion? {
        queue.sync { state?.statusRouter.managedClaudeQuestion }
    }
    func claudePeerState() -> (binding: TerminalStatusRouter.ClaudeBinding, agent: AgentStatus, wait: UUID?)? {
        queue.sync {
            guard let state, state.session.process.isLive,
                  let binding = state.statusRouter.liveClaudeBinding,
                  let agent = state.statusRouter.activity?.status.agent else { return nil }
            return (binding, agent, state.statusRouter.managedClaudePermission?.requestID
                    ?? state.statusRouter.managedClaudeQuestion?.requestID)
        }
    }
    func withClaudeNoticeOrigin(_ binding: TerminalStatusRouter.ClaudeBinding, wait: UUID?,
                               submit: () throws -> Void) rethrows -> Bool {
        try queue.sync {
            guard let state, state.session.process.isLive,
                  state.statusRouter.liveClaudeBinding == binding else { return false }
            if let wait {
                let router = state.statusRouter
                guard router.activity?.status.agent == .waitingForInput,
                      (router.managedClaudePermission?.requestID ?? router.managedClaudeQuestion?.requestID) == wait
                else { return false }
            }
            try submit()
            return true
        }
    }
    @discardableResult
    func offerClaudeQuestion(requestID: UUID, event: ClaudeManagedEvent,
                             detail: ClaudeQuestionDetail, acknowledge: () -> Bool) -> Bool {
        queue.sync {
            guard let state else { return false }
            return state.statusRouter.offerClaudeQuestion(
                requestID: requestID, event: event, detail: detail, acknowledge: acknowledge)
        }
    }
    @discardableResult
    func answerClaudeQuestion(requestID: UUID, answers: [String],
                              commit: (ClaudePermissionIngress.QuestionAnswers) -> Bool) -> Bool {
        queue.sync {
            state?.statusRouter.answerClaudeQuestion(
                requestID: requestID, answers: answers, commit: commit) ?? false
        }
    }

    /// A resolving Stop may arrive before its status frame. When it matches the
    /// exact current launch/session/prompt wait, apply that same Stop once so
    /// the wait is retired, then drain the already-verified queue item. An
    /// unrelated or stale Stop never retires another wait.
    func withCurrentClaudeStopSession(_ event: ClaudeManagedEvent,
                                      binding: TerminalStatusRouter.ClaudeBinding,
                                      dequeue: () -> Bool) -> ClaudeStopDequeueResult {
        queue.sync {
            guard let state, state.session.process.isLive,
                  let activity = state.session.activity, activity.harness == .claudeCode,
                  !activity.ended, activity.status.boundSession == event.session,
                  activity.status.monitoring != .lost,
                  let managed = state.statusRouter.managedClaudeSession,
                  managed.sessionID == event.session, managed.state != .ended else {
                return ClaudeStopDequeueResult(dequeued: false, clearedRequestID: nil)
            }
            let router = state.statusRouter
            guard router.liveClaudeBinding == binding else {
                return ClaudeStopDequeueResult(dequeued: false, clearedRequestID: nil)
            }
            let cleared = router.managedClaudePermission?.requestID ?? router.managedClaudeQuestion?.requestID
            guard router.receiveManagedClaudeStop(event) else {
                return ClaudeStopDequeueResult(dequeued: false, clearedRequestID: nil)
            }
            guard router.managedClaudePermission == nil,
                  router.managedClaudeQuestion == nil,
                  let current = state.session.activity,
                  current.status.agent != .waitingForInput else {
                return ClaudeStopDequeueResult(dequeued: false, clearedRequestID: cleared)
            }
            return ClaudeStopDequeueResult(dequeued: dequeue(), clearedRequestID: cleared)
        }
    }
    /// Writes the exact helper decision inside the terminal queue, then clears
    /// the confirmation state only if that write succeeded. A network/control
    /// watch passes its bound epoch and attachment: the commit runs only while
    /// that exact grant still owns the terminal turn.
    @discardableResult
    func answerClaudePermission(requestID: UUID, decision: ClaudePermissionDecision,
                                expectedControlEpoch: UUID? = nil,
                                attachment: UUID? = nil,
                                commit: () -> Bool) -> Bool {
        queue.sync {
            guard let state else { return false }
            return state.statusRouter.answerClaudePermission(
                requestID: requestID, decision: decision
            ) {
                guard state.controlIsCurrent(epoch: expectedControlEpoch,
                                             attachment: attachment) else { return false }
                return commit()
            }
        }
    }
    func revokeClaudePermission(requestID: UUID) {
        queue.sync { state?.statusRouter.clearClaudePermission(requestID) }
    }
    func setAppearance(_ appearance: TerminalAppearance) { queue.sync { state!.setAppearance(appearance) } }
    func terminate() throws {
        try queue.sync {
            guard !sourceEndAdmission.hasContextPublication else { throw SourceEndAdmissionFailure(issue: .staleReview) }
            try state!.terminate()
        }
    }

    /// Probe variant used by the owner path when it needs the exact submission
    /// result. A terminal that already ended or is already terminating reports
    /// false.
    func terminateReportingSubmission() throws -> Bool {
        try queue.sync {
            guard !sourceEndAdmission.hasContextPublication else { throw SourceEndAdmissionFailure(issue: .staleReview) }
            return try state!.terminateReportingSubmission()
        }
    }

    /// Read the live facts and their stamp from one terminal-queue turn.
    func liveSourceEndState() -> HostSourceEndLiveState {
        queue.sync {
            HostSourceEndLiveState(session: state!.sourceEndSnapshot(),
                                   stamp: sourceEndAdmission.currentStamp,
                                   processEndObserved: state!.processEndObserved)
        }
    }

    func armSourceEndAdmission(_ identity: HostSourceEndAdmission.Identity,
                               expectedStamp: UInt64) throws {
        try queue.sync { try sourceEndAdmission.arm(identity, expectedStamp: expectedStamp) }
    }

    func beginContextPublication(_ identity: HostSourceEndAdmission.Identity,
                                 expectedStamp: UInt64) throws -> HostSourceEndCommitment {
        try queue.sync {
            guard let state, state.session.process == .running, identity.terminalID == state.session.id else {
                throw SourceEndAdmissionFailure(issue: .staleReview)
            }
            try sourceEndAdmission.beginContextPublication(identity, expectedStamp: expectedStamp)
            state.beginContextPublication()
            return HostSourceEndCommitment(identity: identity, admission: sourceEndAdmission)
        }
    }

    func finishContextPublication(_ identity: HostSourceEndAdmission.Identity) {
        queue.sync {
            guard sourceEndAdmission.finishContextPublication(identity) else { return }
            state?.finishContextPublication()
        }
    }

    var sourceEndAdmissionForCommitment: HostSourceEndAdmission { sourceEndAdmission }

    /// The permit check and the PTY effect submission run in the same terminal
    /// queue turn and under the same admission lock. No actor, Task or queue hop
    /// can intervene.
    func terminateAdmitted(_ identity: HostSourceEndAdmission.Identity) throws {
        try queue.sync {
            guard let state else { return }
            try sourceEndAdmission.submit(identity) {
                guard state.session.process.isLive else { return }
                try state.terminate()
            }
        }
    }
    /// A retained ended screen can still have a client that needs its in-memory
    /// presentation. Retirement must refuse that attachment as well.
    var hasAttachments: Bool { queue.sync { !(state?.attachments.isEmpty ?? true) } }
    func resize(columns: Int, rows: Int) throws { try queue.sync { try state!.resize(columns: columns, rows: rows) } }
    func preview(lines: Int) -> [String] { queue.sync { state!.preview(lines: lines) } }

    func performTabOperation(attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64,
                             operation: OpenCodeTabOperation) async throws {
        let id = UUID(), cancellation = OpenCodeTabCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [self] in
                    guard !cancellation.isCancelled else { continuation.resume(throwing: OpenCodeTabError.cancelled); return }
                    guard let state, state.session.process.isLive else { continuation.resume(throwing: OpenCodeTabError.unavailable); return }
                    let command = OpenCodeTabCommand(id: id, bridgeID: bridgeID, layoutGeneration: layoutGeneration,
                        sequence: 0, operation: operation)
                    state.beginTabCommand(command, attachmentID: attachmentID) { result in
                        continuation.resume(with: result.mapError { $0 as any Error })
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
            queue.async { [weak self] in self?.state?.cancelTabCommand(id) }
        }
    }

    /// The Host drives the replacement TUI's tabs before any UI attachment exists.
    func performSystemTabOperation(bridgeID: UUID, layoutGeneration: UInt64,
                                   operation: OpenCodeTabOperation) async throws {
        let id = UUID(), cancellation = OpenCodeTabCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [self] in
                    guard !cancellation.isCancelled else { continuation.resume(throwing: OpenCodeTabError.cancelled); return }
                    guard let state, state.session.process.isLive else { continuation.resume(throwing: OpenCodeTabError.unavailable); return }
                    let command = OpenCodeTabCommand(id: id, bridgeID: bridgeID, layoutGeneration: layoutGeneration,
                        sequence: 0, operation: operation)
                    state.beginSystemTabCommand(command) { result in
                        continuation.resume(with: result.mapError { $0 as any Error })
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
            queue.async { [weak self] in self?.state?.cancelTabCommand(id) }
        }
    }

    func currentNativeTabs() -> OpenCodeNativeTabsState? {
        queue.sync { state?.nativeTabsState() }
    }

    func currentOpenCodeLaunchContext() -> OpenCodeLaunchContext? {
        queue.sync { state?.acceptedLaunchContext() }
    }

    func surfaceHistory() -> SurfaceStatusHistory? {
        queue.sync { state?.surfaceHistory() }
    }

    func adoptSurfaceHistory(_ history: SurfaceStatusHistory) -> Bool {
        queue.sync { state?.adoptSurfaceHistory(history) ?? false }
    }

    func connectExecutionPublications(_ publications: OpenCodeExecutionPublications, id: TerminalSessionID) {
        queue.sync {
            state?.statusRouter.suppressBridgeResult = { [weak publications] report, turn, announcesOutcome in
                publications?.suppress(.init(terminalID: id, bridgeID: report.bridgeID), report: report,
                                        turn: turn, announcesOutcome: announcesOutcome) == true
            }
        }
        publications.install(id) { [weak self] launch, result in
            guard let self else { return false }
            return queue.sync {
                guard let state, state.session.process.isLive else { return false }
                return state.statusRouter.publishObservedResult(result, bridgeID: launch.bridgeID)
            }
        }
    }

    func pasteInput(_ bytes: [UInt8]) throws {
        try queue.sync {
            guard let state else { throw HostFailureDiagnostics.notRunning("pasteInput.state", terminal: initialSession.id) }
            try state.enqueuePaste(bytes)
        }
    }

    func sendInput(_ bytes: [UInt8]) async throws {
        let submittedAt = DispatchTime.now().uptimeNanoseconds
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard let state, state.session.process == .running else {
                    continuation.resume(throwing: HostFailureDiagnostics.notRunning("sendInput.state", terminal: initialSession.id, state: state?.session.process))
                    return
                }
                state.sendInput(bytes, submittedAt: submittedAt, completion: continuation)
            }
        }
    }

    /// All state, delegate callbacks and delayed encodes run on `queue` (never direct delivery).
    final class State: LocalProcessDelegate, @unchecked Sendable {
        let queue: DispatchQueue
        let screen: CanonicalScreen
        var process: LocalProcess!
        var session: TerminalSession
        let changes: AsyncStream<Void>.Continuation
        private var baseAppearance: TerminalAppearance?
        private var appliedAppearance: TerminalAppearance?
        struct Attachment {
            var openCodeNativeTabsRevision: Int?
            let continuation: AsyncStream<PresentationUpdate>.Continuation
            var encoder = PresentationEncoder()
            var needsResync = true
            var admitted = false
            /// A network observer renders canonical presentation without owning the
            /// local OpenCode tab strip, local focus or geometry.
            var onPassiveEnd: (@Sendable () -> Void)?
            var passive: Bool { onPassiveEnd != nil }
            /// Monotonic event counter for passive attachments. Starts at 1 for the
            /// initial reset and advances for every attempted delivery. A dropped
            /// event retires the attachment; there is no replay or replacement reset.
            var passiveSequence: UInt64 = 0
        }
        var attachments: [UUID: Attachment] = [:]
        private var focusedAttachments: Set<UUID> = []
        private var encodeScheduled = false
        private var presentationCadence = PresentationCadence()
        private let performanceTrace: PresentationPerformanceTrace
        private var finished = false
        private var writes = TerminalWriteQueue()
        var write: Write?
        private var writeFailed = false
        /// Admitted control input is ordered separately from ordinary local
        /// input so a revoked grant can discard its queued bytes. The active
        /// kernel write remains charged until it reports completion.
        private var controlInputEpoch: UUID?
        private var controlInputAttachment: UUID?
        private var remoteAdmission: RemoteEffectAdmission?
        private var controlInputBounded = true
        private struct ControlInputOperation {
            let epoch: UUID
            let attachment: UUID
            let event: RemoteInputEvent
            let completion: (@Sendable (Result<Void, any Error>) -> Void)?
            var charge: Int {
                if case .input(let bytes) = event { return max(1, bytes.count) }
                return 16
            }
        }
        private var controlInputQueue: [ControlInputOperation] = []
        private var activeControlInput: UUID?
        private var controlInputBytes: [UUID: Int] = [:]
        private var lastActivity: ContinuousClock.Instant?
        private(set) var terminationMaster: Int32 = -1
        private(set) var terminationError: Int32?
        private var terminationTimer: DispatchSourceTimer?
        private var terminationStarted: ContinuousClock.Instant?
        private var childReaped = false

        /// Positive observation for the owning provenance writer. Forced
        /// handoff leaves this false even while the terminal is `.terminating`.
        var processEndObserved: Bool { childReaped }
        private var teardownLifetime: State?
        private let control: OpenCodeBridgeControlServer?
        private let controlRoutes: OpenCodeControlRoutes?
        private var controlPeer: UUID?
        private var controlBridge: UUID?
        private var commandOwner: (id: UUID, attachmentID: UUID)?
        /// The Host's own switch setup is the only non-attachment tab command owner.
        private var systemCommand: UUID?
        private var commandTimer: DispatchSourceTimer?
        private lazy var tabCommands = OpenCodeTabCommandCoordinator(queue: queue, current: { [weak self] in
            guard let self else { return .init(tabs: nil, attention: nil, peer: nil, authorized: false) }
            let attachmentAuthorized = self.commandOwner.map { self.attachments[$0.attachmentID] != nil } ?? false
            return .init(tabs: self.statusRouter.nativeTabs, attention: self.statusRouter.tabAttention,
                peer: self.controlPeer, authorized: attachmentAuthorized || self.systemCommand != nil)
        }, send: { [weak self] message, peer in
            guard let self, let control = self.control, self.controlPeer == peer else { throw OpenCodeTabError.unavailable }
            try control.send(message, to: peer)
        }, deadline: { [weak self] id, until in self?.scheduleCommandDeadline(id, until: until) })
        private struct Admission {
            let attachment: TerminalAttachment
            let until: Date
            let completion: (@Sendable (Result<TerminalAttachment, any Error>) -> Void)?
        }
        private var admissions: [UUID: Admission] = [:]
        private var presentationTimer: DispatchSourceTimer?
        private var presentationDeadline: Date?
        private var pendingPresentationMode: OpenCodeTabPresentationMode?
        private lazy var tabPresentation = OpenCodeTabPresentation(queue: queue, peer: { [weak self] in self?.controlPeer },
            send: { [weak self] message, peer in
                guard let self, let control = self.control, self.controlPeer == peer else { throw OpenCodeTabError.unavailable }
                try control.send(message, to: peer)
            }, modeChanged: { [weak self] in self?.pendingPresentationMode = $0 },
            deadline: { [weak self] in self?.presentationDeadline = $0 })
        private let routes: TerminalIngressRoutes?
        private let managedResumeSession: HarnessSessionID?
        /// A Host-created dedicated Claude launch; never a user-typed shell command.
        private let managedClaudeLaunch: Bool
        var claudePermissionObserver: (@Sendable (ClaudePermissionChange, TerminalSessionID) -> Void)?
        private var managedLaunchIdentity: UUID?
        private let sourceEndAdmission: HostSourceEndAdmission
        private var sourceEndHarness: HarnessKind
        private var recoveryHarnessIsShutdownFallback = false
        private var contextStatusPending = false
        private var publicationLaunchContext: OpenCodeLaunchContext?
        private let monitorSession: URLSession
        private let onOpenCodeReport: (@Sendable (TerminalSessionID, OpenCodeBridgeSnapshot) -> Void)?
        private let onOpenCodeMonitoringLost: (@Sendable (TerminalSessionID, UUID) -> Void)?
        fileprivate lazy var statusRouter = TerminalStatusRouter(queue: queue, session: monitorSession, onLifecycleTick: { [weak self] date in
            self?.tabPresentation.lifecycleTick(at: date); self?.drainTabPresentation()
        }, onBridgeReport: { [weak self] report in
            self?.acceptedBridgeReport(report)
        }, onOpenCodeReport: { [weak self] report in
            guard let self else { return }; self.onOpenCodeReport?(self.session.id, report)
        }, onOpenCodeMonitoringLost: { [weak self] bridge in
            guard let self else { return }; self.onOpenCodeMonitoringLost?(self.session.id, bridge)
        }, onClaudePermissionChange: { [weak self] change in
            guard let self, let observer = self.claudePermissionObserver else { return }
            observer(change, self.session.id)
        }) { [weak self] in
            self?.statusChanged()
        }

        init(spec: TerminalLaunchSpec, queue: DispatchQueue, changes: AsyncStream<Void>.Continuation,
             appearance: TerminalAppearance? = nil,
              id: TerminalSessionID = TerminalSessionID(),
               runtime: HostRuntime? = nil,
               routes: TerminalIngressRoutes? = nil,
               resolvedStartup: URL? = nil, openCodeRuntime: OpenCodeRuntime? = nil, startupArguments: HarnessStartupArguments? = nil,
               launchHook: URL? = nil, monitorSession: URLSession = .shared,
             onOpenCodeReport: (@Sendable (TerminalSessionID, OpenCodeBridgeSnapshot) -> Void)? = nil,
             onOpenCodeMonitoringLost: (@Sendable (TerminalSessionID, UUID) -> Void)? = nil,
             baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
             control: OpenCodeBridgeControlServer? = nil, controlRoutes: OpenCodeControlRoutes? = nil,
             sourceEndAdmission: HostSourceEndAdmission = HostSourceEndAdmission(),
             performanceTrace: PresentationPerformanceTrace = PresentationPerformanceTrace(),
             agentMessaging: AgentMessagingLaunch? = nil, agentMessagingSkill: URL? = nil,
             acquireMaster: (LocalProcess) -> Result<Int32?, LocalProcessError> = { $0.duplicatePrimaryDescriptor() }) throws {
            try Self.validateLaunch(spec)
            self.control = control; self.controlRoutes = controlRoutes
            self.queue = queue
            self.changes = changes
            self.routes = routes
            self.sourceEndAdmission = sourceEndAdmission
            self.performanceTrace = performanceTrace
            self.managedResumeSession = spec.startup?.resumeSessionID
            self.managedClaudeLaunch = spec.startup?.harness == .claudeCode
            self.monitorSession = monitorSession
            self.onOpenCodeReport = onOpenCodeReport; self.onOpenCodeMonitoringLost = onOpenCodeMonitoringLost
            session = TerminalSession(id: id, title: AttentionText.sanitize(spec.title), workingDirectory: spec.workingDirectory,
                                      harness: spec.harness, openCodeConfiguration: spec.openCodeConfiguration,
                                      claudeCodeSession: spec.claudeCodeSession)
            sourceEndHarness = session.recoveryHarness ?? session.harness
            baseAppearance = appearance
            let initialAppearance = appearance?.resolvingBackground(for: spec.startup?.harness ?? spec.harness)
            appliedAppearance = initialAppearance
            screen = try CanonicalScreen(columns: spec.columns, rows: spec.rows, appearance: initialAppearance)
            process = LocalProcess(delegate: self, dispatchQueue: queue)
            process.drainTimeout = TerminalLimits.finalDrainTimeout
            screen.onSynchronizedOutputEnded { [weak self] in
                // The watchdog calls under the terminal lock on its own queue, even after exit.
                // Hop asynchronously so it never waits for our queue while holding that lock.
                guard let self else { return }
                self.queue.async { [weak self] in self?.scheduleEncode() }
            }
            var environment = HarnessLaunchEnvironment.make(spec, base: baseEnvironment)
            // Only a local-controlled PTY launch receives this terminal
            // lifetime's credential. An owned OpenCode service generation
            // receives its own separate service credential at spawn.
            environment.removeValue(forKey: MuxHavenEnvironment.agentMessagingSocket)
            environment.removeValue(forKey: MuxHavenEnvironment.agentMessagingToken)
            if let agentMessaging {
                environment[MuxHavenEnvironment.agentMessagingSocket] = agentMessaging.socketURL.path
                environment[MuxHavenEnvironment.agentMessagingToken] = agentMessaging.token
            }
            if let agentMessagingSkill {
                // Preserve any selected or inline configuration; a malformed
                // document is left unchanged by the injector.
                OpenCodeAgentMessageConfiguration.injectSkill(
                    path: agentMessagingSkill.path, into: &environment)
            }
            environment.removeValue(forKey: ClaudePermissionIngress.hostIdentityEnvironmentKey)
            // Only the real dedicated Claude launch receives the Host's audited
            // process identity. Without a verifiable identity the helper stays
            // silent and Claude keeps its genuine TUI confirmation.
            if managedClaudeLaunch, let identity = ClaudePermissionIngress.localHostIdentity() {
                environment[ClaudePermissionIngress.hostIdentityEnvironmentKey] = identity
            }
            environment.removeValue(forKey: "MUXHAVEN_OPENCODE_CONFIG")
            if let reference = spec.openCodeConfiguration {
                try OpenCodeConfigurationFile.validate(path: reference.path)
                environment["MUXHAVEN_OPENCODE_CONFIG"] = reference.path
            }
            environment["PWD"] = spec.workingDirectory
            environment["TERM"] = "xterm-256color"
            environment["COLORTERM"] = "truecolor"
            environment["MUXHAVEN_TERMINAL_ID"] = session.id.rawValue.uuidString
            if let runtime { environment[MuxHavenEnvironment.openCodeServiceSocket] = runtime.openCodeServiceSocket.path }
            var launchSpec = spec
            var directStart: ShellIntegrationEvent?
            var integrationEnvironment: [String: String] = [:]
            // A managed v2 resume uses the same environment that proved its identity.
            // Login startup files could otherwise switch OPENCODE_DB after validation.
            let verifiedV2Resume = openCodeRuntime?.profile?.isV2 == true && spec.startup?.resumeSessionID != nil
            // A managed Claude terminal is dedicated: Claude runs as the PTY
            // program with the generated private settings. The shell wrapper is
            // not used, and typed `claude` in a normal shell is never adopted.
            if let runtime, spec.shellIntegrationEnabled != false, spec.directHarnessStartup != true,
               !verifiedV2Resume, !self.managedClaudeLaunch {
                var shellSpec = spec
                if spec.startup != nil { shellSpec.harness = .shell }
                integrationEnvironment = try ZshIntegration.environment(environment, spec: shellSpec, runtime: runtime,
                    terminalDirectory: runtime.terminalDirectory(id))
                environment.merge(integrationEnvironment) { _, new in new }
            }
            if let startup = spec.startup {
                guard let runtime, let resolvedStartup, HarnessLocator.executableURL(resolvedStartup.path) != nil,
                      let startupArguments else { throw TerminalHostError.launchFailed("Startup executable or arguments are unavailable") }
                environment.removeValue(forKey: MuxHavenEnvironment.startup)
                if !integrationEnvironment.isEmpty {
                    environment[MuxHavenEnvironment.startup] = startupArguments.encoded
                    if let openCodeRuntime { environment["MUXHAVEN_OPENCODE_STARTUP_EXECUTABLE"] = openCodeRuntime.executable.path }
                } else {
                    guard let hook = launchHook, ZshIntegration.validHook(hook) else { throw TerminalHostError.launchFailed("Harness hook is unavailable") }
                    let directory = try runtime.terminalDirectory(id)
                    var context = HarnessLaunchContext(runtimeDirectory: directory, statusSocket: runtime.socket,
                        hookExecutable: hook, harnessExecutable: resolvedStartup.path)
                    context.environment = environment
                    context.claudeResumesSession = startup.harness == .claudeCode && startup.resumeSessionID != nil
                    // The skill and its one narrow Bash rule exist only when the
                    // Host-bound messaging listener is active for this launch.
                    context.claudeAgentMessaging = startup.harness == .claudeCode && agentMessaging != nil
                    if startup.harness == .opencode {
                        guard let openCodeRuntime, let profile = openCodeRuntime.profile else { throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue) }
                        context.openCodeProfile = profile
                    }
                    if startup.harness == .codexCLI {
                        guard environment["CODEX_HOME", default: ""].isEmpty,
                              let home = environment["HOME"], home.hasPrefix("/"), !home.utf8.contains(0) else {
                            throw TerminalHostError.launchFailed("Codex notify configuration location is unverified")
                        }
                        context.codexNotifyConfiguration = CodexNotifyConfiguration.read(from: URL(fileURLWithPath: home).appendingPathComponent(".codex/config.toml"))
                    }
                    let launch: HarnessLaunch
                    do {
                        switch startup.harness {
                        case .claudeCode: launch = try ClaudeCodeAdapter.launch(terminalID: id, context: context)
                        case .codexCLI: launch = try CodexAdapter.launch(terminalID: id, context: context)
                        case .opencode: launch = try OpenCodeAdapter.launch(terminalID: id, context: context)
                        case .shell: throw TerminalHostError.launchFailed("Startup requires an agent harness")
                        }
                        #if canImport(Darwin)
                        let writer = try IngressDirectory(directory, create: false)
                        for file in launch.generatedFiles { try writer.writePrivateFile(file, until: .now + .seconds(1)) }
                        if let plugin = launch.pluginDirectory { try writer.writeOpenCodePlugin(plugin, until: .now + .milliseconds(250)) }
                        if let plugin = launch.claudePluginDirectory {
                            try Self.writeClaudePlugin(plugin, terminalDirectory: writer.url,
                                                       until: .now + .seconds(1))
                        }
                        if let openCodeRuntime, let rawBridge = launch.environment["MUXHAVEN_OPENCODE_BRIDGE_ID"], let bridge = UUID(uuidString: rawBridge) {
                            try writer.writePrivateFile(OpenCodeExecution.file(runtime: openCodeRuntime, bridge: bridge, directory: writer.url), until: .now + .milliseconds(250))
                        }
                        #endif
                    } catch let failure as TerminalHostError { throw failure }
                    catch let issue as OpenCodeLaunchIssue { throw TerminalHostError.launchFailed(issue.rawValue) }
                    catch {
                        if startup.harness == .opencode { throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.preparationFailed.rawValue) }
                        throw TerminalHostError.launchFailed("Harness launch arguments unavailable: \(error)")
                    }
                    launchSpec.executable = launch.executable
                    launchSpec.arguments = launch.arguments + Array(startupArguments.argv.dropFirst())
                    launchSpec.argv0 = nil
                    environment.merge(launch.environment) { _, new in new }
                    environment[MuxHavenEnvironment.hook] = hook.path
                    environment[MuxHavenEnvironment.terminalRuntime] = directory.path
                    let port = startup.harness == .opencode ? launch.arguments.firstIndex(of: "--port").flatMap { index in
                        launch.arguments.indices.contains(index + 1) ? Int(launch.arguments[index + 1]) : nil
                    } : nil
                    if startup.harness == .opencode, let reference = spec.openCodeConfiguration {
                        environment["OPENCODE_CONFIG"] = reference.path
                    }
                    if startup.harness == .opencode, let openCodeRuntime {
                        environment["MUXHAVEN_OPENCODE_PROFILE"] = openCodeRuntime.profile?.rawValue
                        environment["MUXHAVEN_OPENCODE_VERSION"] = openCodeRuntime.version
                    }
                    if startup.harness == .opencode, let openCodeRuntime {
                        try openCodeRuntime.validateExecutable()
                        guard let bridge = environment["MUXHAVEN_OPENCODE_BRIDGE_ID"] else { throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.preparationFailed.rawValue) }
                        let argv = [openCodeRuntime.profile?.isV2 == true ? "opencode-exec-v3" : "opencode-exec-v2", bridge, "--", launch.executable] + launchSpec.arguments
                        launchSpec.executable = hook.path
                        launchSpec.arguments = argv
                        if openCodeRuntime.profile?.isV2 == true {
                            launchSpec.executable = "/bin/sh"
                            launchSpec.arguments = ["-c", "export MUXHAVEN_OPENCODE_TUI_PID=$$; exec \"$@\"", "muxhaven-opencode", hook.path] + argv
                        }
                        if openCodeRuntime.profile?.isV2 != true, let port { directStart = .openCodeStart(port: port, context: .capture(directory: spec.workingDirectory, environment: environment)) }
                    } else { directStart = .start(startup.harness, port: port) }
                }
            }
            controlRoutes?.insert(id, queue: queue) { [weak self] peer, message in self?.receiveControl(peer, message) }
            routes?.insert(id, queue: queue, receive: { [weak self] message in
                guard let self, !self.finished, self.session.process.isLive else { return }
                self.statusRouter.receive(message.payload, from: message.source, at: Date())
            }, lost: { [weak self] in
                guard let self, !self.finished, self.session.process.isLive else { return }
                FileHandle.standardError.write(Data("MuxHaven: status ingress overflow; monitoring lost\n".utf8))
                self.statusRouter.ingressLost()
            })
            do {
                // Child PTYs never inherit the Host launch's peer-answer
                // opt-in, including a value supplied by a saved launch spec.
                environment.removeValue(
                    forKey: AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey)
                try Self.validateLaunch(launchSpec)
                if managedClaudeLaunch {
                    // Claude's configured transcript root is the only place an
                    // in-TUI resume title may be read from. CLAUDE_CONFIG_DIR is
                    // respected; HOME/.claude is the documented default.
                    let configDirectory = environment["CLAUDE_CONFIG_DIR"].flatMap { path -> URL? in
                        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
                        return URL(fileURLWithPath: path)
                    } ?? environment["HOME"].flatMap { home -> URL? in
                        guard home.hasPrefix("/"), !home.utf8.contains(0) else { return nil }
                        return URL(fileURLWithPath: home).appendingPathComponent(".claude")
                    }
                    statusRouter.configureManagedClaude(
                        transcriptRoot: configDirectory?.appendingPathComponent("projects"),
                        seed: spec.claudeCodeSession
                    )
                }
                if let directStart { statusRouter.receive(directStart, at: Date()) }
                try process.startProcessChecked(executable: launchSpec.executable, args: launchSpec.arguments,
                    environment: environment.map { "\($0.key)=\($0.value)" }, execName: launchSpec.argv0,
                    currentDirectory: spec.workingDirectory).get()
                #if canImport(Darwin)
                // The fork may run the helper before this publication; authorization waits
                // briefly for the verified PTY owner rather than trusting client-supplied PIDs.
                if let runtime, process.shellPid > 0 {
                    do { try runtime.registerTerminalOwner(id, pid: process.shellPid) }
                    catch {
                        // A short-lived ordinary shell can already have exited. No live
                        // descendant can acquire a service without this owner publication.
                        if openCodeRuntime?.profile?.isV2 == true { throw error }
                    }
                }
                #endif
            } catch {
                controlRoutes?.remove(id)
                routes?.remove(id)
                throw TerminalHostError.launchFailed(String(describing: error))
            }
            switch acquireMaster(process) {
            case .success(let master?):
                terminationMaster = master
            case .success(nil):
                // No primary is published. Keep the existing no-master fallback for ending.
                break
            case .failure(let error):
                // A real duplication failure must not become a visible launch without a master.
                // LocalProcess retains its own reap-locked child handle through owned cleanup.
                process = nil
                controlRoutes?.remove(id)
                routes?.remove(id)
                changes.finish()
                throw TerminalHostError.launchFailed("PTY master duplication failed: \(error)")
            }
            session.process = .running
        }

        /// Descriptors only: create the launch-local plugin tree with private
        /// directories and 0600 files under this terminal's runtime directory.
        private static func writeClaudePlugin(_ plugin: ClaudePluginDirectory,
                                              terminalDirectory: URL,
                                              until deadline: ContinuousClock.Instant) throws {
            guard plugin.url.deletingLastPathComponent().standardizedFileURL.path
                    == terminalDirectory.standardizedFileURL.path,
                  plugin.url.lastPathComponent.hasPrefix("claude-agent-messaging-") else {
                throw TerminalHostError.launchFailed("Claude messaging skill has an unsafe location")
            }
            let root = try IngressDirectory(plugin.url, create: true)
            for file in plugin.files {
                let components = file.relativePath.split(separator: "/", omittingEmptySubsequences: false)
                guard !components.isEmpty,
                      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
                    throw TerminalHostError.launchFailed("Claude messaging skill has an unsafe path")
                }
                var directory = root
                for component in components.dropLast() {
                    directory = try IngressDirectory(
                        directory.url.appendingPathComponent(String(component), isDirectory: true),
                        create: true)
                }
                guard let name = components.last.map(String.init) else {
                    throw TerminalHostError.launchFailed("Claude messaging skill has an unsafe path")
                }
                try directory.writePrivateFile(
                    GeneratedFile(url: directory.url.appendingPathComponent(name), contents: file.contents),
                    until: deadline)
            }
        }

        private static func validateLaunch(_ spec: TerminalLaunchSpec) throws {
            let strings = [spec.executable, spec.workingDirectory] + spec.arguments + [spec.argv0].compactMap { $0 }
            guard strings.allSatisfy({ !$0.utf8.contains(0) }),
                  spec.environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }),
                  spec.executable.hasPrefix("/"), spec.workingDirectory.hasPrefix("/") else {
                throw TerminalHostError.launchFailed("Invalid executable, directory or environment")
            }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: spec.executable, isDirectory: &directory), !directory.boolValue,
                  FileManager.default.isExecutableFile(atPath: spec.executable),
                  FileManager.default.fileExists(atPath: spec.workingDirectory, isDirectory: &directory), directory.boolValue,
                  access(spec.workingDirectory, X_OK) == 0 else {
                throw TerminalHostError.launchFailed("Executable or working directory is unavailable")
            }
        }

        func attach(id: UUID = UUID(), openCodeNativeTabsRevision: Int? = nil,
                    completion: (@Sendable (Result<TerminalAttachment, any Error>) -> Void)? = nil) -> TerminalAttachment {
            let (stream, continuation) = AsyncStream<PresentationUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1))
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }; self.queue.async { [weak self] in self?.detach(id) }
            }
            attachments[id] = Attachment(openCodeNativeTabsRevision: openCodeNativeTabsRevision == 1 ? 1 : nil, continuation: continuation)
            let attachment = TerminalAttachment(id: id, terminalID: session.id, updates: stream)
            admissions[id] = Admission(attachment: attachment, until: Date().addingTimeInterval(2), completion: completion)
            tabPresentation.attach(id, revision: openCodeNativeTabsRevision)
            drainTabPresentation()
            return attachment
        }

        /// A read-only presentation attachment for the LAN viewer. It is deliberately
        /// absent from `tabPresentation` and `admissions`: the viewer displays the
        /// canonical bytes but does not render the local strip, so it must neither
        /// restore nor hide that strip and must not wait for local tab admission.
        ///
        /// The initial event is a typed reset whose grid and bytes are captured from one
        /// render snapshot on this queue. A full buffer retires the attachment and signals
        /// its end before EOF, which may be stuck behind an outstanding transport write.
        /// `onEnd` must not wait for any actor or transport work.
        func attachPassive(onEnd: @escaping @Sendable () -> Void = {}) throws -> TerminalAttachment {
            let id = UUID()
            let (stream, continuation) = AsyncStream<PresentationUpdate>.makeStream(bufferingPolicy: .bufferingOldest(1))
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.queue.async { [weak self] in self?.detach(id) }
            }
            let sequence: UInt64 = 1
            var attachment = Attachment(openCodeNativeTabsRevision: nil, continuation: continuation,
                                        onPassiveEnd: onEnd, passiveSequence: sequence)
            guard case .reset(let grid, let bytes) = attachment.encoder.fullResyncFrame(
                from: screen, trace: performanceTrace) else {
                continuation.finish()
                throw TerminalHostError.invalidSize
            }
            attachment.needsResync = false
            attachment.admitted = true
            attachments[id] = attachment
            switch continuation.yield(.passive(.reset(sequence: sequence, grid: grid, bytes: bytes))) {
            case .dropped, .terminated:
                detach(id)
            default:
                break
            }
            return TerminalAttachment(id: id, terminalID: session.id, updates: stream,
                                      controlling: false)
        }

        func setTabsPresentation(_ id: UUID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) {
            if ready { tabPresentation.ready(id, bridgeID: bridgeID, layoutGeneration: layoutGeneration, reportSequence: reportSequence, at: Date()) }
            else { tabPresentation.withdraw(id) }
            drainTabPresentation()
        }

        /// Called only after a coordinator mutation returns: publishing mode can reenter
        /// statusChanged, so no mutable coordinator access may overlap that publication.
        private func drainTabPresentation() {
            if let mode = pendingPresentationMode {
                pendingPresentationMode = nil
                if statusRouter.nativeTabs?.presentation != mode { statusRouter.setOpenCodeTabPresentation(mode) }
            }
            let now = Date()
            for id in Array(admissions.keys) {
                guard let admission = admissions[id] else { continue }
                if now >= admission.until {
                    detach(id)
                } else if tabPresentation.canServeNativeAttachment(id), var attachment = attachments[id] {
                    admissions.removeValue(forKey: id)
                    let bytes = attachment.encoder.fullResync(from: screen, trace: performanceTrace)
                    attachment.needsResync = false; attachment.admitted = true
                    attachments[id] = attachment
                    attachment.continuation.yield(.bytes(bytes))
                    admission.completion?(.success(admission.attachment))
                }
            }
            presentationTimer?.cancel(); presentationTimer = nil
            let until = ([presentationDeadline].compactMap { $0 } + admissions.values.map(\.until)).min()
            if let until {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(0, until.timeIntervalSinceNow))
                timer.setEventHandler { [weak self] in self?.tabPresentation.expire(at: Date()); self?.drainTabPresentation() }
                presentationTimer = timer; timer.resume()
            }
        }

        func setFocus(_ id: UUID, focused: Bool) {
            if applyFocus(id, focused: focused) { sendReplies() }
        }

        private func applyFocus(_ id: UUID, focused: Bool) -> Bool {
            guard !finished, session.process.isLive, attachments[id] != nil else { return false }
            let wasFocused = !focusedAttachments.isEmpty
            if focused { focusedAttachments.insert(id) }
            else { focusedAttachments.remove(id) }
            return updateScreenFocus(wasFocused: wasFocused)
        }

        func setAppearance(_ appearance: TerminalAppearance) {
            guard !finished, session.process.isLive, baseAppearance != appearance else { return }
            baseAppearance = appearance
            updateAppearance(resetPalette: true)
        }

        private func updateAppearance(resetPalette: Bool = false) {
            guard let appearance = baseAppearance?.resolvingBackground(
                for: session.usesOpenCodeBackground ? .opencode : .shell),
                appearance != appliedAppearance else { return }
            screen.setAppearance(appearance, resetPalette: resetPalette)
            appliedAppearance = appearance
            scheduleEncode()
        }

        func detach(_ id: UUID) {
            // A duplicate or post-termination callback no longer owns this id and
            // cannot know whether the removed attachment was passive. Returning
            // before any tab arbitration keeps that release from draining
            // unrelated local tab state or its presentation timer.
            guard let attachment = attachments[id] else { return }
            attachment.onPassiveEnd?()
            if commandOwner?.attachmentID == id { tabCommands.invalidate() }
            if controlInputAttachment == id {
                controlInputBarrier(epoch: nil, attachment: nil)
            }
            attachments.removeValue(forKey: id)
            let admission = admissions.removeValue(forKey: id)
            if !attachment.passive { tabPresentation.detach(id) }
            admission?.completion?(.failure(attachment.openCodeNativeTabsRevision == 1 ? TerminalHostError.openCodeTabs(.unavailable) : HostFailureDiagnostics.notRunning("detach.pendingAdmission", terminal: session.id, attachment: id, state: session.process)))
            let wasFocused = !focusedAttachments.isEmpty
            focusedAttachments.remove(id)
            if updateScreenFocus(wasFocused: wasFocused) { sendReplies() }
            attachment.continuation.finish()
            if !attachment.passive { drainTabPresentation() }
        }

        private func updateScreenFocus(wasFocused: Bool) -> Bool {
            let focused = !focusedAttachments.isEmpty
            guard !finished, session.process.isLive, focused != wasFocused else { return false }
            screen.setFocus(focused)
            return true
        }

        func terminate() throws {
            _ = try terminateReportingSubmission()
        }

        /// Returns whether a new destructive termination intent was submitted.
        func terminateReportingSubmission() throws -> Bool {
            guard !finished, session.process.isLive else { return false }
            guard session.process != .terminating else { return false }
            startTermination()
            session.process = .terminating
            broadcast(.process(.terminating))
            changes.yield(())
            return true
        }

        private func startTermination() {
            // Read EOF invalidates childfd even while the owned child is still running.
            guard terminationStarted == nil, !childReaped, process?.running == true else { return }
            process.terminate()
            terminationStarted = .now
            signalForeground()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.terminationTick() }
            terminationTimer = timer
            timer.resume()
        }

        private func terminationTick() {
            dispatchPrecondition(condition: .onQueue(queue))
            guard !childReaped, process != nil, let terminationStarted else { return }
            guard ContinuousClock.now - terminationStarted >= .milliseconds(3500) else {
                signalForeground()
                return
            }
            // Transfer forced ending to LocalProcess's reap-locked deinitializer, not a PID snapshot.
            process.killEscalationDelay = 0.25
            process = nil
            releaseTerminationResources()
            teardownLifetime = nil
            guard !finished else { return }
            // The dependency signals and reaps asynchronously and reports no
            // completion to this delegate after the handoff. Without an actual
            // reap observation, keep the terminal unresolved instead of
            // publishing a synthetic exit.
            abandonUnobservedTermination()
        }

        /// Releases the PTY and presentation of a terminal whose child end was
        /// not observed. `.terminating` remains live and non-positive so owner
        /// cleanup, ordinary-end facts, capacity and retirement cannot treat
        /// this forced handoff as an ended attempt.
        private func abandonUnobservedTermination() {
            statusRouter.terminalEnded()
            invalidateControl()
            controlRoutes?.remove(session.id)
            routes?.remove(session.id)
            writes.stop()
            encode(forceFullResync: true)
            finishAttachments()
        }

        private func signalForeground() {
            dispatchPrecondition(condition: .onQueue(queue))
            guard !childReaped, terminationMaster >= 0, process.running,
                  let terminationStarted else { return }
            #if canImport(Darwin)
            let signal = ContinuousClock.now - terminationStarted >= .seconds(3) ? SIGKILL : SIGHUP
            // Darwin's TIOCSIG is _IO('t', 95); the Swift overlay does not export the macro.
            let request = UInt(0x20000000 | (UInt32(116) << 8) | 95)
            if ioctl(terminationMaster, request, signal) != 0 {
                terminationError = errno
            }
            #else
            // Swift 6.2's Linux Glibc module does not expose TIOCSIG (verified by
            // the source-copy build). Do not invent a request or use PID snapshots.
            terminationError = ENOTSUP
            #endif
        }

        private func closeMaster(_ fd: Int32) {
            // Never retry close: even EINTR can have released the descriptor for reuse.
            if close(fd) != 0 { terminationError = errno }
        }

        private func releaseTerminationResources() {
            terminationTimer?.cancel()
            terminationTimer = nil
            if terminationMaster >= 0 {
                let fd = terminationMaster
                terminationMaster = -1
                closeMaster(fd)
            }
        }

        func resize(columns: Int, rows: Int) throws {
            try applyResize(columns: columns, rows: rows)
            invalidateResizePresentation()
        }

        private func applyResize(columns: Int, rows: Int) throws {
            do { try TerminalLimits.validate(columns: columns, rows: rows) }
            catch { throw TerminalHostError.invalidSize }
            var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(columns), ws_xpixel: 0, ws_ypixel: 0)
            _ = process?.updateWindowSize(&size)
            try screen.resize(columns: columns, rows: rows)
        }

        private func invalidateResizePresentation() {
            for id in attachments.keys {
                attachments[id]?.encoder.invalidate()
                attachments[id]?.needsResync = true
            }
            scheduleEncode()
        }

        func preview(lines: Int) -> [String] {
            let rows = screen.terminal.contentSnapshot(region: .viewport).rows.map { row in
                row.text.replacingOccurrences(of: "\0", with: " ").trimmingTrailingSpaces()
            }.filter { !$0.isEmpty }
            return Array(rows.suffix(min(10, max(1, lines))))
        }

        func activity() {
            let now = ContinuousClock.now
            if let lastActivity, now - lastActivity < .seconds(1) { return }
            lastActivity = now
            session.lastActivityAt = Date()
            changes.yield(())
        }

        func nativeTabsState() -> OpenCodeNativeTabsState? {
            sourceEndAdmission.hasContextPublication ? session.openCodeNativeTabs : statusRouter.nativeTabs
        }
        func acceptedLaunchContext() -> OpenCodeLaunchContext? {
            sourceEndAdmission.hasContextPublication ? publicationLaunchContext : statusRouter.openCodeLaunchContext
        }
        func beginContextPublication() {
            publicationLaunchContext = statusRouter.openCodeLaunchContext
            // A reviewed publication owns the next terminal turn. Fail queued user
            // input now, not when a later PTY dequeue happens to discover it.
            var cancelled: [ControlInputOperation] = []
            controlInputQueue.removeAll { item in
                guard case .input = item.event else { return false }
                cancelled.append(item)
                return true
            }
            for item in cancelled {
                completeControlInput(item, result: .failure(SourceEndAdmissionFailure(issue: .staleReview)))
            }
            writes.cancelPendingUserInput()
        }
        func finishContextPublication() {
            publicationLaunchContext = nil
            guard contextStatusPending else { return }
            contextStatusPending = false
            statusChanged()
        }
        func surfaceHistory() -> SurfaceStatusHistory { statusRouter.surfaceHistory() }
        func adoptSurfaceHistory(_ history: SurfaceStatusHistory) -> Bool {
            statusRouter.adoptSurfaceHistory(history)
        }

        func beginTabCommand(_ command: OpenCodeTabCommand, attachmentID: UUID,
                             completion: @escaping @Sendable (Result<Void, OpenCodeTabError>) -> Void) {
            guard systemCommand == nil,
                  attachments[attachmentID]?.openCodeNativeTabsRevision == 1 else { completion(.failure(.cancelled)); return }
            let mutation: UUID
            do { mutation = try sourceEndAdmission.beginContextMutation() }
            catch { completion(.failure(.cancelled)); return }
            let admission = sourceEndAdmission
            commandOwner = (command.id, attachmentID)
            tabCommands.begin(command) { [weak self] result in
                admission.finishContextMutation(mutation)
                if self?.commandOwner?.id == command.id {
                    self?.commandOwner = nil
                    self?.commandTimer?.cancel(); self?.commandTimer = nil
                }
                completion(result)
            }
        }

        /// Host-owned tab setup during a surface switch. No UI attachment exists yet;
        /// the control peer and the validated native-tabs snapshot remain the authority.
        func beginSystemTabCommand(_ command: OpenCodeTabCommand,
                                   completion: @escaping @Sendable (Result<Void, OpenCodeTabError>) -> Void) {
            guard systemCommand == nil, commandOwner == nil else { completion(.failure(.cancelled)); return }
            let mutation: UUID
            do { mutation = try sourceEndAdmission.beginContextMutation() }
            catch { completion(.failure(.cancelled)); return }
            let admission = sourceEndAdmission
            systemCommand = command.id
            tabCommands.begin(command) { [weak self] result in
                admission.finishContextMutation(mutation)
                if self?.systemCommand == command.id {
                    self?.systemCommand = nil
                    self?.commandTimer?.cancel(); self?.commandTimer = nil
                }
                completion(result)
            }
        }

        func cancelTabCommand(_ id: UUID) { tabCommands.cancel(id) }

        private func scheduleCommandDeadline(_ id: UUID, until: ContinuousClock.Instant) {
            commandTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let remaining = ContinuousClock.now.duration(to: until).components
            let nanoseconds = max(0, remaining.seconds * 1_000_000_000 + remaining.attoseconds / 1_000_000_000)
            timer.schedule(deadline: .now() + .nanoseconds(Int(nanoseconds)))
            timer.setEventHandler { [weak self] in self?.tabCommands.expire(at: .now) }
            commandTimer = timer; timer.resume()
        }

        private func receiveControl(_ peer: UUID, _ message: OpenCodeBridgeControlMessage?) {
            guard !finished, session.process.isLive, let control else { return }
            guard let message else {
                if controlPeer == peer { invalidateControl() }
                control.close(peer); return
            }
            if case .hello(let terminalID, let bridgeID, let version, _) = message {
                guard terminalID == session.id, controlPeer == nil,
                      statusRouter.openCodeLaunchContext?.bridgeID == bridgeID,
                      statusRouter.openCodeLaunchContext?.reportedVersion == version,
                      OpenCodeLaunchProfile.supportsNativeTabs(in: version) else {
                    control.close(peer); return
                }
                controlPeer = peer; controlBridge = bridgeID
                control.renewLease(peer)
                do {
                    try control.send(.welcome(bridgeID: bridgeID, reportRevision: 3,
                        openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1), to: peer)
                    statusRouter.setOpenCodeTabControl(bridgeID: bridgeID, available: true)
                } catch { invalidateControl() }
            } else {
                guard controlPeer == peer else { control.close(peer); return }
                if case .receipt(let receipt) = message { tabCommands.receive(receipt, from: peer) }
                if case .presentationReceipt(let receipt) = message { tabPresentation.receive(receipt, from: peer); drainTabPresentation() }
            }
        }

        private func acceptedBridgeReport(_ report: OpenCodeBridgeSnapshot) {
            tabCommands.reportUpdated(report)
            if let state = statusRouter.nativeTabs { tabPresentation.observe(state, at: Date()); drainTabPresentation() }
            guard report.bridgeID == controlBridge, let peer = controlPeer else { return }
            if report.disposed == true { invalidateControl() }
            else { control?.renewLease(peer) }
        }

        private func invalidateControl() {
            tabCommands.invalidate()
            commandTimer?.cancel(); commandTimer = nil
            let peer = controlPeer, bridge = controlBridge
            controlPeer = nil; controlBridge = nil
            if let peer { control?.close(peer) }
            if let bridge { statusRouter.setOpenCodeTabControl(bridgeID: bridge, available: false) }
        }

        private func statusChanged() {
            // The owner-visible source facts are admitted on this queue BEFORE
            // assignment. Router/output work may continue; reviewed context is
            // accepted only after final route/catalogue publication releases it.
            guard !sourceEndAdmission.hasContextPublication else {
                contextStatusPending = true
                return
            }
            let previousFacts = HostSourceEndFacts(session, harness: sourceEndHarness)
            var next = session
            if let state = statusRouter.nativeTabs { tabPresentation.observe(state, at: Date()) }
            else { tabPresentation.end() }
            drainTabPresentation()
            if controlBridge != nil, controlBridge != statusRouter.openCodeLaunchContext?.bridgeID { invalidateControl() }

            let effectiveHarness = statusRouter.effectiveHarness
            // The appearance/background transition still follows the existing
            // shell fallback. Only an admitted source end keeps the last
            // verified recovery harness: ending the selected TUI is that
            // operation itself, not a new recovery target. An ordinary user
            // OpenCode exit returns to the live shell as the main target.
            next.recoveryHarness = effectiveHarness
            next.claudeCodeSession = statusRouter.managedClaudeSession
            if managedClaudeLaunch, let title = next.claudeCodeSession?.title, !title.isEmpty {
                next.title = title
            }
            recoveryHarnessIsShutdownFallback = effectiveHarness == .shell
                && statusRouter.activity?.ended == true
                && sourceEndHarness != .shell
                && session.openCodeResume != nil
                && sourceEndAdmission.hasArmedPermit
            if !recoveryHarnessIsShutdownFallback {
                sourceEndHarness = effectiveHarness ?? session.harness
            }
            if !recoveryHarnessIsShutdownFallback { next.openCodeNativeTabs = statusRouter.nativeTabs }
            next.openCodeAttention = statusRouter.tabAttention
            next.activity = statusRouter.activity
            next.harnessSessionID = next.activity?.status.boundSession
            if next.activity?.harness == .opencode, next.activity?.ended == false {
                if let id = next.harnessSessionID, let context = statusRouter.openCodeLaunchContext {
                    let prior = next.openCodeResume
                    if prior?.sessionID != id || prior?.launch != context {
                        next.openCodeResume = OpenCodeResumeContext(sessionID: id, launch: context,
                            configuration: next.openCodeConfiguration,
                            evidence: next.activity?.status.evidence?.source == .openCodeTUI ? .explicitSelection : .lastPrompt)
                    }
                } else if let target = managedResumeSession, let context = statusRouter.openCodeLaunchContext,
                          managedLaunchIdentity == nil || managedLaunchIdentity == statusRouter.launchIdentity {
                    managedLaunchIdentity = statusRouter.launchIdentity
                    next.openCodeResume = OpenCodeResumeContext(sessionID: target, launch: context,
                        configuration: next.openCodeConfiguration, evidence: .managedResume)
                } else { next.openCodeResume = nil }
            }
            if HostSourceEndFacts(next, harness: sourceEndHarness) != previousFacts {
                sourceEndAdmission.contextChanged()
            }
            session = next
            updateAppearance()
            changes.yield(())
        }

        /// Facts persisted for a source end retain the last verified recovery
        /// harness while the visible session follows the normal shell fallback.
        func sourceEndSnapshot() -> TerminalSession {
            guard recoveryHarnessIsShutdownFallback else { return session }
            var snapshot = session
            snapshot.recoveryHarness = sourceEndHarness
            return snapshot
        }

        /// Installs the exact grant epoch as the final admission barrier. Queued
        /// operations from the previous epoch are failed; the active write keeps
        /// its own completion. Focus loss is reported once, by the Host.
        func controlInputBarrier(epoch: UUID?, attachment: UUID?, bounded: Bool = true,
                                 remoteAdmission: RemoteEffectAdmission? = nil) {
            let previous = controlInputEpoch
            let previousAttachment = controlInputAttachment
            controlInputEpoch = epoch
            controlInputAttachment = attachment
            self.remoteAdmission = remoteAdmission
            controlInputBounded = bounded
            let cancelled = controlInputQueue
            controlInputQueue.removeAll()
            for item in cancelled {
                completeControlInput(item, result: .failure(TerminalHostError.notRunning))
            }
            if let previous { writes.cancelPending(epoch: previous) }
            if let previousAttachment { setFocus(previousAttachment, focused: false) }
        }

        /// A presentation cut preserves the exact controller epoch and focus ownership while
        /// discarding queued input that the previous snapshot lifetime admitted. Bytes the
        /// kernel already accepted are never recalled or replayed; the active write reports
        /// its own result.
        func cutControlInput(epoch: UUID, attachment: UUID,
                             remoteAdmission: RemoteEffectAdmission?) {
            guard controlInputEpoch == epoch, controlInputAttachment == attachment else { return }
            self.remoteAdmission = remoteAdmission
            let cancelled = controlInputQueue
            controlInputQueue.removeAll()
            for item in cancelled {
                completeControlInput(item, result: .failure(TerminalHostError.notRunning))
            }
            writes.cancelPending(epoch: epoch)
        }

        /// Exact current grant check used by a permission verdict commit. The
        /// nil-epoch form preserves the local seam that never binds a control
        /// epoch; a bound watch requires the exact epoch and attachment.
        func controlIsCurrent(epoch: UUID?, attachment: UUID?) -> Bool {
            guard let epoch else { return true }
            guard let attachment else { return false }
            return controlInputEpoch == epoch && controlInputAttachment == attachment
                && attachments[attachment] != nil
        }

        /// Admission only. Network input acknowledgements do not wait for a
        /// kernel write; local RPC completion is delivered through the callback.
        func admitControlInput(epoch: UUID, attachment: UUID, event: RemoteInputEvent,
                               completion: (@Sendable (Result<Void, any Error>) -> Void)?) throws {
            let isInput: Bool
            let requiresRunning: Bool
            if case .input = event {
                isInput = true
                requiresRunning = true
            } else {
                isInput = false
                requiresRunning = controlInputBounded
            }
            guard !finished, !writeFailed else { throw TerminalHostError.notRunning }
            // A reviewed upgrade owns the terminal context while its publication
            // is in flight. Warm local and remote input admitted before that
            // boundary must not reach the PTY after it opens.
            guard !isInput || !sourceEndAdmission.hasContextPublication else {
                throw SourceEndAdmissionFailure(issue: .staleReview)
            }
            guard !requiresRunning || session.process == .running,
                  controlIsCurrent(epoch: epoch, attachment: attachment),
                  withControlEffect({}) else {
                throw TerminalHostError.notRunning
            }
            if case .resize(let grid) = event {
                do { try TerminalLimits.validate(columns: grid.columns, rows: grid.rows) }
                catch { throw TerminalHostError.invalidSize }
            }
            let item = ControlInputOperation(epoch: epoch, attachment: attachment,
                                             event: event, completion: completion)
            guard item.charge <= RemoteProtocolLimits.maximumInputBytes,
                  !controlInputBounded
                    || item.charge <= RemoteProtocolLimits.maximumInputBytes
                        - controlInputBytes[epoch, default: 0] else {
                throw TerminalHostError.launchFailed("Input exceeds the terminal byte limit")
            }
            controlInputBytes[epoch, default: 0] += item.charge
            controlInputQueue.append(item)
            executeControlInput()
        }

        private func completeControlInput(_ item: ControlInputOperation,
                                          result: Result<Void, any Error>) {
            controlInputBytes[item.epoch, default: 0] -= item.charge
            if controlInputBytes[item.epoch] == 0 {
                controlInputBytes.removeValue(forKey: item.epoch)
            }
            item.completion?(result)
        }

        private func withControlEffect(_ effect: () -> Void) -> Bool {
            guard let remoteAdmission else { effect(); return true }
            do { try remoteAdmission(effect); return true }
            catch { return false }
        }

        private func rejectUnsubmittedWrites(epoch: UUID) {
            if sourceEndAdmission.hasContextPublication { writes.cancelPendingUserInput() }
            writes.cancelPending(epoch: epoch)
        }

        private func executeControlInput() {
            guard activeControlInput == nil else { return }
            while !controlInputQueue.isEmpty {
                let item = controlInputQueue.removeFirst()
                guard controlIsCurrent(epoch: item.epoch, attachment: item.attachment) else {
                    completeControlInput(item, result: .failure(TerminalHostError.notRunning))
                    continue
                }
                switch item.event {
                case .input(let data):
                    guard !sourceEndAdmission.hasContextPublication else {
                        completeControlInput(item, result: .failure(
                            SourceEndAdmissionFailure(issue: .staleReview)))
                        continue
                    }
                    guard session.process == .running else {
                        completeControlInput(item, result: .failure(TerminalHostError.notRunning))
                        continue
                    }
                    guard withControlEffect({}) else {
                        rejectUnsubmittedWrites(epoch: item.epoch)
                        completeControlInput(item, result: .failure(TerminalHostError.notRunning))
                        continue
                    }
                    activeControlInput = item.epoch
                    let accepted = writes.enqueue(
                        Array(data), isReply: false, epoch: item.epoch,
                        enqueuedAt: DispatchTime.now().uptimeNanoseconds) { [weak self] outcome in
                            guard let self else { return }
                            self.activeControlInput = nil
                            let result: Result<Void, any Error> = switch outcome {
                            case .written: .success(())
                            case .notRunning: .failure(TerminalHostError.notRunning)
                            case .contextPublication: .failure(SourceEndAdmissionFailure(issue: .staleReview))
                            }
                            self.completeControlInput(item, result: result)
                            // The callback runs inside a mutating TerminalWriteQueue
                            // method in the active-write path. Yield before touching
                            // that outbox again (Swift exclusivity).
                            self.queue.async { [weak self] in self?.executeControlInput() }
                        }
                    guard accepted else {
                        activeControlInput = nil
                        completeControlInput(item, result: .failure(TerminalHostError.notRunning))
                        continue
                    }
                    if !data.isEmpty { statusRouter.noteUserInput() }
                    activity()
                    sendNextWrite()
                    return
                case .focus(let focused):
                    var replies: [[UInt8]]?
                    guard withControlEffect({
                        if applyFocus(item.attachment, focused: focused) { replies = screen.drainReplies() }
                    }) else {
                        rejectUnsubmittedWrites(epoch: item.epoch)
                        completeControlInput(item, result: .failure(TerminalHostError.notRunning))
                        continue
                    }
                    if let replies {
                        // Preserve FIFO and epoch ownership. Pumping can acquire the
                        // proof again for the reply's own PTY handoff, only after unlock.
                        stageReplies(replies, epoch: item.epoch)
                        sendNextWrite()
                    }
                    completeControlInput(item, result: .success(()))
                case .resize(let grid):
                    var result: Result<Void, any Error> = .success(())
                    guard withControlEffect({
                        result = Result { try applyResize(columns: grid.columns, rows: grid.rows) }
                    }) else {
                        rejectUnsubmittedWrites(epoch: item.epoch)
                        completeControlInput(item, result: .failure(TerminalHostError.notRunning))
                        continue
                    }
                    if case .success = result { invalidateResizePresentation() }
                    completeControlInput(item, result: result)
                }
            }
        }

        func sendInput(_ bytes: [UInt8], submittedAt: UInt64,
                       completion: CheckedContinuation<Void, any Error>) {
            let queueEnteredAt = DispatchTime.now().uptimeNanoseconds
            guard !sourceEndAdmission.hasContextPublication else {
                completion.resume(throwing: SourceEndAdmissionFailure(issue: .staleReview)); return
            }
            let terminalID = session.id
            guard !finished, !writeFailed, writes.enqueue(bytes, isReply: false,
                enqueuedAt: queueEnteredAt, completion: { outcome in
                    switch outcome {
                    case .written: completion.resume()
                    case .notRunning: completion.resume(throwing: HostFailureDiagnostics.notRunning("sendInput.writeFailed", terminal: terminalID))
                    case .contextPublication: completion.resume(throwing: SourceEndAdmissionFailure(issue: .staleReview))
                    }
                }) else {
                completion.resume(throwing: HostFailureDiagnostics.notRunning("sendInput.queueRejected", terminal: session.id, state: session.process, stopped: finished))
                return
            }
            if !bytes.isEmpty {
                statusRouter.noteUserInput()
                performanceTrace.record(
                    phase: .inputQueueWait, byteCount: bytes.count, rowCount: 0,
                    durationNanoseconds: queueEnteredAt >= submittedAt ? queueEnteredAt - submittedAt : 0)
            }
            activity()
            sendNextWrite()
        }

        /// Enqueues literal bracketed-paste bytes without waiting for the kernel write.
        /// The write queue preserves their order before any later presentation or input.
        func enqueuePaste(_ bytes: [UInt8]) throws {
            guard !sourceEndAdmission.hasContextPublication else { throw SourceEndAdmissionFailure(issue: .staleReview) }
            guard !finished, !writeFailed, session.process == .running,
                  writes.enqueue(bytes, isReply: false) else {
                throw HostFailureDiagnostics.notRunning("enqueuePaste.queueRejected", terminal: session.id, state: session.process, stopped: finished)
            }
            if !bytes.isEmpty { statusRouter.noteUserInput() }
            activity()
            sendNextWrite()
        }

        private func sendNextWrite() {
            guard !finished, !writeFailed else { return }
            // Final PTY dequeue fence: input queued before a reviewed context
            // publication must never be handed to the process afterwards.
            if sourceEndAdmission.hasContextPublication {
                writes.cancelPendingUserInput()
            }
            while let pending = writes.nextPending {
                var submittedAt: UInt64?
                func submit() {
                    if let item = writes.next() { submittedAt = submitWrite(item) }
                }
                if let epoch = pending.epoch {
                    // Only promote the exact FIFO head under its epoch's connection
                    // proof. Denial leaves it unsent, so local work can advance.
                    guard let attachment = controlInputAttachment,
                          controlIsCurrent(epoch: epoch, attachment: attachment),
                          withControlEffect(submit) else {
                        rejectUnsubmittedWrites(epoch: epoch)
                        continue
                    }
                } else {
                    submit()
                }
                if !pending.isReply, !pending.bytes.isEmpty,
                   let enqueuedAt = pending.enqueuedAt, let submittedAt {
                    performanceTrace.record(
                        phase: .inputWriteWait, byteCount: pending.bytes.count, rowCount: 0,
                        durationNanoseconds: submittedAt >= enqueuedAt ? submittedAt - enqueuedAt : 0)
                }
                return
            }
        }

        private func submitWrite(_ item: TerminalWriteQueue.Write) -> UInt64 {
            let id = item.id
            let bytes = item.bytes
            let count = bytes.count
            let tracesUserInput = !item.isReply && count > 0
            let submittedAt = DispatchTime.now().uptimeNanoseconds
            let completion: @Sendable (Result<Int, LocalProcessError>) -> Void = { [weak self] result in
                let completedAt = DispatchTime.now().uptimeNanoseconds
                guard let self else { return }
                // Only hop queues here: LocalProcess can complete inline under the
                // connection proof. Settle the write and pump on a later queue turn.
                self.queue.async { [weak self] in
                    guard let self, !self.finished else { return }
                    if tracesUserInput {
                        self.performanceTrace.record(
                            phase: .inputWrite, byteCount: count, rowCount: 0,
                            durationNanoseconds: completedAt >= submittedAt ? completedAt - submittedAt : 0)
                    }
                    let healthy = self.writes.complete(id, result: result, expectedBytes: count)
                    if healthy { self.sendNextWrite() }
                    else { self.stopWriting() }
                }
            }
            if let sink = self.write {
                sink(bytes, completion)
            } else {
                process.send(data: bytes[...], completion: completion)
            }
            return submittedAt
        }

        private func stopWriting() {
            guard !writeFailed else { return }
            HostFailureDiagnostics.record("write.failed", terminal: session.id, state: session.process, stopped: finished)
            writeFailed = true
            controlInputBarrier(epoch: nil, attachment: nil)
            writes.stop()
            // Overflow or a possibly partial write is terminal: never drop-and-continue or replay.
            if session.process == .running { try? terminate() }
        }

        private func stageReplies(_ replies: [[UInt8]], epoch: UUID? = nil) {
            for reply in replies where !writeFailed && session.process.isLive {
                guard writes.enqueue(reply, isReply: true, epoch: epoch) else {
                    stopWriting(); break
                }
            }
        }

        private func sendReplies() {
            stageReplies(screen.drainReplies())
            sendNextWrite()
        }

        func dataReceived(slice: ArraySlice<UInt8>) {
            dispatchPrecondition(condition: .onQueue(queue))
            guard !finished, process != nil else { return }
            screen.feed(Array(slice))
            sendReplies()
            for event in screen.drainEvents() {
                switch event {
                case .title(let raw):
                    if let token = OpenCodeTabOutputFence.token(from: raw) {
                        // feed has consumed the preceding rendered bytes on this same
                        // queue. A control-socket receipt alone cannot prove that order.
                        tabPresentation.consumeOutputFence(token)
                        drainTabPresentation()
                        continue
                    }
                    let title = AttentionText.sanitize(raw)
                    // A managed Claude terminal keeps the first-prompt title from
                    // verified hooks; arbitrary OSC titles do not displace it.
                    if managedClaudeLaunch, statusRouter.managedClaudeSession?.title.isEmpty == false { continue }
                    if session.title != title {
                        session.title = title
                        broadcast(.title(title))
                        changes.yield(())
                    }
                case .bell:
                    statusRouter.receive(ParsedSignal(.attention("")), at: Date())
                    broadcast(.bell)
                case .attention(let text):
                    statusRouter.receive(ParsedSignal(.attention(text)), at: Date())
                    broadcast(.attention(AttentionText.sanitize(text)))
                }
            }
            activity()
            scheduleEncode()
        }

        func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
            dispatchPrecondition(condition: .onQueue(queue))
            guard source === process, !childReaped else { return }
            if !finished, session.process == .running, let exitCode, exitCode != 0 {
                HostFailureDiagnostics.record("process.nonzeroExit", terminal: session.id, state: session.process)
            }
            childReaped = true
            releaseTerminationResources()
            teardownLifetime = nil
            if finished { process = nil }
            guard !finished else { return }
            // LocalProcess delivers this only after its bounded final output drain.
            recordExit(code: exitCode)
        }

        private func recordExit(code: Int32?) {
            if sourceEndAdmission.hasContextPublication, terminationStarted == nil { sourceEndAdmission.contextChanged() }
            statusRouter.terminalEnded()
            invalidateControl()
            controlInputBarrier(epoch: nil, attachment: nil)
            controlRoutes?.remove(session.id)
            routes?.remove(session.id)
            writes.finishAfterExit()
            session.process = .exited(code: code)
            session.lastActivityAt = Date()
            broadcast(.process(session.process))
            scheduleEncode()
            changes.yield(())
        }

        func getWindowSize() -> winsize {
            dispatchPrecondition(condition: .onQueue(queue))
            return winsize(ws_row: UInt16(screen.terminal.rows), ws_col: UInt16(screen.terminal.cols), ws_xpixel: 0, ws_ypixel: 0)
        }

        private func broadcast(_ update: PresentationUpdate) {
            for id in Array(attachments.keys) { yield(update, to: id, fullResync: false) }
        }

        private func yield(_ update: PresentationUpdate, to id: UUID, fullResync: Bool) {
            guard var attachment = attachments[id], attachment.admitted else { return }
            // Passive attachments carry their own monotonic sequence. A dropped event
            // advances it so a consumer can never mistake a post-loss delta for a
            // contiguous update, and the attachment is then retired: the producer never
            // replays the lost frame.
            if attachment.passive, case .passive(let event) = update {
                let nextSequence = attachment.passiveSequence + 1
                attachment.passiveSequence = nextSequence
                attachments[id] = attachment
                let sequenced: PassivePresentationUpdate
                switch event {
                case .reset(_, let grid, let bytes):
                    sequenced = .reset(sequence: nextSequence, grid: grid, bytes: bytes)
                case .delta(_, let bytes):
                    sequenced = .delta(sequence: nextSequence, bytes: bytes)
                }
                // The one-slot passive buffer reports `.dropped` only when the viewer is
                // genuinely behind by at least one event: true detected loss. Retire this
                // attachment at once instead of scheduling an unbounded stream of
                // full-screen resyncs that would keep rebuilding on the terminal's own
                // queue. Detach signals producer loss even if the consumer cannot read EOF.
                switch attachment.continuation.yield(.passive(sequenced)) {
                case .dropped, .terminated:
                    detach(id)
                default: break
                }
                return
            }
            // Metadata updates are local views' concern; a passive attachment's stream
            // is strictly the typed canonical reset/delta sequence.
            guard !attachment.passive else { return }
            switch attachment.continuation.yield(update) {
            case .dropped where !fullResync:
                attachments[id]?.encoder.invalidate()
                attachments[id]?.needsResync = true
                scheduleEncode()
            case .terminated: detach(id)
            default: break
            }
        }

        private func scheduleEncode() {
            guard !finished, !encodeScheduled, !attachments.isEmpty else { return }
            encodeScheduled = true
            let now = DispatchTime.now()
            let deadline = presentationCadence.deadline(at: now)
            if deadline <= now {
                // Yield one queue turn to combine already queued PTY chunks without adding
                // a timer to the first frame after idle.
                queue.async { [weak self] in self?.encode() }
            } else {
                queue.asyncAfter(deadline: deadline) { [weak self] in self?.encode() }
            }
        }

        func encode(forceFullResync: Bool = false) {
            guard !finished else { return }
            encodeScheduled = false
            presentationCadence.beganEncoding(at: .now())
            for id in Array(attachments.keys) {
                guard var attachment = attachments[id], attachment.admitted else { continue }
                let full = forceFullResync || attachment.needsResync
                // A passive viewer receives a typed reset/delta stream: the reset's grid
                // and bytes are captured together on this queue. A local attachment keeps
                // the legacy `.bytes` producer and wire representation.
                if attachment.passive {
                    let frame = full
                        ? attachment.encoder.fullResyncFrame(from: screen, trace: performanceTrace)
                        : attachment.encoder.updateFrame(from: screen, trace: performanceTrace)
                    attachment.needsResync = false
                    attachments[id] = attachment
                    if full, case .none = frame {
                        // A forced reset must produce a captured grid. Fail the viewer
                        // closed rather than leave it on the previous screen.
                        detach(id)
                        continue
                    }
                    switch frame {
                    case .none:
                        break
                    case .reset(let grid, let bytes):
                        yield(.passive(.reset(sequence: 0, grid: grid, bytes: bytes)), to: id, fullResync: true)
                    case .delta(let bytes):
                        yield(.passive(.delta(sequence: 0, bytes: bytes)), to: id, fullResync: false)
                    }
                    continue
                }
                let frame = full
                    ? attachment.encoder.fullResyncFrame(from: screen, trace: performanceTrace)
                    : attachment.encoder.updateFrame(from: screen, trace: performanceTrace)
                attachment.needsResync = false
                attachments[id] = attachment
                if case .none = frame { continue }
                yield(.bytes(frame.bytes), to: id, fullResync: frame.isReset)
            }
        }

        func finish() {
            dispatchPrecondition(condition: .onQueue(queue))
            guard !finished else { return }
            sourceEndAdmission.contextChanged()
            if !childReaped, process != nil {
                // Keep ownership until the reap callback or the final-stage reaper handoff.
                teardownLifetime = self
                startTermination()
            }
            finished = true
            statusRouter.terminalEnded()
            invalidateControl()
            controlInputBarrier(epoch: nil, attachment: nil)
            controlRoutes?.remove(session.id)
            routes?.remove(session.id)
            writes.stop()
            finishAttachments()
            changes.finish()
            if childReaped { process = nil }
        }

        private func finishAttachments() {
            presentationTimer?.cancel(); presentationTimer = nil
            let waiting = admissions; admissions.removeAll()
            for item in waiting.values { item.completion?(.failure(HostFailureDiagnostics.notRunning("finishAttachments.pendingAdmission", terminal: session.id, state: session.process, stopped: finished))) }
            tabPresentation.end()
            for attachment in attachments.values {
                attachment.onPassiveEnd?()
                attachment.continuation.finish()
            }
            attachments.removeAll()
            focusedAttachments.removeAll()
        }
    }
}

private extension String {
    func trimmingTrailingSpaces() -> String {
        String(reversed().drop(while: { $0 == " " }).reversed())
    }
}
