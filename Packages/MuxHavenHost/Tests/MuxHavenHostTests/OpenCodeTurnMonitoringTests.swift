import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore
@testable import MuxHavenHost
import Testing

/// Complete synthetic v1 metadata and events, based on the isolated 1.18.35 experiment.
enum OpenCodeProtocolFixture {
    static let root = "ses-probe-root"
    static let child = "ses-probe-child"
    static let directory = "/synthetic/project"

    static func metadata(_ id: String, parent: String? = nil, directory: String = directory) -> Data {
        var value: [String: Any] = ["id": id, "slug": "synthetic", "projectID": "synthetic-project",
            "directory": directory, "title": "Synthetic", "version": "1.18.35",
            "time": ["created": 1, "updated": 2]]
        value["parentID"] = parent
        return try! JSONSerialization.data(withJSONObject: value)
    }

    static func prompt(_ id: String = root, message: String = "msg-user-a", created: Int = 1) -> Data {
        let value: [String: Any] = ["id": "evt-" + message, "type": "message.updated",
            "properties": ["sessionID": id, "info": ["id": message, "sessionID": id,
                "role": "user", "time": ["created": created], "agent": "build",
                "model": ["modelID": "synthetic", "providerID": "synthetic"]]]]
        return try! JSONSerialization.data(withJSONObject: value)
    }

    static func assistant(_ id: String = root, message: String = "msg-assistant-a",
                          parent: String = "msg-user-a", finish: String? = "stop",
                          completed: Bool = true) -> Data {
        var info: [String: Any] = ["id": message, "sessionID": id, "role": "assistant",
            "time": completed ? ["created": 2, "completed": 3] : ["created": 2],
            "parentID": parent, "modelID": "synthetic", "providerID": "synthetic", "mode": "build",
            "agent": "build", "path": ["cwd": "synthetic", "root": "synthetic"], "cost": 0,
            "tokens": ["input": 1, "output": 1, "reasoning": 0, "cache": ["read": 0, "write": 0]]]
        info["finish"] = finish
        return try! JSONSerialization.data(withJSONObject: ["id": "evt-" + message,
            "type": "message.updated", "properties": ["sessionID": id, "info": info]])
    }

    static func status(_ type: String, session: String = root) -> Data {
        try! JSONSerialization.data(withJSONObject: ["id": "evt-" + type, "type": "session.status",
            "properties": ["sessionID": session, "status": ["type": type]]])
    }
}

