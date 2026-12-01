import Foundation
import MuxHavenCore

/// Freezes only the effective CLI plugin list; native merging still owns other global settings.
public enum OpenCodeCLIConfiguration {
    public static func overlay(environment: [String: String], workingDirectory: URL, pluginDirectory: URL) throws -> String {
        var global: [String: Any] = [:], inline: [String: Any] = [:]
        if let content = environment["OPENCODE_CLI_CONFIG_CONTENT"], !content.isEmpty {
            inline = try object(Data(content.utf8))
        }
        let base: URL?
        if let value = environment["XDG_CONFIG_HOME"], !value.isEmpty {
            guard value.hasPrefix("/"), !value.utf8.contains(0) else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
            base = URL(fileURLWithPath: value).appendingPathComponent("opencode")
        } else if let home = environment["HOME"], !home.isEmpty {
            guard home.hasPrefix("/"), !home.utf8.contains(0) else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
            base = URL(fileURLWithPath: home).appendingPathComponent(".config/opencode")
        } else { base = nil }
        if let base {
            let file = base.appendingPathComponent("cli.json")
            if FileManager.default.fileExists(atPath: file.path) {
                global = try object(OpenCodeBridgeLaunch.readConfiguration(file))
            } else if inline["plugins"] == nil {
                // Native 2.1.4 can migrate this list while creating cli.json. Do not
                // freeze an empty array over that migration or write the global file.
                let legacy = base.appendingPathComponent("tui.json")
                if FileManager.default.fileExists(atPath: legacy.path) {
                    let previous = try object(OpenCodeBridgeLaunch.readConfiguration(legacy))
                    if let value = previous["plugin"] {
                        guard let plugins = value as? [Any] else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
                        if !plugins.isEmpty { throw OpenCodeLaunchIssue.cliInitializationRequired }
                    }
                    if let value = previous["plugin_enabled"] {
                        guard let enabled = value as? [String: Bool] else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
                        if !enabled.isEmpty { throw OpenCodeLaunchIssue.cliInitializationRequired }
                    }
                }
            }
        }
        let owner = inline["plugins"] != nil ? workingDirectory : base ?? workingDirectory
        let effective = inline["plugins"] ?? global["plugins"] ?? [Any]()
        guard var plugins = effective as? [Any], plugins.count < 64 else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
        plugins = try plugins.map { try plugin($0, relativeTo: owner) }
        plugins.append(pluginDirectory.absoluteString)
        inline["plugins"] = plugins
        let data = try JSONSerialization.data(withJSONObject: inline, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= 65_536 else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
        return String(decoding: data, as: UTF8.self)
    }

    private static func plugin(_ value: Any, relativeTo base: URL) throws -> Any {
        if let spec = value as? String {
            guard !spec.isEmpty, !spec.utf8.contains(0) else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
        } else if let declaration = value as? [String: Any], let spec = declaration["package"] as? String {
            guard !spec.isEmpty, !spec.utf8.contains(0),
                  declaration["options"] == nil || declaration["options"] is [String: Any] else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
        } else { throw OpenCodeBridgeLaunch.Failure.invalidConfiguration }
        return try OpenCodeBridgeLaunch.resolvePlugin(value, relativeTo: base)
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= 65_536,
              let value = try JSONSerialization.jsonObject(with: OpenCodeBridgeLaunch.jsonData(data)) as? [String: Any] else {
            throw OpenCodeBridgeLaunch.Failure.invalidConfiguration
        }
        return value
    }
}
