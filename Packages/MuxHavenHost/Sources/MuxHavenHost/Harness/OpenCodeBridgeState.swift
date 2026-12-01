import Foundation
import MuxHavenCore

/// One launch-scoped authority. Validate the complete report before advancing any cursor.
struct OpenCodeBridgeState: Sendable {
    private struct RequestIdentity: Hashable {
        let kind: String, owner: String, id: String
        init(_ request: OpenCodeBridgeSnapshot.Request) {
            kind = request.kind == "question" ? "form" : request.kind
            owner = request.sessionID; id = request.id
        }
    }
    struct Rejection: Error { let reason: StatusEvidence.Reason }
    let launchID: UUID
    let profile: OpenCodeLaunchProfile
    private var tabsNegotiated = false
    private var tabState: OpenCodeTabState
    var nativeTabs: OpenCodeNativeTabsState? { tabState.nativeTabs }
    var attention: OpenCodeAttentionState? { tabState.attention }
    private let providerVersion: String?
    private(set) var rootSession: HarnessSessionID?
    private var sequence: UInt64 = 0
    private var selection: UInt64 = 0
    private var selected: String?
    private var outcomeID: String?
    private var showingOutcome = false
    private var recordedOutcomeID: String?
    private var observedTurnID: String?
    private var observedTurnStart: Date?
    private var hasCompleteSnapshot = false
    private var requiresResynchronization = false

    init(launchID: UUID, profile: OpenCodeLaunchProfile = .v1, providerVersion: String? = nil) {
        self.tabState = OpenCodeTabState(bridgeID: launchID)
        self.launchID = launchID; self.profile = profile
        self.providerVersion = profile.isV2 ? providerVersion ?? "2.1.4" : nil
    }

    mutating func setTabControlAvailable(_ available: Bool) {
        guard OpenCodeLaunchProfile.supportsNativeTabs(in: providerVersion), profile.isV2 else { return }
        if available { tabsNegotiated = true }
        tabState.setControlAvailable(available)
    }

    mutating func setTabPresentation(_ mode: OpenCodeTabPresentationMode) { tabState.setPresentation(mode) }

    /// Host-internal history handoff: seed the same result identity the previous surface
    /// observed so its replay cannot become a new completion. An already-recorded
    /// distinct replacement outcome is never overwritten; current badge display is unchanged.
    mutating func adoptOutcome(_ id: String?) {
        guard let id else { return }
        if let recorded = recordedOutcomeID {
            if recorded == id {
                outcomeID = id
            }
            return
        }
        recordedOutcomeID = id
        outcomeID = id
    }

    mutating func monitoringGap() {
        tabState.monitoringGap()
        if hasCompleteSnapshot { requiresResynchronization = true }
        showingOutcome = false
        observedTurnStart = nil
    }

