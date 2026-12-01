import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

struct OpenCodeActivityHistoryTests {
    @Test func busyAfterAResultUpdatesCurrentActivityWithoutRepeatingCompletion() throws {
        let id = HarnessSessionID("ses-root")
        var turns = OpenCodeTurnState()
        var tracker = TerminalStatusTracker(monitoring: .live)
        let initial: [OpenCodeObservation] = [.prompt(session: id, message: "user", created: 1),
            .assistant(session: id, message: "reply", parent: "user", created: 2, completed: 3, finish: "stop"),
            .signal(.init(.status(.resynchronized(.idle)), session: id))]
        for observation in initial { for signal in try turns.apply(observation) { tracker.apply(signal) } }
        #expect(tracker.current.agent == .completed)
        let busy = try turns.apply(.signal(.init(.status(.executionStarted), session: id)))
        for signal in busy { tracker.apply(signal) }
        #expect(tracker.current.agent == .working)
        #expect(tracker.current.lastTurnResult?.status == .completed)
        let idle = try turns.apply(.signal(.init(.status(.resynchronized(.idle)), session: id)))
        #expect(!idle.contains { $0.signal == .status(.executionSucceeded) })
        for signal in idle { tracker.apply(signal) }
        #expect(tracker.current.agent == .idle)
    }
}
