#if os(macOS)
import Foundation
import MuxHavenCore

extension ClaudeCodeSession {
    /// The Host sanitizes verified hook titles already; clean a persisted record again so an
    /// older build cannot introduce control characters into the sidebar or window title.
    var displayTitle: String? {
        // Host-normalized titles have no surrounding whitespace; trim a persisted
        // older value so an all-whitespace title never replaces the terminal name.
        let sanitized = AttentionText.sanitize(title).trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? nil : sanitized
    }

    /// A saved snapshot can outlive the Host that wrote it. Offer `--resume` and
    /// Host-transfer restoration only for a bounded identity the existing launch
    /// can pass through; Core owns that UUID check so the App and Host agree.
    var hasRecoverableSessionID: Bool { hasResumableIdentity }
}

extension TerminalSession {
    /// A verified Claude conversation this App can hand to a resume/recovery path.
    /// A stored snapshot without a UUID-shaped identity stays display-only.
    var hasResumableClaudeConversation: Bool {
        (recoveryHarness ?? harness) == .claudeCode
            && claudeCodeSession?.hasRecoverableSessionID == true
    }
    /// A verified Claude prompt title, or nil when the bridge has no evidence. Callers keep the
    /// ordinary terminal title in that case; a user label still wins in `displayName`.
    var claudeCodeDisplayTitle: String? { claudeCodeSession?.displayTitle }

    /// Claude publishes four coarse states independently of generic agent activity. Map them
    /// onto the existing status vocabulary, keeping elapsed and stale timing when it agrees.
    /// Other harnesses keep the established activity label and never enter this branch.
    var presentedStatusLabel: StatusLabel {
        guard let claudeCodeSession else { return StatusLabel.label(for: self) }
        // A snapshot is history, not proof of the current moment. An ended terminal
        // keeps its observed outcome/exit, and lost ingress keeps the monitoring
        // gap instead of animating the last Claude state indefinitely.
        if activity?.ended == true {
            return StatusLabel.label(for: self)
        }
        if claudeCodeSession.state != .ended,
           (activity?.status.monitoring == .lost || activity?.status.agent == .disconnected) {
            return StatusLabel.label(for: self)
        }
        let status = activity?.status
        switch claudeCodeSession.state {
        case .running:
            let since = (status?.agent == .working) ? status?.since : nil
            return .working(since: since)
        case .needsConfirmation:
            let agrees = status?.agent == .waitingForInput
            return .waiting(
                since: agrees ? status?.since : nil,
                stale: agrees ? status?.isStale == true : false
            )
        case .idle:
            return .idle
        case .ended:
            return .exited
        }
    }
}
#endif
