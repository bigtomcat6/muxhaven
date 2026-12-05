import Dispatch
import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

struct ClaudePermissionPayloadTests {
    private func payload(_ tool: String, input: [String: Any],
                         extra: [String: Any] = [:]) -> Data {
        var object: [String: Any] = [
            "session_id": "00000000-0000-4000-8000-000000000001",
            "transcript_path": "/tmp/00000000-0000-4000-8000-000000000001.jsonl",
            "cwd": "/synthetic",
            "hook_event_name": "PermissionRequest",
            "prompt_id": "prompt-1",
            "permission_mode": "default",
            "tool_name": tool,
            "tool_input": input,
            "effort": ["level": "low"],
            "permission_suggestions": [[
                "type": "addRules", "behavior": "allow", "destination": "localSettings",
                "rules": [["toolName": tool, "ruleContent": "synthetic"]],
            ]],
        ]
        for (key, value) in extra { object[key] = value }
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    @Test func exactBashAndReadAreTheOnlyGUIShapes() throws {
        let bash = try #require(ClaudePermissionPayload.parse(payload(
            "Bash", input: ["command": "git status --short", "description": "list changes"])))
        #expect(bash.toolName == "Bash")
        #expect(bash.summary == "git status --short")
        #expect(bash.promptID == "prompt-1")

        let read = try #require(ClaudePermissionPayload.parse(payload(
            "Read", input: ["file_path": "/Users/synthetic/notes.txt"])))
        #expect(read.summary == "/Users/synthetic/notes.txt")
        #expect(ClaudePermissionPayload.parse(payload(
            "Read", input: ["file_path": "/tmp/a", "offset": 10, "limit": 20])) != nil)
    }

    @Test func otherToolsAndBehaviorChangingDataFallBackToTheTUI() {
        #expect(ClaudePermissionPayload.parse(payload("Bash", input: [
            "command": "ls", "timeout": 120_000,
        ])) == nil)
        #expect(ClaudePermissionPayload.parse(payload("Read", input: [
            "file_path": "/tmp/a", "pages": "1-2",
        ])) == nil)
        #expect(ClaudePermissionPayload.parse(payload("Read", input: [
            "file_path": "relative/path",
        ])) == nil)
        #expect(ClaudePermissionPayload.parse(payload("Read", input: [
            "file_path": "/tmp/../secret",
        ])) == nil)
        for tool in ["Write", "Edit", "AskUserQuestion", "ExitPlanMode", "WebFetch"] {
            #expect(ClaudePermissionPayload.parse(payload(tool, input: [:])) == nil)
        }
        var unknown = payload("Bash", input: ["command": "ls"])
        unknown.append(Data(" ".utf8))
        #expect(ClaudePermissionPayload.parse(unknown) != nil)
    }

    @Test func topLevelFieldsAddedByNewerClaudeReleasesKeepTheGUIPath() throws {
        let detail = try #require(ClaudePermissionPayload.parse(payload(
            "Bash", input: ["command": "git status"],
            extra: ["future_field": ["nested": true], "agent_id": "synthetic-agent"])))
        #expect(detail.summary == "git status")
        // Known fields keep their types, and tool_input stays exact.
        #expect(ClaudePermissionPayload.parse(payload(
            "Bash", input: ["command": "ls"], extra: ["permission_mode": 1])) == nil)
        #expect(ClaudePermissionPayload.parse(payload(
            "Bash", input: ["command": "ls"], extra: ["scratchpad_dir": ["nested": true]])) == nil)
        #expect(ClaudePermissionPayload.parse(payload(
            "Bash", input: ["command": "ls", "future_input": true])) == nil)
    }

    @Test func summaryIsExactAndRejectsInvisibleOrTruncatedText() throws {
        let command = String(repeating: "a", count: ClaudePermissionPayload.maximumSummaryBytes)
        let accepted = try #require(ClaudePermissionPayload.parse(payload("Bash", input: ["command": command])))
        #expect(accepted.summary == command, "A maximum-size command is shown in full")

        for text in ["line\nbreak", "tab\there", "bidi\u{202E}spoof", "sep\u{2028}arator",
                     "zero\u{200B}width", "bom\u{FEFF}here", "over"] {
            let value = text == "over" ? String(repeating: "a", count: 1_025) : text
            #expect(ClaudePermissionPayload.parse(payload("Bash", input: ["command": value])) == nil)
        }
    }
}

struct ClaudePermissionWatchTests {
    @Test func controlEpochBindingIsExactAndCancellationRejectsIt() {
        let watch = ClaudePermissionWatch(terminal: TerminalSessionID(),
                                          attachment: UUID())
        let first = UUID(), second = UUID()
        #expect(watch.bindControlEpoch(first))
        #expect(watch.bindControlEpoch(first))
        #expect(!watch.bindControlEpoch(second))
        #expect(watch.controlEpoch == first)
        #expect(watch.activate())
        #expect(watch.bindControlEpoch(first))
        watch.cancel()
        #expect(!watch.bindControlEpoch(UUID()))
        #expect(!watch.activate())
    }
}

