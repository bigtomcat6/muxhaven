import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing

struct Round4ClaudeAdapterTests {
    @Test func capturedVariantsAndPermissionPending() {
        let session = HarnessSessionID("ses-fixture-1")
        let at = Date(timeIntervalSince1970: 100)
        let pairs: [(Data, [ParsedSignal])] = [
            (ClaudeCodeFixtures.round4SessionBound, [ParsedSignal(.bindSession(session), session: session)]),
            (ClaudeCodeFixtures.round4UserSubmittedWork, [ParsedSignal(.status(.executionStarted), session: session)]),
            (ClaudeCodeFixtures.inputRequested, [
                ParsedSignal(.status(.inputRequested), session: session),
                ParsedSignal(.evidence(StatusEvidence(
                    source: .claudeHook, event: "permission.request", observedAt: at,
                    selectedSession: session, rootSession: session, permissionTool: "Bash"
                )), session: session)
            ]),
            (ClaudeCodeFixtures.round4TurnSucceeded, [ParsedSignal(.status(.executionSucceeded), session: session,
                                                                 outcome: "prompt:prompt-fixture-2")]),
            (ClaudeCodeFixtures.sessionClearEnded, [ParsedSignal(.monitoring(.unavailable), session: session)])
        ]
        for (data, signals) in pairs {
            #expect(ClaudeCodeAdapter.parse(data, at: at) == signals)
        }
        let second = HarnessSessionID("ses-fixture-2")
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.sessionCleared, at: at) == [ParsedSignal(.bindSession(second), session: second)])
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.round4SessionEnded, at: at) == [ParsedSignal(.monitoring(.unavailable), session: second)])
    }

    @Test func toolHooksAreNeitherAnswerNorTurnSuccess() {
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.preToolUse).isEmpty)
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.postToolUse).isEmpty)
    }

    @Test func toolCompletionDoesNotCompleteTurn() throws {
        let write = try #require(JSONSerialization.jsonObject(with: ClaudeFilePermissionFixtures.write) as? [String: Any])
        for event in ["PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionDenied"] {
            var changed = write
            changed["hook_event_name"] = event
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty,
                    "\(event) is not turn completion")
        }
    }

    @Test func permissionShapeFailsClosed() throws {
        let original = try #require(JSONSerialization.jsonObject(with: ClaudeCodeFixtures.inputRequested) as? [String: Any])
        for key in original.keys {
            var changed = original
            changed.removeValue(forKey: key)
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
            changed = original; changed[key] = NSNull()
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
        for (key, value) in [("permission_suggestions", [["newer": "shape"]] as Any),
                             ("tool_input", ["command": "synthetic"] as Any),
                             ("schema_version", 2 as Any), ("session_id", "\n" as Any)] {
            var changed = original; changed[key] = value
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
    }

    @Test func variantRelationshipsDoNotAcceptUnobservedCombinations() throws {
        for (fixture, key, value) in [
            (ClaudeCodeFixtures.round4SessionBound, "model", nil as Any?),
            (ClaudeCodeFixtures.sessionClearEnded, "prompt_id", nil as Any?),
            (ClaudeCodeFixtures.round4SessionEnded, "prompt_id", "synthetic" as Any?),
            (ClaudeCodeFixtures.sessionCleared, "model", "synthetic" as Any?)
        ] {
            var changed = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
            changed[key] = value
            #expect(ClaudeCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
    }
}
