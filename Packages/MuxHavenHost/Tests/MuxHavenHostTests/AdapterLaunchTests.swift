import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

struct AdapterLaunchTests {
    /// Mirrors `HarnessLaunchEnvironment.inheritedLaunchKeys`; keeping the expected
    /// names here makes deleting a scrub entry or moving the scrub after the merge fail.
    private let inheritedLaunchKeys = [
        MuxHavenEnvironment.terminalID, MuxHavenEnvironment.statusSocket,
        MuxHavenEnvironment.hook, MuxHavenEnvironment.userZDOTDIR,
        MuxHavenEnvironment.terminalRuntime, MuxHavenEnvironment.startup,
        "MUXHAVEN_USER_ZDOTDIR_UNSET", "MUXHAVEN_OPENCODE_CONFIG",
        "MUXHAVEN_OPENCODE_BRIDGE_ID", "MUXHAVEN_OPENCODE_BRIDGE_UNAVAILABLE",
        "MUXHAVEN_OPENCODE_PROFILE", "MUXHAVEN_OPENCODE_VERSION",
        "MUXHAVEN_OPENCODE_TUI_PID", "MUXHAVEN_OPENCODE_STARTUP_EXECUTABLE",
        "MUXHAVEN_OPENCODE_RECOVERY_PROFILE",
        MuxHavenEnvironment.agent, MuxHavenEnvironment.agentCredential,
        MuxHavenEnvironment.agentSocket,
    ]

    /// These values are launch-owned by one Claude main process. A saved spec
    /// must never be able to inject them into any launch or surface.
    private let orchestrationLaunchKeys = [
        MuxHavenEnvironment.agent, MuxHavenEnvironment.agentCredential,
        MuxHavenEnvironment.agentSocket,
    ]

    private func spec(environment: [String: String] = [:], openCodeConfiguration: OpenCodeConfigurationReference? = nil) -> TerminalLaunchSpec {
        var spec = TerminalLaunchSpec(executable: "/bin/zsh", workingDirectory: "/tmp", title: "fixture", harness: .shell)
        spec.environment = environment
        spec.openCodeConfiguration = openCodeConfiguration
        return spec
    }

    private func inherited() -> [String: String] {
        Dictionary(uniqueKeysWithValues: inheritedLaunchKeys.map { ($0, "inherited-" + $0) })
    }

    @Test func harnessLaunchEnvironmentDropsEveryInheritedLaunchKey() {
        var base = inherited()
        base.merge(["PATH": "/usr/bin:/bin", "HOME": "/synthetic/home",
                    "ZDOTDIR": "/synthetic/user-zdotdir", "UNRELATED": "kept"]) { _, new in new }
        let result = HarnessLaunchEnvironment.make(spec(), base: base)
        for key in inheritedLaunchKeys {
            #expect(result[key] == nil, "inherited \(key) must not reach the child")
        }
        #expect(result["PATH"] == "/usr/bin:/bin")
        #expect(result["HOME"] == "/synthetic/home")
        #expect(result["ZDOTDIR"] == "/synthetic/user-zdotdir")
        #expect(result["UNRELATED"] == "kept")
    }

    @Test func harnessLaunchEnvironmentKeepsExplicitAndEmptyOverridesAfterInheritedScrub() {
        let base = inherited()
        let explicit = Dictionary(uniqueKeysWithValues: inheritedLaunchKeys.map { ($0, "explicit-" + $0) })
        let overridden = HarnessLaunchEnvironment.make(spec(environment: explicit), base: base)
        for key in inheritedLaunchKeys where !orchestrationLaunchKeys.contains(key) {
            #expect(overridden[key] == explicit[key], "explicit \(key) must win over inherited scrub")
        }
        for key in orchestrationLaunchKeys {
            #expect(overridden[key] == nil, "saved \(key) must never inject an ephemeral orchestration value")
        }
        let empty = Dictionary(uniqueKeysWithValues: inheritedLaunchKeys.map { ($0, "") })
        let blanked = HarnessLaunchEnvironment.make(spec(environment: empty), base: base)
        for key in inheritedLaunchKeys where !orchestrationLaunchKeys.contains(key) {
            #expect(blanked[key] == "", "explicit empty \(key) must survive")
        }
        for key in orchestrationLaunchKeys {
            #expect(blanked[key] == nil, "blanked \(key) must stay absent")
        }
    }

