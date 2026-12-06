import Foundation
import MuxHavenCore

/// Synthesizes the existing bridge report for a conversation surface, so status keeps one path.
/// A result requires an observed start and a structured execution end from this subscription.
/// Reads, disconnection and leaving the active set never produce one.
struct OpenCodeConversationStatus {
    private struct RequestKey: Hashable {
        let kind: OpenCodeRequestKind
        let sessionID: String
        let id: String
    }

    /// Current badge evidence is per root. Historical results live downstream in the
    /// status tracker, so replacing or clearing one does not delete a recorded result.
    private struct RootState {
        var outcome: OpenCodeBridgeSnapshot.Outcome?
        var turnID: String?
        /// Selection generation that observed the current evidence. A reselection without a new
        /// execution must not replay an old start or result as current selection evidence.
        var generation: UInt64 = 0
    }

    private enum Admission {
        case accepted
        case ignored
        case failed
    }

    private let surfaceID: UUID
    private let version: String
    private var sequence: UInt64 = 0
    private var selectionGeneration: UInt64 = 1
    private var layoutGeneration: UInt64 = 1
    private var scopeGeneration: UInt64 = 1
    private var tabs: [OpenCodeNativeTab] = []
    private var route: OpenCodeNativeRoute = .home
    private var canCreate = false
    private var closedTabs: [HarnessSessionID] = []
    private var family: [String: OpenCodeBridgeSnapshot.Session] = [:]
    private var active: Set<String> = []
    private var retrying: Set<String> = []
    private var requests: Set<RequestKey> = []
    private var observedStarts: Set<String> = []
    private var cursors: [String: UInt64] = [:]
    private var rootState: [String: RootState] = [:]
    private var hydrated = false
    private var healthy = true

    init(surfaceID: UUID, version: String) {
        self.surfaceID = surfaceID
        self.version = version
    }

    mutating func setTabs(_ tabs: [OpenCodeNativeTab], route: OpenCodeNativeRoute,
                          canCreate: Bool = true, closedTabs: [HarnessSessionID] = []) {
        if self.route != route { selectionGeneration += 1 }
        if self.tabs.map(\.sessionID) != tabs.map(\.sessionID) || self.route != route
            || self.canCreate != canCreate || self.closedTabs != closedTabs {
            layoutGeneration += 1
            scopeGeneration += 1
        }
        self.tabs = tabs
        self.route = route
        self.canCreate = canCreate
        self.closedTabs = closedTabs
        pruneRootState(includeFamily: false)
    }

    /// A successful create/fork response proves ownership of its root without a
    /// transport event. Leave discovery health unchanged; the member read that
    /// follows supplies requests and family completeness.
    mutating func registerOwnedRoot(_ session: OpenCodeBridgeSnapshot.Session) {
        family[session.id] = session
        scopeGeneration += 1
    }

