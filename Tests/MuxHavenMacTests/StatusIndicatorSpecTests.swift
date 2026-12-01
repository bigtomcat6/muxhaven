#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

@MainActor struct StatusIndicatorSpecTests {
    @Test func incompleteSnapshotsUseAStaticUncertaintyIndicator() throws {
        let status = TerminalStatus(agent: .disconnected, monitoring: .lost,
            evidence: .init(source: .openCodeTUI, event: "snapshot", ignoredReason: .snapshotIncomplete))
        let activity = HarnessActivity(harness: .opencode, capabilities: [.started, .liveMonitoring], status: status)
        let indicator = try #require(StatusIndicatorSpec.make(label: StatusLabel.label(for: activity), process: .running))
        #expect(indicator.symbol == "exclamationmark.circle")
        #expect(indicator.tint == .orange)
        #expect(indicator.motion == .none)
        #expect(!indicator.showsElapsed)
        #expect(indicator.statusText != spec(.monitoringLost)?.statusText)
    }
    private let since = Date(timeIntervalSince1970: 1_000_000)

    private func spec(_ label: StatusLabel, _ process: TerminalProcessState = .running) -> StatusIndicatorSpec? {
        StatusIndicatorSpec.make(label: label, process: process)
    }

    private var allIndicatorSpecs: [StatusIndicatorSpec] {
        [
            spec(.working(since: since)), spec(.retrying(since: since)), spec(.waiting(since: since, stale: false)),
            spec(.completed(stale: false)), spec(.failed(stale: false)), spec(.cancelled(stale: false)),
            spec(.idle), spec(.snapshotIncomplete), spec(.monitoringLost), spec(.completionOnly),
            spec(.working(since: nil), .failedToStart(reason: "x")), spec(.completed(stale: false), .interrupted),
        ].compactMap { $0 }
    }

    @Test func everyAgentStateMapsToItsSymbolTintAndMotion() throws {
        let working = try #require(spec(.working(since: since)))
        #expect(working.kind == .working)
        #expect(working.symbol == "lucide-loader-circle")
        #expect(working.tint == .secondary)
        #expect(working.motion == .rotate)
        #expect(working.since == since)

        let rows: [(StatusLabel, StatusIndicatorSpec.Kind, String, StatusIndicatorSpec.Tint, StatusIndicatorSpec.Motion)] = [
            (.retrying(since: since), .retrying, "arrow.clockwise", .blue, .rotate),
            (.waiting(since: since, stale: false), .waiting, "hand.raised.fill", .orange, .breathe),
            (.completed(stale: false), .completed, "checkmark.circle.fill", .green, .bounceOnEntry),
            (.failed(stale: false), .failed, "xmark.circle.fill", .red, .bounceOnEntry),
            (.cancelled(stale: false), .cancelled, "stop.circle", .secondary, .none),
            (.idle, .idle, "moon.zzz", .secondary, .none),
            (.snapshotIncomplete, .snapshotIncomplete, "exclamationmark.circle", .orange, .none),
            (.monitoringLost, .monitoringLost, "eye.slash", .secondary, .none),
            (.completionOnly, .completionOnly, "circle.dashed", .secondary, .none),
        ]
        for (label, kind, symbol, tint, motion) in rows {
            let value = try #require(spec(label))
            #expect(value.kind == kind)
            #expect(value.symbol == symbol)
            #expect(value.tint == tint)
            #expect(value.motion == motion)
        }
    }

    @Test func noIndicatorWithoutMonitoringOrAfterHarnessExit() {
        #expect(spec(.notMonitored) == nil)
        #expect(spec(.exited) == nil)
    }

    @Test func processExceptionsTakePrecedence() throws {
        let failed = try #require(spec(.working(since: since), .failedToStart(reason: "x")))
        #expect(failed.kind == .failedToStart)
        #expect(failed.symbol == "exclamationmark.triangle.fill")
        #expect(failed.tint == .red)
        #expect(failed.motion == .none)

        let interrupted = try #require(spec(.completed(stale: false), .interrupted))
        #expect(interrupted.kind == .interrupted)
        #expect(interrupted.symbol == "arrow.counterclockwise.circle")
        #expect(interrupted.tint == .orange)
        #expect(interrupted.motion == .none)
    }

