import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

/// Complete synthetic v1 question shapes from OpenCode 1.19.4's QuestionV1 schema.
enum OpenCodeQuestionFixture {
    static func event(_ type: String, id: String = "que-one", session: String = OpenCodeProtocolFixture.root,
                      tool: Bool = true, options: Bool = true) throws -> Data {
        var properties: [String: Any] = ["sessionID": session]
        switch type {
        case "question.asked":
            var question: [String: Any] = ["question": "Synthetic question", "header": "Synthetic",
                "options": [["label": "Yes", "description": "Synthetic choice"]]]
            if options { question["multiple"] = false; question["custom"] = true }
            properties["id"] = id; properties["questions"] = [question]
            if tool { properties["tool"] = ["messageID": "msg-assistant-a", "callID": "call-one"] }
        case "permission.asked":
            properties.merge(["id": id, "permission": "synthetic", "patterns": ["synthetic"],
                "always": ["synthetic"], "metadata": ["command": "synthetic"],
                "tool": ["messageID": "msg-assistant-a", "callID": "call-two"]]) { _, new in new }
        case "permission.replied":
            properties["requestID"] = id; properties["reply"] = "once"
        default:
            properties["requestID"] = id
            if type == "question.replied" { properties["answers"] = [["Yes"]] }
        }
        return try JSONSerialization.data(withJSONObject: ["id": "evt-" + type + id,
            "type": type, "properties": properties])
    }
}

struct OpenCodeQuestionStatusTests {
    private typealias F = OpenCodeProtocolFixture
    private typealias Q = OpenCodeQuestionFixture

    private struct Replay {
        var turns = OpenCodeTurnState()
        var tracker = TerminalStatusTracker(monitoring: .live)
        var signals: [ParsedSignal] = []

        mutating func apply(_ events: [Data]) throws {
            for event in events {
                guard let observation = OpenCodeAdapter.observation(event) else { continue }
                for signal in try turns.apply(observation) { tracker.apply(signal); signals.append(signal) }
            }
        }
    }

    @Test func questionReplacesPreviousCompletionAndSurvivesHousekeeping() throws {
        var replay = Replay()
        try replay.apply([F.prompt(), F.assistant(), F.status("idle")])
        #expect(replay.tracker.current.agent == .completed)
        let previous = replay.tracker.current.lastTurnResult
        try replay.apply([Q.event("question.asked")])
        #expect(replay.tracker.current.agent == .waitingForInput)
        for event in [F.status("busy"), F.status("idle"), F.assistant(), F.status("idle")] {
            try replay.apply([event])
            #expect(replay.tracker.current.agent == .waitingForInput)
        }
        #expect(replay.tracker.current.lastTurnResult == previous)
    }

    @Test func pendingQuestionInvalidatesSuccessUntilAFreshAssistantCompletes() throws {
        var replay = Replay()
        try replay.apply([F.prompt(), F.assistant(), Q.event("question.asked"), F.status("idle"),
                          F.assistant(), F.status("idle")])
        #expect(replay.tracker.current.agent == .waitingForInput)
        #expect(replay.tracker.current.lastTurnResult == nil)
        try replay.apply([Q.event("question.replied"), F.status("idle")])
        #expect(replay.tracker.current.agent == .idle)
        #expect(replay.tracker.current.lastTurnResult == nil)
        try replay.apply([F.assistant(message: "msg-final"), F.status("idle")])
        #expect(replay.tracker.current.agent == .completed)
    }

    @Test(arguments: ["question.replied", "question.rejected"])
    func onlyMatchingResolutionReleasesTheQuestion(type: String) throws {
        var replay = Replay()
        try replay.apply([F.prompt(), Q.event("question.asked"),
                          Q.event(type, id: "que-other"),
                          Q.event(type, session: F.child)])
        #expect(replay.tracker.current.agent == .waitingForInput)
        try replay.apply([Q.event(type)])
        #expect(replay.tracker.current.agent == .working)
        #expect(replay.tracker.current.lastTurnResult == nil)
    }

    @Test func resolvingOneRequestCannotClearOtherQuestionsOrPermissions() throws {
        var replay = Replay()
        try replay.apply([F.prompt(), Q.event("question.asked"), Q.event("question.asked", id: "que-two"),
                          Q.event("permission.asked", id: "que-one"), Q.event("question.replied")])
        #expect(replay.tracker.current.agent == .waitingForInput)
        try replay.apply([Q.event("permission.replied", id: "que-one")])
        #expect(replay.tracker.current.agent == .waitingForInput)
        try replay.apply([Q.event("question.rejected", id: "que-two")])
        #expect(replay.tracker.current.agent == .working)
    }

    @Test func optionalQuestionFieldsAreAcceptedAndMalformedKnownQuestionsFailClosed() throws {
        var replay = Replay()
        try replay.apply([F.prompt(), Q.event("question.asked", tool: false, options: false)])
        #expect(replay.tracker.current.agent == .waitingForInput)
        var object = try #require(JSONSerialization.jsonObject(with: Q.event("question.asked")) as? [String: Any])
        var properties = try #require(object["properties"] as? [String: Any])
        properties["questions"] = "invalid"; object["properties"] = properties
        let malformed = try JSONSerialization.data(withJSONObject: object)
        #expect(OpenCodeAdapter.parse(malformed).isEmpty)
        var turns = OpenCodeTurnState()
        _ = try turns.apply(#require(OpenCodeAdapter.observation(F.prompt())))
        let observation = try #require(OpenCodeAdapter.observation(malformed))
        #expect(throws: (any Error).self) { try turns.apply(observation) }
    }
}

#if !canImport(FoundationNetworking)
@Suite(.timeLimit(.minutes(1)))
struct OpenCodeQuestionMonitorTests {
    private typealias F = OpenCodeProtocolFixture
    private typealias Q = OpenCodeQuestionFixture

    @Test func liveMonitorPublishesWaitingWhenAQuestionFollowsCompletion() async throws {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle"),
            try Q.event("question.asked"), F.status("busy"), F.status("idle")])
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let monitor = OpenCodeMonitor(port: port, session: session, workingDirectory: F.directory)
        var tracker = TerminalStatusTracker()
        for await signal in await monitor.signals() {
            if signal.signal == .monitoring(.lost) { break }
            tracker.apply(signal)
        }
        await monitor.stop(); session.invalidateAndCancel()
        #expect(tracker.current.agent == .waitingForInput)
        #expect(tracker.current.boundSession == HarnessSessionID(F.root))
        #expect(tracker.current.lastTurnResult?.status == .completed)
    }
}
#endif
