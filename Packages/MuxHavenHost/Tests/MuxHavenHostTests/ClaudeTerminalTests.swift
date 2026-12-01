#if canImport(Darwin)
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

/// A real PTY with a synthetic Claude program. No bridge, provider or user
/// configuration participates: the test observes the terminal attachment
/// contract directly.
struct ClaudeTerminalTests {
    @Test func resumeArgumentsUseOneValidatedLowercaseUUID() throws {
        let result = try HarnessStartupArguments(HarnessStartup(
            harness: .claudeCode,
            resumeSessionID: HarnessSessionID("00000000-0000-4000-8000-00000000000A")))
        #expect(result.argv == ["claude", "--resume", "00000000-0000-4000-8000-00000000000a"])
    }

    @Test func invalidOrCombinedResumeArgumentsAreRejected() {
        for value in ["", "not-a-uuid", "00000000-0000-4000-8000-00000000000g", "00000000-0000-4000-8000-000000000001\n"] {
            #expect(throws: (any Error).self) {
                try HarnessStartupArguments(HarnessStartup(harness: .claudeCode,
                    resumeSessionID: HarnessSessionID(value)))
            }
        }
        #expect(throws: (any Error).self) {
            try HarnessStartupArguments(HarnessStartup(harness: .claudeCode,
                firstPrompt: "again", resumeSessionID: HarnessSessionID(UUID().uuidString)))
        }
    }

    @Test func resumedClaudeUsesValidatedUUIDAndOrdinaryPTYInput() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("MH-claude-pty-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionID = UUID()
        let observed = directory.appendingPathComponent("args")
        let executable = directory.appendingPathComponent("claude")
        try Data(#"""
        #!/bin/sh
        printf '%s\0' "$@" > "$TEST_OBSERVED"
        while IFS= read -r line; do
          printf 'ECHO:%s\n' "$line"
        done
        """#.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let hook = root.appendingPathComponent(".build/debug/muxhaven-hook")
        let runtime = try HostRuntime(configuration: HostConfiguration(
            hookExecutable: hook, runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        defer { runtime.removeAll() }
        let snapshot = ClaudeCodeSession(
            sessionID: HarnessSessionID(sessionID.uuidString.lowercased()),
            transcriptPath: "/tmp/\(sessionID.uuidString.lowercased()).jsonl",
            title: "Saved prompt", state: .ended)
        var spec = TerminalLaunchSpec(
            executable: "/bin/sh",
            environment: ["HOME": directory.path, "TEST_OBSERVED": observed.path,
                          "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TERM": "xterm-256color"],
            workingDirectory: directory.path, title: "Claude", harness: .claudeCode)
        spec.startup = HarnessStartup(harness: .claudeCode,
                                      resumeSessionID: snapshot.sessionID)
        spec.claudeCodeSession = snapshot.resuming
        let terminal = try HostedTerminal(
            spec: spec, runtime: runtime, resolvedStartup: executable,
            startupArguments: HarnessStartupArguments(try #require(spec.startup)),
            launchHook: hook, baseEnvironment: spec.environment)
        defer { try? terminal.terminate() }

        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: observed.path) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Synthetic Claude did not receive its launch arguments")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let arguments = try String(contentsOf: observed, encoding: .utf8)
            .split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        #expect(arguments.contains("--resume"))
        #expect(arguments.contains(sessionID.uuidString.lowercased()))
        #expect(!arguments.contains("--session-id"),
                "A reviewed resume must not be replaced by a fresh session ID")
        #expect(terminal.snapshot().claudeCodeSession?.sessionID == snapshot.sessionID)
        #expect(terminal.snapshot().claudeCodeSession?.state == .idle)

        // Ordinary terminal input/output is independent of any status bridge.
        try await terminal.sendInput(Array("hello terminal\n".utf8))
        let echoDeadline = ContinuousClock.now + .seconds(5)
        while true {
            let lines = try await terminal.preview(lines: 10)
            if lines.contains(where: { $0.contains("ECHO:hello terminal") }) { break }
            guard ContinuousClock.now < echoDeadline else {
                Issue.record("PTY input/output did not reach the terminal attachment")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
