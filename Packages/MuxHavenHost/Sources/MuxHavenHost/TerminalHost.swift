import Foundation
import MuxHavenCore

/// One conversation attachment. The first update is always a full snapshot.
public struct OpenCodeConversationAttachment: Sendable {
    public let id: UUID
    public let terminalID: TerminalSessionID
    public let controlling: Bool
    public let updates: AsyncStream<OpenCodeConversationUpdate>

    public init(
        id: UUID = UUID(),
        terminalID: TerminalSessionID,
        controlling: Bool,
        updates: AsyncStream<OpenCodeConversationUpdate>
    ) {
        self.id = id
        self.terminalID = terminalID
        self.controlling = controlling
        self.updates = updates
    }
}

/// One event on a passive (read-only network) attachment.
///
/// A reset carries a complete canonical screen and the exact grid that screen was rendered
/// into. Both are captured together on the terminal's serial queue, so a viewer never has to
/// pair snapshot bytes with a separately sampled grid. A delta applies only to the reset
/// immediately before it. `sequence` starts at 1 for each attachment and advances for every
/// event the producer attempts to deliver; a consumer must reject any event (reset or delta)
/// that is not exactly one past the last applied event. A producer that cannot deliver an
/// event retires the attachment rather than scheduling a replacement reset.
public enum PassivePresentationUpdate: Equatable, Sendable {
    case reset(sequence: UInt64, grid: TerminalGrid, bytes: [UInt8])
    case delta(sequence: UInt64, bytes: [UInt8])
}

/// One update for an attached client. `bytes` is Host-generated presentation data, never raw PTY output.
public enum PresentationUpdate: Equatable, Sendable {
    case bytes([UInt8])
    case title(String)
    case bell
    case attention(String)
    case process(TerminalProcessState)
    case control(Bool)
    /// Client-local reconnect lifecycle; deliberately excluded from the Host wire.
    case synchronization(Bool)
    /// Read-only LAN presentation. Ordinary local and Unix attachments never emit this case;
    /// they keep the legacy `.bytes` producer and wire representation.
    case passive(PassivePresentationUpdate)
}

/// A client's view of one terminal. Local attachments start with a full `.bytes`
/// resynchronization; an `attachPassive` viewer starts with `.passive(.reset)`.
public struct TerminalAttachment: Sendable {
    public let id: UUID
    public let terminalID: TerminalSessionID
    public let controlling: Bool
    public let updates: AsyncStream<PresentationUpdate>

    public init(id: UUID = UUID(), terminalID: TerminalSessionID, updates: AsyncStream<PresentationUpdate>, controlling: Bool = true) {
        self.controlling = controlling
        self.id = id
        self.terminalID = terminalID
        self.updates = updates
    }
}

/// The default colors terminals report to programs and present to clients.
///
/// Font, background opacity and selection color belong to each client and are not part of it.
public struct TerminalAppearance: Codable, Equatable, Sendable {
    /// The near-black base of the supported OpenCode dark TUI. Explicit program colors win.
    public static let openCodeBackground = RGB(red: 10, green: 10, blue: 10)

    public struct RGB: Codable, Equatable, Sendable {
        public var red: UInt8
        public var green: UInt8
        public var blue: UInt8

        public init(red: UInt8, green: UInt8, blue: UInt8) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    public var foreground: RGB
    public var background: RGB
    /// The cursor color; nil follows the foreground.
    public var cursor: RGB?
    /// ANSI colors 0–15: black, red, green, yellow, blue, magenta, cyan, white, then the bright forms.
    public let ansi: [RGB]

    func resolvingBackground(for harness: HarnessKind) -> Self {
        var resolved = self
        if harness == .opencode { resolved.background = Self.openCodeBackground }
        return resolved
    }

