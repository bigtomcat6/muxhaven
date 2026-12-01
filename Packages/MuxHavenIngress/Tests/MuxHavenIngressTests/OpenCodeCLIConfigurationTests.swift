import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenIngress

struct OpenCodeCLIConfigurationTests {
    @Test func preservesEffectivePluginList() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("opencode"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let global = root.appendingPathComponent("opencode/cli.json")
        try Data(#"{"plugins":["./local",{"package":"pkg","options":{"disabled":true}}],/*c*/}"#.utf8).write(to: global)
        let plugin = root.appendingPathComponent("runtime/tui")
        func overlay(_ inline: String? = nil) throws -> [String: Any] {
            var env = ["XDG_CONFIG_HOME":root.path]
            env["OPENCODE_CLI_CONFIG_CONTENT"] = inline
            return try #require(JSONSerialization.jsonObject(with: Data(OpenCodeCLIConfiguration.overlay(environment: env, workingDirectory: root, pluginDirectory: plugin).utf8)) as? [String: Any])
        }
        let config = try overlay()
        let plugins = try #require(config["plugins"] as? [Any])
        #expect(plugins.count == 3)
        #expect(plugins[0] as? String == root.appendingPathComponent("opencode/local").absoluteString)
        #expect((plugins[1] as? [String: Any])?["package"] as? String == "pkg")
        #expect(((plugins[1] as? [String: Any])?["options"] as? [String: Bool])?["disabled"] == true)
        let inline = try overlay(#"{"plugins":[],"theme":{"mode":"dark"}}"#)
        #expect((inline["plugins"] as? [String]) == [plugin.absoluteString])
        #expect((inline["theme"] as? [String: String])?["mode"] == "dark")
        let local = try overlay(#"{"plugins":["./cwd-plugin","-pkg","pkg"]}"#)
        #expect(local["plugins"] as? [String] == [root.appendingPathComponent("cwd-plugin").absoluteString, "-pkg", "pkg", plugin.absoluteString])
        #expect(throws: (any Error).self) { try overlay(#"{"plugins":[["pkg",{}]]}"#) }
        #expect(throws: (any Error).self) { try overlay(#"{"plugins":false}"#) }
        #expect(throws: (any Error).self) { try overlay("{") }
        #expect(throws: (any Error).self) { try overlay(String(repeating: " ", count: 65_537)) }
    }

    @Test func pendingNativeCLIMigrationCannotSilentlyDiscardUserPlugins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = root.appendingPathComponent("opencode")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"plugin":["existing-plugin"],"plugin_enabled":{"existing-plugin":false}}"#.utf8)
            .write(to: config.appendingPathComponent("tui.json"))
        let plugin = root.appendingPathComponent("private-tui")
        var environment = ["XDG_CONFIG_HOME":root.path]
        #expect(throws: (any Error).self) {
            try OpenCodeCLIConfiguration.overlay(environment: environment, workingDirectory: root, pluginDirectory: plugin)
        }
        environment["OPENCODE_CLI_CONFIG_CONTENT"] = #"{"plugins":[]}"#
        let explicit = try OpenCodeCLIConfiguration.overlay(environment: environment, workingDirectory: root, pluginDirectory: plugin)
        let object = try #require(JSONSerialization.jsonObject(with: Data(explicit.utf8)) as? [String: Any])
        #expect(object["plugins"] as? [String] == [plugin.absoluteString])
    }

    @Test func sharedV2PreparationContainsNoServiceFlagsOrCredentials() throws {
        let root = URL(fileURLWithPath: "/tmp/synthetic-shared-preparation")
        let result = try HarnessLaunchArguments.makeSharedOpenCode(terminalID: TerminalSessionID(), terminalDirectory: root,
            hookExecutable: root.appendingPathComponent("hook"), environment: ["HOME":root.path])
        #expect(result.arguments.isEmpty)
        #expect(result.port == nil)
        #expect(result.environment["OPENCODE_PASSWORD"] == nil)
        #expect(result.environment["OPENCODE_CLI_CONFIG_CONTENT"] != nil)
        #expect(result.pluginDirectory != nil)
    }

    @Test func v2LaunchUsesOnlyPrivateTUIEntry() throws {
        let root = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = try HarnessLaunchArguments.make(for: .opencode, terminalID: TerminalSessionID(), terminalDirectory: root,
            hookExecutable: root.appendingPathComponent("hook"), codexNotify: .absent, openCodeBridge: true,
            environment: ["HOME":root.path], openCodeProfile: .v2_1_4)
        #expect(launch.arguments.isEmpty)
        #expect(launch.port == nil)
        #expect(launch.environment["OPENCODE_TUI_CONFIG"] == nil)
        #expect(launch.generatedFiles.isEmpty)
        let artifact = try #require(launch.pluginDirectory)
        let directory = try IngressDirectory(root, create: false)
        try directory.writeOpenCodePlugin(artifact, until: .now + .seconds(1))
        #expect(try FileManager.default.contentsOfDirectory(atPath: artifact.url.path) == ["tui.js"])
        #expect(try FileManager.default.attributesOfItem(atPath: artifact.url.path)[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.attributesOfItem(atPath: artifact.url.appendingPathComponent("tui.js").path)[.posixPermissions] as? Int == 0o600)
        #expect(throws: (any Error).self) { try directory.writeOpenCodePlugin(artifact, until: .now + .seconds(1)) }
        #expect(throws: (any Error).self) {
            try directory.writeOpenCodePlugin(OpenCodePluginDirectory(url: root.deletingLastPathComponent().appendingPathComponent("outside"), source: Data()), until: .now + .seconds(1))
        }
    }
}