    @Test func endedProcessShowsNoIndicator() {
        #expect(spec(.completed(stale: false), .exited(code: 0)) == nil)
    }

    @Test func liveTransitionalProcessesKeepAgentIndicator() {
        #expect(spec(.working(since: since), .starting)?.kind == .working)
        #expect(spec(.working(since: since), .terminating)?.kind == .working)
    }

    @Test func staleStatesKeepSymbolButNeverAnimate() throws {
        let stale = try #require(spec(.waiting(since: nil, stale: true)))
        #expect(stale.isStale)
        #expect(stale.symbol == "hand.raised.fill")
        #expect(stale.animates(windowVisible: true, reduceMotion: false) == false)
    }

    @Test func motionStopsWhenWindowHiddenReduceMotionOrStale() throws {
        let working = try #require(spec(.working(since: since)))
        #expect(working.animates(windowVisible: true, reduceMotion: false))
        #expect(working.animates(windowVisible: false, reduceMotion: false) == false)
        #expect(working.animates(windowVisible: true, reduceMotion: true) == false)
        let idle = try #require(spec(.idle))
        #expect(idle.animates(windowVisible: true, reduceMotion: false) == false)
    }

    @Test func entryBounceOnlyOnObservedTransition() throws {
        let completed = try #require(spec(.completed(stale: false)))
        let staleCompleted = try #require(spec(.completed(stale: true)))
        let idle = try #require(spec(.idle))
        #expect(StatusIndicatorSpec.bouncesOnEntry(previous: nil, current: completed) == false)
        #expect(StatusIndicatorSpec.bouncesOnEntry(previous: .working, current: completed))
        #expect(StatusIndicatorSpec.bouncesOnEntry(previous: .completed, current: completed) == false)
        #expect(StatusIndicatorSpec.bouncesOnEntry(previous: .working, current: staleCompleted) == false)
        #expect(StatusIndicatorSpec.bouncesOnEntry(previous: .working, current: idle) == false)
    }

    @Test func elapsedMinutesFloorAndClamp() {
        let now = since.addingTimeInterval(299)
        #expect(StatusIndicatorSpec.elapsedMinutes(since: since, now: now) == 4)
        #expect(StatusIndicatorSpec.elapsedMinutes(since: since, now: since.addingTimeInterval(59)) == 0)
        #expect(StatusIndicatorSpec.elapsedMinutes(since: now, now: since) == 0)
    }

    @Test func finishedTurnsKeepElapsedThroughStatusPresentation() throws {
        for outcome in [AgentEvent.executionSucceeded, .executionFailed, .executionCancelled] {
            var tracker = TerminalStatusTracker()
            tracker.apply(ParsedSignal(.status(.executionStarted)), at: since)
            tracker.apply(ParsedSignal(.status(.inputRequested)), at: since.addingTimeInterval(60))
            tracker.apply(ParsedSignal(.status(.inputProvided)), at: since.addingTimeInterval(90))
            tracker.apply(ParsedSignal(.status(outcome)), at: since.addingTimeInterval(372))
            let activity = HarnessActivity(harness: .claudeCode, capabilities: [.started, .succeeded],
                                           status: tracker.current)
            let finished = try #require(spec(StatusLabel.label(for: activity)))
            #expect(finished.showsElapsed)
            let elapsed = try #require(finished.elapsed)
            #expect(elapsed == .finished(duration: .seconds(372)))
            #expect(elapsed.minutes(at: since.addingTimeInterval(372)) == 6)
            #expect(elapsed.minutes(at: since.addingTimeInterval(3_972)) == 6)
            tracker.noteUserInput()
            let stale = HarnessActivity(harness: .claudeCode, capabilities: [.started, .succeeded],
                                        status: tracker.current)
            #expect(spec(StatusLabel.label(for: stale))?.elapsed == .finished(duration: .seconds(372)))
        }
    }

