import Foundation
import MuxHavenCore

enum OpenCodeServiceCleanupDecision: Equatable, Sendable {
    case exclusive([HarnessSessionID]), unconfirmed
}

/// This reducer consumes only snapshots accepted by the owning terminal's bridge adapter.
struct OpenCodeServiceClaims: Sendable {
    private struct Claim: Sendable {
        let ticket: OpenCodeServiceTicket
        var sequence: UInt64 = 0
        var selection: UInt64 = 0
        var selected: String?
        var families: [HarnessSessionID: Set<HarnessSessionID>] = [:]
        var currentRoot: String?
        var observed: ContinuousClock.Instant?
        var complete = false
        var hasComplete = false
        var historyIncomplete = false
    }
    private var claims: [UUID: Claim] = [:]

    mutating func observe(ticket: OpenCodeServiceTicket, report: OpenCodeBridgeSnapshot, at instant: ContinuousClock.Instant) {
        guard report.bridgeID == ticket.launch.bridgeID else { return }
        var claim = claims[ticket.leaseID] ?? Claim(ticket: ticket)
        guard claim.ticket == ticket, report.sequence > claim.sequence, report.selectionGeneration >= claim.selection,
              report.selectionGeneration != claim.selection || claim.selected == nil || claim.selected == report.selectedSessionID else { return }
        if report.sequence != claim.sequence + 1 { claim.historyIncomplete = true }
        claim.sequence = report.sequence; claim.selection = report.selectionGeneration; claim.selected = report.selectedSessionID
        claim.complete = report.complete && report.disposed != true
        // A capable TUI can fall back to revision 2 while its native scope is unknown.
        // That fallback cannot authorize selected-only cleanup of background tabs.
        let nativeScope = OpenCodeLaunchProfile.supportsNativeTabs(in: report.providerVersion)
        if nativeScope {
            claim.complete = claim.complete && report.nativeTabs?.complete == true && report.tabAttention?.complete == true
        }
        if !claim.complete && claim.hasComplete { claim.historyIncomplete = true }
        if claim.complete {
            // Empty Home owns no history yet; Home with background roots does.
            if report.rootSessionID != nil || nativeScope && report.tabAttention?.rootSessionIDs.isEmpty == false {
                claim.hasComplete = true
            }
            claim.observed = instant; claim.currentRoot = report.rootSessionID
            // A survivor's background tab owns its root just as its selected tab does.
            // Only the adapter-validated complete graph can authorize shared cleanup.
            if nativeScope, let scope = report.tabAttention {
                let graph = Dictionary((report.sessions + scope.sessions).map { ($0.id, $0) },
                                       uniquingKeysWith: { selected, _ in selected })
                let roots = Set(scope.rootSessionIDs)
                var families = claim.families
                for session in graph.values {
                    var cursor = session.id, seen: Set<String> = []
                    while seen.count < 128, seen.insert(cursor).inserted, let entry = graph[cursor] {
                        guard let parent = entry.parentID else {
                            if roots.contains(cursor) {
                                families[HarnessSessionID(cursor), default: []].insert(HarnessSessionID(session.id))
                            }
                            break
                        }
                        cursor = parent
                    }
                }
                if families.values.reduce(0, { $0 + $1.count }) <= 128 { claim.families = families }
                else { claim.historyIncomplete = true }
            }
            if let root = report.rootSessionID {
                let id = HarnessSessionID(root)
                var family = claim.families[id] ?? []
                family.formUnion(report.sessions.map { HarnessSessionID($0.id) }); family.insert(id)
                let total = claim.families.filter { $0.key != id }.reduce(0) { $0 + $1.value.count } + family.count
                if total <= 128 { claim.families[id] = family } else { claim.historyIncomplete = true }
            }
        }
        claims[ticket.leaseID] = claim
    }
    mutating func monitoringLost(ticket: OpenCodeServiceTicket) {
        guard var claim = claims[ticket.leaseID], claim.ticket == ticket else { return }
        claim.complete = false
        if claim.hasComplete { claim.historyIncomplete = true }
        claims[ticket.leaseID] = claim
    }
    mutating func remove(ticket: OpenCodeServiceTicket) {
        if claims[ticket.leaseID]?.ticket == ticket { claims.removeValue(forKey: ticket.leaseID) }
    }
    func cleanupTargets(ending: Set<UUID>, live: Set<UUID>, at instant: ContinuousClock.Instant) -> OpenCodeServiceCleanupDecision {
        guard !ending.isEmpty, ending.isSubset(of: live) else { return .unconfirmed }
        let values = live.compactMap { claims[$0] }
        guard values.count == live.count, Set(values.map { $0.ticket.serviceGeneration }).count == 1,
              values.allSatisfy({ claim in
                  guard let observed = claim.observed else { return false }
                  return claim.complete && !claim.historyIncomplete && claim.currentRoot != nil &&
                      observed <= instant && observed.duration(to: instant) < .seconds(15)
              }) else { return .unconfirmed }
        let survivors = values.filter { !ending.contains($0.ticket.leaseID) }
        let protectedRoots = Set(survivors.flatMap { $0.families.keys })
        var targets: Set<HarnessSessionID> = []
        for claim in values where ending.contains(claim.ticket.leaseID) {
            for (root, family) in claim.families where !protectedRoots.contains(root) { targets.formUnion(family) }
        }
        return .exclusive(targets.sorted { $0.rawValue < $1.rawValue })
    }
}