    /// Consumes reads for the entire bound family. Only session-owned forms inside it become attention.
    mutating func hydrate(family: [OpenCodeBridgeSnapshot.Session], active: Set<String>,
                          permissions: [OpenCodePendingPermission], forms: [OpenCodePendingForm]) {
        self.family = Dictionary(family.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.active = active.intersection(self.family.keys)
        retrying.formIntersection(self.active)
        observedStarts.formIntersection(self.active)
        cursors = cursors.filter { self.family[$0.key] != nil }
        requests = []
        for permission in permissions where self.family[permission.sessionID.rawValue] != nil {
            requests.insert(.init(kind: .permission, sessionID: permission.sessionID.rawValue, id: permission.id))
        }
        for form in forms {
            if case .session(let owner) = form.owner, self.family[owner.rawValue] != nil {
                requests.insert(.init(kind: .form, sessionID: owner.rawValue, id: form.id))
            }
        }
        scopeGeneration += 1
        hydrated = true
        healthy = true
        pruneRootState()
    }

    /// Returns true when a report is due. Ownership is established before any
    /// malformed or foreign evidence can affect monitoring.
    mutating func apply(_ event: OpenCodeV2Event) -> Bool {
        let owner: String
        let createdParent: String?
        switch event.data {
        case .session(.created(let id, let parentID, _)):
            if family[id] != nil {
                owner = id
                createdParent = nil
            } else if let parentID, family[parentID] != nil {
                owner = id
                createdParent = parentID
            } else {
                return false
            }
        default:
            guard let id = event.sessionID, family[id] != nil else { return false }
            owner = id
            createdParent = nil
        }
        guard event.id.hasPrefix("evt_") else { return failClosed() }
        let requiredVersion: Int? = switch event.data {
        case .execution, .session(.created), .retry: 1
        case .session(.deleted): 2
        case .step(let step) where step.kind == .started: 1
        default: nil
        }
        switch admit(event, owner: owner, requiredVersion: requiredVersion) {
        case .ignored:
            return false
        case .failed:
            return failClosed()
        case .accepted:
            break
        }
        if let createdParent {
            family[owner] = .init(id: owner, parentID: createdParent)
            return true
        }
        switch event.data {
        case .execution(let execution):
            return applyExecution(execution, id: owner, eventID: event.id)
        case .retry:
            guard active.contains(owner) else { return false }
            return retrying.insert(owner).inserted
        case .step(let step) where step.kind == .started:
            let becameActive = active.insert(owner).inserted
            let stoppedRetry = retrying.remove(owner) != nil
            return becameActive || stoppedRetry
        case .permissionAsked(let request):
            return requests.insert(.init(kind: .permission, sessionID: owner, id: request.id)).inserted
        case .permissionReplied(let reply):
            return requests.remove(.init(kind: .permission, sessionID: reply.sessionID, id: reply.requestID)) != nil
        case .formCreated(let created):
            guard case .session(let formOwner) = created.form.owner else { return false }
            return requests.insert(.init(kind: .form, sessionID: formOwner.rawValue, id: created.form.id)).inserted
        case .formReplied(let reply):
            guard case .session(let formOwner) = reply.owner else { return false }
            return requests.remove(.init(kind: .form, sessionID: formOwner.rawValue, id: reply.formID)) != nil
        case .formCancelled(let cancelled):
            guard case .session(let formOwner) = cancelled.owner else { return false }
            return requests.remove(.init(kind: .form, sessionID: formOwner.rawValue, id: cancelled.formID)) != nil
        case .session(.deleted):
            family[owner] = nil
            active.remove(owner)
            retrying.remove(owner)
            observedStarts.remove(owner)
            requests = requests.filter { $0.sessionID != owner }
            rootState[owner] = nil
            gap()
            return true
        default:
            return false
        }
    }

    mutating func gap() {
        healthy = false
        // Events may have been missed, so an earlier start can no longer prove the next end.
        // Clear the badge evidence too: a later authoritative hydrate must not resurrect it.
        observedStarts = []
        rootState = rootState.mapValues { _ in RootState() }
    }

    /// Whether the latest hydrated family is still proven complete. Used by the client
    /// to distinguish an in-flight resynchronization from a real integrity failure.
    var isHealthy: Bool { healthy }

    mutating func clearPermission(id: String, session: HarnessSessionID) -> Bool {
        requests.remove(.init(kind: .permission, sessionID: session.rawValue, id: id)) != nil
    }

    /// `completeOverride` lets the client publish a real gap/failure immediately while
    /// its current-generation barrier is still open. A forced-incomplete report keeps
    /// its pending requests and observed outcome, and only the completeness flags change.
    mutating func report(completeOverride: Bool? = nil) -> OpenCodeBridgeSnapshot {
        sequence += 1
        let selected: String? = if case .session(let session) = route { session.rawValue } else { nil }
        let root = selected.map(rootSession)
        let tabIDs = tabs.map(\.sessionID.rawValue)
        let enabled = root.map(tabIDs.contains) ?? true
        var reachable: [String: OpenCodeBridgeSnapshot.Session] = [:]
        for id in tabIDs + (root.map { [$0] } ?? []) { reachable[id] = .init(id: id) }
        let roots = Set(reachable.keys)
        for session in family.values where roots.contains(rootSession(session.id)) { reachable[session.id] = session }
        let sessions = reachable.values.sorted { $0.id < $1.id }
        let tabRequests = requests.map { key -> OpenCodeBridgeSnapshot.TabRequest in
            let ownerRoot = rootSession(key.sessionID)
            return .init(id: key.id, kind: key.kind, sessionID: key.sessionID, rootSessionID: ownerRoot)
        }.filter { roots.contains($0.rootSessionID) }
            .sorted { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) }
        let complete = completeOverride ?? (hydrated && healthy)
        let controlsEligible = complete && canCreate && OpenCodeConversationCompatibility.supports(version)
        let selectedRequests = tabRequests.filter { $0.rootSessionID == root }
        let selectedActive = active.filter { root != nil && rootSession($0) == root }
        let activity: AgentStatus = !selectedRequests.isEmpty ? .waitingForInput
            : selectedActive.isEmpty ? .idle
            : selectedActive.isSubset(of: retrying) ? .retrying : .working
        let evidence = root.flatMap { id -> RootState? in
            guard let state = rootState[id], state.generation == selectionGeneration else { return nil }
            return state
        }
        var snapshot = OpenCodeBridgeSnapshot(
            bridgeID: surfaceID, sequence: sequence, selectionGeneration: selectionGeneration,
            selectedSessionID: selected, rootSessionID: root, activity: activity, complete: complete,
            sessions: sessions.filter { root != nil && rootSession($0.id) == root },
            requests: selectedRequests.map { .init(id: $0.id, kind: $0.kind.rawValue, sessionID: $0.sessionID) },
            activeSessionIDs: selectedActive.sorted(), outcome: evidence?.outcome, sdk: "v2", revision: 3)
        snapshot.providerVersion = version
        snapshot.turnID = evidence?.turnID
        snapshot.nativeTabs = .init(
            layoutGeneration: layoutGeneration, enabled: enabled, route: route,
            tabs: tabs.map { tab in
                var tab = tab
                tab.title = OpenCodeTabTitle.sanitize(tab.title)
                tab.active = enabled && tab.sessionID.rawValue == root
                tab.busy = active.contains { rootSession($0) == tab.sessionID.rawValue }
                tab.attention = tabRequests.contains { $0.rootSessionID == tab.sessionID.rawValue }
                return tab
            },
            canCreate: controlsEligible, canReopen: controlsEligible && !closedTabs.isEmpty,
            complete: complete)
        snapshot.tabAttention = .init(scopeGeneration: scopeGeneration, rootSessionIDs: roots.sorted(),
                                      sessions: sessions, requests: tabRequests, complete: complete)
        return snapshot
    }

