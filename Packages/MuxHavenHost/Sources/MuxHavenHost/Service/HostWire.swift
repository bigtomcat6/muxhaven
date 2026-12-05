import Foundation
import MuxHavenCore

struct HostHello: Codable, Sendable {
    static let version = 1
    let version: Int
    let hostID: UUID
    let generation: UUID
    var discoveryRevision: Int? = 1
    var openCodeTabAttentionRevision: Int?
    var openCodeNativeTabsRevision: Int?
    var supportsOpenCodeTabs: Bool { openCodeTabAttentionRevision == 1 && openCodeNativeTabsRevision == 1 }
    var openCodeLaunchRevision: Int?
    var repositoryRevision: Int? = 1
    var worktreeRevision: Int? = 1
    var openCodeSharedServiceRevision: Int?
    var openCodeConversationRevision: Int?
    /// Present only for a managed runtime that enforces directory ownership.
    var hostLifecycleRevision: Int?
    /// Present only when this runtime can receive reviewed record transfers.
    var recordTransferRevision: Int?
    /// Present only for a managed owner that enforces the complete reviewed
    /// maintenance contract. Exactly revision 1 is supported.
    var maintenanceRevision: Int?
    var surfaceLifecycleRevision: Int?
    var endAndForgetRevision: Int?
    /// Present only when this runtime can import one verified Claude snapshot.
    var claudeRecoveryRevision: Int?
    /// Present only when this runtime can show and redeem one managed Claude
    /// GUI permission prompt. Absence keeps old App clients fully working.
    var claudePermissionRevision: Int?
    /// Present only when this runtime can run local agent orchestration.
    /// Absence keeps old App clients and old Hosts fully working.
    var agentOrchestrationRevision: Int?
    /// Present only after the Host bound its dedicated peer-messaging listener.
    /// Absence means an older Host or a failed listener, never a fallback.
    var agentMessagingRevision: Int?
    var supportsAgentMessaging: Bool {
        agentMessagingRevision == HostRuntimeInfo.currentAgentMessagingRevision
    }
    /// Present only when the Host can enumerate already-running owned OpenCode
    /// services and perform typed automation operations. Absence is an older Host.
    var openCodeAutomationsRevision: Int?
    var supportsOpenCodeAutomations: Bool {
        openCodeAutomationsRevision == HostRuntimeInfo.currentOpenCodeAutomationsRevision
    }
    var pinnedAutomationDraftRevision: Int?
    /// Present only when this exact Host serves local-owner device access
    /// administration. Absence keeps old App clients and old Hosts byte-shape
    /// compatible; a new App must not send administration frames without it.
    var deviceAccessRevision: Int? = nil
    /// Present only when this exact Host serves the additive local-owner LAN
    /// sharing status and explicit authorization seam. Absence means an older
    /// Host; new Apps must not send these frames to it. Revision 1 is the only
    /// supported value and remains compatible with deviceAccessRevision 1.
    var deviceAccessAdministrationRevision: Int? = nil
    var buildIdentity: RuntimeBuildIdentity?
    /// Exact revision 1 only. A missing value is an older Host and receives no
    /// agent orchestration frames at all.
    var supportsAgentOrchestration: Bool {
        agentOrchestrationRevision == HostRuntimeInfo.currentAgentOrchestrationRevision
    }

    func validateAgentOrchestration(_ operation: HostRequest.Operation) throws {
        if operation.requiresAgentOrchestration, !supportsAgentOrchestration {
            throw AgentOrchestrationError.unsupported
        }
    }

