import Dispatch
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

struct TerminalStatusHandoffTests {
    private final class Lifetime: Sendable {}
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Data] = []
        func append(_ value: Data) { lock.withLock { values.append(value) } }
        var messages: [Data] { lock.withLock { values } }
    }

    @Test(arguments: [16, 4_096, 8_192])
    func retainedIngressIsBoundedOrderedAndOverflowCannotResume(size: Int) {
        let queue = DispatchQueue(label: "bounded-mailbox"), routes = TerminalIngressRoutes()
        let id = TerminalSessionID(), inbox = Inbox(), losses = Counter()
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        let mailbox = routes.insert(id, queue: queue, receive: { inbox.append($0.payload) }, lost: { _ = losses.next() })
        for index in 0..<10_000 {
            var data = Data(repeating: 0, count: size)
            data[0] = UInt8(index % 256)
            routes.receive(StatusIngressMessage(terminalID: id, source: .claudeCode, payload: data))
        }
        let expectedCount = size == 8_192 ? 8 : 16
        #expect(mailbox.retained.messages == expectedCount)
        #expect(mailbox.retained.bytes == expectedCount * size)
        gate.signal()
        queue.sync {}
        #expect(inbox.messages.map { $0[0] } == Array(0..<UInt8(expectedCount)))
        #expect(losses.count == 1)
        #expect(mailbox.retained.messages == 0)
        #expect(mailbox.retained.bytes == 0)
        routes.receive(StatusIngressMessage(terminalID: id, source: .claudeCode, payload: Data([99])))
        queue.sync {}
        #expect(inbox.messages.count == expectedCount)
        #expect(losses.count == 1)
        routes.removeAll()
    }

    @Test func removingRouteReleasesClosuresAndPendingMessagesWithoutRunningQueue() {
        let queue = DispatchQueue(label: "removed-mailbox"), routes = TerminalIngressRoutes()
        let id = TerminalSessionID(), inbox = Inbox(), losses = Counter()
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        weak var released: Lifetime?
        do {
            let lifetime = Lifetime()
            released = lifetime
            routes.insert(id, queue: queue, receive: { [lifetime] in _ = lifetime; inbox.append($0.payload) }, lost: { _ = losses.next() })
        }
        for _ in 0..<1_000 { routes.receive(StatusIngressMessage(terminalID: id, source: .claudeCode, payload: Data([1]))) }
        routes.remove(id)
        #expect(released == nil)
        gate.signal()
        queue.sync {}
        #expect(inbox.messages.isEmpty)
        #expect(losses.count == 0)
    }

    @Test func monitorWaitsForApplicationAndCancellationReleasesBlockedDelivery() async throws {
        let queue = DispatchQueue(label: "monitor-backpressure")
        let consumed = Counter()
        var lifetime: Lifetime? = Lifetime()
        weak let releasedStream = lifetime
        let gate = DispatchSemaphore(value: 0)
        var router: TerminalStatusRouter? = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
            monitorSignals: { [owned = lifetime!] _ in
                AsyncStream(unfolding: {
                    _ = owned
                    guard consumed.next() <= 10_000 else { return nil }
                    return ParsedSignal(.attention("ordered"))
                })
            }, onChange: {})
        lifetime = nil
        queue.async { [weak router] in
            router?.receive(.start(.opencode, port: 12105), at: Date())
            gate.wait()
        }
        defer { gate.signal() }
        let deadline = ContinuousClock.now + TestDeadline.progress
        while consumed.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(consumed.count > 0)
        // The queue remains blocked throughout sustained production, not just one callback turn.
        try await Task.sleep(for: .milliseconds(100))
        #expect(consumed.count == 1)
        weak let released = router
        router = nil
        #expect(released == nil)
        let releaseDeadline = ContinuousClock.now + TestDeadline.progress
        while releasedStream != nil, ContinuousClock.now < releaseDeadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(releasedStream == nil)
    }

    #if canImport(Darwin)
    @Test(.timeLimit(.minutes(1)), arguments: [0.0, 0.012])
    func realIngressOverflowOnBlockedTerminalQueueExplicitlyLosesMonitoring(deliveryDelay: TimeInterval) async throws {
        let base = try PrivateRuntimeDirectory.prepare(at: URL(fileURLWithPath: "/tmp/h4-" + UUID().uuidString.prefix(8)))
        defer { try? FileManager.default.removeItem(at: base) }
        let routes = TerminalIngressRoutes(), received = Counter()
        let server = StatusIngressServer(socketURL: base.appendingPathComponent("s")) { message in
            routes.receive(message)
            if deliveryDelay > 0 { Thread.sleep(forTimeInterval: deliveryDelay) }
            _ = received.next()
        }
        try server.start()
        defer { server.stop() }
        let queue = DispatchQueue(label: "actual-terminal-ingress")
        let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = TerminalSessionID()
        let state = try queue.sync {
            try HostedTerminal.State(spec: TerminalLaunchSpec(executable: "/bin/sleep", arguments: ["30"],
                environment: [:], workingDirectory: base.path, title: "Bounded ingress", harness: .shell),
                queue: queue, changes: changes, id: id, routes: routes, monitorSession: RouterEventProtocol.session)
        }
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        defer { gate.signal(); queue.sync { state.finish() } }
        let start = try JSONEncoder().encode(ShellIntegrationEvent.start(.claudeCode, port: nil))
        let replacement = try JSONEncoder().encode(ShellIntegrationEvent.start(.codexCLI, port: nil))
        for index in 0..<256 {
            // Bound each handoff without imposing an unrelated batch throughput limit.
            let deadline = ContinuousClock.now + .seconds(2)
            let message = StatusIngressMessage(terminalID: id, source: index == 0 || index == 255 ? .shellIntegration : .claudeCode,
                payload: index == 0 ? start : index == 255 ? replacement : ClaudeCodeFixtures.userSubmittedWork)
            try StatusIngressClient.send(message, to: base.appendingPathComponent("s"), timeout: .milliseconds(250))
            // Exercise the terminal handoff, not listen(16)'s independent connection backlog.
            while received.count < index + 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            try #require(received.count == index + 1)
        }
        #expect(received.count == 256)
        gate.signal()
        queue.sync {
            #expect(state.session.activity?.harness == .claudeCode)
            #expect(state.session.activity?.status.monitoring == .lost)
            #expect(state.session.activity?.status.agent == .disconnected)
            #expect(state.session.activity?.ended == false)
            state.finish()
        }
        routes.removeAll()
    }
    #endif
}
