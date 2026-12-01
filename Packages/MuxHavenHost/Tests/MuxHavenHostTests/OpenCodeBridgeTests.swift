import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing
import Synchronization

struct OpenCodeBridgeTests {
    private let launch = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let date = Date(timeIntervalSince1970: 1000)

    private func report(sequence: UInt64 = 1, generation: UInt64 = 1, root: String = "ses-a",
                        activity: AgentStatus = .working, complete: Bool = true,
                        requests: [OpenCodeBridgeSnapshot.Request] = [],
                        outcome: OpenCodeBridgeSnapshot.Outcome? = nil) -> OpenCodeBridgeSnapshot {
        OpenCodeBridgeSnapshot(bridgeID: launch, sequence: sequence, selectionGeneration: generation,
            selectedSessionID: root, rootSessionID: root, activity: activity, complete: complete,
            sessions: [.init(id: root), .init(id: "ses-child", parentID: root)], requests: requests, outcome: outcome)
    }

    private func apply(_ values: [ParsedSignal]) -> TerminalStatus {
        var tracker = TerminalStatusTracker()
        for value in values { tracker.apply(value, at: date) }
        return tracker.current
    }

    private func withUpstream(_ connected: Bool, _ value: OpenCodeBridgeSnapshot) throws -> OpenCodeBridgeSnapshot {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        object["upstreamConnected"] = connected
        return try JSONDecoder().decode(OpenCodeBridgeSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test func upstreamLossDiffersFromAnIncompleteConnectedSnapshot() throws {
        for connected in [true, false] {
            var bridge = OpenCodeBridgeState(launchID: launch)
            let snapshot = try withUpstream(connected, report(complete: false))
            let status = apply(try bridge.apply(snapshot, at: date))
            #expect(status.monitoring == .lost)
            #expect(status.evidence?.ignoredReason == (connected ? .snapshotIncomplete : .monitoringGap))
            #expect(status.lastTurnResult == nil)
        }
    }

    @Test func completeSnapshotCannotClaimDisconnectedUpstream() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        let value = try withUpstream(false, report())
        #expect(throws: (any Error).self) { try bridge.apply(value, at: date) }
        #expect(bridge.rootSession == nil)
    }

    @Test func ingressFailureReplacesEarlierIncompleteEvidence() throws {
        let queue = DispatchQueue(label: "ingress-health-evidence")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
            var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
            context.bridgeID = launch
            router.receive(.openCodeStart(port: 12103, context: context), at: date)
            router.receive(try JSONEncoder().encode(report(complete: false)), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.evidence?.ignoredReason == .snapshotIncomplete)
            router.ingressLost()
            #expect(router.activity?.status.evidence?.ignoredReason == .monitoringGap)
            #expect(router.activity?.status.monitoring == .lost)
            router.terminalEnded()
        }
    }

