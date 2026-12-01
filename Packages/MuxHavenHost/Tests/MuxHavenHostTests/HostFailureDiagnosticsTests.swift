#if canImport(Darwin)
import Darwin
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(2)))
struct HostFailureDiagnosticsTests {
    @Test func lifecycleMappingsKeepOpaqueIdentityAndNeverReadRestorationPayload() {
        let operation = HostRequest.Operation.reviewForUpgrade(SessionRecordID(),
            .freshHarness(.opencode, directory: Self.canary, configuration: nil))
        let context = operation.failureContext
        let line = HostFailureDiagnostics.line("fixture.lifecycle", operation: context.name,
            terminal: context.terminal, attachment: context.attachment, state: .unavailable)
        #expect(line.contains("op=reviewForUpgrade "))
        #expect(line.contains("state=unavailable "))
        #expect(!line.contains(Self.canary))
        #expect(!line.contains("PRIVATE"))
        let identity = HostMaintenanceEffectIdentity(reviewID: UUID(), effectID: UUID(), recordID: SessionRecordID(),
            terminal: HostedTerminalReference(host: HostReference(hostID: UUID(), generation: UUID()), terminalID: TerminalSessionID()))
        let end = HostRequest.Operation.endForMaintenance(HostMaintenanceEndRequest(identity: identity, driverID: UUID())).failureContext
        #expect(String(describing: end.name) == "endForMaintenance")
        #expect(end.terminal == identity.terminal.terminalID)
        #expect(end.attachment == nil)
    }

    private static let childKey = "MUXHAVEN_FAILURE_DIAGNOSTIC_CHILD"
    private static let filter = "^MuxHavenHostTests\\.HostFailureDiagnosticsTests/isolatedFailurePaths\\(\\)/"
    private static let failedStderrFilter = "^MuxHavenHostTests\\.HostFailureDiagnosticsTests/failedStderrPreservesOriginalError\\(\\)/"
    private static let canary = "PRIVATE-draft-token-path-title\nINJECTED=secret"

    // Removing an origin emission must fail this test, without redirecting the parent's FD 2.
    @Test func isolatedFailurePaths() async throws {
        if ProcessInfo.processInfo.environment[Self.childKey] == String(getppid()),
           CommandLine.arguments.contains(Self.filter) {
            try await exerciseFailurePaths()
            return
        }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        try #require(_NSGetExecutablePath(&path, &size) == 0)
        let runner = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
        let bundle = Bundle(for: FailureDiagnosticsBundleMarker.self)
        try #require(runner.lastPathComponent == "swiftpm-testing-helper")
        let executable = try #require(bundle.executableURL)
        let child = Process()
        child.executableURL = runner
        child.arguments = ["--test-bundle-path", executable.path, "--filter", Self.filter,
                           "--testing-library", "swift-testing"]
        child.environment = ProcessInfo.processInfo.environment.filter {
            ["DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"].contains($0.key)
        }
        child.environment?[Self.childKey] = String(getpid())
        child.environment?["HOME"] = directory.path
        child.environment?["PATH"] = "/usr/bin:/bin"
        let output = directory.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = handle
        try child.run()
        defer { cleanUp(child) }
        try await waitForExit(child)
        #expect(child.terminationStatus == 0)
        let text = try String(contentsOf: output, encoding: .utf8)
        let records = text.split(separator: "\n").filter { $0.hasPrefix("muxhaven-host-failure ") }
        for guardName in ["takeControl.missingAttachment", "switchState.missingAttachment", "control.inputUnavailable",
                          "ownsSwitch.binding", "register.unavailable", "sendInput.state", "switchSurface.sourceNotLiveOpenCode", "socket.sendRejected"] {
            #expect(records.contains { $0.contains("guard=\(guardName) ") }, "Missing diagnostic: \(guardName)")
        }
        #expect(records.contains { $0.contains("guard=rpc.failure ") && $0.contains("request=11111111-1111-1111-1111-111111111111 ") })
        #expect(!text.contains(Self.canary))
        #expect(!records.contains { $0.contains("PRIVATE") || $0.contains("INJECTED") })
        #expect(records.allSatisfy { $0.utf8.count < 1_024 && $0.contains("role=") && $0.contains("generation=") })
        #expect(!records.contains { $0.contains("op=attach ") || $0.contains("guard=detach.") })
    }

