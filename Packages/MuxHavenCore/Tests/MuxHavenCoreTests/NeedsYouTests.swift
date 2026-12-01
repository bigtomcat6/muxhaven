import Foundation
import Testing
@testable import MuxHavenCore

struct NeedsYouTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let all: AdapterCapabilities = [.started, .inputRequested, .succeeded, .failed, .sessionBinding]

    private func activity(_ agent: AgentStatus, since: Date? = nil, stale: Bool = false,
                          attentionSequence: UInt64 = 0, ended: Bool = false) -> HarnessActivity {
        HarnessActivity(harness: .claudeCode, capabilities: all, status: TerminalStatus(
            agent: agent, monitoring: .pushOnly, isStale: stale, since: since ?? t0,
            attentionSequence: attentionSequence
        ), ended: ended)
    }

    @Test func waitingNeedsYouUntilStale() {
        let read = ReadState()
        #expect(NeedsYou.since(activity: activity(.waitingForInput), read: read) == t0)
        #expect(NeedsYou.since(activity: activity(.waitingForInput, stale: true), read: read) == nil)
        #expect(NeedsYou.since(activity: nil, read: read) == nil)
    }

    @Test func completedNeedsYouUntilRead() {
        var read = ReadState()
        let done = activity(.completed)
        read.observe(done, previous: activity(.working), at: t0.addingTimeInterval(9))
        #expect(NeedsYou.since(activity: done, read: read) == t0)
        read.markRead(done)
        #expect(NeedsYou.since(activity: done, read: read) == nil)
        // The same completion seen again does not become unread.
        read.observe(done, previous: done, at: t0.addingTimeInterval(20))
        #expect(NeedsYou.since(activity: done, read: read) == nil)
    }

    @Test func newTurnClearsUnreadCompletion() {
        var read = ReadState()
        read.observe(activity(.failed), previous: activity(.working), at: t0)
        #expect(NeedsYou.since(activity: activity(.working), read: read) == nil)
    }

    @Test func attentionCountsUntilRead() {
        var read = ReadState()
        let first = activity(.working, attentionSequence: 1)
        let noticed = t0.addingTimeInterval(30)
        read.observe(first, previous: activity(.working), at: noticed)
        #expect(NeedsYou.since(activity: first, read: read) == noticed)
        read.markRead(first)
        #expect(NeedsYou.since(activity: first, read: read) == nil)
        // A repeated identical hint advances the sequence and needs the user again.
        let again = activity(.working, attentionSequence: 2)
        let later = t0.addingTimeInterval(60)
        read.observe(again, previous: first, at: later)
        #expect(NeedsYou.since(activity: again, read: read) == later)
    }

    @Test func oldestReasonWins() {
        var read = ReadState()
        let waitingSince = t0.addingTimeInterval(100)
        let current = activity(.waitingForInput, since: waitingSince, attentionSequence: 1)
        read.observe(current, previous: activity(.working), at: t0.addingTimeInterval(50))
        #expect(NeedsYou.since(activity: current, read: read) == t0.addingTimeInterval(50))
    }

    @Test func endedHarnessKeepsUnreadCompletionAndHints() {
        var read = ReadState()
        let finished = activity(.completed, attentionSequence: 1)
        read.observe(finished, previous: activity(.working), at: t0.addingTimeInterval(10))
        let exited = activity(.completed, attentionSequence: 1, ended: true)
        read.observe(exited, previous: finished, at: t0.addingTimeInterval(20))
        #expect(NeedsYou.since(activity: exited, read: read) == t0)
        read.markRead(exited)
        #expect(NeedsYou.since(activity: exited, read: read) == nil)
    }

    @Test func firstSeenAlreadyEndedStillNeedsYou() {
        var read = ReadState()
        let failed = activity(.failed, attentionSequence: 2, ended: true)
        read.observe(failed, previous: nil, at: t0.addingTimeInterval(5))
        #expect(NeedsYou.since(activity: failed, read: read) == t0)
    }

    @Test func endedWaitingNoLongerNeedsYou() {
        #expect(NeedsYou.since(activity: activity(.waitingForInput, ended: true), read: ReadState()) == nil)
    }

    @Test func keepingOrderFreezesGroups() {
        let a = GroupKey.directory(path: "/a"), b = GroupKey.directory(path: "/b"), c = GroupKey.directory(path: "/c")
        let summaries = [a, b, c].enumerated().map { index, key in
            SessionSummary(id: TerminalSessionID(), group: key, createdAt: t0, lastActivityAt: t0,
                           pinned: false, isRunning: true, isEnded: false,
                           needsYouSince: key == c ? t0 : nil)
        }
        let fresh = SessionGrouping.sections(for: summaries, workspaces: [])
        #expect(fresh.first?.key == c)
        let frozen = SessionGrouping.keepingOrder(fresh, previousKeys: [b, a])
        #expect(frozen.map(\.key) == [b, a, c])
    }
}