    var supportsConversation: Bool {
        (openCodeLaunchRevision ?? 0) >= HostRuntimeInfo.minimumOpenCodeConversationLaunchRevision
            && openCodeConversationRevision == HostRuntimeInfo.currentOpenCodeConversationRevision
    }
    /// Exactly revision 1 is the local-owner control administration contract.
    /// Missing or unrecognized values never enable its request frames.
    var supportsDeviceAccess: Bool { deviceAccessRevision == 1 }
    /// Exactly revision 1 adds LAN sharing status and explicit local sharing
    /// authorization on the same verified Unix owner route. It requires the
    /// existing control revision so old control frames keep their meaning.
    var supportsDeviceAccessAdministration: Bool {
        deviceAccessAdministrationRevision == 1 && supportsDeviceAccess
    }
    var supportsReliableStatus: Bool {
        (buildIdentity?.statusRevision ?? 0) >= RuntimeBuildIdentity.currentStatusRevision
    }
    var supportsMaintenance: Bool {
        maintenanceRevision == HostRuntimeInfo.currentMaintenanceRevision
            && (hostLifecycleRevision ?? 0) >= HostRuntimeInfo.currentHostLifecycleRevision
            && (recordTransferRevision ?? 0) >= HostRuntimeInfo.currentRecordTransferRevision
    }

    var supportsSurfaceLifecycle: Bool {
        surfaceLifecycleRevision == HostRuntimeInfo.currentSurfaceLifecycleRevision
            && supportsConversation
            && (hostLifecycleRevision ?? 0) >= HostRuntimeInfo.currentHostLifecycleRevision
            && (recordTransferRevision ?? 0) >= HostRuntimeInfo.currentRecordTransferRevision
    }

    var supportsEndAndForget: Bool {
        endAndForgetRevision == HostRuntimeInfo.currentEndAndForgetRevision
            && (hostLifecycleRevision ?? 0) >= HostRuntimeInfo.currentHostLifecycleRevision
    }

    /// The target must explicitly advertise Claude snapshot restoration; a
    /// missing revision means its `HostRestoration` decoder predates the case.
    var supportsClaudeRecovery: Bool {
        claudeRecoveryRevision == HostRuntimeInfo.currentClaudeRecoveryRevision
            && (hostLifecycleRevision ?? 0) >= HostRuntimeInfo.currentHostLifecycleRevision
            && (recordTransferRevision ?? 0) >= HostRuntimeInfo.currentRecordTransferRevision
    }

    /// Exact revision 1 only. A missing value is an older Host and receives no
    /// permission frames at all.
    var supportsClaudePermission: Bool {
        claudePermissionRevision == HostRuntimeInfo.currentClaudePermissionRevision
    }