    // A failed diagnostic mirror must not turn a missing-attachment error into a process abort.
    @Test func failedStderrPreservesOriginalError() async throws {
        if ProcessInfo.processInfo.environment[Self.childKey] == String(getppid()),
           CommandLine.arguments.contains(Self.failedStderrFilter) {
            let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["HOME"]))
            let marker = try #require(ProcessInfo.processInfo.environment["MUXHAVEN_FAILURE_TERMINAL"])
            let terminal = TerminalSessionID(try #require(UUID(uuidString: marker)))
            let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
            let client = RemoteTerminalHost(paths: paths)
            let readOnly = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/null"))
            defer { try? readOnly.close() }
            var caught: TerminalHostError?
            do {
                let saved = dup(STDERR_FILENO)
                try #require(saved >= 0)
                defer { _ = dup2(saved, STDERR_FILENO); Darwin.close(saved) }
                // Only this isolated child owns the descriptor fault; the parallel parent is untouched.
                try #require(dup2(readOnly.fileDescriptor, STDERR_FILENO) == STDERR_FILENO)
                do {
                    _ = try await client.switchSurface(terminal, to: .conversation, operationID: UUID(), draft: Self.canary)
                } catch let error as TerminalHostError {
                    caught = error
                }
            }
            await client.disconnect()
            #expect(caught == .notRunning)
            if caught == .notRunning {
                try Data("notRunning\n".utf8).write(to: directory.appendingPathComponent("completed"))
            }
            return
        }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        try #require(_NSGetExecutablePath(&path, &size) == 0)
        let runner = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
        try #require(runner.lastPathComponent == "swiftpm-testing-helper")
        let executable = try #require(Bundle(for: FailureDiagnosticsBundleMarker.self).executableURL)
        let marker = UUID().uuidString
        let child = Process()
        child.executableURL = runner
        child.arguments = ["--test-bundle-path", executable.path, "--filter", Self.failedStderrFilter,
                           "--testing-library", "swift-testing"]
        child.environment = ProcessInfo.processInfo.environment.filter {
            ["DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"].contains($0.key)
        }
        child.environment?[Self.childKey] = String(getpid())
        child.environment?["MUXHAVEN_FAILURE_TERMINAL"] = marker
        child.environment?["HOME"] = directory.path
        child.environment?["PATH"] = "/usr/bin:/bin"
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer { cleanUp(child) }
        try await waitForExit(child)
        #expect(child.terminationReason == .exit)
        #expect(child.terminationStatus == 0)
        guard child.terminationReason == .exit, child.terminationStatus == 0 else { return }
        #expect(try String(contentsOf: directory.appendingPathComponent("completed"), encoding: .utf8) == "notRunning\n")

        if ProcessInfo.processInfo.environment["MUXHAVEN_FAILURE_LOG_WITNESS"] == "1" {
            let query = "subsystem == \"org.muxhaven.local\" AND category == \"HostFailure\" AND processIdentifier == \(child.processIdentifier) AND eventMessage CONTAINS \"\(marker)\""
            let log = Process(), logURL = directory.appendingPathComponent("unified-log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let output = try FileHandle(forWritingTo: logURL)
            defer { try? output.close() }
            log.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            log.arguments = ["show", "--last", "5m", "--style", "compact", "--predicate", query]
            log.standardOutput = output; log.standardError = output
            try log.run()
            defer { cleanUp(log) }
            try await waitForExit(log)
            #expect(log.terminationStatus == 0)
            let retained = try String(contentsOf: logURL, encoding: .utf8)
            #expect(retained.contains("guard=switchState.missingAttachment ") && retained.contains("terminal=\(marker) "))
            #expect(!retained.contains("PRIVATE"))
            if let artifacts = ProcessInfo.processInfo.environment["TART_CI_ARTIFACTS_DIR"] {
                try Data(retained.utf8).write(to: URL(fileURLWithPath: artifacts).appendingPathComponent("failed-stderr-witness-log.txt"))
            }
        }
    }