struct ClaudePermissionRouterTests {
    private let now = Date(timeIntervalSince1970: 500)
    private let first = HarnessSessionID("00000000-0000-4000-8000-000000000001")
    private let second = HarnessSessionID("00000000-0000-4000-8000-000000000002")

    private func payload(_ session: HarnessSessionID, event: String,
                         fields: [String: Any] = [:]) -> Data {
        var object: [String: Any] = [
            "session_id": session.rawValue,
            "transcript_path": "/tmp/\(session.rawValue).jsonl",
            "cwd": "/synthetic",
            "hook_event_name": event,
        ]
        for (key, value) in fields { object[key] = value }
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func withRouter(_ body: (TerminalStatusRouter, LockedChanges) -> Void) {
        let queue = DispatchQueue(label: "claude-permission-router")
        let changes = LockedChanges()
        queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: .shared,
                onClaudePermissionChange: { changes.append($0) }, onChange: {})
            router.configureManagedClaude(transcriptRoot: nil, seed: nil)
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(payload(first, event: "SessionStart", fields: ["source": "startup"]),
                           from: .claudeCode, at: now)
            router.receive(payload(first, event: "UserPromptSubmit", fields: [
                "prompt": "Do work", "prompt_id": "prompt-1"]), from: .claudeCode, at: now)
            body(router, changes)
            router.terminalEnded()
        }
    }

    private func offer(_ router: TerminalStatusRouter, id: UUID = UUID(),
                       prompt: String = "prompt-1", acknowledge: () -> Bool = { true }) -> Bool {
        router.offerClaudePermission(requestID: id, event: ClaudeManagedEvent(
            session: first, transcriptPath: nil,
            payload: .permissionRequest(promptID: prompt)),
            detail: ClaudePermissionDetail(toolName: "Bash", summary: "git status",
                                           session: first, promptID: prompt), acknowledge: acknowledge)
    }

    @Test func firstVerdictWinsAndClearsConfirmationWithoutCompletion() {
        withRouter { router, changes in
            let id = UUID()
            #expect(offer(router, id: id))
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(router.activity?.status.lastTurnResult == nil)
            #expect(router.managedClaudePermission?.request.summary == "git status")
            #expect(router.answerClaudePermission(requestID: id, decision: .allow))
            #expect(router.managedClaudeSession?.state == .running)
            #expect(router.activity?.status.lastTurnResult == nil)
            #expect(!router.answerClaudePermission(requestID: id, decision: .deny),
                    "A repeated click cannot redeem twice")
            #expect(changes.values.contains(.cleared(id)))
        }
    }

    @Test func acceptedSessionChangeStopAndPostToolUseClearOnlyTheirOwnRequest() {
        withRouter { router, changes in
            let oldID = UUID()
            #expect(offer(router, id: oldID))
            // A successor start is an accepted session change and invalidates the old question.
            router.receive(payload(second, event: "SessionStart", fields: ["source": "resume"]),
                           from: .claudeCode, at: now.addingTimeInterval(1))
            #expect(changes.values.contains(.cleared(oldID)))
            #expect(router.managedClaudePermission == nil)
            router.receive(payload(second, event: "UserPromptSubmit", fields: [
                "prompt": "New work", "prompt_id": "prompt-2"]),
                           from: .claudeCode, at: now.addingTimeInterval(2))
            let newID = UUID()
            #expect(router.offerClaudePermission(requestID: newID,
                event: ClaudeManagedEvent(session: second, transcriptPath: nil,
                    payload: .permissionRequest(promptID: "prompt-2")),
                detail: ClaudePermissionDetail(toolName: "Read", summary: "/tmp/new",
                                               session: second, promptID: "prompt-2")))
            // A delayed Stop from the old session must not clear the new request.
            router.receive(payload(first, event: "Stop", fields: [
                "prompt_id": "prompt-1", "stop_hook_active": false,
                "background_tasks": [], "session_crons": []]),
                           from: .claudeCode, at: now.addingTimeInterval(3))
            #expect(router.managedClaudePermission?.requestID == newID)
            router.receive(payload(second, event: "Stop", fields: [
                "prompt_id": "prompt-2", "stop_hook_active": false,
                "background_tasks": [], "session_crons": []]),
                           from: .claudeCode, at: now.addingTimeInterval(4))
            #expect(router.managedClaudePermission == nil)

            let afterStop = UUID()
            router.receive(payload(second, event: "UserPromptSubmit", fields: [
                "prompt": "Third", "prompt_id": "prompt-3"]),
                           from: .claudeCode, at: now.addingTimeInterval(5))
            #expect(router.offerClaudePermission(requestID: afterStop,
                event: ClaudeManagedEvent(session: second, transcriptPath: nil,
                    payload: .permissionRequest(promptID: "prompt-3")),
                detail: ClaudePermissionDetail(toolName: "Bash", summary: "ls",
                                               session: second, promptID: "prompt-3")))
            router.receive(payload(second, event: "PostToolUse", fields: [
                "prompt_id": "prompt-3", "tool_name": "Read",
                "tool_input": ["file_path": "/tmp/a"], "tool_use_id": "tool-1",
                "tool_response": ["content": "x"]]),
                           from: .claudeCode, at: now.addingTimeInterval(6))
            #expect(router.managedClaudePermission == nil)
        }
    }

    @Test func newPromptInTheSameSessionInvalidatesTheOldQuestion() {
        withRouter { router, changes in
            let old = UUID()
            #expect(offer(router, id: old))
            router.receive(payload(first, event: "UserPromptSubmit", fields: [
                "prompt": "New work", "prompt_id": "prompt-2"]),
                           from: .claudeCode, at: now.addingTimeInterval(1))
            #expect(router.managedClaudePermission == nil)
            #expect(changes.values.contains(.cleared(old)))
            #expect(!router.answerClaudePermission(requestID: old, decision: .allow, commit: {
                Issue.record("An old prompt reached the helper verdict writer")
                return true
            }))
            #expect(!offer(router, id: UUID(), prompt: "prompt-1"))
            #expect(offer(router, id: UUID(), prompt: "prompt-2"))
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
        }
    }

    @Test func failedAckNeverInstallsAndFailedDeliveryDoesNotClearConfirmation() {
        withRouter { router, _ in
            let id = UUID()
            let offered = offer(router, id: id, acknowledge: {
                #expect(router.managedClaudePermission == nil)
                return false
            })
            #expect(!offered)
            #expect(router.managedClaudePermission == nil)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(offer(router, id: id))
            #expect(!router.answerClaudePermission(requestID: id, decision: .allow, commit: { false }))
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
        }
    }

    @Test func terminalEndClearsPendingAndLateOldPermissionCannotReopen() {
        withRouter { router, changes in
            let id = UUID()
            #expect(offer(router, id: id))
            router.terminalEnded()
            #expect(router.managedClaudePermission == nil)
            #expect(changes.values.contains(.cleared(id)))
            #expect(!offer(router, id: UUID()))
        }
    }
}

