import Dispatch
import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

/// Synthetic payloads for the seven managed hooks. They mirror captured field
/// sets; no provider process or user configuration is involved.
private enum ManagedClaudeFixtures {
    static func sessionStart(_ session: HarnessSessionID, source: String = "startup",
                             title: String? = nil) -> Data {
        payload(session, event: "SessionStart",
                fields: ["source": source, "session_title": title ?? NSNull()])
    }

    static func prompt(_ session: HarnessSessionID, _ prompt: String,
                       promptID: String? = nil) -> Data {
        payload(session, event: "UserPromptSubmit",
                fields: ["prompt": prompt, "prompt_id": promptID ?? NSNull()])
    }

    static func postTool(_ session: HarnessSessionID, promptID: String) -> Data {
        payload(session, event: "PostToolUse",
                fields: ["prompt_id": promptID, "tool_name": "Read",
                         "tool_input": ["file_path": "/synthetic"],
                         "tool_response": ["content": "synthetic"],
                         "tool_use_id": "tool-1"])
    }

    static func notification(_ session: HarnessSessionID, _ type: String) -> Data {
        payload(session, event: "Notification",
                fields: ["notification_type": type, "message": "synthetic",
                         "title": NSNull()])
    }

    static func stop(_ session: HarnessSessionID, promptID: String? = nil,
                     backgroundTasks: Int = 0) -> Data {
        payload(session, event: "Stop",
                fields: ["prompt_id": promptID ?? NSNull(),
                         "stop_hook_active": false,
                         "background_tasks": Array(repeating: ["id": "task"], count: backgroundTasks),
                         "session_crons": [Any]()])
    }

    static func sessionEnd(_ session: HarnessSessionID, reason: String) -> Data {
        payload(session, event: "SessionEnd", fields: ["reason": reason])
    }

    static func permissionRequest(_ session: HarnessSessionID, promptID: String?) -> Data {
        payload(session, event: "PermissionRequest",
                fields: ["prompt_id": promptID ?? NSNull(), "permission_mode": "default",
                         "tool_name": "Bash", "effort": ["level": "low"],
                         "tool_input": ["command": "synthetic", "description": "synthetic"],
                         "permission_suggestions": [[
                             "type": "addRules", "behavior": "allow", "destination": "localSettings",
                             "rules": [["toolName": "Bash", "ruleContent": "synthetic"]],
                         ]]])
    }