    func validateSurfaceLifecycle(required: Bool) throws {
        let managed = hostLifecycleRevision != nil || recordTransferRevision != nil
            || buildIdentity?.hostBuild != nil
        if required, managed, !supportsSurfaceLifecycle {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
    }

    /// Launch-policy wire revisions: 2 for 2.1.4, 3 for 2.2.0, 4 for other stable
    /// 2.2.x, 5 for the 2.3.x admission, and 6 for the 2.4.x TUI admission. Native
    /// 2.4.x conversations additionally require revision 7 through the conversation
    /// policy. A revision-4 Host predates 2.3, a revision-5 Host predates the 2.4
    /// TUI, and a revision-6 Host predates native 2.4 conversations; none must
    /// receive a launch or recovery it cannot run.
    private static func requiredOpenCodeLaunchRevision(for providerVersion: String?) -> Int {
        guard OpenCodeLaunchProfile.supportsNativeTabs(in: providerVersion) else { return 2 }
        if providerVersion == "2.2.0" { return 3 }
        if providerVersion?.hasPrefix("2.3.") == true { return 5 }
        if providerVersion?.hasPrefix("2.4.") == true { return 6 }
        return 4
    }

    func validateOpenCodeLaunch(required: Bool, providerVersion: String? = nil) throws {
        try Self.validateOpenCodeLaunch(
            required: required, providerVersion: providerVersion,
            launchRevision: openCodeLaunchRevision,
            sharedServiceRevision: openCodeSharedServiceRevision)
    }

    /// The same policy against an already-connected peer's advertised runtime
    /// info. Lifecycle preflight must use the TARGET Host's revision, because a
    /// local native-recovery check resolves this App's executable and cannot
    /// prove that an older Host understands the restored version.
    static func validateOpenCodeLaunch(required: Bool, providerVersion: String?,
                                       launchRevision: Int?,
                                       sharedServiceRevision: Int?) throws {
        let revision = requiredOpenCodeLaunchRevision(for: providerVersion)
        if required, (launchRevision ?? 0) < revision {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
        }
        if required, providerVersion?.hasPrefix("1.") != true, (sharedServiceRevision ?? 0) < 1 {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
        }
    }

    func validateRepository(_ operation: HostRequest.Operation) throws {
        if operation.isWorktreeOperation {
            guard (worktreeRevision ?? 0) >= HostRuntimeInfo.currentWorktreeRevision else { throw RepositoryProblem.unsupported }
            return
        }
        if operation.isRepositoryRead, (repositoryRevision ?? 0) < HostRuntimeInfo.currentRepositoryRevision { throw RepositoryProblem.unsupported }
    }

    func validateDiscovery(_ operation: HostRequest.Operation) throws {
        let required: Bool
        switch operation {
        case .create(let spec): required = spec.startup != nil
        case .recover: required = true
        default: required = false
        }
        if required, (discoveryRevision ?? 0) < 1 {
            throw TerminalHostError.launchFailed("An older background Host is still running. Existing terminals are preserved. After finishing your tasks, choose Update Background Host in Settings before starting or restoring a harness.")
        }
        if case .recover(_, _, let target, _) = operation, target != nil {
            try validateOpenCodeLaunch(required: true, providerVersion: target?.launch.reportedVersion)
        }
    }
}

extension HostRestoration {
    /// The exact OpenCode release a native recovery would launch. A fresh
    /// harness has no saved release, so its target remains the Host's own
    /// local runtime resolution.
    var openCodeProviderVersion: String? {
        guard case .openCode(let resume) = self else { return nil }
        return resume.launch.reportedVersion
    }
}

extension HostRecreateAuthorization {
    var restoration: HostRestoration {
        switch self {
        case .ended(let receipt): receipt.context.restoration
        case .reviewedRecovery(let review): review.context.restoration
        }
    }
}

struct HostRequest: Codable, Sendable {
    var id = UUID()
    var generation: UUID?
    var issuedAt = Date()
    var operation: Operation
    enum Operation: Codable, Sendable, Equatable {
        case hello(Int), list, subscribe, cancel(UUID)
        /// Local Unix owner only; gated by the negotiated device access revision.
        case deviceAdministration(DeviceAdministrationOperation)
        case createWorktree(WorktreeCreation)
        case worktrees(String)
        var isWorktreeMutation: Bool { if case .createWorktree = self { true } else { false } }
        var isWorktreeOperation: Bool {
            switch self { case .worktrees, .createWorktree: true; default: false }
        }
        case repositorySnapshot(String), repositoryDiff(String, String, GitDiffSide)
        var isRepositoryRead: Bool {
            switch self { case .repositorySnapshot, .repositoryDiff, .worktrees: true; default: false }
        }
        case create(TerminalLaunchSpec)
        /// Local agent orchestration; the integer is the exact wire revision 1.
        /// The request ID is the operation identity, including wait retries.
        case createAgentMain(AgentMainLaunchRequest, Int)
        case agentCommand(AgentCommand, String, Int)
        case agentUI(AgentUIRequest, Int)
        case recover(TerminalSessionID, OpenCodeConfigurationReference?, OpenCodeResumeContext?, Bool)
        case mutation(TerminalSessionID, SessionMetadataMutation)
        case metadata(TerminalSessionID, SessionMetadata)
        case attachWithOpenCodeTabs(TerminalSessionID, Int)
        /// Revision 1 of the managed Claude GUI permission stream, bound to one
        /// existing synchronized writable PTY attachment.
        case watchClaudePermission(TerminalSessionID, UUID, Int)
        /// Revision 1 verdict bound to the exact live watch and attachment. The
        /// server rechecks both immediately before the first verdict is sent.
        case answerClaudePermission(TerminalSessionID, UUID, UUID, UUID,
                                    ClaudePermissionDecision, Int)
        case openCodeTabOperation(TerminalSessionID, UUID, UUID, UInt64, OpenCodeTabOperation)
        case openCodeTabsPresentation(TerminalSessionID, UUID, UUID, UInt64, UInt64, Bool)
        case createConversation(OpenCodeConversationRequest)
        case createPinnedAutomationDraft(String, OpenCodeAutomationService, Int)
        case attachConversation(TerminalSessionID, Int)
        case conversationAction(TerminalSessionID, UUID, UInt64, OpenCodeConversationAction)
        case conversationToolDetail(TerminalSessionID, HarnessSessionID, String, String)
        case conversationLoadOlder(TerminalSessionID, HarnessSessionID)
        case conversationFiles(TerminalSessionID, String)
        /// Revision 1 of the typed automation catalogue and mutation contract.
        /// Listing starts no service and takes no lease.
        case openCodeAutomation(OpenCodeAutomationRequest, Int)
        /// The UUID is the calling attachment; `HostRequest.id` is the switch operation ID.
        case switchSurface(TerminalSessionID, OpenCodeSurface, UUID, String?)
        case attach(TerminalSessionID), detach(UUID), focus(UUID, Bool)
        case input(TerminalSessionID, UUID, Data), resize(TerminalSessionID, UUID, Int, Int)
        case takeControl(TerminalSessionID, UUID)
        case terminate(TerminalSessionID), terminateForQuit([TerminalSessionID]), forget(TerminalSessionID)
        case reviewEndAndForget(TerminalSessionID), endAndForget(HostEndAndForgetReview)
        case preview(TerminalSessionID, Int), appearance(TerminalAppearance), loadMore, stopIfIdle
        case reviewForUpgrade(SessionRecordID, HostRestoration?)
        case endForUpgrade(HostUpgradePlan)
        case importForUpgrade(HostRecreateAuthorization, UUID)
        case upgradeStatus(UUID)
        case prepareRetirement(HostReference)
        case endForMaintenance(HostMaintenanceEndRequest)
        case maintenanceStatus(HostMaintenanceEffectIdentity)
        var isLifecycleOperation: Bool {
            switch self {
            case .reviewForUpgrade, .endForUpgrade, .importForUpgrade, .upgradeStatus,
                 .prepareRetirement:
                true
            default:
                false
            }
        }
        var requiresSurfaceLifecycle: Bool {
            let restoration: HostRestoration?
            switch self {
            case .createConversation, .createPinnedAutomationDraft, .switchSurface: return true
            case .reviewForUpgrade(_, let value): restoration = value
            case .endForUpgrade(let plan): restoration = plan.context.restoration
            case .importForUpgrade(let authorization, _):
                switch authorization {
                case .ended(let receipt): restoration = receipt.context.restoration
                case .reviewedRecovery(let review): restoration = review.context.restoration
                }
            default: return false
            }
            if case .openCodeConversation? = restoration { return true }
            return false
        }
        var isMaintenanceOperation: Bool {
            switch self {
            case .endForMaintenance, .maintenanceStatus: true
            default: false
            }
        }
        var requiresAgentOrchestration: Bool {
            switch self {
            case .createAgentMain, .agentCommand, .agentUI: true
            default: false
            }
        }
    }
}

struct HostResponse: Codable, Sendable {
    let id: UUID
    let generation: UUID
    var sequence: UInt64?
    let body: Body
    enum Body: Codable, Sendable {
        case hello(HostHello), sessions([TerminalSession], Bool)
        case session(TerminalSession), attachment(UUID, Bool), update(WirePresentation)
        case preview([String]), ok, failure(TerminalHostError)
        /// Additive local-owner control administration result. Old Apps never
        /// request it, so their response set keeps the existing shapes.
        case remoteControl(RemoteControlStatus)
        case controlFailure(RemoteControlAccessError)
        /// Additive local-owner LAN status/authorization result. Only a client
        /// that negotiated the administration revision receives it.
        case lanSharing(LANSharingStatus)
        case deviceAccessFailure(DeviceAdministrationError)
        case endAndForgetReview(HostEndAndForgetReview?)
        case worktree(GitWorktree)
        case worktrees([GitWorktree])
        case repositorySnapshot(RepositorySnapshot), repositoryDiff(GitDiffPreview), repositoryFailure(RepositoryProblem)
        case conversation(OpenCodeConversationUpdate)
        case conversationToolDetail(OpenCodeToolDetail)
        case conversationFiles([String])
        case openCodeAutomation(OpenCodeAutomationResponse)
        case recreateContext(HostRecreateContext)
        case sourceEndReceipt(HostSourceEndReceipt)
        case upgradeStatus(HostUpgradeStatus)
        case retirementReceipt(HostRetirementReceipt)
        case maintenanceEffectStatus(HostMaintenanceEffectStatus)
        /// Only sent to a client that negotiated revision 1 and opened a watch.
        case claudePermission(HostClaudePermissionUpdate)
        /// Local agent orchestration replies. A failure keeps its typed cause so
        /// the agent main never mistakes it for a completed turn or a timeout.
        case agentCommand(AgentCommandReply)
        case agentFamily(AgentFamilySnapshot)
        case agentFailure(AgentOrchestrationError)
    }
}

struct HostClaudePermissionUpdate: Codable, Equatable, Sendable {
    let version: Int
    let request: ClaudePermissionRequest?
}

/// Binary bytes use base64, avoiding JSON number-array expansion for terminal snapshots.
/// This allowlist belongs exclusively to the verified Unix transport. Nothing
/// here creates, opens, renames or terminates a terminal.
enum DeviceAdministrationOperation: Codable, Sendable, Equatable {
    case controlStatus
    case approveControl(UUID)
    case denyControl(UUID)
    case reclaimControl(TerminalSessionID)
    /// Read-only LAN sharing status for the exact owner. It never creates the
    /// namespace inbound store or activates a listener.
    case lanSharingStatus
    /// Explicit local-owner sharing authorization for this exact managed
    /// generation. The numeric interface/address is revalidated against the
    /// live interface table before any mutation; it is never a stale saved
    /// endpoint, active-pointer or old singleton fallback.
    case authorizeLANSharing(LANSharingSelection)
}

/// Local-owner LAN selection carried by the additive administration revision.
/// It is a request only; the Host mints authorization from its verified peer
/// context, exact running generation and trusted identity.
struct LANSharingSelection: Codable, Sendable, Equatable {
    let interface: String
    let address: String
    init(interface: String, address: String) {
        self.interface = interface
        self.address = address
    }
}

enum WirePresentation: Codable, Sendable {
    case bytes(Data), title(String), bell, attention(String), process(TerminalProcessState), control(Bool)
    init?(_ value: PresentationUpdate) {
        switch value {
        case .synchronization: return nil
        // Passive LAN frames are produced only by `attachPassive`; the local Unix
        // wire never carries them. A passive frame reaching this encoder is an
        // unsupported path, not a silent conversion to legacy bytes.
        case .passive: return nil
        case .bytes(let bytes): self = .bytes(Data(bytes))
        case .title(let title): self = .title(title)
        case .bell: self = .bell
        case .attention(let text): self = .attention(text)
        case .process(let state): self = .process(state)
        case .control(let control): self = .control(control)
        }
    }
    var value: PresentationUpdate {
        switch self {
        case .bytes(let data): .bytes(Array(data))
        case .title(let title): .title(title)
        case .bell: .bell
        case .attention(let text): .attention(text)
        case .process(let state): .process(state)
        case .control(let control): .control(control)
        }
    }
}
