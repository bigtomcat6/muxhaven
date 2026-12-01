import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing

struct ClaudeFilePermissionTests {
    private let session = HarnessSessionID("synthetic-session")
    private let at = Date(timeIntervalSince1970: 100)
    private let waiting = ParsedSignal(.status(.inputRequested), session: HarnessSessionID("synthetic-session"))

    private func waiting(_ tool: String) -> [ParsedSignal] {
        [waiting, ParsedSignal(.evidence(StatusEvidence(
            source: .claudeHook, event: "permission.request", observedAt: at,
            selectedSession: session, rootSession: session, permissionTool: tool
        )), session: session)]
    }

    @Test func writeAndEditBecomeWaiting() throws {
        #expect(ClaudeCodeAdapter.parse(ClaudeFilePermissionFixtures.write, at: at).contains(waiting))
        #expect(ClaudeCodeAdapter.parse(ClaudeFilePermissionFixtures.write, at: at) == waiting("Write"))
        #expect(ClaudeCodeAdapter.parse(ClaudeFilePermissionFixtures.edit, at: at) == waiting("Edit"))

        var edit = try object(ClaudeFilePermissionFixtures.edit)
        var input = try #require(edit["tool_input"] as? [String: Any])
        input["replace_all"] = true
        edit["tool_input"] = input
        #expect(ClaudeCodeAdapter.parse(try encoded(edit), at: at) == waiting("Edit"))
    }

    @Test func filePermissionShapesFailClosed() throws {
        let write = try object(ClaudeFilePermissionFixtures.write)
        let edit = try object(ClaudeFilePermissionFixtures.edit)
        var malformed: [[String: Any]] = []

        for key in ["file_path", "content"] {
            malformed.append(try changingToolInput(write) { $0.removeValue(forKey: key) })
        }
        malformed.append(try changingToolInput(write) { $0["extra"] = "synthetic" })
        malformed.append(try changingToolInput(write) { $0["content"] = 1 })

        for key in ["file_path", "old_string", "new_string", "replace_all"] {
            malformed.append(try changingToolInput(edit) { $0.removeValue(forKey: key) })
        }
        malformed.append(try changingToolInput(edit) { $0["extra"] = "synthetic" })
        malformed.append(try changingToolInput(edit) { $0["replace_all"] = 1 })
        malformed.append(try changingToolInput(edit) { $0["replace_all"] = 0 })
        malformed.append(try changingToolInput(edit) { $0["replace_all"] = "false" })
        malformed.append(try changingToolInput(edit) { $0["old_string"] = 1 })

        for key in ["type", "mode", "destination"] {
            malformed.append(try changingSuggestion(write) { $0.removeValue(forKey: key) })
        }
        malformed.append(try changingSuggestion(write) { $0["extra"] = "synthetic" })
        malformed.append(try changingSuggestion(write) { $0["type"] = "addRules" })
        malformed.append(try changingSuggestion(write) { $0["mode"] = "default" })
        malformed.append(try changingSuggestion(write) { $0["destination"] = "global" })
        malformed.append(try changingSuggestion(edit) { $0["rules"] = [] })

        for tool in ["Read", "WriteFile", "write", "NotebookEdit"] {
            var changed = write
            changed["tool_name"] = tool
            malformed.append(changed)
        }
        var doubledSuggestions = write
        doubledSuggestions["permission_suggestions"] = [
            ["type": "setMode", "mode": "acceptEdits", "destination": "session"],
            ["type": "setMode", "mode": "acceptEdits", "destination": "session"]
        ]
        malformed.append(doubledSuggestions)
        var suggestionsObject = write
        suggestionsObject["permission_suggestions"] = ["type": "setMode", "mode": "acceptEdits", "destination": "session"]
        malformed.append(suggestionsObject)

        for key in ["effort", "prompt_id", "permission_mode", "scratchpad_dir", "tool_name", "tool_input",
                    "permission_suggestions"] {
            var changed = write
            changed.removeValue(forKey: key)
            malformed.append(changed)
        }
        var wrongEffort = write
        wrongEffort["effort"] = ["level": 1]
        malformed.append(wrongEffort)
        var extraEffort = write
        extraEffort["effort"] = ["level": "synthetic", "extra": "synthetic"]
        malformed.append(extraEffort)
        var numericMode = write
        numericMode["permission_mode"] = 1
        malformed.append(numericMode)
        var extraTopLevel = write
        extraTopLevel["schema_version"] = 2
        malformed.append(extraTopLevel)

        for changed in malformed {
            #expect(ClaudeCodeAdapter.parse(try encoded(changed)).isEmpty)
        }

        var oversized = write
        var input = try #require(oversized["tool_input"] as? [String: Any])
        input["content"] = String(repeating: "s", count: 70_000)
        oversized["tool_input"] = input
        let payload = try encoded(oversized)
        #expect(payload.count > 65_536)
        #expect(ClaudeCodeAdapter.parse(payload).isEmpty)
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.unknownEvent).isEmpty)
    }

    @Test func rejectionWithoutAnEventDoesNotCompleteTurn() {
        for (payload, tool) in [(ClaudeFilePermissionFixtures.write, "Write"),
                                (ClaudeFilePermissionFixtures.edit, "Edit")] {
            let signals = ClaudeCodeAdapter.parse(payload, at: at)
            #expect(signals == waiting(tool))
            #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
            #expect(signals.allSatisfy { $0.outcome == nil })
        }
        #expect(ClaudeCodeAdapter.parse(ClaudeCodeFixtures.unknownEvent).isEmpty)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func encoded(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func changingToolInput(_ fixture: [String: Any],
                                   _ change: (inout [String: Any]) -> Void) throws -> [String: Any] {
        var changed = fixture
        var input = try #require(changed["tool_input"] as? [String: Any])
        change(&input)
        changed["tool_input"] = input
        return changed
    }

    private func changingSuggestion(_ fixture: [String: Any],
                                    _ change: (inout [String: Any]) -> Void) throws -> [String: Any] {
        var changed = fixture
        var suggestions = try #require(changed["permission_suggestions"] as? [[String: Any]])
        var suggestion = try #require(suggestions.first)
        change(&suggestion)
        suggestions[0] = suggestion
        changed["permission_suggestions"] = suggestions
        return changed
    }
}
