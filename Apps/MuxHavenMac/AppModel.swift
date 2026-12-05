#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Observation

/// A production preference change cannot be persisted before the authenticated store exists.
private enum PreferencesCommitError: Error {
    case storeUnavailable
}

@MainActor @Observable
final class AppModel {
    enum Route: Hashable {
        case home
        case settings
        case session(TerminalSessionID)
    }

    /// Capture before a running application bundle can be replaced on disk.
    let applicationBuildIdentity: RuntimeBuildIdentity
    private(set) var host: any TerminalHost
    /// The narrow local-Host boundary for agent orchestration. Production wraps
    /// the active Host; tests can provide only the three operations this UI uses.
    @ObservationIgnored var agentClient: any AgentOrchestrationClient
    /// The optional managed lifecycle coordinator. Demo and isolated tests use
    /// nil; they do not invent service or directory ownership.
    private(set) var hostLifecycle: HostLifecycleController?
    /// The actual record-upgrade coordinator over the same directory/facade.
    private(set) var hostUpgrades: HostRecordUpgradeCoordinator?
    /// True while the app runs on the demo host, which simulates sessions.
    let isDemo: Bool
    let store = SessionPresentationStore()
    private var catalogue = SessionCatalogue(sessions: [])
    var sessions: [TerminalSession] { catalogue.sessions }
    var usesOwnerScopedAgentFamily: Bool { catalogue.revision != nil }
    var hostRuntimes: [HostRuntimeSummary] = []
    /// Display-only distribution provenance recorded by the Host catalogue.
    /// The runtime build key and verified bundle identity stay authoritative.
    var hostDistributionOrders = HostDistributionCatalog.empty
    @ObservationIgnored var hostDistributionCatalogReader: HostDistributionCatalogReader?
    /// Passive LAN sharing status surface. It is created only when the installed
    /// host can answer it from an already-resolved endpoint; it never resolves a
    /// Host, reads a selection or starts a service itself.
    var deviceAccess: DeviceAccessModel?
    var hiddenRetiredSessionProblem: String?
    var hostNewWorkProblem: String?
    var hostAdoptionPresentation: HostAdoptionPresentation = .unavailable
    var hostAdoptionProblem: String?
    var hostAdoptionInProgress = false
    var hostReconciliationReport: HostLifecycleReconciliation?
    @ObservationIgnored var hostCandidateActivationAttempted = false
    var terminalRuntimeInfo: [TerminalSessionID: HostRuntimeInfo] = [:]
    @ObservationIgnored private var terminalRuntimeInfoRequests: [TerminalSessionID: UUID] = [:]
    @ObservationIgnored private var selectedRuntimeInfoTask: Task<Void, Never>?
    var hostUpgradePresentation: HostUpgradePresentation?
    var hostUpgradeProblem: String?
    var hostUpgradeProgress: HostUpgradeProgress?
    var hostUpgradeInProgress = false
    var hostUpdateReview: HostUpdateReview?
    var hostUpdateResult: HostUpdateResult?
    var hostUpdateProblem: String?
    var hostUpdateInProgress = false
    @ObservationIgnored var automationJumpIntent: UUID?
    var route: Route = .home {
        didSet {
            automationJumpIntent = nil
            openCodeTabsRouteChanged(from: oldValue); markShownSessionRead()
            if route != oldValue { refreshSelectedRuntimeInfo() }
        }
    }
    /// The sidebar column, laid out by the window rather than a split view (sidebar frame design §4).
    var sidebarVisible = true
    /// Kept within `sidebarWidths` by the resize handle. Clamping in `didSet` would recurse
    /// through the observation macro's setter.
    var sidebarWidth: CGFloat = 240
    static let sidebarWidths: ClosedRange<CGFloat> = 200...320
    /// The share of the column on screen, from 0 to 1; `SidebarRevealDriver` moves it toward
    /// `sidebarVisible`, so everything aligned to the sidebar moves on the same frame.
    var sidebarReveal: CGFloat = 1
    /// The sidebar's trailing edge in window coordinates.
    var sidebarEdge: CGFloat { sidebarWidth * sidebarReveal }
    /// Whether the main window is key; only then does showing a session mark it read.
    var windowIsKey = false {
        didSet { markShownSessionRead() }
    }
    /// The exact NSWindow hosting this local workspace, reported by ContentView's
    /// window observer. App commands compare it with the live key window so a
    /// remote device window or an unknown window can never route local mutations.
    @ObservationIgnored weak var localWorkspaceWindow: NSWindow?
    /// Whether any part of the main window can be seen; continuous status effects pause otherwise.
    var windowIsVisible = true {
        didSet {
            if windowIsVisible != oldValue { branchVisibilityChanged() }
            if !windowIsVisible { reconcileOpenCodeTabsPresentation(); cancelOpenCodeTabIntent() }
        }
    }
    var openCodeTabsDetailWidth: CGFloat = 600
    /// Temporarily off, whatever the saved preference says. While the toolbar replaces
    /// OpenCode's own tab bar, the Host admits a new attachment only after the TUI confirms
    /// that bar is restored; a TUI that cannot confirm leaves its terminal unattachable.
    /// Without readiness reports the Host never hides the bar. Tests opt in explicitly.
    var openCodeTabTakeoverAvailable = false
    var openCodeTabsPresentationProblem: String?
    var openCodeTabsAttachmentRevision: UInt64 = 0
    var openCodeTabActionError: String?
    @ObservationIgnored var openCodeTabsAttachmentOwners: [TerminalSessionID: UUID] = [:]
    @ObservationIgnored var openCodeTabsControlGrants: [TerminalSessionID: (UUID, Bool)] = [:]
    @ObservationIgnored var openCodeTabIntent: OpenCodeTabIntent?
    @ObservationIgnored var openCodeTabIntentTask: Task<Void, Never>?
    @ObservationIgnored var focusOpenCodeTerminal: ((TerminalSessionID) -> Void)?
    @ObservationIgnored var openCodeTabsAttachments: [TerminalSessionID: UUID] = [:]
    @ObservationIgnored var openCodeTabsRendered: [TerminalSessionID: OpenCodeTabsRendered] = [:]
    @ObservationIgnored var openCodeTabsAcknowledged: [TerminalSessionID: OpenCodeTabsAcknowledgement] = [:]
    @ObservationIgnored var openCodeTabsReadinessTasks: [TerminalSessionID: Task<Void, Never>] = [:]
    @ObservationIgnored var openCodeTabsReadinessTokens: [TerminalSessionID: UUID] = [:]
    /// One Task 13 conversation projection per live terminal lifetime.
    @ObservationIgnored var conversationModels: [TerminalSessionID: ConversationModel] = [:]
    /// Drafts retained while a catalogue-confirmed replacement of the same record settles.
    @ObservationIgnored var conversationDraftMigrations: [SessionRecordID: ConversationDraftMigration] = [:]
    /// A surface switch in flight; the segmented control stays disabled until it resolves.
    var openCodeSurfaceSwitching: Set<TerminalSessionID> = []
    /// A visible explanation for a fallback, an in-flight surface switch or an unconfirmed one.
    var openCodeSurfaceNotice: String?
    /// A failed settings write, so the picker never presents an unsaved choice as saved.
    var openCodeNewTabSurfaceError: String?
    /// Saved choices (UI spec §10).
    private(set) var preferences: Preferences
    private var preferencesStore: PreferencesStore?
    /// Finds harnesses through the user's login shell for the launch panel.
    let harnessLocator: HarnessLocator
    /// The launch panel (⌘N) while it is shown, with what it was opened for.
    var launchPanel: LaunchPanelContext? {
        didSet {
            if launchPanel?.id != oldValue?.id {
                worktreeLaunch?.invalidate()
                worktreeLaunch = launchPanel.map { WorktreeLaunchModel(sourceDirectory: $0.directory, mode: $0.locationMode) }
            }
        }
    }
    var worktreeLaunch: WorktreeLaunchModel?
    var repositoryReview: RepositoryReviewModel?
    var repositoryReviewDismissing: UUID?
    @ObservationIgnored var repositoryReviewRestoreFocus: (() -> Void)?
    var externalEditorError: String?
    var preventIdleSleepError: String?
    var quickSwitch: QuickSwitchModel?
    var quickSwitchDismissing: UUID?
    var quickSwitchPersistenceWarning: String?
    @ObservationIgnored var pendingQuickSwitchAction: QuickSwitchAction?
    @ObservationIgnored var quickSwitchRestoreFocus: (() -> Void)?
    @ObservationIgnored var committedQuickSwitchSession: QuickSwitchRow.ID?
    /// A workspace name being asked for, and what to do with the new workspace.
    var workspaceNamePrompt: WorkspaceNamePrompt?
    /// Asked once after a workspace claims a repository that already has sessions.
    var claimMovePrompt: ClaimMovePrompt?
    /// The workspace whose deletion is being confirmed.
    var deleteWorkspaceTarget: UUID?
    var collapsedGroups: Set<GroupKey> {
        get { preferences.collapsedGroups }
        set { preferences.collapsedGroups = newValue; savePreferences() }
    }
    /// Notifications and the Dock badge (UI spec §9).
    let notifier: AttentionNotifier
    /// `agentOrchestrationRevision == 1` on the active local Host, for new work.
    var agentOrchestrationSupport = false
    var agentFamily: AgentFamilySnapshot?
    var agentOrchestrationProblem: String?
    @ObservationIgnored var agentPollTask: Task<Void, Never>?
    @ObservationIgnored var agentScheduledRefresh: Task<Void, Never>?
    @ObservationIgnored var agentRefreshInFlight = false
    @ObservationIgnored var agentRefreshQueued = false
    @ObservationIgnored var agentDeferredAnnouncements: [TerminalSessionID: [DeferredAgentAnnouncement]] = [:]
    @ObservationIgnored var agentDeliveringNotices: Set<UUID> = []
    @ObservationIgnored var agentAcknowledgedNotices: Set<UUID> = []
    @ObservationIgnored var agentPendingNoticeAcks: Set<UUID> = []
    @ObservationIgnored var agentAcknowledgingNotices: Set<UUID> = []
    @ObservationIgnored var agentKnownChildTerminals: Set<TerminalSessionID> = []
    /// Terminal lifetimes covered by a successful owner read or an ordinary
    /// launch in this window. Known children are tracked separately.
    @ObservationIgnored var agentClassifiedSessionIDs: Set<TerminalSessionID> = []
    /// An approval click waiting for its stable child record and exact request.
    @ObservationIgnored var agentPendingApprovalNavigation: AgentPendingApprovalNavigation?
    /// Brings the main window back after it was closed; set by the window's content.
    @ObservationIgnored var showWindow: (() -> Void)?
    /// Opens the singleton Automations window; set by the main window's content.
    @ObservationIgnored var openAutomationsWindow: (() -> Void)?
    /// A failed `/automation` draft launch, shown in the Automations window.
    var automationDraftProblem: String?
    var automationDraftInProgress = false
    /// Applies a theme's app-wide appearance; set by the app delegate.
    @ObservationIgnored var applyAppearance: ((AppearanceTheme) -> Void)?
    var launchError: String?
    var projectOrderError: String?
    /// Transient sidebar placement; saved positions change only when a drop is accepted.
    var projectDrag: ProjectOrderDrag?
    var sessionDrag: SessionOrderDrag?
    var sessionOrderError: String?
    /// Live sessions this window shows read-only because another window has control.
    var readOnlySessions: Set<TerminalSessionID> = []
    /// The session whose take-control confirmation is shown.
    var takeControlTarget: TerminalSessionID?
    /// Bumped on every control report so a delayed read-only report can tell it was superseded.
    @ObservationIgnored var controlGenerations: [TerminalSessionID: Int] = [:]
    var renameTarget: TerminalSessionID?
    /// A pending destructive End action from the session menu. Ordinary End keeps
    /// the record; End and Forget carries the exact owner-reviewed route and
    /// captured display name so later history pagination cannot retarget it.
    struct EndRequest: Equatable {
        enum Disposition: Equatable {
            case end
            case endAndForget(HostEndAndForgetReview)
        }
        let session: TerminalSessionID
        let displayName: String
        let disposition: Disposition
    }
    var endTarget: EndRequest?
    /// How terminals look; follows the system Terminal app's default profile and the appearance theme.
    private(set) var terminalProfile: TerminalProfile

