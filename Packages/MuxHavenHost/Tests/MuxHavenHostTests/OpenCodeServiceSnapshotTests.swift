#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

struct OpenCodeServiceSnapshotTests {
    private final class Fixture {
        let root: URL
        let runtime: OpenCodeRuntime
        var environment: [String: String]
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("service-key-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let executable = root.appendingPathComponent("opencode")
            try Data("#!/bin/sh\nprintf '2.2.0\\n'\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "OPENCODE_CONFIG": root.appendingPathComponent("selected.json").path]
            try Data("{\"model\":\"fake/a\"}".utf8).write(to: root.appendingPathComponent("selected.json"))
            runtime = try OpenCodeVersionProbe.read(executable: executable, environment: environment, workingDirectory: root.path, until: .now + .seconds(2))
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        func snapshot(_ env: [String: String]? = nil, cwd: String = "/synthetic/project", until: ContinuousClock.Instant = .now + .seconds(1)) throws -> OpenCodeServiceSnapshot {
            try .capture(runtime: runtime, environment: env ?? environment, workingDirectory: cwd, until: until,
                         systemDirectory: root.appendingPathComponent("system"), preferenceSources: [])
        }
    }

    @Test func identicalConfigurationAcrossProjectsSharesKey() throws {
        let f = try Fixture()
        let a = try f.snapshot(cwd: "/synthetic/a")
        var env = f.environment
        for name in ["MUXHAVEN_TERMINAL_ID", "MUXHAVEN_ANY", "_", "SHLVL", "PWD", "OLDPWD", "TERM", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "WINDOWID", "OPENCODE_CLI_CONFIG_CONTENT", "OPENCODE_TUI_CONFIG", "OPENCODE_PASSWORD", "OPENCODE_SERVER_PASSWORD", "OPENCODE_PTY_HANDOFF"] { env[name] = "different client" }
        let b = try f.snapshot(env, cwd: "/synthetic/b")
        #expect(a.key == b.key)
        #expect(b.serverEnvironment["MUXHAVEN_TERMINAL_ID"] == nil)
        #expect(b.workingDirectory == f.root.path)
    }

    /// powerlevel10k exports its per-terminal scratch and SSH variables into
    /// every integrated shell. They describe the client terminal rather than an
    /// input the core reads, so equal configurations must share one core even
    /// when only these two values differ.
    @Test func powerlevel10kTerminalVariablesDoNotSeparateSharedCores() throws {
        let f = try Fixture()
        var first = f.environment
        first["_P9K_TTY"] = "/dev/ttys001"
        first["_P9K_SSH_TTY"] = "ttys001"
        var second = f.environment
        second["_P9K_TTY"] = "/dev/ttys002"
        second["_P9K_SSH_TTY"] = "ttys002"
        let a = try f.snapshot(first), b = try f.snapshot(second)
        #expect(a.key == b.key)
        #expect(a.serverEnvironment["_P9K_TTY"] == nil)
        #expect(b.serverEnvironment["_P9K_SSH_TTY"] == nil)
    }

    @Test func distinctPathsAndMeaningfulEnvironmentDoNotShare() throws {
        let f = try Fixture(), a = try f.snapshot()
        for name in ["PATH", "ZDOTDIR", "OPENAI_API_KEY", "UNKNOWN_TOOL_VARIABLE", "OPENCODE_CONFIG_CONTENT", "OPENCODE_DB", "XDG_STATE_HOME"] {
            var env = f.environment; env[name] = "/synthetic/change"
            #expect(try f.snapshot(env).key != a.key)
        }
        let other = f.root.appendingPathComponent("other.json")
        try FileManager.default.copyItem(at: f.root.appendingPathComponent("selected.json"), to: other)
        var env = f.environment; env["OPENCODE_CONFIG"] = other.path
        #expect(try f.snapshot(env).key != a.key)
    }

    @Test func atomicReplacementAndSymlinkRetargetCannotReuseStaleSnapshot() throws {
        let f = try Fixture(), before = try f.snapshot()
        let source = f.root.appendingPathComponent("selected.json")
        try Data("{\"model\":\"fake/b\"}".utf8).write(to: source, options: .atomic)
        #expect(try f.snapshot().key != before.key)
        let link = f.root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        var env = f.environment; env["OPENCODE_CONFIG"] = link.path
        let linked = try f.snapshot(env)
        let other = f.root.appendingPathComponent("other.json")
        try FileManager.default.copyItem(at: source, to: other)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        #expect(try f.snapshot(env).key != linked.key)
        try FileManager.default.removeItem(at: other)
        #expect(throws: (any Error).self) { try f.snapshot(env) }
    }

    @Test func defaultSourceAppearanceCreatesNewGeneration() throws {
        let f = try Fixture()
        var env = f.environment; env.removeValue(forKey: "OPENCODE_CONFIG")
        let before = try f.snapshot(env)
        let directory = f.root.appendingPathComponent(".config/opencode")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: directory.appendingPathComponent("opencode.jsonc"))
        #expect(try f.snapshot(env).key != before.key)
    }

    @Test func sourceReadDeadlineIsEnforced() throws {
        let f = try Fixture()
        #expect(throws: (any Error).self) { try f.snapshot(until: .now - .seconds(1)) }
    }

    /// The fixture injects a 2.5s interpreter start-up stall, which is longer
    /// than the probe's 2s bound. Version metadata comes from the `--version`
    /// fast path, so capturing a snapshot must not depend on that start-up.
    /// No wall-clock assertion here: the injected stall itself is the proof.
    @Test func snapshotDoesNotWaitForServiceInterpreterStartup() throws {
        let f = try OpenCodeServiceFixture.make(slowInterpreterStartup: true)
        let snapshot = try f.snapshot()
        #expect(snapshot.runtime.version == "2.2.0")
        #expect(snapshot.runtime.profile == .v2_1_4)
    }
}
#endif
