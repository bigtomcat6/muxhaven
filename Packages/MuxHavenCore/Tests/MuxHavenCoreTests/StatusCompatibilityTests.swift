import Foundation
import MuxHavenCore
import Testing

struct StatusCompatibilityTests {
    private let session = HarnessSessionID("ses-root")
    private let start = Date(timeIntervalSince1970: 1_000)

    @Test func oldHostRuntimeInfoHasNoImplicitTabCapabilities() throws {
        let info = try JSONDecoder().decode(HostRuntimeInfo.self, from: Data(#"{"buildIdentity":{"version":"fixture","build":"fixture","statusRevision":3}}"#.utf8))
        #expect(info.openCodeTabAttentionRevision == nil)
        #expect(info.openCodeNativeTabsRevision == nil)
        // Main's revision 3 predates the integrated revision 4 status contract.
        #expect(!info.supportsReliableStatus)
        #expect(info.repositoryRevision == nil && info.worktreeRevision == nil)
        #expect(!info.supportsRepositoryReview && !info.supportsWorktreeLaunch)
    }
    @Test func newWorkRetainsAnIdentifiedPreviousResult() throws {
        var tracker = TerminalStatusTracker(monitoring: .live)
        tracker.apply(.init(.status(.executionStarted), session: session), at: start)
        tracker.apply(.init(.status(.executionSucceeded), session: session, outcome: "turn:a"),
                      at: start.addingTimeInterval(10))
        tracker.apply(.init(.status(.executionStarted), session: session), at: start.addingTimeInterval(20))
        #expect(tracker.current.agent == .working)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tracker.current)) as? [String: Any]
        let result = encoded?["lastTurnResult"] as? [String: Any]
        #expect(result?["status"] as? String == "completed")
        #expect(result?["outcome"] as? String == "turn:a")
        #expect((result?["session"] as? [String: String])?["rawValue"] == "ses-root")
        tracker.apply(.init(.bindSession(HarnessSessionID("ses-other"))))
        let rebound = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tracker.current)) as? [String: Any]
        #expect(rebound?["lastTurnResult"] == nil)
    }

    @Test func idleSnapshotNeverCreatesAResultOrCompletionAttention() throws {
        var tracker = TerminalStatusTracker(monitoring: .live)
        tracker.apply(.init(.status(.executionStarted), session: session), at: start)
        let before = HarnessActivity(harness: .opencode, capabilities: [.started, .succeeded], status: tracker.current)
        tracker.apply(.init(.status(.resynchronized(.idle)), session: session), at: start.addingTimeInterval(10))
        let after = HarnessActivity(harness: .opencode, capabilities: [.started, .succeeded], status: tracker.current)
        #expect(AttentionTransition.between(before, after, session: TerminalSessionID()).isEmpty)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tracker.current)) as? [String: Any]
        #expect(encoded?["lastTurnResult"] == nil)
    }

    @Test func legacyStatusStillDecodesWithoutResultOrEvidence() throws {
        let data = Data(#"{"agent":"working","monitoring":"live","isStale":false,"attentionSequence":0}"#.utf8)
        let status = try JSONDecoder().decode(TerminalStatus.self, from: data)
        #expect(status.agent == .working)
        #expect(status.monitoring == .live)
    }

    /// An old catalogue wrote structural evidence before `permissionTool`/`transport` existed.
    @Test func legacyCatalogueRecordDecodesWithAbsentPermissionFields() throws {
        let status: [String: Any] = [
            "agent": "completed", "monitoring": "pushOnly", "isStale": false, "attentionSequence": 2,
            "lastTurnResult": ["status": "completed", "outcome": "prompt:fixture", "finishedAt": 1_000],
            "evidence": ["source": "claudeHook", "event": "session.status", "observedAt": 1_000,
                         "pendingRequests": 1, "backgroundTasks": 0]
        ]
        let terminal: [String: Any] = [
            "id": ["rawValue": "00000000-0000-4000-8000-000000000001"],
            "title": "Synthetic", "workingDirectory": "/tmp/synthetic", "harness": "claudeCode",
            "harnessSessionID": ["rawValue": "ses-root"],
            "activity": ["harness": "claudeCode", "capabilities": 139, "ended": false, "status": status],
            "process": ["running": [:]], "createdAt": 1_000, "lastActivityAt": 1_000
        ]
        let record: [String: Any] = [
            "id": ["rawValue": "00000000-0000-4000-8000-000000000002"],
            "generation": "00000000-0000-4000-8000-000000000003",
            "terminal": terminal, "revision": 0
        ]
        let decoded = try JSONDecoder().decode(RetainedSession.self,
            from: JSONSerialization.data(withJSONObject: record))
        let evidence = try #require(decoded.terminal.activity?.status.evidence)
        #expect(evidence.source == .claudeHook)
        #expect(evidence.permissionTool == nil)
        #expect(evidence.transport == nil)
        #expect(decoded.terminal.activity?.status.lastTurnResult?.outcome == "prompt:fixture")
        #expect(decoded.terminal.activity?.status.attentionSequence == 2)

        // A new GUI reading this record keeps every pre-existing field and adds no discriminator.
        var updated = evidence
        updated.permissionTool = "Write"
        updated.ignoredReason = .staleSequence
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(updated)) as? [String: Any])
        #expect(encoded["source"] as? String == "claudeHook")
        #expect(encoded["permissionTool"] as? String == "Write")
        #expect(encoded["ignoredReason"] as? String == "staleSequence")
        #expect(encoded["reason"] == nil)
        #expect(Set(encoded.keys).isSubset(of: ["source", "event", "observedAt", "selectedSession", "rootSession",
            "pendingRequests", "backgroundTasks", "ignoredReason", "permissionTool", "transport"]))
        // The serialized source and reason vocabularies stay exactly as older GUIs decode them.
        let sources = try JSONEncoder().encode([StatusEvidence.Source.claudeHook, .codexNotify, .openCodeSSE,
                                                .openCodeTUI, .shell])
        #expect(String(data: sources, encoding: .utf8) ==
                #"["claudeHook","codexNotify","openCodeSSE","openCodeTUI","shell"]"#)
        let reasons = try JSONEncoder().encode([StatusEvidence.Reason.wrongLaunch, .staleSequence, .staleSelection,
                                                .invalidSnapshot, .monitoringGap, .snapshotIncomplete,
                                                .unsupportedSchema, .awaitingPrompt, .bridgeUnavailable])
        #expect(String(data: reasons, encoding: .utf8) ==
                #"["wrongLaunch","staleSequence","staleSelection","invalidSnapshot","monitoringGap","snapshotIncomplete","unsupportedSchema","awaitingPrompt","bridgeUnavailable"]"#)
    }

    @Test func structuralEvidenceSurvivesCatalogueRoundTripWithoutPayloadText() throws {
        let data = Data(#"{"agent":"working","monitoring":"live","isStale":false,"attentionSequence":0,"evidence":{"source":"openCodeTUI","event":"snapshot","observedAt":0,"pendingRequests":2,"backgroundTasks":1,"prompt":"private fixture"}}"#.utf8)
        let status = try JSONDecoder().decode(TerminalStatus.self, from: data)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any]
        let evidence = encoded?["evidence"] as? [String: Any]
        #expect(evidence?["source"] as? String == "openCodeTUI")
        #expect(evidence?["pendingRequests"] as? Int == 2)
        #expect(evidence?["prompt"] == nil)
    }
}
