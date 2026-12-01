import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

struct OpenCodeNativeTabStateTests {
    private let bridge = UUID(), time = Date(timeIntervalSince1970: 1000)
    private func report(_ sequence: UInt64 = 1, generation: UInt64 = 1, order: [String] = ["ses-a", "ses-b", "ses-c"], requests: Bool = true) -> OpenCodeBridgeSnapshot {
        var value = OpenCodeBridgeSnapshot(bridgeID: bridge, sequence: sequence, selectionGeneration: 1,
            selectedSessionID: "ses-a", rootSessionID: "ses-a", activity: .working, complete: true,
            sessions: [.init(id: "ses-a")], sdk: "v2", revision: 3)
        value.providerVersion = "2.2.0"
        value.nativeTabs = .init(layoutGeneration: generation, enabled: true, route: .session(.init("ses-a")),
            tabs: order.map { .init(sessionID: .init($0), title: $0, active: $0 == "ses-a", busy: $0 == "ses-a", attention: $0 != "ses-a") },
            canCreate: true, canReopen: false, complete: true)
        value.tabAttention = .init(scopeGeneration: generation, rootSessionIDs: order,
            sessions: order.map { .init(id: $0) } + (order.contains("ses-b") ? [.init(id: "ses-child", parentID: "ses-b")] : []),
            requests: requests ? [
                .init(id: "same", kind: .permission, sessionID: "ses-child", rootSessionID: "ses-b"),
                .init(id: "same", kind: .form, sessionID: "ses-c", rootSessionID: "ses-c")].filter { order.contains($0.rootSessionID) } : [], complete: true)
        return value
    }
    @Test(arguments: ["2.2.0", "2.2.5", "2.2.7", "2.3.0"])
    func independentAttentionDoesNotRebindSelectedExecution(version: String) throws {
        var state = OpenCodeBridgeState(launchID: bridge, profile: .v2_1_4, providerVersion: version)
        state.setTabControlAvailable(true)
        var snapshot = report(); snapshot.providerVersion = version
        let signals = try state.apply(snapshot, at: time)
        #expect(state.rootSession == .init("ses-a"))
        #expect(state.attention?.oldest?.key.sessionID == .init("ses-child"))
        #expect(!signals.contains { if case .turnResult = $0.signal { true } else { false } })
        #expect(state.nativeTabs?.snapshot.tabs.count == 3)
        snapshot.sequence += 1; snapshot.providerVersion = version == "2.2.0" ? "2.2.5" : "2.2.0"
        #expect(throws: (any Error).self) { try state.apply(snapshot, at: time) }
    }
    @Test func revisionThreeRequiresNegotiatedLaunch() {
        var state = OpenCodeBridgeState(launchID: bridge, profile: .v2_1_4, providerVersion: "2.2.0")
        #expect(throws: (any Error).self) { try state.apply(report(), at: time) }
        #expect(state.nativeTabs == nil)
    }
    @Test func reorderAndReopenKeepUnresolvedAgeWithoutResolving() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        state.setControlAvailable(true)
        try state.apply(report(), at: time)
        let oldest = try #require(state.attention?.oldest)
        try state.apply(report(2, generation: 2, order: ["ses-c", "ses-b", "ses-a"]), at: time.addingTimeInterval(1))
        #expect(state.attention?.oldest == oldest)
        try state.apply(report(3, generation: 3, order: ["ses-a", "ses-c"]), at: time.addingTimeInterval(2))
        #expect(state.attention?.targets.count == 1)
        try state.apply(report(4, generation: 4), at: time.addingTimeInterval(3))
        #expect(state.attention?.oldest == oldest)
        try state.apply(report(5, generation: 4, requests: false), at: time.addingTimeInterval(4))
        #expect(state.attention?.targets.isEmpty == true)
    }
    @Test func heartbeatKeepsPresentationUntilCoordinatorChangesIt() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        state.setControlAvailable(true)
        try state.apply(report(), at: time)
        state.setPresentation(.external)
        try state.apply(report(2), at: time.addingTimeInterval(5))
        #expect(state.nativeTabs?.presentation == .external)
    }
    @Test func gapRetainsPendingButDisablesNavigationAndHiding() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        state.setControlAvailable(true)
        try state.apply(report(), at: time)
        state.monitoringGap()
        #expect(state.attention?.targets.count == 2)
        #expect(state.attention?.navigationAvailable == false)
        #expect(state.attention?.complete == false)
        #expect(state.nativeTabs?.snapshot.complete == false)
    }
    @Test func staleMalformedAndForeignReportsCannotReplaceValidState() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        try state.apply(report(), at: time)
        let old = state.nativeTabs
        var foreign = report(2); foreign.bridgeID = UUID()
        var duplicate = report(2); let first = duplicate.nativeTabs!.tabs[0]; duplicate.nativeTabs?.tabs.append(first)
        var cycle = report(2); cycle.tabAttention?.sessions = [.init(id: "ses-a", parentID: "ses-a")]
        var title = report(2); title.nativeTabs?.tabs[0].title = "bad\u{1B}title"
        var route = report(2); route.nativeTabs?.route = .session(.init("ses-b"))
        var backwards = report(2, generation: 0)
        backwards.tabAttention?.scopeGeneration = 0
        for value in [report(), foreign, duplicate, cycle, title, route, backwards] {
            #expect(throws: (any Error).self) { try state.apply(value, at: time) }
            #expect(state.nativeTabs == old)
        }
    }
    @Test func structuralChangeRequiresNewGenerationButTitleAndFlagsDoNot() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        try state.apply(report(), at: time)
        var title = report(2); title.nativeTabs?.tabs[0].title = "Renamed"
        try state.apply(title, at: time)
        #expect(state.nativeTabs?.snapshot.layoutGeneration == 1)
        #expect(state.nativeTabs?.reportSequence == 2)
        #expect(throws: (any Error).self) { try state.apply(report(3, order: ["ses-c", "ses-b", "ses-a"]), at: time) }
    }
    @Test func incompleteScopeRetainsLastKnownRequests() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        try state.apply(report(), at: time)
        var partial = report(2, requests: false)
        partial.tabAttention?.complete = false; partial.nativeTabs?.complete = false
        try state.apply(partial, at: time)
        #expect(state.attention?.targets.count == 2)
        #expect(state.attention?.navigationAvailable == false)
    }
    @Test func partialProjectionDoesNotEraseSelectedEvidenceOrKnownRequests() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        try state.apply(report(), at: time)
        var partial = report(2)
        partial.nativeTabs?.tabs = []; partial.nativeTabs?.complete = false
        partial.tabAttention?.rootSessionIDs = ["ses-a"]
        partial.tabAttention?.sessions = []; partial.tabAttention?.requests = []
        partial.tabAttention?.complete = false
        try state.apply(partial, at: time)
        #expect(state.attention?.targets.count == 2)
        #expect(state.nativeTabs?.snapshot.complete == false)
        try state.apply(report(3), at: time)
        #expect(state.nativeTabs?.snapshot.complete == true)
    }
    @Test func combinedUniqueSessionsAndRequestBudgetRejectOverflow() throws {
        var state = OpenCodeTabState(bridgeID: bridge)
        var overflow = report()
        overflow.tabAttention?.sessions += (0..<128).map { .init(id: "ses-extra-\($0)", parentID: "ses-a") }
        #expect(throws: (any Error).self) { try state.apply(overflow, at: time) }
    }
}
