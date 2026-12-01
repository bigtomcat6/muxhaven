import Foundation
import Testing
import MuxHavenCore

@Suite("Per-terminal status tracking")
struct TerminalStatusTrackerTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let a = HarnessSessionID("a")
    private let b = HarnessSessionID("b")

    @Test func initialStateHasNoObservations() {
        let status = TerminalStatusTracker().current
        #expect(status.agent == .idle)
        #expect(status.monitoring == .unavailable)
        #expect(status.boundSession == nil)
        #expect(!status.isStale)
        #expect(status.attention == nil)
        #expect(status.since == nil)
        #expect(status.lastTurnDuration == nil)
        #expect(TerminalStatusTracker(monitoring: .pushOnly).current.monitoring == .pushOnly)
    }

    @Test func firstSessionedEventBindsSession() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted), session: a), at: t0)
        #expect(t.current.boundSession == a)
        #expect(t.current.agent == .working)
    }

    @Test func firstAttentionOrMonitoringSignalCanBind() {
        for signal in [HarnessSignal.attention("hint"), .monitoring(.live)] {
            var t = TerminalStatusTracker()
            t.apply(ParsedSignal(signal, session: a), at: t0)
            #expect(t.current.boundSession == a)
            #expect(t.current.agent == .idle)
        }
    }

    @Test func otherSessionEventsAreIgnored() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted), session: a), at: t0)
        let before = t.current
        for signal in [HarnessSignal.status(.executionSucceeded), .status(.executionStarted),
                       .status(.resynchronized(.completed)), .attention("wrong"), .monitoring(.lost)] {
            t.apply(ParsedSignal(signal, session: b), at: t0.addingTimeInterval(10))
            #expect(t.current == before)
        }
        t.apply(ParsedSignal(.status(.executionSucceeded), session: a), at: t0.addingTimeInterval(20))
        #expect(t.current.lastTurnDuration == .seconds(20))
    }

    @Test func unscopedStatusCannotOverwriteBoundSession() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted), session: a), at: t0)
        let before = t.current
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(10))
        #expect(t.current == before)
    }

    @Test func rebindingResetsToIdle() {
        var t = TerminalStatusTracker(monitoring: .live)
        t.apply(ParsedSignal(.status(.executionStarted), session: a), at: t0)
        t.apply(ParsedSignal(.attention("old hint"), session: a))
        t.apply(ParsedSignal(.status(.executionSucceeded), session: a), at: t0.addingTimeInterval(10))
        t.noteUserInput()
        t.apply(ParsedSignal(.bindSession(b)), at: t0.addingTimeInterval(20))
        #expect(t.current.boundSession == b)
        #expect(t.current.agent == .idle)
        #expect(!t.current.isStale)
        #expect(t.current.attention == nil)
        #expect(t.current.lastTurnDuration == nil)
        #expect(t.current.since == t0.addingTimeInterval(20))
        #expect(t.current.monitoring == .live)
        t.apply(ParsedSignal(.status(.executionSucceeded), session: b), at: t0.addingTimeInterval(30))
        #expect(t.current.lastTurnDuration == nil)
    }

    @Test func rebindDiscardsAnUnfinishedTurn() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted), session: a), at: t0)
        // An explicit switch is authoritative even if its envelope names the old session.
        t.apply(ParsedSignal(.bindSession(b), session: a), at: t0.addingTimeInterval(5))
        t.apply(ParsedSignal(.status(.executionSucceeded), session: b), at: t0.addingTimeInterval(10))
        #expect(t.current.boundSession == b)
        #expect(t.current.lastTurnDuration == nil)
    }

    @Test func bindingSameSessionDoesNotResetObservations() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted), session: a), at: t0)
        t.apply(ParsedSignal(.attention("hint"), session: a))
        let before = t.current
        t.apply(ParsedSignal(.bindSession(a)), at: t0.addingTimeInterval(5))
        #expect(t.current == before)
        t.apply(ParsedSignal(.status(.executionSucceeded), session: a), at: t0.addingTimeInterval(10))
        #expect(t.current.lastTurnDuration == .seconds(10))
    }

    @Test func adoptedSurfaceResultKeepsIdentityAndFloorUntilTheNextGenuineOutcome() throws {
        var source = TerminalStatusTracker(monitoring: .live)
        source.apply(ParsedSignal(.status(.executionStarted), session: a), at: t0)
        source.apply(ParsedSignal(.status(.executionSucceeded), session: a, outcome: "turn-a"), at: t0.addingTimeInterval(5))
        source.apply(ParsedSignal(.attention("old hint"), session: a), at: t0.addingTimeInterval(6))
        let result = try #require(source.current.lastTurnResult)
        let floor = source.current.attentionSequence
        #expect(result.outcome == "turn-a")
        #expect(floor == 1)

        var replacement = TerminalStatusTracker(monitoring: .live)
        replacement.apply(ParsedSignal(.bindSession(a)), at: t0.addingTimeInterval(10))
        let adoptedHistory = replacement.adoptSurfaceResult(result, attentionFloor: floor)
        #expect(adoptedHistory)
        #expect(replacement.current.lastTurnResult == result)
        #expect(replacement.current.lastTurnDuration == result.duration)
        #expect(replacement.current.attentionSequence == floor)
        #expect(replacement.current.agent == .idle)
        #expect(replacement.current.since == nil)

        // The source's own identity replay is not a new result or hint.
        let adopted = replacement.current
        replacement.apply(ParsedSignal(.status(.executionSucceeded), session: a, outcome: "turn-a"),
                          at: t0.addingTimeInterval(20))
        #expect(replacement.current == adopted)

        // A genuinely new outcome replaces the carried history once.
        replacement.apply(ParsedSignal(.status(.executionFailed), session: a, outcome: "turn-b"),
                          at: t0.addingTimeInterval(30))
        #expect(replacement.current.lastTurnResult?.outcome == "turn-b")
        #expect(replacement.current.lastTurnResult?.finishedAt == t0.addingTimeInterval(30))

        // The next hint advances beyond the adopted floor; a later rebind clears the result.
        replacement.apply(ParsedSignal(.attention("next hint"), session: a), at: t0.addingTimeInterval(31))
        #expect(replacement.current.attentionSequence == floor + 1)
        replacement.apply(ParsedSignal(.bindSession(b)), at: t0.addingTimeInterval(40))
        #expect(replacement.current.boundSession == b)
        #expect(replacement.current.lastTurnResult == nil)
        #expect(replacement.current.attentionSequence == floor + 1)
    }

    @Test func adoptedSurfaceResultRequiresTheMatchingBoundRootAndNeverOverwritesAReplacementOutcome() {
        let carried = AgentTurnResult(status: .completed, session: a, outcome: "a-result",
                                      finishedAt: t0, duration: .seconds(2))
        var unbound = TerminalStatusTracker(monitoring: .live)
        let unboundAdoption = unbound.adoptSurfaceResult(carried, attentionFloor: 3)
        #expect(!unboundAdoption)
        #expect(unbound.current.lastTurnResult == nil)

        var bound = TerminalStatusTracker(monitoring: .live)
        bound.apply(ParsedSignal(.bindSession(a)), at: t0)
        let boundAdoption = bound.adoptSurfaceResult(carried, attentionFloor: 3)
        #expect(boundAdoption)
        #expect(bound.current.attentionSequence == 3)

        let replacement = AgentTurnResult(status: .failed, session: a, outcome: "new-result",
                                          finishedAt: t0.addingTimeInterval(5), duration: .seconds(1))
        bound.apply(ParsedSignal(.turnResult(replacement)), at: t0.addingTimeInterval(5))
        let overwrite = bound.adoptSurfaceResult(carried, attentionFloor: 9)
        #expect(!overwrite)
        #expect(bound.current.lastTurnResult == replacement)
        #expect(bound.current.attentionSequence == 3)
    }

    @Test func userInputMarksStatusStaleWithoutChangingIt() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
        t.noteUserInput()
        #expect(!t.current.isStale)
        t.apply(ParsedSignal(.status(.inputRequested)), at: t0.addingTimeInterval(5))
        t.noteUserInput()
        #expect(t.current.agent == .waitingForInput && t.current.isStale)
        #expect(t.current.since == t0.addingTimeInterval(5))
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(10))
        #expect(!t.current.isStale)
        t.noteUserInput()
        #expect(t.current.agent == .completed && t.current.isStale)
    }

    @Test func stalenessIsLimitedToSpecifiedStates() {
        for status in [AgentStatus.idle, .working, .retrying, .waitingForInput,
                       .completed, .failed, .cancelled, .disconnected] {
            var t = TerminalStatusTracker()
            t.apply(ParsedSignal(.status(.resynchronized(status))), at: t0)
            t.noteUserInput()
            let shouldBeStale = [AgentStatus.waitingForInput, .completed, .failed, .cancelled].contains(status)
            #expect(t.current.isStale == shouldBeStale)
            #expect(t.current.agent == status)
        }
    }

    @Test func onlyAuthoritativeStatusClearsStaleness() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionFailed)), at: t0)
        t.noteUserInput()
        t.apply(ParsedSignal(.attention("hint")))
        t.apply(ParsedSignal(.monitoring(.live)))
        #expect(t.current.isStale)
        t.apply(ParsedSignal(.status(.executionFailed)), at: t0.addingTimeInterval(5))
        #expect(!t.current.isStale)
        // Reported again after the user typed, the failure is a new one.
        #expect(t.current.since == t0.addingTimeInterval(5))
    }

    @Test func monitoringLossDisconnectsUntilAuthoritativeSignal() {
        var t = TerminalStatusTracker(monitoring: .live)
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
        t.apply(ParsedSignal(.monitoring(.lost)), at: t0.addingTimeInterval(5))
        #expect(t.current.agent == .disconnected && t.current.monitoring == .lost)
        #expect(t.current.since == t0.addingTimeInterval(5))
        for state in [MonitoringState.live, .pushOnly, .unavailable, .lost] {
            t.apply(ParsedSignal(.monitoring(state)), at: t0.addingTimeInterval(10))
            t.apply(ParsedSignal(.attention("hint")))
            t.noteUserInput()
            #expect(t.current.agent == .disconnected && t.current.monitoring == state)
            #expect(t.current.since == t0.addingTimeInterval(5))
        }
        t.apply(ParsedSignal(.status(.resynchronized(.working))), at: t0.addingTimeInterval(15))
        #expect(t.current.agent == .working)
        #expect(t.current.monitoring == .lost)
        #expect(t.current.since == t0.addingTimeInterval(15))
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(20))
        #expect(t.current.lastTurnDuration == .seconds(20))
    }

    @Test func lostInitializationIsDisconnected() {
        let status = TerminalStatusTracker(monitoring: .lost).current
        #expect(status.monitoring == .lost)
        #expect(status.agent == .disconnected)
        #expect(status.since == nil)
    }

    @Test func attentionNeverChangesStatus() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.attention("Needs you")), at: t0)
        #expect(t.current.agent == .idle)
        #expect(t.current.attention == "Needs you")
        #expect(t.current.since == nil)
        #expect(t.current.lastTurnDuration == nil)
    }

    @Test func timestampsTrackStatusChanges() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
        #expect(t.current.since == t0)
        t.apply(ParsedSignal(.attention("x")), at: t0.addingTimeInterval(5))
        #expect(t.current.since == t0)
        t.apply(ParsedSignal(.status(.inputRequested)), at: t0.addingTimeInterval(60))
        t.apply(ParsedSignal(.status(.inputProvided)), at: t0.addingTimeInterval(90))
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(372))
        #expect(t.current.since == t0.addingTimeInterval(372))
        #expect(t.current.lastTurnDuration == .seconds(372))
    }

    @Test func repeatedStartUpdatesTurnOriginButNotSince() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0.addingTimeInterval(5))
        #expect(t.current.since == t0)
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(12.5))
        #expect(t.current.lastTurnDuration == .seconds(7.5))
    }

    @Test func allTurnOutcomesMeasureFromStart() {
        for event in [AgentEvent.executionSucceeded, .executionFailed, .executionCancelled] {
            var t = TerminalStatusTracker()
            t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
            t.apply(ParsedSignal(.status(.retryScheduled)), at: t0.addingTimeInterval(2))
            t.apply(ParsedSignal(.status(event)), at: t0.addingTimeInterval(10))
            #expect(t.current.lastTurnDuration == .seconds(10))
            t.apply(ParsedSignal(.status(.executionStarted)), at: t0.addingTimeInterval(20))
            #expect(t.current.lastTurnDuration == .seconds(10))
            t.apply(ParsedSignal(.status(event)), at: t0.addingTimeInterval(25))
            #expect(t.current.lastTurnDuration == .seconds(5))
        }
    }

    @Test func outcomeWithoutObservedStartHasNoDuration() {
        for event in [AgentEvent.executionSucceeded, .executionFailed, .executionCancelled] {
            var t = TerminalStatusTracker()
            t.apply(ParsedSignal(.status(.resynchronized(.working))), at: t0)
            t.apply(ParsedSignal(.status(.inputProvided)), at: t0.addingTimeInterval(2))
            t.apply(ParsedSignal(.status(event)), at: t0.addingTimeInterval(10))
            #expect(t.current.lastTurnDuration == nil)
        }
    }

    @Test func finishedTurnIsNotReusedForLaterOutcome() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(10))
        t.apply(ParsedSignal(.status(.executionFailed)), at: t0.addingTimeInterval(20))
        #expect(t.current.agent == .failed)
        #expect(t.current.lastTurnDuration == nil)
    }

    @Test func backwardClockDoesNotPublishNegativeDuration() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0)
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(-1))
        #expect(t.current.agent == .completed)
        #expect(t.current.lastTurnDuration == nil)
    }

    @Test func attentionIsStoredSanitized() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.attention("ok\u{1B}\u{202E}\u{200B}\n")))
        #expect(t.current.attention == "ok")
        t.apply(ParsedSignal(.attention(String(repeating: "界", count: 201))))
        #expect(t.current.attention == String(repeating: "界", count: 200))
        t.apply(ParsedSignal(.attention("\u{1B}")))
        #expect(t.current.attention == "")
    }

    @Test func rejectedStatusPreservesStalenessAndOldSessionCannotReturn() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.bindSession(b)), at: t0)
        t.apply(ParsedSignal(.status(.executionFailed), session: b), at: t0)
        t.noteUserInput()
        let before = t.current
        for session in [a, nil] {
            t.apply(ParsedSignal(.status(.executionSucceeded), session: session), at: t0.addingTimeInterval(5))
            #expect(t.current == before)
        }
        t.apply(ParsedSignal(.status(.executionStarted), session: b), at: t0.addingTimeInterval(10))
        #expect(t.current.agent == .working && !t.current.isStale)
    }

    @Test func unscopedTerminalHintsAndMonitoringStillApplyWhenBound() {
        var t = TerminalStatusTracker()
        t.apply(ParsedSignal(.bindSession(a)), at: t0)
        t.apply(ParsedSignal(.status(.inputRequested), session: a), at: t0)
        t.noteUserInput()
        t.apply(ParsedSignal(.attention("terminal hint")))
        #expect(t.current.attention == "terminal hint")
        #expect(t.current.agent == .waitingForInput && t.current.isStale)
        t.apply(ParsedSignal(.monitoring(.lost)), at: t0.addingTimeInterval(5))
        #expect(t.current.agent == .disconnected && !t.current.isStale)
        t.apply(ParsedSignal(.monitoring(.live)))
        #expect(t.current.agent == .disconnected)
        t.apply(ParsedSignal(.status(.executionSucceeded), session: a), at: t0.addingTimeInterval(10))
        #expect(t.current.agent == .completed)
        #expect(t.current.lastTurnDuration == nil)
    }

    @Test func idleRebindHasNoInheritedTimestampAndLostMonitoringIsPreserved() {
        var t = TerminalStatusTracker(monitoring: .lost)
        t.apply(ParsedSignal(.bindSession(a)), at: t0)
        #expect(t.current.agent == .idle && t.current.monitoring == .lost)
        #expect(t.current.since == t0)
        t.apply(ParsedSignal(.attention("old hint"), session: a))
        t.apply(ParsedSignal(.bindSession(b)), at: t0.addingTimeInterval(5))
        #expect(t.current.agent == .idle && t.current.monitoring == .lost)
        #expect(t.current.since == nil)
        #expect(t.current.attention == nil)
    }

    @Test func repeatedIdenticalAttentionAdvancesSequence() {
        var t = TerminalStatusTracker(monitoring: .pushOnly)
        #expect(t.current.attentionSequence == 0)
        t.apply(ParsedSignal(.attention("Approval needed")), at: t0)
        #expect(t.current.attentionSequence == 1)
        t.apply(ParsedSignal(.attention("Approval needed")), at: t0.addingTimeInterval(5))
        #expect(t.current.attentionSequence == 2)
        #expect(t.current.attention == "Approval needed")
        t.apply(ParsedSignal(.status(.executionStarted)), at: t0.addingTimeInterval(6))
        #expect(t.current.attentionSequence == 2)
    }

    @Test func attentionSequenceContinuesAcrossTrackers() {
        var t = TerminalStatusTracker(monitoring: .pushOnly, attentionSequence: 7)
        #expect(t.current.attentionSequence == 7)
        t.apply(ParsedSignal(.attention("bell")), at: t0)
        #expect(t.current.attentionSequence == 8)
    }

    @Test func outcomeRepeatedAfterInputIsANewStatus() {
        // Codex reports completion only: each turn ends in another "succeeded" after the user typed.
        var t = TerminalStatusTracker(monitoring: .pushOnly)
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0)
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(5))
        #expect(t.current.since == t0)
        t.noteUserInput()
        t.apply(ParsedSignal(.status(.executionSucceeded)), at: t0.addingTimeInterval(10))
        #expect(t.current.agent == .completed && !t.current.isStale)
        #expect(t.current.since == t0.addingTimeInterval(10))
        // A snapshot after a reconnect never stands for a new outcome.
        t.noteUserInput()
        t.apply(ParsedSignal(.status(.resynchronized(.completed))), at: t0.addingTimeInterval(20))
        #expect(t.current.since == t0.addingTimeInterval(10))
    }

    @Test func replayedOutcomeChangesNothing() {
        // A harness can deliver the same completion twice; after input, only its identity tells
        // a replay from the next turn.
        var t = TerminalStatusTracker(monitoring: .pushOnly)
        t.apply(ParsedSignal(.status(.executionSucceeded), outcome: "turn-1"), at: t0)
        t.noteUserInput()
        t.apply(ParsedSignal(.status(.executionSucceeded), outcome: "turn-1"), at: t0.addingTimeInterval(10))
        #expect(t.current.since == t0 && t.current.isStale)
        t.apply(ParsedSignal(.status(.executionSucceeded), outcome: "turn-2"), at: t0.addingTimeInterval(20))
        #expect(t.current.since == t0.addingTimeInterval(20) && !t.current.isStale)
        // Identities belong to one harness session.
        t.apply(ParsedSignal(.bindSession(a)), at: t0.addingTimeInterval(30))
        t.apply(ParsedSignal(.status(.executionSucceeded), session: a, outcome: "turn-2"), at: t0.addingTimeInterval(40))
        #expect(t.current.agent == .completed && t.current.since == t0.addingTimeInterval(40))
    }

    @Test func bindingKeepsAttentionSequence() {
        var t = TerminalStatusTracker(monitoring: .pushOnly, attentionSequence: 2)
        t.apply(ParsedSignal(.bindSession(a)), at: t0)
        #expect(t.current.attentionSequence == 2)
        t.apply(ParsedSignal(.attention("bell"), session: a), at: t0.addingTimeInterval(1))
        #expect(t.current.attentionSequence == 3)
        t.apply(ParsedSignal(.bindSession(b)), at: t0.addingTimeInterval(2))
        #expect(t.current.attentionSequence == 3)
        t.apply(ParsedSignal(.attention("bell"), session: b), at: t0.addingTimeInterval(3))
        #expect(t.current.attentionSequence == 4)
    }
}
