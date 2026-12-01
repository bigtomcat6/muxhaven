import Foundation
import MuxHavenCore

/// Descriptor only. The writer must validate the private directory, write 0600, and clean up at terminal end.
public struct GeneratedFile: Equatable, Sendable {
    public let url: URL
    public let contents: Data

    public init(url: URL, contents: Data) {
        self.url = url
        self.contents = contents
    }
}

/// A private, launch-local Claude plugin tree loaded with `--plugin-dir`.
/// The caller writes each file relative to `url`; no user or project
/// configuration and no global plugin directory is involved.
public struct ClaudePluginDirectory: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        public let relativePath: String
        public let contents: Data

        public init(relativePath: String, contents: Data) {
            self.relativePath = relativePath
            self.contents = contents
        }
    }

    public let url: URL
    public let files: [File]

    public init(url: URL, files: [File]) {
        self.url = url
        self.files = files
    }
}

public enum HarnessLaunchArguments {
    public struct Result: Equatable, Sendable {
        public let arguments: [String]
        public let generatedFiles: [GeneratedFile]
        public let port: Int?
        public var environment: [String: String] = [:]
        public var pluginDirectory: OpenCodePluginDirectory? = nil
        public var claudePluginDirectory: ClaudePluginDirectory? = nil
    }

    private enum LaunchError: Error { case unsafeContext, unreadableConfiguration, unsupportedHarness, tooLarge, ambiguousClaudeLaunch }

