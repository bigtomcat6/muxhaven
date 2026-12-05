#if os(macOS)
import Foundation
import MuxHavenCore

/// User-facing text. English is the base; translations live in `Resources/*.lproj`.
enum Strings {
    static var observationTitle: String { String(localized: "SSH task monitor…", bundle: bundle) }
    static var observationAlias: String { String(localized: "SSH alias", bundle: bundle) }
    static var observationHelper: String { String(localized: "Remote helper path", bundle: bundle) }
    static var observationDisclaimer: String { String(localized: "Read-only Host summary, not a full terminal. No input, attachment or Host startup.", bundle: bundle) }
    static var observationStale: String { String(localized: "Data is stale. Disconnection does not mean completion.", bundle: bundle) }
    static var observationOldStatus: String { String(localized: "Older Host status revision: monitoring details may be incomplete.", bundle: bundle) }
    static var observationPreview: String { String(localized: "Host viewport summary (up to 10 lines)", bundle: bundle) }
    static var observationNoPreview: String { String(localized: "No summary available.", bundle: bundle) }
    static var observationInvalidConfiguration: String { String(localized: "Use a plain SSH alias and an absolute helper path.", bundle: bundle) }
    static var observationDisconnected: String { String(localized: "Observation unavailable. Check SSH authentication, known hosts and the remote helper path, then reconnect.", bundle: bundle) }
    static func observationError(_ error: SSHObservationClientError) -> String {
        switch error {
        case .invalidConfiguration: observationInvalidConfiguration
        case .incompatibleHost: String(localized: "Incompatible observation helper or Host protocol.", bundle: bundle)
        case .remote(let code): observationDisconnected + " (\(code.rawValue))"
        case .disconnected, .timedOut: observationDisconnected
        }
    }
    static var worktreePreparing: String { String(localized: "Preparing worktree…", bundle: bundle) }
    static var worktreeBare: String { String(localized: "Bare repository", bundle: bundle) }
    static var worktreeLocked: String { String(localized: "Locked worktree", bundle: bundle) }
    static var worktreePrunable: String { String(localized: "Prunable worktree", bundle: bundle) }
    static var worktreeMissing: String { String(localized: "Missing folder", bundle: bundle) }
    static func worktreeSessionCount(_ count: Int) -> String { String(localized: "\(count) running sessions", bundle: bundle) }

    static var newWorktree: String { String(localized: "New worktree", bundle: bundle) }
    static var currentDirectory: String { String(localized: "Current directory", bundle: bundle) }
    static var existingWorktree: String { String(localized: "Existing worktree", bundle: bundle) }
    static var launchLocation: String { String(localized: "Launch location", bundle: bundle) }
    static var worktreeBranch: String { String(localized: "New branch", bundle: bundle) }
    static var worktreeBase: String { String(localized: "Local base commit or ref", bundle: bundle) }
    static var worktreeDestination: String { String(localized: "Destination", bundle: bundle) }
    static var worktreeParent: String { String(localized: "Choose parent folder…", bundle: bundle) }
    static var worktreeRefresh: String { String(localized: "Re-list worktrees", bundle: bundle) }
    static var worktreeReuse: String { String(localized: "Reuse prepared worktree", bundle: bundle) }
    static var worktreePreserved: String { String(localized: "Prepared or partial worktree", bundle: bundle) }
    static var worktreeCheckoutHelp: String { String(localized: "Git checkout can run configured repository hooks and filters. No extra setup is added.", bundle: bundle) }
    static var worktreeIsolationHelp: String { String(localized: "Worktrees separate files and branches. Ports, processes and external services remain shared.", bundle: bundle) }
    static var worktreeUnsupported: String { String(localized: "This Host does not support worktree launch.", bundle: bundle) + " " + outdatedHostActionGuidance }
    static var worktreeInvalidRequest: String { String(localized: "Check the new branch, local base commit and unused destination under an existing writable parent.", bundle: bundle) }
    static var worktreeReconcile: String { String(localized: "Creation has an uncertain or partial result. Re-list before another attempt; existing branches and files are preserved.", bundle: bundle) }
    static var worktreeBusy: String { String(localized: "Repository operations are busy. Re-list and try again.", bundle: bundle) }
    static var worktreeChanged: String { String(localized: "The repository or destination changed. Re-list before continuing.", bundle: bundle) }
    static var worktreeCancelled: String { String(localized: "Worktree preparation was cancelled.", bundle: bundle) }
    static var worktreeTooLarge: String { String(localized: "The worktree list exceeds the supported limit.", bundle: bundle) }
    static var worktreeGitFailed: String { String(localized: "Git could not prepare this worktree. Check system Git and re-list.", bundle: bundle) }
    static var worktreeWorkspaceUnavailable: String { String(localized: "The selected workspace is no longer available. Choose another workspace.", bundle: bundle) }
    static var worktreeUnavailable: String { String(localized: "Bare, locked, prunable or missing worktrees cannot be selected. No repair is performed.", bundle: bundle) }

    static var openSessionFolderInEditor: String { String(localized: "Open session folder in editor", bundle: bundle) }
    static var statusTooLargeHelp: String { String(localized: "The complete change list exceeds the review limit. Open this session folder in an editor to review it.", bundle: bundle) }
    static var openChangedDirectory: String { String(localized: "Open selected folder", bundle: bundle) }
    static var untrackedDirectoryHelp: String { String(localized: "Untracked directory. Open or reveal it to inspect its contents.", bundle: bundle) }

    static var changes: String { String(localized: "Changes", bundle: bundle) }
    static var stagedChanges: String { String(localized: "Staged", bundle: bundle) }
    static var unstagedChanges: String { String(localized: "Unstaged", bundle: bundle) }
    static var untrackedChanges: String { String(localized: "Untracked", bundle: bundle) }
    static var conflictedChanges: String { String(localized: "Conflicted", bundle: bundle) }
    static var refreshChanges: String { String(localized: "Refresh changes", bundle: bundle) }
    static var noLocalChanges: String { String(localized: "No local changes", bundle: bundle) }
    static var selectChangeHelp: String { String(localized: "Select a file to review its changes.", bundle: bundle) }
    static var binaryDiffHelp: String { String(localized: "Binary file. Open it in an editor to inspect it.", bundle: bundle) }
    static var truncatedDiffHelp: String { String(localized: "Preview truncated. Open the file in an editor to see more.", bundle: bundle) }
    static var untrackedDiffHelp: String { String(localized: "Untracked file. Open or reveal it to inspect its contents.", bundle: bundle) }
    static var diffPreview: String { String(localized: "Read-only diff preview", bundle: bundle) }
    static var openInEditor: String { String(localized: "Open in editor", bundle: bundle) }
    static var openChangedFile: String { String(localized: "Open selected file", bundle: bundle) }
    static var externalEditor: String { String(localized: "External editor", bundle: bundle) }
    static var chooseEditor: String { String(localized: "Choose editor…", bundle: bundle) }
    static var chooseEditorHelp: String { String(localized: "Choose an installed editor app in Settings to open this worktree or file.", bundle: bundle) }
    static var editorSaveFailed: String { String(localized: "Could not save the editor choice. Please retry.", bundle: bundle) }
    static var editorNotSelected: String { String(localized: "No editor selected", bundle: bundle) }
    static var repositoryUnsupported: String { String(localized: "This Host does not support Git review.", bundle: bundle) + " " + outdatedHostActionGuidance }
    static var notGitWorktree: String { String(localized: "This folder is not a Git worktree.", bundle: bundle) }
    static var repositoryUnsupportedPath: String { String(localized: "This repository contains a path Git review cannot display.", bundle: bundle) }
    static var repositoryChanged: String { String(localized: "The repository changed. Refresh to review its current state.", bundle: bundle) }
    static var repositoryCancelled: String { String(localized: "Git review was cancelled. Refresh to try again.", bundle: bundle) }
    static var repositoryBusy: String { String(localized: "Git review is busy. Refresh to try again.", bundle: bundle) }
    static var repositoryTimedOut: String { String(localized: "Git took too long. Refresh to try again.", bundle: bundle) }
    static var repositoryTooLarge: String { String(localized: "These changes exceed the review limit. Open the worktree or file in an editor.", bundle: bundle) }
    static var repositoryInvalidRequest: String { String(localized: "This change cannot be reviewed. Refresh the file list.", bundle: bundle) }
    static var repositoryGitFailed: String { String(localized: "Git could not read this worktree. Check that system Git is available, then refresh.", bundle: bundle) }
    static var repositoryPartial: String { String(localized: "The repository operation did not complete.", bundle: bundle) }
    static var editorMissing: String { String(localized: "The selected editor is no longer installed. Choose another app in Settings.", bundle: bundle) }
    static var editorInvalidLocation: String { String(localized: "This location cannot be opened in an editor.", bundle: bundle) }
    static var editorOpenFailed: String { String(localized: "The editor could not open this location. Check the app and try again.", bundle: bundle) }
    static func repositorySummary(_ snapshot: RepositorySnapshot) -> String {
        String(localized: "\(snapshot.changedCount) changed · \(snapshot.stagedCount) staged · \(snapshot.unstagedCount) unstaged · \(snapshot.untrackedCount) untracked · \(snapshot.conflictedCount) conflicted", bundle: bundle)
    }
    static func repositoryProblem(_ problem: RepositoryProblem) -> String {
        switch problem {
        case .unsupported: repositoryUnsupported
        case .notRepository: notGitWorktree
        case .unsupportedPath: repositoryUnsupportedPath
        case .changed: repositoryChanged
        case .cancelled: repositoryCancelled
        case .busy: repositoryBusy
        case .timedOut: repositoryTimedOut
        case .tooLarge: repositoryTooLarge
        case .invalidRequest: repositoryInvalidRequest
        case .gitFailed: repositoryGitFailed
        case .partialCreation: repositoryPartial
        }
    }
    static var openCodeUntitled: String { String(localized: "Untitled conversation", bundle: bundle) }
    static var openCodeNewTab: String { String(localized: "New OpenCode conversation", bundle: bundle) }
    static var openCodeCloseTab: String { String(localized: "Close conversation tab", bundle: bundle) }
    static var openCodeReopenTab: String { String(localized: "Reopen closed conversation tab", bundle: bundle) }
    static var openCodeTabMenu: String { String(localized: "OpenCode conversation tabs", bundle: bundle) }
    static var openCodeTabsUnavailable: String { String(localized: "Conversation tabs are unavailable. OpenCode keeps its native tab bar.", bundle: bundle) }
    static var openCodeWaitingUnconfirmed: String { String(localized: "Waiting · last known", bundle: bundle) }
    static var openCodeRequestsUnconfirmed: String { String(localized: "Pending requests could not be refreshed. Navigation is unavailable until OpenCode reconnects.", bundle: bundle) }
    static var openCodePendingPermission: String { String(localized: "Pending permission", bundle: bundle) }
    static var openCodePendingForm: String { String(localized: "Pending form", bundle: bundle) }
    static var openCodeChildConversation: String { String(localized: "Child conversation", bundle: bundle) }
    static var openCodeSelectedRequests: String { String(localized: "Requests in selected conversation", bundle: bundle) }
    static var openCodeActionFailed: String { String(localized: "Could not change OpenCode tabs", bundle: bundle) }
    static var openCodeTabTargetChanged: String { String(localized: "The OpenCode conversation state changed. Select it again.", bundle: bundle) }
    static var openCodeTabUnconfirmed: String { String(localized: "OpenCode has not confirmed this action. Check its current tabs before trying again.", bundle: bundle) }
    static var openCodeMoveTabLeft: String { String(localized: "Move conversation tab left", bundle: bundle) }
    static var openCodeMoveTabRight: String { String(localized: "Move conversation tab right", bundle: bundle) }
    static var openCodeConversationSurface: String { String(localized: "Native conversation", bundle: bundle) }
    static var openCodeTerminalSurface: String { String(localized: "Terminal TUI", bundle: bundle) }
    static var openCodeSurfaceToggle: String { String(localized: "Switch OpenCode surface", bundle: bundle) }
    static var switchingToTUI: String { String(localized: "Opening the OpenCode TUI. Unsent text in the conversation stays behind.", bundle: bundle) }
    static var switchingToGUI: String { String(localized: "Opening the native conversation. Unsent TUI text stays behind.", bundle: bundle) }
    static var draftAttachmentsStay: String { String(localized: "Text draft only; pasted files and images stay in the conversation.", bundle: bundle) }
    static var openCodeNativeUnavailable: String { String(localized: "This OpenCode version does not support the native conversation; opened the TUI instead.", bundle: bundle) }
    static var openCodeSwitchOutcomeUnconfirmed: String { String(localized: "Switch outcome not confirmed", bundle: bundle) }
    static var openCodeConversationEmpty: String { String(localized: "No conversation entries yet.", bundle: bundle) }
    static var openCodeRefresh: String { String(localized: "Refresh", bundle: bundle) }
    static var openCodeRefreshUnavailable: String { String(localized: "Refresh is available for the selected conversation.", bundle: bundle) }
    static var openCodeConversationBack: String { String(localized: "Back to parent conversation", bundle: bundle) }
    static var openCodeSwitchToTUI: String { String(localized: "Switch to TUI", bundle: bundle) }
    static var openCodeCopyReply: String { String(localized: "Copy reply", bundle: bundle) }
    static var openCodeForkConversation: String { String(localized: "Fork conversation", bundle: bundle) }
    static var openCodeExplored: String { String(localized: "Explored: %@", bundle: bundle) }
    static var openCodeExploring: String { String(localized: "Exploring: %@", bundle: bundle) }
    static var openCodeReadOne: String { String(localized: "1 read", bundle: bundle) }
    static var openCodeReads: String { String(localized: "%lld reads", bundle: bundle) }
    static var openCodeSearchOne: String { String(localized: "1 search", bundle: bundle) }
    static var openCodeSearches: String { String(localized: "%lld searches", bundle: bundle) }
    static var openCodeFetchOne: String { String(localized: "1 fetch", bundle: bundle) }
    static var openCodeFetches: String { String(localized: "%lld fetches", bundle: bundle) }
    static var openCodeThought: String { String(localized: "Thought", bundle: bundle) }
    static var openCodeThinking: String { String(localized: "Thinking", bundle: bundle) }
    static var openCodeSteps: String { String(localized: "%lld steps", bundle: bundle) }
    static var openCodeInstructionsFiles: String { String(localized: "Instructions: %lld files", bundle: bundle) }
    static var openCodeRetryingIn: String { String(localized: "Retrying in %llds", bundle: bundle) }
    static var openCodeRetryDue: String { String(localized: "Retry due", bundle: bundle) }
    static var openCodeRetryAttempt: String { String(localized: "attempt %lld", bundle: bundle) }
    static var openCodeInterrupted: String { String(localized: "interrupted", bundle: bundle) }
    static var openCodeFreeLimit: String { String(localized: "Free limit", bundle: bundle) }
    static var openCodeCompaction: String { String(localized: "Compaction", bundle: bundle) }
    static var openCodeProviderCompaction: String { String(localized: "Provider compaction", bundle: bundle) }
    static var openCodeCompactionQueued: String { String(localized: "Compaction queued", bundle: bundle) }
    static var openCodeCompactionCancelled: String { String(localized: "cancelled", bundle: bundle) }
    static var openCodeCompactionUsage: String { String(localized: "%lld in · %lld out", bundle: bundle) }
    static var openCodeDiffUnavailable: String { String(localized: "Diff unavailable for this tool.", bundle: bundle) }
    static var openCodeLocallyLimited: String { String(localized: "Content was shortened locally; provider completeness is unknown.", bundle: bundle) }
    static var openCodeProviderCompletenessUnknown: String { String(localized: "Provider completeness is unknown.", bundle: bundle) }
    static var openCodeFileReferenceNotRead: String { String(localized: "File reference shown; its URI was not read.", bundle: bundle) }
    static var openCodeLoading: String { String(localized: "Loading…", bundle: bundle) }
    static var openCodeTodos: String { String(localized: "Todos", bundle: bundle) }
    static var openCodeAskedQuestions: String { String(localized: "Asked %lld questions", bundle: bundle) }
    static var openCodeSubagent: String { String(localized: "Subagent", bundle: bundle) }
    static var openCodeFinished: String { String(localized: "finished", bundle: bundle) }
    static var openCodeFailed: String { String(localized: "failed", bundle: bundle) }
    static var openCodeCancelled: String { String(localized: "cancelled", bundle: bundle) }
    static var openCodeContinueSubagent: String { String(localized: "Continue subagent", bundle: bundle) }
    static var openCodeBackground: String { String(localized: "Background", bundle: bundle) }
    static var openCodeSwitchedAgent: String { String(localized: "Switched agent to", bundle: bundle) }
    static var openCodeSwitchedModel: String { String(localized: "Switched model to", bundle: bundle) }
    static var openCodeMovedTo: String { String(localized: "Moved to", bundle: bundle) }
    static var openCodeEarlierLine: String { String(localized: "(%lld earlier line)", bundle: bundle) }
    static var openCodeEarlierLines: String { String(localized: "(%lld earlier lines)", bundle: bundle) }
    static var openCodeRevertToHere: String { String(localized: "Revert to here", bundle: bundle) }
    static var openCodeOpenConversation: String { String(localized: "Open conversation", bundle: bundle) }
    static var openCodeConversationRecovering: String { String(localized: "Reconnecting to OpenCode…", bundle: bundle) }
    static var openCodeConversationReadFailed: String { String(localized: "The conversation read failed. Refresh to try again.", bundle: bundle) }
    static var openCodeConversationOmitted: String { String(localized: "Some local content was omitted. Refresh to try again.", bundle: bundle) }
    static var openCodeConversationEphemeral: String { String(localized: "Ephemeral text is unavailable after reconnecting. Refresh to try again.", bundle: bundle) }
    static var openCodeConversationGap: String { String(localized: "Monitoring gap. Refresh to reread the conversation.", bundle: bundle) }