    public init(foreground: RGB, background: RGB, cursor: RGB? = nil, ansi: [RGB]) {
        precondition(ansi.count == 16, "An appearance has exactly 16 ANSI colors")
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.ansi = ansi
    }
}

public enum TerminalHostError: Error, Codable, Equatable, Sendable {
    case unknownTerminal
    case notRunning
    case stillRunning
    case tooManyTerminals
    case invalidSize
    case launchFailed(String)
    case openCodeConfigurationUnavailable
    case openCodeTabs(OpenCodeTabError)
    /// Owner-bound End and Forget failures. `endedNotCleared` means the exact
    /// process exit was confirmed but the record could not be removed.
    case endAndForget(HostEndAndForgetIssue)
    /// The surface-switch dispatch reached the Host but no confirmation arrived before
    /// the switch-specific deadline. The shared channel remains healthy and the Host
    /// may still commit; this is not a stop signal and must never be presented as one.
    case surfaceSwitchOutcomeUnknown
}

public enum HostEndAndForgetIssue: String, Codable, Equatable, Sendable {
    case unsupported
    case ineligible
    case staleReview
    case exitUnconfirmed
    case endedNotCleared
}

/// The boundary between clients and the owner of PTYs.
///
/// Closing a view calls `detach` only; it never ends a process. Ending one is `terminate`.
public protocol TerminalHost: Sendable {
    func runtimeInfo() async -> HostRuntimeInfo?
    func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree
    func worktrees(at directory: String) async throws -> [GitWorktree]
    func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot
    func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview
    /// Launches a new terminal.
    ///
    /// Failures found before the child runs (invalid spec or size, missing or non-executable
    /// program, unusable working directory, PTY or spawn failure, live-terminal limit) throw and
    /// leave no record. A child that starts but cannot exec — for example a script whose
    /// interpreter is missing — is a record that ends with the child's exit status.
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession
    func sessions() async -> [TerminalSession]
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws
    func availabilityProblem() async -> String?
    func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID, target: OpenCodeResumeContext?, newConversation: Bool) async throws -> TerminalSession
    func terminateForQuit(_ ids: [TerminalSessionID]) async throws
    func takeControl(_ id: TerminalSessionID) async throws
    func loadMoreHistory() async
    func moreHistoryAvailable() async -> Bool
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment
    func attach(_ terminalID: TerminalSessionID, openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment
    /// Watches one synchronized writable PTY attachment's managed Claude GUI
    /// permission question. The first value is the current question or nil.
    /// Cancelling the returned stream revokes this viewer. Older Hosts return
    /// an already-finished stream.
    func watchClaudePermission(_ terminal: TerminalSessionID, attachmentID: UUID) async -> AsyncStream<ClaudePermissionRequest?>
    /// Redeems one verdict. The Host rechecks the attachment and pending
    /// request, and only the first accepted verdict wins.
    func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision,
                                terminal: TerminalSessionID, attachmentID: UUID) async throws
    /// Releases a watch's interest when its last eligible viewer disappeared.
    func revokeClaudePermission(_ requestID: UUID, terminal: TerminalSessionID) async
    /// Creates one Host-owned conversation surface. Failures release every lease and leave
    /// no catalogue record.
    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession
    /// Retries keep the caller's operation identity. Managed owners must bind it
    /// to their durable create intent before starting a lifetime.
    func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession
    func createPinnedAutomationDraft(in directory: String, service: OpenCodeAutomationService,
                                     operationID: UUID) async throws -> TerminalSession
    func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment
    func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID, requestSequence: UInt64, action: OpenCodeConversationAction) async throws
    func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID, messageID: String, toolID: String) async throws -> OpenCodeToolDetail
    func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws
    func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String]
    /// One typed OpenCode automation operation. The Host resolves the private
    /// service endpoint from `(host, service generation)`; no URL, password or
    /// raw provider payload crosses this boundary. Listing starts no service and
    /// takes no lease.
    func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse
    func performOpenCodeTabOperation(_ terminalID: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                     layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws
    func setOpenCodeTabsPresentation(_ terminalID: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                     layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) async throws
    /// Replaces the record's surface on the same generation. Task 11 implements it;
    /// until then every Host refuses without changing the record.
    func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface, operationID: UUID, draft: String?) async throws -> TerminalSession
    /// Ends one attachment's stream; the terminal keeps running. Detaching a focused attachment
    /// counts as losing focus.
    func detach(_ attachmentID: UUID) async
    /// Reports whether the view showing this attachment has keyboard focus.
    ///
    /// A terminal is focused while any of its attachments is. The Host, not the client, reports
    /// focus changes to a program that enabled focus reporting (DECSET 1004); the presentation
    /// stream never enables focus reporting in the client. Unknown attachments are ignored.
    func setFocus(_ attachmentID: UUID, focused: Bool) async
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws
    /// Accepts 2–512 columns and 2–256 rows; anything else throws `.invalidSize` and changes nothing.
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws
    func terminate(_ id: TerminalSessionID) async throws
    /// Removes an ended record; throws `.stillRunning` for live terminals.
    func forget(_ id: TerminalSessionID) async throws
    /// Reviews one live original managed PTY for the combined End and Forget
    /// action. Nil means this owner/route is not eligible; callers must not
    /// substitute another route or owner.
    func reviewEndAndForget(_ id: TerminalSessionID) async throws -> HostEndAndForgetReview?
    /// Ends the exact reviewed original PTY and removes its record only after
    /// the owner observed the exact exit and no cleanup remains unresolved.
    func endAndForget(_ review: HostEndAndForgetReview) async throws
    /// Last non-empty rows of the active screen as plain text (`lines` clamped to 1...10).
    /// Read-only: never attaches and never takes the control grant.
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String]
    /// Yields the current catalogue immediately, then after every change, coalesced.
    func sessionUpdates() async -> AsyncStream<[TerminalSession]>
    /// Sets the default colors of every terminal, live and later ones: what programs read back
    /// (OSC 4, 10, 11 and 12 queries) and what attached clients are told to show. Colors a
    /// program sets itself stay until the program resets them.
    func setAppearance(_ appearance: TerminalAppearance) async
    /// The executing info of the Host that owns this terminal, if it can be
    /// determined. A single-peer Host reports its own info.
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo?
    /// Launches one Host-owned agent main. Local agent orchestration only; a
    /// Host that does not advertise revision 1 must refuse before allocating.
    func createAgentMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession
    /// Executes one command from an agent main. The credential binds the caller
    /// to the main's owned children; `operationID` is stable across wait retries.
    func agentCommand(_ command: AgentCommand, credential: String, operationID: UUID) async throws -> AgentCommandReply
    /// Human-initiated orchestration UI reads and actions.
    func agentUI(_ request: AgentUIRequest) async throws -> AgentFamilySnapshot
    /// Releases every stream, attachment and grant this client holds. It never
    /// terminates a PTY or stops a Host.
    func disconnect() async
}

