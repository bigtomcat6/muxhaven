import Foundation
import MuxHavenCore

/// A value confined to the terminal queue. Admission is transactional: validate before replacing state.
struct OpenCodeTabState: Sendable {
    let bridgeID: UUID
    private(set) var nativeTabs: OpenCodeNativeTabsState?
    private(set) var attention: OpenCodeAttentionState?
    private var sequence: UInt64 = 0
    private var controlAvailable = false
    private var admission: UInt64 = 0
    private var unresolved: [OpenCodeAttentionKey: OpenCodeAttentionTarget] = [:]

    init(bridgeID: UUID) { self.bridgeID = bridgeID }

    mutating func setControlAvailable(_ available: Bool) {
        controlAvailable = available
        let tabsComplete = nativeTabs?.snapshot.complete == true, attentionComplete = attention?.complete == true
        nativeTabs?.controlsAvailable = available && tabsComplete
        attention?.navigationAvailable = available && attentionComplete
        if !available { nativeTabs?.presentation = .native }
    }

    mutating func monitoringGap() {
        nativeTabs?.snapshot.complete = false
        nativeTabs?.controlsAvailable = false
        nativeTabs?.presentation = .native
        attention?.complete = false
        attention?.navigationAvailable = false
    }

    mutating func setPresentation(_ mode: OpenCodeTabPresentationMode) { nativeTabs?.presentation = mode }

