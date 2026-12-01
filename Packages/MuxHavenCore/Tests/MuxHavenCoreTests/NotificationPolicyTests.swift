import Foundation
import Testing
@testable import MuxHavenCore

struct NotificationPolicyTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let a = TerminalSessionID(), b = TerminalSessionID(), c = TerminalSessionID()

    private func activity(_ agent: AgentStatus, since: TimeInterval = 0, stale: Bool = false,
                          sequence: UInt64 = 0, ended: Bool = false) -> HarnessActivity {
        HarnessActivity(harness: .codexCLI, capabilities: [.succeeded], status: TerminalStatus(
            agent: agent, monitoring: .pushOnly, isStale: stale, since: t0.addingTimeInterval(since),
            attentionSequence: sequence
        ), ended: ended)
    }

    private func between(_ previous: HarnessActivity?, _ current: HarnessActivity?) -> [AttentionTransition.Kind] {
        AttentionTransition.between(previous, current, session: a).map(\.kind)
    }

    @Test func visibleSessionDoesNotNotify() {
        var policy = NotificationPolicy()
        #expect(policy.observe(AttentionTransition(session: a, kind: .completed), visible: true, muted: false, at: t0).isEmpty)
        let posted = policy.observe(AttentionTransition(session: b, kind: .waitingForInput), visible: false, muted: false,
                                    at: t0.addingTimeInterval(1))
        #expect(posted.map(\.transitions) == [[AttentionTransition(session: b, kind: .waitingForInput)]])
    }

    @Test func mutedGroupDoesNotNotify() {
        var policy = NotificationPolicy()
        #expect(policy.observe(AttentionTransition(session: a, kind: .failed), visible: false, muted: true, at: t0).isEmpty)
        #expect(policy.observe(AttentionTransition(session: a, kind: .attention), visible: true, muted: true, at: t0).isEmpty)
    }

    @Test func burstWithinThreeSecondsCombines() throws {
        var policy = NotificationPolicy()
        func post(_ session: TerminalSessionID, _ kind: AttentionTransition.Kind, _ seconds: TimeInterval) throws -> PendingNotification {
            try #require(policy.observe(AttentionTransition(session: session, kind: kind), visible: false, muted: false,
                                        at: t0.addingTimeInterval(seconds)).first)
        }
        let first = try post(a, .completed, 0)
        let second = try post(b, .waitingForInput, 1)
        let third = try post(c, .attention, 2.9)
        #expect(second.id == first.id && third.id == first.id)
        #expect(third.transitions.map(\.session) == [a, b, c])
        // The same session again replaces its earlier reason instead of counting twice.
        let again = try post(a, .waitingForInput, 2.95)
        #expect(again.id == first.id)
        #expect(again.transitions.map(\.session) == [b, c, a])
        #expect(again.transitions.last?.kind == .waitingForInput)
        // Three seconds after the first, a new notification starts.
        let later = try post(b, .completed, 3)
        #expect(later.id != first.id)
        #expect(later.transitions == [AttentionTransition(session: b, kind: .completed)])
    }

    @Test func eachTransitionNotifiesOnce() {
        let working = activity(.working, since: -5)
        let waiting = activity(.waitingForInput)
        #expect(between(working, waiting) == [.waitingForInput])
        // Seen again, unchanged or gone stale: nothing new.
        #expect(between(waiting, waiting).isEmpty)
        #expect(between(waiting, activity(.waitingForInput, stale: true)).isEmpty)
        #expect(between(waiting, working).isEmpty)
        #expect(between(working, activity(.idle, since: 1)).isEmpty)
        #expect(between(working, activity(.cancelled, since: 1)).isEmpty)
        // Each outcome, including a repeated completion with a new start time.
        #expect(between(working, activity(.completed, since: 10)) == [.completed])
        #expect(between(activity(.completed, since: 10), activity(.completed, since: 20)) == [.completed])
        #expect(between(activity(.completed, since: 10), activity(.failed, since: 30)) == [.failed])
        // Each new hint, even with the same text; the status reason comes last.
        #expect(between(activity(.working, sequence: 1), activity(.working, sequence: 2)) == [.attention])
        #expect(between(activity(.working, sequence: 1), activity(.waitingForInput, since: 1, sequence: 2))
                == [.attention, .waitingForInput])
        // Waiting from a harness that has ended asks for nothing; its outcome still counts.
        #expect(between(working, activity(.waitingForInput, ended: true)).isEmpty)
        #expect(between(working, activity(.completed, since: 1, ended: true)) == [.completed])
        // First seen: whatever it already reports, unless the user has typed since.
        #expect(between(nil, activity(.failed, sequence: 1)) == [.attention, .failed])
        #expect(between(nil, activity(.completed, stale: true)).isEmpty)
        #expect(between(nil, activity(.idle)).isEmpty)
        #expect(between(waiting, nil).isEmpty)
    }
}

struct NotificationTargetTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let a = TerminalSessionID(), b = TerminalSessionID(), c = TerminalSessionID()

    @Test func combinedClickStaysWithinItsSessions() {
        // c has needed the user longest, but the notification was about a and b.
        let since = [a: t0.addingTimeInterval(20), b: t0.addingTimeInterval(10), c: t0]
        #expect(NotificationTarget.choose(from: [a, b], needsYouSince: since, existing: [a, b, c]) == b)
        // None still needs the user: the first that still exists.
        #expect(NotificationTarget.choose(from: [a, b], needsYouSince: [c: t0], existing: [b, c]) == b)
        // All gone: nothing to open.
        #expect(NotificationTarget.choose(from: [a, b], needsYouSince: [c: t0], existing: [c]) == nil)
    }
}