    private(set) var started = false
    @ObservationIgnored private var catalogueTask: Task<Void, Never>?
    @ObservationIgnored private var healthTask: Task<Void, Never>?
    @ObservationIgnored var branchRefreshTask: Task<Void, Never>?
    @ObservationIgnored var branchGeneration: UInt64 = 0
    let branchReadService: BranchReadService
    let branchSleep: @Sendable () async throws -> Void
    private let healthSleep: @Sendable () async throws -> Void
    var connectionProblem: String?
    private(set) var hostRuntimeInfo: HostRuntimeInfo? {
        didSet {
            // Detect owner loss or a new generation on the existing refresh.
            if Self.sharingOwner(oldValue) != Self.sharingOwner(hostRuntimeInfo) {
                deviceAccess?.invalidateSharingEvidence()
            }
        }
    }
    private static func sharingOwner(_ info: HostRuntimeInfo?) -> HostReference? {
        guard let hostID = info?.hostID, let generation = info?.generation else { return nil }
        return HostReference(hostID: hostID, generation: generation)
    }
    enum HostStatusCompatibility { case unknown, older, current }
    var hostStatusCompatibility: HostStatusCompatibility {
        guard let identity = hostRuntimeInfo?.buildIdentity else { return .unknown }
        return identity.statusRevision >= RuntimeBuildIdentity.currentStatusRevision ? .current : .older
    }
    var hostBuildDiffersFromApp: Bool {
        guard let hostBuild = hostRuntimeInfo?.buildIdentity?.hostBuild,
              let appBuild = applicationBuildIdentity.hostBuild else {
            // A historical Host without its own key is Unknown, never assumed equal.
            return true
        }
        return hostBuild != appBuild
    }
    func refreshRuntimeInfo() async {
        hostRuntimeInfo = await host.runtimeInfo()
        updateAgentOrchestrationSupport(hostRuntimeInfo?.supportsAgentOrchestration == true)
        if case .session(let id) = route { await refreshTerminalRuntimeInfo(for: id) }
        if let hostLifecycle {
            hostReconciliationReport = await hostLifecycle.lastReconciliation()
        }
    }