    /// Generates descriptors only; no configuration discovery, filesystem writes, or provider execution.
    /// `claudeResumesSession` means the caller supplies an existing conversation selector
    /// (such as `--resume <uuid>`) with the startup arguments. A fresh session ID must not
    /// then be forced onto the same process.
    /// `claudeOrchestration` is ephemeral launch data for this exact process; it must never
    /// be stored in a launch spec or persisted recovery record.
    /// `claudeUserArguments` are options the caller will append after these arguments; they
    /// are inspected only for ambiguity with the generated settings and prompt.
    public static func make(for kind: HarnessKind, terminalID: TerminalSessionID,
                            terminalDirectory: URL, hookExecutable: URL,
                            codexNotify: CodexNotifyConfiguration, openCodeBridge: Bool = false,
                            environment: [String: String] = [:], openCodeProfile: OpenCodeLaunchProfile = .v1,
                            claudeResumesSession: Bool = false,
                            claudeOrchestration: ClaudeAgentOrchestrationLaunch? = nil,
                            claudeUserArguments: [String] = [],
                            claudeAgentMessaging: Bool = false) throws -> Result {
        guard isLocalFileURL(terminalDirectory), isLocalFileURL(hookExecutable) else {
            throw LaunchError.unsafeContext
        }
        let limit = StatusIngressMessage.maximumEncodedBytes
        guard terminalDirectory.path.utf8.count <= limit, hookExecutable.path.utf8.count <= limit else {
            throw LaunchError.tooLarge
        }
        if claudeOrchestration != nil, kind != .claudeCode { throw LaunchError.unsupportedHarness }
        var result: Result
        switch kind {
        case .claudeCode:
            let settings = terminalDirectory.appendingPathComponent("claude-settings.json")
            let quotedHook = "'" + hookExecutable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            // Status-hook failures must stay non-blocking and silent: a missing helper, a
            // non-zero exit or an accidental stdout decision must never change Claude's flow.
            // The six status commands keep their original stdout/stderr silencing. Only
            // PermissionRequest may answer, so its stdout stays connected while stderr stays
            // silenced; 35 s leaves room for the helper's 30 s human decision wait.
            let statusCommand: [String: Any] = ["type": "command",
                "command": quotedHook + " --source claude-code >/dev/null 2>&1 || true"]
            let permissionCommand: [String: Any] = ["type": "command",
                "command": quotedHook + " claude-permission 2>/dev/null || true", "timeout": 35]
            // The Stop continuation needs stdout connected so the hook can emit
            // one bounded continuation. It is generated only when messaging is
            // enabled; otherwise the ordinary generic Stop status path remains.
            let stopCommand: [String: Any] = claudeAgentMessaging
                ? ["type": "command",
                   "command": quotedHook + " claude-stop 2>/dev/null || true", "timeout": 35]
                : statusCommand
            let hooks = Dictionary(uniqueKeysWithValues: ["SessionStart", "UserPromptSubmit", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"].map { event in
                (event, [["hooks": [event == "PermissionRequest" ? permissionCommand :
                                     event == "Stop" ? stopCommand : statusCommand]]])
            })
            // Settings contain only hooks and, for the messaging trial, the one
            // narrow helper rule. Existing user/project settings stay untouched,
            // and project hooks co-fired with --settings in the user's captures.
            var settingsObject: [String: Any] = ["hooks": hooks]
            var arguments = ["--settings", settings.path]
            var pluginDirectory: ClaudePluginDirectory?
            if claudeAgentMessaging {
                let plugin = try makeClaudePlugin(terminalDirectory: terminalDirectory,
                                                  hookExecutable: hookExecutable, limit: limit)
                pluginDirectory = plugin
                settingsObject["permissions"] = [
                    "allow": ["Bash(" + AgentMessagingSkill.shellQuoted(hookExecutable.path) + " agents:*)"],
                ]
                arguments += ["--plugin-dir", plugin.url.path]
            }
            let contents = try JSONSerialization.data(withJSONObject: settingsObject, options: [.sortedKeys])
            guard contents.count <= limit else { throw LaunchError.tooLarge }
            if !claudeResumesSession { arguments += ["--session-id", UUID().uuidString.lowercased()] }
            var agentEnvironment: [String: String] = [:]
            if let claudeOrchestration {
                try validateClaudeOrchestration(claudeOrchestration, userArguments: claudeUserArguments)
                let prompt: String
                do { prompt = try ClaudeAgentOrchestrationPrompt.load() }
                catch { throw LaunchError.unreadableConfiguration }
                guard !prompt.utf8.contains(0) else { throw LaunchError.unsafeContext }
                // Verified against Claude Code 2.1.332 `claude --help`:
                // `--append-system-prompt` is documented; an appended prompt file
                // option is not listed, so keep the prompt in argv instead.
                arguments += ["--append-system-prompt", prompt]
                agentEnvironment[MuxHavenEnvironment.agentCredential] = claudeOrchestration.credential
                // The helper receives the exact POSIX path the Host listener binds,
                // never a file URL string.
                agentEnvironment[MuxHavenEnvironment.agentSocket] = claudeOrchestration.socket.path
                if let helper = claudeOrchestration.helperExecutable {
                    agentEnvironment[MuxHavenEnvironment.agent] = helper.path
                }
            }
            result = Result(arguments: arguments,
                            generatedFiles: [GeneratedFile(url: settings, contents: contents)], port: nil,
                            environment: agentEnvironment,
                            claudePluginDirectory: pluginDirectory)
        case .codexCLI:
            let command: [String]
            switch codexNotify {
            case .unreadable: throw LaunchError.unreadableConfiguration
            case .absent: command = []
            case let .arguments(arguments): command = arguments
            }
            guard command.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }) else { throw LaunchError.unsafeContext }
            try checkSize(command)
            // The hook forwards first, then starts the unchanged user argv with the same final payload.
            let argv = [hookExecutable.path, "codex-notify"] + (command.isEmpty ? [] : ["--"] + command)
            let encoded = try JSONSerialization.data(withJSONObject: argv, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            result = Result(arguments: ["-c", "notify=" + String(decoding: encoded, as: UTF8.self),
                                        "-c", "tui.notifications=true"], generatedFiles: [], port: nil)
        case .opencode:
            if openCodeProfile.isV2 {
                result = try makeSharedOpenCode(terminalID: terminalID, terminalDirectory: terminalDirectory,
                    hookExecutable: hookExecutable, environment: environment)
                break
            }
            let port = try LoopbackPort.reserve()
            result = Result(arguments: ["--port", String(port), "--hostname", "127.0.0.1"], generatedFiles: [], port: port)
            if openCodeBridge {
                if let bridge = try? OpenCodeBridgeLaunch.prepare(directory: terminalDirectory, environment: environment) {
                    result = Result(arguments: result.arguments, generatedFiles: bridge.files, port: port, environment: bridge.environment)
                } else { result.environment = ["MUXHAVEN_OPENCODE_BRIDGE_UNAVAILABLE": "1"] }
            }
        case .shell:
            throw LaunchError.unsupportedHarness
        }
        try checkSize(result.arguments)
        return result
    }

    /// Preparation only. The final helper obtains a verified endpoint from the Host broker.
    public static func makeSharedOpenCode(terminalID: TerminalSessionID, terminalDirectory: URL,
                                         hookExecutable: URL, environment: [String: String]) throws -> Result {
        guard isLocalFileURL(terminalDirectory), isLocalFileURL(hookExecutable),
              terminalDirectory.path.utf8.count <= StatusIngressMessage.maximumEncodedBytes,
              hookExecutable.path.utf8.count <= StatusIngressMessage.maximumEncodedBytes else { throw LaunchError.unsafeContext }
        let bridge = try OpenCodeBridgeLaunch.prepare(directory: terminalDirectory, environment: environment, profile: .v2_1_4)
        return Result(arguments: [], generatedFiles: bridge.files, port: nil, environment: bridge.environment, pluginDirectory: bridge.pluginDirectory)
    }

    /// Session-only skills tree for the Claude messaging trial. A probe with
    /// Claude Code 2.1.332 confirmed that `--plugin-dir` loads a skills-only
    /// tree without a manifest, a prompt or a global install. No README, author,
    /// manifest or user/project configuration is involved.
    private static func makeClaudePlugin(terminalDirectory: URL, hookExecutable: URL,
                                         limit: Int) throws -> ClaudePluginDirectory {
        let directory = terminalDirectory.appendingPathComponent(
            "claude-agent-messaging-" + UUID().uuidString.lowercased())
        let skill = Data(AgentMessagingSkill.markdown(hookExecutablePath: hookExecutable.path).utf8)
        guard skill.count <= limit else { throw LaunchError.tooLarge }
        return ClaudePluginDirectory(url: directory, files: [
            .init(relativePath: "skills/muxhaven-agents/SKILL.md", contents: skill),
        ])
    }

    /// Existing Claude arguments that select a previous conversation or pin its identity.
    /// The caller keeps those arguments; this launch must not add another `--session-id`.
    public static func claudeResumesSession(arguments: [String]) -> Bool {
        for argument in arguments {
            if argument == "--" { break }
            if argument == "-c" || argument == "--continue" || argument == "-r" || argument == "--resume" ||
               (argument.hasPrefix("-r") && argument.count > 2 && !argument.hasPrefix("-r=")) ||
               argument.hasPrefix("--resume=") ||
               argument == "--session-id" || argument.hasPrefix("--session-id=") {
                return true
            }
        }
        return false
    }

    /// User options that would make the generated `--settings` file or the appended
    /// orchestration prompt ambiguous. Options after `--` are prompt text, not flags.
    public static func claudeOrchestrationConflicts(in arguments: [String]) -> Bool {
        for argument in arguments {
            if argument == "--" { return false }
            if argument == "--settings" || argument.hasPrefix("--settings=") ||
               argument == "--append-system-prompt" || argument.hasPrefix("--append-system-prompt=") ||
               argument == "--append-system-prompt-file" || argument.hasPrefix("--append-system-prompt-file=") ||
               argument == "--system-prompt" || argument.hasPrefix("--system-prompt=") ||
               argument == "--system-prompt-file" || argument.hasPrefix("--system-prompt-file=") ||
               argument == "--bare" {
                return true
            }
        }
        return false
    }

    private static func validateClaudeOrchestration(_ orchestration: ClaudeAgentOrchestrationLaunch,
                                                    userArguments: [String]) throws {
        // A credential is a single opaque token. Visible ASCII keeps it safe to place
        // in the Host-built environment without newline or log injection.
        let credential = orchestration.credential
        guard !credential.isEmpty, credential.utf8.count <= 4_096,
              credential.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }) else {
            throw LaunchError.unsafeContext
        }
        let limit = StatusIngressMessage.maximumEncodedBytes
        guard isLocalFileURL(orchestration.socket),
              orchestration.socket.path.utf8.count <= limit else { throw LaunchError.unsafeContext }
        if let helper = orchestration.helperExecutable {
            guard isLocalFileURL(helper), helper.path.utf8.count <= limit else { throw LaunchError.unsafeContext }
        }
        guard !claudeOrchestrationConflicts(in: userArguments) else { throw LaunchError.ambiguousClaudeLaunch }
    }

    package static func isLocalFileURL(_ url: URL) -> Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") &&
        url.path.hasPrefix("/") && url.path != "/" && !url.path.utf8.contains(0) &&
        !url.absoluteString.lowercased().contains("%00") &&
        !url.pathComponents.contains("..") && !url.pathComponents.contains(".")
    }

    private static func checkSize(_ arguments: [String]) throws {
        var remaining = StatusIngressMessage.maximumEncodedBytes
        for argument in arguments {
            let count = argument.utf8.count
            guard count < remaining else { throw LaunchError.tooLarge }
            remaining -= count + 1
        }
    }
}