    mutating func apply(_ report: OpenCodeBridgeSnapshot, at date: Date) throws -> [ParsedSignal] {
        func reject(_ reason: StatusEvidence.Reason) throws -> Never { throw Rejection(reason: reason) }
        guard report.bridgeID == launchID else { try reject(.wrongLaunch) }
        switch profile {
        case .v1:
            guard report.revision == 1, report.sdk == "v1", report.providerVersion == nil else { try reject(.unsupportedSchema) }
        case .v2_1_4:
            guard (report.revision == 2 || (tabsNegotiated && report.revision == 3)), report.sdk == "v2", profile.accepts(providerVersion),
                  report.providerVersion == providerVersion else { try reject(.unsupportedSchema) }
            guard report.turnID.map({ $0.hasPrefix("v2:execution:evt_") }) ?? true,
                  report.outcome.map({ $0.id.hasPrefix("v2:event:evt_") }) ?? true else { try reject(.invalidSnapshot) }
        }
        guard report.sequence > sequence else { try reject(.staleSequence) }
        guard report.selectionGeneration >= selection,
              report.selectionGeneration != selection || selected == nil || selected == report.selectedSessionID else {
            try reject(.staleSelection)
        }
        guard report.sessions.count <= 128, report.requests.count <= 128, report.activeSessionIDs.count <= 128,
              [.idle, .working, .retrying, .waitingForInput].contains(report.activity) else { try reject(.invalidSnapshot) }
        guard !report.complete || report.upstreamConnected != false else { try reject(.invalidSnapshot) }
        let entries = report.sessions
        guard Set(entries.map(\.id)).count == entries.count,
              entries.allSatisfy({ validHarnessID($0.id) && $0.id.utf8.count <= 256 &&
                  ($0.parentID.map { validHarnessID($0) && $0.utf8.count <= 256 } ?? true) }) else { try reject(.invalidSnapshot) }
        let graph = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        func belongs(_ id: String, to root: String) -> Bool {
            var current: String? = id, seen: Set<String> = []
            while let id = current, seen.count < 128, seen.insert(id).inserted, let entry = graph[id] {
                if id == root { return entry.parentID == nil }
                current = entry.parentID
            }
            return false
        }
        if let root = report.rootSessionID, let selected = report.selectedSessionID {
            guard belongs(selected, to: root), entries.allSatisfy({ belongs($0.id, to: root) }),
                  report.activeSessionIDs.allSatisfy({ belongs($0, to: root) }),
                  report.requests.allSatisfy({ validHarnessID($0.id) && $0.id.utf8.count <= 256 &&
                    ["permission", "question", "form"].contains($0.kind) && belongs($0.sessionID, to: root) }),
                  Set(report.requests.map(RequestIdentity.init)).count == report.requests.count else { try reject(.invalidSnapshot) }
        } else {
            guard report.rootSessionID == nil, report.selectedSessionID == nil, entries.isEmpty,
                  report.requests.isEmpty, report.activeSessionIDs.isEmpty, report.outcome == nil else { try reject(.invalidSnapshot) }
        }
        if let outcome = report.outcome {
            guard [.completed, .failed, .cancelled].contains(outcome.status), validHarnessID(outcome.id) else { try reject(.invalidSnapshot) }
        }
        guard report.turnID.map(validHarnessID) ?? true else { try reject(.invalidSnapshot) }
        if report.revision == 3 {
            try tabState.apply(report, at: date)
        } else {
            guard report.nativeTabs == nil, report.tabAttention == nil else { try reject(.unsupportedSchema) }
            tabState.monitoringGap()
        }
        if report.selectionGeneration != selection {
            outcomeID = nil; showingOutcome = false
            recordedOutcomeID = nil; observedTurnID = nil; observedTurnStart = nil
        }
        sequence = report.sequence; selection = report.selectionGeneration; selected = report.selectedSessionID
        var evidence = StatusEvidence(source: .openCodeTUI, event: report.disposed == true ? "disposed" : "snapshot",
            observedAt: date, selectedSession: selected.map(HarnessSessionID.init),
            rootSession: report.rootSessionID.map(HarnessSessionID.init), pendingRequests: report.requests.count,
            backgroundTasks: Set(report.activeSessionIDs.filter { $0 != report.rootSessionID }).count)
        guard report.complete, report.disposed != true else {
            monitoringGap()
            evidence.ignoredReason = report.disposed == true || report.upstreamConnected == false
                ? .monitoringGap : .snapshotIncomplete
            return [.init(.evidence(evidence)), .init(.monitoring(.lost))]
        }
        var signals: [ParsedSignal] = []
        let root = report.rootSessionID.map(HarnessSessionID.init)
        if let root, root != rootSession {
            signals.append(.init(.bindSession(root), session: root)); rootSession = root
            outcomeID = nil; showingOutcome = false
        }
        signals.append(.init(.monitoring(.live)))
        signals.append(.init(.evidence(evidence)))
        if requiresResynchronization {
            // A recovery snapshot describes activity, not an observed turn conclusion.
            outcomeID = report.outcome?.id; recordedOutcomeID = report.outcome?.id
            observedTurnID = report.turnID; observedTurnStart = nil
        }
        let recovering = requiresResynchronization
        requiresResynchronization = false; hasCompleteSnapshot = true
        if !recovering, let id = report.turnID, id != observedTurnID, let root {
            observedTurnID = id; observedTurnStart = date
            signals.append(.init(.status(.executionStarted), session: root))
        }
        let observedOutcome = profile == .v1 || (report.turnID != nil && report.turnID == observedTurnID &&
            (observedTurnStart != nil || recordedOutcomeID == report.outcome?.id))
        if observedOutcome, let outcome = report.outcome, outcome.id != recordedOutcomeID, let root {
            let duration = observedTurnStart.flatMap { date >= $0 ? Duration.seconds(date.timeIntervalSince($0)) : nil }
            signals.append(.init(.turnResult(AgentTurnResult(status: outcome.status, session: root,
                outcome: outcome.id, finishedAt: date, duration: duration)), session: root))
            recordedOutcomeID = outcome.id; observedTurnStart = nil
        }
        // A background tab in this TUI keeps the terminal running while an idle tab is
        // selected. Closed roots are absent from the validated tab list, so they cannot
        // hold the terminal running.
        let backgroundTabRunning = tabState.nativeTabs?.snapshot.complete == true
            && tabState.nativeTabs?.snapshot.tabs.contains(where: \.busy) == true
        let activity: AgentStatus = !report.requests.isEmpty ? .waitingForInput :
            ((!report.activeSessionIDs.isEmpty || backgroundTabRunning) && report.activity == .idle
                ? .working : report.activity)
        if observedOutcome, activity == .idle, let outcome = report.outcome, outcome.id != outcomeID, let root {
            let event: AgentEvent = switch outcome.status {
            case .completed: .executionSucceeded
            case .failed: .executionFailed
            default: .executionCancelled
            }
            signals.append(.init(.status(event), session: root, outcome: outcome.id))
            outcomeID = outcome.id; showingOutcome = true
        } else if activity != .idle || !showingOutcome {
            signals.append(.init(.status(.resynchronized(activity)), session: root ?? rootSession))
            if activity != .idle { showingOutcome = false }
        }
        return signals
    }
}