    /// Install the status surface with the authenticated Host, not from Settings.
    /// This performs no selection lookup, status read or endpoint resolution.
    func installPassiveLANSharingSurface() {
        guard deviceAccess == nil,
              let reading = host as? any LANSharingStatusReading else { return }
        deviceAccess = DeviceAccessModel(sharing: reading, publishedOwner: { [weak self] in
            Self.sharingOwner(self?.hostRuntimeInfo)
        })
    }

    /// Existing work is authorized by its current owner, never by the new-work default.
    /// A late query cannot restore a removed lifetime or overwrite a newer query.
    @discardableResult
    func refreshTerminalRuntimeInfo(for id: TerminalSessionID) async -> HostRuntimeInfo? {
        guard !Task.isCancelled, let source = session(id) else { return nil }
        let request = UUID()
        terminalRuntimeInfoRequests[id] = request
        let info = await host.runtimeInfo(for: id)
        guard !Task.isCancelled, terminalRuntimeInfoRequests[id] == request else { return nil }
        terminalRuntimeInfoRequests[id] = nil
        guard let current = session(id), current.recordID == source.recordID,
              current.surface == source.surface, current.process.isLive == source.process.isLive else {
            terminalRuntimeInfo[id] = nil
            return nil
        }
        terminalRuntimeInfo[id] = info
        reconcileOpenCodeTabsPresentation()
        reconcileOpenCodeTabIntent()
        return info
    }

    private func refreshSelectedRuntimeInfo() {
        selectedRuntimeInfoTask?.cancel()
        selectedRuntimeInfoTask = nil
        guard case .session(let id) = route else { return }
        terminalRuntimeInfo[id] = nil
        terminalRuntimeInfoRequests[id] = nil
        selectedRuntimeInfoTask = Task { [weak self] in
            _ = await self?.refreshTerminalRuntimeInfo(for: id)
        }
    }

    /// Waits for the selection's own runtime-info refresh instead of issuing a
    /// competing request that could be superseded by the route change.
    func waitForSelectedRuntimeInfo() async {
        await selectedRuntimeInfoTask?.value
    }
    var updatingBackgroundHost = false
    var retentionWarning: String? { visibleSessions.compactMap(\.retentionWarning).first }
    var moreHistory = false
    var restorePrompt = false
    var recoveryTarget: TerminalSession?
    var recoveringRecords: Set<SessionRecordID> = []
    private var offeredRecovery = false
    @ObservationIgnored private var metadataTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var acknowledging: Set<TerminalSessionID> = []

    init(host: any TerminalHost, isDemo: Bool, preferencesStore: PreferencesStore? = nil,
         captureBuildIdentity: () -> RuntimeBuildIdentity = { .current },
         branchReadService: BranchReadService = BranchReadService(),
         branchSleep: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
         healthSleep: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
         hostLifecycle: HostLifecycleController? = nil,
         hostUpgrades: HostRecordUpgradeCoordinator? = nil,
         notifier: AttentionNotifier = AttentionNotifier(),
         agentClient: (any AgentOrchestrationClient)? = nil) {
        applicationBuildIdentity = captureBuildIdentity()
        self.host = host
        self.agentClient = agentClient ?? HostAgentOrchestrationClient(host: host)
        self.notifier = notifier
        self.hostLifecycle = hostLifecycle
        self.hostUpgrades = hostUpgrades
        self.isDemo = isDemo
        self.branchReadService = branchReadService
        self.branchSleep = branchSleep
        self.healthSleep = healthSleep
        self.preferencesStore = preferencesStore
        let preferences = preferencesStore?.load() ?? Preferences()
        self.preferences = preferences
        terminalProfile = TerminalProfile.current(preferences.appearance)
        harnessLocator = HarnessLocator(shell: TerminalLaunchSpec.loginShell(workingDirectory: "/").executable)
        self.notifier.open = { [weak self] ids in self?.openFromNotification(ids) }
        self.notifier.openAgentNotice = { [weak self] notice in self?.openAgentNotice(notice) }
    }