#if !canImport(FoundationNetworking)
/// Only HTTP transport is replaced; production parsing, streaming and turn handling run unchanged.
final class OpenCodeIdentityProtocol: URLProtocol, @unchecked Sendable {
    final class Script: @unchecked Sendable {
        let events: [Data]
        let metadata: [String: Data]
        let responseStatus: Int
        let holdMetadata: Bool
        let holdStream: Bool
        let reconnectEvents: [Data]?
        private let lock = NSLock()
        private var requested: [URL] = []
        private var pending: [OpenCodeIdentityProtocol] = []
        private var cancelled = 0
        init(events: [Data], metadata: [String: Data] = [:], status: Int = 200,
             holdMetadata: Bool = false, holdStream: Bool = false, reconnectEvents: [Data]? = nil) {
            self.events = events; self.metadata = metadata; responseStatus = status
            self.holdMetadata = holdMetadata; self.holdStream = holdStream
            self.reconnectEvents = reconnectEvents
        }
        var requests: [URL] { lock.withLock { requested } }
        var pendingCount: Int { lock.withLock { pending.count } }
        var cancelledCount: Int { lock.withLock { cancelled } }
        func start(_ transport: OpenCodeIdentityProtocol) {
            lock.withLock { requested.append(transport.request.url!) }
            if transport.request.url!.path == "/event" {
                let payloads = requests.filter { $0.path == "/event" }.count > 1 ? (reconnectEvents ?? events) : events
                transport.respond(status: 200, mime: "text/event-stream",
                    body: payloads.reduce(into: Data()) { $0 += Data("data: ".utf8) + $1 + Data("\n\n".utf8) },
                    finish: !holdStream)
            } else if holdMetadata {
                lock.withLock { pending.append(transport) }
            } else { respond(to: transport) }
        }
        func respond(to transport: OpenCodeIdentityProtocol) {
            let id = transport.request.url!.lastPathComponent
            transport.respond(status: responseStatus, mime: "application/json",
                body: metadata[id] ?? OpenCodeProtocolFixture.metadata(id), finish: true)
        }
        func release() {
            let values = lock.withLock { let result = pending; pending.removeAll(); return result }
            for value in values { respond(to: value) }
        }
        func stop(_ transport: OpenCodeIdentityProtocol) {
            lock.withLock {
                if transport.request.url?.path.hasPrefix("/session/") == true { cancelled += 1 }
                pending.removeAll { $0 === transport }
            }
        }
    }
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var nextPort = 23000
        private var scripts: [Int: Script] = [:]
        func add(_ script: Script) -> Int {
            lock.withLock { let port = nextPort; nextPort += 1; scripts[port] = script; return port }
        }
        func get(_ port: Int) -> Script? { lock.withLock { scripts[port] } }
    }
    private static let registry = Registry()
    private let lock = NSLock()
    private var cancelled = false
    static func session(_ script: Script) -> (Int, URLSession) {
        let port = registry.add(script), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OpenCodeIdentityProtocol.self]
        return (port, URLSession(configuration: configuration))
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.httpMethod == "GET", request.url?.host == "127.0.0.1",
              let port = request.url?.port, let script = Self.registry.get(port),
              request.url?.path == "/event" || request.url?.path.hasPrefix("/session/") == true else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        script.start(self)
    }
    func respond(status: Int, mime: String, body: Data, finish: Bool) {
        guard !lock.withLock({ cancelled }) else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        if finish { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {
        lock.withLock { cancelled = true }
        if let port = request.url?.port { Self.registry.get(port)?.stop(self) }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct OpenCodeTurnMonitoringTests {
    private typealias F = OpenCodeProtocolFixture

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + TestDeadline.progress
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
    private func run(_ script: OpenCodeIdentityProtocol.Script) async -> (TerminalStatus, [ParsedSignal]) {
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let monitor = OpenCodeMonitor(port: port, session: session, workingDirectory: F.directory)
        var tracker = TerminalStatusTracker(), signals: [ParsedSignal] = []
        for await signal in await monitor.signals() {
            if signal.signal == .monitoring(.lost) { break }
            tracker.apply(signal); signals.append(signal)
        }
        await monitor.stop(); session.invalidateAndCancel()
        return (tracker.current, signals)
    }

    @Test func childCompletionCannotReplaceBusyRootOrRecoveryIdentity() async {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.status("busy"),
            F.prompt(F.child, message: "msg-child"), F.status("busy", session: F.child),
            F.assistant(F.child, parent: "msg-child"), F.status("idle", session: F.child), F.status("busy")],
            metadata: [F.child: F.metadata(F.child, parent: F.root)])
        let (status, signals) = await run(script)
        #expect(status.boundSession == HarnessSessionID(F.root))
        #expect(status.agent == .working)
        #expect(!signals.contains { if case .bindSession(let id) = $0.signal { return id.rawValue == F.child }; return false })
        #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test func childSeenBeforeRootCannotAuthorizeBinding() async {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(F.child, message: "msg-child"),
            F.assistant(F.child, parent: "msg-child"), F.status("idle", session: F.child), F.prompt(), F.status("busy")],
            metadata: [F.child: F.metadata(F.child, parent: F.root)])
        let (status, signals) = await run(script)
        #expect(status.boundSession == HarnessSessionID(F.root))
        #expect(signals.filter { if case .bindSession = $0.signal { return true }; return false }.count == 1)
        #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test func previousPromptResultCannotCompleteAlreadyQueuedPrompt() async {
        let (status, signals) = await run(.init(events: [F.prompt(), F.status("busy"),
            F.prompt(message: "msg-user-b", created: 2), F.assistant(), F.status("busy")]))
        #expect(status.agent == .working)
        #expect(status.boundSession == HarnessSessionID(F.root))
        #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test func stopWithoutExplicitIdleIsNotConversationCompletion() async {
        let (status, signals) = await run(.init(events: [F.prompt(), F.status("busy"), F.assistant()]))
        #expect(status.agent == .working)
        #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test func matchingResultCompletesOnceAndLaterBusyIdleUpdatesOnlyActivity() async {
        let (status, signals) = await run(.init(events: [F.prompt(), F.status("busy"), F.assistant(),
            F.status("busy"), F.status("idle"), F.prompt(), F.assistant(), F.status("busy"), F.status("idle")]))
        #expect(status.agent == .idle)
        #expect(status.lastTurnResult?.status == .completed)
        #expect(signals.filter { $0.signal == .status(.executionSucceeded) }.count == 1)
        #expect(signals.filter { if case .bindSession = $0.signal { return true }; return false }.count == 1)
    }

    @Test func laterAssistantActivityInvalidatesEarlierSuccessCandidate() async {
        let (status, signals) = await run(.init(events: [F.prompt(), F.assistant(),
            F.assistant(message: "msg-assistant-b", finish: nil, completed: false), F.status("idle")]))
        #expect(status.agent != .completed)
        #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test func anotherVerifiedRootCanStartWorkAfterCompletion() async {
        let (status, _) = await run(.init(events: [F.prompt(), F.assistant(), F.status("idle"),
            F.prompt("ses-other-root", message: "msg-other", created: 4), F.status("busy", session: "ses-other-root")]))
        #expect(status.boundSession == HarnessSessionID("ses-other-root"))
        #expect(status.agent == .working)
    }

    @Test(arguments: [404, 500]) func failedIdentityLookupCannotBindOrComplete(http: Int) async {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle")], status: http)
        let (status, signals) = await run(script)
        #expect(status.boundSession == nil)
        #expect(!signals.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test(arguments: [Data("{}".utf8), F.metadata("ses-different"),
        Data(repeating: 120, count: 262_145)])
    func malformedMismatchedOrOversizeMetadataCannotAuthorizeBinding(body: Data) async {
        let (status, _) = await run(.init(events: [F.prompt(), F.assistant(), F.status("idle")], metadata: [F.root: body]))
        #expect(status.boundSession == nil)
        #expect(status.agent != .completed)
    }

    @Test func routerRejectsRawOpenCodeIngressThatBypassesIdentityChecks() {
        let queue = DispatchQueue(label: "opencode-unverified-ingress")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
            router.receive(.start(.opencode, port: 12101), at: Date())
            for payload in [F.prompt(), F.assistant(), F.status("idle")] {
                router.receive(payload, from: .openCode, at: Date())
            }
            #expect(router.activity?.status.boundSession == nil)
            #expect(router.activity?.status.agent != .completed)
            router.terminalEnded()
        }
    }

    @Test func launchDirectoryIsCheckedBeforePublishingBinding() async throws {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle")],
            metadata: [F.root: F.metadata(F.root, directory: "/synthetic/other-project")])
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let queue = DispatchQueue(label: "opencode-scope")
        let scoped = TerminalStatusRouter(queue: queue, session: session, onChange: {})
        queue.sync { scoped.receive(.openCodeStart(port: port,
            context: .init(workingDirectory: F.directory, home: "/synthetic/home")), at: Date()) }
        let deadline = ContinuousClock.now + .seconds(3)
        while queue.sync(execute: { scoped.activity?.status.monitoring != .lost }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.sync {
            #expect(scoped.activity?.status.boundSession == nil)
            #expect(scoped.openCodeLaunchContext?.workingDirectory == F.directory)
            scoped.terminalEnded()
        }
        // Teardown asynchronously joins monitor ownership; do not invalidate its session here.
    }

    @Test func delayedIdentityPreservesPromptResultIdleOrdering() async throws {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle")], holdMetadata: true)
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let monitor = OpenCodeMonitor(port: port, session: session, workingDirectory: F.directory)
        let stream = await monitor.signals()
        let reader = Task { () -> [ParsedSignal] in
            var values: [ParsedSignal] = []
            for await value in stream { if value.signal == .monitoring(.lost) { break }; values.append(value) }
            return values
        }
        try await waitUntil { script.pendingCount == 1 }
        script.release()
        let values = await reader.value
        await monitor.stop(); session.invalidateAndCancel()
        var tracker = TerminalStatusTracker()
        for value in values { tracker.apply(value) }
        #expect(tracker.current.boundSession == HarnessSessionID(F.root))
        #expect(tracker.current.agent == .completed)
        #expect(values.first?.signal == .monitoring(.live))
        #expect(values.last?.signal == .status(.executionSucceeded))
    }

    @Test func stopCancelsAndJoinsHungIdentityLookupWithoutPublishingItsResult() async throws {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle")], holdMetadata: true)
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let monitor = OpenCodeMonitor(port: port, session: session, workingDirectory: F.directory)
        let stream = await monitor.signals()
        let reader = Task { var values: [ParsedSignal] = []; for await value in stream { values.append(value) }; return values }
        try await waitUntil { script.pendingCount == 1 }
        await monitor.stop()
        try await waitUntil { script.cancelledCount == 1 }
        script.release()
        let values = await reader.value
        #expect(script.cancelledCount == 1)
        #expect(script.pendingCount == 0)
        #expect(values == [ParsedSignal(.monitoring(.live))])
        session.invalidateAndCancel()
    }

    @Test func hungMetadataHasBoundedLifetimeAndCannotComplete() async throws {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle")], holdMetadata: true)
        let (status, signals) = await run(script)
        try await waitUntil { script.cancelledCount == 1 && script.pendingCount == 0 }
        #expect(status.boundSession == nil)
        #expect(signals == [ParsedSignal(.monitoring(.live))])
        #expect(script.cancelledCount == 1)
        #expect(script.pendingCount == 0)
    }

    @Test func lookupFromOldHarnessGenerationCannotBindTheReplacement() async throws {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle")], holdMetadata: true)
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let queue = DispatchQueue(label: "opencode-delayed-generation")
        let router = TerminalStatusRouter(queue: queue, session: session, onChange: {})
        queue.sync { router.receive(.openCodeStart(port: port,
            context: .init(workingDirectory: F.directory, home: "/synthetic/home")), at: Date()) }
        try await waitUntil { script.pendingCount == 1 }
        queue.sync { router.receive(.start(.claudeCode, port: nil), at: Date()) }
        try await waitUntil { script.cancelledCount == 1 }
        script.release()
        queue.sync {
            #expect(router.activity?.harness == .claudeCode)
            #expect(router.activity?.status.boundSession == nil)
            #expect(router.activity?.status.agent == .idle)
            #expect(router.openCodeLaunchContext == nil)
            router.terminalEnded()
        }
    }

    @Test func missingLaunchScopeCannotAuthorizeRootIdentity() async {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant(), F.status("idle")])
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let monitor = OpenCodeMonitor(port: port, session: session)
        var values: [ParsedSignal] = []
        for await value in await monitor.signals() { if value.signal == .monitoring(.lost) { break }; values.append(value) }
        await monitor.stop(); session.invalidateAndCancel()
        #expect(!values.contains { if case .bindSession = $0.signal { return true }; return false })
        #expect(!values.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test(arguments: [true, false])
    func unsupportedLaterMessageInvalidatesPendingSuccess(assistant: Bool) async throws {
        var object = try #require(JSONSerialization.jsonObject(with: assistant
            ? F.assistant(message: "msg-later", finish: nil, completed: false)
            : F.prompt(message: "msg-user-b", created: 4)) as? [String: Any])
        var properties = try #require(object["properties"] as? [String: Any])
        var info = try #require(properties["info"] as? [String: Any])
        info["unsupportedField"] = true; properties["info"] = info; object["properties"] = properties
        let (_, values) = await run(.init(events: [F.prompt(), F.assistant(),
            try JSONSerialization.data(withJSONObject: object), F.status("idle")]))
        #expect(!values.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test func streamLossCannotCompleteAnOldCandidateAfterReconnect() async {
        let script = OpenCodeIdentityProtocol.Script(events: [F.prompt(), F.assistant()], reconnectEvents: [F.status("idle")])
        let (port, session) = OpenCodeIdentityProtocol.session(script)
        let monitor = OpenCodeMonitor(port: port, session: session, workingDirectory: F.directory)
        var values: [ParsedSignal] = [], losses = 0
        for await value in await monitor.signals() {
            values.append(value)
            if value.signal == .monitoring(.lost) { losses += 1; if losses == 2 { break } }
        }
        await monitor.stop(); session.invalidateAndCancel()
        #expect(losses == 2)
        #expect(!values.contains { $0.signal == .status(.executionSucceeded) })
    }

    @Test(arguments: [
        Data(#"{"id":"evt-unknown-error","type":"session.error","properties":{"sessionID":"ses-probe-root","error":{"name":"UnknownError","data":{"message":"synthetic"}}}}"#.utf8),
        Data(#"{"id":"evt-new-retry","type":"session.status","properties":{"sessionID":"ses-probe-root","status":{"type":"retry","attempt":1,"message":"synthetic","next":2,"unsupportedField":true}}}"#.utf8)
    ])
    func unsupportedKnownEventCannotPreservePendingSuccess(payload: Data) async {
        let (_, values) = await run(.init(events: [F.prompt(), F.assistant(), payload, F.status("idle")]))
        #expect(!values.contains { $0.signal == .status(.executionSucceeded) })
    }
}
#endif
