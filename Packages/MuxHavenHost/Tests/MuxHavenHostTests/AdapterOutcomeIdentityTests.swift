import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing

struct AdapterOutcomeIdentityTests {
    enum Scenario: CaseIterable {
        case claude, claudeRound4, codex, openCodeCompleted, openCodeFailed, openCodeCancelled

        var fixture: Data {
            switch self {
            case .claude: ClaudeCodeFixtures.turnSucceeded
            case .claudeRound4: ClaudeCodeFixtures.round4TurnSucceeded
            case .codex: CodexFixtures.turnSucceeded
            case .openCodeCompleted: OpenCodeFixtures.turnSucceeded
            case .openCodeFailed: OpenCodeFixtures.turnFailed
            case .openCodeCancelled: OpenCodeFixtures.turnCancelled
            }
        }

        func parse(_ data: Data) -> [ParsedSignal] {
            switch self {
            case .claude, .claudeRound4: ClaudeCodeAdapter.parse(data)
            case .codex: CodexAdapter.parse(data)
            default: OpenCodeAdapter.parse(data)
            }
        }

        func nextOutcome() throws -> Data {
            var object = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
            switch self {
            case .claude, .claudeRound4: object["prompt_id"] = "next-prompt"
            case .codex: object["turn-id"] = "next-turn"
            case .openCodeCompleted:
                var properties = try #require(object["properties"] as? [String: Any])
                var info = try #require(properties["info"] as? [String: Any])
                info["id"] = "next-message"
                properties["info"] = info
                object["properties"] = properties
                object["id"] = "next-event"
            default: object["id"] = "next-event"
            }
            return try JSONSerialization.data(withJSONObject: object)
        }
    }

    // Dropping the adapter's identity causes a replay to refresh since/staleness, create unread
    // state, and emit another transition. Exercise that complete pure status path.
    @Test(arguments: Scenario.allCases)
    func replayAfterInputDoesNotCreateUnreadOrNotification(_ scenario: Scenario) throws {
        let signal = try #require(scenario.parse(scenario.fixture).first)
        #expect(signal.outcome != nil)
        var tracker = TerminalStatusTracker(monitoring: .pushOnly)
        tracker.apply(signal, at: Date(timeIntervalSince1970: 1))
        var read = ReadState()
        func activity(_ status: TerminalStatus) -> HarnessActivity {
            HarnessActivity(harness: .codexCLI, capabilities: [.succeeded], status: status)
        }
        read.markRead(activity(tracker.current))
        tracker.noteUserInput()
        let before = activity(tracker.current)
        tracker.apply(signal, at: Date(timeIntervalSince1970: 2))
        let after = activity(tracker.current)
        read.observe(after, previous: before, at: Date(timeIntervalSince1970: 2))
        #expect(after == before)
        #expect(read.unreadSince == nil)
        #expect(AttentionTransition.between(before, after, session: TerminalSessionID()).isEmpty)

        let next = try #require(scenario.parse(scenario.nextOutcome()).first)
        tracker.apply(next, at: Date(timeIntervalSince1970: 3))
        #expect(tracker.current.since == Date(timeIntervalSince1970: 3))
        #expect(!tracker.current.isStale)
        let nextActivity = activity(tracker.current)
        read.observe(nextActivity, previous: after, at: Date(timeIntervalSince1970: 3))
        if tracker.current.agent != .cancelled {
            #expect(read.unreadSince == Date(timeIntervalSince1970: 3))
            #expect(AttentionTransition.between(after, nextActivity, session: TerminalSessionID()).count == 1)
        }
    }

    @Test func sameCompletedMessageWithNewEnvelopeIsStillAReplay() throws {
        var object = try #require(JSONSerialization.jsonObject(with: OpenCodeFixtures.turnSucceeded) as? [String: Any])
        object["id"] = "another-delivery"
        let first = try #require(OpenCodeAdapter.parse(OpenCodeFixtures.turnSucceeded).first)
        let repeated = try #require(OpenCodeAdapter.parse(JSONSerialization.data(withJSONObject: object)).first)
        var tracker = TerminalStatusTracker(monitoring: .live)
        tracker.apply(first, at: Date(timeIntervalSince1970: 1))
        tracker.noteUserInput()
        let before = tracker.current
        tracker.apply(repeated, at: Date(timeIntervalSince1970: 2))
        #expect(tracker.current == before)
    }

    // A queued next prompt can precede delivery of the previous completion. There may be no
    // further PTY input between two different authoritative outcomes.
    @Test(arguments: Scenario.allCases)
    func differentOutcomeWithoutInterveningInputIsNewButItsReplayIsNot(_ scenario: Scenario) throws {
        let first = try #require(scenario.parse(scenario.fixture).first)
        let second = try #require(scenario.parse(scenario.nextOutcome()).first)
        var tracker = TerminalStatusTracker(monitoring: .pushOnly)
        func activity() -> HarnessActivity {
            HarnessActivity(harness: .codexCLI, capabilities: [.succeeded], status: tracker.current)
        }
        tracker.apply(first, at: Date(timeIntervalSince1970: 1))
        let before = activity()
        var read = ReadState()
        read.markRead(before)
        tracker.apply(second, at: Date(timeIntervalSince1970: 2))
        let after = activity()
        read.observe(after, previous: before, at: Date(timeIntervalSince1970: 2))
        #expect(after.status.since == Date(timeIntervalSince1970: 2))
        if after.status.agent != .cancelled {
            #expect(read.unreadSince == Date(timeIntervalSince1970: 2))
            #expect(AttentionTransition.between(before, after, session: TerminalSessionID()).count == 1)
        }
        read.markRead(after)
        tracker.apply(second, at: Date(timeIntervalSince1970: 3))
        let replay = activity()
        read.observe(replay, previous: after, at: Date(timeIntervalSince1970: 3))
        #expect(replay == after)
        #expect(read.unreadSince == nil)
        #expect(AttentionTransition.between(after, replay, session: TerminalSessionID()).isEmpty)
    }

    @Test(arguments: ["", "\n", String(repeating: "x", count: 1025)])
    func unusableClaudePromptIdentityDoesNotMergeDifferentCompletions(_ identity: String) throws {
        var object = try #require(JSONSerialization.jsonObject(with: ClaudeCodeFixtures.turnSucceeded) as? [String: Any])
        object["prompt_id"] = identity
        let signal = try #require(ClaudeCodeAdapter.parse(JSONSerialization.data(withJSONObject: object)).first)
        #expect(signal.outcome == nil)
        var tracker = TerminalStatusTracker(monitoring: .pushOnly)
        tracker.apply(signal, at: Date(timeIntervalSince1970: 1))
        tracker.noteUserInput()
        tracker.apply(signal, at: Date(timeIntervalSince1970: 2))
        #expect(tracker.current.since == Date(timeIntervalSince1970: 2))
    }
}