    /// Adds a field a newer Claude Code release might send.
    static func withFutureField(_ data: Data) -> Data {
        var object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        object["future_field"] = ["nested": true]
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func payload(_ session: HarnessSessionID, event: String,
                                fields: [String: Any]) -> Data {
        var object: [String: Any] = [
            "session_id": session.rawValue,
            "transcript_path": "/tmp/\(session.rawValue).jsonl",
            "cwd": "/synthetic",
            "hook_event_name": event,
        ]
        for (key, value) in fields where !(value is NSNull) { object[key] = value }
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

struct ClaudeManagedStatusTests {
    private let now = Date(timeIntervalSince1970: 200)
    private let first = HarnessSessionID("00000000-0000-4000-8000-000000000001")
    private let second = HarnessSessionID("00000000-0000-4000-8000-000000000002")

    private func withManagedRouter(_ body: (TerminalStatusRouter) throws -> Void) rethrows {
        let queue = DispatchQueue(label: "managed-claude-router")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: .shared, onChange: {})
            router.configureManagedClaude(transcriptRoot: nil, seed: nil)
            router.receive(.start(.claudeCode, port: nil), at: now)
            try body(router)
            router.terminalEnded()
        }
    }

    private func send(_ payload: Data, to router: TerminalStatusRouter,
                      at offset: TimeInterval = 1) {
        router.receive(payload, from: .claudeCode, at: now.addingTimeInterval(offset))
    }

    @Test func uncorrelatedStopCannotResolveANewerPrompt() throws {
        try withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "New task", promptID: "new"), to: router)
            let stop = try #require(ClaudeManagedEventParser.parse(ManagedClaudeFixtures.stop(first)))
            #expect(!router.receiveManagedClaudeStop(stop))
            #expect(router.activity?.status.agent == .working)
            send(ManagedClaudeFixtures.stop(first), to: router)
            #expect(router.activity?.status.agent == .working)
        }
    }

    @Test(arguments: [true, false]) func stopProofSurvivesEitherSocketOrder(statusFirst: Bool) throws {
        try withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "Earlier work", promptID: "old"), to: router)
            let oldBytes = ManagedClaudeFixtures.stop(first, promptID: "old")
            send(oldBytes, to: router)
            send(ManagedClaudeFixtures.prompt(first, "Current work", promptID: "current"), to: router)
            #expect(!router.receiveManagedClaudeStop(try #require(ClaudeManagedEventParser.parse(oldBytes))))
            let other = ManagedClaudeFixtures.stop(first, promptID: "unrelated")
            #expect(!router.receiveManagedClaudeStop(try #require(ClaudeManagedEventParser.parse(other))))
            #expect(router.activity?.status.agent == .working)
            let bytes = ManagedClaudeFixtures.stop(first, promptID: "current")
            if statusFirst { send(bytes, to: router) }
            let stop = try #require(ClaudeManagedEventParser.parse(bytes))
            #expect(router.receiveManagedClaudeStop(stop))
            if !statusFirst { send(bytes, to: router) }
            #expect(router.activity?.status.agent == .idle)

            send(ManagedClaudeFixtures.prompt(first, "No correlation"), to: router)
            let uncorrelated = ManagedClaudeFixtures.stop(first)
            #expect(!router.receiveManagedClaudeStop(try #require(ClaudeManagedEventParser.parse(uncorrelated))))
            #expect(!router.receiveManagedClaudeStop(stop))
            #expect(router.activity?.status.agent == .working)
        }
    }

    @Test func claudeNoticeBindingDoesNotFollowClearAndResumeBackToTheSameSession() throws {
        try withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            let earlier = try #require(router.liveClaudeBinding)
            send(ManagedClaudeFixtures.sessionStart(second, source: "clear"), to: router)
            send(ManagedClaudeFixtures.sessionStart(first, source: "resume"), to: router)
            let current = try #require(router.liveClaudeBinding)
            #expect(earlier.session == current.session)
            #expect(earlier != current)
        }
    }

    @Test func sixHooksMapToStateWithoutInventingCompletion() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            #expect(router.managedClaudeSession?.sessionID == first)
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.boundSession == first)
            #expect(router.activity?.status.lastTurnResult == nil)

            send(ManagedClaudeFixtures.prompt(first, "  Fix the tests\nplease ", promptID: "prompt-1"), to: router, at: 2)
            #expect(router.managedClaudeSession?.title == "Fix the tests please")
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.lastTurnResult == nil)

            send(ManagedClaudeFixtures.notification(first, "permission_prompt"), to: router, at: 3)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(router.activity?.status.agent == .waitingForInput)
            #expect(router.activity?.status.lastTurnResult == nil)

            send(ManagedClaudeFixtures.postTool(first, promptID: "prompt-1"), to: router, at: 4)
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.agent == .working)

            send(ManagedClaudeFixtures.notification(first, "idle_prompt"), to: router, at: 5)
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.agent == .idle)
            #expect(router.activity?.status.lastTurnResult == nil,
                    "An idle notification is not a completed turn")

            send(ManagedClaudeFixtures.prompt(first, "Next task", promptID: "prompt-2"), to: router, at: 6)
            send(ManagedClaudeFixtures.stop(first, promptID: "prompt-2", backgroundTasks: 1),
                 to: router, at: 7)
            #expect(router.managedClaudeSession?.state == .running,
                    "Background work keeps the conversation running")
            #expect(router.activity?.status.agent == .working)

            send(ManagedClaudeFixtures.stop(first, promptID: "prompt-2"), to: router, at: 8)
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.agent == .idle)
            #expect(router.activity?.status.lastTurnResult == nil,
                    "Stop and idle never fabricate a successful turn result")
        }
    }

    @Test func delayedClaudePostToolUseCannotReviveStoppedOrEarlierPrompts() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "First task", promptID: "prompt-1"), to: router, at: 2)
            send(ManagedClaudeFixtures.stop(first, promptID: "prompt-1"), to: router, at: 3)
            send(ManagedClaudeFixtures.postTool(first, promptID: "prompt-1"), to: router, at: 4)
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.agent == .idle)

            send(ManagedClaudeFixtures.prompt(first, "Second task", promptID: "prompt-2"), to: router, at: 5)
            send(ManagedClaudeFixtures.notification(first, "permission_prompt"), to: router, at: 6)
            send(ManagedClaudeFixtures.postTool(first, promptID: "prompt-1"), to: router, at: 7)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(router.activity?.status.agent == .waitingForInput)
            send(ManagedClaudeFixtures.postTool(first, promptID: "prompt-2"), to: router, at: 8)
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.agent == .working)

            send(ManagedClaudeFixtures.prompt(first, "Uncorrelated task"), to: router, at: 9)
            send(ManagedClaudeFixtures.notification(first, "permission_prompt"), to: router, at: 10)
            send(ManagedClaudeFixtures.postTool(first, promptID: "prompt-2"), to: router, at: 11)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
        }
    }

    @Test func staleOldSessionEventsNeverOverwriteTheSuccessor() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "First task"), to: router, at: 2)
            send(ManagedClaudeFixtures.sessionEnd(first, reason: "clear"), to: router, at: 3)
            #expect(router.managedClaudeSession?.sessionID == first)
            #expect(router.managedClaudeSession?.state == .ended)

            // A clear/resume SessionEnd may arrive before the successor's
            // SessionStart. Its prompt can bind the new conversation first.
            send(ManagedClaudeFixtures.prompt(second, "Second task"), to: router, at: 4)
            #expect(router.managedClaudeSession?.sessionID == second)
            #expect(router.managedClaudeSession?.title == "Second task")
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.boundSession == second)

            // Late same-session start preserves the first prompt title/state.
            send(ManagedClaudeFixtures.sessionStart(second, source: "clear"), to: router, at: 5)
            #expect(router.managedClaudeSession?.title == "Second task")
            #expect(router.managedClaudeSession?.state == .running)

            // Old session's delayed events belong to history, not this binding.
            send(ManagedClaudeFixtures.sessionEnd(first, reason: "clear"), to: router, at: 6)
            send(ManagedClaudeFixtures.prompt(first, "Late first task"), to: router, at: 7)
            send(ManagedClaudeFixtures.notification(first, "permission_prompt"), to: router, at: 8)
            send(ManagedClaudeFixtures.stop(first, promptID: "old"), to: router, at: 9)
            #expect(router.managedClaudeSession?.sessionID == second)
            #expect(router.managedClaudeSession?.title == "Second task")
            #expect(router.activity?.status.boundSession == second)
        }
    }

    @Test func startBeforeEndTransitionsToTheSuccessorOnItsFirstEvent() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "First task"), to: router, at: 2)
            send(ManagedClaudeFixtures.sessionStart(second, source: "resume"), to: router, at: 3)
            #expect(router.managedClaudeSession?.sessionID == second)
            #expect(router.managedClaudeSession?.state == .idle)

            send(ManagedClaudeFixtures.sessionEnd(first, reason: "resume"), to: router, at: 4)
            #expect(router.managedClaudeSession?.sessionID == second,
                    "The delayed previous SessionEnd cannot replace the successor")
            send(ManagedClaudeFixtures.prompt(second, "Resumed task"), to: router, at: 5)
            #expect(router.managedClaudeSession?.title == "Resumed task")
            #expect(router.managedClaudeSession?.state == .running)
        }
    }

    @Test func capturedOptionalFieldsAndLongBoundPathsAreAccepted() throws {
        let payload = Data(#"""
        {"session_id":"00000000-0000-4000-8000-000000000001","transcript_path":"\/synthetic\/transcripts\/00000000-0000-4000-8000-000000000001.jsonl","cwd":"\/synthetic","scratchpad_dir":"\/synthetic\/scratchpad","prompt_id":"prompt-fixture-2","permission_mode":"default","effort":{"level":"low"},"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"file_path":"synthetic"},"tool_response":{"content":"synthetic"},"tool_use_id":"tool-fixture-2","duration_ms":1}
        """#.utf8)
        let parsed = try #require(ClaudeManagedEventParser.parse(payload))
        #expect(parsed.payload == .postToolUse(promptID: "prompt-fixture-2"))

        let longPathPayload = Data(#"""
        {"session_id":"00000000-0000-4000-8000-000000000001","transcript_path":"\/synthetic\/\#(String(repeating: "b", count: 300))\/00000000-0000-4000-8000-000000000001.jsonl","cwd":"\/synthetic","hook_event_name":"SessionEnd","reason":"clear","prompt_id":"prompt-fixture-2"}
        """#.utf8)
        #expect(ClaudeManagedEventParser.parse(longPathPayload)?.payload == .sessionEnd(reason: "clear"))

        let wrongTail = Data(#"""
        {"session_id":"00000000-0000-4000-8000-000000000001","transcript_path":"\/synthetic\/00000000-0000-4000-8000-000000000002.jsonl","cwd":"\/synthetic","hook_event_name":"Stop","stop_hook_active":false,"session_cron":[]}
        """#.utf8)
        #expect(ClaudeManagedEventParser.parse(wrongTail) == nil,
                "Invalid managed frames must not fall through to legacy parsing")
    }

    @Test func invalidManagedStopCannotFallThroughToLegacySuccess() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "Work"), to: router, at: 2)
            // Valid legacy Stop shape, canonical transcript would matter for the
            // managed parser; the managed marker must reject it after the wire
            // expression is invalid instead of reporting success through legacy.
            let legacyStop = Data(#"""
            {"session_id":"00000000-0000-4000-8000-000000000001","transcript_path":"synthetic","cwd":"synthetic","hook_event_name":"Stop","stop_hook_active":false,"background_tasks":[],"session_crons":[]}
            """#.utf8)
            send(legacyStop, to: router, at: 3)
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.lastTurnResult == nil)
        }
    }

    @Test func endBeforeSuccessorStartBindsTheExplicitLifecycle() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "First task"), to: router, at: 2)
            send(ManagedClaudeFixtures.sessionEnd(first, reason: "clear"), to: router, at: 3)
            #expect(router.managedClaudeSession?.state == .ended)
            send(ManagedClaudeFixtures.postTool(first, promptID: "delayed"), to: router, at: 4)
            send(ManagedClaudeFixtures.prompt(first, "Delayed old prompt"), to: router, at: 5)
            #expect(router.managedClaudeSession?.state == .ended)
            send(ManagedClaudeFixtures.sessionStart(second, source: "clear"), to: router, at: 6)
            #expect(router.managedClaudeSession?.sessionID == second)
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.boundSession == second)
            #expect(router.claudeResumeEvidenceMatches(second) == false,
                    "A clear transition is not fresh --resume evidence")
            // A late start for the successor keeps its first prompt title.
            send(ManagedClaudeFixtures.prompt(second, "Second task"), to: router, at: 7)
            send(ManagedClaudeFixtures.sessionStart(second, source: "clear"), to: router, at: 8)
            #expect(router.managedClaudeSession?.title == "Second task")
            #expect(router.managedClaudeSession?.state == .running)
        }
    }

    @Test func resumeSeedKeepsTheVerifiedTitleAcrossLateStart() {
        let seed = ClaudeCodeSession(sessionID: first, transcriptPath: "/tmp/\(first.rawValue).jsonl",
                                     title: "Saved prompt", state: .idle)
        let queue = DispatchQueue(label: "managed-claude-seed")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: .shared, onChange: {})
            router.configureManagedClaude(transcriptRoot: nil, seed: seed)
            router.receive(.start(.claudeCode, port: nil), at: now)
            #expect(router.managedClaudeSession == seed)
            send(ManagedClaudeFixtures.sessionStart(first, source: "resume"), to: router)
            #expect(router.managedClaudeSession?.title == "Saved prompt")
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.boundSession == first)
            router.terminalEnded()
            #expect(router.managedClaudeSession?.state == .ended)
        }
    }

    @Test func permissionRequestConfirmsBeforeTheDelayedNotification() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "Work", promptID: "prompt-1"), to: router, at: 2)
            send(ManagedClaudeFixtures.permissionRequest(first, promptID: "prompt-1"), to: router, at: 3)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(router.activity?.status.agent == .waitingForInput)
            #expect(router.activity?.status.lastTurnResult == nil)

            // Claude sends the permission Notification only after the dialog
            // stays open for a while; it confirms what is already shown.
            send(ManagedClaudeFixtures.notification(first, "permission_prompt"), to: router, at: 4)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            send(ManagedClaudeFixtures.postTool(first, promptID: "prompt-1"), to: router, at: 5)
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.agent == .working)
        }
    }

    @Test func stalePermissionRequestsCannotReopenConfirmation() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "Work", promptID: "prompt-2"), to: router, at: 2)
            send(ManagedClaudeFixtures.permissionRequest(first, promptID: "prompt-1"), to: router, at: 3)
            send(ManagedClaudeFixtures.permissionRequest(second, promptID: "prompt-2"), to: router, at: 4)
            #expect(router.managedClaudeSession?.state == .running)

            send(ManagedClaudeFixtures.stop(first, promptID: "prompt-2"), to: router, at: 5)
            send(ManagedClaudeFixtures.permissionRequest(first, promptID: "prompt-2"), to: router, at: 6)
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.agent == .idle)
        }
    }

    @Test func fieldsAddedByNewerClaudeReleasesDoNotDropEvents() {
        withManagedRouter { router in
            let future = ManagedClaudeFixtures.withFutureField
            send(future(ManagedClaudeFixtures.sessionStart(first)), to: router)
            #expect(router.managedClaudeSession?.sessionID == first)
            send(future(ManagedClaudeFixtures.prompt(first, "Work", promptID: "prompt-1")), to: router, at: 2)
            #expect(router.managedClaudeSession?.state == .running)
            send(future(ManagedClaudeFixtures.permissionRequest(first, promptID: "prompt-1")), to: router, at: 3)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            send(future(ManagedClaudeFixtures.postTool(first, promptID: "prompt-1")), to: router, at: 4)
            #expect(router.managedClaudeSession?.state == .running)
            send(future(ManagedClaudeFixtures.stop(first, promptID: "prompt-1")), to: router, at: 5)
            #expect(router.managedClaudeSession?.state == .idle)
            #expect(router.activity?.status.lastTurnResult == nil,
                    "An extra field never turns Stop into completion evidence")
        }
    }

    @Test func knownFieldsWithTheWrongTypeAreStillRejected() {
        let wrongPromptID = Data(#"""
        {"session_id":"00000000-0000-4000-8000-000000000001","transcript_path":"\/synthetic\/00000000-0000-4000-8000-000000000001.jsonl","cwd":"\/synthetic","hook_event_name":"UserPromptSubmit","prompt":"Work","prompt_id":7}
        """#.utf8)
        #expect(ClaudeManagedEventParser.parse(wrongPromptID) == nil)
        let wrongStopFlag = Data(#"""
        {"session_id":"00000000-0000-4000-8000-000000000001","transcript_path":"\/synthetic\/00000000-0000-4000-8000-000000000001.jsonl","cwd":"\/synthetic","hook_event_name":"Stop","stop_hook_active":"false","background_tasks":[],"session_crons":[]}
        """#.utf8)
        #expect(ClaudeManagedEventParser.parse(wrongStopFlag) == nil)
        let missingTool = Data(#"""
        {"session_id":"00000000-0000-4000-8000-000000000001","transcript_path":"\/synthetic\/00000000-0000-4000-8000-000000000001.jsonl","cwd":"\/synthetic","hook_event_name":"PermissionRequest","prompt_id":"prompt-1"}
        """#.utf8)
        #expect(ClaudeManagedEventParser.parse(missingTool) == nil)
    }

    @Test func categoryNotificationsDoNotBecomeConfirmation() {
        withManagedRouter { router in
            send(ManagedClaudeFixtures.sessionStart(first), to: router)
            send(ManagedClaudeFixtures.prompt(first, "Work"), to: router, at: 2)
            send(ManagedClaudeFixtures.notification(first, "auth_success"), to: router, at: 3)
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.agent == .working)
        }
    }
}
