#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(1)))
struct HostServiceProcessTests {
    private func waitForExit(_ child: Process, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while child.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!child.isRunning, "The owned test child did not exit before its deadline")
    }

    private func cleanUp(_ child: Process) {
        guard child.isRunning else { return }
        child.terminate()
        let grace = ContinuousClock.now + .milliseconds(250)
        while child.isRunning && ContinuousClock.now < grace {
            Thread.sleep(forTimeInterval: 0.005)
        }
        if child.isRunning {
            // Only signal this still-owned child; never search for or retain another process's PID.
            _ = kill(child.processIdentifier, SIGKILL)
            let reapDeadline = ContinuousClock.now + .seconds(1)
            while child.isRunning && ContinuousClock.now < reapDeadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        // A synchronous defer must remain bounded even when the async test has been cancelled.
        #expect(!child.isRunning, "The owned test child cleanup did not confirm exit after TERM and KILL")
    }

    @Test(arguments: [HarnessKind.opencode, .claudeCode, .codexCLI])
    func independentExecutableAutomaticallyStartsHarnessFromLoginProfile(kind: HarnessKind) async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        // The Hook locator deliberately rejects build-directory symlink aliases.
        let executable = root.appendingPathComponent(".build/debug/muxhaven-host").resolvingSymlinksInPath()
        try #require(HookExecutableLocator.locate(for: executable) != nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MH-harness-" + UUID().uuidString)
        let home = directory.appendingPathComponent("home")
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name: String
        switch kind {
        case .opencode: name = "opencode"
        case .claudeCode: name = "claude"
        case .codexCLI: name = "codex"
        case .shell: throw TerminalHostError.launchFailed("Fixture requires an agent harness")
        }
        let command = bin.appendingPathComponent(name)
        try Data("#!/bin/sh\nif [ \"$1\" = --version ]; then printf '1.19.4\\n'; exit 0; fi\nprintf invoked > \"$HOME/\(name).started\"\nexec /bin/sleep 20\n".utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        try Data("""
        if [[ -z "${MUXHAVEN_TERMINAL_ID-}" ]]; then
          if (: </dev/tty) 2>/dev/null; then exit 77; fi
          print -r -- detached > "$HOME/lookup-detached"
        fi
        """.utf8).write(to: home.appendingPathComponent(".zshenv"))
        try Data("export PATH=/usr/bin:/bin\n".utf8).write(to: home.appendingPathComponent(".zprofile"))
        try Data("export PATH=\"$HOME/bin:/usr/bin:/bin\"\n".utf8).write(to: home.appendingPathComponent(".zshrc"))
        for file in [".zlogin", ".zlogout"] { try Data().write(to: home.appendingPathComponent(file)) }
        let namespace = "test." + UUID().uuidString
        let paths = try HostServicePaths(namespace: namespace, base: URL(fileURLWithPath: "/private/tmp"))
        let service = Process()
        // Exec preserves Process ownership of this exact PID. If the launcher
        // is already detached, setsid can fail; .zshenv independently checks
        // that the lookup shell cannot open a controlling terminal.
        service.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        service.arguments = ["-MPOSIX", "-e", "POSIX::setsid(); exec @ARGV; die;", executable.path,
            "--namespace", namespace, "--storage-path", directory.appendingPathComponent("db").path,
            "--socket-base", "/private/tmp"]
        service.environment = ["HOME": home.path, "ZDOTDIR": home.path, "PATH": "/usr/bin:/bin",
                               "SHELL": "/bin/zsh", "USER": NSUserName(), "LOGNAME": NSUserName()]
        service.currentDirectoryURL = URL(fileURLWithPath: "/")
        service.standardInput = FileHandle.nullDevice
        service.standardOutput = FileHandle.nullDevice
        service.standardError = FileHandle.nullDevice
        try service.run()
        defer { cleanUp(service) }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: paths.socket.path) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let client = RemoteTerminalHost(
            paths: paths,
            resolveOpenCodeVersion: { _ in "1.19.4" })
        var spec = TerminalLaunchSpec(executable: "/bin/zsh", workingDirectory: directory.path,
                                      argv0: "-zsh", title: "harness fixture", harness: .shell)
        spec.startup = HarnessStartup(harness: kind)
        let terminal = try await client.create(spec)
        let started = home.appendingPathComponent(name + ".started")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(terminal.harness == kind)
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("lookup-detached").path))
        #expect(FileManager.default.fileExists(atPath: started.path), "Automatic startup never executed the fixture harness")
        try await client.terminateForQuit([terminal.id])
        try await client.stopIfIdle()
        await client.disconnect()
        try await waitForExit(service)
    }

    @Test func crashedOwnerReconcilesWithoutAutomaticallyReplayingTasks() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let executable = root.appendingPathComponent(".build/debug/muxhaven-host")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MH-crash-db-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let namespace = "test." + UUID().uuidString
        func process() throws -> Process {
            let child = Process(); child.executableURL = executable
            child.arguments = ["--namespace", namespace, "--storage-path", directory.path, "--socket-base", "/private/tmp"]
            child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            try child.run(); return child
        }
        let paths = try HostServicePaths(namespace: namespace, base: URL(fileURLWithPath: "/private/tmp"))
        let service = try process()
        defer { cleanUp(service) }
        for _ in 0..<100 { if FileManager.default.fileExists(atPath: paths.socket.path) { break }; try await Task.sleep(for: .milliseconds(50)) }
        let client = RemoteTerminalHost(paths: paths)
        let created = try await client.create(TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        try await client.mutateMetadata(created.id, mutation: .rename("Crash retained"))
        await client.disconnect()
        // Only our own Process child is killed; this is not a Mac restart or a user Host.
        kill(service.processIdentifier, SIGKILL)
        try await waitForExit(service)
        let replacement = try process()
        defer { cleanUp(replacement) }
        let next = RemoteTerminalHost(paths: paths)
        var rows: [TerminalSession] = []
        for _ in 0..<100 {
            rows = await next.sessions()
            if rows.first?.process == .interrupted { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(rows.count == 1)
        #expect(rows.first?.id == created.id)
        #expect(rows.first?.recordID == created.recordID)
        #expect(rows.first?.process == .interrupted)
        #expect(rows.first?.metadata?.customName == "Crash retained")
        #expect(rows.first?.retentionReason == .interrupted)
        try await next.stopIfIdle(); await next.disconnect()
    }
    @Test func independentExecutableRetainsPTYAcrossClientExitAndRefusesDuplicateOwner() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let executable = root.appendingPathComponent(".build/debug/muxhaven-host")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MH-service-db-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let namespace = "test." + UUID().uuidString
        let arguments = ["--namespace", namespace, "--storage-path", directory.path, "--socket-base", "/private/tmp"]
        func process() -> Process {
            let child = Process(); child.executableURL = executable; child.arguments = arguments
            child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            return child
        }
        let service = process(); try service.run()
        defer { cleanUp(service) }
        let paths = try HostServicePaths(namespace: namespace, base: URL(fileURLWithPath: "/private/tmp"))
        let client = RemoteTerminalHost(paths: paths)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: paths.socket.path) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let terminal = try await client.create(TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        await client.disconnect()
        let duplicate = process(); try duplicate.run()
        defer { cleanUp(duplicate) }
        try await waitForExit(duplicate)
        #expect(duplicate.terminationStatus == 0)
        #expect(try SessionStore(directory: directory).record(terminalID: terminal.id)?.terminal.process.isLive == true)
        let next = RemoteTerminalHost(paths: paths)
        #expect(await next.sessions().first?.id == terminal.id)
        #expect(service.isRunning)
        await #expect(throws: (any Error).self) { try await next.stopIfIdle() }
        try await next.terminateForQuit([terminal.id])
        try await next.stopIfIdle()
        await next.disconnect()
        for _ in 0..<100 { if !service.isRunning { break }; try await Task.sleep(for: .milliseconds(20)) }
        #expect(!service.isRunning)
    }
}
#endif
