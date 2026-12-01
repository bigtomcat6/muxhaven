import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite("OpenCode conversation status") struct OpenCodeConversationStatusTests {
    private let surface = UUID()

    private struct ProductionValidation {
        private var tabs: OpenCodeTabState
        private var bridge: OpenCodeBridgeState

        init(surface: UUID) {
            tabs = OpenCodeTabState(bridgeID: surface)
            bridge = OpenCodeBridgeState(launchID: surface, profile: .v2_1_4, providerVersion: "2.2.5")
            bridge.setTabControlAvailable(true)
        }

        mutating func apply(_ report: OpenCodeBridgeSnapshot, at date: Date) throws -> [ParsedSignal] {
            try tabs.apply(report, at: date)
            return try bridge.apply(report, at: date)
        }
    }

    private struct SignalCounts: Equatable {
        var starts = 0
        var results = 0
        var completions = 0
    }

    private func publish(_ report: OpenCodeBridgeSnapshot, validation: inout ProductionValidation,
                         tracker: inout TerminalStatusTracker, counts: inout SignalCounts,
                         at date: Date) throws {
        for signal in try validation.apply(report, at: date) {
            switch signal.signal {
            case .status(.executionStarted): counts.starts += 1
            case .turnResult: counts.results += 1
            case .status(.executionSucceeded), .status(.executionFailed), .status(.executionCancelled):
                counts.completions += 1
            default: break
            }
            tracker.apply(signal, at: date)
        }
    }

    private func tab(_ id: String) -> OpenCodeNativeTab {
        .init(sessionID: .init(id), title: id, active: false, busy: false, attention: false)
    }

    private func make(root: String = "ses_root", children: [String] = []) -> OpenCodeConversationStatus {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.2.5")
        status.setTabs([.init(sessionID: .init(root), title: "Root", active: true, busy: false, attention: false)],
                       route: .session(.init(root)))
        status.hydrate(family: [.init(id: root)] + children.map { .init(id: $0, parentID: root) },
                       active: [], permissions: [], forms: [])
        return status
    }

    private func decoded(_ json: String) throws -> OpenCodeV2Event {
        try #require(OpenCodeV2Decoding.event(Data(json.utf8)))
    }

    private func event(_ id: String, _ data: OpenCodeV2EventData, durable: OpenCodeV2EventDurable? = nil) -> OpenCodeV2Event {
        .init(id: id, created: Date(timeIntervalSince1970: 1), type: "test", data: data, location: nil, durable: durable)
    }

    private func execution(_ id: String, _ session: String, _ outcome: OpenCodeV2ExecutionOutcome,
                           reason: OpenCodeV2InterruptReason? = nil, seq: UInt64? = nil) -> OpenCodeV2Event {
        event(id, .execution(.init(sessionID: session, outcome: outcome, error: nil, reason: reason)),
              durable: seq.map { .init(aggregateID: session, seq: $0, version: 1) })
    }

    private func permission(_ id: String, _ session: String) -> OpenCodeV2PermissionRequest {
        .init(id: id, sessionID: session, action: "bash", resources: ["secret resource"], save: [], message: "secret message", toolID: nil)
    }

    private func form(_ id: String, owner: OpenCodeFormOwner) -> OpenCodePendingForm {
        .init(id: id, owner: owner, title: "secret title", presentation: .unsupported(reason: "external"))
    }

    @Test func reportPassesProductionValidation() throws {
        var status = make()
        var state = OpenCodeTabState(bridgeID: surface)
        try state.apply(status.report(), at: Date())
        do { let passed = status.apply(execution("evt_1", "ses_root", .started, seq: 1)); #expect(passed) }
        try state.apply(status.report(), at: Date())
        let report = status.report()
        #expect(report.revision == 3 && report.sdk == "v2" && report.providerVersion == "2.2.5")
        #expect(report.bridgeID == surface)
    }

    @Test func homeEligibilityRequiresCompleteHealthyStatus() throws {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.2.5")
        status.setTabs([], route: .home)
        #expect(status.report().nativeTabs?.canCreate == false)
        status.hydrate(family: [], active: [], permissions: [], forms: [])
        var validation = OpenCodeTabState(bridgeID: surface)
        let ready = status.report()
        #expect(ready.nativeTabs?.canCreate == true && ready.nativeTabs?.canReopen == false)
        try validation.apply(ready, at: Date())
        let incomplete = status.report(completeOverride: false)
        #expect(incomplete.nativeTabs?.canCreate == false && incomplete.nativeTabs?.canReopen == false)
        try validation.apply(incomplete, at: Date())
        status.gap()
        let lost = status.report()
        #expect(lost.nativeTabs?.canCreate == false && lost.nativeTabs?.canReopen == false)
        try validation.apply(lost, at: Date())
        status.hydrate(family: [], active: [], permissions: [], forms: [])
        let recovered = status.report()
        #expect(recovered.nativeTabs?.canCreate == true)
        try validation.apply(recovered, at: Date())
    }

    @Test func eligibilityAndClosedStackChangesFenceThePublishedLayout() throws {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.2.5")
        status.setTabs([], route: .home, canCreate: false)
        status.hydrate(family: [], active: [], permissions: [], forms: [])
        var validation = OpenCodeTabState(bridgeID: surface)
        let unavailable = status.report()
        #expect(unavailable.nativeTabs?.canCreate == false)
        try validation.apply(unavailable, at: Date())
        status.setTabs([], route: .home, canCreate: true, closedTabs: [.init("ses_a")])
        let ready = status.report()
        #expect(ready.nativeTabs?.canCreate == true && ready.nativeTabs?.canReopen == true)
        #expect(try #require(ready.nativeTabs).layoutGeneration > #require(unavailable.nativeTabs).layoutGeneration)
        try validation.apply(ready, at: Date())
        // The next reopen target changes even though both capability booleans stay true.
        status.setTabs([], route: .home, canCreate: true, closedTabs: [.init("ses_b")])
        let changedTarget = status.report()
        #expect(try #require(changedTarget.nativeTabs).layoutGeneration > #require(ready.nativeTabs).layoutGeneration)
        try validation.apply(changedTarget, at: Date())
        status.setTabs([], route: .home, canCreate: false, closedTabs: [.init("ses_b")])
        let disabled = status.report()
        #expect(disabled.nativeTabs?.canCreate == false && disabled.nativeTabs?.canReopen == false)
        #expect(try #require(disabled.nativeTabs).layoutGeneration > #require(changedTarget.nativeTabs).layoutGeneration)
        try validation.apply(disabled, at: Date())
    }

    @Test func broaderTUICompatibilityDoesNotAdvertiseConversationControls() {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.3.0")
        status.setTabs([], route: .home, canCreate: true, closedTabs: [.init("ses_a")])
        status.hydrate(family: [], active: [], permissions: [], forms: [])
        let report = status.report()
        #expect(report.nativeTabs?.canCreate == false && report.nativeTabs?.canReopen == false)
    }

    @Test func succeededProducesOutcome() {
        var status = make()
        _ = status.apply(execution("evt_1", "ses_root", .started, seq: 1))
        do { let passed = status.apply(execution("evt_2", "ses_root", .succeeded, seq: 2)); #expect(passed) }
        let report = status.report()
        #expect(report.outcome == .init(status: .completed, id: "v2:event:evt_2"))
        #expect(report.activity == .idle)
    }

    @Test func replayedOutcomeHasSameID() {
        var status = make()
        _ = status.apply(execution("evt_1", "ses_root", .started, seq: 1))
        _ = status.apply(execution("evt_2", "ses_root", .succeeded, seq: 2))
        let first = status.report().outcome
        _ = status.apply(execution("evt_2", "ses_root", .succeeded, seq: 2))
        do { let passed = status.report().outcome == first; #expect(passed) }
    }

    @Test func childExecutionDoesNotProduceRootOutcome() {
        var status = make(children: ["ses_child"])
        _ = status.apply(execution("evt_1", "ses_child", .started, seq: 1))
        do { let passed = status.report().activity == .working; #expect(passed) }
        _ = status.apply(execution("evt_2", "ses_child", .succeeded, seq: 2))
        do { let passed = status.report().outcome == nil; #expect(passed) }
    }

    @Test func otherSessionEventIgnored() {
        var status = make()
        do { let passed = !status.apply(execution("evt_1", "ses_other", .started)); #expect(passed) }
        do { let passed = status.report().activeSessionIDs.isEmpty; #expect(passed) }
    }

    @Test func idleReadProducesNoOutcome() {
        var status = make()
        status.hydrate(family: [.init(id: "ses_root")], active: [], permissions: [], forms: [])
        do { let passed = status.report().outcome == nil; #expect(passed) }
    }

    @Test func leavingActiveSetProducesNoOutcome() {
        var status = make()
        status.hydrate(family: [.init(id: "ses_root")], active: ["ses_root"], permissions: [], forms: [])
        do { let passed = status.report().activity == .working; #expect(passed) }
        status.hydrate(family: [.init(id: "ses_root")], active: [], permissions: [], forms: [])
        let report = status.report()
        #expect(report.activity == .idle && report.outcome == nil)
    }

    @Test func disconnectProducesNoOutcomeAndIncomplete() {
        var status = make()
        _ = status.apply(execution("evt_1", "ses_root", .started, seq: 1))
        status.gap()
        let report = status.report()
        #expect(!report.complete && report.outcome == nil)
        _ = status.apply(execution("evt_2", "ses_root", .succeeded, seq: 2))
        do { let passed = status.report().outcome == nil; #expect(passed) }
    }

    @Test func nonUserInterruptIsAGapNotAResult() {
        // A server handoff, supersession and inactivity lose evidence; they are
        // not a cancelled, failed or successful turn.
        for reason in [OpenCodeV2InterruptReason.shutdown, .superseded, .inactivity] {
            var status = make()
            let started = status.apply(execution("evt_1", "ses_root", .started, seq: 1))
            let interrupted = status.apply(execution(
                "evt_2", "ses_root", .interrupted, reason: reason, seq: 2
            ))
            let report = status.report()
            #expect(started && interrupted, "\(reason)")
            #expect(!report.complete && report.outcome == nil, "\(reason)")
            #expect(report.activeSessionIDs.isEmpty, "\(reason)")
        }
    }

    @Test func firstTokenDoesNotRegisterAStartedStep() throws {
        var status = make()
        let firstToken = try decoded("""
        {"id":"evt_first_token","created":2,"type":"session.step.first-token",
         "data":{"sessionID":"ses_root","assistantMessageID":"msg_a"},
         "durable":{"aggregateID":"ses_root","seq":1,"version":1}}
        """)
        let changed = status.apply(firstToken)
        #expect(!changed)
        let report = status.report()
        #expect(report.activeSessionIDs.isEmpty)
        #expect(report.activity == .idle)
        #expect(report.outcome == nil)
    }

    @Test func userInterruptIsCancelled() {
        var status = make()
        _ = status.apply(execution("evt_1", "ses_root", .started, seq: 1))
        _ = status.apply(execution("evt_2", "ses_root", .interrupted, reason: .user, seq: 2))
        do { let passed = status.report().outcome == .init(status: .cancelled, id: "v2:event:evt_2"); #expect(passed) }
    }

    @Test func sequenceStrictlyIncreases() {
        var status = make()
        let first = status.report().sequence
        do { let passed = status.report().sequence > first; #expect(passed) }
    }

    @Test func staleReorderedEventDoesNotRegressActivity() {
        var status = make()
        _ = status.apply(execution("evt_2", "ses_root", .started, seq: 5))
        do { let passed = !status.apply(execution("evt_1", "ses_root", .succeeded, seq: 4)); #expect(passed) }
        let report = status.report()
        #expect(report.activity == .working && report.outcome == nil)
    }

    @Test func permissionRequestAppearsWithRoot() throws {
        var status = make(children: ["ses_child"])
        do { let passed = status.apply(event("evt_1", .permissionAsked(permission("per_1", "ses_child")))); #expect(passed) }
        let report = status.report()
        #expect(report.tabAttention?.requests == [.init(id: "per_1", kind: .permission, sessionID: "ses_child", rootSessionID: "ses_root")])
        var state = OpenCodeTabState(bridgeID: surface)
        try state.apply(report, at: Date())
        do { let passed = status.apply(event("evt_2", .permissionReplied(.init(sessionID: "ses_child", requestID: "per_1", decision: .once)))); #expect(passed) }
        do { let passed = status.report().tabAttention?.requests.isEmpty == true; #expect(passed) }
    }

    @Test func reportContainsNoTranscriptText() throws {
        var status = make()
        _ = status.apply(event("evt_1", .permissionAsked(permission("per_1", "ses_root"))))
        let json = String(decoding: try JSONEncoder().encode(status.report()), as: UTF8.self)
        #expect(!json.contains("secret"))
    }

    @Test func globalFormDoesNotCreateRootAttention() {
        var status = make()
        do { let passed = !status.apply(event("evt_1", .formCreated(.init(form: form("frm_1", owner: .global))))); #expect(passed) }
        status.hydrate(family: [.init(id: "ses_root")], active: [], permissions: [],
                       forms: [form("frm_2", owner: .unknown("x")), form("frm_3", owner: .session(.init("ses_other")))])
        let report = status.report()
        #expect(report.requests.isEmpty && report.tabAttention?.requests.isEmpty == true)
    }

    @Test func hydratedUnselectedChildRequestsProduceRootAttentionWithoutOutcome() throws {
        var status = make(children: ["ses_child"])
        status.hydrate(family: [.init(id: "ses_root"), .init(id: "ses_child", parentID: "ses_root")], active: [],
                       permissions: [permission("per_1", "ses_child").pendingPermission],
                       forms: [form("frm_1", owner: .session(.init("ses_child")))])
        let report = status.report()
        #expect(Set(report.tabAttention?.requests.map(\.id) ?? []) == ["per_1", "frm_1"])
        #expect(report.tabAttention?.requests.allSatisfy { $0.rootSessionID == "ses_root" && $0.sessionID == "ses_child" } == true)
        #expect(report.outcome == nil)
        var state = OpenCodeTabState(bridgeID: surface)
        try state.apply(report, at: Date())
    }

    @Test func historicalIdleNeverCreatesOutcome() {
        var status = make()
        do { let passed = !status.apply(execution("evt_old", "ses_root", .succeeded, seq: 1)); #expect(passed) }
        do { let passed = status.report().outcome == nil; #expect(passed) }
        #expect(status.report().complete)
    }

    @Test func completionCannotLeakAcrossRootsOrHome() throws {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.2.5")
        status.setTabs([tab("ses_a"), tab("ses_b")], route: .session(.init("ses_a")))
        status.hydrate(family: [.init(id: "ses_a"), .init(id: "ses_b")], active: [], permissions: [], forms: [])
        var validation = ProductionValidation(surface: surface)
        var tracker = TerminalStatusTracker()
        var counts = SignalCounts()
        let date = Date(timeIntervalSince1970: 100)

        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)
        #expect(counts == SignalCounts())
        let started = status.apply(execution("evt_a_start", "ses_a", .started, seq: 1))
        #expect(started)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)
        #expect(counts == SignalCounts(starts: 1))
        let ended = status.apply(execution("evt_a_end", "ses_a", .succeeded, seq: 2))
        #expect(ended)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)
        #expect(counts == SignalCounts(starts: 1, results: 1, completions: 1))
        #expect(tracker.current.lastTurnResult?.outcome == "v2:event:evt_a_end")
        let completed = counts

        status.setTabs([tab("ses_a"), tab("ses_b")], route: .session(.init("ses_b")))
        let other = status.report()
        #expect(other.rootSessionID == "ses_b" && other.outcome == nil && other.turnID == nil)
        try publish(other, validation: &validation, tracker: &tracker, counts: &counts, at: date.addingTimeInterval(1))
        #expect(counts == completed)

        status.setTabs([tab("ses_a"), tab("ses_b")], route: .home)
        let home = status.report()
        #expect(home.rootSessionID == nil && home.outcome == nil && home.turnID == nil)
        try publish(home, validation: &validation, tracker: &tracker, counts: &counts, at: date.addingTimeInterval(2))
        #expect(counts == completed)

        status.setTabs([tab("ses_a"), tab("ses_b")], route: .session(.init("ses_a")))
        let reselected = status.report()
        #expect(reselected.outcome == nil && reselected.turnID == nil)
        try publish(reselected, validation: &validation, tracker: &tracker, counts: &counts,
                    at: date.addingTimeInterval(3))
        #expect(counts == completed)

        let resumedStart = status.apply(execution("evt_a_new", "ses_a", .started, seq: 3))
        #expect(resumedStart)
        let resumed = status.report()
        #expect(resumed.outcome == nil && resumed.turnID == "v2:execution:evt_a_new")
        #expect(resumed.activity == .working)
        try publish(resumed, validation: &validation, tracker: &tracker, counts: &counts,
                    at: date.addingTimeInterval(4))
        #expect(counts == SignalCounts(starts: completed.starts + 1, results: completed.results,
                                       completions: completed.completions))
    }

    @Test func removingTabPrunesCurrentBadgeEvidence() {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.2.5")
        status.setTabs([tab("ses_a"), tab("ses_b")], route: .session(.init("ses_a")))
        status.hydrate(family: [.init(id: "ses_a"), .init(id: "ses_b")], active: [], permissions: [], forms: [])
        _ = status.apply(execution("evt_a_start", "ses_a", .started, seq: 1))
        _ = status.apply(execution("evt_a_end", "ses_a", .succeeded, seq: 2))
        #expect(status.report().outcome != nil)

        status.setTabs([tab("ses_b")], route: .session(.init("ses_b")))
        #expect(status.report().outcome == nil)
        status.setTabs([tab("ses_a"), tab("ses_b")], route: .session(.init("ses_a")))
        let report = status.report()
        #expect(report.outcome == nil && report.turnID == nil)
    }

    @Test func newExecutionClearsCurrentOutcomeWithoutDeletingHistory() throws {
        var status = make()
        var validation = ProductionValidation(surface: surface)
        var tracker = TerminalStatusTracker()
        let date = Date(timeIntervalSince1970: 100)

        func apply(_ report: OpenCodeBridgeSnapshot, at date: Date) throws {
            for signal in try validation.apply(report, at: date) { tracker.apply(signal, at: date) }
        }

        let started = status.apply(execution("evt_old_start", "ses_root", .started, seq: 1))
        #expect(started)
        try apply(status.report(), at: date)
        let ended = status.apply(execution("evt_old_end", "ses_root", .succeeded, seq: 2))
        #expect(ended)
        try apply(status.report(), at: date)
        #expect(tracker.current.lastTurnResult?.outcome == "v2:event:evt_old_end")

        let resumed = status.apply(execution("evt_new_start", "ses_root", .started, seq: 3))
        #expect(resumed)
        let report = status.report()
        #expect(report.outcome == nil && report.turnID == "v2:execution:evt_new_start")
        try apply(report, at: date.addingTimeInterval(1))
        #expect(tracker.current.agent == .working)
        #expect(tracker.current.lastTurnResult?.outcome == "v2:event:evt_old_end")
    }

    @Test func missingExecutionDurableFailsClosed() throws {
        var status = make()
        var validation = ProductionValidation(surface: surface)
        var tracker = TerminalStatusTracker()
        var counts = SignalCounts()
        let date = Date(timeIntervalSince1970: 100)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)
        #expect(tracker.current.monitoring == .live)

        let start = try decoded("""
        {"id":"evt_missing","created":1000,"type":"session.execution.started",
         "data":{"sessionID":"ses_root"}}
        """)
        let due = status.apply(start)
        #expect(due)
        let lost = status.report()
        #expect(lost.outcome == nil && !lost.complete)
        if due {
            try publish(lost, validation: &validation, tracker: &tracker, counts: &counts,
                        at: date.addingTimeInterval(1))
        }
        #expect(tracker.current.monitoring == .lost)

        let end = try decoded("""
        {"id":"evt_end","created":2000,"type":"session.execution.succeeded",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_root","seq":1,"version":1}}
        """)
        _ = status.apply(end)
        let report = status.report()
        #expect(report.outcome == nil && !report.complete)
    }

    @Test func foreignExecutionAggregateFailsClosedWithoutCompleting() throws {
        var status = make()
        var validation = ProductionValidation(surface: surface)
        var tracker = TerminalStatusTracker()
        var counts = SignalCounts()
        let date = Date(timeIntervalSince1970: 100)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)
        let start = try decoded("""
        {"id":"evt_start","created":1000,"type":"session.execution.started",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_root","seq":1,"version":1}}
        """)
        let acceptedStart = status.apply(start)
        #expect(acceptedStart)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)
        let end = try decoded("""
        {"id":"evt_end","created":2000,"type":"session.execution.succeeded",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_other","seq":2,"version":1}}
        """)
        let due = status.apply(end)
        #expect(due)
        let report = status.report()
        #expect(report.outcome == nil && !report.complete)
        #expect(report.activeSessionIDs == ["ses_root"])
        if due {
            try publish(report, validation: &validation, tracker: &tracker, counts: &counts,
                        at: date.addingTimeInterval(1))
        }
        #expect(tracker.current.monitoring == .lost)
    }

    @Test func unsupportedExecutionDurableVersionFailsClosed() throws {
        var status = make()
        var validation = ProductionValidation(surface: surface)
        var tracker = TerminalStatusTracker()
        var counts = SignalCounts()
        let date = Date(timeIntervalSince1970: 100)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)
        let start = try decoded("""
        {"id":"evt_start","created":1000,"type":"session.execution.started",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_root","seq":1,"version":2}}
        """)
        let due = status.apply(start)
        #expect(due)
        let lost = status.report()
        #expect(!lost.complete)
        if due {
            try publish(lost, validation: &validation, tracker: &tracker, counts: &counts,
                        at: date.addingTimeInterval(1))
        }
        #expect(tracker.current.monitoring == .lost)
        let end = try decoded("""
        {"id":"evt_end","created":2000,"type":"session.execution.succeeded",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_root","seq":2,"version":1}}
        """)
        _ = status.apply(end)
        #expect(status.report().outcome == nil)
    }

    @Test func staleDecodedEndCannotCompleteANewStart() throws {
        var status = make()
        let start = try decoded("""
        {"id":"evt_start","created":1000,"type":"session.execution.started",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_root","seq":5,"version":1}}
        """)
        let acceptedStart = status.apply(start)
        #expect(acceptedStart)
        let end = try decoded("""
        {"id":"evt_end","created":2000,"type":"session.execution.succeeded",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_root","seq":5,"version":1}}
        """)
        let acceptedEnd = status.apply(end)
        #expect(!acceptedEnd)
        let report = status.report()
        #expect(report.outcome == nil && report.complete && report.activity == .working)
    }

    @Test func cursorExhaustionPublishesLossThenAuthoritativeHydrateRecovers() throws {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.2.5")
        status.setTabs([tab("ses_root")], route: .session(.init("ses_root")))
        var family = [OpenCodeBridgeSnapshot.Session(id: "ses_root")]
        family.append(contentsOf: (0..<128).map { OpenCodeBridgeSnapshot.Session(id: "ses_other_\($0)") })
        status.hydrate(family: family, active: [], permissions: [], forms: [])

        var validation = ProductionValidation(surface: surface)
        var tracker = TerminalStatusTracker()
        var counts = SignalCounts()
        let date = Date(timeIntervalSince1970: 100)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts, at: date)

        let rootStart = status.apply(execution("evt_root", "ses_root", .started, seq: 1))
        #expect(rootStart)
        #expect(status.report().turnID == "v2:execution:evt_root")
        for index in 0..<127 {
            let accepted = status.apply(execution("evt_other_\(index)", "ses_other_\(index)", .started, seq: 1))
            #expect(accepted)
        }

        let capped = status.apply(execution("evt_cap", "ses_other_127", .started, seq: 1))
        #expect(capped)
        let lost = status.report()
        #expect(!lost.complete && lost.outcome == nil && lost.turnID == nil)
        if capped {
            try publish(lost, validation: &validation, tracker: &tracker, counts: &counts,
                        at: date.addingTimeInterval(1))
        }
        #expect(tracker.current.monitoring == .lost)

        let foreign = try decoded("""
        {"id":"evt_foreign","created":2000,"type":"session.execution.started",
         "data":{"sessionID":"ses_foreign"}}
        """)
        let foreignDue = status.apply(foreign)
        #expect(!foreignDue)
        #expect(!status.report().complete)

        status.hydrate(family: [.init(id: "ses_root")], active: [], permissions: [], forms: [])
        let recovered = status.report()
        #expect(recovered.complete && recovered.outcome == nil && recovered.turnID == nil)
        try publish(recovered, validation: &validation, tracker: &tracker, counts: &counts,
                    at: date.addingTimeInterval(2))
        #expect(tracker.current.monitoring == .live)

        let newStart = status.apply(execution("evt_new", "ses_root", .started, seq: 2))
        #expect(newStart)
        try publish(status.report(), validation: &validation, tracker: &tracker, counts: &counts,
                    at: date.addingTimeInterval(3))
        #expect(counts == SignalCounts(starts: 1))
    }

    @Test func optionalRequestDurableMetadataIsNotOverconstrained() throws {
        var status = make()
        let asked = try decoded("""
        {"id":"evt_perm","created":1000,"type":"permission.asked",
         "data":{"sessionID":"ses_root","id":"per_1","action":"bash","resources":["ls"]},
         "durable":{"aggregateID":"ses_root","seq":1,"version":3}}
        """)
        let accepted = status.apply(asked)
        #expect(accepted)
        let report = status.report()
        #expect(report.complete && report.requests.map(\.id) == ["per_1"])
    }

    @Test func foreignInvalidEvidenceCannotChangeMonitoring() throws {
        var status = make()
        let foreign = try decoded("""
        {"id":"evt_foreign","created":1000,"type":"session.execution.started",
         "data":{"sessionID":"ses_other"}}
        """)
        let accepted = status.apply(foreign)
        #expect(!accepted)
        #expect(status.report().complete)
    }

    @Test func stepStartedAfterRetryResumesWorking() throws {
        var status = make()
        let start = try decoded("""
        {"id":"evt_start","created":1000,"type":"session.execution.started",
         "data":{"sessionID":"ses_root"},
         "durable":{"aggregateID":"ses_root","seq":1,"version":1}}
        """)
        let retry = try decoded("""
        {"id":"evt_retry","created":2000,"type":"session.retry.scheduled",
         "data":{"sessionID":"ses_root","assistantMessageID":"msg_1","attempt":2,"at":3000,
                 "error":{"type":"provider","message":"again"}},
         "durable":{"aggregateID":"ses_root","seq":2,"version":1}}
        """)
        let step = try decoded("""
        {"id":"evt_step","created":3000,"type":"session.step.started",
         "data":{"sessionID":"ses_root","assistantMessageID":"msg_1","agent":"build",
                 "model":{"providerID":"anthropic","id":"claude"},"started":3000},
         "durable":{"aggregateID":"ses_root","seq":3,"version":1}}
        """)
        let started = status.apply(start)
        #expect(started)
        let retried = status.apply(retry)
        #expect(retried)
        #expect(status.report().activity == .retrying)
        let stepped = status.apply(step)
        #expect(stepped)
        let report = status.report()
        #expect(report.activity == .working && report.outcome == nil)
    }

    @Test func hydrateKeepsSameRequestIDPerOwner() throws {
        var status = make(children: ["ses_a", "ses_b"])
        status.hydrate(family: [.init(id: "ses_root"), .init(id: "ses_a", parentID: "ses_root"),
                                .init(id: "ses_b", parentID: "ses_root")],
                       active: [],
                       permissions: [permission("per_shared", "ses_a").pendingPermission,
                                     permission("per_shared", "ses_b").pendingPermission],
                       forms: [form("frm_shared", owner: .session(.init("ses_a"))),
                               form("frm_shared", owner: .session(.init("ses_b")))])
        let report = status.report()
        #expect(report.tabAttention?.requests.count == 4)
        var tabs = OpenCodeTabState(bridgeID: surface)
        try tabs.apply(report, at: Date())
        #expect(tabs.attention?.targets.count == 4)
        #expect(Set(tabs.attention?.targets.map { $0.key.sessionID.rawValue } ?? []) == ["ses_a", "ses_b"])
    }

    @Test func samePermissionIDAcrossOwnersSurvivesReply() throws {
        var status = make(children: ["ses_a", "ses_b"])
        var tabs = OpenCodeTabState(bridgeID: surface)
        let date = Date(timeIntervalSince1970: 100)
        let askedA = status.apply(event("evt_pa", .permissionAsked(permission("per_shared", "ses_a"))))
        #expect(askedA)
        try tabs.apply(status.report(), at: date)
        let askedB = status.apply(event("evt_pb", .permissionAsked(permission("per_shared", "ses_b"))))
        #expect(askedB)
        let both = status.report()
        #expect(both.tabAttention?.requests.map(\.sessionID).sorted() == ["ses_a", "ses_b"])
        try tabs.apply(both, at: date.addingTimeInterval(1))
        #expect(tabs.attention?.targets.count == 2)
        let repliedA = status.apply(event("evt_pr", .permissionReplied(.init(
            sessionID: "ses_a", requestID: "per_shared", decision: .once
        ))))
        #expect(repliedA)
        let after = status.report()
        #expect(after.tabAttention?.requests.map(\.sessionID) == ["ses_b"])
        try tabs.apply(after, at: date.addingTimeInterval(2))
        #expect(tabs.attention?.targets.map(\.key.sessionID) == [.init("ses_b")])
    }

    @Test func sameFormIDAcrossOwnersSurvivesReplyAndCancel() throws {
        var status = make(children: ["ses_a", "ses_b"])
        var tabs = OpenCodeTabState(bridgeID: surface)
        let date = Date(timeIntervalSince1970: 100)
        let createdA = status.apply(event("evt_fa", .formCreated(.init(
            form: form("frm_shared", owner: .session(.init("ses_a")))
        ))))
        #expect(createdA)
        try tabs.apply(status.report(), at: date)
        let createdB = status.apply(event("evt_fb", .formCreated(.init(
            form: form("frm_shared", owner: .session(.init("ses_b")))
        ))))
        #expect(createdB)
        let both = status.report()
        #expect(both.tabAttention?.requests.map(\.sessionID).sorted() == ["ses_a", "ses_b"])
        try tabs.apply(both, at: date.addingTimeInterval(1))
        #expect(tabs.attention?.targets.count == 2)
        let repliedA = status.apply(event("evt_fr", .formReplied(.init(
            owner: .session(.init("ses_a")), formID: "frm_shared"
        ))))
        #expect(repliedA)
        var after = status.report()
        #expect(after.tabAttention?.requests.map(\.sessionID) == ["ses_b"])
        try tabs.apply(after, at: date.addingTimeInterval(2))
        #expect(tabs.attention?.targets.map(\.key.sessionID) == [.init("ses_b")])

        let recreatedA = status.apply(event("evt_fa2", .formCreated(.init(
            form: form("frm_shared", owner: .session(.init("ses_a")))
        ))))
        #expect(recreatedA)
        try tabs.apply(status.report(), at: date.addingTimeInterval(3))
        let cancelledA = status.apply(event("evt_fc", .formCancelled(.init(
            owner: .session(.init("ses_a")), formID: "frm_shared"
        ))))
        #expect(cancelledA)
        after = status.report()
        #expect(after.tabAttention?.requests.map(\.sessionID) == ["ses_b"])
        try tabs.apply(after, at: date.addingTimeInterval(4))
        #expect(tabs.attention?.targets.map(\.key.sessionID) == [.init("ses_b")])
    }

    @Test func homeRoutePassesProductionValidation() throws {
        var status = OpenCodeConversationStatus(surfaceID: surface, version: "2.2.5")
        status.setTabs([.init(sessionID: .init("ses_root"), title: "Root", active: false, busy: false, attention: false)], route: .home)
        status.hydrate(family: [], active: [], permissions: [], forms: [])
        var state = OpenCodeTabState(bridgeID: surface)
        try state.apply(status.report(), at: Date())
    }
}
