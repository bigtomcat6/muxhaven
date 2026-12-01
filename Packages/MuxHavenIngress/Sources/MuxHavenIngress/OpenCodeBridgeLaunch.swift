import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

enum OpenCodeBridgeLaunch {
    enum Failure: Error { case invalidConfiguration }

    static func prepare(directory: URL, environment: [String: String], profile: OpenCodeLaunchProfile = .v1) throws -> (files: [GeneratedFile], environment: [String: String], pluginDirectory: OpenCodePluginDirectory?) {
        if profile.isV2 {
            let id = UUID().uuidString
            let plugin = directory.appendingPathComponent("opencode-tui-" + id, isDirectory: true)
            let overlay = try OpenCodeCLIConfiguration.overlay(environment: environment, workingDirectory: URL(fileURLWithPath: environment["PWD"] ?? directory.path), pluginDirectory: plugin)
            let options = try JSONSerialization.data(withJSONObject: ["bridgeID":id], options: [.sortedKeys])
            let source = OpenCodeBridgeScript.source.replacingOccurrences(of: "__MUXHAVEN_BRIDGE_OPTIONS__", with: String(decoding: options, as: UTF8.self))
            guard source.utf8.count < 65_536 else { throw Failure.invalidConfiguration }
            return ([], ["OPENCODE_CLI_CONFIG_CONTENT":overlay, "MUXHAVEN_OPENCODE_BRIDGE_ID":id], OpenCodePluginDirectory(url: plugin, source: Data(source.utf8)))
        }
        let id = UUID().uuidString
        let script = directory.appendingPathComponent("opencode-tui-\(id).mjs")
        let overlay = directory.appendingPathComponent("opencode-tui-\(id).json")
        var config: [String: Any] = [:]
        if let path = environment["OPENCODE_TUI_CONFIG"], !path.isEmpty {
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw Failure.invalidConfiguration }
            let url = URL(fileURLWithPath: path)
            let data = try readConfiguration(url)
            guard let object = try JSONSerialization.jsonObject(with: jsonData(data)) as? [String: Any] else { throw Failure.invalidConfiguration }
            config = object
            if let value = config["plugin"] {
                guard let plugins = value as? [Any], plugins.count < 64 else { throw Failure.invalidConfiguration }
                config["plugin"] = try plugins.map { try resolvePlugin($0, relativeTo: url.deletingLastPathComponent()) }
            }
        }
        var plugins = config["plugin"] as? [Any] ?? []
        plugins.append(script.absoluteString); config["plugin"] = plugins
        let options = try JSONSerialization.data(withJSONObject: ["bridgeID": id], options: [.sortedKeys])
        let source = OpenCodeBridgeScript.source.replacingOccurrences(of: "__MUXHAVEN_BRIDGE_OPTIONS__", with: String(decoding: options, as: UTF8.self))
        let contents = try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
        guard source.utf8.count < 65_536, contents.count < 65_536 else { throw Failure.invalidConfiguration }
        return ([GeneratedFile(url: script, contents: Data(source.utf8)), GeneratedFile(url: overlay, contents: contents)],
                ["OPENCODE_TUI_CONFIG": overlay.path, "MUXHAVEN_OPENCODE_BRIDGE_ID": id], nil)
    }

    static func resolvePlugin(_ value: Any, relativeTo directory: URL) throws -> Any {
        func resolve(_ spec: String) -> String {
            if spec.hasPrefix("./") || spec.hasPrefix("../") { return directory.appendingPathComponent(spec).standardizedFileURL.absoluteString }
            if spec.hasPrefix("/") { return URL(fileURLWithPath: spec).absoluteString }
            return spec
        }
        if let spec = value as? String { return resolve(spec) }
        if var tuple = value as? [Any], let spec = tuple.first as? String { tuple[0] = resolve(spec); return tuple }
        if var object = value as? [String: Any], let spec = object["package"] as? String { object["package"] = resolve(spec); return object }
        throw Failure.invalidConfiguration
    }

    static func readConfiguration(_ url: URL) throws -> Data {
        #if canImport(Darwin)
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidConfiguration }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid() || info.st_uid == 0, info.st_mode & 0o022 == 0,
              info.st_size >= 0, info.st_size <= 65_536 else { throw Failure.invalidConfiguration }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, bytes.count + count <= 65_536 else { throw Failure.invalidConfiguration }
            if count == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        #else
        throw Failure.invalidConfiguration
        #endif
    }

    /// Strip JSONC comments and trailing commas while preserving quoted contents byte for byte.
    static func jsonData(_ data: Data) throws -> Data {
        let input = [UInt8](data)
        var output: [UInt8] = [], i = 0, quoted = false, escaped = false
        while i < input.count {
            let byte = input[i]
            if quoted {
                output.append(byte)
                if escaped { escaped = false } else if byte == 92 { escaped = true } else if byte == 34 { quoted = false }
                i += 1; continue
            }
            if byte == 34 { quoted = true; output.append(byte); i += 1; continue }
            if byte == 47, i + 1 < input.count, input[i + 1] == 47 {
                i += 2; while i < input.count && input[i] != 10 && input[i] != 13 { i += 1 }; output.append(32); continue
            }
            if byte == 47, i + 1 < input.count, input[i + 1] == 42 {
                i += 2
                while i + 1 < input.count && !(input[i] == 42 && input[i + 1] == 47) { i += 1 }
                guard i + 1 < input.count else { throw Failure.invalidConfiguration }
                i += 2; output.append(32); continue
            }
            output.append(byte); i += 1
        }
        guard !quoted else { throw Failure.invalidConfiguration }
        var cleaned: [UInt8] = []; quoted = false; escaped = false
        for index in output.indices {
            let byte = output[index]
            if quoted {
                cleaned.append(byte)
                if escaped { escaped = false } else if byte == 92 { escaped = true } else if byte == 34 { quoted = false }
            } else {
                if byte == 34 { quoted = true }
                if byte == 44 {
                    var next = index + 1
                    while next < output.count && [9, 10, 13, 32].contains(output[next]) { next += 1 }
                    if next < output.count && [93, 125].contains(output[next]) { continue }
                }
                cleaned.append(byte)
            }
        }
        return Data(cleaned)
    }
}