    @Test func conversationEnvironmentNeverInheritsOrLoadsOrchestrationValues() {
        let base = inherited()
        let saved = Dictionary(uniqueKeysWithValues: inheritedLaunchKeys.map { ($0, "saved-" + $0) })
        let environment = HarnessLaunchEnvironment.conversation(base: base, saved: saved, configuration: nil)
        for key in orchestrationLaunchKeys {
            #expect(environment[key] == nil, "conversation must not gain \(key)")
        }
    }

    @Test func harnessLaunchEnvironmentPreservesRecoveryAbsenceAndSelectedConfiguration() {
        var base = inherited()
        base.merge(["OPENCODE_DB": "/synthetic/inherited.db",
                    "OPENCODE_CONFIG": "/synthetic/inherited.json",
                    "OPENCODE_CONFIG_CONTENT": "inherited",
                    "OPENCODE_CLI_CONFIG_CONTENT": "inherited",
                    "OPENCODE_TUI_CONFIG": "/synthetic/inherited-tui.json"]) { _, new in new }
        let recovery = HarnessLaunchEnvironment.make(spec(environment: ["MUXHAVEN_OPENCODE_RECOVERY_PROFILE": "v1"]), base: base)
        for key in ["OPENCODE_DB", "OPENCODE_CONFIG", "OPENCODE_CONFIG_CONTENT",
                    "OPENCODE_CLI_CONFIG_CONTENT", "OPENCODE_TUI_CONFIG"] {
            #expect(recovery[key] == nil, "recovery must not inherit \(key)")
        }
        #expect(recovery["MUXHAVEN_OPENCODE_RECOVERY_PROFILE"] == "v1")

        let selected = OpenCodeConfigurationReference(name: "Selected", path: "/synthetic/selected.json")
        let configured = HarnessLaunchEnvironment.make(spec(environment: ["OPENCODE_CONFIG": "/synthetic/explicit.json"],
                                                          openCodeConfiguration: selected), base: base)
        #expect(configured["OPENCODE_CONFIG"] == selected.path)
    }

    @Test func adaptersPreserveHostExecutableAndEnvironment() throws {
        let id = TerminalSessionID()
        var context = HarnessLaunchContext(runtimeDirectory: URL(fileURLWithPath: "/tmp/synthetic terminal"),
            statusSocket: URL(fileURLWithPath: "/tmp/synthetic.sock"),
            hookExecutable: URL(fileURLWithPath: "/tmp/synthetic-hook"), harnessExecutable: "synthetic-unused")
        context.codexNotifyConfiguration = .absent
        let claude = try ClaudeCodeAdapter.launch(terminalID: id, context: context)
        let codex = try CodexAdapter.launch(terminalID: id, context: context)
        let opencode = try OpenCodeAdapter.launch(terminalID: id, context: context)
        for launch in [claude, codex, opencode] {
            #expect(launch.executable == "synthetic-unused")
            #expect(launch.environment[MuxHavenEnvironment.terminalID] == id.rawValue.uuidString)
            #expect(launch.environment[MuxHavenEnvironment.statusSocket] == "/tmp/synthetic.sock")
        }
        #expect(claude.arguments.prefix(3) == ["--settings", "/tmp/synthetic terminal/claude-settings.json", "--session-id"])
        #expect(claude.arguments.count == 4 && UUID(uuidString: claude.arguments[3]) != nil)
        #expect(claude.generatedFiles.count == 1)
        #expect(codex.arguments == ["-c", "notify=[\"/tmp/synthetic-hook\",\"codex-notify\"]", "-c", "tui.notifications=true"])
        #expect(codex.generatedFiles.isEmpty)
        let portText = try #require(opencode.arguments.dropFirst().first)
        let port = try #require(Int(portText))
        #expect((1...65_535).contains(port))
        #expect(opencode.arguments == ["--port", portText, "--hostname", "127.0.0.1"])
        #expect(opencode.generatedFiles.count == 2)
        #expect(opencode.environment["MUXHAVEN_OPENCODE_BRIDGE_ID"].flatMap(UUID.init(uuidString:)) != nil)
        #expect(opencode.environment["OPENCODE_TUI_CONFIG"]?.hasPrefix("/tmp/synthetic terminal/") == true)
    }

