import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing

struct OpenCodeBridgeLaunchTests {
    @Test func scopedOverlayPreservesJSONCSettingsAndExistingPlugins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = root.appendingPathComponent("user-tui.jsonc")
        let original = #"{"theme":"https://example.invalid/theme//literal",/* fixture */"plugin":["./user-plugin.js",],}"#
        try Data(original.utf8).write(to: existing)
        let launch = try HarnessLaunchArguments.make(for: .opencode, terminalID: TerminalSessionID(),
            terminalDirectory: root, hookExecutable: root.appendingPathComponent("hook"), codexNotify: .absent,
            openCodeBridge: true, environment: ["OPENCODE_TUI_CONFIG": existing.path])
        let configPath = try #require(launch.environment["OPENCODE_TUI_CONFIG"])
        let config = try #require(launch.generatedFiles.first { $0.url.path == configPath })
        let parsed = try #require(JSONSerialization.jsonObject(with: config.contents) as? [String: Any])
        #expect(parsed["theme"] as? String == "https://example.invalid/theme//literal")
        let plugins = try #require(parsed["plugin"] as? [String])
        #expect(plugins.count == 2)
        #expect(plugins.first == root.appendingPathComponent("user-plugin.js").absoluteString)
        #expect(launch.generatedFiles.allSatisfy { $0.url.deletingLastPathComponent().path == root.path })
        #expect(try String(contentsOf: existing, encoding: .utf8) == original)
        #expect(launch.environment["MUXHAVEN_OPENCODE_BRIDGE_ID"].flatMap(UUID.init(uuidString:)) != nil)
    }

    @Test func invalidExplicitOverlayKeepsLegacySSELaunchAndNeverReplacesUserFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("tui.jsonc")
        try Data("{unreadable fixture}".utf8).write(to: file)
        let launch = try HarnessLaunchArguments.make(for: .opencode, terminalID: TerminalSessionID(),
            terminalDirectory: root, hookExecutable: root.appendingPathComponent("hook"), codexNotify: .absent,
            openCodeBridge: true, environment: ["OPENCODE_TUI_CONFIG": file.path])
        #expect(launch.generatedFiles.isEmpty)
        #expect(launch.environment["OPENCODE_TUI_CONFIG"] == nil)
        #expect(launch.environment["MUXHAVEN_OPENCODE_BRIDGE_UNAVAILABLE"] == "1")
        #expect(launch.port != nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "{unreadable fixture}")
    }

    @Test func everyInvocationHasADistinctAttributionAndPrivateArtifactNames() throws {
        let root = URL(fileURLWithPath: "/tmp/synthetic-bridge")
        func make() throws -> HarnessLaunchArguments.Result {
            try HarnessLaunchArguments.make(for: .opencode, terminalID: TerminalSessionID(),
                terminalDirectory: root, hookExecutable: root.appendingPathComponent("hook"), codexNotify: .absent,
                openCodeBridge: true)
        }
        let a = try make(), b = try make()
        #expect(a.environment["MUXHAVEN_OPENCODE_BRIDGE_ID"] != b.environment["MUXHAVEN_OPENCODE_BRIDGE_ID"])
        #expect(Set(a.generatedFiles.map(\.url)).isDisjoint(with: Set(b.generatedFiles.map(\.url))))
    }
}
