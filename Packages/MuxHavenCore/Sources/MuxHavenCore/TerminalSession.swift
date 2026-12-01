import Foundation

/// Host catalogue record for one Host-created terminal; presentation state lives in the app.
public struct TerminalSession: Identifiable, Codable, Equatable, Sendable {
    public let id: TerminalSessionID
    /// Live launch-scoped projections; persistence excludes these fields.
    public var openCodeNativeTabs: OpenCodeNativeTabsState?
    public var openCodeAttention: OpenCodeAttentionState?
    public var title: String
    /// Directory the terminal was launched in; never updated when the shell changes directory.
    public var workingDirectory: String
    /// The kind the terminal was launched as; the harness running now is `activity?.harness`.
    public var openCodeConfiguration: OpenCodeConfigurationReference?
    /// OpenCode client surface for this Host-created lifetime; nil for ordinary terminals
    /// and TUI launches. Optional, so records written before surfaces existed decode as nil.
    public var surface: OpenCodeSurface?
    /// Root conversation sessions in tab order for a conversation surface. This is durable
    /// metadata only: transcript rows never enter the catalogue. Missing keys decode as nil.
    public var openCodeConversationTabs: [HarnessSessionID]?
    /// The selected conversation tab; nil is the surface's home route.
    public var openCodeConversationSelected: HarnessSessionID?
    /// Verified managed Claude Code session, retained across app reconnects and Host restarts.
    /// Optional so catalogues written before this field existed decode unchanged.
    public var claudeCodeSession: ClaudeCodeSession?
    public var recordID: SessionRecordID?
    public var metadata: SessionMetadata?
    public var openCodeResume: OpenCodeResumeContext?
    public var retentionReason: SessionRetentionReason?
    public var retentionWarning: String?
    public var recoveryHarness: HarnessKind?
    public var harness: HarnessKind
    /// The harness session the terminal's status is bound to.
    public var harnessSessionID: HarnessSessionID?
    /// Nil while no harness runs in the terminal; a plain shell is not monitored.
    public var activity: HarnessActivity?
    public var process: TerminalProcessState
    /// OpenCode's dark surface also covers default cells and client margins. An authoritative
    /// shell handoff takes precedence over the original launch kind and retained activity.
    public var usesOpenCodeBackground: Bool {
        if let recoveryHarness { return recoveryHarness == .opencode }
        if let activity {
            return activity.harness == .opencode && (!activity.ended || !process.isLive)
        }
        return harness == .opencode
    }
    public let createdAt: Date
    /// Last PTY output, input or process exit observed by the Host.
    public var lastActivityAt: Date

    public init(
        id: TerminalSessionID = TerminalSessionID(),
        title: String,
        workingDirectory: String,
        harness: HarnessKind,
        harnessSessionID: HarnessSessionID? = nil,
        activity: HarnessActivity? = nil,
        process: TerminalProcessState = .starting,
        createdAt: Date = Date(),
        lastActivityAt: Date? = nil,
        openCodeConfiguration: OpenCodeConfigurationReference? = nil,
        recordID: SessionRecordID? = nil, metadata: SessionMetadata? = nil,
        openCodeResume: OpenCodeResumeContext? = nil, retentionReason: SessionRetentionReason? = nil,
        surface: OpenCodeSurface? = nil,
        openCodeConversationTabs: [HarnessSessionID]? = nil,
        openCodeConversationSelected: HarnessSessionID? = nil,
        claudeCodeSession: ClaudeCodeSession? = nil
    ) {
        self.recordID = recordID; self.metadata = metadata
        self.openCodeResume = openCodeResume; self.retentionReason = retentionReason
        self.openCodeConversationTabs = openCodeConversationTabs
        self.openCodeConversationSelected = openCodeConversationSelected
        self.claudeCodeSession = claudeCodeSession
        self.id = id
        self.title = title
        self.workingDirectory = workingDirectory
        self.harness = harness
        self.openCodeConfiguration = openCodeConfiguration
        self.surface = surface
        self.harnessSessionID = harnessSessionID
        self.activity = activity
        self.process = process
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt ?? createdAt
    }
}