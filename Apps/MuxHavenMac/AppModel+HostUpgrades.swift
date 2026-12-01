#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

/// The narrow facade capabilities the settings and upgrade UI needs. It is not
/// a replacement terminal boundary: every terminal operation still goes through
/// `TerminalHost`, and only the composed managed facade answers these.
protocol HostRuntimeSummariesProviding: Sendable {
    func runtimeSummaries() async -> [HostRuntimeSummary]
    func newWorkProblem() async -> String?
    func acceptSelectedRuntimeForNewWork() async
    func sessionCatalogue() async -> SessionCatalogue?
    /// Use the committed managed catalogue, or the matching legacy stream rows.
    /// A settings refresh has no legacy rows to publish.
    func sessionCatalogue(forUpdate rows: [TerminalSession]?) async -> SessionCatalogue?
    /// Gate new work after a candidate could not be activated, until the user
    /// explicitly chooses the retained selected runtime.
    func blockNewWorkForHostCandidate(_ reason: String) async
}

extension MultiplexedTerminalHost: HostRuntimeSummariesProviding {
    func sessionCatalogue(forUpdate rows: [TerminalSession]?) -> SessionCatalogue? {
        latestSessionCatalogue()
    }
}

enum HostUpgradeUnsupportedReason: Equatable, Sendable {
    case conversationUnavailable
    case openCodeTargetUnavailable
    case claudeTargetUnavailable
    case hostNotDraining
    case retainedHistory
    case capabilityMissing
    case demo

    var message: String {
        switch self {
        case .conversationUnavailable: Strings.hostUpgradeConversationUnavailable
        case .openCodeTargetUnavailable: Strings.hostUpgradeOpenCodeTargetUnavailable
        case .claudeTargetUnavailable: Strings.hostUpgradeClaudeTargetUnavailable
        case .hostNotDraining: Strings.hostUpgradeHostNotDraining
        case .retainedHistory: Strings.hostUpgradeRetainedHistory
        case .capabilityMissing: Strings.hostUpgradeCapabilityMissing
        case .demo: Strings.hostUpgradeDemoUnavailable
        }
    }
}

struct HostUpgradeSource: Equatable, Sendable {
    let session: TerminalSession
    let displayName: String
    let info: HostRuntimeInfo?
}

extension TerminalSession {
    /// Activity/attention refreshes do not change the reviewed execution context.
    func matchesHostReviewContext(_ current: TerminalSession?) -> Bool {
        guard let current else { return false }
        return current.id == id && current.recordID == recordID
            && current.surface == surface && current.process.isLive == process.isLive
            && current.harness == harness && current.recoveryHarness == recoveryHarness
            && current.workingDirectory == workingDirectory
            && current.openCodeResume == openCodeResume
            && current.openCodeConfiguration == openCodeConfiguration
            && current.openCodeConversationTabs == openCodeConversationTabs
            && current.openCodeConversationSelected == openCodeConversationSelected
    }
}

extension HostUpgradePlan {
    /// The late review/confirmation still names the exact reviewed route and
    /// terminal. A live attempt must also execute in the generation the route
    /// recorded; an ended attempt keeps that original allocation generation
    /// even after the same Host restarts. Its historical generation is proved
    /// by the owner's durable ended evidence, never by the current GUI probe.
    func matchesCurrentSource(_ current: TerminalSession, owner: HostRuntimeInfo) -> Bool {
        guard route.recordID == current.recordID,
              route.current.terminalID == current.id,
              route.current.host.hostID == owner.hostID else {
            return false
        }
        return !current.process.isLive || route.current.host.generation == owner.generation
    }
}

struct HostUpgradeReviewPresentation: Identifiable, Equatable, Sendable {
    let plan: HostUpgradePlan
    let source: HostUpgradeSource
    let target: HostRuntimeSummary?

    var id: UUID { plan.id }
}

struct HostUpgradeUnsupportedPresentation: Identifiable, Equatable, Sendable {
    let id = UUID()
    let source: HostUpgradeSource
    let reason: HostUpgradeUnsupportedReason
    let alternatives: [HostRestoration]
}

enum HostUpgradePresentation: Identifiable, Equatable, Sendable {
    case review(HostUpgradeReviewPresentation)
    case unsupported(HostUpgradeUnsupportedPresentation)

    var id: UUID {
        switch self {
        case .review(let review): review.id
        case .unsupported(let unsupported): unsupported.id
        }
    }
}

struct HostUpgradeProgress: Equatable, Sendable {
    let operationID: UUID
    let phase: HostUpgradePhase
    let issue: HostLifecycleIssue?

