import Foundation
import Testing

struct HarnessFixturePrivacyTests {
    @Test func fixturesContainOnlyApprovedSchemaAndSyntheticValues() throws {
        let fixtures = [ClaudeCodeFixtures.sessionBound, ClaudeCodeFixtures.userSubmittedWork,
            ClaudeCodeFixtures.turnSucceeded, ClaudeCodeFixtures.sessionEnded, ClaudeCodeFixtures.round4SessionBound,
            ClaudeCodeFixtures.sessionCleared, ClaudeCodeFixtures.round4UserSubmittedWork, ClaudeCodeFixtures.inputRequested,
            ClaudeCodeFixtures.preToolUse, ClaudeCodeFixtures.postToolUse, ClaudeCodeFixtures.round4TurnSucceeded,
            ClaudeCodeFixtures.turnFailed,
            ClaudeCodeFixtures.sessionClearEnded, ClaudeCodeFixtures.round4SessionEnded, ClaudeCodeFixtures.unknownEvent,
            ClaudeFilePermissionFixtures.write, ClaudeFilePermissionFixtures.edit,
            CodexFixtures.turnSucceeded, CodexFixtures.unknownEvent, OpenCodeFixtures.userSubmittedWork,
            OpenCodeFixtures.inputRequested, OpenCodeFixtures.inputProvided, OpenCodeFixtures.permissionRejected,
            OpenCodeFixtures.turnSucceeded, OpenCodeFixtures.turnFailed, OpenCodeFixtures.turnCancelled,
            OpenCodeFixtures.idle, OpenCodeFixtures.unknownEvent,
            OpenCodeFixtures.promptReceived, OpenCodeFixtures.secondPromptReceived, OpenCodeFixtures.promptWithoutVariant,
            OpenCodeFixtures.successWithoutVariant, OpenCodeFixtures.retryScheduled, OpenCodeFixtures.permissionAlwaysProvided]
        for data in fixtures { try check(JSONSerialization.jsonObject(with: data)) }
    }

    private func check(_ value: Any) throws {
        let enums: Set<String> = ["SessionStart", "SessionEnd", "UserPromptSubmit", "PermissionRequest", "PreToolUse",
            "PostToolUse", "Stop", "StopFailure", "startup", "clear", "other", "prompt_input_exit", "default", "Bash",
            "Write", "Edit", "setMode", "acceptEdits", "session",
            "agent-turn-complete", "session.status", "permission.asked", "permission.replied", "session.error",
            "message.updated", "busy", "idle", "once", "reject", "APIError", "MessageAbortedError", "assistant",
            "stop", "user", "retry", "always", "rate_limit", "FutureSyntheticEvent"]
        let keys = Set("session_id transcript_path cwd hook_event_name source prompt_id permission_mode prompt effort level stop_hook_active last_assistant_message error error_details background_tasks session_crons reason scratchpad_dir model tool_name tool_input command description file_path content old_string new_string replace_all tool_use_id tool_response duration_ms stdout stderr interrupted isImage noOutputExpected permission_suggestions type rules toolName ruleContent behavior destination thread-id turn-id client input-messages last-assistant-message id properties sessionID status permission patterns metadata always tool messageID callID requestID reply error name data message statusCode isRetryable responseBody responseHeaders info role time created completed parentID modelID providerID mode agent path root cost tokens total input output reasoning cache read write variant finish attempt next".split(separator: " ").map(String.init))
        if let object = value as? [String: Any] {
            for (key, child) in object {
                #expect(keys.contains(key) || key.hasPrefix("synthetic"), "Unapproved schema key (value withheld)")
                try check(child)
            }
        } else if let array = value as? [Any] {
            for child in array { try check(child) }
        } else if let text = value as? String {
            let identity = #"^(ses|prompt|tool|turn|evt|req|msg|call)-fixture-[0-9]+$"#
            #expect(enums.contains(text) || text.hasPrefix("synthetic") || text.range(of: identity, options: .regularExpression) != nil,
                    "Non-synthetic fixture value (withheld)")
            #expect(!text.contains("/") && !text.contains("@"), "Fixture location/account prohibited")
        }
    }
}
