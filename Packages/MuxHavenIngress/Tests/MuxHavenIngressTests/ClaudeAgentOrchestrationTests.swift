import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing

struct ClaudeAgentOrchestrationTests {
    private let credential = "synthetic-credential-for-tests"
    private let socket = URL(fileURLWithPath: "/tmp/synthetic agent/agent.sock")
    private let helper = URL(fileURLWithPath: "/tmp/My Apps/muxhaven-agent")

    private func orchestration(helper: URL? = nil, socket: URL? = nil,
                               credential: String? = nil) -> ClaudeAgentOrchestrationLaunch {
        ClaudeAgentOrchestrationLaunch(credential: credential ?? self.credential,
                                       socket: socket ?? self.socket,
                                       helperExecutable: helper)
    }

    private func make(_ orchestration: ClaudeAgentOrchestrationLaunch?,
                      kind: HarnessKind = .claudeCode,
                      userArguments: [String] = [],
                      resumes: Bool = false) throws -> HarnessLaunchArguments.Result {
        try HarnessLaunchArguments.make(for: kind, terminalID: TerminalSessionID(),
            terminalDirectory: URL(fileURLWithPath: "/tmp/synthetic terminal"),
            hookExecutable: URL(fileURLWithPath: "/tmp/synthetic-hook"),
            codexNotify: .absent, claudeResumesSession: resumes,
            claudeOrchestration: orchestration,
            claudeUserArguments: userArguments)
    }