#if canImport(Darwin)
/// The lock owns registrations and claim reducers. Terminal queues publish synchronously,
/// preserving validated report order without per-report Tasks or an unbounded mailbox.
final class OpenCodeServiceClaimsStore: @unchecked Sendable {
    private struct Registration { let ticket: OpenCodeServiceTicket; var bound = false }
    private let lock = NSLock()
    private var registrations: [OpenCodeServiceLaunch: Registration] = [:]
    private var groups: [UUID: OpenCodeServiceClaims] = [:]
    func register(_ ticket: OpenCodeServiceTicket) { lock.withLock { registrations[ticket.launch] = .init(ticket: ticket) } }
    func bind(_ ticket: OpenCodeServiceTicket) {
        lock.withLock { if registrations[ticket.launch]?.ticket == ticket { registrations[ticket.launch]?.bound = true } }
    }
    func remove(_ ticket: OpenCodeServiceTicket) {
        lock.withLock {
            guard registrations[ticket.launch]?.ticket == ticket else { return }
            registrations.removeValue(forKey: ticket.launch)
            groups[ticket.serviceGeneration]?.remove(ticket: ticket)
            if !registrations.values.contains(where: { $0.ticket.serviceGeneration == ticket.serviceGeneration }) { groups.removeValue(forKey: ticket.serviceGeneration) }
        }
    }
    func observe(terminalID: TerminalSessionID, report: OpenCodeBridgeSnapshot, at instant: ContinuousClock.Instant) {
        lock.withLock {
            let launch = OpenCodeServiceLaunch(terminalID: terminalID, bridgeID: report.bridgeID)
            guard let registration = registrations[launch], registration.bound else { return }
            groups[registration.ticket.serviceGeneration, default: .init()].observe(ticket: registration.ticket, report: report, at: instant)
        }
    }
    func monitoringLost(terminalID: TerminalSessionID, bridgeID: UUID) {
        lock.withLock {
            guard let ticket = registrations[.init(terminalID: terminalID, bridgeID: bridgeID)]?.ticket else { return }
            groups[ticket.serviceGeneration]?.monitoringLost(ticket: ticket)
        }
    }
    func decision(service: UUID, ending: Set<UUID>, live: Set<UUID>, at instant: ContinuousClock.Instant) -> OpenCodeServiceCleanupDecision {
        lock.withLock { groups[service]?.cleanupTargets(ending: ending, live: live, at: instant) ?? .unconfirmed }
    }
}
#endif
