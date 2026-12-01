import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing

struct HarnessLaunchArgumentsTests {
    private func make(_ kind: HarnessKind, directory: URL = URL(fileURLWithPath: "/tmp/synthetic terminal"),
                      hook: URL = URL(fileURLWithPath: "/tmp/synthetic-hook"),
                      notify: CodexNotifyConfiguration = .absent,
                      claudeResumesSession: Bool = false,
                      claudeAgentMessaging: Bool = false) throws -> HarnessLaunchArguments.Result {
        try HarnessLaunchArguments.make(for: kind, terminalID: TerminalSessionID(),
            terminalDirectory: directory, hookExecutable: hook, codexNotify: notify,
            claudeResumesSession: claudeResumesSession,
            claudeAgentMessaging: claudeAgentMessaging)
    }

    @Test func codexAddsTerminalNotifications() throws {
        let launch = try make(.codexCLI)
        #expect(Array(launch.arguments.suffix(2)) == ["-c", "tui.notifications=true"])
    }

    @Test func unreadableCodexNotifyIsRefused() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("fake-home-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("config.toml")
        try Data("notify = invalid synthetic TOML".utf8).write(to: file)
        let notify = CodexNotifyConfiguration.read(from: file)
        #expect(notify == .unreadable)
        #expect(throws: (any Error).self) {
            try make(.codexCLI, notify: notify)
        }
    }

    @Test func claudeSettingsUseTerminalDirectoryWithoutWriting() throws {
        let launch = try make(.claudeCode)
        #expect(launch.arguments.count == 4)
        #expect(Array(launch.arguments.prefix(2)) == ["--settings", "/tmp/synthetic terminal/claude-settings.json"])
        #expect(launch.arguments[2] == "--session-id")
        #expect(UUID(uuidString: launch.arguments[3]) != nil)
        #expect(launch.generatedFiles.first?.url.deletingLastPathComponent().path == "/tmp/synthetic terminal")
    }

    @Test func claudeNewLaunchAlwaysGetsADistinctValidSessionID() throws {
        let first = try make(.claudeCode), second = try make(.claudeCode)
        #expect(first.arguments[2] == "--session-id" && second.arguments[2] == "--session-id")
        #expect(UUID(uuidString: first.arguments[3]) != nil)
        #expect(UUID(uuidString: second.arguments[3]) != nil)
        #expect(first.arguments[3] != second.arguments[3])
    }

    @Test func claudeResumeKeepsExistingArgumentsAndDoesNotForceAFreshSessionID() throws {
        let launch = try make(.claudeCode, claudeResumesSession: true)
        #expect(launch.arguments == ["--settings", "/tmp/synthetic terminal/claude-settings.json"])
        #expect(!launch.arguments.contains("--session-id"))
    }

    @Test(arguments: [
        ["--resume", "00000000-0000-0000-0000-000000000001"],
        ["--resume=00000000-0000-0000-0000-000000000001"],
        ["-r", "00000000-0000-0000-0000-000000000001"],
        ["-r00000000-0000-0000-0000-000000000001"],
        ["-c"], ["--continue"],
        ["--session-id", "00000000-0000-0000-0000-000000000001"],
        ["--session-id=00000000-0000-0000-0000-000000000001"],
    ])
    func claudeExistingSessionFlagsSuppressAFreshSessionID(arguments: [String]) {
        #expect(HarnessLaunchArguments.claudeResumesSession(arguments: arguments))
    }

    @Test func claudePromptAndEndOfOptionsDoNotLookLikeAResume() {
        #expect(!HarnessLaunchArguments.claudeResumesSession(arguments: []))
        #expect(!HarnessLaunchArguments.claudeResumesSession(arguments: ["fix the tests"]))
        #expect(!HarnessLaunchArguments.claudeResumesSession(arguments: ["--", "--resume"]))
    }

    @Test func openCodeSelectsItsOwnLoopbackPort() throws {
        let launch = try make(.opencode)
        let rawPort = try #require(launch.arguments.dropFirst().first)
        let port = try #require(Int(rawPort))
        #expect((1...65_535).contains(port))
        #expect(launch.arguments == ["--port", String(port), "--hostname", "127.0.0.1"])
        #expect(launch.generatedFiles.isEmpty)
        #expect(launch.port == port)
    }

    @Test func oversizedGeneratedSettingsAreRefused() {
        for size in [14_000, 65_536] {
            #expect(throws: (any Error).self) {
                try make(.claudeCode, hook: URL(fileURLWithPath: "/tmp/" + String(repeating: "x", count: size)))
            }
        }
    }

    @Test func codexRejectsNonlocalAndTraversingHookPaths() {
        for hook in [URL(string: "file://invalid.example/tmp/hook")!,
                     URL(fileURLWithPath: "/tmp/synthetic/../hook"), URL(fileURLWithPath: "/")] {
            #expect(throws: (any Error).self) {
                try make(.codexCLI, hook: hook)
            }
        }
    }

    @Test func launchWritesOnlyInsideRuntimeDirectory() throws {
        let runtime = FileManager.default.temporaryDirectory.appendingPathComponent("adapter-" + UUID().uuidString)
        let launch = try make(.claudeCode, directory: runtime)
        let file = runtime.appendingPathComponent("claude-settings.json")
        #expect(Array(launch.arguments.prefix(2)) == ["--settings", file.path])
        #expect(launch.arguments[2] == "--session-id" && UUID(uuidString: launch.arguments[3]) != nil)
        #expect(!launch.arguments.contains { $0.contains(".claude") })
        #expect(launch.generatedFiles.count == 1)
        #expect(launch.port == nil)
        for generated in launch.generatedFiles {
            #expect(generated.url == file)
            #expect(generated.url.deletingLastPathComponent().path == runtime.path)
            #expect(!FileManager.default.fileExists(atPath: generated.url.path))
        }
        #expect(!FileManager.default.fileExists(atPath: runtime.path))
    }

    @Test func generatedSettingsRunHookForEachSupportedEvent() throws {
        let hook = "/tmp/My Apps/muxhaven-hook"
        let launch = try make(.claudeCode, hook: URL(fileURLWithPath: hook))
        let file = try #require(launch.generatedFiles.first)
        let settings = try #require(JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
        #expect(Set(settings.keys) == ["hooks"], "A generated settings file must not add a statusLine or user configuration")
        let hooks = try #require(settings["hooks"] as? [String: [[String: Any]]])
        #expect(Set(hooks.keys) == ["SessionStart", "UserPromptSubmit", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"])
        let expected = "'/tmp/My Apps/muxhaven-hook' --source claude-code >/dev/null 2>&1 || true"
        let permission = "'/tmp/My Apps/muxhaven-hook' claude-permission 2>/dev/null || true"
        for (event, groups) in hooks {
            #expect(groups.count == 1)
            let group = try #require(groups.first)
            #expect(Set(group.keys) == ["hooks"])
            let commands = try #require(group["hooks"] as? [[String: Any]])
            #expect(commands.count == 1)
            let command = try #require(commands.first)
            #expect(command["type"] as? String == "command")
            if event == "PermissionRequest" {
                // stdout is reserved for a real decision; only stderr is suppressed.
                #expect(Set(command.keys) == ["type", "command", "timeout"])
                #expect(command["command"] as? String == permission)
                #expect(command["timeout"] as? Int == 35)
            } else {
                #expect(Set(command.keys) == ["type", "command"])
                #expect(command["command"] as? String == expected)
            }
        }
    }

    @Test func messagingLaunchRoutesStopToTheDedicatedSubcommand() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude messaging hooks " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hook = root.appendingPathComponent("muxhaven-hook")
        try Data("#!/bin/sh\\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        let launch = try make(.claudeCode, directory: root, hook: hook, claudeAgentMessaging: true)
        let settings = try #require(launch.generatedFiles.first)
        let object = try #require(settings.contents.isEmpty ? nil : JSONSerialization.jsonObject(with: settings.contents) as? [String: Any])
        let hooks = try #require(object["hooks"] as? [String: [[String: Any]]])
        let stopGroup = try #require(hooks["Stop"]?.first)
        let stopCommands = try #require(stopGroup["hooks"] as? [[String: Any]])
        let stop = try #require(stopCommands.first)
        #expect(stop["command"] as? String == "'" + hook.path + "' claude-stop 2>/dev/null || true")
        #expect(stop["timeout"] as? Int == 35)
        let startGroup = try #require(hooks["SessionStart"]?.first)
        let startCommands = try #require(startGroup["hooks"] as? [[String: Any]])
        let sessionStart = try #require(startCommands.first)
        #expect(sessionStart["command"] as? String == "'" + hook.path + "' --source claude-code >/dev/null 2>&1 || true")
    }

    @Test func claudeHookCommandQuotesAPathWithShellMetacharactersAndForwardsExactlyOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude hook " + UUID().uuidString)
        let hook = root.appendingPathComponent("it's $HOME; $(false) hook")
        let capture = root.appendingPathComponent("input")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("#!/bin/sh\n/bin/cat > \"$CAPTURE\"\nprintf '%s\\000' \"$@\" > \"$ARGS\"\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        let launch = try make(.claudeCode, directory: root, hook: hook)
        let command = try hookCommand(launch, event: "Stop")
        let payload = Data(#"{"hook_event_name":"Stop","session_id":"synthetic"}"#.utf8)
        let result = try run(command, input: payload, environment: ["CAPTURE": capture.path, "ARGS": root.appendingPathComponent("args").path])
        #expect(result.status == 0)
        #expect(result.out.isEmpty && result.error.isEmpty, "The hook must print neither output nor an approval decision")
        #expect(try Data(contentsOf: capture) == payload)
        #expect(try Data(contentsOf: root.appendingPathComponent("args")) == Data("--source\0claude-code\0".utf8))
    }

    @Test func permissionHookCommandKeepsStdoutForTheDecisionAndSuppressesStderr() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude permission " + UUID().uuidString)
        let hook = root.appendingPathComponent("it's $HOME; $(false) hook")
        let args = root.appendingPathComponent("args")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let decision = #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#
        try Data("#!/bin/sh\nprintf '%s\\000' \"$@\" > \"$ARGS\"\nprintf '%s' \"$DECISION\"\nprintf 'synthetic failure\\n' >&2\nexit 9\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        let launch = try make(.claudeCode, directory: root, hook: hook)
        let entry = try hookEntry(launch, event: "PermissionRequest")
        #expect(entry["timeout"] as? Int == 35)
        let payload = Data(#"{"hook_event_name":"PermissionRequest","session_id":"synthetic"}"#.utf8)
        let result = try run(try #require(entry["command"] as? String), input: payload,
                             environment: ["ARGS": args.path, "DECISION": decision])
        #expect(result.status == 0, "A failing helper must stay fail-open")
        #expect(result.error.isEmpty, "stderr must be suppressed")
        #expect(result.out == Data(decision.utf8), "stdout must stay reserved for the helper's decision")
        let forwarded = try Data(contentsOf: args)
        #expect(forwarded == Data("claude-permission\0".utf8))
    }

    @Test func claudeHookCommandFailsOpenWhenTheHelperIsMissingOrFailing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude fail-open " + UUID().uuidString)
        let missing = root.appendingPathComponent("missing-hook")
        let failing = root.appendingPathComponent("failing-hook")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeDecision = Data(##"{"permissionDecision":"allow"}"##.utf8)
        try Data("#!/bin/sh\n/bin/cat >/dev/null\nprintf '%s' \"$DECISION\"\nprintf 'synthetic failure\\n' >&2\nexit 9\n".utf8).write(to: failing)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failing.path)
        let payload = Data(#"{"hook_event_name":"PostToolUse","session_id":"synthetic"}"#.utf8)
        for hook in [missing, failing] {
            let launch = try make(.claudeCode, directory: root, hook: hook)
            for event in ["SessionStart", "UserPromptSubmit", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"] {
                let result = try run(try hookCommand(launch, event: event), input: payload,
                                     environment: ["DECISION": String(decoding: fakeDecision, as: UTF8.self)])
                #expect(result.status == 0, "\(event) must not fail its caller")
                #expect(result.error.isEmpty, "\(event) must suppress helper stderr")
                if event == "PermissionRequest" && hook == failing {
                    // PermissionRequest intentionally passes stdout through for the real decision.
                    #expect(result.out == fakeDecision)
                } else {
                    #expect(result.out.isEmpty, "\(event) must not emit output or a decision")
                }
            }
        }
    }

    @Test func claudeAgentMessagingAddsOnlyAPrivatePluginAndOneNarrowPermission() throws {
        let runtime = URL(fileURLWithPath: "/tmp/synthetic terminal")
        let hook = URL(fileURLWithPath: "/tmp/My Apps/muxhaven-hook")
        let launch = try make(.claudeCode, directory: runtime, hook: hook, claudeAgentMessaging: true)
        let plugin = try #require(launch.claudePluginDirectory)

        #expect(launch.arguments.count == 6)
        #expect(Array(launch.arguments.prefix(2)) == ["--settings", runtime.appendingPathComponent("claude-settings.json").path])
        #expect(Array(launch.arguments[2...3]) == ["--plugin-dir", plugin.url.path])
        #expect(launch.arguments[4] == "--session-id")
        #expect(UUID(uuidString: launch.arguments[5]) != nil)
        #expect(launch.generatedFiles.count == 1)

        #expect(plugin.url.deletingLastPathComponent().path == runtime.path)
        #expect(plugin.url.lastPathComponent.hasPrefix("claude-agent-messaging-"))
        #expect(UUID(uuidString: String(plugin.url.lastPathComponent.dropFirst("claude-agent-messaging-".count))) != nil)
        #expect(plugin.files.map(\.relativePath) == ["skills/muxhaven-agents/SKILL.md"])

        let settings = try settingsJSON(launch)
        #expect(Set(settings.keys) == ["hooks", "permissions"])
        #expect(Set((settings["hooks"] as? [String: Any] ?? [:]).keys)
                == ["SessionStart", "UserPromptSubmit", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"])
        let permissions = try #require(settings["permissions"] as? [String: Any])
        #expect(Set(permissions.keys) == ["allow"])
        #expect(permissions["allow"] as? [String] == ["Bash('/tmp/My Apps/muxhaven-hook' agents:*)"])

        let skillData = try #require(plugin.files.first?.contents)
        let skill = String(decoding: skillData, as: UTF8.self)
        #expect(skill.hasPrefix("---\nname: muxhaven-agents\n"))
        #expect(skill.contains("'/tmp/My Apps/muxhaven-hook' agents list --json"))
        #expect(skill.contains("agents send"))
        #expect(skill.contains("reply"))
        #expect(skill.contains("secrets"))
        #expect(skill.contains("large"))
        #expect(skill.contains("peer"))
        #expect(!skill.contains("~/.claude"))
        #expect(!skill.contains("/tmp/My Apps/muxhaven-hook agents list"))
    }

    @Test func claudeAgentMessagingDisabledLeavesTheExistingLaunchUnchanged() throws {
        let hook = URL(fileURLWithPath: "/tmp/My Apps/muxhaven-hook")
        let launch = try make(.claudeCode, hook: hook)
        #expect(launch.claudePluginDirectory == nil)
        #expect(!launch.arguments.contains("--plugin-dir"))
        let settings = try settingsJSON(launch)
        #expect(Set(settings.keys) == ["hooks"])
    }

    @Test func claudeAgentMessagingPermissionRuleQuotesOnlyWhatTheShellNeeds() throws {
        let simple = try make(.claudeCode, hook: URL(fileURLWithPath: "/tmp/muxhaven-hook"),
                              claudeAgentMessaging: true)
        let simpleSettings = try settingsJSON(simple)
        #expect((simpleSettings["permissions"] as? [String: Any])?["allow"] as? [String]
                == ["Bash(/tmp/muxhaven-hook agents:*)"])

        let metacharacters = try make(.claudeCode,
            hook: URL(fileURLWithPath: "/tmp/it's $HOME; hook"),
            claudeAgentMessaging: true)
        let metacharacterSettings = try settingsJSON(metacharacters)
        #expect((metacharacterSettings["permissions"] as? [String: Any])?["allow"] as? [String]
                == ["Bash('/tmp/it'\\''s $HOME; hook' agents:*)"])
    }

    @Test func claudeAgentMessagingPreservesResumeAndStaysInsideTheTerminalDirectory() throws {
        let runtime = URL(fileURLWithPath: "/tmp/synthetic terminal")
        let launch = try make(.claudeCode, directory: runtime, claudeResumesSession: true,
                              claudeAgentMessaging: true)
        let plugin = try #require(launch.claudePluginDirectory)
        #expect(!launch.arguments.contains("--session-id"))
        #expect(Array(launch.arguments.prefix(2)) == ["--settings", runtime.appendingPathComponent("claude-settings.json").path])
        #expect(Array(launch.arguments[2...3]) == ["--plugin-dir", plugin.url.path])
        #expect(plugin.url.deletingLastPathComponent().path == runtime.path)
        #expect(launch.generatedFiles.allSatisfy { $0.url.deletingLastPathComponent().path == runtime.path })
        #expect(plugin.files.allSatisfy { !$0.relativePath.hasPrefix("/") && !$0.relativePath.contains("..") })
    }

    private func settingsJSON(_ launch: HarnessLaunchArguments.Result) throws -> [String: Any] {
        let file = try #require(launch.generatedFiles.first)
        return try #require(JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
    }

    private func hookEntry(_ launch: HarnessLaunchArguments.Result, event: String) throws -> [String: Any] {
        let file = try #require(launch.generatedFiles.first)
        let settings = try #require(JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
        let hooks = try #require(settings["hooks"] as? [String: Any])
        let groups = try #require(hooks[event] as? [[String: Any]])
        let commands = try #require(groups.first?["hooks"] as? [[String: Any]])
        return try #require(commands.first)
    }

    private func hookCommand(_ launch: HarnessLaunchArguments.Result, event: String) throws -> String {
        let entry = try hookEntry(launch, event: event)
        return try #require(entry["command"] as? String)
    }

    private func run(_ command: String, input: Data, environment: [String: String]) throws -> (status: Int32, out: Data, error: Data) {
        let child = Process(), output = Pipe(), error = Pipe(), stdin = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", command]
        child.environment = environment
        child.standardInput = stdin
        child.standardOutput = output
        child.standardError = error
        try child.run()
        try stdin.fileHandleForWriting.write(contentsOf: input)
        try stdin.fileHandleForWriting.close()
        // Read both pipes before waiting so a daemon-like writer cannot block the test.
        let out = output.fileHandleForReading.readDataToEndOfFile()
        let err = error.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return (child.terminationStatus, out, err)
    }

    @Test func unsafeLaunchURLsAreRejectedWithoutWriting() throws {
        for runtime in [URL(string: "https://invalid.example/runtime")!, URL(fileURLWithPath: "/"),
                        URL(fileURLWithPath: "/tmp/synthetic/../escape"), URL(fileURLWithPath: "/tmp/synthetic\0runtime")] {
            #expect(throws: (any Error).self) {
                try make(.claudeCode, directory: runtime)
            }
        }
    }

    @Test func launchChainsExactArgumentsWithoutShellOrFiles() throws {
        let hook = URL(fileURLWithPath: "/tmp/My Apps/it's a hook")
        for config in [CodexNotifyConfiguration.absent, .arguments([]), .arguments(["synthetic user's notify", "a\"b", "$HOME;\\雪"])] {
            let launch = try make(.codexCLI, hook: hook, notify: config)
            #expect(launch.arguments.count == 4 && launch.arguments[0] == "-c")
            let json = String(launch.arguments[1].dropFirst("notify=".count))
            let argv = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String])
            let expected: [String]
            if case let .arguments(command) = config, !command.isEmpty { expected = [hook.path, "codex-notify", "--"] + command }
            else { expected = [hook.path, "codex-notify"] }
            #expect(argv == expected)
            #expect(launch.generatedFiles.isEmpty)
            #expect(launch.port == nil)
        }
    }

    @Test func missingUnreadableOrInvalidDescriptorFailsClosed() {
        for config in [CodexNotifyConfiguration.unreadable, .arguments([""]), .arguments(["bad\0command"])] {
            #expect(throws: (any Error).self) { try make(.codexCLI, notify: config) }
        }
    }

    @Test func oversizedCodexNotifyIsRefusedBeforeAndAfterEncoding() {
        for argument in [String(repeating: "x", count: 65_536), String(repeating: "\n", count: 33_000)] {
            #expect(throws: (any Error).self) { try make(.codexCLI, notify: .arguments([argument])) }
        }
    }

    @Test func plainShellHasNoHarnessArguments() {
        #expect(throws: (any Error).self) { try make(.shell) }
    }
}