// In-process previews and the demo do not promise background retention.
public extension TerminalHost {
    func createAgentMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession {
        throw AgentOrchestrationError.unsupported
    }
    func agentCommand(_ command: AgentCommand, credential: String, operationID: UUID) async throws -> AgentCommandReply {
        throw AgentOrchestrationError.unsupported
    }
    func agentUI(_ request: AgentUIRequest) async throws -> AgentFamilySnapshot {
        throw AgentOrchestrationError.unsupported
    }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? { await runtimeInfo() }
    func disconnect() async {}
    func attach(_ terminalID: TerminalSessionID, openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment { try await attach(terminalID) }
    func watchClaudePermission(_ terminal: TerminalSessionID, attachmentID: UUID) async -> AsyncStream<ClaudePermissionRequest?> {
        AsyncStream { $0.finish() }
    }
    func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision,
                                terminal: TerminalSessionID, attachmentID: UUID) async throws {
        throw TerminalHostError.notRunning
    }
    func revokeClaudePermission(_ requestID: UUID, terminal: TerminalSessionID) async {}
    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func createPinnedAutomationDraft(in directory: String, service: OpenCodeAutomationService,
                                     operationID: UUID) async throws -> TerminalSession {
        throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
    }
    func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment { throw TerminalHostError.notRunning }
    func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID, requestSequence: UInt64, action: OpenCodeConversationAction) async throws { throw TerminalHostError.notRunning }
    func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID, messageID: String, toolID: String) async throws -> OpenCodeToolDetail { throw TerminalHostError.notRunning }
    func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws { throw TerminalHostError.notRunning }
    func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] { throw TerminalHostError.notRunning }
    func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        .failure(.unsupportedHost)
    }
    func performOpenCodeTabOperation(_ terminalID: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                     layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws { throw TerminalHostError.openCodeTabs(.unsupported) }
    func setOpenCodeTabsPresentation(_ terminalID: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                     layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) async throws { throw TerminalHostError.openCodeTabs(.unsupported) }
    func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface, operationID: UUID, draft: String?) async throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }

    func runtimeInfo() async -> HostRuntimeInfo? { nil }
    func createWorktree(_ request: WorktreeCreation, operationID: UUID) async throws -> GitWorktree { throw RepositoryProblem.unsupported }
    func worktrees(at directory: String) async throws -> [GitWorktree] { throw RepositoryProblem.unsupported }
    func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot { throw RepositoryProblem.unsupported }
    func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview { throw RepositoryProblem.unsupported }
    func availabilityProblem() async -> String? { nil }
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {}
    func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws {}
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID) async throws -> TerminalSession {
        try await recover(id, configuration: configuration, operationID: operationID, target: nil)
    }
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID, target: OpenCodeResumeContext?) async throws -> TerminalSession {
        try await recover(id, configuration: configuration, operationID: operationID, target: target, newConversation: false)
    }
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID, target: OpenCodeResumeContext?, newConversation: Bool) async throws -> TerminalSession {
        throw TerminalHostError.launchFailed("This Host does not support recovery")
    }
    func terminateForQuit(_ ids: [TerminalSessionID]) async throws {
        for id in ids { try await terminate(id) }
    }
    func reviewEndAndForget(_ id: TerminalSessionID) async throws -> HostEndAndForgetReview? { nil }
    func endAndForget(_ review: HostEndAndForgetReview) async throws {
        throw TerminalHostError.endAndForget(.unsupported)
    }
    func takeControl(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func loadMoreHistory() async {}
    func moreHistoryAvailable() async -> Bool { false }
}