    /// Installs the authenticated production composition. Before this runs the
    /// model owns only non-persistent placeholder state, so a failed candidate
    /// inspection never opens or writes the personal namespace.
    func installAuthenticatedComposition(host: any TerminalHost,
                                         preferencesStore: PreferencesStore,
                                         hostLifecycle: HostLifecycleController?,
                                         hostUpgrades: HostRecordUpgradeCoordinator?) {
        guard !started else { return }
        self.host = host
        self.agentClient = HostAgentOrchestrationClient(host: host)
        self.preferencesStore = preferencesStore
        self.preferences = preferencesStore.load()
        self.hostLifecycle = hostLifecycle
        self.hostUpgrades = hostUpgrades
        terminalProfile = TerminalProfile.current(preferences.appearance)
        // The status row is installed with the authenticated Host, before any
        // Settings page exists. It reads nothing; it is present for the first
        // Settings open and needs no model mutation or reopen to appear.
        installPassiveLANSharingSurface()
    }

    deinit {
        catalogueTask?.cancel()
        healthTask?.cancel()
        selectedRuntimeInfoTask?.cancel()
        branchRefreshTask?.cancel()
        agentPollTask?.cancel()
        agentScheduledRefresh?.cancel()
    }

    /// Changes preferences and saves them; a failed save keeps the change for this run.
    func updatePreferences(_ change: (inout Preferences) -> Void) {
        change(&preferences)
        appendNewProjectKeys()
        savePreferences()
    }

    /// Commits a preference change before publishing it. A failed write rolls back so callers can
    /// keep an editor open and avoid dependent moves or claims. Demo sessions keep changes in
    /// memory without a store; production must never report an unsaved change as saved.
    func commitPreferences(_ change: (inout Preferences) -> Void) throws {
        let previous = preferences
        change(&preferences)
        appendNewProjectKeys()
        do {
            guard let preferencesStore else {
                guard isDemo else { throw PreferencesCommitError.storeUnavailable }
                return
            }
            try preferencesStore.save(preferences)
        } catch {
            preferences = previous
            throw error
        }
    }

    func commitProjectOrder(_ order: [GroupKey]) throws {
        var proposed = preferences
        proposed.projectOrder = order
        try preferencesStore?.save(proposed)
        preferences = proposed
    }

    func commitSessionOrder(_ order: [UUID]) throws {
        var proposed = preferences
        proposed.sessionOrder = order
        try preferencesStore?.save(proposed)
        preferences = proposed
    }

    /// A drop is accepted synchronously; its metadata operation is drained before quitting.
    func acceptSessionDrop(_ id: UUID) -> Bool {
        guard sessionDrag?.id == id, sessionDrag?.committing == false else { return false }
        sessionDrag?.committing = true
        let operation = UUID()
        metadataTasks[operation] = Task { [weak self] in
            guard let self else { return }
            _ = await commitSessionDrag(id)
            metadataTasks.removeValue(forKey: operation)
        }
        return true
    }

    func commitExternalEditorPreference(_ identifier: String?) throws {
        var proposed = preferences
        proposed.externalEditorBundleIdentifier = identifier
        try preferencesStore?.save(proposed)
        preferences = proposed
    }

    /// Commit configuration metadata before publishing it so failed writes remain visible.
    func commitOpenCodeConfigurationPreferences(_ proposed: Preferences) throws {
        try preferencesStore?.save(proposed)
        preferences = proposed
    }

    private func savePreferences() {
        try? preferencesStore?.save(preferences)
    }

    /// Follows the Host catalogue for the lifetime of the app.
    func start() async {
        // The bootstrap placeholder cannot own the catalogue and health tasks.
        guard !started, !(host is UnavailableTerminalHost) else { return }
        started = true
        catalogueTask = Task { [weak self, host] in
            guard let appearance = self?.terminalProfile.appearance else { return }
            await host.setAppearance(appearance)
            let updates: AsyncStream<[TerminalSession]>
            if let background = host as? BackgroundHostSwitch {
                updates = await background.sessionUpdates(onSelectionChange: { [weak self] in
                    self?.deviceAccess?.invalidateSharingEvidence()
                })
            } else {
                updates = await host.sessionUpdates()
            }
            for await snapshot in updates {
                guard !Task.isCancelled, self != nil else { break }
                if let provider = host as? any HostRuntimeSummariesProviding {
                    // Managed stream events wake the consumer; their raw rows
                    // may have been superseded before this actor receives them.
                    self?.applyCatalogue(await provider.sessionCatalogue(forUpdate: snapshot))
                } else {
                    self?.apply(snapshot)
                }
                guard !Task.isCancelled else { break }
                let problem = await host.availabilityProblem()
                let runtime = await host.runtimeInfo()
                let moreHistory = await host.moreHistoryAvailable()
                guard !Task.isCancelled else { break }
                self?.connectionProblem = problem
                self?.hostRuntimeInfo = runtime
                self?.updateAgentOrchestrationSupport(runtime?.supportsAgentOrchestration == true)
                if case .session(let id) = self?.route {
                    await self?.refreshTerminalRuntimeInfo(for: id)
                }
                self?.moreHistory = moreHistory
                self?.offerRecoveryIfNeeded()
            }
        }
        healthTask = Task { [weak self, host, healthSleep] in
            while !Task.isCancelled {
                let problem = await host.availabilityProblem()
                let runtime = await host.runtimeInfo()
                guard !Task.isCancelled, self != nil else { return }
                self?.connectionProblem = problem
                self?.hostRuntimeInfo = runtime
                self?.updateAgentOrchestrationSupport(runtime?.supportsAgentOrchestration == true)
                if let provider = host as? any HostRuntimeSummariesProviding {
                    self?.applyCatalogue(await provider.sessionCatalogue(forUpdate: nil))
                }
                if case .session(let id) = self?.route {
                    await self?.refreshTerminalRuntimeInfo(for: id)
                }
                self?.offerRecoveryIfNeeded()
                do { try await healthSleep() } catch { return }
            }
        }
        startBranchRefreshIfNeeded()
        await refreshAgentOrchestrationSupport()
    }