    @Test func incompleteReportsRenewTransportLeaseButStaleReportsDoNot() throws {
        let clock = Mutex(ContinuousClock.now)
        let queue = DispatchQueue(label: "incomplete-lease")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, now: { clock.withLock { $0 } }, onChange: {})
            var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
            context.bridgeID = launch
            router.receive(.openCodeStart(port: 12103, context: context), at: date)
            router.receive(try JSONEncoder().encode(report()), from: .openCodePlugin, at: date)
            clock.withLock { $0 = $0.advanced(by: .seconds(10)) }
            let incomplete = try withUpstream(true, report(sequence: 2, complete: false))
            router.receive(try JSONEncoder().encode(incomplete), from: .openCodePlugin, at: date)
            clock.withLock { $0 = $0.advanced(by: .seconds(10)) }
            router.checkBridgeHealth(at: clock.withLock { $0 })
            #expect(router.activity?.status.evidence?.ignoredReason == .snapshotIncomplete)
            #expect(router.activity?.status.monitoring == .lost)
            // A replay cannot extend the valid report receipt lease.
            router.receive(try JSONEncoder().encode(incomplete), from: .openCodePlugin, at: date)
            clock.withLock { $0 = $0.advanced(by: .seconds(6)) }
            router.checkBridgeHealth(at: clock.withLock { $0 })
            #expect(router.activity?.status.evidence?.ignoredReason == .monitoringGap)
            router.terminalEnded()
        }
    }

    @Test func v2ReportRequiresMatchingLaunchVersionAndSchema() throws {
        var bridge = OpenCodeBridgeState(launchID: launch, profile: .v2_1_4)
        #expect(throws: (any Error).self) { try bridge.apply(report(), at: date) }
        var value = report(); value.sdk = "v2"; value.revision = 2; value.providerVersion = "2.1.5"
        #expect(throws: (any Error).self) { try bridge.apply(value, at: date) }
        value.providerVersion = "2.1.4"
        _ = try bridge.apply(value, at: date)
        var legacy = OpenCodeBridgeState(launchID: launch)
        #expect(throws: (any Error).self) { try legacy.apply(value, at: date) }
        _ = try legacy.apply(report(), at: date)
    }

    @Test func v220ReportsCannotCrossAnOlderLaunchAndPreservePendingAttention() throws {
        let queue = DispatchQueue(label: "v220-report-test")
        var value = report(activity: .waitingForInput, requests: [.init(id: "p", kind: "permission", sessionID: "ses-a")])
        value.sdk = "v2"; value.revision = 2
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue)
            var context = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home")
            context.profile = .v2_1_4; context.reportedVersion = "2.2.0"; context.bridgeID = launch
            router.receive(.openCodeStartV2(context: context), at: date)
            value.providerVersion = "2.1.4"
            router.receive(try JSONEncoder().encode(value), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.evidence?.ignoredReason == .unsupportedSchema)
            value.providerVersion = "2.2.0"; value.sequence = 2
            router.receive(try JSONEncoder().encode(value), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.agent == .waitingForInput)
            #expect(router.activity?.status.evidence?.pendingRequests == 1)
            #expect(router.activity?.status.boundSession == HarnessSessionID("ses-a"))
            router.terminalEnded()
        }
    }

    @Test func rootSelectionAndMultipleChildRequestsStayScoped() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        let requests: [OpenCodeBridgeSnapshot.Request] = [.init(id: "p", kind: "permission", sessionID: "ses-child"),
            .init(id: "q", kind: "question", sessionID: "ses-a")]
        let status = apply(try bridge.apply(report(activity: .waitingForInput, requests: requests), at: date))
        #expect(status.boundSession == HarnessSessionID("ses-a"))
        #expect(status.agent == .waitingForInput)
        #expect(status.evidence?.pendingRequests == 2)
        #expect(status.evidence?.source == .openCodeTUI)
    }

    @Test func negotiatedProjectionKeepsOwnerDistinctRequestIDsAndSelectedResult() throws {
        var bridge = OpenCodeBridgeState(launchID: launch, profile: .v2_1_4, providerVersion: "2.2.0")
        bridge.setTabControlAvailable(true)
        var value = report(activity: .waitingForInput, requests: [
            .init(id: "same", kind: "permission", sessionID: "ses-a"),
            .init(id: "same", kind: "permission", sessionID: "ses-child")])
        value.sdk = "v2"; value.revision = 3; value.providerVersion = "2.2.0"
        value.turnID = "v2:execution:evt_turn"; value.outcome = .init(status: .completed, id: "v2:event:evt_result")
        value.nativeTabs = .init(layoutGeneration: 1, enabled: true, route: .session(.init("ses-a")),
            tabs: [.init(sessionID: .init("ses-a"), title: "Fixture", active: true, busy: false, attention: true)],
            canCreate: true, canReopen: false, complete: true)
        value.tabAttention = .init(scopeGeneration: 1, rootSessionIDs: ["ses-a"], sessions: value.sessions,
            requests: value.requests.map { .init(id: $0.id, kind: .permission, sessionID: $0.sessionID, rootSessionID: "ses-a") }, complete: true)
        var tracker = TerminalStatusTracker()
        for signal in try bridge.apply(value, at: date) { tracker.apply(signal, at: date) }
        #expect(bridge.attention?.targets.count == 2)
        #expect(tracker.current.boundSession == .init("ses-a"))
        let result = tracker.current.lastTurnResult
        #expect(result?.outcome == "v2:event:evt_result")
        value.sequence = 2; value.requests.removeFirst(); value.tabAttention?.requests.removeFirst()
        for signal in try bridge.apply(value, at: date.addingTimeInterval(1)) { tracker.apply(signal, at: date.addingTimeInterval(1)) }
        #expect(bridge.attention?.targets.map(\.key.sessionID) == [.init("ses-child")])
        #expect(bridge.rootSession == .init("ses-a"))
        #expect(tracker.current.lastTurnResult == result)
        value.sequence = 3; value.requests += value.requests
        #expect(throws: (any Error).self) { try bridge.apply(value, at: date) }
    }

    @Test func idleSnapshotDoesNotSynthesizeSuccess() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        let status = apply(try bridge.apply(report(activity: .idle), at: date))
        #expect(status.agent == .idle)
        #expect(status.lastTurnResult == nil)
    }

    @Test func duplicateAndOlderSelectionCannotOverwriteCurrentActivity() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        _ = try bridge.apply(report(sequence: 1, generation: 1), at: date)
        _ = try bridge.apply(report(sequence: 2, generation: 2, root: "ses-b"), at: date)
        #expect(throws: (any Error).self) { try bridge.apply(report(sequence: 3, generation: 1, activity: .idle), at: date) }
        #expect(throws: (any Error).self) { try bridge.apply(report(sequence: 2, generation: 2, root: "ses-b", activity: .idle), at: date) }
        #expect(bridge.rootSession == HarnessSessionID("ses-b"))
        #expect(try bridge.apply(report(sequence: 4, generation: 3), at: date).contains { $0.signal == .bindSession(HarnessSessionID("ses-a")) })
    }

    @Test func foreignInvocationAndForeignRequestsAreRejectedBeforeBinding() {
        var bridge = OpenCodeBridgeState(launchID: UUID())
        #expect(throws: (any Error).self) { try bridge.apply(report(), at: date) }
        #expect(bridge.rootSession == nil)
        bridge = OpenCodeBridgeState(launchID: launch)
        #expect(throws: (any Error).self) {
            try bridge.apply(report(activity: .waitingForInput,
                requests: [.init(id: "foreign", kind: "permission", sessionID: "ses-other")]), at: date)
        }
        #expect(bridge.rootSession == nil)
    }

    @Test func incompleteOrCyclicGraphCannotAuthorizeIdle() {
        var bridge = OpenCodeBridgeState(launchID: launch)
        let status = apply((try? bridge.apply(report(activity: .idle, complete: false), at: date)) ?? [])
        #expect(status.monitoring != .live)
        var cyclic = report(activity: .idle)
        cyclic.sessions = [.init(id: "ses-a", parentID: "ses-child"), .init(id: "ses-child", parentID: "ses-a")]
        #expect(throws: (any Error).self) { try bridge.apply(cyclic, at: date) }
    }

    @Test func resultIsEmittedOnceAndNewWorkRetainsItAsHistory() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        let outcome = OpenCodeBridgeSnapshot.Outcome(status: .completed, id: "message:reply-a")
        var tracker = TerminalStatusTracker()
        for signal in try bridge.apply(report(activity: .idle, outcome: outcome), at: date) { tracker.apply(signal, at: date) }
        #expect(tracker.current.agent == .completed)
        let duplicate = try bridge.apply(report(sequence: 2, activity: .idle, outcome: outcome), at: date)
        #expect(!duplicate.contains { $0.signal == .status(.executionSucceeded) })
        for signal in try bridge.apply(report(sequence: 3, activity: .working, outcome: outcome), at: date) { tracker.apply(signal, at: date) }
        #expect(tracker.current.agent == .working)
        #expect(tracker.current.lastTurnResult?.outcome == "message:reply-a")
    }

    @Test func aRootResultIsRecordedWhileDescendantsAreStillActive() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        let outcome = OpenCodeBridgeSnapshot.Outcome(status: .completed, id: "message:root-finished")
        var snapshot = report(activity: .working, outcome: outcome)
        snapshot.activeSessionIDs = ["ses-child"]
        let signals = try bridge.apply(snapshot, at: date)
        let status = apply(signals)
        #expect(status.agent == .working)
        #expect(status.lastTurnResult?.outcome == "message:root-finished")
        #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test func backgroundRunningTabKeepsSelectedIdleActivityWorkingUntilLastTabStops() throws {
        var bridge = OpenCodeBridgeState(launchID: launch, profile: .v2_1_4, providerVersion: "2.2.0")
        bridge.setTabControlAvailable(true)
        func nativeReport(sequence: UInt64, generation: UInt64, layout: UInt64, selected: String,
                          activity: AgentStatus, busy: Set<String>, tabs: [String]) -> OpenCodeBridgeSnapshot {
            var value = report(sequence: sequence, generation: generation, root: selected, activity: activity)
            value.sdk = "v2"; value.revision = 3; value.providerVersion = "2.2.0"
            value.nativeTabs = .init(layoutGeneration: layout, enabled: true,
                route: .session(.init(selected)),
                tabs: tabs.map { .init(sessionID: .init($0), title: $0, active: $0 == selected,
                    busy: busy.contains($0), attention: false) },
                canCreate: true, canReopen: false, complete: true)
            value.tabAttention = .init(scopeGeneration: layout, rootSessionIDs: tabs,
                sessions: tabs.map { .init(id: $0) }, requests: [], complete: true)
            return value
        }
        var tracker = TerminalStatusTracker()
        func consume(_ value: OpenCodeBridgeSnapshot, at time: Date) throws {
            for signal in try bridge.apply(value, at: time) { tracker.apply(signal, at: time) }
        }
        // A is running in the background; switching to idle B must not release A's work.
        try consume(nativeReport(sequence: 1, generation: 1, layout: 1, selected: "ses-a", activity: .working,
                                 busy: ["ses-a"], tabs: ["ses-a", "ses-b"]), at: date)
        #expect(tracker.current.agent == .working)
        try consume(nativeReport(sequence: 2, generation: 2, layout: 2, selected: "ses-b", activity: .idle,
                                 busy: ["ses-a"], tabs: ["ses-a", "ses-b"]), at: date.addingTimeInterval(1))
        #expect(tracker.current.boundSession == HarnessSessionID("ses-b"))
        #expect(tracker.current.agent == .working)
        #expect(tracker.current.lastTurnResult == nil)
        // Releasing A's last running tab releases the terminal's activity.
        try consume(nativeReport(sequence: 3, generation: 2, layout: 3, selected: "ses-b", activity: .idle,
                                 busy: [], tabs: ["ses-a", "ses-b"]), at: date.addingTimeInterval(2))
        #expect(tracker.current.agent == .idle)
        // A closed tab is outside this TUI's tab set and cannot hold the terminal running.
        try consume(nativeReport(sequence: 4, generation: 2, layout: 4, selected: "ses-b", activity: .idle,
                                 busy: [], tabs: ["ses-b"]), at: date.addingTimeInterval(3))
        #expect(tracker.current.agent == .idle)
    }

    @Test func bridgeMeasuresOnlyObservedTurnStarts() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        let data = try JSONEncoder().encode(report())
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["turnID"] = "prompt:observed"
        let started = try JSONDecoder().decode(OpenCodeBridgeSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        var tracker = TerminalStatusTracker()
        for signal in try bridge.apply(started, at: date) { tracker.apply(signal, at: date) }
        var finish = report(sequence: 2, activity: .idle, outcome: .init(status: .completed, id: "message:reply"))
        finish.activeSessionIDs = []
        for signal in try bridge.apply(finish, at: date.addingTimeInterval(10)) {
            tracker.apply(signal, at: date.addingTimeInterval(10))
        }
        #expect(tracker.current.lastTurnDuration == .seconds(10))
    }

    @Test func routerAcceptsOnlyBridgeForItsActiveLaunchAndCanRecoverLostMonitoring() throws {
        let queue = DispatchQueue(label: "bridge-router")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
            var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
            context.bridgeID = launch
            router.receive(.openCodeStart(port: 12103, context: context), at: date)
            router.receive(try JSONEncoder().encode(report()), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.capabilities.contains(.sessionBinding) == true)
            var disposed = report(sequence: 2, complete: false)
            disposed.disposed = true
            router.receive(try JSONEncoder().encode(disposed), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.monitoring == .lost)
            router.receive(try JSONEncoder().encode(report(sequence: 3, activity: .idle)), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.monitoring == .live)
            #expect(router.activity?.status.agent == .idle)
            router.terminalEnded()
        }
    }

    @Test func surfaceHistoryAdoptionSurvivesReplayAndKeepsTheBridgeCursorCoherent() throws {
        let queue = DispatchQueue(label: "surface-history")
        var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
        context.bridgeID = launch
        try queue.sync {
            let source = TerminalStatusRouter(queue: queue, session: .shared, onChange: {})
            source.receive(.openCodeStart(port: 12103, context: context), at: date)
            source.receive(try JSONEncoder().encode(
                report(activity: .idle, outcome: .init(status: .completed, id: "old-result"))
            ), from: .openCodePlugin, at: date)
            let history = source.surfaceHistory()
            #expect(history.boundSession == HarnessSessionID("ses-a"))
            #expect(history.lastTurnResult?.outcome == "old-result")
            let carried = try #require(history.lastTurnResult)

            let target = TerminalStatusRouter(queue: queue, session: .shared, onChange: {})
            target.receive(.openCodeStart(port: 12103, context: context), at: date)
            target.receive(try JSONEncoder().encode(report(sequence: 1, activity: .idle)),
                           from: .openCodePlugin, at: date)
            #expect(target.adoptSurfaceHistory(history))
            let beforeReplay = target.activity
            #expect(beforeReplay?.status.lastTurnResult == carried)
            #expect(beforeReplay?.status.lastTurnDuration == carried.duration)
            let adopted = try #require(beforeReplay)

            // The source identity replayed on a later report is the same result, not a
            // new notification and not a reason to drop the carried history.
            target.receive(try JSONEncoder().encode(
                report(sequence: 2, activity: .idle, outcome: .init(status: .completed, id: "old-result"))
            ), from: .openCodePlugin, at: date)
            let afterReplay = try #require(target.activity)
            #expect(afterReplay.status.lastTurnResult == carried)
            #expect(AttentionTransition.between(adopted, afterReplay, session: TerminalSessionID()).isEmpty)

            // Reordered and old-generation reports remain rejected without losing history.
            target.receive(try JSONEncoder().encode(
                report(sequence: 1, activity: .idle, outcome: .init(status: .completed, id: "stale"))
            ), from: .openCodePlugin, at: date)
            #expect(target.activity?.status.evidence?.ignoredReason == .staleSequence)
            #expect(target.activity?.status.lastTurnResult == carried)

            // A genuinely distinct outcome is accepted once.
            target.receive(try JSONEncoder().encode(
                report(sequence: 3, activity: .idle, outcome: .init(status: .failed, id: "next-result"))
            ), from: .openCodePlugin, at: date)
            let next = try #require(target.activity)
            #expect(next.status.lastTurnResult?.outcome == "next-result")
            #expect(AttentionTransition.between(afterReplay, next, session: TerminalSessionID()).filter { $0.kind == .failed }.count == 1)
            target.terminalEnded()
            source.terminalEnded()
        }
    }

    @Test(arguments: [false, true])
    func adoptingHistoryWhileWorkingDoesNotSuppressIdle(existingOutcome: Bool) throws {
        let queue = DispatchQueue(label: "working-surface-history")
        var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
        context.bridgeID = launch
        try queue.sync {
            let source = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
            let target = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
            defer { target.terminalEnded(); source.terminalEnded() }
            var started = report(); started.turnID = "observed-old-turn"
            let finished = report(sequence: 2, activity: .idle,
                                  outcome: .init(status: .completed, id: "old-result"))
            source.receive(.openCodeStart(port: 12103, context: context), at: date)
            source.receive(.init(.attention("Earlier hint")), at: date)
            source.receive(try JSONEncoder().encode(started), from: .openCodePlugin, at: date)
            source.receive(try JSONEncoder().encode(finished), from: .openCodePlugin, at: date.addingTimeInterval(10))
            let history = source.surfaceHistory()
            let carried = try #require(history.lastTurnResult)
            #expect(carried.duration == .seconds(10))
            target.receive(.openCodeStart(port: 12103, context: context), at: date)
            if existingOutcome {
                target.receive(try JSONEncoder().encode(started), from: .openCodePlugin, at: date)
                target.receive(try JSONEncoder().encode(finished), from: .openCodePlugin, at: date.addingTimeInterval(10))
            }
            // A replacement can hydrate running activity without observing its start.
            target.receive(try JSONEncoder().encode(report(sequence: 3, activity: .working)),
                           from: .openCodePlugin, at: date.addingTimeInterval(20))
            let working = try #require(target.activity)
            #expect(target.adoptSurfaceHistory(history))
            let adopted = try #require(target.activity)
            #expect(adopted.status.agent == .working)
            #expect(adopted.status.monitoring == working.status.monitoring)
            #expect(adopted.status.since == working.status.since)
            #expect(adopted.status.evidence == working.status.evidence)
            #expect(adopted.status.attentionSequence == 1)
            target.receive(try JSONEncoder().encode(report(sequence: 4, activity: .idle)),
                           from: .openCodePlugin, at: date.addingTimeInterval(21))
            let idle = try #require(target.activity)
            #expect(idle.status.agent == .idle)
            #expect(idle.status.lastTurnResult == carried)
            #expect(idle.status.lastTurnDuration == .seconds(10))
            #expect(idle.status.attentionSequence == adopted.status.attentionSequence)
            let terminalID = TerminalSessionID()
            #expect(AttentionTransition.between(adopted, idle, session: terminalID).isEmpty)

            var nextStart = report(sequence: 5); nextStart.turnID = "observed-next-turn"
            target.receive(try JSONEncoder().encode(nextStart), from: .openCodePlugin, at: date.addingTimeInterval(30))
            let nextFinish = report(sequence: 6, activity: .idle,
                                    outcome: .init(status: .completed, id: "next-result"))
            target.receive(try JSONEncoder().encode(nextFinish), from: .openCodePlugin, at: date.addingTimeInterval(40))
            let next = try #require(target.activity)
            #expect(next.status.lastTurnResult?.outcome == "next-result")
            #expect(next.status.lastTurnDuration == .seconds(10))
            #expect(next.status.attentionSequence == adopted.status.attentionSequence)
            #expect(AttentionTransition.between(idle, next, session: terminalID).filter { $0.kind == .completed }.count == 1)
            var replay = nextFinish; replay.sequence = 7
            target.receive(try JSONEncoder().encode(replay), from: .openCodePlugin, at: date.addingTimeInterval(41))
            let replayed = try #require(target.activity)
            #expect(replayed.status.lastTurnResult == next.status.lastTurnResult)
            #expect(replayed.status.attentionSequence == next.status.attentionSequence)
            #expect(AttentionTransition.between(next, replayed, session: terminalID).isEmpty)
        }
    }

    @Test func adoptingDisplayedHistoryPreservesTheCurrentCompletionBadge() throws {
        let queue = DispatchQueue(label: "displayed-surface-history")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
            defer { router.terminalEnded() }
            var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
            context.bridgeID = launch
            router.receive(.openCodeStart(port: 12103, context: context), at: date)
            router.receive(try JSONEncoder().encode(report(activity: .idle,
                outcome: .init(status: .completed, id: "displayed-result"))), from: .openCodePlugin, at: date)
            let completed = try #require(router.activity)
            #expect(router.adoptSurfaceHistory(router.surfaceHistory()))
            router.receive(try JSONEncoder().encode(report(sequence: 2, activity: .idle)),
                           from: .openCodePlugin, at: date.addingTimeInterval(1))
            #expect(router.activity?.status.agent == .completed)
            #expect(router.activity?.status.lastTurnResult == completed.status.lastTurnResult)
        }
    }

    @Test func recoveryAfterACompletedTurnRestoresIdleWithoutInventingAnUnseenResult() throws {
        var bridge = OpenCodeBridgeState(launchID: launch)
        var tracker = TerminalStatusTracker()
        for signal in try bridge.apply(report(activity: .idle, outcome: .init(status: .completed, id: "old")), at: date) {
            tracker.apply(signal, at: date)
        }
        for signal in try bridge.apply(report(sequence: 2, complete: false), at: date) { tracker.apply(signal, at: date) }
        #expect(tracker.current.monitoring == .lost)
        let resumed = try bridge.apply(report(sequence: 3, activity: .idle,
            outcome: .init(status: .completed, id: "unseen-during-gap")), at: date)
        for signal in resumed { tracker.apply(signal, at: date) }
        #expect(tracker.current.monitoring == .live)
        #expect(tracker.current.agent == .idle)
        #expect(tracker.current.lastTurnResult?.outcome == "old")
        #expect(!resumed.contains { $0.signal == .status(.executionSucceeded) })
    }
    @Test func anExpiredLeaseRequiresActivityResynchronizationBeforeAcceptingNewResults() throws {
        let queue = DispatchQueue(label: "bridge-lease")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
            var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
            context.bridgeID = launch
            router.receive(.openCodeStart(port: 12103, context: context), at: date)
            router.receive(try JSONEncoder().encode(report()), from: .openCodePlugin, at: date)
            router.checkBridgeHealth(at: ContinuousClock.now.advanced(by: .seconds(16)))
            #expect(router.activity?.status.monitoring == .lost)
            #expect(router.activity?.status.evidence?.ignoredReason == .monitoringGap)
            let unseen = report(sequence: 2, activity: .idle, outcome: .init(status: .completed, id: "unseen"))
            router.receive(try JSONEncoder().encode(unseen), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.agent == .idle)
            #expect(router.activity?.status.lastTurnResult == nil)
            router.receive(try JSONEncoder().encode(report(sequence: 3)), from: .openCodePlugin, at: date)
            let observed = report(sequence: 4, activity: .idle, outcome: .init(status: .completed, id: "observed"))
            router.receive(try JSONEncoder().encode(observed), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.agent == .completed)
            #expect(router.activity?.status.lastTurnResult?.outcome == "observed")
            router.terminalEnded()
        }
    }

    @Test func anAttributedUnsupportedSnapshotImmediatelyLosesAuthority() throws {
        let queue = DispatchQueue(label: "bridge-schema")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
                monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
            var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
            context.bridgeID = launch
            router.receive(.openCodeStart(port: 12103, context: context), at: date)
            router.receive(try JSONEncoder().encode(report(activity: .idle,
                outcome: .init(status: .completed, id: "known"))), from: .openCodePlugin, at: date)
            var unsupported = report(sequence: 2, activity: .idle)
            unsupported.revision = 99
            router.receive(try JSONEncoder().encode(unsupported), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.monitoring == .lost)
            #expect(router.activity?.status.agent == .disconnected)
            #expect(router.activity?.status.lastTurnResult?.outcome == "known")
            #expect(router.activity?.status.evidence?.ignoredReason == .unsupportedSchema)
            router.receive(try JSONEncoder().encode(report(sequence: 3, activity: .idle,
                outcome: .init(status: .completed, id: "unseen"))), from: .openCodePlugin, at: date)
            #expect(router.activity?.status.agent == .idle)
            #expect(router.activity?.status.lastTurnResult?.outcome == "known")
            router.terminalEnded()
        }
    }

}
