#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

@Suite(.serialized)
struct ClaudePermissionLocalIntegrationTests {
    private let session = HarnessSessionID("00000000-0000-4000-8000-0000000000aa")

    @Test func managedClaudeAdmitsAnswersAndKeepsInputIndependent() async throws {
        let root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("MH-claude-permission-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude")
        let identityFile = root.appendingPathComponent("identity")
        try Data("#!/bin/sh\nprintf '%s' \"${MUXHAVEN_CLAUDE_PERMISSION_HOST_IDENTITY:-}\" > \"$IDENTITY_FILE.tmp\"\n/bin/mv \"$IDENTITY_FILE.tmp\" \"$IDENTITY_FILE\"\nwhile IFS= read -r line; do :; done\n".utf8)
            .write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let hook = repo.appendingPathComponent(".build/debug/muxhaven-hook")
        try #require(FileManager.default.isExecutableFile(atPath: hook.path))

        var environment = ["HOME": root.path, "PATH": root.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                           "TERM": "xterm-256color",
                           "IDENTITY_FILE": identityFile.path]
        environment[ClaudePermissionIngress.hostIdentityEnvironmentKey] = "inherited-bogus"
        let local = LocalTerminalHost(configuration: HostConfiguration(
            hookExecutable: hook, runtimeBase: URL(fileURLWithPath: "/private/tmp")),
            monitorSession: .shared, environment: environment)
        let id = TerminalSessionID()
        var specEnvironment = environment
        specEnvironment.removeValue(forKey: ClaudePermissionIngress.hostIdentityEnvironmentKey)
        var spec = TerminalLaunchSpec(
            executable: "/bin/sh", environment: specEnvironment,
            workingDirectory: root.path, title: "Claude", harness: .claudeCode)
        spec.startup = HarnessStartup(harness: .claudeCode)
        _ = try await local.create(spec, id: id)
        defer { Task { await local.shutdown() } }
        let identityDeadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: identityFile.path),
              ContinuousClock.now < identityDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let stampedIdentity = try String(contentsOf: identityFile, encoding: .utf8)
        #expect(stampedIdentity == (ClaudePermissionIngress.localHostIdentity() ?? ""))
        #expect(stampedIdentity != "inherited-bogus")