    mutating func apply(_ report: OpenCodeBridgeSnapshot, at date: Date) throws {
        func reject(_ reason: StatusEvidence.Reason = .invalidSnapshot) throws -> Never {
            throw OpenCodeBridgeState.Rejection(reason: reason)
        }
        guard report.bridgeID == bridgeID else { try reject(.wrongLaunch) }
        guard report.revision == 3, report.sdk == "v2", OpenCodeLaunchProfile.supportsNativeTabs(in: report.providerVersion),
              let tabs = report.nativeTabs, let scope = report.tabAttention else { try reject(.unsupportedSchema) }
        guard report.sequence > sequence else { try reject(.staleSequence) }
        guard tabs.layoutGeneration > 0, scope.scopeGeneration > 0,
              tabs.tabs.count <= 128, scope.sessions.count <= 128, scope.requests.count <= 128,
              scope.rootSessionIDs.count <= 128, report.requests.count <= 128,
              try JSONEncoder().encode(report).count <= 45_000 else { try reject() }
        func valid(_ id: String) -> Bool { validHarnessID(id) && id.utf8.count <= 256 }
        let ids = tabs.tabs.map { $0.sessionID.rawValue }
        guard Set(ids).count == ids.count, ids.allSatisfy(valid),
              tabs.tabs.allSatisfy({ $0.title == OpenCodeTabTitle.sanitize($0.title) }),
              Set(scope.rootSessionIDs).count == scope.rootSessionIDs.count,
              scope.rootSessionIDs.allSatisfy(valid) else { try reject() }
        let roots = Set(ids + (report.rootSessionID.map { [$0] } ?? []))
        guard roots == Set(scope.rootSessionIDs) else { try reject() }
        var graph: [String: OpenCodeBridgeSnapshot.Session] = [:]
        for entry in report.sessions + scope.sessions {
            guard valid(entry.id), entry.parentID.map(valid) ?? true,
                  graph[entry.id].map({ $0 == entry }) ?? true else { try reject() }
            graph[entry.id] = entry
        }
        guard graph.count <= 128 else { try reject() }
        func root(of id: String) -> String? {
            var cursor = id, seen: Set<String> = []
            while seen.count < 128, seen.insert(cursor).inserted, let entry = graph[cursor] {
                guard let parent = entry.parentID else { return roots.contains(cursor) ? cursor : nil }
                cursor = parent
            }
            return nil
        }
        guard (!scope.complete || scope.rootSessionIDs.allSatisfy({ graph[$0]?.parentID == nil && graph[$0] != nil })),
              graph.keys.allSatisfy({ root(of: $0) != nil }) else { try reject() }
        var requestKeys: Set<OpenCodeAttentionKey> = []
        for request in scope.requests {
            let key = OpenCodeAttentionKey(bridgeID: bridgeID, kind: request.kind, requestID: request.id,
                sessionID: .init(request.sessionID))
            guard valid(request.id), root(of: request.sessionID) == request.rootSessionID,
                  requestKeys.insert(key).inserted else { try reject() }
        }
        // The selected projection may repeat a request; only a distinct identity spends another slot.
        var combined = requestKeys
        for request in report.requests {
            guard let kind = OpenCodeRequestKind(rawValue: request.kind == "question" ? "form" : request.kind) else { try reject() }
            combined.insert(.init(bridgeID: bridgeID, kind: kind, requestID: request.id, sessionID: .init(request.sessionID)))
        }
        guard combined.count <= 128 else { try reject() }
        let active = tabs.tabs.filter(\.active).map { $0.sessionID.rawValue }
        switch tabs.route {
        case .home, .other:
            guard report.selectedSessionID == nil, report.rootSessionID == nil, active.isEmpty else { try reject() }
        case .session(let selected):
            guard selected.rawValue == report.selectedSessionID, root(of: selected.rawValue) == report.rootSessionID,
                  (active == (tabs.enabled ? report.rootSessionID.map { [$0] } ?? [] : []) || (!tabs.complete && active.isEmpty)) else { try reject() }
        }
        if let previous = nativeTabs?.snapshot {
            guard tabs.layoutGeneration >= previous.layoutGeneration else { try reject(.staleSelection) }
            let structuralChange = previous.tabs.map(\.sessionID) != tabs.tabs.map(\.sessionID)
                || previous.route != tabs.route || previous.enabled != tabs.enabled
                || previous.canCreate != tabs.canCreate || previous.canReopen != tabs.canReopen
            guard !structuralChange || !previous.complete || !tabs.complete || tabs.layoutGeneration > previous.layoutGeneration else { try reject(.staleSelection) }
        }
        if let previous = attention {
            guard scope.scopeGeneration >= previous.scopeGeneration else { try reject(.staleSelection) }
            if let old = nativeTabs, old.snapshot.complete, tabs.complete, Set(old.snapshot.tabs.map { $0.sessionID.rawValue }) != Set(ids) {
                guard scope.scopeGeneration > previous.scopeGeneration else { try reject(.staleSelection) }
            }
        }
        let complete = report.complete && tabs.complete && scope.complete && report.disposed != true
        sequence = report.sequence
        var validatedTabs = tabs
        validatedTabs.complete = complete
        nativeTabs = .init(bridgeID: bridgeID, reportSequence: sequence, snapshot: validatedTabs,
            controlsAvailable: controlAvailable && complete, presentation: complete ? (nativeTabs?.presentation ?? .native) : .native)
        guard complete else { monitoringGap(); return }
        // Open-root absence is authoritative; a closed root retains age, never a fabricated reply.
        unresolved = unresolved.filter { !roots.contains($0.value.rootSessionID.rawValue) || requestKeys.contains($0.key) }
        for request in scope.requests {
            let key = OpenCodeAttentionKey(bridgeID: bridgeID, kind: request.kind, requestID: request.id, sessionID: .init(request.sessionID))
            if unresolved[key] == nil {
                admission += 1
                unresolved[key] = .init(key: key, rootSessionID: .init(request.rootSessionID), firstObservedAt: date, admissionOrder: admission)
            }
        }
        // Historic closed roots share the request budget and are evicted before live requests.
        if unresolved.count > 128 {
            for target in unresolved.values.filter({ !requestKeys.contains($0.key) }).sorted(by: { $0.admissionOrder < $1.admissionOrder }) {
                unresolved.removeValue(forKey: target.key)
                if unresolved.count <= 128 { break }
            }
        }
        let targets = scope.requests.compactMap {
            unresolved[.init(bridgeID: bridgeID, kind: $0.kind, requestID: $0.id, sessionID: .init($0.sessionID))]
        }
        attention = .init(bridgeID: bridgeID, scopeGeneration: scope.scopeGeneration, complete: true,
            navigationAvailable: controlAvailable, targets: targets)
    }
}