    var canRetry: Bool { phase == .failed }
    var canCancel: Bool { phase == .prepared }
    /// A retained operation whose durable intent is already accepted, including
    /// a reservation made after GUI loss but before its first advance. Continue
    /// re-reads status and may resume the exact plan once; it is never invoked
    /// automatically from model construction, refresh or review.
    var canContinue: Bool {
        switch phase {
        case .prepared, .endingSource, .sourceEnded, .authorizedRecovery: true
        default: false
        }
    }
    /// A retained target phase whose spawn may already have happened. Check is
    /// the same explicit status-first action; the coordinator remains the
    /// authority that refuses a blind second spawn.
    var canCheck: Bool {
        switch phase {
        case .importingTarget, .startingTarget: true
        default: false
        }
    }
    var canResume: Bool { canContinue || canCheck }
}

/// One informational result for a terminal. The lifetime identifies the view
/// that may show it; feedback for terminal A is never drawn over terminal B.
struct HostUpgradeNotice: Identifiable, Equatable, Sendable {
    let id: UUID
    let terminalID: TerminalSessionID
    let text: String

    init(id: UUID = UUID(), terminalID: TerminalSessionID, text: String) {
        self.id = id
        self.terminalID = terminalID
        self.text = text
    }
}

/// Read-only diagnostics for one retained upgrade reservation. Only a
/// `.prepared` row is provably before any source end or replacement; every
/// later or uncertain phase stays fenced for reconciliation.
struct HostRetainedUpgrade: Identifiable, Equatable, Sendable {
    let operationID: UUID
    let recordID: SessionRecordID
    let terminalID: TerminalSessionID
    let phase: HostUpgradePhase
    let issue: HostLifecycleIssue?

    var id: UUID { operationID }
    var canRelease: Bool { phase == .prepared }
}

enum HostAdoptionPresentation: Equatable, Sendable {
    case unavailable
    case legacyWaiting(namespace: String, socket: URL, catalogue: URL)
    case pending
    case adopted
    case blocked(HostLifecycleIssue)
}

struct HostRuntimeSettingsPresentation: Equatable {
    let selected: HostRuntimeSummary?
    let active: [HostRuntimeSummary]
    let draining: [HostRuntimeSummary]
    let retiring: [HostRuntimeSummary]
    let retired: [HostRuntimeSummary]
    let candidates: [HostRuntimeSummary]
    let adoption: HostAdoptionPresentation
    let newWorkProblem: String?
    let update: HostUpdateResult?
    let reconciliation: HostLifecycleReconciliation?

    var healthyOlderCount: Int {
        draining.filter { $0.problem == nil && $0.info != nil }.count
    }

    var lastCheckHealthy: Bool {
        guard let reconciliation else { return false }
        return reconciliation.issues.isEmpty && reconciliation.ownerIssues.isEmpty
            && deferredRetirements.isEmpty
            && reconciliation.update?.unresolved.isEmpty != false
    }

    var deferredRetirements: [(HostBuildKey, HostLifecycleIssue)] {
        (reconciliation?.retirements ?? []).compactMap {
            guard case .deferred(let key, let issue) = $0 else { return nil }
            return (key, issue)
        }
    }
}

extension AppModel {
    var hostRuntimeSettings: HostRuntimeSettingsPresentation {
        HostRuntimeSettingsPresentation(
            selected: hostRuntimes.first { $0.runtime.phase == .active },
            active: hostRuntimes.filter { $0.runtime.phase == .active },
            draining: hostRuntimes.filter { $0.runtime.phase == .draining },
            retiring: hostRuntimes.filter { $0.runtime.phase == .retiring },
            retired: hostRuntimes.filter { $0.runtime.phase == .retired },
            candidates: hostRuntimes.filter { $0.runtime.phase == .ready },
            adoption: hostAdoptionPresentation,
            newWorkProblem: hostNewWorkProblem,
            update: hostUpdateResult ?? hostReconciliationReport?.update,
            reconciliation: hostReconciliationReport)
    }

    var hostUpgradeReview: HostUpgradeReviewPresentation? {
        guard case .review(let review) = hostUpgradePresentation else { return nil }
        return review
    }

    var hostUpgradeAlternatives: [HostRestoration] {
        guard case .unsupported(let unsupported) = hostUpgradePresentation else { return [] }
        return unsupported.alternatives
    }

    /// The informational action is offered only for a live terminal whose
    /// owner is positively known to differ from the selected receiver, or for
    /// a live terminal positively identified as waiting on the legacy Host.
    /// A missing summary or unknown owner is not old-Host evidence.
    func canOfferHostUpgrade(_ session: TerminalSession) -> Bool {
        guard !isDemo, hostUpgrades != nil, session.recordID != nil else { return false }
        guard let current = self.session(session.id),
              current.recordID == session.recordID, current.process.isLive else {
            return false
        }
        if case .legacyWaiting = hostAdoptionPresentation { return true }
        guard let owner = terminalRuntimeInfo[session.id],
              let receiver = hostRuntimeInfo,
              let ownerHost = owner.hostID,
              let receiverHost = receiver.hostID else {
            return false
        }
        return ownerHost != receiverHost
    }

