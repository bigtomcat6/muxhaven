import Foundation

// Captured and documented structures, hand-authored with synthetic identities and text only.
// Round-2 Claude structures are retained alongside the richer round-4 variants.
enum ClaudeCodeFixtures {
    static let round4SessionBound = Data(#"""
    {"session_id":"ses-fixture-1","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","model":"synthetic","hook_event_name":"SessionStart","source":"startup"}
    """#.utf8)
    static let sessionCleared = Data(#"""
    {"session_id":"ses-fixture-2","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","hook_event_name":"SessionStart","source":"clear"}
    """#.utf8)
    static let round4UserSubmittedWork = Data(#"""
    {"session_id":"ses-fixture-1","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"prompt-fixture-1","permission_mode":"default","hook_event_name":"UserPromptSubmit","prompt":"synthetic"}
    """#.utf8)
    static let inputRequested = Data(#"""
    {"session_id":"ses-fixture-1","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"prompt-fixture-1","permission_mode":"default","effort":{"level":"synthetic"},"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"synthetic","description":"synthetic"},"permission_suggestions":[{"type":"synthetic","rules":[{"toolName":"synthetic","ruleContent":"synthetic"}],"behavior":"synthetic","destination":"synthetic"}]}
    """#.utf8)
    static let preToolUse = Data(#"""
    {"session_id":"ses-fixture-1","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"prompt-fixture-1","permission_mode":"default","effort":{"level":"synthetic"},"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"synthetic","description":"synthetic"},"tool_use_id":"tool-fixture-1"}
    """#.utf8)
    // A different prompt and command; not an answer to inputRequested.
    static let postToolUse = Data(#"""
    {"session_id":"ses-fixture-1","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"prompt-fixture-2","permission_mode":"synthetic","effort":{"level":"synthetic"},"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"synthetic-other","description":"synthetic"},"tool_use_id":"tool-fixture-2","duration_ms":1,"tool_response":{"stdout":"synthetic","stderr":"synthetic","interrupted":false,"isImage":false,"noOutputExpected":false}}
    """#.utf8)
    static let round4TurnSucceeded = Data(#"""
    {"session_id":"ses-fixture-1","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"prompt-fixture-2","permission_mode":"synthetic","effort":{"level":"synthetic"},"hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"synthetic","background_tasks":[],"session_crons":[]}
    """#.utf8)
    // Documented StopFailure shape, not a captured payload. Optional common fields are
    // added by tests rather than assumed present.
    static let turnFailed = Data(#"""
    {
      "session_id": "ses-fixture-1",
      "transcript_path": "synthetic",
      "cwd": "synthetic",
      "hook_event_name": "StopFailure",
      "error": "rate_limit",
      "error_details": "synthetic",
      "last_assistant_message": "synthetic"
    }
    """#.utf8)
    static let sessionClearEnded = Data(#"""
    {"session_id":"ses-fixture-1","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"prompt-fixture-2","hook_event_name":"SessionEnd","reason":"clear"}
    """#.utf8)
    static let round4SessionEnded = Data(#"""
    {"session_id":"ses-fixture-2","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","hook_event_name":"SessionEnd","reason":"prompt_input_exit"}
    """#.utf8)
    static let sessionBound = Data(#"""
    {
      "session_id": "ses-fixture-1",
      "transcript_path": "synthetic",
      "cwd": "synthetic",
      "hook_event_name": "SessionStart",
      "source": "startup"
    }
    """#.utf8)

    static let userSubmittedWork = Data(#"""
    {
      "session_id": "ses-fixture-1",
      "transcript_path": "synthetic",
      "cwd": "synthetic",
      "prompt_id": "synthetic",
      "permission_mode": "synthetic",
      "hook_event_name": "UserPromptSubmit",
      "prompt": "synthetic"
    }
    """#.utf8)

    static let turnSucceeded = Data(#"""
    {
      "session_id": "ses-fixture-1",
      "transcript_path": "synthetic",
      "cwd": "synthetic",
      "prompt_id": "synthetic",
      "permission_mode": "synthetic",
      "effort": { "level": "synthetic" },
      "hook_event_name": "Stop",
      "stop_hook_active": false,
      "last_assistant_message": "synthetic",
      "background_tasks": [],
      "session_crons": []
    }
    """#.utf8)

    static let sessionEnded = Data(#"""
    {
      "session_id": "ses-fixture-1",
      "transcript_path": "synthetic",
      "cwd": "synthetic",
      "prompt_id": "synthetic",
      "hook_event_name": "SessionEnd",
      "reason": "other"
    }
    """#.utf8)

    // Deliberately synthetic negative inputs, not additional observed events.
    static let unknownEvent = Data(#"""
    { "session_id": "ses-fixture-1", "hook_event_name": "FutureSyntheticEvent" }
    """#.utf8)
    static let malformed = Data("{".utf8)
}

// Captured Write/Edit PermissionRequest shapes from the 2026-10-24 report.
// Identities and text are synthetic; both inputs retain the exact observed field sets.
enum ClaudeFilePermissionFixtures {
    static let write = Data(#"""
    {"session_id":"synthetic-session","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"synthetic-prompt","permission_mode":"default","effort":{"level":"synthetic"},"hook_event_name":"PermissionRequest","tool_name":"Write","tool_input":{"file_path":"synthetic.txt","content":"synthetic"},"permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}]}
    """#.utf8)
    static let edit = Data(#"""
    {"session_id":"synthetic-session","transcript_path":"synthetic","cwd":"synthetic","scratchpad_dir":"synthetic","prompt_id":"synthetic-prompt-2","permission_mode":"default","effort":{"level":"synthetic"},"hook_event_name":"PermissionRequest","tool_name":"Edit","tool_input":{"file_path":"synthetic.txt","old_string":"synthetic-old","new_string":"synthetic-new","replace_all":false},"permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}]}
    """#.utf8)
}

enum CodexFixtures {
    static let turnSucceeded = Data(#"""
    {"type":"agent-turn-complete","thread-id":"ses-fixture-1","turn-id":"turn-fixture-1","cwd":"synthetic","client":"synthetic","input-messages":["synthetic"],"last-assistant-message":"synthetic"}
    """#.utf8)
    static let unknownEvent = Data(#"{"type":"synthetic"}"#.utf8)
    static let malformed = Data("{".utf8)
}

enum OpenCodeFixtures {
    // Round-4 structural report: six /event user-message updates with this complete shape.
    static let promptReceived = Data(#"""
    {"id":"evt-fixture-10","type":"message.updated","properties":{"sessionID":"ses-fixture-1","info":{"id":"msg-fixture-10","sessionID":"ses-fixture-1","role":"user","time":{"created":1},"agent":"synthetic","model":{"modelID":"synthetic","providerID":"synthetic","variant":"synthetic"}}}}
    """#.utf8)
    static let secondPromptReceived = Data(String(decoding: promptReceived, as: UTF8.self)
        .replacingOccurrences(of: "fixture-1", with: "fixture-2").utf8)
    static let userSubmittedWork = Data(#"""
    {"id":"evt-fixture-1","type":"session.status","properties":{"sessionID":"ses-fixture-1","status":{"type":"busy"}}}
    """#.utf8)
    static let inputRequested = Data(#"""
    {"id":"evt-fixture-2","type":"permission.asked","properties":{"id":"req-fixture-1","sessionID":"ses-fixture-1","permission":"synthetic","patterns":["synthetic"],"metadata":{"command":"synthetic"},"always":["synthetic"],"tool":{"messageID":"msg-fixture-1","callID":"call-fixture-1"}}}
    """#.utf8)
    static let inputProvided = Data(#"""
    {"id":"evt-fixture-3","type":"permission.replied","properties":{"sessionID":"ses-fixture-1","requestID":"req-fixture-1","reply":"once"}}
    """#.utf8)
    static let permissionRejected = Data(#"""
    {"id":"evt-fixture-4","type":"permission.replied","properties":{"sessionID":"ses-fixture-1","requestID":"req-fixture-1","reply":"reject"}}
    """#.utf8)
    static let turnFailed = Data(#"""
    {"id":"evt-fixture-5","type":"session.error","properties":{"sessionID":"ses-fixture-1","error":{"name":"APIError","data":{"message":"synthetic","statusCode":400,"isRetryable":false,"responseBody":"synthetic","responseHeaders":{"synthetic-1":"synthetic","synthetic-2":"synthetic","synthetic-3":"synthetic","synthetic-4":"synthetic","synthetic-5":"synthetic","synthetic-6":"synthetic","synthetic-7":"synthetic","synthetic-8":"synthetic","synthetic-9":"synthetic","synthetic-10":"synthetic","synthetic-11":"synthetic","synthetic-12":"synthetic","synthetic-13":"synthetic","synthetic-14":"synthetic","synthetic-15":"synthetic"},"metadata":{"synthetic":"synthetic"}}}}}
    """#.utf8)
    static let turnCancelled = Data(#"""
    {"id":"evt-fixture-6","type":"session.error","properties":{"sessionID":"ses-fixture-1","error":{"name":"MessageAbortedError","data":{"message":"synthetic"}}}}
    """#.utf8)
    static let turnSucceeded = Data(#"""
    {"id":"evt-fixture-7","type":"message.updated","properties":{"sessionID":"ses-fixture-1","info":{"id":"msg-fixture-2","sessionID":"ses-fixture-1","role":"assistant","time":{"created":1,"completed":2},"parentID":"msg-fixture-10","modelID":"synthetic","providerID":"synthetic","mode":"synthetic","agent":"synthetic","path":{"cwd":"synthetic","root":"synthetic"},"cost":0,"tokens":{"total":2,"input":1,"output":1,"reasoning":0,"cache":{"read":0,"write":0}},"variant":"synthetic","finish":"stop"}}}
    """#.utf8)
    static let idle = Data(#"""
    {"id":"evt-fixture-8","type":"session.status","properties":{"sessionID":"ses-fixture-1","status":{"type":"idle"}}}
    """#.utf8)
    static let unknownEvent = Data(#"{"id":"evt-fixture-9","type":"synthetic","properties":{}}"#.utf8)
    static let malformed = Data("{".utf8)
}

/// OpenCode 1.19.3 default-model structures verified against an isolated local provider.
extension OpenCodeFixtures {
    static let promptWithoutVariant = Data(String(decoding: promptReceived, as: UTF8.self)
        .replacingOccurrences(of: ",\"variant\":\"synthetic\"", with: "").utf8)
    static let successWithoutVariant = Data(String(decoding: turnSucceeded, as: UTF8.self)
        .replacingOccurrences(of: ",\"variant\":\"synthetic\"", with: "").utf8)
    static let retryScheduled = Data(#"""
    {"id":"evt-fixture-11","type":"session.status","properties":{"sessionID":"ses-fixture-1","status":{"type":"retry","attempt":1,"message":"synthetic","next":2}}}
    """#.utf8)
    static let permissionAlwaysProvided = Data(String(decoding: inputProvided, as: UTF8.self)
        .replacingOccurrences(of: "\"once\"", with: "\"always\"").utf8)
    // The server can emit busy/idle housekeeping after the completed message.
    static let defaultModelLifecycle = [promptWithoutVariant, userSubmittedWork, retryScheduled,
        userSubmittedWork, successWithoutVariant, userSubmittedWork, idle]
}
