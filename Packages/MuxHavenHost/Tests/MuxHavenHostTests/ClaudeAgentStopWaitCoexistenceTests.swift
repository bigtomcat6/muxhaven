#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

/// Regression coverage for the merge of #113 agent orchestration and #114 local
/// agent messaging.
///
/// One real managed-Claude main must be able to serve a peer-message Stop
/// continuation while an agent `wait` is genuinely outstanding. The fixture
/// therefore launches the orchestration main through `local.create`'s scoped
/// `claudeOrchestration` seam, binds that same terminal to one HarnessSessionID,
/// queues a peer message on the production FIFO, and delivers the Stop to the
/// main's own permission endpoint. No second Claude terminal stands in for the
/// main.
///
/// The wait's claimed child event is deliberately left unacknowledged across
/// later Stops so a Stop cannot cross-ack it, and the peer queue must deliver
/// each item exactly once. Each Stop is paired with the matching prompt
/// submission. After two delivered prompts the first Stop is replayed while the
/// original wait claim is still outstanding; that delayed replay must not take
/// the item queued for a newer turn.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ClaudeAgentStopWaitCoexistenceTests {
    @Test func sameClaudeMainDeliversStopWhileBackgroundWaitIsOutstanding() async throws {
        // The Host derives every Unix-socket path from this base. Keep the
        // scratch root short enough for `sun_path` on macOS.
        let base = try PrivateRuntimeDirectory.prepare(
            at: URL(fileURLWithPath: "/private/tmp")
                .appendingPathComponent("csw-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: base) }
        let work = base.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        // Process-boundary fixture: the dedicated Claude launch resolves this
        // script from PATH and then stays alive reading its stdin.
        let fakeClaude = work.appendingPathComponent("claude")
        try Data("#!/bin/sh\nwhile IFS= read -r line; do :; done\n".utf8).write(to: fakeClaude)
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: fakeClaude.path)

        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let hook = repo.appendingPathComponent(".build/debug/muxhaven-hook")
        try #require(FileManager.default.isExecutableFile(atPath: hook.path))

        let environment = [
            "HOME": work.path,
            "PATH": work.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "xterm-256color",
        ]
        let local = LocalTerminalHost(
            configuration: HostConfiguration(hookExecutable: hook, agentMessaging: true,
                                             runtimeBase: base),
            monitorSession: .shared, environment: environment)
        let catalogue = base.appendingPathComponent("catalogue")
        try FileManager.default.createDirectory(at: catalogue, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let store = try SessionStore(directory: catalogue, managed: true)

        // The orchestration fixture replaces only the process launch for the
        // main; the returned session is still the real LocalTerminalHost PTY
        // with the launch-scoped messaging credential and scoped orchestration
        // environment. Children are a fake boundary because this test only
        // needs one owned member to produce the wait event.
        let mainCredential = LockedValue<String>()
        let waitEntered = AgentNowSignal()
        let host = try PersistentTerminalHost(
            local: local, store: store,
            agentLaunchAdapter: { spec, id, orchestration in
                if let orchestration {
                    mainCredential.set(orchestration.credential)
                    return try await local.create(spec, id: id, claudeOrchestration: orchestration)
                }
                return TerminalSession(id: id, title: "Agent child",
                                       workingDirectory: spec.workingDirectory,
                                       harness: spec.harness, process: .running)
            },
            agentControlPerformer: { _, _, _, _ in },
            agentSocketURL: base.appendingPathComponent("agent.sock"),
            agentCredentialGenerator: { "wait-coexistence-" + UUID().uuidString },
            agentNow: { waitEntered.signal(); return Date() })

        do {
            let main = try await host.createAgentMain(
                AgentMainLaunchRequest(workingDirectory: work.path,
                                       firstPrompt: "Wait for the child"),
                operationID: UUID())
            let mainID = try #require(main.recordID)
            let orchestrationCredential = try #require(mainCredential.value)
            let mainToken = try #require(await local.agentMessagingToken(for: main.id))
            #expect(await local.liveSession(main.id) != nil,
                    "The orchestration main must be the real scoped LocalTerminalHost launch")
            #expect(try store.agentMember(recordID: mainID)?.role == .main)
            #expect(try store.agentMember(recordID: mainID)?.parentID == nil)
            #expect(try store.record(id: mainID)?.terminal.id == main.id,
                    "The orchestration main record and the scoped PTY are the same terminal")
            #expect(mainToken != orchestrationCredential,
                    "The Stop launch credential and the orchestration credential are distinct")

            let spawned = try await host.agentCommand(
                .spawn(directory: work.path, task: "Inspect the fixture"),
                credential: orchestrationCredential, operationID: UUID())
            guard case .spawned(let childID) = spawned else {
                Issue.record("Expected a spawned child, got \(spawned)")
                await host.shutdown()
                return
            }
            #expect(try store.agentEvents(mainID: mainID).isEmpty,
                    "Spawning alone must not create an orchestration event")

            // The sender is an ordinary shell terminal in the same Host and
            // the same real catalogue as the orchestration main.
            let sender = try await host.create(.init(
                executable: "/bin/sh", arguments: ["-c", "exec /bin/sleep 30"],
                environment: ["ENV": "", "BASH_ENV": ""],
                workingDirectory: work.path, title: "Sender", harness: .shell))

            let statusSocket = try #require(await local.statusIngressSocketForTesting())
            let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
            let senderToken = try #require(await local.agentMessagingToken(for: sender.id))
            let senderIdentity = AgentMessagingIdentity.terminal(
                id: sender.id.rawValue.uuidString, credential: senderToken)
            let mainShortID = AgentMessagingTarget.shortID(for: main.id.rawValue.uuidString)
            let messagingSocket = try #require(await local.agentMessagingSocketForTesting())
            let session = HarnessSessionID("00000000-0000-4000-8000-0000000000a1")

            func payload(_ event: String, _ extra: [String: Any] = [:]) throws -> Data {
                var object: [String: Any] = [
                    "session_id": session.rawValue,
                    "transcript_path": work.appendingPathComponent("\(session.rawValue).jsonl").path,
                    "cwd": work.path,
                    "hook_event_name": event,
                ]
                for (key, value) in extra { object[key] = value }
                return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            }
            func sendStatus(_ event: String, _ extra: [String: Any] = [:]) throws {
                try StatusIngressClient.send(StatusIngressMessage(
                    terminalID: main.id, source: .claudeCode,
                    payload: try payload(event, extra)),
                    to: statusSocket, timeout: .milliseconds(500))
            }
            func mainQueues() async -> Bool {
                let response = await local.agentMessagingRespond(
                    to: .init(identity: senderIdentity, operation: .list))
                return response.sessions?.first {
                    $0.terminalID == main.id.rawValue.uuidString
                }?.availability == .queues
            }
            func sendPeer(_ message: String) throws -> AgentMessagingReceipt {
                let response = try AgentMessagingClient.send(.init(
                    identity: senderIdentity,
                    operation: .send(target: mainShortID, message: message)),
                    to: messagingSocket, timeout: .seconds(2))
                return try #require(response.receipt)
            }
            func stop(promptID: String) throws -> ClaudePermissionIngress.Reply {
                let fd = try connect(permissionSocket)
                defer { close(fd) }
                let request = ClaudePermissionIngress.Request(
                    requestID: UUID(),
                    envelope: StatusIngressMessage(
                        terminalID: main.id, source: .claudeCode,
                        payload: try payload("Stop", [
                            "stop_hook_active": false,
                            "prompt_id": promptID,
                            "background_tasks": [],
                            "session_crons": [],
                        ])),
                    launchCredential: mainToken)
                try writeFrame(request, to: fd)
                // One read can legally contain the ACK and the final reply, so
                // keep the buffer across frames instead of dropping the second.
                var buffer = Data()
                while true {
                    let reply = try readFrame(fd, buffer: &buffer, until: .now + .seconds(5))
                    if reply.kind != .accepted { return reply }
                }
            }

            try sendStatus("SessionStart", ["source": "startup"])
            try sendStatus("UserPromptSubmit", ["prompt": "Do work", "prompt_id": "p1"])
            try await eventually { await mainQueues() }
            #expect(await local.surfaceSession(main.id)?.activity?.status.boundSession == session,
                    "The same main must be the verified session that owns the peer queue")

            // The wait is admitted with no child event available, so it remains
            // outstanding across the Stop that delivers the first peer message.
            // `agentNow` is touched by the wait loop before its first claim, so
            // the signal is a deterministic entry barrier rather than a sleep.
            let waitOperation = UUID()
            waitEntered.arm()
            let waitTask = Task {
                try await host.agentCommand(.wait(timeoutMilliseconds: 10_000),
                                            credential: orchestrationCredential,
                                            operationID: waitOperation)
            }
            defer { waitTask.cancel() }
            try await waitEntered.wait(until: .now + .seconds(5))
            #expect(try store.agentEvents(mainID: mainID).isEmpty,
                    "The wait must still be pending before the main Stop")

            #expect(try sendPeer("first peer message").outcome == .queued)
            let firstStop = try stop(promptID: "p1")
            #expect(firstStop.kind == .stop)
            #expect(firstStop.continuation?.reason.contains("first peer message") == true)
            #expect(firstStop.requestID != waitOperation,
                    "The Stop ACK and the wait claim must have independent identities")
            #expect(try store.agentEvents(mainID: mainID).isEmpty,
                    "A Stop continuation must not settle the pending agent wait")

            // A child event is published after the Stop. The wait must claim
            // exactly that event, not the peer message and not a duplicate.
            let child = try #require(try store.record(id: childID))
            var observed = child
            let observedAt = Date()
            observed.terminal.activity = HarnessActivity(
                harness: .opencode, capabilities: [],
                status: TerminalStatus(agent: .waitingForInput, monitoring: .live,
                                       since: observedAt, attentionSequence: 0))
            observed.terminal.lastActivityAt = observedAt
            try store.save(observed)

            let waitReply = try await waitTask.value
            guard case .event(let event) = waitReply, let claimID = event.claimID else {
                Issue.record("Expected the orchestration wait to receive one event, got \(waitReply)")
                await host.shutdown()
                return
            }
            #expect(event.kind == .waiting)
            #expect(event.childID == childID)
            #expect(event.detail == "Child is waiting for input")
            #expect(claimID == waitOperation)
            #expect(event.detail?.contains("peer message") != true,
                    "The orchestration event must not carry the peer message")
            #expect(try store.agentEvents(mainID: mainID)
                .filter { $0.event.kind == .waiting }.count == 1,
                    "The wait must neither duplicate nor drop the child event")

            // A second matched turn queues another peer message and delivers it
            // after the wait has claimed its event but before that event is
            // acknowledged. The Stop reply and the live event claim therefore
            // overlap and must stay independent.
            try sendStatus("UserPromptSubmit", ["prompt": "Continue after the first peer message",
                                                "prompt_id": "p2"])
            #expect(try sendPeer("second peer message").outcome == .queued)
            let secondStop = try stop(promptID: "p2")
            #expect(secondStop.kind == .stop)
            #expect(secondStop.continuation?.reason.contains("second peer message") == true)
            #expect(secondStop.continuation?.reason.contains("first peer message") == false)
            #expect(secondStop.requestID != waitOperation)
            #expect(secondStop.requestID != firstStop.requestID)

            // The second Stop must not have acknowledged or replaced the wait's
            // claim. The same operation identity still returns the same event.
            let retried = try await host.agentCommand(.wait(timeoutMilliseconds: 100),
                                                      credential: orchestrationCredential,
                                                      operationID: waitOperation)
            guard case .event(let retriedEvent) = retried else {
                Issue.record("Expected the exact claimed event on a duplicate wait, got \(retried)")
                await host.shutdown()
                return
            }
            #expect(retriedEvent.id == event.id)
            #expect(retriedEvent.claimID == waitOperation)
            let otherWait = try await host.agentCommand(.wait(timeoutMilliseconds: 100),
                                                        credential: orchestrationCredential,
                                                        operationID: UUID())
            #expect(otherWait == .timedOut,
                    "A different wait identity must not steal the existing claim")

            // After a third matched turn is queued, the first Stop is replayed
            // while the original wait claim is still outstanding. The
            // orchestration main retains delivered prompts for its live
            // session, so the delayed replay must not consume the third item.
            try sendStatus("UserPromptSubmit", ["prompt": "Continue after the second peer message",
                                                "prompt_id": "p3"])
            #expect(try sendPeer("third peer message").outcome == .queued)
            let replayedFirstStop = try stop(promptID: "p1")
            #expect(replayedFirstStop.kind == .unavailable,
                    "A delayed replay must not take the message queued for a newer turn")
            #expect(replayedFirstStop.continuation == nil)

            // A fresh prompt delivers the exact third item and leaves the wait
            // claim untouched.
            let thirdStop = try stop(promptID: "p3")
            #expect(thirdStop.kind == .stop)
            #expect(thirdStop.continuation?.reason.contains("third peer message") == true)
            #expect(thirdStop.continuation?.reason.contains("first peer message") == false)
            #expect(thirdStop.continuation?.reason.contains("second peer message") == false)
            #expect(thirdStop.requestID != waitOperation)
            #expect(thirdStop.requestID != firstStop.requestID)
            #expect(thirdStop.requestID != secondStop.requestID)
            let outstandingEvents = try store.agentEvents(mainID: mainID)
            #expect(outstandingEvents.count == 1)
            #expect(outstandingEvents.first?.event.id == event.id)
            #expect(outstandingEvents.first?.claimID == claimID)
            #expect(outstandingEvents.first?.acknowledgedAt == nil,
                    "No Stop may settle the outstanding orchestration wait")

            let ack = try await host.agentCommand(
                .acknowledgeEvent(eventID: event.id, claimID: claimID),
                credential: orchestrationCredential, operationID: UUID())
            #expect(ack == .accepted)
            // The ACK closes only the wait delivery. The wait's operation
            // identity is not a Stop identity, is never reused to redeliver the
            // acknowledged event, and a new identity cannot steal a claim.
            let duplicateAck = try await host.agentCommand(
                .acknowledgeEvent(eventID: event.id, claimID: claimID),
                credential: orchestrationCredential, operationID: UUID())
            #expect(duplicateAck == .accepted)
            let afterAck = try await host.agentCommand(.wait(timeoutMilliseconds: 100),
                                                       credential: orchestrationCredential,
                                                       operationID: waitOperation)
            #expect(afterAck == .timedOut, "The acknowledged claim is never redelivered")
            let afterAckNewIdentity = try await host.agentCommand(.wait(timeoutMilliseconds: 100),
                                                                  credential: orchestrationCredential,
                                                                  operationID: UUID())
            #expect(afterAckNewIdentity == .timedOut)

            // Every consumed Stop is one shot. Replays after ACK still cannot
            // consume anything or duplicate the wait event.
            #expect(try stop(promptID: "p1").kind == .unavailable)
            #expect(try stop(promptID: "p2").kind == .unavailable)
            #expect(try stop(promptID: "p3").kind == .unavailable)
            #expect(try store.agentEvents(mainID: mainID)
                .filter { $0.event.kind == .waiting }.count == 1,
                    "Replayed Stops must not drop or duplicate the wait event")

            await host.shutdown()
        } catch {
            await host.shutdown()
            throw error
        }
    }

    // MARK: - Socket helpers

    private func connect(_ socketPath: URL) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var noSignal: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                       socklen_t(MemoryLayout.size(ofValue: noSignal)))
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
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw POSIXError(.ETIMEDOUT)
    }
}

/// Minimal locked box for the credential captured inside the launch adapter.
private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    func set(_ value: Value) {
        lock.withLock { stored = value }
    }

    var value: Value? {
        lock.withLock { stored }
    }
}

/// One-shot async entry signal used by the injected `agentNow` clock. The wait
/// command touches the clock before its first event claim, so a signal proves
/// the background wait entered the Host loop without a timing sleep.
private final class AgentNowSignal: @unchecked Sendable {
    private let lock = NSLock()
    private let stream: AsyncStream<Void>
    private var continuation: AsyncStream<Void>.Continuation?
    private var armed = false

    init() {
        var captured: AsyncStream<Void>.Continuation?
        stream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { captured = $0 }
        continuation = captured
    }

    func arm() {
        lock.withLock { armed = true }
    }

    func signal() {
        let continuation = lock.withLock { armed ? self.continuation : nil }
        continuation?.yield()
    }

    func wait(until deadline: ContinuousClock.Instant) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in self.stream { return }
            }
            group.addTask {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining > .zero { try await Task.sleep(for: remaining) }
                throw POSIXError(.ETIMEDOUT)
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}
#endif
