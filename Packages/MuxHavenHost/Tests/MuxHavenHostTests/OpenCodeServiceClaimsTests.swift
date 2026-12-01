#if canImport(Darwin)
import Foundation
import Dispatch
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct OpenCodeServiceClaimsTests {
    private let host = UUID(), service = UUID()
    private func ticket() -> OpenCodeServiceTicket { .init(hostGeneration: host, serviceGeneration: service, leaseID: UUID(), launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID())) }
    private func report(_ ticket: OpenCodeServiceTicket, root: String?, sequence: UInt64 = 1, selection: UInt64 = 1) -> OpenCodeBridgeSnapshot {
        var report = OpenCodeBridgeSnapshot(bridgeID: ticket.launch.bridgeID, sequence: sequence, selectionGeneration: selection,
            selectedSessionID: root, rootSessionID: root, activity: .working, complete: true,
            sessions: root.map { [.init(id: $0)] } ?? [], activeSessionIDs: root.map { [$0] } ?? [], sdk: "v2", revision: 2)
        report.providerVersion = "2.1.4"; return report
    }
    @Test func sameConversationInTwoClientsSurvivesOneEnd() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: report(a, root: "shared"), at: .now)
        claims.observe(ticket: b, report: report(b, root: "shared"), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .exclusive([]))
    }
    private func nativeReport(_ ticket: OpenCodeServiceTicket, selected: String, roots: [String],
                              children: [OpenCodeBridgeSnapshot.Session] = []) -> OpenCodeBridgeSnapshot {
        var value = report(ticket, root: selected)
        value.revision = 3; value.providerVersion = "2.2.0"
        value.nativeTabs = .init(layoutGeneration: 1, enabled: true, route: .session(.init(selected)),
            tabs: roots.map { .init(sessionID: .init($0), title: "fixture", active: $0 == selected, busy: false, attention: false) },
            canCreate: true, canReopen: false, complete: true)
        value.tabAttention = .init(scopeGeneration: 1, rootSessionIDs: roots,
            sessions: roots.map { .init(id: $0) } + children, requests: [], complete: true)
        return value
    }
    private func nativeHome(_ ticket: OpenCodeServiceTicket, roots: [String] = []) -> OpenCodeBridgeSnapshot {
        var value = nativeReport(ticket, selected: "ses-a", roots: roots)
        value.selectedSessionID = nil; value.rootSessionID = nil; value.sessions = []; value.activeSessionIDs = []; value.activity = .idle
        value.nativeTabs?.route = .home
        for index in roots.indices { value.nativeTabs?.tabs[index].active = false }
        return value
    }
    @Test(arguments: ["2.2.0", "2.2.5", "2.2.7", "2.3.0"])
    func survivingBackgroundTabProtectsItsConversation(version: String) {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        var ending = nativeReport(a, selected: "ses-shared", roots: ["ses-shared"])
        var survivor = nativeReport(b, selected: "ses-other", roots: ["ses-other", "ses-shared"])
        ending.providerVersion = version; survivor.providerVersion = version
        claims.observe(ticket: a, report: ending, at: .now)
        claims.observe(ticket: b, report: survivor, at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .exclusive([]))
    }
    @Test(arguments: [false, true])
    func endingClientIncludesUnselectedRootsAndDescendants(selectedParent: Bool) {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        var ending = nativeReport(a, selected: "ses-a", roots: ["ses-a", "ses-hidden"],
            children: [.init(id: "ses-child", parentID: selectedParent ? "ses-a" : "ses-hidden")])
        // Validation merges selected and aggregate graph nodes; a selected root
        // need not be repeated in the aggregate list.
        if selectedParent { ending.tabAttention?.sessions.removeAll { $0.id == "ses-a" } }
        claims.observe(ticket: a, report: ending, at: .now)
        claims.observe(ticket: b, report: nativeReport(b, selected: "ses-other", roots: ["ses-other"]), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now)
            == .exclusive(["ses-a", "ses-child", "ses-hidden"].map(HarnessSessionID.init)))
    }
    @Test(arguments: ["tabs", "scope", "missing"])
    func incompleteNativeScopeCannotAuthorizeCleanup(missing: String) {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: nativeReport(a, selected: "ses-a", roots: ["ses-a"]), at: .now)
        var survivor = nativeReport(b, selected: "ses-other", roots: ["ses-other", "ses-a"])
        switch missing {
        case "tabs": survivor.nativeTabs?.complete = false
        case "scope": survivor.tabAttention?.complete = false
        default: survivor.tabAttention = nil
        }
        claims.observe(ticket: b, report: survivor, at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
    }
    @Test(arguments: [false, true])
    func nativeProviderCannotAuthorizeSelectedOnlyCleanupAfterProtocolFallback(previouslyComplete: Bool) {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: nativeReport(a, selected: "ses-a", roots: ["ses-a"]), at: .now)
        if previouslyComplete {
            claims.observe(ticket: b, report: nativeReport(b, selected: "ses-other", roots: ["ses-other", "ses-a"]), at: .now)
        }
        var fallback = report(b, root: "ses-other", sequence: previouslyComplete ? 2 : 1)
        fallback.providerVersion = "2.2.0"
        claims.observe(ticket: b, report: fallback, at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
    }
    @Test func version225ControlHelloMustMatchLaunch() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        // A 2.2.5 report whose control hello/launch identity does not match the observed
        // ticket is not a cleanup authority.
        var report = nativeReport(a, selected: "ses-a", roots: ["ses-a"])
        report.providerVersion = "2.2.5"
        claims.observe(ticket: a, report: report, at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID], at: .now) == .exclusive(["ses-a"].map(HarnessSessionID.init)))
        // A mismatched bridge (wrong launch) is ignored entirely.
        var foreign = report; foreign.bridgeID = b.launch.bridgeID
        claims.observe(ticket: b, report: foreign, at: .now)
        var survivor = nativeReport(b, selected: "ses-other", roots: ["ses-other", "ses-a"])
        survivor.providerVersion = "2.2.5"
        claims.observe(ticket: b, report: survivor, at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .exclusive([]))
    }

    @Test func version225IncompleteNativeScopeCannotAuthorizeCleanup() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        var ending = nativeReport(a, selected: "ses-a", roots: ["ses-a", "ses-hidden"])
        ending.providerVersion = "2.2.5"
        claims.observe(ticket: a, report: ending, at: .now)
        var survivor = nativeReport(b, selected: "ses-other", roots: ["ses-other", "ses-a"])
        survivor.providerVersion = "2.2.5"
        survivor.tabAttention?.complete = false
        claims.observe(ticket: b, report: survivor, at: .now)
        // An incomplete native scope cannot authorize selected-only cleanup; the later
        // complete same-generation scope proves that ses-a is a protected survivor root.
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
        var complete = nativeReport(b, selected: "ses-other", roots: ["ses-other", "ses-a"])
        complete.providerVersion = "2.2.5"; complete.sequence = 2
        claims.observe(ticket: b, report: complete, at: .now)
        // The complete survivor protects ses-a and ses-other; only the ending client's
        // unselected, unprotected root remains a cleanup target.
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now)
            == .exclusive([HarnessSessionID("ses-hidden")]))
    }

    @Test func routeSwitchRetainsStillActiveRootClaim() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: report(a, root: "first"), at: .now)
        claims.observe(ticket: a, report: report(a, root: "second", sequence: 2, selection: 2), at: .now)
        claims.observe(ticket: b, report: report(b, root: "other"), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .exclusive([HarnessSessionID("first"),HarnessSessionID("second")]))
    }
    @Test func unboundFirstTurnCannotAuthorizeInterrupt() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: report(a, root: nil), at: .now)
        claims.observe(ticket: b, report: report(b, root: "other"), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
    }
    @Test(arguments: [false, true])
    func unboundHomeDoesNotInventAnOwnedHistoryGapBeforeFirstBinding(native: Bool) {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        let home = native ? nativeHome(a) : report(a, root: nil)
        claims.observe(ticket: a, report: home, at: .now)
        var loading = home; loading.sequence = 2
        loading.complete = false
        claims.observe(ticket: a, report: loading, at: .now)
        var bound = native ? nativeReport(a, selected: "ses-shared", roots: ["ses-shared"]) : report(a, root: "ses-shared")
        bound.sequence = 3; bound.selectionGeneration = 2
        bound.nativeTabs?.layoutGeneration = 2; bound.tabAttention?.scopeGeneration = 2
        claims.observe(ticket: a, report: bound, at: .now)
        let survivor = native ? nativeReport(b, selected: "ses-shared", roots: ["ses-shared"]) : report(b, root: "ses-shared")
        claims.observe(ticket: b, report: survivor, at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .exclusive([]))
    }
    @Test func homeWithBackgroundRootsStillLosesOwnershipHistoryAcrossAGap() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: nativeHome(a, roots: ["ses-a"]), at: .now)
        claims.monitoringLost(ticket: a)
        var bound = nativeReport(a, selected: "ses-a", roots: ["ses-a"])
        bound.sequence = 2; bound.selectionGeneration = 2; bound.nativeTabs?.layoutGeneration = 2
        claims.observe(ticket: a, report: bound, at: .now)
        claims.observe(ticket: b, report: nativeReport(b, selected: "ses-other", roots: ["ses-other"]), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
    }
    @Test func staleBridgeSequenceAndGenerationCannotCancel() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: report(a, root: "first"), at: .now)
        claims.observe(ticket: b, report: report(b, root: "other"), at: .now)
        claims.observe(ticket: a, report: report(a, root: "forged", sequence: 1), at: .now)
        claims.observe(ticket: a, report: report(b, root: "foreign", sequence: 2), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .exclusive([HarnessSessionID("first")]))
    }
    @Test func unknownSurvivingClientReturnsCleanupUnconfirmed() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: report(a, root: "first"), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
        claims.observe(ticket: b, report: report(b, root: "other"), at: .now - .seconds(16))
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
    }
    @Test func monitoringGapCannotRestoreMissingOwnershipHistory() {
        let a = ticket(), b = ticket(); var claims = OpenCodeServiceClaims()
        claims.observe(ticket: a, report: report(a, root: "first"), at: .now)
        claims.observe(ticket: b, report: report(b, root: "other"), at: .now)
        claims.monitoringLost(ticket: a)
        claims.observe(ticket: a, report: report(a, root: "first", sequence: 2), at: .now)
        #expect(claims.cleanupTargets(ending: [a.leaseID], live: [a.leaseID,b.leaseID], at: .now) == .unconfirmed)
    }
    /// The lock protects the callback log while the production router stays on its queue.
    private final class Reports: @unchecked Sendable {
        let lock = NSLock(); private var values: [OpenCodeBridgeSnapshot] = []
        func add(_ value: OpenCodeBridgeSnapshot) { lock.withLock { values.append(value) } }
        var count: Int { lock.withLock { values.count } }
    }
    @Test func routerPublishesOnlyValidatedOrderedReports() throws {
        let t = ticket(), log = Reports(), queue = DispatchQueue(label: "shared-report-test")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: .shared, onOpenCodeReport: { log.add($0) }, onChange: {})
            var context = OpenCodeLaunchContext(workingDirectory: "/fixture", home: "/fixture")
            context.profile = .v2_1_4; context.reportedVersion = "2.1.4"; context.bridgeID = t.launch.bridgeID
            router.receive(.openCodeStartV2(context: context), at: Date())
            let valid = report(t, root: "first")
            router.receive(try JSONEncoder().encode(valid), from: .openCodePlugin, at: Date())
            router.receive(try JSONEncoder().encode(valid), from: .openCodePlugin, at: Date())
            router.receive(try JSONEncoder().encode(report(ticket(), root: "foreign", sequence: 2)), from: .openCodePlugin, at: Date())
            #expect(log.count == 1)
            router.terminalEnded()
        }
    }
}
#endif