    var recoveryCandidates: [TerminalSession] {
        visibleSessions.filter { !$0.process.isLive && $0.retentionWarning == nil &&
            ($0.retentionReason == .interrupted || $0.retentionReason == .quit) }
    }

    private func offerRecoveryIfNeeded() {
        guard !offeredRecovery, !quickSwitchOwnsFocus, !repositoryReviewOwnsFocus, connectionProblem == nil, !recoveryCandidates.isEmpty else { return }
        offeredRecovery = true; restorePrompt = true
    }

    func loadMoreHistory() async {
        await host.loadMoreHistory()
        await refreshSessionCatalogue()
        moreHistory = await host.moreHistoryAvailable()
    }

    func refreshSessionCatalogue() async {
        if let provider = host as? any HostRuntimeSummariesProviding {
            applyCatalogue(await provider.sessionCatalogue())
        } else {
            applyCatalogue(SessionCatalogue(sessions: await host.sessions()))
        }
    }

    func mutate(_ id: TerminalSessionID, _ mutation: SessionMetadataMutation) async {
        do {
            try await host.mutateMetadata(id, mutation: mutation)
            if isDemo {
                switch mutation {
                case .pin(let value): store.setPinned(id, value)
                case .rename(let value): store.rename(id, to: value)
                case .group(let value), .initializeGroup(let value): store.move(id, to: value)
                case .acknowledge: if let session = session(id) { store.markRead(session) }
                }
                rememberProjectOrder()
            } else { await refreshSessionCatalogue() }
        } catch { launchError = Strings.metadataSaveFailed }
    }

    func enqueueMetadata(_ id: TerminalSessionID, _ mutation: SessionMetadataMutation) {
        let operation = UUID()
        metadataTasks[operation] = Task { [weak self] in
            guard let self else { return }
            await mutate(id, mutation)
            metadataTasks.removeValue(forKey: operation)
        }
    }

    func rename(_ id: TerminalSessionID, to name: String?) {
        enqueueMetadata(id, .rename(name))
    }

    func setPinned(_ id: TerminalSessionID, _ pinned: Bool) {
        enqueueMetadata(id, .pin(pinned))
    }

