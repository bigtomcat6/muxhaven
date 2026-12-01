#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing

/// Exercises the installed query path, not a duplicated argument builder.
struct ClaudeHookExecutableTests {
    private static var executable: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent(".build/debug/muxhaven-hook")
    }

    @Test func launchArgsGeneratePrivateHooksAndAFreshSessionID() async throws {
        let runtime = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: runtime) }
        let id = TerminalSessionID()
        let environment = [MuxHavenEnvironment.terminalID: id.rawValue.uuidString,
                           MuxHavenEnvironment.terminalRuntime: runtime.path,
                           MuxHavenEnvironment.hook: Self.executable.path]
        let new = try await fields(["launch-args", "claude"], environment: environment)
        try #require(new.count == 5)
        #expect(Array(new.prefix(2)) == ["port=", "--settings"])
        let settings = runtime.appendingPathComponent("claude-settings.json")
        #expect(new[2] == settings.path)
        #expect(new[3] == "--session-id")
        #expect(UUID(uuidString: new[4]) != nil)
        let attributes = try FileManager.default.attributesOfItem(atPath: settings.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        #expect(Set(json.keys) == ["hooks"])
        let hooks = try #require(json["hooks"] as? [String: Any])
        #expect(Set(hooks.keys) == ["SessionStart", "UserPromptSubmit", "PostToolUse", "PermissionRequest", "Notification", "Stop", "SessionEnd"])

        let resume = try await fields(["launch-args", "claude", "--", "--resume", id.rawValue.uuidString], environment: environment)
        #expect(resume == ["port=", "--settings", settings.path], "Resume must keep the existing argument and add only settings")
    }

    @Test func launchArgsKeepOtherHarnessProtocolsAndRejectUnknownClaudeModes() async throws {
        let runtime = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("ch-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: runtime) }
        let environment = [MuxHavenEnvironment.terminalID: UUID().uuidString,
                           MuxHavenEnvironment.terminalRuntime: runtime.path,
                           MuxHavenEnvironment.hook: Self.executable.path]
        for arguments in [["launch-args", "claude", "extra"], ["launch-args", "codex", "extra"]] {
            let (status, output) = try await run(arguments, environment: environment.merging(["HOME": runtime.path]) { _, new in new })
            #expect(status == 1)
            #expect(output.isEmpty)
        }
        let prompt = try await fields(["launch-args", "claude", "--", "review the changes"], environment: environment)
        try #require(prompt.count == 5)
        #expect(prompt[3] == "--session-id")
        #expect(UUID(uuidString: prompt[4]) != nil)
    }

    private func fields(_ arguments: [String], environment: [String: String]) async throws -> [String] {
        let (status, output) = try await run(arguments, environment: environment)
        #expect(status == 0)
        #expect(output.last == 0)
        return output.split(separator: 0, omittingEmptySubsequences: false).dropLast()
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func run(_ arguments: [String], environment: [String: String]) async throws -> (Int32, Data) {
        try #require(FileManager.default.isExecutableFile(atPath: Self.executable.path),
                     "Build muxhaven-hook before executable tests")
        let child = Process(), output = Pipe()
        child.executableURL = Self.executable
        child.arguments = arguments
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return (child.terminationStatus, data)
    }
}
#endif