    private mutating func applyExecution(_ execution: OpenCodeV2ExecutionEvent, id: String, eventID: String) -> Bool {
        let isRoot = family[id]?.parentID == nil
        let root = rootSession(id)
        switch execution.outcome {
        case .started:
            active.insert(id)
            retrying.remove(id)
            if healthy && hydrated { observedStarts.insert(id) }
            if isRoot, healthy {
                var state = rootState[root] ?? .init()
                state.outcome = nil
                state.turnID = "v2:execution:\(eventID)"
                state.generation = selectionGeneration
                rootState[root] = state
            }
            return true
        case .succeeded, .failed, .interrupted:
            let observed = observedStarts.remove(id) != nil
            let changed = active.remove(id) != nil
            let stoppedRetry = retrying.remove(id) != nil
            if execution.outcome == .interrupted && execution.reason != .user {
                // Shutdown, supersession and inactivity are loss of evidence, not a turn result.
                gap()
                return true
            }
            guard observed, healthy, isRoot else { return changed || stoppedRetry }
            let status: AgentStatus = switch execution.outcome {
            case .failed: .failed
            case .interrupted: .cancelled
            default: .completed
            }
            var state = rootState[root] ?? .init()
            state.outcome = .init(status: status, id: "v2:event:\(eventID)")
            state.generation = selectionGeneration
            rootState[root] = state
            return true
        }
    }

    /// Required durable metadata and cursors are checked before any status mutation.
    /// Optional metadata is accepted unless malformed, matching the pinned bridge.
    private mutating func admit(_ event: OpenCodeV2Event, owner: String, requiredVersion: Int?) -> Admission {
        guard let durable = event.durable else {
            return requiredVersion == nil ? .accepted : .failed
        }
        guard durable.aggregateID == owner, durable.version >= 1,
              requiredVersion.map({ durable.version == $0 }) ?? true else {
            return .failed
        }
        if let previous = cursors[owner], durable.seq <= previous { return .ignored }
        if cursors[owner] == nil && cursors.count >= 128 { return .failed }
        cursors[owner] = durable.seq
        return .accepted
    }

    /// Loss of monitoring is itself a report: callers publish only when `apply` returns true.
    private mutating func failClosed() -> Bool {
        gap()
        return true
    }

    /// Root badge state is bounded by the live tabs and hydrated family roots.
    private mutating func pruneRootState(includeFamily: Bool = true) {
        var known = Set(tabs.map(\.sessionID.rawValue))
        if case .session(let selected) = route { known.insert(rootSession(selected.rawValue)) }
        if includeFamily {
            for id in family.keys { known.insert(rootSession(id)) }
        }
        rootState = rootState.filter { known.contains($0.key) }
    }

    private func rootSession(_ id: String) -> String {
        var cursor = id, seen: Set<String> = []
        while seen.insert(cursor).inserted, let parent = family[cursor]?.parentID { cursor = parent }
        return cursor
    }
}