    /// Read-only owner and selection refresh for the informational action. It
    /// does not activate, start, stop or write any Host; Settings still owns
    /// the first candidate-activation attempt in `refreshHostRuntimes`.
    func refreshHostSelectionView() async {
        if let provider = host as? any HostRuntimeSummariesProviding {
            hostRuntimes = await provider.runtimeSummaries()
        }
        if let hostLifecycle {
            hostAdoptionPresentation = Self.adoption(await hostLifecycle.hostSelection())
        }
    }

    func refreshHostRuntimes() async {
        if !hostCandidateActivationAttempted, let hostLifecycle {
            hostCandidateActivationAttempted = true
            await recordCandidateActivation(await hostLifecycle.activateBundledCandidate())
        }
        await refreshHostSelectionView()
        if let provider = host as? any HostRuntimeSummariesProviding {
            hostNewWorkProblem = await provider.newWorkProblem()
        } else {
            hostRuntimes = []
            hostNewWorkProblem = nil
        }
        if let hostLifecycle {
            hostReconciliationReport = await hostLifecycle.lastReconciliation()
        } else {
            hostAdoptionPresentation = .unavailable
        }
        if let provider = host as? any HostRuntimeSummariesProviding {
            applyCatalogue(await provider.sessionCatalogue(forUpdate: nil))
        }
    }

    func acceptSelectedHostForNewWork() async {
        guard let provider = host as? any HostRuntimeSummariesProviding else { return }
        await provider.acceptSelectedRuntimeForNewWork()
        await refreshHostRuntimes()
    }

    /// Explicit user selection of the bundled candidate for new terminals.
    func activateCurrentHostCandidate() async {
        guard let hostLifecycle else { return }
        hostCandidateActivationAttempted = true
        let activation = await hostLifecycle.activateBundledCandidate(explicit: true)
        await recordCandidateActivation(activation)
        if case .current = activation, let provider = host as? any HostRuntimeSummariesProviding {
            await provider.acceptSelectedRuntimeForNewWork()
        } else if case .activated = activation,
                  let provider = host as? any HostRuntimeSummariesProviding {
            await provider.acceptSelectedRuntimeForNewWork()
        }
        await refreshHostRuntimes()
    }

    /// The explicit first-adoption action. It performs the design §8 safe stop:
    /// idle-stop RPC, confirmed process/lock exit, owned source lock, bundle
    /// validation, service unregistration, then the existing adoption
    /// transaction. It never ends terminals or force-stops a Host.
    func adoptLegacyHost() async {
        guard let hostLifecycle, !hostAdoptionInProgress else { return }
        hostAdoptionInProgress = true
        defer { hostAdoptionInProgress = false }
        hostAdoptionProblem = nil
        do {
            _ = try await hostLifecycle.adoptLegacyHostSafely()
            hostCandidateActivationAttempted = false
            await refreshHostRuntimes()
            await refreshSessionCatalogue()
        } catch {
            await refreshHostRuntimes()
            if case TerminalHostError.stillRunning = error {
                hostAdoptionProblem = hostAdoptionPresentation == .pending
                    ? Strings.hostAdoptionTargetBusy : Strings.hostLegacyHostStillRunning
            } else {
                hostAdoptionProblem = Self.issue(from: error).map(Strings.hostLifecycleIssue)
                    ?? Strings.hostUpgradeFailed
            }
        }
    }

    private func recordCandidateActivation(_ activation: HostCandidateActivation) async {
        switch activation {
        case .skipped, .current, .activated:
            return
        case .approvalRequired:
            guard let provider = host as? any HostRuntimeSummariesProviding else { return }
            await provider.blockNewWorkForHostCandidate(Strings.hostCandidateApproval)
        case .failed(_, let issue):
            guard let provider = host as? any HostRuntimeSummariesProviding else { return }
            await provider.blockNewWorkForHostCandidate(Strings.hostLifecycleIssue(issue))
        }
    }

    func refreshRuntimeInfo(for terminal: TerminalSessionID) async {
        await refreshTerminalRuntimeInfo(for: terminal)
    }

    func sessionHostStatusLimitation(_ session: TerminalSession) -> String? {
        guard !isDemo else { return nil }
        guard let info = terminalRuntimeInfo[session.id] else {
            return Strings.hostLifecycleIssue(.unavailable)
        }
        return Strings.hostStatusDetailLimitation(statusRevision: info.buildIdentity?.statusRevision)
    }