    @Test func unknownMetadataAndExternalFailureTextStayStructural() {
        let unknown = HostFailureDiagnostics.line("fixture.guard", operation: "fixture")
        for key in ["request", "connection", "terminal", "attachment", "generation", "state", "stopped", "synced", "controlling", "count"] {
            #expect(unknown.contains("\(key)=unknown "))
        }
        let failed = HostFailureDiagnostics.line("fixture.\ninjection", operation: "fixture operation",
            state: .failedToStart(reason: Self.canary), count: Int.max)
        #expect(failed.contains("state=failedToStart "))
        #expect(failed.contains("count=1000000 "))
        #expect(!failed.contains("\n") && !failed.contains("PRIVATE"))
        #expect(failed.utf8.count < 1_024)
    }

    @Test func rpcAssociationDiscardsDraftInputPathsAndHarnessIDs() {
        let id = TerminalSessionID(), attachment = UUID()
        let operations: [HostRequest.Operation] = [
            .switchSurface(id, .conversation, attachment, Self.canary),
            .input(id, attachment, Data(Self.canary.utf8)),
            .conversationToolDetail(id, HarnessSessionID(Self.canary), Self.canary, Self.canary),
            .conversationFiles(id, Self.canary), .repositoryDiff(Self.canary, Self.canary, .staged)
        ]
        for operation in operations {
            let context = operation.failureContext
            let text = HostFailureDiagnostics.line("rpc.failure", operation: context.name,
                terminal: context.terminal, attachment: context.attachment)
            #expect(!text.contains("PRIVATE") && !text.contains("INJECTED"))
            if context.terminal != nil { #expect(text.contains("terminal=\(id.rawValue.uuidString) ")) }
            if context.attachment != nil { #expect(text.contains("attachment=\(attachment.uuidString) ")) }
        }
    }

    private func exerciseFailurePaths() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")))
        let host = try PersistentTerminalHost(local: local, store: SessionStore(directory: directory))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        try server.start()
        let client = RemoteTerminalHost(paths: paths)
        let channel = try HostRPCChannel(paths: paths)
        do {
            let terminal = try await client.create(TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: directory.path,
                                                                     title: Self.canary, harness: .shell))
            let attachment = try await client.attach(terminal.id)
            await client.detach(attachment.id)
            await #expect(throws: TerminalHostError.notRunning) { try await client.takeControl(terminal.id) }
            await #expect(throws: TerminalHostError.notRunning) {
                try await client.switchSurface(terminal.id, to: .conversation, operationID: UUID(), draft: Self.canary)
            }
            await #expect(throws: TerminalHostError.launchFailed("This terminal is not ready for input or is read-only")) {
                try await client.sendInput(Array(Self.canary.utf8), to: terminal.id)
            }
            #expect(await host.sessions().first?.process.isLive == true)
            await #expect(throws: TerminalHostError.notRunning) {
                try await host.switchSurface(terminal.id, to: .conversation, operationID: UUID(), draft: Self.canary)
            }
            _ = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
            let refused = try await channel.request(HostRequest(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!, generation: host.generation,
                operation: .switchSurface(terminal.id, .conversation, UUID(), Self.canary)
            ))
            guard case .failure(let error) = refused.body else { Issue.record("Switch binding accepted"); return }
            #expect(error == .notRunning)
            let unknown = try await channel.request(HostRequest(generation: host.generation, operation: .attach(TerminalSessionID())))
            guard case .failure(let unknownError) = unknown.body else { Issue.record("Unknown terminal accepted"); return }
            #expect(unknownError == .unknownTerminal)
            channel.close()
            await #expect(throws: TerminalHostError.notRunning) { try await channel.request(HostRequest(operation: .list)) }
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let socket = HostSocketConnection(descriptor: pair[0], maxReceived: 1_048_576)
            defer { socket.close(); Darwin.close(pair[1]) }
            #expect(throws: (any Error).self) { try socket.send(Data(repeating: 65, count: 1_048_577)) }
            #expect(socket.isClosed)
            let hosted = try HostedTerminal(spec: TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["20"],
                                                                    workingDirectory: directory.path, title: Self.canary, harness: .shell))
            try hosted.terminate()
            await #expect(throws: TerminalHostError.notRunning) { try await hosted.sendInput([120]) }
            try await client.terminateForQuit([terminal.id])
            await client.disconnect(); channel.close(); server.stop(); await host.shutdown()
        } catch {
            await client.disconnect(); channel.close(); server.stop(); await host.shutdown()
            throw error
        }
    }

    // Opt-in acceptance checks the real executable and system retention, not a formatter/test logger.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUXHAVEN_FAILURE_LOG_WITNESS"] == "1"))
    func exitedHostRetainsCorrelatedFailure() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let executable = root.appendingPathComponent(".build/debug/muxhaven-host").resolvingSymlinksInPath()
        let namespace = "test." + UUID().uuidString
        let paths = try HostServicePaths(namespace: namespace, base: URL(fileURLWithPath: "/private/tmp"))
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--namespace", namespace, "--storage-path", directory.appendingPathComponent("db").path,
                           "--socket-base", "/private/tmp"]
        child.environment = ["HOME": directory.path, "ZDOTDIR": directory.path, "PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh"]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = FileHandle.nullDevice
        let stderrURL = directory.appendingPathComponent("host-stderr")
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderr.close() }
        child.standardError = stderr
        try child.run()
        defer { cleanUp(child) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: paths.socket.path), child.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let channel = try HostRPCChannel(paths: paths)
        defer { channel.close() }
        let hello = try await channel.request(HostRequest(operation: .hello(HostHello.version)))
        let created = try await channel.request(HostRequest(generation: hello.generation, operation: .create(
            TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: directory.path, title: Self.canary, harness: .shell)
        )))
        guard case .session(let terminal) = created.body else { Issue.record("Fixture launch failed"); return }
        let marker = UUID()
        let refused = try await channel.request(HostRequest(id: marker, generation: hello.generation,
            operation: .switchSurface(terminal.id, .conversation, UUID(), Self.canary)))
        guard case .failure(let error) = refused.body else { Issue.record("Switch binding accepted"); return }
        #expect(error == .notRunning)
        let ended = try await channel.request(HostRequest(generation: hello.generation, operation: .terminateForQuit([terminal.id])))
        guard case .ok = ended.body else { Issue.record("Fixture termination refused"); return }
        _ = try await channel.request(HostRequest(generation: hello.generation, operation: .stopIfIdle))
        try await waitForExit(child)
        #expect(child.terminationStatus == 0)
        let stderrText = try String(contentsOf: stderrURL, encoding: .utf8)
        #expect(stderrText.contains("guard=rpc.failure ") && stderrText.contains("request=\(marker.uuidString) "))
        let query = "subsystem == \"org.muxhaven.local\" AND category == \"HostFailure\" AND processIdentifier == \(child.processIdentifier) AND eventMessage CONTAINS \"\(marker.uuidString)\""
        let log = Process(), logURL = directory.appendingPathComponent("unified-log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: logURL)
        defer { try? output.close() }
        log.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        log.arguments = ["show", "--last", "5m", "--style", "compact", "--predicate", query]
        log.standardOutput = output; log.standardError = output
        try log.run()
        defer { cleanUp(log) }
        try await waitForExit(log)
        #expect(log.terminationStatus == 0)
        let retained = try String(contentsOf: logURL, encoding: .utf8)
        #expect(retained.contains("guard=rpc.failure ") && retained.contains("request=\(marker.uuidString) "))
        #expect(!retained.contains("PRIVATE") && !stderrText.contains("PRIVATE"))
        if let artifacts = ProcessInfo.processInfo.environment["TART_CI_ARTIFACTS_DIR"] {
            let out = URL(fileURLWithPath: artifacts)
            try Data("pid=\(child.processIdentifier) exited=\(child.terminationStatus) marker=\(marker.uuidString)\n/usr/bin/log show --last 5m --style compact --predicate '\(query)'\n".utf8).write(to: out.appendingPathComponent("host-failure-witness.txt"))
            try Data(retained.utf8).write(to: out.appendingPathComponent("host-failure-witness-log.txt"))
            try Data(stderrText.utf8).write(to: out.appendingPathComponent("host-failure-witness-stderr.txt"))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MH-failure-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func waitForExit(_ child: Process) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while child.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!child.isRunning, "Owned diagnostic child exceeded its deadline")
    }

    private func cleanUp(_ child: Process) {
        guard child.isRunning else { return }
        child.terminate()
        let deadline = ContinuousClock.now + .milliseconds(250)
        while child.isRunning, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.005) }
        if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
        let reap = ContinuousClock.now + .seconds(1)
        while child.isRunning, ContinuousClock.now < reap { Thread.sleep(forTimeInterval: 0.005) }
        #expect(!child.isRunning, "Owned diagnostic child cleanup unconfirmed")
    }
}

private final class FailureDiagnosticsBundleMarker: NSObject {}
#endif