    // MARK: - Conversation bottom area

    static var openCodeBackgroundHint: String { String(localized: "Press ctrl+b to move running work to the background", bundle: bundle) }
    static var openCodeAgentsHint: String { String(localized: "shift+tab agents", bundle: bundle) }
    static var openCodeCommandsHint: String { String(localized: "ctrl+p commands", bundle: bundle) }
    static var openCodeCommandsHelp: String { String(localized: "Show commands", bundle: bundle) }
    static var openCodeInterruptHint: String { String(localized: "esc interrupt", bundle: bundle) }
    static var openCodeInterruptArmed: String { String(localized: "esc again to interrupt", bundle: bundle) }
    static var openCodeInterruptHelp: String { String(localized: "Interrupt the running turn", bundle: bundle) }
    static var openCodeChooseOption: String { String(localized: "Choose option", bundle: bundle) }
    static var openCodeCopyLastReply: String { String(localized: "Copy the last reply", bundle: bundle) }
    static var openCodeCompactConversation: String { String(localized: "Compact the conversation", bundle: bundle) }
    static var openCodeShowModels: String { String(localized: "Show models", bundle: bundle) }
    static var openCodeShowAgents: String { String(localized: "Show agents", bundle: bundle) }
    static var openCodeShowVariants: String { String(localized: "Show variants", bundle: bundle) }
    static var openCodeShowSubagents: String { String(localized: "Show subagents", bundle: bundle) }
    static var openCodeMoveBackground: String { String(localized: "Move running work to the background", bundle: bundle) }
    static var openCodeRemoveAttachment: String { String(localized: "Remove attachment", bundle: bundle) }
    static var openCodeRejectionReason: String { String(localized: "Optional rejection reason", bundle: bundle) }
    static var openCodeAllowOnce: String { String(localized: "Allow once", bundle: bundle) }
    static var openCodeAllowAlways: String { String(localized: "Allow always", bundle: bundle) }
    static var reject: String { String(localized: "Reject", bundle: bundle) }
    static var openCodeSubmitForm: String { String(localized: "Submit form", bundle: bundle) }
    static var openCodeFormTUIFallback: String { String(localized: "This form can only be answered in the TUI.", bundle: bundle) }
    static var openCodeGlobalFormOwner: String { String(localized: "Global request", bundle: bundle) }
    static var openCodeBackToMainConversation: String { String(localized: "esc back to main conversation", bundle: bundle) }
    static var openCodePaletteSearch: String { String(localized: "Search commands and files", bundle: bundle) }
    static var openCodePaletteEmpty: String { String(localized: "No matches", bundle: bundle) }
    static var openCodeLegacyMentionUnsupported: String { String(localized: "This attachment uses an unsupported legacy mention. Remove it before sending.", bundle: bundle) }
    static func openCodeQueuedCount(_ count: Int) -> String {
        String(localized: "\(count) queued", bundle: bundle)
    }
    static func openCodeShellCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 shell", bundle: bundle)
                   : String(localized: "\(count) shells", bundle: bundle)
    }
    static func openCodeSubagentCount(_ count: Int) -> String {
        count == 1 ? String(localized: "↓ 1 subagent", bundle: bundle)
                   : String(localized: "↓ \(count) subagents", bundle: bundle)
    }
    static func openCodeFormSessionOwner(_ sessionID: String) -> String {
        String(localized: "Session: \(sessionID)", bundle: bundle)
    }
    static func openCodeUnknownFormOwner(_ owner: String) -> String {
        String(localized: "Unknown owner: \(owner)", bundle: bundle)
    }
    // MARK: - Remote device access (presentation slice)

    static var remoteControlLost: String { String(localized: "Control released or lost", bundle: bundle) }
    static var remoteInputRejected: String { String(localized: "Input was not sent. Review control status before trying again.", bundle: bundle) }
    static var staleConsent: String { String(localized: "This request changed or expired. Review the current request.", bundle: bundle) }
    static var deviceOperationFailed: String { String(localized: "Device operation failed. Check the selected interface, port and identity, then retry.", bundle: bundle) }
    static var remoteUnsupported: String { String(localized: "The running Host does not support device access. Use the explicit Background Host update when ready.", bundle: bundle) }
    static var chooseRemoteSession: String { String(localized: "Select a remote session", bundle: bundle) }
    static var remoteWorkspace: String { String(localized: "Remote workspace", bundle: bundle) }
    static var remoteWindowCompositionUnavailable: String { String(localized: "Remote device access is unavailable until the authenticated Host composition and saved-device trust are installed in this build.", bundle: bundle) }
    static var devicesMenu: String { String(localized: "Devices", bundle: bundle) }
    // MARK: - LAN sharing status (passive checkpoint)
    static var lanSharing: String { String(localized: "LAN sharing", bundle: bundle) }
    static var lanSharingStatus: String { String(localized: "Sharing status", bundle: bundle) }
    static var lanSharingInterface: String { String(localized: "Interface", bundle: bundle) }
    static var lanSharingSignedBuildNotice: String { String(localized: "Status only. This build has no verified Developer ID enrollment, starts no LAN listener, leaves sharing controls inactive and keeps remote input disabled.", bundle: bundle) }
    static var lanSharingStatusOff: String { String(localized: "Off", bundle: bundle) }
    static var lanSharingStatusUnavailable: String { String(localized: "Unavailable", bundle: bundle) }
    static var lanSharingUnavailableDetail: String { String(localized: "LAN sharing status is unavailable for the current Host connection. Nothing was started or changed.", bundle: bundle) }
    static var lanSharingStatusHelp: String { String(localized: "Read-only status of the running Host's LAN sharing. Refreshing never starts a Host, opens a listener or changes a setting.", bundle: bundle) }
    static var lanSharingRefresh: String { String(localized: "Refresh LAN sharing status", bundle: bundle) }
    static var reconnectDevice: String { String(localized: "Reconnect", bundle: bundle) }
    static var requestControl: String { String(localized: "Request control", bundle: bundle) }
    static var releaseControl: String { String(localized: "Release control", bundle: bundle) }
    static var waitingApproval: String { String(localized: "Waiting for approval", bundle: bundle) }
    static var remoteControlling: String { String(localized: "Controlling", bundle: bundle) }
    static var remoteReadOnly: String { String(localized: "Read-only", bundle: bundle) }
    static var remoteConnecting: String { String(localized: "Connecting on local network", bundle: bundle) }
    static var remoteConnected: String { String(localized: "Connected on local network", bundle: bundle) }
    static var remoteUnavailable: String { String(localized: "Unavailable", bundle: bundle) }
    static var remoteDisconnected: String { String(localized: "Disconnected", bundle: bundle) }
    static var remoteIdentityChanged: String { String(localized: "Identity changed", bundle: bundle) }
    static var remoteDenied: String { String(localized: "Access denied or approval expired", bundle: bundle) }
    static var remoteIncompatible: String { String(localized: "Incompatible Host", bundle: bundle) }
    static var remoteSynchronizing: String { String(localized: "Synchronizing terminal", bundle: bundle) }
    static var remoteGridControlsPending: String { String(localized: "Remote mouse and terminal resize are unavailable until exact Host grid sync is supported.", bundle: bundle) }
    static func remoteFailure(_ failure: RemoteConnectionFailure) -> String {
        switch failure {
        case .identityChanged: remoteIdentityChanged
        case .accessDenied: remoteDenied
        case .incompatible: remoteIncompatible
        case .cancelled: remoteDisconnected
        case .unreachable: String(localized: "Remote device is unreachable. Check its address and network connection.", bundle: bundle)
        case .timeout: String(localized: "Remote connection timed out. Try again.", bundle: bundle)
        case .localUnavailable: remoteUnavailable
        }
    }

    static var applicationBuild: String { String(localized: "Application build", bundle: bundle) }
    static var runningHostBuild: String { String(localized: "Running Host build", bundle: bundle) }
    static var unknownBuild: String { String(localized: "Unknown build", bundle: bundle) }
    static var unknownHostStatusSupport: String { String(localized: "This Host does not report its status implementation. Finish current work before updating it.", bundle: bundle) }
    static var olderHostStatusSupport: String { String(localized: "The running Host uses an older status implementation. New status features require a Host update.", bundle: bundle) }
    static var hostBuildMismatch: String { String(localized: "The application and running Host come from different builds. Existing terminals continue running.", bundle: bundle) }
    static var previousTurnResult: String { String(localized: "Previous turn result", bundle: bundle) }
    static var finishedAt: String { String(localized: "Finished at", bundle: bundle) }
    static var statusSource: String { String(localized: "Status source", bundle: bundle) }
    static var statusCorrelation: String { String(localized: "Turn matching", bundle: bundle) }
    static var lastObservation: String { String(localized: "Last observation", bundle: bundle) }
    static var selectedConversation: String { String(localized: "Selected conversation", bundle: bundle) }
    static var rootConversation: String { String(localized: "Root conversation", bundle: bundle) }
    static var pendingRequests: String { String(localized: "Pending requests", bundle: bundle) }
    static var activeChildSessions: String { String(localized: "Active child sessions", bundle: bundle) }
    static var observedCapabilities: String { String(localized: "Observed capabilities", bundle: bundle) }
    static var permissionRequest: String { String(localized: "Permission request", bundle: bundle) }
    static var claudePermissionTool: String { String(localized: "Tool", bundle: bundle) }
    static var claudePermissionAllow: String { String(localized: "Allow", bundle: bundle) }
    static var claudePermissionDeny: String { String(localized: "Deny", bundle: bundle) }
    static var statusTransport: String { String(localized: "Transport", bundle: bundle) }
    static func runtimeBuild(_ identity: RuntimeBuildIdentity) -> String {
        let source = identity.sourceRevision.map { String($0.prefix(8)) } ?? unknownBuild
        return "\(identity.version) (\(identity.build)) · \(source)" + (identity.sourceDirty == true ? " *" : "")
    }
    static func turnResult(_ status: AgentStatus) -> String {
        switch status {
        case .completed: completed
        case .failed: failed
        case .cancelled: cancelled
        default: unknownBuild
        }
    }
    static func evidenceSource(_ source: StatusEvidence.Source) -> String {
        switch source {
        case .openCodeTUI: String(localized: "OpenCode TUI integration", bundle: bundle)
        case .openCodeSSE: String(localized: "OpenCode event stream", bundle: bundle)
        case .claudeHook: "Claude Code"
        case .codexNotify: String(localized: "Codex integration", bundle: bundle)
        case .shell: String(localized: "Shell integration", bundle: bundle)
        }
    }
    static func evidenceReason(_ reason: StatusEvidence.Reason) -> String {
        switch reason {
        case .wrongLaunch: String(localized: "Ignored an observation from another launch.", bundle: bundle)
        case .staleSequence, .staleSelection: String(localized: "Ignored a late observation from an earlier state or selection.", bundle: bundle)
        case .invalidSnapshot, .snapshotIncomplete: String(localized: "The current session snapshot is incomplete or could not be verified.", bundle: bundle)
        case .unsupportedSchema: String(localized: "The agent event format is not supported by this status adapter.", bundle: bundle)
        case .monitoringGap: String(localized: "Monitoring has a gap. A fresh verified snapshot is required.", bundle: bundle)
        case .awaitingPrompt: String(localized: "Waiting for a verified prompt to identify the current conversation.", bundle: bundle)
        case .bridgeUnavailable: String(localized: "TUI integration is unavailable; status follows verified prompt events.", bundle: bundle)
        }
    }
    /// A structural permission category only; tool arguments and event text never reach the UI.
    static func attentionSummary(_ evidence: StatusEvidence?) -> String? {
        guard let tool = evidence?.permissionTool else { return nil }
        switch tool {
        case "Bash": return String(localized: "Permission requested to run a shell command.", bundle: bundle)
        case "Write": return String(localized: "Permission requested to write a file.", bundle: bundle)
        case "Edit": return String(localized: "Permission requested to edit a file.", bundle: bundle)
        default: return String(localized: "Permission requested by an agent tool.", bundle: bundle)
        }
    }

    /// The scenarios this adapter actually reports; absent and unknown capabilities stay visibly limited.
    static func capabilitySummary(_ capabilities: AdapterCapabilities) -> String {
        if capabilities.isEmpty { return notMonitored }
        let limited: AdapterCapabilities = [.succeeded, .sessionBinding]
        if capabilities == limited || capabilities == [.succeeded] { return completionOnly }
        let known: [(AdapterCapabilities, String)] = [
            (.started, String(localized: "Turn start", bundle: bundle)),
            (.inputRequested, String(localized: "Permission requests", bundle: bundle)),
            (.inputProvided, String(localized: "Approval results", bundle: bundle)),
            (.succeeded, String(localized: "Completed turns", bundle: bundle)),
            (.failed, String(localized: "Failed turns", bundle: bundle)),
            (.cancelled, String(localized: "Cancelled turns", bundle: bundle)),
            (.retry, String(localized: "Retry status", bundle: bundle)),
            (.sessionBinding, String(localized: "Conversation binding", bundle: bundle)),
            (.liveMonitoring, String(localized: "Live monitoring", bundle: bundle))
        ]
        var parts = known.compactMap { capabilities.contains($0.0) ? $0.1 : nil }
        let knownMask = known.reduce(AdapterCapabilities()) { $0.union($1.0) }
        if capabilities.rawValue & ~knownMask.rawValue != 0 {
            parts.append(String(localized: "Unsupported capability reported by the Host", bundle: bundle))
        }
        return parts.isEmpty ? notMonitored : parts.joined(separator: listSeparator)
    }

    static func evidenceTransport(_ transport: String) -> String {
        switch transport {
        case "notify": String(localized: "Notify", bundle: bundle)
        case "hook": String(localized: "Verified hook", bundle: bundle)
        default: String(localized: "Unknown transport", bundle: bundle)
        }
    }

    /// Late provider completions cannot be tied to the current turn yet; the affected adapters say
    /// so instead of implying that an older request's result belongs to the current one.
    static var lateCompletionUnsupported: String {
        String(localized: "A late completion from an earlier request cannot be matched to the current turn.",
               bundle: bundle)
    }

    /// Only Claude (request plus outcome) and Codex (completion only) currently expose this gap.
    /// OpenCode is not claimed solved here, and an unobserved capability makes no claim at all.
    static func correlationLimitation(harness: HarnessKind?, capabilities: AdapterCapabilities) -> String? {
        switch harness {
        case .claudeCode:
            guard capabilities.contains(.inputRequested), capabilities.contains(.succeeded) else { return nil }
        case .codexCLI:
            guard capabilities.contains(.succeeded) else { return nil }
        default:
            return nil
        }
        return lateCompletionUnsupported
    }

    /// A newer GUI using an older Host cannot explain permission or capability detail it never
    /// receives. The reachable remedies are the per-terminal upgrade and the reviewed
    /// destructive all-terminal update; nothing restarts automatically.
    static func hostStatusDetailLimitation(statusRevision: Int?) -> String? {
        guard (statusRevision ?? 0) < RuntimeBuildIdentity.currentStatusRevision else { return nil }
        return String(localized: "The running Host does not support the latest monitoring details.",
                      bundle: bundle) + " " + outdatedHostActionGuidance
    }

    static var sessionOrderSaveTitle: String { String(localized: "Could not save session order", bundle: bundle) }
    static var sessionOrderSaveFailed: String { String(localized: "Could not save the session position. Please retry.", bundle: bundle) }
    static var metadataSaveFailed: String { String(localized: "Could not save session details. Please retry.", bundle: bundle) }
    static var operationFailed: String { String(localized: "The operation could not be completed. Please retry.", bundle: bundle) }
    static var projectOrderSaveTitle: String { String(localized: "Could not save project order", bundle: bundle) }
    static var reorderProjectsHelp: String { String(localized: "Drag project titles above or below another project to reorder them.", bundle: bundle) }
    static var projectOrderSaveFailed: String { String(localized: "The previous project order was kept. Check that preferences can be saved and retry.", bundle: bundle) }
    static var retainedQuitMessage: String { String(localized: "Keep tasks running in the background, or end them now. All session records will be retained.", bundle: bundle) }
    static var keepRunningQuit: String { String(localized: "Keep tasks running and quit", bundle: bundle) }
    static var endTasksQuit: String { String(localized: "End tasks and quit", bundle: bundle) }
    static var quitFailed: String { String(localized: "Some tasks could not be ended. MuxHaven remains open; session records are retained.", bundle: bundle) }
    static var resumeEarlierOpenCode: String { String(localized: "Restore the last confirmed OpenCode conversation", bundle: bundle) }
    static var openNewOpenCode: String { String(localized: "Open a new OpenCode TUI (no conversation history)", bundle: bundle) }
    static var reconnect: String { String(localized: "Reconnect", bundle: bundle) }
    static var restoreSession: String { String(localized: "Restore session…", bundle: bundle) }
    static var restoreNow: String { String(localized: "Restore now", bundle: bundle) }
    static var restoreFound: String { String(localized: "Restore interrupted sessions?", bundle: bundle) }
    static var restoreFoundHelp: String { String(localized: "Saved sessions are ready to review. Confirm each conversation and its configuration before restoring. You can also restore later from its session page.", bundle: bundle) }
    static var reviewSessions: String { String(localized: "Review sessions", bundle: bundle) }
    static func recoveryNotice(_ count: Int) -> String { String(localized: "\(count) interrupted sessions can be restored", bundle: bundle) }
    static var review: String { String(localized: "Review", bundle: bundle) }
    static var later: String { String(localized: "Later", bundle: bundle) }
    static var lastConfirmedConversation: String { String(localized: "Last confirmed conversation", bundle: bundle) }
    static var resumeConfirmationHelp: String { String(localized: "Confirm the Session ID. Switching history without sending a prompt may not update this record. Restore uses opencode -s with the configuration below.", bundle: bundle) }
    static var configurationPath: String { String(localized: "Configuration path (empty uses OpenCode default)", bundle: bundle) }
    static var storageContext: String { String(localized: "OpenCode storage paths", bundle: bundle) }
    static var conversationID: String { String(localized: "Conversation ID", bundle: bundle) }
    static var conversationIDHelp: String { String(localized: "The OpenCode session ID used with opencode -s", bundle: bundle) }
    static var otherFile: String { String(localized: "Other file…", bundle: bundle) }
    static var configurationFile: String { String(localized: "File", bundle: bundle) }
    static var shellReopenHelp: String { String(localized: "A new shell opens in the saved directory. Previous commands are not replayed. Conversation recovery is supported for OpenCode.", bundle: bundle) }
    static var invalidRecoveryTarget: String { String(localized: "Enter a valid OpenCode Session ID and absolute directory and storage paths.", bundle: bundle) }
    static var recoveryFailed: String { String(localized: "Recovery failed. Check the saved conversation, directory and configuration, then retry.", bundle: bundle) }
    static var conversationRecoveryUnsupported: String {
        String(localized: "This agent does not support verified conversation restoration. Start a fresh supported session or use the login shell shown above; no resume command is invented.", bundle: bundle)
    }
    static var claudeCodeRestoreHelp: String {
        String(localized: "Claude Code resumes its last confirmed conversation with --resume in a new terminal. Terminal output is not replayed.", bundle: bundle)
    }
    static var claudeCodeRestoreUnavailable: String {
        String(localized: "No verified Claude Code conversation is available to restore. Start a fresh Claude Code session instead.", bundle: bundle)
    }
    static var claudeCodeStartFreshHelp: String {
        String(localized: "Start a new Claude Code conversation; the confirmed conversation stays available to restore until you end this session.", bundle: bundle)
    }
    static var startFreshSession: String { String(localized: "Start a fresh session", bundle: bundle) }
    /// The one operations sentence for an outdated Host. Its key is the actual
    /// English guidance, so every outdated-Host message names the same reachable
    /// per-terminal and reviewed all-terminal actions without inventing a button.
    static var outdatedHostActionGuidance: String {
        String(localized: "Existing terminals keep running; new terminals use the updated Host. Per terminal, choose Upgrade terminal…; after finishing all work, use Review End All Terminals and Update… in Settings.", bundle: bundle)
    }
    static var recoveryRequiresHostUpdate: String { String(localized: "An older background Host is still running. Existing terminals are preserved. After finishing your tasks, choose Update Background Host in Settings before starting or restoring a harness.", bundle: bundle) + " " + outdatedHostActionGuidance }
    static var recoveryStillRunning: String { String(localized: "This session is running or already being restored. Review its current state before retrying.", bundle: bundle) }
    static var restoreMainConversation: String { String(localized: "Restore the main conversation?", bundle: bundle) }
    static var mainConversationRecoveryHelp: String { String(localized: "The saved ID belongs to a child conversation. Its main conversation was verified in the same project and directory. Restore the main conversation with the selected configuration?", bundle: bundle) }
    static var restoreOriginalDirectory: String { String(localized: "Restore in the conversation's original directory?", bundle: bundle) }
    static var originalDirectoryRecoveryHelp: String { String(localized: "This conversation belongs to a different directory, such as a Git worktree. It will be restored in its original directory with the selected configuration.", bundle: bundle) }
    static var enteredDirectory: String { String(localized: "Entered directory", bundle: bundle) }
    static var conversationDirectory: String { String(localized: "Conversation directory", bundle: bundle) }
    static var savedConversationID: String { String(localized: "Saved conversation ID", bundle: bundle) }
    static var mainConversationID: String { String(localized: "Main conversation ID", bundle: bundle) }
    static var restoreV2Conversation: String { String(localized: "Restore with OpenCode v2?", bundle: bundle) }
    static var v2RecoveryConfirmationHelp: String { String(localized: "The installed runtime uses OpenCode v2. This conversation was verified in its v2 history. Restore the verified main conversation with the selected configuration?", bundle: bundle) }
    static func openCodeLaunchIssue(_ issue: OpenCodeLaunchIssue) -> String {
        switch issue {
        case .unsupportedRuntime: String(localized: "This OpenCode runtime is not verified; use a normal shell or install a supported version", bundle: bundle)
        case .cliInitializationRequired: String(localized: "OpenCode v2 must initialize its CLI configuration in a normal shell before integration can preserve existing TUI plugins", bundle: bundle)
        case .preparationFailed: String(localized: "OpenCode integration preparation failed; check its CLI configuration and private runtime access", bundle: bundle)
        case .sharedServiceUnavailable: String(localized: "OpenCode shared service is unavailable; retry or update the background Host", bundle: bundle)
        case .serviceStartupTimedOut: String(localized: "Starting the shared OpenCode service timed out; retry without ending other sessions", bundle: bundle)
        case .sharedCleanupUnconfirmed: String(localized: "Some OpenCode work could not be safely ended; other sessions were preserved", bundle: bundle)
        case .olderHost: String(localized: "The running Host cannot launch version-aware OpenCode; finish your tasks and choose Update Background Host in Settings", bundle: bundle) + " " + outdatedHostActionGuidance
        }
    }
    static func openCodeRecoveryIssue(_ issue: OpenCodeRecoveryIssue) -> String {
        switch issue {
        case .invalidTarget: String(localized: "The saved OpenCode project directory is unavailable, or the conversation ID or storage paths are invalid.", bundle: bundle)
        case .conversationMissing: String(localized: "The saved OpenCode conversation does not exist in this storage location. Check its ID and storage paths.", bundle: bundle)
        case .directoryMismatch: String(localized: "This OpenCode conversation belongs to a different directory. Select its original project directory before restoring.", bundle: bundle)
        case .originalDirectoryUnavailable: String(localized: "This OpenCode conversation's original directory no longer exists or cannot be read, for example a removed worktree. Recreate it or start a new conversation.", bundle: bundle)
        case .childConversation: String(localized: "The saved ID belongs to an OpenCode child conversation. Review and confirm its main conversation before restoring.", bundle: bundle)
        case .parentMissing: String(localized: "The saved child conversation exists, but its main conversation is missing. It cannot be restored as a main conversation.", bundle: bundle)
        case .invalidAncestry: String(localized: "The main conversation could not be verified because its ancestry is cyclic, too deep or crosses projects. Recovery was stopped.", bundle: bundle)
        case .invalidMetadata: String(localized: "OpenCode history metadata is invalid or unsupported. The recovery target could not be verified.", bundle: bundle)
        case .historyUnavailable: String(localized: "OpenCode history could not be read. Check OpenCode, the storage paths and file access permissions.", bundle: bundle)
        case .historyTimedOut: String(localized: "Checking OpenCode history timed out. No conversation was restored. Please retry.", bundle: bundle)
        case .historyTooLarge: String(localized: "OpenCode history metadata exceeds the check limit. The recovery target could not be verified.", bundle: bundle)
        case .openCodeUnavailable: String(localized: "OpenCode is unavailable. Check that it is installed and accessible before restoring.", bundle: bundle)
        case .runtimeTransition: String(localized: "Confirm the verified conversation before restoring with the installed OpenCode v2 runtime", bundle: bundle)
        case .runtimeDowngrade: String(localized: "A saved OpenCode v2 conversation cannot be restored through a v1 runtime", bundle: bundle)
        case .discoveryUnavailable: String(localized: "The login shell could not locate OpenCode. Check your shell startup configuration and retry.", bundle: bundle)
        case .legacyTargetUnavailable: String(localized: "The running Host could not verify this conversation in the selected project and storage location. Check the ID and paths; an older saved ID may belong to a child conversation.", bundle: bundle)
        }
    }
    static var retainedScreenHelp: String { String(localized: "This terminal has ended. Its record is retained; its old screen may no longer be available.", bundle: bundle) }
    static var readOnlyTerminal: String { String(localized: "Connecting or read-only", bundle: bundle) }
    static var openingTerminal: String { String(localized: "Opening terminal…", bundle: bundle) }
    static var connectingToHost: String { String(localized: "Connecting to the Host…", bundle: bundle) }
    static var awaitingTerminalScreen: String { String(localized: "Waiting for the terminal screen…", bundle: bundle) }
    static var terminalConnectionFailed: String { String(localized: "The terminal screen could not be connected.", bundle: bundle) }
    static var terminalScreenDisconnected: String { String(localized: "Terminal screen disconnected.", bundle: bundle) }
    static var takeControl: String { String(localized: "Take control", bundle: bundle) }
    static var takeControlHelp: String { String(localized: "The other window will become read-only. Continue?", bundle: bundle) }
    static var loadMoreHistory: String { String(localized: "Load earlier sessions", bundle: bundle) }
    static var backgroundSettings: String { String(localized: "Background service settings", bundle: bundle) }
    static var hostUpgradeTerminal: String { String(localized: "Upgrade terminal…", bundle: bundle) }
    static var hostUpgradeTerminalHelp: String {
        String(localized: "Review the exact source, target and restoration before ending this terminal. Its record and sidebar position are kept.", bundle: bundle)
    }
    static var hostRuntimes: String { String(localized: "Host runtimes", bundle: bundle) }
    static var hostClearRetiredSessions: String { String(localized: "Clear Old Host Sessions", bundle: bundle) }
    static var hostRestoreRetiredSessions: String { String(localized: "Restore Hidden Host Sessions", bundle: bundle) }
    static var hostClearRetiredSessionsHelp: String { String(localized: "Hides ended sessions from retired Hosts. No session data is deleted.", bundle: bundle) }
    static var hostHiddenSessionsSaveFailed: String { String(localized: "Could not save hidden Host sessions. Nothing was changed.", bundle: bundle) }
    static var selectedHostForNewTerminals: String { String(localized: "New terminals use", bundle: bundle) }
    static var hostRunningIdentity: String { String(localized: "Executing Host", bundle: bundle) }
    static var hostBuildKey: String { String(localized: "Host build key", bundle: bundle) }
    static var hostCapabilities: String { String(localized: "Host capabilities", bundle: bundle) }
    static var olderHosts: String { String(localized: "Older Hosts", bundle: bundle) }
    static var hostRuntimeHealthy: String { String(localized: "Reachable", bundle: bundle) }
    static var hostRuntimeUnavailable: String { String(localized: "Unavailable", bundle: bundle) }
    static func hostRuntimePhase(_ phase: HostRuntimePhase) -> String {
        switch phase {
        case .ready: String(localized: "Ready", bundle: bundle)
        case .active: String(localized: "Active", bundle: bundle)
        case .draining: String(localized: "Draining", bundle: bundle)
        case .retiring: String(localized: "Retiring", bundle: bundle)
        case .retired: String(localized: "Retired", bundle: bundle)
        }
    }
    static var hostAdoptionWaiting: String { String(localized: "Legacy Host waiting for a safe stop", bundle: bundle) }
    static var hostAdoptionPending: String { String(localized: "Legacy adoption is in progress", bundle: bundle) }
    static var hostAdoptionAdopted: String { String(localized: "Legacy Host adopted", bundle: bundle) }
    static var hostAdoptionBlocked: String { String(localized: "Legacy Host adoption is blocked", bundle: bundle) }
    static var hostCandidateApproval: String { String(localized: "A Host needs attention before new work can use it.", bundle: bundle) }
    static var hostUseSelectedForNewWork: String { String(localized: "Use the selected Host for new terminals", bundle: bundle) }
    static var hostUseCandidateForNewWork: String { String(localized: "Use this Host for new terminals", bundle: bundle) }
    static var hostAdoptLegacyHost: String { String(localized: "Adopt Legacy Host…", bundle: bundle) }
    static var hostAdoptLegacyHostHelp: String {
        String(localized: "Only available when no terminals are running.", bundle: bundle)
    }
    static var hostContinueLegacyAdoption: String {
        String(localized: "Continue Legacy Host Adoption…", bundle: bundle)
    }
    static var hostContinueLegacyAdoptionHelp: String {
        String(localized: "Continues importing the saved sessions once the target Host can stop safely.", bundle: bundle)
    }
    static var hostAdoptionTargetBusy: String {
        String(localized: "The target Host still has work or open terminal attachments. Finish the work or close the attachments, then try again.", bundle: bundle)
    }
    /// The actual busy-adoption prerequisite: the legacy Host still owns live
    /// terminals, so the user must end them and retry rather than treat this as
    /// a generic failed upgrade.
    static var hostLegacyHostStillRunning: String {
        String(localized: "The legacy Host still has running terminals. End them, then try again.", bundle: bundle)
    }
    static var lastHostCheck: String { String(localized: "Last Host check", bundle: bundle) }
    static var hostMaintenanceEnded: String { String(localized: "Confirmed ended terminals", bundle: bundle) }
    static var hostMaintenanceRetired: String { String(localized: "Retired Hosts", bundle: bundle) }
    static var hostMaintenanceTargetActivated: String { String(localized: "Update target activated", bundle: bundle) }
    static var hostMaintenanceUnresolved: String { String(localized: "Unresolved owners or terminals", bundle: bundle) }
    static var hostMaintenanceReviewedRecords: String { String(localized: "Reviewed records", bundle: bundle) }
    static var hostMaintenanceDeferred: String { String(localized: "Deferred cleanup", bundle: bundle) }
    static var reviewEndAllAndUpdate: String { String(localized: "Review End All Terminals and Update…", bundle: bundle) }
    static var reviewEndAllAndUpdateHelp: String {
        String(localized: "Review every known Host, detached terminal and window before ending anything. Records are kept; this does not restore them automatically.", bundle: bundle)
    }
    static var confirmHostUpdate: String { String(localized: "End reviewed terminals and update", bundle: bundle) }
    static var dismiss: String { String(localized: "Dismiss", bundle: bundle) }
    static var upgradeTerminalTitle: String { String(localized: "Upgrade terminal", bundle: bundle) }
    static var upgradeSource: String { String(localized: "Source", bundle: bundle) }
    static var upgradeTarget: String { String(localized: "Target", bundle: bundle) }
    static var upgradeRestoration: String { String(localized: "Restoration", bundle: bundle) }
    static var upgradeEndsProcesses: String {
        String(localized: "Programs, in-memory terminal state, jobs and scrollback end. They are not restored by this upgrade.", bundle: bundle)
    }
    static func upgradeEndWarning(surface: OpenCodeSurface?) -> String {
        surface == .conversation
            ? String(localized: "The native conversation client will stop. Its saved tabs and selection are reviewed for restoration; in-flight work and unsent text are not transferred.", bundle: bundle)
            : upgradeEndsProcesses
    }
    static var nativeConversationEndMessage: String {
        String(localized: "End stops the native conversation client and its owned work; it does not delete provider history.", bundle: bundle)
    }
    static var openNewNativeConversation: String {
        String(localized: "Open a new native conversation (no conversation history)", bundle: bundle)
    }
    static var nativeConversationRecoveryHelp: String {
        String(localized: "Leave the conversation ID empty to restore compatible saved tabs and selection. Enter an ID to choose an explicit conversation instead.", bundle: bundle)
    }
    static var nativeConversationRestorationHelp: String {
        String(localized: "The saved native conversation is restored by its Host; no TUI resume command is used.", bundle: bundle)
    }
    static var savedConversationTabs: String { String(localized: "Saved conversation tabs", bundle: bundle) }
    static var upgradeNoRestorePromise: String {
        String(localized: "The sidebar record, name, group, pin and ordering are kept. A new terminal and control grant are created.", bundle: bundle)
    }
    static var upgradeConfirm: String { String(localized: "End source and upgrade", bundle: bundle) }
    static var upgradeCancelBeforeEnd: String { String(localized: "Cancel", bundle: bundle) }
    static var upgradeRetry: String { String(localized: "Retry replacement", bundle: bundle) }
    static var upgradeContinue: String { String(localized: "Continue", bundle: bundle) }
    static var upgradeCheck: String { String(localized: "Check status", bundle: bundle) }
    static var upgradeUnavailableTitle: String { String(localized: "This terminal cannot be upgraded as selected", bundle: bundle) }
    static var upgradeChooseAlternative: String { String(localized: "Choose a supported replacement", bundle: bundle) }
    static var restorationShell: String { String(localized: "Login shell in the saved directory", bundle: bundle) }
    static var restorationOpenCode: String { String(localized: "Verified OpenCode conversation", bundle: bundle) }
    static var restorationNativeOpenCode: String { String(localized: "Native OpenCode conversation tabs", bundle: bundle) }
    static var restorationFresh: String { String(localized: "New supported session", bundle: bundle) }
    static var restorationClaude: String { String(localized: "Verified Claude Code conversation", bundle: bundle) }
    static var capabilityReliableStatus: String { String(localized: "Reliable status", bundle: bundle) }
    static var capabilityHostLifecycle: String { String(localized: "Host lifecycle", bundle: bundle) }
    static var capabilityRecordTransfer: String { String(localized: "Record transfer", bundle: bundle) }
    static var capabilityMaintenance: String { String(localized: "Reviewed maintenance", bundle: bundle) }
    static var capabilitySurfaceLifecycle: String { String(localized: "Surface lifecycle", bundle: bundle) }
    static var capabilityRepository: String { String(localized: "Git review", bundle: bundle) }
    static var capabilityWorktree: String { String(localized: "Worktrees", bundle: bundle) }
    static func capabilitySummary(_ info: HostRuntimeInfo?) -> String {
        guard let info else { return notMonitored }
        let values = [
            info.supportsReliableStatus ? capabilityReliableStatus : nil,
            info.supportsHostLifecycle ? capabilityHostLifecycle : nil,
            info.supportsRecordTransfer ? capabilityRecordTransfer : nil,
            info.supportsMaintenance ? capabilityMaintenance : nil,
            info.supportsSurfaceLifecycle ? capabilitySurfaceLifecycle : nil,
            info.supportsRepositoryReview ? capabilityRepository : nil,
            info.supportsWorktreeLaunch ? capabilityWorktree : nil
        ].compactMap { $0 }
        return values.isEmpty ? notMonitored : values.joined(separator: listSeparator)
    }
    static func hostRestorationKind(_ restoration: HostRestoration) -> String {
        switch restoration {
        case .shell: restorationShell
        case .openCode: restorationOpenCode
        case .openCodeConversation: restorationNativeOpenCode
        case .freshHarness: restorationFresh
        case .claudeCode: restorationClaude
        }
    }
    static func hostRestorationDirectory(_ restoration: HostRestoration) -> String {
        switch restoration {
        case .shell(let directory): directory
        case .openCode(let resume): resume.launch.workingDirectory
        case .openCodeConversation(let conversation): conversation.launch.workingDirectory
        case .freshHarness(_, let directory, _): directory
        case .claudeCode(_, let directory): directory
        }
    }

    static func hostRestorationSelected(_ conversation: HostConversationRestoration) -> String {
        conversation.selected?.rawValue ?? home
    }

    static var hostAuthenticating: String { String(localized: "Authenticating the bundled background Host before opening saved Host state.", bundle: bundle) }
    static var hostNamespaceUnavailable: String {
        String(localized: "The bundled background Host does not have the same deployment identity as this app. No Host files, services or saved preferences were changed.", bundle: bundle)
    }
    static var hostUpgradeCapabilityMissing: String {
        String(localized: "The Host that owns this session does not support verified record transfer. Existing terminals are unchanged.", bundle: bundle)
    }
    static var hostUpgradeClaudeTargetUnavailable: String {
        String(localized: "The target Host cannot restore this verified Claude Code conversation. The source is unchanged; choose a fresh Claude Code session or a login shell.", bundle: bundle)
    }
    static var hostUpgradeSurfaceCapabilityMissing: String {
        String(localized: "This Host does not support verified native conversation lifecycle. Existing sessions are unchanged.", bundle: bundle)
    }
    static var hostUpgradeSurfaceTargetUnavailable: String {
        String(localized: "The target Host does not support verified native conversation restoration. The source is unchanged.", bundle: bundle)
    }
    static var hostUpgradeHostNotDraining: String {
        String(localized: "This session is still on the active Host. Upgrade becomes available after that Host is draining.", bundle: bundle)
    }
    static var hostUpgradeRetainedHistory: String {
        String(localized: "This record's Host is retired. Use Restore on the session page to reopen the record on the selected Host.", bundle: bundle)
    }
    static var hostUpgradeConversationUnavailable: String {
        String(localized: "This agent has no verified conversation restoration. Choose a fresh supported session or a login shell; no resume command is invented.", bundle: bundle)
    }
    static var hostUpgradeOpenCodeTargetUnavailable: String {
        String(localized: "The saved OpenCode conversation cannot be verified for this upgrade. Choose a fresh OpenCode TUI or a login shell, or correct the recovery details first.", bundle: bundle)
    }
    static var hostUpgradeDemoUnavailable: String {
        String(localized: "Host upgrades are unavailable in the simulated demo.", bundle: bundle)
    }
    static var hostUpgradeUnavailable: String {
        String(localized: "The managed Host upgrade coordinator is unavailable. Existing terminals are unchanged.", bundle: bundle)
    }
    static var hostUpgradeSourceChanged: String {
        String(localized: "The current terminal attempt changed. Review the new attempt before upgrading it.", bundle: bundle)
    }
    static var hostUpgradeReviewChanged: String {
        String(localized: "This upgrade review is no longer current. Review the terminal again.", bundle: bundle)
    }
    static var hostUpgradeAlreadyEnded: String {
        String(localized: "The source terminal was already ended. The old process cannot be restored; review the replacement attempt.", bundle: bundle)
    }
    static var hostUpgradePendingReconciliation: String {
        String(localized: "The replacement outcome is not confirmed yet. Check the existing operation before retrying; do not start another replacement.", bundle: bundle)
    }
    static var hostUpgradeRetryUnavailable: String {
        String(localized: "There is no retryable failed replacement for this review.", bundle: bundle)
    }
    static var hostUpgradeFailed: String {
        String(localized: "The terminal upgrade did not complete. Existing evidence is retained; review the current state before retrying.", bundle: bundle)
    }
    static var hostUpdatePartial: String {
        String(localized: "Some Hosts or terminals could not be resolved. Their files and records are retained; this was not a full update.", bundle: bundle)
    }
    static func hostUpgradePhase(_ phase: HostUpgradePhase) -> String {
        switch phase {
        case .prepared: String(localized: "Ready for upgrade confirmation", bundle: bundle)
        case .endingSource: String(localized: "Waiting for confirmed source stop", bundle: bundle)
        case .sourceEnded: String(localized: "Source stop confirmed", bundle: bundle)
        case .authorizedRecovery: String(localized: "Reviewed recovery authorized", bundle: bundle)
        case .importingTarget: String(localized: "Importing the reviewed replacement", bundle: bundle)
        case .startingTarget: String(localized: "Checking replacement startup", bundle: bundle)
        case .committed: String(localized: "Replacement committed", bundle: bundle)
        case .failed: String(localized: "Upgrade needs attention", bundle: bundle)
        case .cancelled: String(localized: "Upgrade cancelled before source stop", bundle: bundle)
        }
    }
    static func hostLifecycleIssue(_ issue: HostLifecycleIssue) -> String {
        switch issue {
        case .unsupported:
            String(localized: "This Host does not support the requested lifecycle operation.", bundle: bundle)
        case .unavailable:
            String(localized: "A Host, owner or replacement is unavailable. Existing terminals and records are retained.", bundle: bundle)
        case .approvalRequired:
            String(localized: "macOS approval is required in Login Items & Extensions before this Host can continue.", bundle: bundle)
        case .staleReview:
            String(localized: "The reviewed Host or terminal set changed. Review it again before continuing.", bundle: bundle)
        case .wrongOwner:
            String(localized: "A terminal or replacement is owned by a different Host generation. Nothing was reassigned.", bundle: bundle)
        case .incompatibleSchema:
            String(localized: "The saved Host storage uses an unsupported version. It was left unchanged.", bundle: bundle)
        case .capacityExceeded:
            String(localized: "The live terminal limit would be exceeded. Existing terminals are unchanged.", bundle: bundle)
        case .sourceEndUnconfirmed:
            String(localized: "The source terminal end is not confirmed. No replacement was started.", bundle: bundle)
        case .targetOutcomeUnknown:
            String(localized: "The replacement terminal's outcome is unknown. Check the existing operation before retrying; do not start another replacement.", bundle: bundle)
        case .recoveryUnavailable:
            String(localized: "A verified recovery target or cleanup record is unavailable. The source is retained.", bundle: bundle)
        case .invalidRuntime:
            String(localized: "A Host runtime failed identity or publication verification. Nothing was selected or replaced.", bundle: bundle)
        case .storageUnavailable:
            String(localized: "The private Host directory or storage is unavailable. Existing records are unchanged.", bundle: bundle)
        case .cleanupIncomplete:
            String(localized: "Some Host cleanup is still incomplete. The affected files and records are retained.", bundle: bundle)
        }
    }

    static var configurationUnavailableShort: String { String(localized: "Unavailable", bundle: bundle) }
    static var saveConfiguration: String { String(localized: "Save configuration", bundle: bundle) }
    static var openCodeConfigurations: String { String(localized: "OpenCode configurations", bundle: bundle) }
    static var openCodeNativeTabs: String { String(localized: "Show OpenCode conversation tabs in the toolbar", bundle: bundle) }
    static var openCodeNativeTabsHelp: String {
        String(localized: "Replaces OpenCode's own tab bar with these tabs. When off, OpenCode keeps its tab bar; status and Needs you navigation still work. Applies immediately.", bundle: bundle)
    }
    static var openCodeNewTabSurface: String { String(localized: "New OpenCode tabs", bundle: bundle) }
    static var openCodeNewTabSurfaceHelp: String {
        String(localized: "Choose the surface for new OpenCode tabs. Existing tabs, shell starts and recovery keep their own surface.", bundle: bundle)
    }
    static var openCodeNewTabSurfaceSaveFailed: String {
        String(localized: "Could not save the new OpenCode tab surface. Your previous choice is unchanged.", bundle: bundle)
    }
    static var openCodeDefault: String { String(localized: "OpenCode default", bundle: bundle) }
    static var configurationUnavailable: String { String(localized: "Configuration unavailable. Reselect its file or choose OpenCode default.", bundle: bundle) }
    static var configurationSaveFailed: String { String(localized: "Could not save the configuration list. Your previous saved choices are unchanged.", bundle: bundle) }
    static var addConfiguration: String { String(localized: "Add configuration…", bundle: bundle) }
    static var reselectConfiguration: String { String(localized: "Reselect file…", bundle: bundle) }
    static var revealConfiguration: String { String(localized: "Reveal in Finder", bundle: bundle) }
    static var removeConfiguration: String { String(localized: "Remove reference", bundle: bundle) }
    static var newConfiguredSession: String { String(localized: "New session with configuration…", bundle: bundle) }
    static var configurationHelp: String { String(localized: "Original files are read at each launch. Project settings can override the selected configuration.", bundle: bundle) }
    static var configurationNameRequired: String { String(localized: "Enter a name for this configuration.", bundle: bundle) }

    /// The package's resource bundle: in `Contents/Resources` of a signed `.app`, or next to the
    /// executable of a `swift build` product. Check the packaged layout before SwiftPM's
    /// generated accessor, which otherwise looks at the signed app's root and can stop it.
    /// Native Xcode targets have no generated accessor; SwiftPM test helpers need its fallback.
    static let resources: Bundle = {
        let name = "MuxHaven_MuxHavenMac.bundle"
        let places = [Bundle.main.resourceURL, Bundle.main.executableURL?.deletingLastPathComponent()]
        for place in places.compactMap({ $0 }) {
            if let bundle = Bundle(url: place.appendingPathComponent(name)) { return bundle }
        }
        #if SWIFT_PACKAGE
        return Bundle.module
        #else
        return Bundle.main
        #endif
    }()

    /// The `.lproj` that best matches the user's languages. Chosen here because a bare
    /// executable has no Info.plist, so Foundation would otherwise pin resources to English.
    private static let bundle: Bundle = {
        let module = resources
        let match = Bundle.preferredLocalizations(
            from: module.localizations, forPreferences: Locale.preferredLanguages
        ).first
        return match
            .flatMap { module.path(forResource: $0, ofType: "lproj") }
            .flatMap(Bundle.init(path:)) ?? module
    }()

    static var home: String { String(localized: "Home", bundle: bundle) }
    static var projects: String { String(localized: "Projects", bundle: bundle) }
    static var quickSwitchRecencySaveFailed: String { String(localized: "Recent session choices could not be saved. Navigation is still available.", bundle: bundle) }
    static var quickSwitchTitle: String { String(localized: "Quick switch", bundle: bundle) }
    static var quickSwitchSearch: String { String(localized: "Search loaded sessions and actions", bundle: bundle) }
    static var quickSwitchAll: String { String(localized: "All", bundle: bundle) }
    static var quickSwitchNeedsYou: String { String(localized: "Needs you", bundle: bundle) }
    static var quickSwitchEmpty: String { String(localized: "No matching sessions or actions", bundle: bundle) }
    static var quickSwitchChanged: String { String(localized: "Results changed. Choose a current result.", bundle: bundle) }
    static var quickSwitchScope: String { String(localized: "Searches loaded sessions. Load earlier sessions to search more history.", bundle: bundle) }
    static var quickSwitchKeys: String { String(localized: "Use ↑/↓ to choose, Return to open, Escape to cancel.", bundle: bundle) }
    static var settings: String { String(localized: "Settings", bundle: bundle) }
    static var general: String { String(localized: "General", bundle: bundle) }
    static var backgroundService: String { String(localized: "Background service", bundle: bundle) }
    static var host: String { String(localized: "Host", bundle: bundle) }
    static var thisMac: String { String(localized: "This Mac", bundle: bundle) }
    static var showSidebar: String { String(localized: "Show Sidebar", bundle: bundle) }
    static var hideSidebar: String { String(localized: "Hide Sidebar", bundle: bundle) }
    static func hostFooterAccessibility(healthy: Bool, live: Int, limit: Int) -> String {
        healthy
            ? String(localized: "Background Host connected, \(live) of \(limit) terminals running", bundle: bundle)
            : String(localized: "Background Host needs attention, \(live) of \(limit) terminals running", bundle: bundle)
    }
    static var appearance: String { String(localized: "Appearance", bundle: bundle) }
    static var theme: String { String(localized: "Theme", bundle: bundle) }
    static var followTerminalApp: String { String(localized: "Follow the Terminal app", bundle: bundle) }
    static var nightSlate: String { String(localized: "Night Slate", bundle: bundle) }
    static var nightSlateHelp: String {
        String(localized: "Night Slate uses a dark window and its own terminal colors. OpenCode sessions keep their near-black background.", bundle: bundle)
    }
    static var newShell: String { String(localized: "New shell", bundle: bundle) }
    static var newShellInFolder: String { String(localized: "New shell in folder…", bundle: bundle) }
    static var chooseFolderMessage: String { String(localized: "Choose the folder the new shell starts in.", bundle: bundle) }
    static var newSessionHere: String { String(localized: "New session here", bundle: bundle) }
    static var sessionMenu: String { String(localized: "Session", bundle: bundle) }
    static var workspace: String { String(localized: "Workspace", bundle: bundle) }
    static var demoBanner: String { String(localized: "Demo host — sessions are simulated and run no commands.", bundle: bundle) }
    static var emptyTitle: String { String(localized: "Start your first session", bundle: bundle) }
    static var emptyBody: String { String(localized: "Each session keeps running when you go back to Home.", bundle: bundle) }
    static var collapse: String { String(localized: "Collapse", bundle: bundle) }
    static var expand: String { String(localized: "Expand", bundle: bundle) }
    static var more: String { String(localized: "More", bundle: bundle) }
    static var notMonitored: String { String(localized: "Not monitored", bundle: bundle) }
    static var completionOnly: String { String(localized: "Completion only", bundle: bundle) }
    static var working: String { String(localized: "Working", bundle: bundle) }
    static var retrying: String { String(localized: "Retrying", bundle: bundle) }
    static var waitingForYou: String { String(localized: "Waiting for you", bundle: bundle) }
    static var completed: String { String(localized: "Completed", bundle: bundle) }
    static var failed: String { String(localized: "Failed", bundle: bundle) }
    static var cancelled: String { String(localized: "Cancelled", bundle: bundle) }
    static var idle: String { String(localized: "Idle", bundle: bundle) }
    static func needsYou(_ count: Int) -> String { String(localized: "Needs you \(count)", bundle: bundle) }
    static var openNextNeedingYou: String { String(localized: "Open Next That Needs You", bundle: bundle) }
    static var monitoringLost: String { String(localized: "Monitoring disconnected", bundle: bundle) }
    static var snapshotIncomplete: String { String(localized: "Snapshot incomplete", bundle: bundle) }
    /// Marks a harness that has exited while its terminal keeps running.
    static var harnessExited: String { String(localized: "Exited", bundle: bundle) }

    static var starting: String { String(localized: "Starting…", bundle: bundle) }
    static var running: String { String(localized: "Running", bundle: bundle) }
    static var ending: String { String(localized: "Ending…", bundle: bundle) }
    static var ended: String { String(localized: "Ended", bundle: bundle) }
    static var failedToStart: String { String(localized: "Failed to start", bundle: bundle) }
    static func endedWithCode(_ code: Int) -> String { String(localized: "Ended (exit code \(code))", bundle: bundle) }
    static func runningCount(_ count: Int) -> String { String(localized: "\(count) running", bundle: bundle) }
    static func needingYouCount(_ count: Int) -> String { String(localized: "\(count) needs you", bundle: bundle) }
    /// The Home subtitle; zero parts are omitted.
    static func homeSummary(running: Int, needingYou: Int) -> String {
        [running > 0 ? runningCount(running) : nil, needingYou > 0 ? needingYouCount(needingYou) : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
    static func endedCount(_ count: Int) -> String { String(localized: "Ended (\(count))", bundle: bundle) }

    static var pin: String { String(localized: "Pin", bundle: bundle) }
    static var pinned: String { String(localized: "Pinned", bundle: bundle) }
    /// A sidebar row read as one element: name, harness, pinned, status.
    static func sessionRowAccessibility(name: String, harness: String, pinned: Bool, status: String?) -> String {
        [name, harness, pinned ? Strings.pinned : nil, status].compactMap { $0 }.joined(separator: ", ")
    }
    static var unpin: String { String(localized: "Unpin", bundle: bundle) }
    static var renameMenu: String { String(localized: "Rename…", bundle: bundle) }
    static var renameTitle: String { String(localized: "Rename session", bundle: bundle) }
    static var name: String { String(localized: "Name", bundle: bundle) }
    static var rename: String { String(localized: "Rename", bundle: bundle) }
    static var cancel: String { String(localized: "Cancel", bundle: bundle) }
    static var endSessionMenu: String { String(localized: "End session…", bundle: bundle) }
    static var endSession: String { String(localized: "End session", bundle: bundle) }
    static func endTitle(_ name: String) -> String { String(localized: "End “\(name)”?", bundle: bundle) }
    static var endMessage: String { String(localized: "Its processes will be stopped.", bundle: bundle) }
    static var endAndForgetMenu: String { String(localized: "End and forget…", bundle: bundle) }
    static var endAndForget: String { String(localized: "End and forget", bundle: bundle) }
    static func endAndForgetTitle(_ name: String) -> String { String(localized: "End and forget “\(name)”?", bundle: bundle) }
    static var endAndForgetMessage: String {
        String(localized: "Its processes will be stopped and its session record will be removed. Provider conversation history is not deleted.", bundle: bundle)
    }
    static var endAndForgetEndedNotCleared: String {
        String(localized: "The session ended, but its record could not be cleared.", bundle: bundle)
    }
    static var forget: String { String(localized: "Forget", bundle: bundle) }

    static var quitTitle: String { String(localized: "Quit MuxHaven?", bundle: bundle) }
    static func quitMessage(_ count: Int) -> String { String(localized: "\(count) running sessions will end.", bundle: bundle) }
    static var quit: String { String(localized: "Quit", bundle: bundle) }

    static var newSession: String { String(localized: "New session", bundle: bundle) }
    static var newSessionMenu: String { String(localized: "New session…", bundle: bundle) }
    static var newSessionHereMenu: String { String(localized: "New session here…", bundle: bundle) }
    static var harness: String { String(localized: "Harness", bundle: bundle) }
    static var status: String { String(localized: "Status", bundle: bundle) }
    static var configuration: String { String(localized: "Configuration", bundle: bundle) }
    static var process: String { String(localized: "Process", bundle: bundle) }
    static var notFound: String { String(localized: "Not found", bundle: bundle) }
    static var lookingFor: String { String(localized: "Looking…", bundle: bundle) }
    static func installWith(_ command: String) -> String { String(localized: "Install with: \(command)", bundle: bundle) }
    static var directory: String { String(localized: "Directory", bundle: bundle) }
    static var recent: String { String(localized: "Recent", bundle: bundle) }
    static var workspaces: String { String(localized: "Workspaces", bundle: bundle) }
    static var browse: String { String(localized: "Browse…", bundle: bundle) }
    static var choose: String { String(localized: "Choose", bundle: bundle) }
    static var chooseSessionFolderMessage: String { String(localized: "Choose the folder the session starts in.", bundle: bundle) }
    static var firstPrompt: String { String(localized: "First prompt (optional)", bundle: bundle) }
    static var automaticGroup: String { String(localized: "Automatic (by repository or folder)", bundle: bundle) }
    static var start: String { String(localized: "Start", bundle: bundle) }
    static var chooseADirectory: String { String(localized: "Choose a directory.", bundle: bundle) }
    static var useFullPath: String { String(localized: "Use a full path that starts with /.", bundle: bundle) }
    static func harnessNotFound(_ name: String) -> String { String(localized: "Can't find \(name). Check that it's installed.", bundle: bundle) }

    static var newWorkspace: String { String(localized: "New workspace", bundle: bundle) }
    static var newWorkspaceMenu: String { String(localized: "New workspace…", bundle: bundle) }
    static var create: String { String(localized: "Create", bundle: bundle) }
    static var editWorkspace: String { String(localized: "Edit workspace", bundle: bundle) }
    static var editWorkspaceMenu: String { String(localized: "Edit workspace…", bundle: bundle) }
    static var save: String { String(localized: "Save", bundle: bundle) }
    static var clear: String { String(localized: "Clear", bundle: bundle) }
    static var noDirectory: String { String(localized: "No directory", bundle: bundle) }
    static var chooseWorkspaceFolderMessage: String { String(localized: "Choose the folder new sessions in this workspace start in.", bundle: bundle) }
    static var workspaceDirectoryHelp: String { String(localized: "New sessions here start in this folder. If empty, they follow the newest session or a claimed repository.", bundle: bundle) }
    static var workspaceNameRequired: String { String(localized: "Enter a workspace name.", bundle: bundle) }
    static var workspaceSaveFailed: String { String(localized: "Could not save the workspace. Your previous saved choices are unchanged.", bundle: bundle) }
    static var deleteWorkspaceMenu: String { String(localized: "Delete workspace…", bundle: bundle) }
    static var deleteWorkspace: String { String(localized: "Delete workspace", bundle: bundle) }
    static func deleteTitle(_ name: String) -> String { String(localized: "Delete “\(name)”?", bundle: bundle) }
    static var deleteMessage: String { String(localized: "Where should its sessions go?", bundle: bundle) }
    static var deleteEmptyMessage: String { String(localized: "It has no sessions.", bundle: bundle) }
    static var delete: String { String(localized: "Delete", bundle: bundle) }
    static var backToOwnGroups: String { String(localized: "Back to their own groups", bundle: bundle) }
    static func moveToNamed(_ name: String) -> String { String(localized: "Move to “\(name)”", bundle: bundle) }
    static var moveTo: String { String(localized: "Move to", bundle: bundle) }
    static var addToWorkspace: String { String(localized: "Add to workspace", bundle: bundle) }
    static var claimedRepositories: String { String(localized: "Repositories added here", bundle: bundle) }
    static func claimTitle(_ count: Int, _ repository: String) -> String {
        String(localized: "Move the \(count) existing sessions from \(repository) too?", bundle: bundle)
    }
    static var claimMessage: String { String(localized: "New sessions from this repository will go to the workspace.", bundle: bundle) }
    static var move: String { String(localized: "Move", bundle: bundle) }
    static var dontMove: String { String(localized: "Don't move", bundle: bundle) }
    static var mute: String { String(localized: "Mute", bundle: bundle) }
    static var unmute: String { String(localized: "Unmute", bundle: bundle) }
    static var muted: String { String(localized: "Muted", bundle: bundle) }
    static var dragSessionsHere: String { String(localized: "Drag sessions here", bundle: bundle) }

    static func sessionsNeedYou(_ count: Int) -> String { String(localized: "\(count) sessions need you", bundle: bundle) }
    static var needsAttention: String { String(localized: "Needs attention", bundle: bundle) }
    /// Joins session names in a combined notification.
    static var listSeparator: String { String(localized: "list-separator", defaultValue: ", ", bundle: bundle) }
    static var shellIntegration: String { String(localized: "Shell integration", bundle: bundle) }
    static var shellIntegrationHelp: String {
        String(localized: "Shows the status of claude, codex and opencode typed into a zsh session. Your own startup files still load and are never changed.", bundle: bundle)
    }
    static var appliesAfterRestart: String { String(localized: "Applies to new sessions. Running sessions keep their current setting.", bundle: bundle) }
    static var preventIdleSleep: String { String(localized: "Keep the Mac awake while agents work", bundle: bundle) }
    static var preventIdleSleepHelp: String {
        String(localized: "While any terminal reports an agent working, the background Host prevents idle system sleep. It releases 60 seconds after the last agent stops. Closing the lid still sleeps the Mac.", bundle: bundle)
    }
    static var preventIdleSleepSaveFailed: String {
        String(localized: "Could not save the setting. Your previous choice is unchanged.", bundle: bundle)
    }

    static var couldntStart: String { String(localized: "Couldn't start the session", bundle: bundle) }
    static var discoveryRetry: String { String(localized: "Retry discovery", bundle: bundle) }
    static var hostUpdating: String { String(localized: "Updating the background Host…", bundle: bundle) }
    static var hostUpdated: String { String(localized: "Background Host registration updated. Reopen MuxHaven before starting new sessions. If macOS requests approval, allow MuxHaven in Login Items & Extensions.", bundle: bundle) }
    static var hostUpdateFailed: String { String(localized: "The background Host update failed. Check Login Items & Extensions before retrying.", bundle: bundle) }
    static var hostUpdateHelp: String { String(localized: "After installing an update, finish your tasks before refreshing the background Host. Existing terminals keep running until you confirm.", bundle: bundle) }
    static var hostUpdateConfirmation: String { String(localized: "This ends ALL background terminals, including sessions in other windows or clients. Finish your tasks first. Saved session records and preferences will be kept. Continue?", bundle: bundle) }
    static func cantStart(_ executable: String) -> String { String(localized: "Can't start \(executable). Check that it's installed.", bundle: bundle) }
    static var ok: String { String(localized: "OK", bundle: bundle) }

    // MARK: Automations

    static var automations: String { String(localized: "Automations", bundle: bundle) }
    static var automationsMenu: String { String(localized: "Automations", bundle: bundle) }
    static var openAutomations: String { String(localized: "Open Automations", bundle: bundle) }
    static var automationsHelp: String { String(localized: "Open the Automations window", bundle: bundle) }
    static var automationsRefreshHelp: String {
        String(localized: "Refresh automations on every running OpenCode service", bundle: bundle)
    }
    static var refresh: String { String(localized: "Refresh", bundle: bundle) }
    static var retry: String { String(localized: "Retry", bundle: bundle) }
    static var openSettings: String { String(localized: "Open Settings", bundle: bundle) }
    static var folder: String { String(localized: "Folder", bundle: bundle) }
    static var unknownValue: String { String(localized: "Unknown", bundle: bundle) }
    static var active: String { String(localized: "Active", bundle: bundle) }
    static var paused: String { String(localized: "Paused", bundle: bundle) }
    static var done: String { String(localized: "Done", bundle: bundle) }
    static var pause: String { String(localized: "Pause", bundle: bundle) }
    static var resume: String { String(localized: "Resume", bundle: bundle) }

    static var automationsLoading: String { String(localized: "Loading automations…", bundle: bundle) }
    static var automationsLoadFailed: String { String(localized: "Could not load automations.", bundle: bundle) }
    static var automationsNoServices: String { String(localized: "No running OpenCode services", bundle: bundle) }
    static var automationsNoServicesHelp: String {
        String(localized: "Automations are managed inside already-running OpenCode services. Start one from a session or open a native conversation with an unsent draft.", bundle: bundle)
    }
    static var automationsHostUnsupported: String {
        String(localized: "This Host cannot list automations.", bundle: bundle)
    }
    static var automationsRetainedRows: String {
        String(localized: "Rows below are from the last successful refresh.", bundle: bundle)
    }
    static var automationsEmptyService: String { String(localized: "No automations in the current list", bundle: bundle) }
    static var automationsEmptyServiceHelp: String {
        String(localized: "The global list omits disabled folders. Use the /automation draft in the service folder to check.", bundle: bundle)
    }
    static var automationsSelectRow: String {
        String(localized: "Select an automation to see its schedule, action and last run.", bundle: bundle)
    }
    static var automationsVisibleRefresh: String {
        String(localized: "Refreshes every 30 seconds while this window is visible.", bundle: bundle)
    }
    static func automationLastUpdated(_ time: String) -> String {
        String(localized: "Last updated \(time)", bundle: bundle)
    }
    static var automationUnknownStatus: String { String(localized: "Unknown status", bundle: bundle) }
    static func automationStatusGroupAccessibility(_ title: String, _ count: Int, collapsed: Bool) -> String {
        collapsed
            ? String(localized: "\(title): \(count) automations, collapsed", bundle: bundle)
            : String(localized: "\(title): \(count) automations, expanded", bundle: bundle)
    }
    static func automationRowAccessibility(schedule: String, action: String, folder: String, status: String) -> String {
        [schedule, action, folder, status].joined(separator: listSeparator)
    }

    static var automationCreate: String { String(localized: "Create automation", bundle: bundle) }
    static var automationCreateTitle: String { String(localized: "New automation", bundle: bundle) }
    static var automationReplaceTitle: String { String(localized: "Replace automation", bundle: bundle) }
    static var automationReplace: String { String(localized: "Replace…", bundle: bundle) }
    static var automationDeleteTitle: String { String(localized: "Delete automation?", bundle: bundle) }
    static var automationDeleteMessage: String {
        String(localized: "This stops future runs. An action already running may finish.", bundle: bundle)
    }
    static var automationWhen: String { String(localized: "When", bundle: bundle) }
    static var automationDo: String { String(localized: "Do", bundle: bundle) }
    static var automationLastRun: String { String(localized: "Last run", bundle: bundle) }
    static var automationNeverRun: String { String(localized: "Never run", bundle: bundle) }
    static var automationCreator: String { String(localized: "Creator", bundle: bundle) }
    static var automationCreatorSession: String { String(localized: "Creator session", bundle: bundle) }
    static var automationName: String { String(localized: "Name", bundle: bundle) }
    static var automationUpdated: String { String(localized: "Updated", bundle: bundle) }
    static var automationExitNotReported: String { String(localized: "Not reported", bundle: bundle) }
    static var automationService: String { String(localized: "Service", bundle: bundle) }
    static var automationWakeTarget: String { String(localized: "Wake target", bundle: bundle) }
    static var automationOpenSession: String { String(localized: "Open session", bundle: bundle) }
    static var automationJumpToSession: String { String(localized: "Jump to session", bundle: bundle) }
    static var automationRunCount: String { String(localized: "Runs", bundle: bundle) }
    static var automationDue: String { String(localized: "Due", bundle: bundle) }
    static var automationExpires: String { String(localized: "Expires", bundle: bundle) }
    static var automationShellExit: String { String(localized: "Shell exit", bundle: bundle) }
    static var automationOutput: String { String(localized: "Output", bundle: bundle) }
    static var automationOutputTruncated: String {
        String(localized: "Output is truncated. Open the service log for the full result.", bundle: bundle)
    }
    static var automationNewID: String { String(localized: "New ID", bundle: bundle) }
    static var automationOriginalID: String { String(localized: "Original ID", bundle: bundle) }
    static var automationDeleteOriginal: String { String(localized: "Delete original automation", bundle: bundle) }
    static var automationServiceDisabled: String {
        String(localized: "Automations are disabled for this folder.", bundle: bundle)
    }
    static var automationServiceUnsupported: String {
        String(localized: "This OpenCode service does not support automation management.", bundle: bundle)
    }
    static var automationServiceAvailabilityUnknown: String {
        String(localized: "Could not confirm whether automations are enabled for this service.", bundle: bundle)
    }
    static var automationServiceUnavailable: String {
        String(localized: "The OpenCode service is unavailable.", bundle: bundle)
    }
    static func automationServiceVersionUnsupported(_ version: String) -> String {
        String(localized: "OpenCode \(version) does not support automation management.", bundle: bundle)
    }
    static var automationEndpointUnsupported: String {
        String(localized: "This OpenCode service does not expose the automation API.", bundle: bundle)
    }
    static var automationStaleService: String {
        String(localized: "The OpenCode service changed. Refresh before trying again.", bundle: bundle)
    }
    static var automationNotFound: String {
        String(localized: "The automation no longer exists. Refresh the list.", bundle: bundle)
    }
    static var automationUnauthorized: String {
        String(localized: "OpenCode did not authorize this automation operation.", bundle: bundle)
    }
    static func automationForbidden(_ message: String) -> String {
        String(localized: "OpenCode refused this automation operation: \(message)", bundle: bundle)
    }
    static func automationInvalidRequest(_ message: String) -> String {
        String(localized: "OpenCode rejected this automation request: \(message)", bundle: bundle)
    }
    static func automationHTTPStatus(_ code: Int) -> String {
        String(localized: "OpenCode returned HTTP \(code) for this automation operation.", bundle: bundle)
    }
    static var automationInvalidResponse: String {
        String(localized: "OpenCode returned an unrecognized automation response.", bundle: bundle)
    }
    static var automationCancelled: String {
        String(localized: "The automation operation was cancelled.", bundle: bundle)
    }
    static var automationMutationUnconfirmed: String {
        String(localized: "The automation operation was not confirmed. Refresh before trying again.", bundle: bundle)
    }
    static var automationCommandUnavailable: String {
        String(localized: "The /automation command is not available in this folder. No draft was opened.", bundle: bundle)
    }
    static func automationAuthoringIssue(_ issue: OpenCodeAutomationAuthoringIssue) -> String {
        switch issue {
        case .eventWatch:
            return String(localized: "MCP event watches can only be created by the local /automation command.", bundle: bundle)
        case .shellAction:
            return String(localized: "Shell creation requires an explicit permission path. Use the /automation draft.", bundle: bundle)
        case .unknownTrigger:
            return String(localized: "The service does not accept this schedule type.", bundle: bundle)
        case .unknownAction:
            return String(localized: "The service does not accept this action type.", bundle: bundle)
        case .invalidDirectory:
            return String(localized: "Choose a valid absolute folder for this automation.", bundle: bundle)
        case .invalidName:
            return String(localized: "Enter a name for this automation.", bundle: bundle)
        case .creatorScope:
            return String(localized: "The creator session is not in the service's project. Choose a matching session or use the /automation draft.", bundle: bundle)
        }
    }
    static func automationUncertainty(_ uncertainty: OpenCodeAutomationUncertainty) -> String {
        switch uncertainty {
        case .outcomeUnknown:
            return String(localized: "The operation outcome was not confirmed.", bundle: bundle)
        case .serviceChanged:
            return String(localized: "The service changed before the operation finished.", bundle: bundle)
        case .invalidResponse:
            return String(localized: "OpenCode returned an unrecognized response.", bundle: bundle)
        case .cleanupUnconfirmed:
            return String(localized: "Deleting the original automation was not confirmed.", bundle: bundle)
        }
    }
    static func automationCreated(_ id: String) -> String {
        String(localized: "Created automation \(id).", bundle: bundle)
    }

    static func automationEditDisabled(_ reason: AutomationEditDisabledReason) -> String {
        switch reason {
        case .core(let reason):
            return automationEditIneligible(reason)
        case .unsupportedForm:
            return String(localized: "This schedule or action is not supported by the editor.", bundle: bundle)
        case .unknownAvailability:
            return String(localized: "This service's automation availability is not confirmed. Use the /automation draft.", bundle: bundle)
        case .serviceUnavailable:
            return String(localized: "Its service is unavailable. Refresh before trying again.", bundle: bundle)
        }
    }

    static func automationEditIneligible(_ reason: OpenCodeAutomationEditIneligibility) -> String {
        switch reason {
        case .inactive:
            return String(localized: "Only active automations can be replaced. Paused, Done and unknown rows are read-only.", bundle: bundle)
        case .shellAction:
            return String(localized: "Shell automations cannot be replaced in this window. Use the /automation draft.", bundle: bundle)
        case .eventTrigger:
            return String(localized: "MCP event automations cannot be replaced in this window. Use the /automation draft.", bundle: bundle)
        case .unknownTrigger:
            return String(localized: "An automation with an unknown schedule cannot be replaced.", bundle: bundle)
        case .unknownAction:
            return String(localized: "An automation with an unknown action cannot be replaced.", bundle: bundle)
        case .missingCreator:
            return String(localized: "This automation has no managed creator session, so it cannot be replaced safely.", bundle: bundle)
        case .creatorScope:
            return String(localized: "This automation's creator is outside the service's project. Use the /automation draft.", bundle: bundle)
        case .missingTarget:
            return String(localized: "This prompt has no known target session, so it cannot be replaced safely.", bundle: bundle)
        case .invalidDirectory:
            return String(localized: "This automation's folder is invalid or unavailable.", bundle: bundle)
        case .expired:
            return String(localized: "This automation has expired and cannot be replaced.", bundle: bundle)
        }
    }

    static func automationOnceOn(_ date: String) -> String {
        String(localized: "Once on \(date)", bundle: bundle)
    }
    static func automationEvery(_ interval: String) -> String {
        String(localized: "Every \(interval)", bundle: bundle)
    }
    static func automationOnEvent(_ name: String) -> String {
        String(localized: "On MCP event: \(name)", bundle: bundle)
    }
    static func automationOnServerEvent(_ server: String, _ event: String) -> String {
        String(localized: "On \(server) event: \(event)", bundle: bundle)
    }
    static func automationOpenCodeVersion(_ version: String) -> String {
        String(localized: "OpenCode \(version)", bundle: bundle)
    }
    static func automationUnknownTrigger(_ type: String) -> String {
        String(localized: "Unknown schedule type: \(type)", bundle: bundle)
    }
    static var automationUnknownSchedule: String { String(localized: "Unknown schedule", bundle: bundle) }
    static var automationEveryMinute: String { String(localized: "Every minute", bundle: bundle) }
    static func automationEveryMinutes(_ minutes: Int) -> String {
        String(localized: "Every \(minutes) minutes", bundle: bundle)
    }
    static func automationHourlyAtMinute(_ minute: Int) -> String {
        String(localized: "Hourly at minute \(minute)", bundle: bundle)
    }
    static func automationDailyAt(_ time: String) -> String {
        String(localized: "Daily at \(time)", bundle: bundle)
    }
    static func automationWeekdaysAt(_ time: String) -> String {
        String(localized: "Weekdays at \(time)", bundle: bundle)
    }
    static func automationWeeklyOn(_ weekday: String, _ time: String) -> String {
        String(localized: "Weekly on \(weekday) at \(time)", bundle: bundle)
    }
    static func automationMonthlyOn(_ day: Int, _ time: String) -> String {
        String(localized: "Monthly on day \(day) at \(time)", bundle: bundle)
    }
    static func automationSeconds(_ seconds: Int) -> String {
        String(localized: "\(seconds) seconds", bundle: bundle)
    }
    static func automationMinutes(_ minutes: Int) -> String {
        String(localized: "\(minutes) minutes", bundle: bundle)
    }
    static func automationHours(_ hours: Int) -> String {
        String(localized: "\(hours) hours", bundle: bundle)
    }
    static func automationDays(_ days: Int) -> String {
        String(localized: "\(days) days", bundle: bundle)
    }

    static var automationPrompt: String { String(localized: "Prompt", bundle: bundle) }
    static var automationCodeMode: String { String(localized: "Code Mode", bundle: bundle) }
    static var automationShell: String { String(localized: "Shell", bundle: bundle) }
    static var automationUnknownAction: String { String(localized: "Unknown action", bundle: bundle) }
    static func automationUnknownActionType(_ type: String) -> String {
        String(localized: "Unknown action type: \(type)", bundle: bundle)
    }
    static func automationPromptSummary(_ text: String) -> String {
        String(localized: "Prompt: \(text)", bundle: bundle)
    }
    static func automationCodeSummary(_ text: String) -> String {
        String(localized: "Code Mode: \(text)", bundle: bundle)
    }
    static func automationShellSummary(_ command: String) -> String {
        String(localized: "Shell: \(command)", bundle: bundle)
    }
    static var automationPromptText: String { String(localized: "Prompt text", bundle: bundle) }
    static var automationScriptText: String { String(localized: "Script", bundle: bundle) }
    static var automationCommandText: String { String(localized: "Command", bundle: bundle) }

    static var automationUseDraft: String { String(localized: "Use /automation draft…", bundle: bundle) }
    static var automationDraftHelp: String {
        String(localized: "Open a new native OpenCode conversation with an unsent /automation draft.", bundle: bundle)
    }
    static var automationServiceFolder: String { String(localized: "Service folder", bundle: bundle) }
    static var automationDraftFallback: String { String(localized: "Local /automation fallback", bundle: bundle) }
    static var automationDraftFallbackHelp: String {
        String(localized: "When direct creation is refused or needs interactive permission, use the local /automation command in this service folder.", bundle: bundle)
    }
    static var automationMCPEventHelp: String {
        String(localized: "MCP event watches can only be created by the local /automation command in an authorized session.", bundle: bundle)
    }
    static var automationShellPermissionHelp: String {
        String(localized: "Shell creation can require permission. If it is refused, use the /automation draft instead.", bundle: bundle)
    }
    static var automationShellDraftOnly: String {
        String(localized: "Shell actions can only be created with the local /automation draft; the HTTP form never authorizes them.", bundle: bundle)
    }
    static var automationCreatorHelp: String {
        String(localized: "The creator identifies a real session on this service. Its project takes precedence.", bundle: bundle)
    }
    static var automationsNoCreator: String {
        String(localized: "No managed session on this service can create an automation. Use the /automation draft.", bundle: bundle)
    }
    static var automationSchedule: String { String(localized: "Schedule", bundle: bundle) }
    static var automationAt: String { String(localized: "At", bundle: bundle) }
    static var automationEveryLabel: String { String(localized: "Every", bundle: bundle) }
    static var automationCron: String { String(localized: "Cron", bundle: bundle) }
    static var automationDateTime: String { String(localized: "Date and time", bundle: bundle) }
    static var automationInterval: String { String(localized: "Interval", bundle: bundle) }
    static var automationIntervalUnit: String { String(localized: "Interval unit", bundle: bundle) }
    static var automationSecondsUnit: String { String(localized: "Seconds", bundle: bundle) }
    static var automationMinutesUnit: String { String(localized: "Minutes", bundle: bundle) }
    static var automationHoursUnit: String { String(localized: "Hours", bundle: bundle) }
    static var automationDaysUnit: String { String(localized: "Days", bundle: bundle) }
    static var automationIntervalMinimumCode: String {
        String(localized: "Code Mode intervals must be at least 15 seconds.", bundle: bundle)
    }
    static var automationIntervalMinimumOther: String {
        String(localized: "Prompt intervals must be at least one minute.", bundle: bundle)
    }
    static var automationCronExpression: String { String(localized: "Cron expression", bundle: bundle) }
    static var automationCronRaw: String {
        String(localized: "This cron form is not recognized. The service decides whether it is valid.", bundle: bundle)
    }
    static var automationAction: String { String(localized: "Action", bundle: bundle) }

    static func automationEditorInvalid(_ reason: AutomationEditorInvalidReason) -> String {
        switch reason {
        case .nameRequired:
            return String(localized: "Enter a name for this automation.", bundle: bundle)
        case .emptyAction:
            return String(localized: "Enter the prompt, script or command.", bundle: bundle)
        case .invalidInterval:
            return String(localized: "Enter a positive interval.", bundle: bundle)
        case .intervalTooShort:
            return String(localized: "The interval is shorter than this action allows.", bundle: bundle)
        case .invalidCron:
            return String(localized: "Cron needs exactly five fields.", bundle: bundle)
        case .timeMustBeInTheFuture:
            return String(localized: "Choose a future date and time.", bundle: bundle)
        case .creatorRequired:
            return String(localized: "Choose a creator session on this service.", bundle: bundle)
        }
    }

    static var automationReplaceConfirmationTitle: String {
        String(localized: "Replace this automation?", bundle: bundle)
    }
    static var automationReplaceConfirmation: String {
        String(localized: "Replacement creates a new automation with a new ID and an empty run history. The original is deleted only after the new one is confirmed, so both may run briefly. Continue?", bundle: bundle)
    }
    static var automationsAmbiguousCreate: String {
        String(localized: "The creation outcome was not confirmed. The original is unchanged. Check the refreshed list for a possible duplicate; nothing is retried automatically.", bundle: bundle)
    }
    static var automationsAmbiguousReplacement: String {
        String(localized: "The replacement creation was not confirmed. The original is unchanged. Check the refreshed list for a possible duplicate; nothing is retried automatically.", bundle: bundle)
    }
    static func automationsReplaced(newID: String) -> String {
        String(localized: "Replacement \(newID) created and the original was deleted.", bundle: bundle)
    }
    static func automationsReplacementCleanupFailed(newID: String, originalID: String, message: String) -> String {
        String(localized: "Replacement \(newID) was created, but deleting the original \(originalID) failed: \(message). Both may still run.", bundle: bundle)
    }
    static func automationsReplacementCleanupUnconfirmed(newID: String, originalID: String, message: String) -> String {
        String(localized: "Replacement \(newID) was created, but deleting the original \(originalID) was not confirmed: \(message). Both may still run; refresh before retrying.", bundle: bundle)
    }
    static var automationsOriginalDeleted: String {
        String(localized: "The original automation was deleted.", bundle: bundle)
    }
    static func automationsCleanupRetryFailed(_ message: String) -> String {
        String(localized: "The original automation could not be deleted: \(message)", bundle: bundle)
    }
    static func automationsCleanupRetryUnconfirmed(_ message: String) -> String {
        String(localized: "Deleting the original automation was not confirmed: \(message)", bundle: bundle)
    }
    static var automationOutcomeSucceeded: String { String(localized: "Succeeded", bundle: bundle) }
    static var automationOutcomeFired: String { String(localized: "Fired", bundle: bundle) }
    static var automationOutcomeLate: String { String(localized: "Late", bundle: bundle) }
    static var automationOutcomeSkipped: String { String(localized: "Skipped", bundle: bundle) }
    static var automationOutcomeDisabled: String { String(localized: "Disabled", bundle: bundle) }
    static var automationOutcomeFailed: String { String(localized: "Failed", bundle: bundle) }
    static var automationOutcomeExpired: String { String(localized: "Expired", bundle: bundle) }
    static var automationOutcomeCancelled: String { String(localized: "Cancelled", bundle: bundle) }
    static var automationOutcomeUnknown: String { String(localized: "Unknown outcome", bundle: bundle) }
    static var automationNativeUnavailable: String {
        String(localized: "A native OpenCode conversation is unavailable. Update the Host and OpenCode, then retry.", bundle: bundle)
    }

    static func statusText(_ kind: StatusIndicatorSpec.Kind) -> String {
        switch kind {
        case .working: working
        case .retrying: retrying
        case .waiting: waitingForYou
        case .waitingUnconfirmed: openCodeWaitingUnconfirmed
        case .completed: completed
        case .failed: failed
        case .cancelled: cancelled
        case .idle: idle
        case .snapshotIncomplete: snapshotIncomplete
        case .monitoringLost: monitoringLost
        case .completionOnly: completionOnly
        case .failedToStart: failedToStart
        case .interrupted: processLabel(.interrupted)
        }
    }
    /// A status kept from earlier that may no longer be current.
    static func staleStatus(_ status: String) -> String { String(localized: "\(status) (earlier)", bundle: bundle) }
    static func statusSince(_ status: String, _ time: Date) -> String {
        let time = time.formatted(Date.FormatStyle(date: .omitted, time: .shortened))
        return String(localized: "\(status) · since \(time)", bundle: bundle)
    }
    static func elapsedMinutes(_ minutes: Int) -> String {
        minutes < 1 ? String(localized: "<1 min", bundle: bundle) : String(localized: "\(minutes) min", bundle: bundle)
    }

    static func processLabel(_ state: TerminalProcessState) -> String {
        switch state {
        case .interrupted: String(localized: "Interrupted", bundle: bundle)
        case .starting: starting
        case .running: running
        case .terminating: ending
        case .exited(let code?): endedWithCode(Int(code))
        case .exited(nil): ended
        case .failedToStart: failedToStart
        case .unavailable: String(localized: "Unavailable", bundle: bundle)
        }
    }

    // MARK: Local agent orchestration

    static var newMainSession: String { String(localized: "New Main Session", bundle: bundle) }
    static var agentChildren: String { String(localized: "Agent children", bundle: bundle) }
    static var returnToMain: String { String(localized: "Return to Main", bundle: bundle) }
    static var returnToMainHelp: String { String(localized: "Return control to the main agent", bundle: bundle) }
    static var latestAgentUpdate: String { String(localized: "Latest update", bundle: bundle) }
    static var agentOrchestrationUnsupported: String {
        String(localized: "This Host does not support agent orchestration. Update the background Host before starting a main session.", bundle: bundle)
    }
    static var agentOrchestrationUnavailable: String {
        String(localized: "Agent orchestration is temporarily unavailable.", bundle: bundle)
    }
    static var agentMainStartFailed: String {
        String(localized: "Couldn't start the main agent.", bundle: bundle)
    }
    static var agentChildUnavailable: String {
        String(localized: "The child agent terminal is no longer available.", bundle: bundle)
    }
    static var agentReturnControlFailed: String {
        String(localized: "Could not return control to the main agent.", bundle: bundle)
    }
    static var agentMainUnavailable: String {
        String(localized: "The main agent session is no longer available.", bundle: bundle)
    }

    static func agentStatus(_ status: AgentStatus?) -> String {
        switch status ?? .idle {
        case .idle: idle
        case .working: working
        case .retrying: retrying
        case .waitingForInput: waitingForYou
        case .completed: completed
        case .failed: failed
        case .cancelled: cancelled
        case .disconnected: monitoringLost
        }
    }

    static func agentNoticeTitle(_ kind: AgentNotice.Kind) -> String {
        switch kind {
        case .userRequested: String(localized: "Agent needs you", bundle: bundle)
        case .approvalRequired: String(localized: "Approval required", bundle: bundle)
        case .unhandledFailure: String(localized: "Agent task failed", bundle: bundle)
        }
    }

    static func agentNoticeFallback(_ kind: AgentNotice.Kind) -> String {
        switch kind {
        case .userRequested: String(localized: "An agent main asked for your attention.", bundle: bundle)
        case .approvalRequired: String(localized: "An agent child is waiting for approval.", bundle: bundle)
        case .unhandledFailure: String(localized: "An agent child stopped after an unhandled failure.", bundle: bundle)
        }
    }
}
#endif