private final class LockedChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ClaudePermissionChange] = []
    func append(_ change: ClaudePermissionChange) { lock.withLock { stored.append(change) } }
    var values: [ClaudePermissionChange] { lock.withLock { stored } }
}

struct ClaudePermissionCapabilityTests {
    @Test func hostIdentityIsNeverInheritedByOpenCodeOrSavedEnvironments() {
        let key = ClaudePermissionIngress.hostIdentityEnvironmentKey
        var spec = TerminalLaunchSpec(executable: "/bin/sh", workingDirectory: "/tmp",
                                      title: "fixture", harness: .shell)
        spec.environment = ["KEEP": "1"]
        let made = HarnessLaunchEnvironment.make(spec, base: [key: "inherited", "HOME": "/tmp"])
        #expect(made[key] == nil)
        let conversation = HarnessLaunchEnvironment.conversation(
            base: [key: "inherited", "HOME": "/tmp"],
            saved: [key: "saved", "PATH": "/usr/bin"],
            configuration: nil)
        #expect(conversation[key] == nil)
        #expect(conversation["PATH"] == "/usr/bin")
    }

    @Test func revisionIsExactAndAbsentForOlderHosts() throws {
        let current = HostRuntimeInfo(buildIdentity: nil,
            claudePermissionRevision: HostRuntimeInfo.currentClaudePermissionRevision)
        #expect(current.supportsClaudePermission)
        #expect(!HostRuntimeInfo(buildIdentity: nil).supportsClaudePermission)
        #expect(!HostRuntimeInfo(buildIdentity: nil, claudePermissionRevision: 2)
            .supportsClaudePermission)

        let oldHello = try JSONDecoder().decode(HostHello.self, from: Data(
            #"{"version":1,"hostID":"00000000-0000-0000-0000-000000000001","generation":"00000000-0000-0000-0000-000000000002"}"#.utf8))
        #expect(!oldHello.supportsClaudePermission)
        let hello = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                              claudePermissionRevision: 1)
        #expect(hello.supportsClaudePermission)
        let encoded = try JSONEncoder().encode(hello)
        #expect(try JSONDecoder().decode(HostHello.self, from: encoded).supportsClaudePermission)
    }
}
