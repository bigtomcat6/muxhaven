#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost
import Observation

/// The Host boundary used by the permission panel. `TerminalConnection` implements it; tests
/// replace it so stream completion, visibility and decisions stay deterministic.
protocol ClaudePermissionChannel: Sendable {
    func claudePermissionRequests() async -> AsyncStream<ClaudePermissionRequest?>
    func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision) async
}

extension TerminalConnection: ClaudePermissionChannel {}

/// What the banner presents. The summary is the Host-provided exact text; views keep it in a
/// bounded scroll region rather than truncating it while the answer buttons are reachable.
struct ClaudePermissionPresentation: Sendable {
    let id: UUID
    /// The watch that produced this presentation. A reattached display cannot redeem a button
    /// rendered by an older watch even when the request ID is reused.
    let watchToken: UUID
    let toolName: String
    let summary: String
    let isSubmitting: Bool

    var title: String { Strings.permissionRequest }
    var toolLabel: String { Strings.claudePermissionTool }
    var allowTitle: String { Strings.claudePermissionAllow }
    var denyTitle: String { Strings.claudePermissionDeny }
}

/// One visible terminal's permission request. Watching is owned by the actual attachment:
/// `TerminalAttachmentView` attaches its connection and enables the model only while that
/// display is selected, visible, synchronized and writable. Leaving that state cancels the
/// subscription and clears the panel; it never changes the session's status.
@MainActor @Observable
final class ClaudePermissionModel {
    private(set) var request: ClaudePermissionRequest?
    private(set) var isSubmitting = false
    private(set) var isWatching = false

    @ObservationIgnored private var channel: (any ClaudePermissionChannel)?
    @ObservationIgnored private var eligible = false
    @ObservationIgnored private var attachmentOwner: UUID?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var watchGeneration = UUID()
    @ObservationIgnored private var submissionTask: Task<Void, Never>?
    @ObservationIgnored private var submissionToken = UUID()
    @ObservationIgnored private var dispatchGuard: @MainActor @Sendable () -> Bool = { true }

    init(channel: (any ClaudePermissionChannel)? = nil) {
        self.channel = channel
    }

    isolated deinit {
        watchTask?.cancel()
        submissionTask?.cancel()
    }

    var presentation: ClaudePermissionPresentation? {
        guard let request else { return nil }
        return ClaudePermissionPresentation(
            id: request.id, watchToken: watchGeneration, toolName: request.toolName,
            summary: request.summary, isSubmitting: isSubmitting
        )
    }

    /// The view supplies the live route/window check used again when a rendered button is
    /// actually dispatched. This is not the same as the asynchronous eligibility update from
    /// SwiftUI, which can lag behind a minimize or route change.
    func setDispatchGuard(_ isEligible: @escaping @MainActor @Sendable () -> Bool) {
        dispatchGuard = isEligible
    }

    /// The terminal view supplies the one connection it attached. A different attachment owner
    /// supersedes all older callbacks; an old coordinator can no longer enable or tear down the
    /// new live panel.
    func attach(_ channel: any ClaudePermissionChannel, owner: UUID) {
        if attachmentOwner != owner {
            stopWatching()
            attachmentOwner = owner
            eligible = false
        } else {
            stopWatching()
        }
        self.channel = channel
        if eligible { startWatchingIfPossible() }
    }

    /// The owning view is gone. This is the authoritative cleanup for the view lifetime.
    func detach() {
        channel = nil
        eligible = false
        attachmentOwner = nil
        stopWatching()
    }

    /// A superseded coordinator's detach cannot tear down the replacement display.
    func detach(owner: UUID) {
        guard attachmentOwner == owner else { return }
        detach()
    }

    /// True only for the selected, visible, synchronized and writable terminal display.
    /// A stale owner's eligibility update is ignored.
    func setEligible(_ value: Bool, owner: UUID) {
        guard attachmentOwner == owner, eligible != value else { return }
        eligible = value
        if value { startWatchingIfPossible() } else { stopWatching() }
    }

    /// Applies an optional Host snapshot. `nil` clears the panel; an immediately finished stream
    /// means an older Host, remote viewer or unavailable attachment, so nothing is shown.
    func receive(_ value: ClaudePermissionRequest?) {
        if request?.id != value?.id { cancelSubmission() }
        request = value
    }