        let optionalRuntime = await local.statusIngressSocketForTesting()
        let statusSocket = try #require(optionalRuntime)
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        func sendStatus(_ event: String, _ extra: [String: Any]) throws {
            var object: [String: Any] = [
                "session_id": session.rawValue,
                "transcript_path": "/tmp/\(session.rawValue).jsonl",
                "cwd": root.path,
                "hook_event_name": event,
            ]
            for (key, value) in extra { object[key] = value }
            let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try StatusIngressClient.send(StatusIngressMessage(
                terminalID: id, source: .claudeCode, payload: payload),
                to: statusSocket, timeout: .milliseconds(500))
        }
        try sendStatus("SessionStart", ["source": "startup"])
        try sendStatus("UserPromptSubmit", ["prompt": "Do work", "prompt_id": "prompt-1"])
        let deadline = ContinuousClock.now + .seconds(2)
        while await claudeState(local) != ClaudeCodeSessionState.running,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await claudeState(local) == ClaudeCodeSessionState.running)

        let attachment = try await local.attach(id)
        let watch = ClaudePermissionWatch(terminal: id, attachment: attachment.id)
        let requests = await local.watchClaudePermission(watch)
        #expect(try await nextValue(requests) == nil)

        let helper = try connect(permissionSocket)
        defer { close(helper) }
        let requestID = UUID()
        let payload = try JSONSerialization.data(withJSONObject: [
            "session_id": session.rawValue,
            "transcript_path": "/tmp/\(session.rawValue).jsonl",
            "cwd": root.path,
            "hook_event_name": "PermissionRequest",
            "prompt_id": "prompt-1",
            "permission_mode": "default",
            "tool_name": "Bash",
            "tool_input": ["command": "git status --short", "description": "status"],
        ], options: [.sortedKeys])
        let request = ClaudePermissionIngress.Request(
            requestID: requestID,
            envelope: StatusIngressMessage(terminalID: id, source: .claudeCode, payload: payload))
        // Even a constructed stream is not eligible until its initial update
        // establishes the live watch. Use a new helper for the successful attempt.
        let openingHelper = try connect(permissionSocket)
        defer { close(openingHelper) }
        try writeFrame(ClaudePermissionIngress.Request(requestID: UUID(), envelope: request.envelope), to: openingHelper)
        #expect(try readFrame(openingHelper, until: .now + .seconds(1)).kind == .unavailable)
        try #require(watch.activate())
        try writeFrame(request, to: helper)
        let ack = try readFrame(helper, until: .now + .seconds(1))
        #expect(ack.kind == ClaudePermissionIngress.Reply.Kind.accepted)
        let shown = try #require(try await nextValue(requests))
        #expect(shown.id == requestID)
        #expect(shown.toolName == "Bash")
        #expect(shown.summary == "git status --short")

        // Attach and input never wait for the human decision.
        _ = try await local.attach(id)
        try await local.sendInput(Array("\n".utf8), to: id)

        try await local.answerClaudePermission(
            requestID, decision: ClaudePermissionDecision.allow,
            watch: watch)
        let verdict = try readFrame(helper, until: .now + .seconds(1))
        #expect(verdict.kind == ClaudePermissionIngress.Reply.Kind.allow)
        #expect(try await nextValue(requests) == nil)
        await #expect(throws: TerminalHostError.self) {
            try await local.answerClaudePermission(requestID, decision: .deny, watch: watch)
        }
        #expect(await claudeState(local) == ClaudeCodeSessionState.running)

        func permissionPayload(_ promptID: String, _ tool: String,
                               _ input: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "session_id": session.rawValue,
                "transcript_path": "/tmp/\(session.rawValue).jsonl",
                "cwd": root.path,
                "hook_event_name": "PermissionRequest",
                "prompt_id": promptID, "permission_mode": "default",
                "tool_name": tool, "tool_input": input,
            ], options: [.sortedKeys])
        }
        func startPermission(_ promptID: String, _ tool: String,
                             _ input: [String: Any]) throws -> (Int32, UUID) {
            let fd = try connect(permissionSocket)
            let requestID = UUID()
            try writeFrame(ClaudePermissionIngress.Request(
                requestID: requestID,
                envelope: StatusIngressMessage(terminalID: id, source: .claudeCode,
                    payload: try permissionPayload(promptID, tool, input))), to: fd)
            return (fd, requestID)
        }

        // No live eligible viewer: no ACK and no status transition.
        await local.removePermissionWatcher(watch)
        try sendStatus("UserPromptSubmit", ["prompt": "No viewer", "prompt_id": "prompt-2"])
        let (withoutViewer, _) = try startPermission(
            "prompt-2", "Bash", ["command": "pwd"])
        let rejected = try readFrame(withoutViewer, until: .now + .milliseconds(500))
        #expect(rejected.kind != ClaudePermissionIngress.Reply.Kind.accepted)
        close(withoutViewer)
        #expect(await claudeState(local) == ClaudeCodeSessionState.running)

        // Re-watch after loss, then lose the exact watch before answering.
        let lostWatch = ClaudePermissionWatch(terminal: id, attachment: attachment.id)
        let lostRequests = await local.watchClaudePermission(lostWatch)
        #expect(try await nextValue(lostRequests) == nil)
        try #require(lostWatch.activate())
        try sendStatus("UserPromptSubmit", ["prompt": "Lost watch", "prompt_id": "prompt-3"])
        let (lostWatchHelper, lostWatchRequest) = try startPermission(
            "prompt-3", "Read", ["file_path": "/tmp/lost.txt"])
        defer { close(lostWatchHelper) }
        #expect(try readFrame(lostWatchHelper, until: .now + .seconds(1)).kind
                == ClaudePermissionIngress.Reply.Kind.accepted)
        #expect(try await nextValue(lostRequests)?.id == lostWatchRequest)
        let replacement = ClaudePermissionWatch(terminal: id, attachment: attachment.id)
        let replacementRequests = await local.watchClaudePermission(replacement)
        #expect(try await nextValue(replacementRequests) == nil, "Do not replay into a later watch")
        try #require(replacement.activate())
        await #expect(throws: TerminalHostError.self) {
            try await local.answerClaudePermission(lostWatchRequest, decision: .allow, watch: replacement)
        }
        // The RPC token is invalidated synchronously; Local cleanup may not have executed yet.
        lostWatch.cancel()
        await #expect(throws: TerminalHostError.self) {
            try await local.answerClaudePermission(lostWatchRequest, decision: .allow, watch: lostWatch)
        }
        await local.removePermissionWatcher(lostWatch)
        #expect(try readFrame(lostWatchHelper, until: .now + .seconds(1)).kind
                == ClaudePermissionIngress.Reply.Kind.unavailable)
        #expect(await claudeState(local) == ClaudeCodeSessionState.needsConfirmation)
        #expect(await local.sessions().first?.activity?.status.lastTurnResult == nil)

        // Helper EOF before a verdict cancels the pending question but leaves the
        // genuine TUI confirmation intact.
        try sendStatus("UserPromptSubmit", ["prompt": "Helper exit", "prompt_id": "prompt-4"])
        let (eofHelper, eofRequest) = try startPermission(
            "prompt-4", "Read", ["file_path": "/tmp/eof.txt"])
        #expect(try readFrame(eofHelper, until: .now + .seconds(1)).kind
                == ClaudePermissionIngress.Reply.Kind.accepted)
        #expect(try await nextValue(replacementRequests)?.id == eofRequest)
        close(eofHelper)
        #expect(try await nextValue(replacementRequests) == nil)
        #expect(await claudeState(local) == ClaudeCodeSessionState.needsConfirmation)
    }

    @Test func actualHelperUsesTheLiveHostSeamWithoutStatusOrderingSleeps() async throws {
        let root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("MH-claude-permission-helper-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude")
        try Data("#!/bin/sh\nwhile IFS= read -r line; do :; done\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let hook = repo.appendingPathComponent(".build/debug/muxhaven-hook")
        let helperExecutable = hook
        try #require(FileManager.default.isExecutableFile(atPath: hook.path))
        let identity = try #require(ClaudePermissionIngress.localHostIdentity())

        let environment = ["HOME": root.path, "PATH": root.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                           "TERM": "xterm-256color"]
        let local = LocalTerminalHost(configuration: HostConfiguration(
            hookExecutable: hook, runtimeBase: URL(fileURLWithPath: "/private/tmp")),
            monitorSession: .shared, environment: environment)
        let id = TerminalSessionID()
        var spec = TerminalLaunchSpec(executable: "/bin/sh", environment: environment,
                                      workingDirectory: root.path, title: "Claude", harness: .claudeCode)
        spec.startup = HarnessStartup(harness: .claudeCode)
        _ = try await local.create(spec, id: id)
        defer { Task { await local.shutdown() } }
        let statusSocket = try #require(await local.statusIngressSocketForTesting())

        func payload(_ event: String, _ extra: [String: Any]) throws -> Data {
            var object: [String: Any] = [
                "session_id": session.rawValue,
                "transcript_path": "/tmp/\(session.rawValue).jsonl",
                "cwd": root.path, "hook_event_name": event,
            ]
            for (key, value) in extra { object[key] = value }
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        func sendStatus(_ event: String, _ extra: [String: Any]) throws {
            try StatusIngressClient.send(StatusIngressMessage(
                terminalID: id, source: .claudeCode, payload: try payload(event, extra)),
                to: statusSocket, timeout: .milliseconds(500))
        }
        let attachment = try await local.attach(id)
        let watch = ClaudePermissionWatch(terminal: id, attachment: attachment.id)
        let requests = await local.watchClaudePermission(watch)
        #expect(try await nextValue(requests) == nil)
        try #require(watch.activate())

        // Status goes first through its own socket, but the permission frame is
        // deliberately not delayed in this test.
        try sendStatus("SessionStart", ["source": "startup"])
        try sendStatus("UserPromptSubmit", ["prompt": "Do work", "prompt_id": "prompt-1"])

        let child = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        child.executableURL = helperExecutable
        child.arguments = ["claude-permission"]
        child.environment = [
            MuxHavenEnvironment.terminalID: id.rawValue.uuidString,
            MuxHavenEnvironment.statusSocket: statusSocket.path,
            MuxHavenEnvironment.terminalRuntime: statusSocket.deletingLastPathComponent().path,
            MuxHavenEnvironment.hook: hook.path,
            ClaudePermissionIngress.hostIdentityEnvironmentKey: identity,
        ]
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = stderr
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let permissionPayload = try payload("PermissionRequest", [
            "prompt_id": "prompt-1", "permission_mode": "default",
            "tool_name": "Bash",
            "tool_input": ["command": "git status --short", "description": "status"],
        ])
        try stdin.fileHandleForWriting.write(contentsOf: permissionPayload)
        try stdin.fileHandleForWriting.close()

        let shown = try #require(try await nextValue(requests))
        try await local.answerClaudePermission(
            shown.id, decision: ClaudePermissionDecision.allow,
            watch: watch)
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let error = stderr.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        #expect(child.terminationStatus == 0)
        #expect(error.isEmpty)
        let object = try #require(JSONSerialization.jsonObject(with: output) as? [String: Any])
        let hookSpecific = try #require(object["hookSpecificOutput"] as? [String: Any])
        #expect(hookSpecific["hookEventName"] as? String == "PermissionRequest")
        #expect((hookSpecific["decision"] as? [String: String]) == ["behavior": "allow"])
        #expect(await claudeState(local) == ClaudeCodeSessionState.running)
    }

    private func claudeState(_ host: LocalTerminalHost) async -> ClaudeCodeSessionState? {
        await host.ownedSessionSnapshots().first?.claudeCodeSession?.state
    }

    @Test func rpcWatchAndAnswerUseTheExistingAttachmentAndFirstVerdictWins() async throws {
        let root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("MH-claude-permission-rpc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDirectory = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let claude = root.appendingPathComponent("claude")
        try Data("#!/bin/sh\nwhile IFS= read -r line; do :; done\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let hook = repo.appendingPathComponent(".build/debug/muxhaven-hook")
        try #require(FileManager.default.isExecutableFile(atPath: hook.path))

        let environment = ["HOME": root.path, "PATH": root.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                           "TERM": "xterm-256color"]
        let local = LocalTerminalHost(configuration: HostConfiguration(
            hookExecutable: hook, runtimeBase: URL(fileURLWithPath: "/private/tmp")),
            monitorSession: .shared, environment: environment)
        let host = try PersistentTerminalHost(
            local: local, store: SessionStore(directory: storeDirectory))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString,
                                         base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths,
                                   permissionPeerVerifier: { _ in true })
        try server.start()
        let client = RemoteTerminalHost(paths: paths)
        var spec = TerminalLaunchSpec(
            executable: "/bin/sh", environment: environment,
            workingDirectory: root.path, title: "Claude", harness: .claudeCode)
        spec.startup = HarnessStartup(harness: .claudeCode)
        let terminal = try await client.create(spec)
        defer { Task { await local.shutdown() } }
        let connection = TerminalConnection(host: client, terminalID: terminal.id, onUpdate: { _ in })
        defer { connection.close() }

        let runtime = try #require(await local.statusIngressSocketForTesting())
        func sendStatus(_ event: String, _ extra: [String: Any]) throws {
            var object: [String: Any] = [
                "session_id": session.rawValue,
                "transcript_path": "/tmp/\(session.rawValue).jsonl",
                "cwd": root.path,
                "hook_event_name": event,
            ]
            for (key, value) in extra { object[key] = value }
            let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try StatusIngressClient.send(StatusIngressMessage(
                terminalID: terminal.id, source: .claudeCode, payload: payload),
                to: runtime, timeout: .milliseconds(500))
        }
        try sendStatus("SessionStart", ["source": "startup"])
        try sendStatus("UserPromptSubmit", ["prompt": "Do work", "prompt_id": "prompt-1"])
        let deadline = ContinuousClock.now + .seconds(2)
        while await claudeState(local) != ClaudeCodeSessionState.running,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await claudeState(local) == ClaudeCodeSessionState.running)

        let requests = await connection.claudePermissionRequests()
        #expect(try await nextValue(requests) == nil, "Wait for the synchronized RPC watch")
        let unrelated = try await client.create(TerminalLaunchSpec(
            executable: "/bin/sh", environment: environment, workingDirectory: root.path,
            title: "Unrelated", harness: .shell))
        let unrelatedAttachment = try await client.attach(unrelated.id)
        try await client.takeControl(unrelated.id)

        let helper = try connect(ClaudePermissionIngress.socketURL(statusSocketURL: runtime))
        defer { close(helper) }
        let requestID = UUID()
        let payload = try JSONSerialization.data(withJSONObject: [
            "session_id": session.rawValue,
            "transcript_path": "/tmp/\(session.rawValue).jsonl",
            "cwd": root.path,
            "hook_event_name": "PermissionRequest",
            "prompt_id": "prompt-1",
            "permission_mode": "default",
            "tool_name": "Read",
            "tool_input": ["file_path": "/tmp/example.txt"],
        ], options: [.sortedKeys])
        try writeFrame(ClaudePermissionIngress.Request(
            requestID: requestID,
            envelope: StatusIngressMessage(terminalID: terminal.id, source: .claudeCode,
                                            payload: payload)), to: helper)
        #expect(try readFrame(helper, until: .now + .seconds(2)).kind
                == ClaudePermissionIngress.Reply.Kind.accepted)
        let shown = try #require(try await nextValue(requests))
        #expect(shown.id == requestID)
        #expect(shown.summary == "/tmp/example.txt")

        // A second answer attempt after the first must fail; the helper only sees one verdict.
        await connection.answerClaudePermission(requestID, decision: ClaudePermissionDecision.allow)
        #expect(try readFrame(helper, until: .now + .seconds(2)).kind
                == ClaudePermissionIngress.Reply.Kind.allow)
        #expect(try await nextValue(requests) == nil)
        #expect(await local.ownedSessionSnapshots().first(where: { $0.id == terminal.id })?.claudeCodeSession?.state == .running)

        await client.detach(unrelatedAttachment.id)
        #expect(await server.stopAndJoinForTesting())
        await client.disconnect()
        await host.shutdown()
    }

    // MARK: - Framing

    private func connect(_ url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd); throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { let code = errno; close(fd); throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return fd
    }

    private func writeFrame(_ request: ClaudePermissionIngress.Request, to fd: Int32) throws {
        var bytes = try JSONEncoder().encode(request)
        bytes.append(0x0A)
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                guard sent > 0 else { throw POSIXError(.EIO) }
                offset += sent
            }
        }
        // Keep the write side open while waiting for the human decision.
    }

    private func readFrame(_ fd: Int32, until deadline: ContinuousClock.Instant) throws
        -> ClaudePermissionIngress.Reply {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 512)
        while ContinuousClock.now < deadline {
            while let newline = buffer.firstIndex(of: 0x0A) {
                return try JSONDecoder().decode(ClaudePermissionIngress.Reply.self,
                                                from: Data(buffer[..<newline]))
            }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = Int32(max(1, remaining.seconds * 1_000 + remaining.attoseconds / 1_000_000_000_000_000))
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds)
            if ready <= 0 { break }
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 { break }
            buffer.append(contentsOf: chunk.prefix(count))
        }
        throw POSIXError(.ETIMEDOUT)
    }
}

func nextValue<T: Sendable>(_ stream: AsyncStream<T>) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            for await value in stream { return value }
            throw POSIXError(.EPIPE)
        }
        group.addTask {
            try await Task.sleep(for: .seconds(3))
            throw POSIXError(.ETIMEDOUT)
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
#endif