    /// Recovery review can perform a history lookup, so refuse an unsupported
    /// native owner/receiver before that lookup as well as at the effect boundary.
    func preflightRecovery(_ terminal: TerminalSession) async throws {
        guard let record = terminal.recordID,
              let current = sessions.first(where: { $0.recordID == record }),
              current.id == terminal.id else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
        }
        guard !current.process.isLive else { throw TerminalHostError.stillRunning }
        if current.surface == .conversation {
            guard let owner = await refreshTerminalRuntimeInfo(for: current.id),
                  let receiver = await host.runtimeInfo() else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
            }
            guard owner.supportsSurfaceLifecycle, receiver.supportsSurfaceLifecycle else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
            }
        }
        try Task.checkCancellation()
        guard current.matchesHostReviewContext(session(current.id)) else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
        }
    }

    // MARK: - One terminal

    /// The production upgrade action is informational only. A live terminal
    /// stays on the exact Host that owns it; new terminals use the background
    /// service that can serve now. It deliberately does not prepare a review,
    /// reserve an operation, end the source, allocate a replacement or queue a
    /// restart. Ended or ambiguous rows are directed to the ordinary recovery
    /// action instead of being recreated here.
    /// The informational action is intentionally row-status first: an ended or
    /// vanished terminal never inherits "keeps running" merely because the
    /// selection still looks legacy. Only a positively eligible interrupted/quit
    /// row points at Recover; every other ended or unknown row is told that
    /// Upgrade will not recreate it.
    func explainHostUpgrade(_ terminal: TerminalSession) async {
        guard let current = session(terminal.id),
              current.recordID == terminal.recordID else {
            hostUpgradeNotice = HostUpgradeNotice(
                terminalID: terminal.id,
                text: Strings.hostUpgradeOwnershipUnknown)
            return
        }
        if isDemo {
            hostUpgradeNotice = HostUpgradeNotice(
                terminalID: current.id,
                text: Strings.hostUpgradeDemoUnavailable)
            return
        }
        guard current.process.isLive else {
            let eligible = recoveryCandidates.contains {
                $0.id == current.id && $0.recordID == current.recordID
            }
            hostUpgradeNotice = HostUpgradeNotice(
                terminalID: current.id,
                text: eligible ? Strings.hostUpgradeUseRecovery
                    : Strings.hostUpgradeEnded)
            return
        }
        // Refresh the same read-only selection Settings reads, so this result
        // never depends on the user having opened Settings first.
        await refreshHostSelectionView()
        if case .legacyWaiting = hostAdoptionPresentation {
            hostUpgradeNotice = HostUpgradeNotice(
                terminalID: current.id,
                text: Strings.hostUpgradeLegacyContinuesRunning)
        } else {
            hostUpgradeNotice = HostUpgradeNotice(
                terminalID: current.id,
                text: Strings.hostUpgradeContinuesRunning)
        }
    }

    /// Read every retained upgrade row for the loaded records without mutating
    /// the directory. A reservation that has no terminal session left is still
    /// shown by its durable record and terminal identity.
    func refreshHostUpgradeDiagnostics() async {
        let request = UUID()
        hostRetainedUpgradeRefresh = request
        hostRetainedUpgradeProblem = nil
        guard let hostUpgrades else {
            hostRetainedUpgrades = []
            return
        }
        var rows: [HostRetainedUpgrade] = []
        var seen: Set<UUID> = []
        for recordID in Set(sessions.compactMap(\.recordID)) {
            guard hostRetainedUpgradeRefresh == request else { return }
            do {
                guard let retained = try await hostUpgrades.retainedUpgrade(
                    recordID: recordID) else { continue }
                let status = retained.status
                // Committed and cancelled rows are finished outcomes already
                // represented by the catalogue; only retained work is listed.
                guard status.phase != .committed, status.phase != .cancelled,
                      seen.insert(status.id).inserted else { continue }
                rows.append(HostRetainedUpgrade(
                    operationID: status.id,
                    recordID: recordID,
                    terminalID: status.source.terminalID,
                    phase: status.phase,
                    issue: status.issue))
            } catch {
                guard hostRetainedUpgradeRefresh == request else { return }
                hostRetainedUpgradeProblem = Self.issue(from: error)
                    .map(Strings.hostLifecycleIssue) ?? Strings.hostUpgradeFailed
            }
        }
        guard hostRetainedUpgradeRefresh == request else { return }
        hostRetainedUpgrades = rows.sorted { $0.operationID.uuidString < $1.operationID.uuidString }
    }

    /// Release one retained reservation only through the existing pre-effect
    /// cancellation transaction. The caller cannot select a later phase, and a
    /// row that changed after the check is fenced by the same CAS in the
    /// directory. Nothing here ends, starts or reallocates a terminal.
    func releaseRetainedHostUpgrade(_ operationID: UUID) async {
        guard let hostUpgrades, !hostRetainedUpgradeReleaseInProgress,
              hostRetainedUpgrades.first(where: {
                  $0.operationID == operationID && $0.canRelease
              }) != nil else { return }
        hostRetainedUpgradeReleaseInProgress = true
        defer { hostRetainedUpgradeReleaseInProgress = false }
        hostRetainedUpgradeProblem = nil
        do {
            let status = try await hostUpgrades.cancel(operationID)
            await refreshHostUpgradeDiagnostics()
            if status.phase != .cancelled {
                hostRetainedUpgradeProblem = Strings.hostRetainedUpgradeNotPreEffect
            }
        } catch {
            await refreshHostUpgradeDiagnostics()
            hostRetainedUpgradeProblem = Self.issue(from: error)
                .map(Strings.hostLifecycleIssue) ?? Strings.hostUpgradeFailed
        }
    }

    func reviewHostUpgrade(_ terminal: TerminalSession) async {
        await reviewHostUpgrade(terminal, restoration: nil)
    }

    /// Prepare an exact review without ending or spawning anything. `restoration`
    /// is supplied only after the user explicitly chooses a supported alternative.
    func reviewHostUpgrade(_ terminal: TerminalSession,
                           restoration explicit: HostRestoration?) async {
        hostUpgradePresentation = nil
        hostUpgradeProblem = nil
        hostUpgradeProgress = nil
        guard !isDemo else {
            presentUnsupported(terminal, reason: .demo, alternatives: [])
            return
        }
        guard let recordID = terminal.recordID else {
            hostUpgradeProblem = Strings.hostUpgradeSourceChanged
            return
        }
        await refreshHostRuntimes()
        // A retained durable operation is the authority after a closed sheet or
        // a new model/coordinator. Never mint a second UUID while it is pending,
        // failed or uncertain; a cancelled pre-effect plan has no authority.
        if let hostUpgrades {
            do {
                if let retained = try await hostUpgrades.retainedUpgrade(recordID: recordID) {
                    switch retained.status.phase {
                    case .cancelled, .committed:
                        // A cancelled pre-effect plan and a committed target are
                        // both terminal for this operation. A later active build
                        // may require a fresh review with a new UUID.
                        break
                    default:
                        let source = sessions.first {
                            $0.recordID == recordID
                                && $0.id == retained.plan.route.current.terminalID
                        } ?? (terminal.recordID == recordID
                              && terminal.id == retained.plan.route.current.terminalID ? terminal : nil)
                        guard let source else {
                            hostUpgradeProgress = HostUpgradeProgress(
                                operationID: retained.status.id,
                                phase: retained.status.phase,
                                issue: retained.status.issue)
                            hostUpgradeProblem = Strings.hostUpgradePendingReconciliation
                            return
                        }
                        let sourceInfo = await refreshTerminalRuntimeInfo(for: source.id)
                        hostUpgradePresentation = .review(HostUpgradeReviewPresentation(
                            plan: retained.plan,
                            source: HostUpgradeSource(
                                session: source,
                                displayName: displayName(source),
                                info: sourceInfo),
                            target: hostRuntimes.first {
                                $0.runtime.key == retained.plan.target
                            }))
                        hostUpgradeProgress = HostUpgradeProgress(
                            operationID: retained.status.id,
                            phase: retained.status.phase,
                            issue: retained.status.issue)
                        if let issue = retained.status.issue {
                            hostUpgradeProblem = Strings.hostLifecycleIssue(issue)
                        } else if retained.status.phase != .prepared {
                            hostUpgradeProblem = Strings.hostUpgradePendingReconciliation
                        }
                        return
                    }
                }
            } catch {
                hostUpgradeProblem = Self.issue(from: error).map(Strings.hostLifecycleIssue)
                    ?? Strings.hostUpgradeFailed
                return
            }
        }
        guard let info = await refreshTerminalRuntimeInfo(for: terminal.id) else {
            hostUpgradeProblem = Strings.hostLifecycleIssue(.unavailable)
            return
        }
        guard terminal.matchesHostReviewContext(session(terminal.id)) else {
            hostUpgradeProblem = Strings.hostUpgradeSourceChanged
            return
        }
        guard info.supportsRecordTransfer else {
            hostUpgradeProblem = Strings.hostUpgradeCapabilityMissing
            return
        }
        if terminal.surface == .conversation, !info.supportsSurfaceLifecycle {
            hostUpgradeProblem = Strings.hostUpgradeSurfaceCapabilityMissing
            return
        }
        let needsNativeTarget: Bool
        switch explicit {
        case .openCodeConversation?: needsNativeTarget = true
        case nil: needsNativeTarget = terminal.surface == .conversation
        case .shell?, .openCode?, .freshHarness?, .claudeCode?: needsNativeTarget = false
        }
        if needsNativeTarget {
            guard let receiver = await host.runtimeInfo() else {
                hostUpgradeProblem = Strings.hostLifecycleIssue(.unavailable)
                return
            }
            guard receiver.supportsSurfaceLifecycle else {
                hostUpgradeProblem = Strings.hostUpgradeSurfaceTargetUnavailable
                return
            }
        }
        let harness = terminal.recoveryHarness ?? terminal.harness
        if explicit == nil, harness != .shell, harness != .opencode,
           !terminal.hasResumableClaudeConversation {
            presentUnsupported(terminal, reason: .conversationUnavailable,
                               alternatives: Self.alternatives(for: terminal, harness: harness))
            return
        }
        if explicit == nil, terminal.surface != .conversation, harness == .opencode,
           terminal.openCodeResume?.isValid != true {
            presentUnsupported(terminal, reason: .openCodeTargetUnavailable,
                               alternatives: Self.alternatives(for: terminal, harness: harness))
            return
        }
        if explicit == nil, terminal.hasResumableClaudeConversation {
            guard let receiver = await host.runtimeInfo() else {
                hostUpgradeProblem = Strings.hostLifecycleIssue(.unavailable)
                return
            }
            guard receiver.supportsClaudeRecovery else {
                presentUnsupported(terminal, reason: .claudeTargetUnavailable,
                                   alternatives: Self.alternatives(for: terminal, harness: harness))
                return
            }
        }
        if let summary = hostRuntimes.first(where: { $0.runtime.hostID == info.hostID }) {
            if summary.runtime.phase == .retired {
                hostUpgradeProblem = Strings.hostUpgradeRetainedHistory
                return
            }
            if terminal.process.isLive, summary.runtime.phase != .draining {
                hostUpgradeProblem = Strings.hostUpgradeHostNotDraining
                return
            }
        }
        guard let hostUpgrades else {
            hostUpgradeProblem = Strings.hostUpgradeUnavailable
            return
        }
        do {
            let selected = try Self.restorationForHostUpgrade(terminal, explicit: explicit)
            let plan = try await hostUpgrades.prepare(recordID: recordID,
                                                      restoration: selected)
            // Preparing a review suspends. Never present another lifetime as
            // the source of this user's action, even if its record stayed put.
            guard let current = session(terminal.id),
                  terminal.matchesHostReviewContext(current),
                  plan.matchesCurrentSource(current, owner: info) else {
                hostUpgradeProblem = Strings.hostUpgradeSourceChanged
                return
            }
            let target = hostRuntimes.first { $0.runtime.key == plan.target }
            hostUpgradePresentation = .review(HostUpgradeReviewPresentation(
                plan: plan,
                source: HostUpgradeSource(session: terminal,
                                          displayName: displayName(terminal),
                                          info: info),
                target: target))
        } catch {
            if let issue = Self.issue(from: error) {
                switch issue {
                case .unsupported:
                    presentUnsupported(terminal,
                                       reason: terminal.hasResumableClaudeConversation
                                           ? .claudeTargetUnavailable : .conversationUnavailable,
                                       alternatives: Self.alternatives(for: terminal,
                                                                       harness: harness))
                case .recoveryUnavailable:
                    presentUnsupported(terminal,
                                       reason: terminal.hasResumableClaudeConversation
                                           ? .claudeTargetUnavailable : .openCodeTargetUnavailable,
                                       alternatives: Self.alternatives(for: terminal,
                                                                       harness: harness))
                default:
                    hostUpgradeProblem = Strings.hostLifecycleIssue(issue)
                }
            } else {
                hostUpgradeProblem = Strings.hostUpgradeFailed
            }
        }
    }

    /// Revalidate the exact late UI source attempt and operation before any
    /// destructive coordinator call. A replacement attempt never inherits this
    /// review; the user must review the new current attempt.
    func confirmHostUpgrade(_ plan: HostUpgradePlan) async {
        guard !hostUpgradeInProgress else { return }
        guard let hostUpgrades else {
            hostUpgradeProblem = Strings.hostUpgradeUnavailable
            return
        }
        guard let review = hostUpgradeReview, review.plan == plan else {
            hostUpgradeProblem = Strings.hostUpgradeReviewChanged
            return
        }
        guard sessions.first(where: { $0.recordID == plan.route.recordID })?.id
                == plan.route.current.terminalID else {
            hostUpgradeProblem = Strings.hostUpgradeSourceChanged
            return
        }
        hostUpgradeInProgress = true
        defer { hostUpgradeInProgress = false }
        do {
            try await preflightUpgradeConfirmation(review)
            let status = try await hostUpgrades.execute(plan)
            await finishUpgrade(status, plan: plan)
        } catch {
            await recordUpgradeFailure(error, plan: plan)
        }
    }

    func cancelHostUpgrade() async {
        guard let review = hostUpgradeReview, let hostUpgrades else { return }
        guard hostUpgradeProgress != nil else {
            // The preflight review has no durable reservation or external
            // effect yet. Dismiss it locally; the source stays untouched.
            hostUpgradePresentation = nil
            hostUpgradeProblem = nil
            return
        }
        do {
            let status = try await hostUpgrades.cancel(review.plan.id)
            hostUpgradeProgress = HostUpgradeProgress(
                operationID: status.id, phase: status.phase, issue: status.issue)
            if status.phase == .cancelled {
                hostUpgradePresentation = nil
            } else if status.phase != .prepared {
                hostUpgradeProblem = status.issue.map(Strings.hostLifecycleIssue)
                    ?? Strings.hostUpgradePendingReconciliation
            }
        } catch {
            hostUpgradeProblem = Self.issue(from: error).map(Strings.hostLifecycleIssue)
                ?? Strings.hostUpgradeFailed
        }
    }

    /// Explicit user continuation for a retained failed or intermediate
    /// operation. Reopen/review/refresh never call this. The durable status is
    /// read first so a committed target finishes, a failed one uses the existing
    /// retry transition, and an already-admitted intermediate phase is resumed
    /// exactly once through the coordinator's idempotency guard.
    func retryHostUpgrade() async {
        guard !hostUpgradeInProgress, let review = hostUpgradeReview,
              let hostUpgrades, let progress = hostUpgradeProgress,
              progress.canRetry || progress.canResume else {
            hostUpgradeProblem = Strings.hostUpgradeRetryUnavailable
            return
        }
        hostUpgradeInProgress = true
        defer { hostUpgradeInProgress = false }
        do {
            // Read the durable status first. Another coordinator may have
            // committed this exact operation and published its replacement row
            // while this review stayed open; that committed target is finished
            // without another execute or a source-attempt false positive.
            let existing = try await hostUpgrades.status(review.plan.id)
            if existing.phase == .committed {
                await finishUpgrade(existing, plan: review.plan)
                return
            }
            // A visible replacement attempt is never the reviewed source. A
            // missing current row is left to the coordinator's owner-side
            // receipt/preflight because an acknowledged source end legitimately
            // has no source process. Apply this only before another execute.
            if let current = sessions.first(where: { $0.recordID == review.plan.route.recordID }),
               current.id != review.plan.route.current.terminalID {
                hostUpgradeProblem = Strings.hostUpgradeSourceChanged
                return
            }
            switch existing.phase {
            case .prepared, .failed, .endingSource, .sourceEnded,
                 .authorizedRecovery, .importingTarget, .startingTarget:
                if existing.phase == .prepared {
                    try await preflightUpgradeConfirmation(review)
                }
                let status = try await hostUpgrades.execute(review.plan)
                await finishUpgrade(status, plan: review.plan)
            default:
                hostUpgradeProblem = Strings.hostUpgradePendingReconciliation
            }
        } catch {
            await recordUpgradeFailure(error, plan: review.plan)
        }
    }

    func dismissHostUpgrade() {
        hostUpgradePresentation = nil
        hostUpgradeProblem = nil
    }

    // MARK: - Helpers

    private func preflightUpgradeConfirmation(_ review: HostUpgradeReviewPresentation) async throws {
        guard let current = session(review.plan.route.current.terminalID),
              review.source.session.matchesHostReviewContext(current) else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
        }
        guard let owner = await refreshTerminalRuntimeInfo(for: current.id) else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
        }
        guard review.source.session.matchesHostReviewContext(session(current.id)),
              review.plan.matchesCurrentSource(current, owner: owner) else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
        }
        guard owner.supportsRecordTransfer,
              current.surface != .conversation || owner.supportsSurfaceLifecycle else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        if case .openCodeConversation = review.plan.context.restoration {
            guard let receiver = await host.runtimeInfo(),
                  let key = receiver.buildIdentity?.hostBuild?.key else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
            }
            guard key == review.plan.target else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
            guard receiver.supportsSurfaceLifecycle else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
            }
            guard review.source.session.matchesHostReviewContext(session(current.id)) else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.staleReview.rawValue)
            }
        }
        // The coordinator revalidates the actual target (including its current
        // generation and restoration support) before admitting source End.
    }

    private func finishUpgrade(_ status: HostUpgradeStatus,
                               plan _: HostUpgradePlan) async {
        await refreshSessionCatalogue()
        if status.phase == .committed, let target = status.target,
           sessions.contains(where: { $0.id == target.terminalID }) {
            open(target.terminalID)
        }
        hostUpgradeProgress = HostUpgradeProgress(
            operationID: status.id, phase: status.phase, issue: status.issue)
        if status.phase == .committed {
            hostUpgradePresentation = nil
            hostUpgradeProblem = status.issue.map(Strings.hostLifecycleIssue)
        } else {
            hostUpgradeProblem = status.issue.map(Strings.hostLifecycleIssue)
                ?? Strings.hostUpgradePendingReconciliation
        }
    }

    private func recordUpgradeFailure(_ error: any Error,
                                      plan: HostUpgradePlan) async {
        let issue = Self.issue(from: error)
        if let hostUpgrades, let status = try? await hostUpgrades.status(plan.id) {
            hostUpgradeProgress = HostUpgradeProgress(
                operationID: status.id, phase: status.phase, issue: status.issue ?? issue)
        } else {
            hostUpgradeProgress = HostUpgradeProgress(
                operationID: plan.id, phase: .failed,
                issue: issue ?? .targetOutcomeUnknown)
        }
        hostUpgradeProblem = if let issue = hostUpgradeProgress?.issue {
            Strings.hostLifecycleIssue(issue)
        } else {
            Strings.hostUpgradeFailed
        }
    }

    private func presentUnsupported(_ terminal: TerminalSession,
                                    reason: HostUpgradeUnsupportedReason,
                                    alternatives: [HostRestoration]) {
        let info = terminalRuntimeInfo[terminal.id]
        hostUpgradePresentation = .unsupported(HostUpgradeUnsupportedPresentation(
            source: HostUpgradeSource(session: terminal,
                                      displayName: displayName(terminal),
                                      info: info),
            reason: reason,
            alternatives: alternatives))
        hostUpgradeProblem = reason.message
    }

    private static func alternatives(for terminal: TerminalSession,
                                     harness: HarnessKind) -> [HostRestoration] {
        var values: [HostRestoration] = []
        if harness == .opencode {
            values.append(.freshHarness(.opencode, directory: terminal.workingDirectory,
                                        configuration: terminal.openCodeConfiguration))
        } else if harness != .shell {
            values.append(.freshHarness(harness, directory: terminal.workingDirectory,
                                        configuration: nil))
        }
        values.append(.shell(directory: terminal.workingDirectory))
        return values
    }

    static func restorationForHostUpgrade(_ terminal: TerminalSession,
                                         explicit: HostRestoration?) throws -> HostRestoration? {
        if let explicit { return explicit }
        // Only the owner has validated launch/storage context for Home or an
        // unselected native tab. Do not invent a HarnessSessionID from a record.
        if terminal.surface == .conversation { return nil }
        return try defaultRestoration(for: terminal, harness: terminal.recoveryHarness ?? terminal.harness)
    }

    private static func defaultRestoration(for terminal: TerminalSession,
                                           harness: HarnessKind) throws -> HostRestoration {
        switch harness {
        case .shell:
            return .shell(directory: terminal.workingDirectory)
        case .opencode:
            guard var resume = terminal.openCodeResume, resume.isValid else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.recoveryUnavailable.rawValue)
            }
            resume.launch.bridgeID = nil
            if resume.configuration == nil {
                resume.configuration = terminal.openCodeConfiguration
            }
            return .openCode(resume)
        case .claudeCode:
            guard let session = terminal.claudeCodeSession, session.hasResumableIdentity else {
                throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
            }
            return .claudeCode(session, directory: terminal.workingDirectory)
        case .codexCLI:
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
    }

    private static func adoption(_ selection: HostLifecycleSelection) -> HostAdoptionPresentation {
        switch selection {
        case .legacy(let paths, let catalogue):
            return .legacyWaiting(namespace: paths.namespace, socket: paths.socket,
                                  catalogue: catalogue)
        case .adoptionPending:
            return .pending
        case .managedBootstrap:
            // Verified first bootstrap without a committed owner yet.
            return .pending
        case .managed:
            return .adopted
        case .blocked(let issue):
            return .blocked(issue)
        }
    }

    private static func issue(from error: any Error) -> HostLifecycleIssue? {
        if let issue = error as? HostLifecycleIssue { return issue }
        if let error = error as? TerminalHostError, error == .notRunning {
            return .unavailable
        }
        guard case .launchFailed(let raw) = error as? TerminalHostError else {
            return nil
        }
        return HostLifecycleIssue(rawValue: raw)
    }
}
#endif