    @Test func newTurnUsesLiveElapsedInsteadOfPreviousDuration() throws {
        var tracker = TerminalStatusTracker()
        tracker.apply(ParsedSignal(.status(.executionStarted)), at: since)
        tracker.apply(ParsedSignal(.status(.executionSucceeded)), at: since.addingTimeInterval(372))
        let nextStart = since.addingTimeInterval(600)
        tracker.apply(ParsedSignal(.status(.executionStarted)), at: nextStart)
        let activity = HarnessActivity(harness: .claudeCode, capabilities: [.started, .succeeded],
                                       status: tracker.current)
        let working = try #require(spec(StatusLabel.label(for: activity)))
        let elapsed = try #require(working.elapsed)
        #expect(elapsed == .running(since: nextStart))
        #expect(elapsed.minutes(at: nextStart.addingTimeInterval(61)) == 1)
        #expect(elapsed.minutes(at: nextStart.addingTimeInterval(181)) == 3)
    }

    @Test func outcomesWithoutObservedStartDoNotInventElapsed() throws {
        for outcome in [AgentEvent.executionSucceeded, .executionFailed, .executionCancelled] {
            var tracker = TerminalStatusTracker()
            tracker.apply(ParsedSignal(.status(.executionStarted)), at: since)
            tracker.apply(ParsedSignal(.status(.executionSucceeded)), at: since.addingTimeInterval(60))
            tracker.noteUserInput()
            tracker.apply(ParsedSignal(.status(outcome)), at: since.addingTimeInterval(372))
            let activity = HarnessActivity(harness: .codexCLI, capabilities: [.succeeded], status: tracker.current)
            let finished = try #require(spec(StatusLabel.label(for: activity)))
            #expect(finished.showsElapsed == false)
            #expect(finished.elapsed == nil)
        }
    }

    @Test func finishedElapsedFloorsMinutesAndClamps() throws {
        let cases: [(Duration, Int)] = [(.seconds(-1), 0), (.zero, 0), (.seconds(59.9), 0), (.seconds(60), 1)]
        for (duration, minutes) in cases {
            let finished = try #require(spec(.completed(stale: false, duration: duration)))
            let elapsed = try #require(finished.elapsed)
            #expect(elapsed.minutes(at: since) == minutes)
        }
    }

    @Test func everyIndicatorGlyphCanBeResolved() {
        #expect(allIndicatorSpecs.count == 12)
        for value in allIndicatorSpecs {
            if value.kind == .working {
                #expect(Strings.resources.url(forResource: value.symbol, withExtension: "svg").flatMap(NSImage.init(contentsOf:)) != nil)
            } else {
                #expect(NSImage(systemSymbolName: value.symbol, accessibilityDescription: nil) != nil, "\(value.symbol)")
            }
        }
    }

    @Test func harnessFallbackSymbols() {
        #expect(HarnessMark.fallbackSymbol(for: .shell) == "terminal")
        #expect(HarnessMark.fallbackSymbol(for: .claudeCode) == "sparkles")
        #expect(HarnessMark.fallbackSymbol(for: .codexCLI) == "sparkles")
        #expect(HarnessMark.fallbackSymbol(for: .opencode) == "sparkles")
    }

    @Test func groupSummaryCountsLiveFreshWaitingAndWorking() {
        let specs = [
            spec(.waiting(since: since, stale: false)), spec(.waiting(since: since, stale: true)),
            spec(.working(since: since)), spec(.retrying(since: since)), spec(.completed(stale: false)),
            spec(.working(since: since), .exited(code: 0)),
        ]
        let summary = StatusIndicatorSpec.summary(specs)
        #expect(summary.waiting == 1)
        #expect(summary.working == 2)
    }

    @Test func onlyFreshWaitingShowsTheAttentionLine() {
        #expect(spec(.waiting(since: since, stale: false))?.showsAttentionLine == true)
        #expect(spec(.waiting(since: since, stale: true))?.showsAttentionLine == false)
        #expect(spec(.working(since: since))?.showsAttentionLine == false)
    }

    @Test func sidebarRowAccessibilityNamesPinnedState() {
        let pinned = Strings.sessionRowAccessibility(name: "Build", harness: "Codex", pinned: true, status: "Working")
        #expect(pinned == ["Build", "Codex", Strings.pinned, "Working"].joined(separator: ", "))
        let plain = Strings.sessionRowAccessibility(name: "Build", harness: "Shell", pinned: false, status: nil)
        #expect(plain == "Build, Shell")
    }
}
#endif
