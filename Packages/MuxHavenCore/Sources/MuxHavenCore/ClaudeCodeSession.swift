import Foundation

/// Durable, Codable snapshot of a managed Claude Code session.
///
/// This is the Host/Core contract for App-side restore and display. The Host
/// populates it from verified hook events only; arbitrary shell invocations or
/// stale bindings never produce a value. Fields are bounded and sanitized so
/// they are safe to persist and render without additional validation.
public struct ClaudeCodeSession: Codable, Equatable, Sendable {
    /// Harness-reported session identity (`session_id`). Always present when the
    /// snapshot exists; nil snapshots mean no verified Claude session is bound.
    public var sessionID: HarnessSessionID
    /// Absolute transcript path reported by the harness. Sanitized to remove
    /// control/format characters; never used for filesystem access by clients.
    public var transcriptPath: String
    /// Normalized first-prompt title, bounded to `AttentionText.maximumLength`.
    /// Updated on `/clear` and `/resume` SessionStart events; empty when no
    /// prompt has been observed yet.
    public var title: String
    /// High-level state derived from hook events. Independent of
    /// `AgentStatus` so App can render Claude-specific labels without
    /// re-deriving them from generic activity.
    public var state: ClaudeCodeSessionState

    public init(sessionID: HarnessSessionID, transcriptPath: String, title: String, state: ClaudeCodeSessionState) {
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.title = title
        self.state = state
    }
    /// A replacement PTY may resume only a UUID-shaped identity. Hook/session
    /// identifiers are normally UUIDs; anything else is kept for display but is
    /// never placed on a `--resume` command line or restored through a Host
    /// transfer that an older build could misread.
    public var hasResumableIdentity: Bool { UUID(uuidString: sessionID.rawValue) != nil }
    /// A replacement PTY has not yet observed any event from the resumed
    /// conversation, so it starts idle rather than displaying the previous
    /// lifetime's state. Session identity, title and transcript remain.
    public var resuming: ClaudeCodeSession {
        var copy = self
        copy.state = .idle
        return copy
    }
}

/// Coarse Claude Code session state surfaced to the App.
///
/// Mapped directly from verified hook events; never inferred from Stop/idle
/// alone. `needsConfirmation` requires an explicit permission_prompt
/// Notification; `ended` requires SessionEnd. Stale/reordered events do not
/// change state unless they target the currently bound session.
public enum ClaudeCodeSessionState: String, Codable, Sendable {
    case running
    case needsConfirmation
    case idle
    case ended
}