    @Test func defaultCodexSnapshotAndUnsafeStatusSocketFailClosed() {
        var context = HarnessLaunchContext(runtimeDirectory: URL(fileURLWithPath: "/tmp/synthetic terminal"),
            statusSocket: URL(fileURLWithPath: "/tmp/synthetic.sock"),
            hookExecutable: URL(fileURLWithPath: "/tmp/synthetic-hook"), harnessExecutable: "synthetic-unused")
        #expect(throws: (any Error).self) { try CodexAdapter.launch(terminalID: TerminalSessionID(), context: context) }
        context.codexNotifyConfiguration = .absent
        context.statusSocket = URL(string: "file://invalid.example/tmp/socket")!
        #expect(throws: (any Error).self) { try ClaudeCodeAdapter.launch(terminalID: TerminalSessionID(), context: context) }
        #expect(throws: (any Error).self) { try CodexAdapter.launch(terminalID: TerminalSessionID(), context: context) }
        #expect(throws: (any Error).self) { try OpenCodeAdapter.launch(terminalID: TerminalSessionID(), context: context) }
    }

    @Test func claudeAdapterCarriesFreshOrchestrationOnlyIntoThisLaunch() throws {
        var context = HarnessLaunchContext(runtimeDirectory: URL(fileURLWithPath: "/tmp/synthetic terminal"),
            statusSocket: URL(fileURLWithPath: "/tmp/synthetic.sock"),
            hookExecutable: URL(fileURLWithPath: "/tmp/synthetic-hook"), harnessExecutable: "synthetic-claude")
        context.codexNotifyConfiguration = .absent
        context.claudeOrchestration = ClaudeAgentOrchestrationLaunch(
            credential: "synthetic-agent-credential",
            socket: URL(fileURLWithPath: "/tmp/synthetic-agent.sock"),
            helperExecutable: URL(fileURLWithPath: "/tmp/My Apps/muxhaven-agent"))
        let launch = try ClaudeCodeAdapter.launch(terminalID: TerminalSessionID(), context: context)
        #expect(launch.environment[MuxHavenEnvironment.agentCredential] == "synthetic-agent-credential")
        #expect(launch.environment[MuxHavenEnvironment.agentSocket] == "/tmp/synthetic-agent.sock")
        #expect(launch.environment[MuxHavenEnvironment.agent] == "/tmp/My Apps/muxhaven-agent")
        #expect(launch.arguments.contains("--append-system-prompt"))
        #expect(!launch.arguments.contains("synthetic-agent-credential"))
        #expect(launch.generatedFiles.count == 1)
    }

    @Test func claudeAdapterRejectsAmbiguousUserOptionsForAnOrchestrationMain() {
        var context = HarnessLaunchContext(runtimeDirectory: URL(fileURLWithPath: "/tmp/synthetic terminal"),
            statusSocket: URL(fileURLWithPath: "/tmp/synthetic.sock"),
            hookExecutable: URL(fileURLWithPath: "/tmp/synthetic-hook"), harnessExecutable: "synthetic-claude")
        context.codexNotifyConfiguration = .absent
        context.claudeOrchestration = ClaudeAgentOrchestrationLaunch(
            credential: "synthetic-agent-credential",
            socket: URL(fileURLWithPath: "/tmp/synthetic-agent.sock"))
        for arguments in [["--settings", "/tmp/user.json"], ["--append-system-prompt", "user"],
                          ["--system-prompt-file", "/tmp/user.md"], ["--bare"]] {
            context.claudeUserArguments = arguments
            #expect(throws: (any Error).self) {
                try ClaudeCodeAdapter.launch(terminalID: TerminalSessionID(), context: context)
            }
        }
        context.claudeUserArguments = ["--model", "sonnet"]
        _ = try? ClaudeCodeAdapter.launch(terminalID: TerminalSessionID(), context: context)
    }
}
