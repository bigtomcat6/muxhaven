#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

@Suite(.serialized)
struct ClaudeStopContinuationHostTests {
    @Test func acknowledgedStopReturnsOneTypedContinuation() throws {
        let runtime = try PrivateRuntimeDirectory.prepare(
            at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("cst-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: runtime) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let server = ClaudePermissionServer(socketURL: socket, admissionTimeout: .seconds(5))
        server.admit = { request, attempt, acknowledge in
            guard acknowledge() else { return }
            _ = server.commitStopContinuation(
                request.requestID,
                ClaudePermissionIngress.StopContinuation(reason: "queued peer message"),
                attempt: attempt)
        }
        try server.start(); defer { server.stop() }

        let payload = Data(#"{"hook_event_name":"Stop","stop_hook_active":false,"session_id":"x"}"#.utf8)
        let request = ClaudePermissionIngress.Request(
            requestID: UUID(),
            envelope: StatusIngressMessage(terminalID: TerminalSessionID(), source: .claudeCode,
                                           payload: payload))
        let identity = try #require(ClaudePermissionIngress.localHostIdentity())
        let continuation = ClaudePermissionIngressClient.stopContinuation(
            request, to: socket, expectedHostIdentity: identity,
            until: .now + .seconds(5), continuationTimeout: .seconds(5))
        #expect(continuation?.reason == "queued peer message")
        #expect(!server.commitStopContinuation(request.requestID,
                                               .init(reason: "replayed"), attempt: UUID()))
    }

    @Test func invalidContinuationIsNeverWritten() throws {
        let runtime = try PrivateRuntimeDirectory.prepare(
            at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("cst-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: runtime) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: runtime.appendingPathComponent("status.sock"))
        let server = ClaudePermissionServer(socketURL: socket, admissionTimeout: .seconds(5))
        try server.start(); defer { server.stop() }
        #expect(!server.commitStopContinuation(UUID(), .init(reason: "")))
    }

    @Test func stopContinuationRequiresTheCurrentLaunchCredentialAndSession() async throws {
        let sessionA = HarnessSessionID("00000000-0000-4000-8000-0000000000a1")
        let sessionB = HarnessSessionID("00000000-0000-4000-8000-0000000000b2")
        let base = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("cst-cred-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: base) }
        let work = base.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let claudeExecutable = work.appendingPathComponent("claude")
        try Data("#!/bin/sh\nwhile IFS= read -r line; do :; done\n".utf8)
            .write(to: claudeExecutable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: claudeExecutable.path)
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let hook = repo.appendingPathComponent(".build/debug/muxhaven-hook")
        try #require(FileManager.default.isExecutableFile(atPath: hook.path))

        let environment = ["HOME": work.path,
                           "PATH": work.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                           "TERM": "xterm-256color"]
        let local = LocalTerminalHost(configuration: HostConfiguration(
            hookExecutable: hook, agentMessaging: true, runtimeBase: base),
            monitorSession: .shared, environment: environment)
        defer { Task { await local.shutdown() } }
        var target = TerminalLaunchSpec(executable: "/bin/sh", environment: environment,
                                        workingDirectory: work.path, title: "Claude",
                                        harness: .claudeCode)
        target.startup = HarnessStartup(harness: .claudeCode)
        var stage = "createClaude"
        do {
            let claude = try await local.create(target)
            stage = "createSender"
            let sender = try await local.create(.init(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                environment: ["ENV": "", "BASH_ENV": ""],
                workingDirectory: work.path, title: "Sender", harness: .shell))
            stage = "testSeams"
            let statusSocket = try #require(await local.statusIngressSocketForTesting())
            let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
            let claudeToken = try #require(await local.agentMessagingToken(for: claude.id))
            let senderToken = try #require(await local.agentMessagingToken(for: sender.id))
            let senderIdentity = AgentMessagingIdentity.terminal(
                id: sender.id.rawValue.uuidString, credential: senderToken)

            func payload(_ session: HarnessSessionID, _ event: String,
                         _ extra: [String: Any] = [:]) throws -> Data {
                var object: [String: Any] = [
                    "session_id": session.rawValue,
                    "transcript_path": "/tmp/\(session.rawValue).jsonl",
                    "cwd": work.path,
                    "hook_event_name": event,
                ]
                for (key, value) in extra { object[key] = value }
                return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            }
            func sendStatus(_ session: HarnessSessionID, _ event: String,
                            _ extra: [String: Any] = [:]) throws {
                try StatusIngressClient.send(StatusIngressMessage(
                    terminalID: claude.id, source: .claudeCode,
                    payload: try payload(session, event, extra)),
                    to: statusSocket, timeout: .milliseconds(500))
            }
            func waitForQueueable() async throws {
                try await eventually {
                    let response = await local.agentMessagingRespond(
                        to: .init(identity: senderIdentity, operation: .list))
                    return response.sessions?.first {
                        $0.terminalID == claude.id.rawValue.uuidString
                    }?.availability == .queues
                }
            }
            @discardableResult
            func queue(_ message: String) async -> AgentMessagingResponse {
                await local.agentMessagingRespond(to: .init(
                    identity: senderIdentity,
                    operation: .send(target: AgentMessagingCatalogue.shortID(claude.id),
                                     message: message)))
            }
            func startStop(_ session: HarnessSessionID, promptID: String,
                           credential: String?) throws -> Int32 {
                let fd = try connect(permissionSocket)
                let stopPayload = try payload(session, "Stop", [
                    "stop_hook_active": false, "prompt_id": promptID,
                    "background_tasks": [], "session_crons": [],
                ])
                try writeFrame(ClaudePermissionIngress.Request(
                    requestID: UUID(),
                    envelope: StatusIngressMessage(terminalID: claude.id, source: .claudeCode,
                                                   payload: stopPayload),
                    launchCredential: credential), to: fd)
                return fd
            }
            func stop(_ session: HarnessSessionID, promptID: String,
                      credential: String?) throws -> ClaudePermissionIngress.Reply {
                let fd = try startStop(session, promptID: promptID, credential: credential)
                defer { close(fd) }
                // One read can legally contain the ACK and the final reply, so
                // keep the buffer across frames instead of dropping the second.
                var buffer = Data()
                while true {
                    let reply = try readFrame(fd, buffer: &buffer, until: .now + .seconds(2))
                    if reply.kind != .accepted { return reply }
                }
            }

            stage = "startStatus"
            try sendStatus(sessionA, "SessionStart", ["source": "startup"])
            try sendStatus(sessionA, "UserPromptSubmit", ["prompt": "Do work", "prompt_id": "p1"])
            stage = "waitQueueableA"
            try await waitForQueueable()
            stage = "queueFirst"
            #expect(await queue("first peer message").receipt?.outcome == .queued)

            // A missing or mismatched credential never ACKs and never dequeues.
            stage = "missingCredential"
            #expect(try stop(sessionA, promptID: "p1", credential: nil).kind == .unavailable)
            stage = "mismatchedCredential"
            #expect(try stop(sessionA, promptID: "p1", credential: senderToken).kind == .unavailable)
            stage = "stillQueued"
            let stillQueued = await queue("still queued")
            #expect(stillQueued.receipt?.outcome == .queued)

            // The current launch credential and current session deliver exactly one.
            stage = "deliver"
            let delivered = try stop(sessionA, promptID: "p1", credential: claudeToken)
            #expect(delivered.kind == .stop)
            #expect(delivered.continuation?.reason.contains("first peer message") == true)

            // Clear/resume moves the live session. A Stop for the previous session,
            // or for the new session before its own queue item, stays silent.
            stage = "clearResume"
            let publication = AsyncStream<Void>.makeStream()
            defer { publication.continuation.finish() }
            await local.setTerminalRefreshBarrierForTesting {
                for await _ in publication.stream {}
            }
            try sendStatus(sessionA, "SessionEnd", ["reason": "clear"])
            try sendStatus(sessionB, "SessionStart", ["source": "clear"])
            try sendStatus(sessionB, "UserPromptSubmit", ["prompt": "Next", "prompt_id": "p4"])
            try await eventually {
                await local.surfaceSession(claude.id)?.activity?.status.boundSession == sessionB
            }
            try #require(await local.sessions().first { $0.id == claude.id }?.activity?.status.boundSession == sessionA)
            stage = "oldSessionStop"
            #expect(try stop(sessionA, promptID: "p4", credential: claudeToken).kind == .unavailable)
            await local.setTerminalRefreshBarrierForTesting(nil)
            publication.continuation.finish()
            try await waitForQueueable()
            stage = "newSessionUnqueuedStop"
            #expect(try stop(sessionB, promptID: "p4", credential: claudeToken).kind == .unavailable)
            stage = "queueNewSession"
            #expect(await queue("new session message").receipt?.outcome == .queued)
            stage = "deliverNewSession"
            let next = try stop(sessionB, promptID: "p4", credential: claudeToken)
            #expect(next.kind == .stop)
            #expect(next.continuation?.reason.contains("new session message") == true)

            // One Stop is one shot: a replay cannot consume the next queued item.
            stage = "queueTwo"
            try sendStatus(sessionB, "UserPromptSubmit", ["prompt": "Next turn", "prompt_id": "p6"])
            try await waitForQueueable()
            #expect(await queue("one").receipt?.outcome == .queued)
            #expect(await queue("two").receipt?.outcome == .queued)
            stage = "oneShotFirst"
            let first = try stop(sessionB, promptID: "p6", credential: claudeToken)
            #expect(first.continuation?.reason.contains("\"one\"") == true)
            stage = "oneShotReplay"
            #expect(try stop(sessionB, promptID: "p6", credential: claudeToken).kind == .unavailable)
            stage = "oneShotSecond"
            try sendStatus(sessionB, "UserPromptSubmit", ["prompt": "Newer turn", "prompt_id": "p7"])
            try await waitForQueueable()
            #expect(try stop(sessionB, promptID: "p6", credential: claudeToken).kind == .unavailable)
            let second = try stop(sessionB, promptID: "p7", credential: claudeToken)
            #expect(second.continuation?.reason.contains("\"two\"") == true)
        } catch {
            Issue.record("stopContinuationRequiresTheCurrentLaunchCredentialAndSession stage=\(stage) error=\(error)")
            throw error
        }
    }

    private func connect(_ socketPath: URL) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(fd); throw POSIXError(.ECONNREFUSED) }
        return fd
    }

    private func writeFrame(_ request: ClaudePermissionIngress.Request, to fd: Int32) throws {
        var data = try JSONEncoder().encode(request)
        data.append(0x0A)
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else { throw POSIXError(.EIO) }
        }
    }

    private func readFrame(_ fd: Int32, buffer: inout Data,
                           until deadline: ContinuousClock.Instant)
        throws -> ClaudePermissionIngress.Reply {
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while ContinuousClock.now < deadline {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let frame = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                return try JSONDecoder().decode(ClaudePermissionIngress.Reply.self, from: frame)
            }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 50)
            if ready > 0 {
                let count = recv(fd, &chunk, chunk.count, 0)
                if count > 0 { buffer.append(contentsOf: chunk.prefix(count)) }
                else if count == 0 { break }
                else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { break }
            } else if ready < 0 && errno != EINTR { break }
        }
        throw POSIXError(.ETIMEDOUT)
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw POSIXError(.ETIMEDOUT)
    }
}
#endif
