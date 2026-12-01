import Foundation
import MuxHavenCore
import Testing

struct AttentionEvidenceTests {
    private let first = HarnessSessionID("ses-fixture-1")
    private let second = HarnessSessionID("ses-fixture-2")
    private let start = Date(timeIntervalSince1970: 100)

    @Test func legacyEvidenceDecodesWithoutOptionalStructuralFields() throws {
        let data = Data(#"""
        {"source":"claudeHook","event":"session.status","observedAt":0,"pendingRequests":2,"backgroundTasks":1}
        """#.utf8)
        let decoded = try JSONDecoder().decode(StatusEvidence.self, from: data)
        #expect(decoded.permissionTool == nil)
        #expect(decoded.transport == nil)
        #expect(decoded.pendingRequests == 2)
        #expect(decoded.source == .claudeHook)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        #expect(encoded["permissionTool"] == nil)
        #expect(encoded["transport"] == nil)
    }

    @Test func structuralFieldsRoundTripWithCountsAndResult() throws {
        let result = AgentTurnResult(status: .completed, session: first, outcome: "prompt:fixture",
                                     finishedAt: start, duration: .seconds(4))
        let status = TerminalStatus(
            agent: .completed, monitoring: .pushOnly, boundSession: first, isStale: false,
            since: start, lastTurnDuration: .seconds(4), attentionSequence: 3, lastTurnResult: result,
            evidence: StatusEvidence(source: .claudeHook, event: "permission.request", observedAt: start,
                                     selectedSession: first, pendingRequests: 1, permissionTool: "Write",
                                     transport: "hook")
        )
        let original = TerminalSession(
            title: "synthetic", workingDirectory: "/tmp/synthetic", harness: .claudeCode,
            harnessSessionID: first, activity: HarnessActivity(
                harness: .claudeCode, capabilities: [.started, .inputRequested, .succeeded, .sessionBinding],
                status: status), process: .running, createdAt: start
        )
        let decoded = try JSONDecoder().decode(TerminalSession.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
        #expect(decoded.activity?.status.evidence?.permissionTool == "Write")
        #expect(decoded.activity?.status.evidence?.transport == "hook")
        #expect(decoded.activity?.status.evidence?.pendingRequests == 1)
        #expect(decoded.activity?.status.lastTurnResult == result)
    }

    @Test func evidenceAfterAResultPreservesCountsSourceAndHistory() throws {
        var tracker = TerminalStatusTracker(monitoring: .pushOnly)
        tracker.apply(ParsedSignal(.status(.executionStarted), session: first), at: start)
        tracker.apply(ParsedSignal(.status(.executionSucceeded), session: first, outcome: "prompt:fixture"),
                      at: start.addingTimeInterval(1))
        let result = try #require(tracker.current.lastTurnResult)

        tracker.apply(ParsedSignal(.evidence(StatusEvidence(
            source: .claudeHook, event: "permission.request", observedAt: start.addingTimeInterval(2),
            selectedSession: first, pendingRequests: 1, permissionTool: "Edit"
        )), session: first), at: start.addingTimeInterval(2))

        #expect(tracker.current.lastTurnResult == result)
        #expect(tracker.current.evidence?.source == .claudeHook)
        #expect(tracker.current.evidence?.pendingRequests == 1)
        #expect(tracker.current.evidence?.permissionTool == "Edit")
        #expect(tracker.current.attentionSequence == 0)
    }

    @Test func wrongSessionEvidenceDoesNotChangeCurrent() {
        var tracker = TerminalStatusTracker(monitoring: .pushOnly)
        tracker.apply(ParsedSignal(.bindSession(first)), at: start)
        tracker.apply(ParsedSignal(.status(.executionStarted), session: first), at: start)
        let before = tracker.current

        tracker.apply(ParsedSignal(.evidence(StatusEvidence(
            source: .claudeHook, event: "permission.request", observedAt: start.addingTimeInterval(1),
            selectedSession: second, permissionTool: "Write"
        )), session: second), at: start.addingTimeInterval(1))

        #expect(tracker.current == before)
    }
}