    /// Captures the rendered request/watch identity at the button action and starts the answer
    /// immediately. The Host method is still the authority for the live attachment binding.
    func submit(_ decision: ClaudePermissionDecision, for requestID: UUID, watchToken: UUID) {
        guard let pending = beginSubmission(decision, for: requestID, watchToken: watchToken) else {
            return
        }
        let channel = pending.channel
        submissionTask = Task { [weak self] in
            guard let self else { return }
            // The route/window or watch state can change between the button action and this
            // queued task running. Recheck the live guard and the exact identities captured at
            // dispatch; the Host may still consider the older watch live at this point.
            guard self.canDispatch(pending) else {
                self.abandonSubmission(pending)
                return
            }
            await channel.answerClaudePermission(requestID, decision: decision)
            self.finishSubmission(pending)
        }
    }

    /// Test seam and the direct form of the same guarded submission.
    func answer(_ decision: ClaudePermissionDecision, for requestID: UUID,
                watchToken: UUID) async {
        guard let pending = beginSubmission(decision, for: requestID, watchToken: watchToken) else {
            return
        }
        await pending.channel.answerClaudePermission(requestID, decision: decision)
        finishSubmission(pending)
    }

    private struct Submission: Sendable {
        let token: UUID
        let watchToken: UUID
        let requestID: UUID
        let channel: any ClaudePermissionChannel
    }

    private func beginSubmission(_ decision: ClaudePermissionDecision, for requestID: UUID,
                                 watchToken: UUID) -> Submission? {
        guard isWatching, eligible, dispatchGuard(), let channel, let request,
              request.id == requestID, self.watchGeneration == watchToken, !isSubmitting else {
            return nil
        }
        let token = UUID()
        submissionToken = token
        isSubmitting = true
        return Submission(token: token, watchToken: watchToken, requestID: requestID, channel: channel)
    }

    /// Rechecked immediately before the channel send, since `submit` only validates at the
    /// button action and the task may start after a minimize, route change or newer request.
    private func canDispatch(_ submission: Submission) -> Bool {
        !Task.isCancelled
            && isWatching && eligible && dispatchGuard()
            && submissionToken == submission.token
            && watchGeneration == submission.watchToken
            && request?.id == submission.requestID
    }

    /// Resets only the matching in-flight submission. A superseded token, watch or request
    /// belongs to newer state and must be left untouched.
    private func abandonSubmission(_ submission: Submission) {
        guard submissionToken == submission.token else { return }
        submissionToken = UUID()
        submissionTask = nil
        isSubmitting = false
    }

    private func finishSubmission(_ submission: Submission) {
        guard submissionToken == submission.token,
              watchGeneration == submission.watchToken,
              request?.id == submission.requestID else { return }
        submissionToken = UUID()
        submissionTask = nil
        isSubmitting = false
    }

    /// Invalidates the in-flight answer's ability to reset presentation state after loss.
    private func cancelSubmission() {
        submissionTask?.cancel()
        submissionTask = nil
        submissionToken = UUID()
        isSubmitting = false
    }

    private func startWatchingIfPossible() {
        guard eligible, !isWatching, let channel else { return }
        isWatching = true
        let generation = UUID()
        watchGeneration = generation
        watchTask = Task { [weak self] in
            let requests = await channel.claudePermissionRequests()
            guard let self, !Task.isCancelled, self.isWatching,
                  self.watchGeneration == generation else { return }
            for await request in requests {
                guard !Task.isCancelled, self.isWatching,
                      self.watchGeneration == generation else { return }
                self.receive(request)
            }
            guard !Task.isCancelled, self.isWatching,
                  self.watchGeneration == generation else { return }
            self.finishWatching()
        }
    }

    private func stopWatching() {
        watchGeneration = UUID()
        watchTask?.cancel()
        watchTask = nil
        isWatching = false
        cancelSubmission()
        receive(nil)
    }

    private func finishWatching() {
        isWatching = false
        watchTask = nil
        cancelSubmission()
        receive(nil)
    }
}
#endif