    func recover(_ terminal: TerminalSession, configuration: OpenCodeConfigurationReference?, target: OpenCodeResumeContext?, newConversation: Bool = false) async throws {
        guard !updatingBackgroundHost else { throw TerminalHostError.launchFailed(Strings.hostUpdating) }
        guard let record = terminal.recordID, !recoveringRecords.contains(record) else { throw TerminalHostError.stillRunning }
        guard let current = sessions.first(where: { $0.recordID == record }), !current.process.isLive else { throw TerminalHostError.stillRunning }
        recoveringRecords.insert(record)
        defer { recoveringRecords.remove(record) }
        if current.surface == .conversation {
            guard let owner = await refreshTerminalRuntimeInfo(for: current.id),
                  let receiver = await host.runtimeInfo() else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
            }
            guard owner.supportsSurfaceLifecycle, receiver.supportsSurfaceLifecycle else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
            }
        }
        // A fresh Claude/Codex attempt has no conversation target. Only a Host
        // that advertises the lifecycle/transfer contract may receive that
        // intent; an old Host would interpret the flag as an OpenCode launch.
        // Explicit OpenCode targets and ordinary shell/OpenCode recovery remain
        // available so the user can still reopen the saved record.
        if newConversation, target == nil {
            let original = current.recoveryHarness ?? current.harness
            if original == .claudeCode || original == .codexCLI {
                // The receiver's own info authorizes the transfer. The original
                // owner may already be retired; asking it would refuse a fresh
                // conversation that the active Host can restore. A nil receiver
                // is unavailable, while a reachable legacy Host that lacks the
                // contract stays unsupported so it can never read the flag as a
                // new OpenCode conversation.
                guard let info = await host.runtimeInfo() else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
                }
                guard info.supportsHostLifecycle,
                      info.supportsRecordTransfer else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
                }
            }
        }
        try Task.checkCancellation()
        guard session(current.id) == current else { throw TerminalHostError.stillRunning }
        do {
            let created = try await host.recover(current.id, configuration: configuration, operationID: UUID(), target: target, newConversation: newConversation)
            await refreshSessionCatalogue()
            open(created.id)
            recoveryTarget = nil
        } catch {
            await refreshSessionCatalogue()
            throw error
        }
    }

    func prepareToQuit(ending ids: [TerminalSessionID]?) async throws {
        cancelOpenCodeTabIntent()
        for id in Array(openCodeTabsAcknowledged.keys) { withdrawOpenCodeTabs(id) }
        for task in Array(openCodeTabsReadinessTasks.values) { await task.value }
        for task in metadataTasks.values { await task.value }
        if let ids { try await host.terminateForQuit(ids) }
        await host.disconnect()
        selectedRuntimeInfoTask?.cancel()
        await selectedRuntimeInfoTask?.value
        selectedRuntimeInfoTask = nil
        terminalRuntimeInfoRequests.removeAll()
        terminalRuntimeInfo.removeAll()
        stopAgentOrchestrationPolling()
        catalogueTask?.cancel(); healthTask?.cancel()
        started = false
        cancelBranchRefresh()
        await branchRefreshTask?.value
        await catalogueTask?.value
        await healthTask?.value
        catalogueTask = nil; healthTask = nil
    }

    var sections: [GroupSection] {
        SessionGrouping.keepingOrder(rankedSections, previousKeys: preferences.projectOrder)
    }

    private var rankedSections: [GroupSection] { groupedSections() }

    func groupedSections(preview: SessionOrderDrag? = nil) -> [GroupSection] {
        let visible = visibleSessions
        let summaries = visible.compactMap { session -> SessionSummary? in
            guard let presentation = store.entries[session.id] else { return nil }
            let group = if let preview, preview.source == session.id { preview.group } else { presentation.group }
            return SessionSummary(
                id: session.id, group: group,
                createdAt: session.createdAt, lastActivityAt: session.lastActivityAt,
                pinned: presentation.pinned,
                isRunning: session.process.isLive, isEnded: !session.process.isLive,
                needsYouSince: needsYouSince(session)
            )
        }
        let byRecord = Dictionary(visible.map { (sessionOrderIdentity($0), $0.id) }, uniquingKeysWith: { first, _ in first })
        let order = (preview?.order ?? preferences.sessionOrder).compactMap { byRecord[$0] }
        return SessionGrouping.sections(for: summaries, workspaces: preferences.workspaces, sessionOrder: order)
    }

    /// Adds newly discovered groups once; activity and attention never change saved positions.
    private func appendNewProjectKeys() {
        var known = Set(preferences.projectOrder)
        let added = rankedSections.map(\.key).filter { known.insert($0).inserted }
        if !added.isEmpty { preferences.projectOrder.append(contentsOf: added) }
    }

    func rememberProjectOrder() {
        let previous = preferences.projectOrder
        appendNewProjectKeys()
        if preferences.projectOrder != previous { savePreferences() }
    }

    func needsYouSince(_ session: TerminalSession) -> Date? {
        guard let read = store.entries[session.id]?.read else { return nil }
        return NeedsYou.since(activity: session.activity, read: read, openCodeAttention: session.openCodeAttention)
    }

    /// Sessions that need the user, the one waiting longest first.
    var sessionsNeedingYou: [TerminalSession] {
        visibleSessions
            .compactMap { session in needsYouSince(session).map { (session, $0) } }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
    }

    /// ⌘J: opens the session that has needed the user longest.
    func openNextNeedingYou() {
        guard let next = sessionsNeedingYou.first else { return }
        open(next.id)
    }

    func markShownSessionRead(committingNavigation: Bool = false) {
        guard !repositoryReviewOwnsFocus, committingNavigation || !quickSwitchOwnsFocus else { return }
        defer { notifier.setBadge(sessionsNeedingYou.count) }
        guard windowIsKey, case .session(let id) = route, let session = session(id) else { return }
        if isDemo { store.markRead(session); return }
        guard let read = session.metadata?.read,
              read.unreadSince != nil || (session.activity?.status.attentionSequence ?? read.readAttentionSequence) != read.readAttentionSequence,
              !acknowledging.contains(id) else { return }
        acknowledging.insert(id)
        let sequence = session.activity?.status.attentionSequence ?? read.readAttentionSequence
        Task { [weak self, host] in
            do { try await host.mutateMetadata(id, mutation: .acknowledge(unreadSince: read.unreadSince, attentionSequence: sequence)) }
            catch { self?.launchError = Strings.metadataSaveFailed }
            self?.acknowledging.remove(id)
        }
    }

    func session(_ id: TerminalSessionID) -> TerminalSession? {
        guard let session = sessions.first(where: { $0.id == id }),
              !isHiddenRetiredSession(session) else { return nil }
        return session
    }

    /// The catalogue minus rows the user hid while a retired Host owned them.
    /// The hide decision belongs to that retired Host's immutable identity, so
    /// it covers every catalogue page. A row is only hidden while the latest
    /// projection still routes it to that retired Host and the process is
    /// definitively ended; live, unavailable and re-owned rows return.
    var visibleSessions: [TerminalSession] {
        sessions.filter { !isHiddenRetiredSession($0) }
    }

    func isHiddenRetiredSession(_ session: TerminalSession) -> Bool {
        isHiddenRetiredSession(session, retired: catalogue.retired)
    }

    private func isHiddenRetiredSession(_ session: TerminalSession, retired: RetiredSessionProjection) -> Bool {
        guard let hostID = retired.retiredOwners[session.id],
              preferences.hiddenRetiredHostIDs.contains(hostID),
              session.retentionWarning == nil, !session.process.isLive,
              session.process != .unavailable else { return false }
        return true
    }

    /// Retired Host identities the user has not hidden yet. Every Host that
    /// retains a catalogue row counts, not just rows in the loaded page.
    private var clearableRetiredHosts: Set<UUID> {
        let hosts = catalogue.retired.hostsWithHistory.union(catalogue.retired.retiredOwners.values)
        return hosts.subtracting(preferences.hiddenRetiredHostIDs)
    }

    var canClearRetiredSessions: Bool { !clearableRetiredHosts.isEmpty }

    /// Hide every retired Host that retains catalogue rows, loaded or not.
    /// Hiding is one decision per immutable retired Host identity, so a
    /// catalogue growing past the page window needs no further reload.
    func hideRetiredEndedSessions() async {
        hiddenRetiredSessionProblem = nil
        let pending = clearableRetiredHosts
        guard !Task.isCancelled, !pending.isEmpty else { return }
        do {
            try commitPreferences { $0.hiddenRetiredHostIDs.formUnion(pending) }
        } catch {
            hiddenRetiredSessionProblem = Strings.hostHiddenSessionsSaveFailed
            return
        }
        reconcileHiddenRetiredSessions()
    }

    /// The minimal undo: clear every retired-Host marker so all retained
    /// records are presented again.
    func restoreHiddenRetiredSessions() {
        guard !preferences.hiddenRetiredHostIDs.isEmpty else { return }
        do {
            try commitPreferences { $0.hiddenRetiredHostIDs = [] }
        } catch {
            hiddenRetiredSessionProblem = Strings.hostHiddenSessionsSaveFailed
            return
        }
        hiddenRetiredSessionProblem = nil
        reconcileHiddenRetiredSessions()
    }

    /// Keeps the selected route, detail, focus targets and keyboard surface on
    /// visible sessions after a hide or restore. Presentation
    /// rows for hidden history are withdrawn, and restored rows are registered
    /// here because publication skipped them while hidden.
    private func reconcileHiddenRetiredSessions() {
        withdrawHiddenPresentations()
        publishRestoredPresentations()
        reconcileHiddenRetiredRoute()
        if let target = recoveryTarget, isHiddenRetiredSession(target) { recoveryTarget = nil }
        if restorePrompt && recoveryCandidates.isEmpty { restorePrompt = false }
        if let id = renameTarget, session(id) == nil { renameTarget = nil }
        if let target = endTarget, target.disposition == .end, session(target.session) == nil {
            // A reviewed End and Forget remains bound to its owner/route even if
            // the current history page no longer contains the session.
            endTarget = nil
        }
        if let id = takeControlTarget, session(id) == nil { takeControlTarget = nil }
        reconcileRepositoryReviewSelection()
        reconcileQuickSwitchHighlight()
        reconcileOpenCodeTabsPresentation()
        reconcileOpenCodeTabIntent()
        notifier.setBadge(sessionsNeedingYou.count)
        markShownSessionRead()
    }

    private func withdrawHiddenPresentations() {
        for session in sessions where isHiddenRetiredSession(session) {
            store.remove(session.id)
        }
    }

    private func publishRestoredPresentations() {
        let now = Date()
        for session in sessions where !isHiddenRetiredSession(session) && store.entries[session.id] == nil {
            store.register(session, workspaces: preferences.workspaces)
            store.observe(session, previous: nil, at: now)
        }
    }

    private func reconcileHiddenRetiredRoute() {
        guard case .session(let id) = route,
              let session = sessions.first(where: { $0.id == id }),
              isHiddenRetiredSession(session) else { return }
        if let recordID = session.recordID,
           let replacement = sessions.first(where: {
               $0.id != id && $0.recordID == recordID && !isHiddenRetiredSession($0)
           }) {
            route = .session(replacement.id)
        } else {
            route = .home
        }
    }

    func displayName(_ session: TerminalSession) -> String {
        if let custom = store.entries[session.id]?.customName { return custom }
        if let claude = session.claudeCodeDisplayTitle { return claude }
        let title = AttentionText.sanitize(session.title)
        return title.isEmpty ? session.harness.displayName : title
    }

    func groupTitle(_ key: GroupKey) -> String {
        switch key {
        case .repository(let common):
            let known = store.entries.values.lazy.compactMap(\.repository)
                .first { $0.commonDirectory.standardizedFileURL.path == common }?.displayName
            return known ?? URL(fileURLWithPath: common).deletingLastPathComponent().lastPathComponent
        case .directory(let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return name.isEmpty ? "/" : name
        case .workspace(let id):
            return preferences.workspaces.first { $0.id == id }?.name ?? Strings.workspace
        }
    }

    func branch(_ id: TerminalSessionID) -> String? {
        switch store.entries[id]?.head {
        case .branch(let name): name
        case .detached(let hash): hash
        case nil: nil
        }
    }

    /// Picks up changes to the system Terminal profile, for example when MuxHaven becomes active.
    func refreshTerminalProfile() async {
        let profile = TerminalProfile.current(preferences.appearance)
        guard profile != terminalProfile else { return }
        terminalProfile = profile
        await host.setAppearance(profile.appearance)
    }

    /// Saves the theme, then sends the resulting terminal colors to the Host like a Terminal
    /// profile change. Colors a program set remain the Host's to keep.
    func setAppearanceTheme(_ theme: AppearanceTheme) async {
        updatePreferences { $0.appearance = theme }
        applyAppearance?(theme)
        await refreshTerminalProfile()
    }

    // MARK: Actions

    /// Where a new shell starts: the current session's launch directory on its page, otherwise
    /// the last used directory, otherwise the home directory.
    var suggestedDirectory: URL {
        if case .session(let id) = route, let current = session(id) {
            return URL(fileURLWithPath: current.workingDirectory)
        }
        return preferences.lastLaunchDirectory.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    func newShell() async {
        guard !quickSwitchOwnsFocus else { return }
        await launchShell(in: suggestedDirectory)
    }

    /// Asks for a folder, then starts a shell there; its group follows from that folder.
    func newShellInFolder(
        chooseDirectory: @MainActor (URL) async -> URL? = { await FolderPicker.chooseDirectory(startingAt: $0) },
        currentFocus: @MainActor (AppModel) -> LocalWorkspaceFocus = LocalWorkspaceFocus.current(for:)
    ) async {
        guard currentFocus(self).isFocused,
              let directory = await chooseDirectory(suggestedDirectory),
              currentFocus(self).isFocused else { return }
        await launchShell(in: directory)
    }

    func open(_ id: TerminalSessionID) {
        guard let member = session(id) else { return }
        openAttention(id)
        if quickSwitchOwnsFocus { markShownSessionRead(committingNavigation: true) }
        rememberSessionSelection(member)
    }

    func rememberSessionSelection(_ member: TerminalSession) {
        let previous = preferences.recentSessionRecords
        preferences.recentSessionRecords = [sessionOrderIdentity(member)] + previous
        if preferences.recentSessionRecords != previous {
            do { try preferencesStore?.save(preferences); quickSwitchPersistenceWarning = nil }
            catch { quickSwitchPersistenceWarning = Strings.quickSwitchRecencySaveFailed }
        }
    }

    func goHome() {
        route = .home
    }

    func showSettings() {
        showWindow?()
        route = .settings
    }

    func refreshBackgroundHost() async -> String {
        guard !updatingBackgroundHost else { return Strings.hostUpdating }
        updatingBackgroundHost = true
        let remote = host as? RemoteTerminalHost
        await remote?.setMaintenance(true)
        let message: String
        do {
            try await BackgroundHostService.refresh()
            message = Strings.hostUpdated
        } catch { message = Strings.hostUpdateFailed + " " + error.localizedDescription }
        await remote?.setMaintenance(false)
        updatingBackgroundHost = false
        return message
    }

    func endSession(_ id: TerminalSessionID) async {
        do { try await host.terminate(id) } catch { launchError = Strings.operationFailed }
    }

    /// Only an owner-known original PTY with the advertised capability is
    /// offered this action. An unknown owner never falls back to another route.
    func canOfferEndAndForget(_ session: TerminalSession) -> Bool {
        session.process.isLive && session.surface != .conversation
            && catalogue.endAndForgetCandidates.contains(session.id)
    }

    /// Captures the exact reviewed route and the current display name when the
    /// confirmation opens. The destructive dispatch uses these captured values.
    func reviewEndAndForget(_ id: TerminalSessionID) async {
        guard endTarget == nil, let session = session(id), canOfferEndAndForget(session) else { return }
        let name = displayName(session)
        do {
            guard let review = try await host.reviewEndAndForget(id) else { return }
            guard endTarget == nil else { return }
            endTarget = EndRequest(session: id, displayName: name,
                                   disposition: .endAndForget(review))
        } catch { launchError = Strings.operationFailed }
    }

    func endSessionAndForget(_ review: HostEndAndForgetReview) async {
        do {
            try await host.endAndForget(review)
        } catch TerminalHostError.endAndForget(.endedNotCleared) {
            launchError = Strings.endAndForgetEndedNotCleared
        } catch {
            launchError = Strings.operationFailed
        }
    }

    func forget(_ id: TerminalSessionID) async {
        do { try await host.forget(id) } catch { launchError = Strings.operationFailed }
    }

    /// Ends every live session, waiting at most `timeout` for them to exit.
    func endAll(timeout: Duration) async {
        let host = self.host
        let live = sessions.filter { $0.process.isLive }.map(\.id)
        let deadline = ContinuousClock.now + timeout
        for id in live { try? await host.terminate(id) }
        while ContinuousClock.now < deadline {
            if await !host.sessions().contains(where: { $0.process.isLive }) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func launchShell(in directory: URL) async {
        let spec = TerminalLaunchSpec.loginShell(workingDirectory: directory.path)
        do {
            adopt(try await host.create(spec), launchedIn: directory.path)
        } catch {
            if case TerminalHostError.launchFailed(let reason) = error { launchError = OpenCodeLaunchIssue(rawValue: reason).map(Strings.openCodeLaunchIssue) ?? reason }
            else { launchError = Strings.cantStart(spec.executable) }
        }
    }

    /// Shows a session the Host just created, before its catalogue update arrives, and
    /// remembers where it was launched. `agentManaged` marks a main this window asked
    /// the Host's orchestration path to create; its family classification waits for a
    /// snapshot. Every other create is an ordinary terminal, which that path never owns.
    func adopt(_ created: TerminalSession, launchedIn directory: String, workspace: UUID? = nil,
               agentManaged: Bool = false) {
        store.register(created, workspaces: preferences.workspaces)
        if !sessions.contains(where: { $0.id == created.id }) { catalogue.sessions.append(created) }
        if let workspace, preferences.workspaces.contains(where: { $0.id == workspace }) {
            move([created.id], to: .workspace(workspace))
        }
        updatePreferences { preferences in
            preferences.recentDirectories.insert(directory, at: 0)
            preferences.lastLaunchDirectory = directory
        }
        open(created.id)
        if !agentManaged { noteOrdinarySessionAdopted(created.id) }
    }

    func apply(_ snapshot: [TerminalSession], retired: RetiredSessionProjection = .empty) {
        applyCatalogue(SessionCatalogue(sessions: snapshot, retired: retired))
    }

    func applyCatalogue(_ update: SessionCatalogue?) {
        guard !Task.isCancelled, let update else { return }
        if let current = catalogue.revision {
            guard let next = update.revision, next > current else { return }
        }
        // Hiding is decided before publication: a hidden retired row never
        // registers a presentation, observes a transition, or announces one.
        let publishable = update.sessions.filter { !isHiddenRetiredSession($0, retired: update.retired) }
        let known = Set(publishable.map(\.id))
        let previous = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let baselines = Dictionary(uniqueKeysWithValues: publishable.compactMap { session in
            attentionPredecessor(for: session, in: previous).map { (session.id, $0) }
        })
        let now = Date()
        for session in publishable {
            // A surface replacement keeps the same durable record but a new terminal
            // lifetime. Carry the app-side read/name/pin presentation across before
            // registering the new ID, never replaying a notification for it.
            if let record = session.recordID,
               let old = previous.values.first(where: { $0.id != session.id && $0.recordID == record }),
               !known.contains(old.id) {
                store.migrate(from: old.id, to: session.id, session: session)
            }
            store.register(session, workspaces: preferences.workspaces)
            store.observe(session, previous: baselines[session.id], at: now)
            if session.metadata != nil, session.metadata?.group == nil, session.retentionWarning == nil,
               let group = store.entries[session.id]?.group {
                enqueueMetadata(session.id, .initializeGroup(group))
            }
        }
        for id in store.entries.keys where !known.contains(id) { store.remove(id) }
        for id in previous.keys where !known.contains(id) {
            terminalRuntimeInfo.removeValue(forKey: id)
            terminalRuntimeInfoRequests.removeValue(forKey: id)
            readOnlySessions.remove(id)
            openCodeTabsAttachments.removeValue(forKey: id)
            openCodeTabsControlGrants.removeValue(forKey: id)
            openCodeTabsRendered.removeValue(forKey: id)
            openCodeTabsAcknowledged.removeValue(forKey: id)
            openCodeTabsReadinessTokens.removeValue(forKey: id)
            openCodeTabsReadinessTasks.removeValue(forKey: id)?.cancel()
            controlGenerations.removeValue(forKey: id)
        }
        catalogue = update
        rememberProjectOrder()
        if case .session(let id) = route, !known.contains(id) {
            if let record = previous[id]?.recordID, let replacement = publishable.first(where: { $0.recordID == record }) {
                route = .session(replacement.id)
            } else { route = .home }
        }
        if let target = recoveryTarget, isHiddenRetiredSession(target) { recoveryTarget = nil }
        if restorePrompt && recoveryCandidates.isEmpty { restorePrompt = false }
        // A surface replacement keeps the durable record but changes the terminal
        // lifetime. Retain its conversation drafts across that confirmed identity
        // change; an unrelated record is never a destination.
        for old in previous.values where !known.contains(old.id) {
            guard let recordID = old.recordID,
                  let replacement = publishable.first(where: {
                      $0.recordID == recordID && $0.id != old.id
                  }) else { continue }
            migrateConversationDrafts(from: old.id, to: replacement.id, recordID: recordID)
        }
        reconcileConversationModels()
        reconcileRepositoryReviewSelection()
        reconcileQuickSwitchHighlight()
        reconcileOpenCodeTabsPresentation()
        reconcileOpenCodeTabIntent()
        markShownSessionRead()
        announce(publishable, previous: baselines)
        reconcileAgentApprovalNavigation()
        agentCatalogueChanged()
    }
}

extension HarnessKind {
    var displayName: String {
        switch self {
        case .shell: "Shell"
        case .opencode: "OpenCode"
        case .claudeCode: "Claude Code"
        case .codexCLI: "Codex"
        }
    }
}
#endif