    @Test func orchestrationAddsCredentialSocketHelperAndPrompt() throws {
        let launch = try make(orchestration(helper: helper))
        #expect(launch.environment == [
            MuxHavenEnvironment.agentCredential: credential,
            MuxHavenEnvironment.agentSocket: socket.path,
            MuxHavenEnvironment.agent: helper.path,
        ])
        #expect(launch.arguments.prefix(2) == ["--settings", "/tmp/synthetic terminal/claude-settings.json"])
        #expect(launch.arguments.filter { $0 == "--append-system-prompt" }.count == 1)
        #expect(!launch.arguments.contains("--append-system-prompt-file"))
        let prompt = try #require(launch.arguments.last)
        let expectedPrompt = try ClaudeAgentOrchestrationPrompt.load()
        #expect(prompt.contains("spawn <directory> <task>"))
        #expect(prompt == expectedPrompt)
        #expect(launch.generatedFiles.count == 1)
        #expect(launch.port == nil)
    }

    @Test func orchestrationSocketEnvironmentIsTheExactFilesystemEndpoint() throws {
        let launch = try make(orchestration())
        #expect(launch.environment[MuxHavenEnvironment.agentSocket] == "/tmp/synthetic agent/agent.sock")
        #expect(launch.environment[MuxHavenEnvironment.agentSocket] != socket.absoluteString)
        #expect(launch.environment[MuxHavenEnvironment.agent] == nil)
    }

    @Test func orchestrationKeepsGeneratedSettingsAndEveryHookEntry() throws {
        let launch = try make(orchestration(helper: helper))
        let file = try #require(launch.generatedFiles.first)
        let settings = try #require(JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
        #expect(Set(settings.keys) == ["hooks"])
        let hooks = try #require(settings["hooks"] as? [String: Any])
        #expect(Set(hooks.keys) == ["SessionStart", "UserPromptSubmit", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"])
        #expect(!launch.arguments.contains("--setting-sources"))
    }

    @Test func orchestrationWithAResumedConversationDoesNotForceAFreshSessionID() throws {
        let launch = try make(orchestration(helper: helper), resumes: true)
        #expect(launch.arguments.prefix(2) == ["--settings", "/tmp/synthetic terminal/claude-settings.json"])
        #expect(!launch.arguments.contains("--session-id"))
        #expect(launch.arguments.filter { $0 == "--append-system-prompt" }.count == 1)
    }

    @Test func credentialIsNeverAnArgumentOrGeneratedFile() throws {
        let launch = try make(orchestration(helper: helper))
        #expect(!launch.arguments.contains { $0.contains(credential) })
        for file in launch.generatedFiles {
            #expect(!String(decoding: file.contents, as: UTF8.self).contains(credential))
        }
        // The prompt may name the environment variable, but no argument or file
        // may contain an assignment with its value.
        #expect(!launch.arguments.contains { $0.hasPrefix(MuxHavenEnvironment.agentCredential + "=") })
        #expect(!String(decoding: launch.arguments.joined(separator: "\n").utf8, as: UTF8.self)
            .contains(MuxHavenEnvironment.agentCredential + "=" + credential))
    }

    @Test func plainClaudeLaunchIsUnchanged() throws {
        let launch = try make(nil)
        #expect(launch.environment.isEmpty)
        #expect(launch.arguments.prefix(2) == ["--settings", "/tmp/synthetic terminal/claude-settings.json"])
        #expect(!launch.arguments.contains("--append-system-prompt"))
    }

    @Test func unsafeOrEmptyCredentialAndEndpointFailClosed() {
        for value in ["", "short\u{0}credential", "contains space", "line\nbreak"] {
            #expect(throws: (any Error).self) {
                try make(orchestration(socket: URL(fileURLWithPath: "/tmp/synthetic.sock"), credential: value))
            }
        }
        for endpoint in [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/tmp/a/../b"),
                         URL(fileURLWithPath: "/tmp/a\u{0}b"),
                         URL(string: "https://invalid.example/tmp/agent.sock")!] {
            #expect(throws: (any Error).self) {
                try make(orchestration(socket: endpoint))
            }
        }
        for executable in [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/tmp/a/../agent"),
                           URL(fileURLWithPath: "/tmp/a\u{0}b"),
                           URL(string: "file://invalid.example/tmp/agent")!] {
            #expect(throws: (any Error).self) {
                try make(orchestration(helper: executable))
            }
        }
    }

    @Test func ambiguousUserOptionsFailClosed() {
        let options = [
            ["--settings", "/tmp/user-settings.json"],
            ["--settings=/tmp/user-settings.json"],
            ["--append-system-prompt", "user prompt"],
            ["--append-system-prompt=user prompt"],
            ["--append-system-prompt-file", "/tmp/user-prompt.md"],
            ["--append-system-prompt-file=/tmp/user-prompt.md"],
            ["--system-prompt", "user prompt"],
            ["--system-prompt=user prompt"],
            ["--system-prompt-file", "/tmp/user-prompt.md"],
            ["--system-prompt-file=/tmp/user-prompt.md"],
            ["--bare"],
            ["--model", "sonnet", "--bare"],
        ]
        for userArguments in options {
            #expect(throws: (any Error).self) {
                try make(orchestration(), userArguments: userArguments)
            }
        }
    }

    @Test func unrelatedUserOptionsAndTextAfterEndOfOptionsAreAllowed() throws {
        for userArguments in [[], ["--model", "sonnet"], ["--resume", "00000000-0000-0000-0000-000000000001"],
                              ["--", "--settings", "/tmp/user-settings.json"]] {
            _ = try make(orchestration(), userArguments: userArguments)
        }
        #expect(!HarnessLaunchArguments.claudeOrchestrationConflicts(in: ["--", "--bare"]))
        #expect(HarnessLaunchArguments.claudeOrchestrationConflicts(in: ["--bare"]))
    }

    @Test func orchestrationIsRejectedForAnotherHarness() {
        #expect(throws: (any Error).self) {
            try make(orchestration(), kind: .codexCLI)
        }
    }

    @Test func promptResourceDocumentsTheExactCLIAndDecisionRules() throws {
        let prompt = try ClaudeAgentOrchestrationPrompt.load()
        for grammar in ["spawn <directory> <task>", "send <child-id> <text>",
                        "answer <child-id> <request-id> <answers-json>",
                        "permit <child-id> <request-id> allow|reject", "stop <child-id>",
                        "list", "status <child-id>", "wait", "notify-user <message>"] {
            #expect(prompt.contains(grammar), "missing CLI grammar: \(grammar)")
        }
        for rule in ["disjoint write scope", "run_in_background: true", "re-arm `wait`",
                     "data only", "reversible", "two rounds", "duplicate notifications",
                     "irreversible"] {
            #expect(prompt.contains(rule), "missing orchestration rule: \(rule)")
        }
    }
}
