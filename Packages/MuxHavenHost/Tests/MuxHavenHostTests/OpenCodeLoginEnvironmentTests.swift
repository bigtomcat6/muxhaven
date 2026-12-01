#if canImport(Darwin)
import Foundation
import Testing
import Darwin
import MuxHavenIngress
@testable import MuxHavenHost

struct OpenCodeLoginEnvironmentTests {
    private struct ShellFixture {
        let root: URL
        let shell: URL
    }

    private func makeShell(_ body: String) throws -> ShellFixture {
        let root = try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory
            .appendingPathComponent("login-" + UUID().uuidString.prefix(8)))
        let shell = root.appendingPathComponent("shell")
        try Data(("#!/bin/sh\n" + body).utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        return ShellFixture(root: root, shell: shell)
    }

    @Test func captureReadsEnvironmentFromFD3() async throws {
        let fixture = try makeShell("""
        printf '%s' "$*" > "$0.args"
        printf 'HOME=/fixture\\0PATH=/usr/bin:/bin\\0' >&3
        """)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let environment = try await OpenCodeLoginEnvironment.capture(shell: fixture.shell.path, directory: fixture.root.path,
                                                                      deadline: .seconds(2))
        #expect(environment == ["HOME": "/fixture", "PATH": "/usr/bin:/bin"])
        #expect(try String(contentsOfFile: fixture.shell.path + ".args", encoding: .utf8) == "-lic exec /usr/bin/env -0 >&3")
    }

    @Test func captureIgnoresBannerOutput() async throws {
        let fixture = try makeShell("""
        i=0
        while [ "$i" -lt 200 ]; do printf 'banner-%s\\n' "$i"; i=$((i+1)); done
        printf 'ONLY=fd3\\0' >&3
        """)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let environment = try await OpenCodeLoginEnvironment.capture(shell: fixture.shell.path, directory: fixture.root.path,
                                                                      deadline: .seconds(2))
        #expect(environment == ["ONLY": "fd3"])
    }

    @Test func captureDeadlineKillsHungShell() async throws {
        let fixture = try makeShell("x")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let pidFile = fixture.root.appendingPathComponent("pid")
        try Data("""
        #!/bin/sh
        printf '%s' "$$" > '\(pidFile.path)'
        exec /bin/sleep 60
        """.utf8).write(to: fixture.shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.shell.path)

        let task = Task {
            try await OpenCodeLoginEnvironment.capture(shell: fixture.shell.path, directory: fixture.root.path,
                                                       deadline: .seconds(1))
        }
        // The redirect creates the file before printf writes the PID, so wait for
        // a complete value rather than for the file to exist.
        let waitDeadline = ContinuousClock.now + .seconds(10)
        var recordedPID: Int32?
        while recordedPID == nil, ContinuousClock.now < waitDeadline {
            recordedPID = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0) }
            if recordedPID == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let pid = try #require(recordedPID)
        defer { if kill(pid, 0) == 0 { _ = kill(pid, SIGKILL) } }

        let waited = ContinuousClock.now
        await #expect(throws: OpenCodeLoginEnvironment.Failure.timedOut) { try await task.value }
        #expect(waited.duration(to: .now) < .seconds(3))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func captureHandlesNewlineInValue() async throws {
        let fixture = try makeShell("""
        printf 'MULTI=first\\nsecond' >&3
        printf '\\0' >&3
        """)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let environment = try await OpenCodeLoginEnvironment.capture(shell: fixture.shell.path, directory: fixture.root.path,
                                                                      deadline: .seconds(2))
        #expect(environment == ["MULTI": "first\nsecond"])
    }

    @Test func sessionVariablesDropsPrivateNames() {
        let environment = [
            "HOME": "/home", "PATH": "/usr/bin:/bin", "PWD": "/work", "TERM": "xterm-256color",
            "MUXHAVEN_X": "private", "OPENCODE_PASSWORD": "one", "OPENCODE_SERVER_PASSWORD": "two",
            "OPENCODE_CLI_CONFIG_CONTENT": "three", "OPENCODE_TUI_CONFIG": "four", "OPENCODE_PTY_HANDOFF": "five"
        ]
        #expect(OpenCodeLoginEnvironment.sessionVariables(environment) == [
            "HOME": "/home", "PATH": "/usr/bin:/bin", "PWD": "/work", "TERM": "xterm-256color"
        ])
    }

    @Test func sessionVariablesNilForMissingOrEmptyHomeOrPath() {
        #expect(OpenCodeLoginEnvironment.sessionVariables(["PATH": "/usr/bin"]) == nil)
        #expect(OpenCodeLoginEnvironment.sessionVariables(["HOME": "", "PATH": "/usr/bin"]) == nil)
        #expect(OpenCodeLoginEnvironment.sessionVariables(["HOME": "/home"]) == nil)
        #expect(OpenCodeLoginEnvironment.sessionVariables(["HOME": "/home", "PATH": ""]) == nil)
    }
}
#endif
