import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore
@testable import MuxHavenHost
import Testing

// Every network request, including unexpected paths, is intercepted. No provider or local server.
final class RouterEventProtocol: URLProtocol {
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var loadedPorts: Set<Int> = []
        private var urls: [URL] = []
        private var stoppedPorts: Set<Int> = []
        func received(_ url: URL) { lock.withLock { urls.append(url) } }
        func loaded(_ port: Int) { _ = lock.withLock { loadedPorts.insert(port) } }
        func hasLoaded(_ port: Int) -> Bool { lock.withLock { loadedPorts.contains(port) } }
        func requests(_ port: Int) -> [URL] { lock.withLock { urls.filter { $0.port == port } } }
        func stopped(_ port: Int) { _ = lock.withLock { stoppedPorts.insert(port) } }
        func hasStopped(_ port: Int) -> Bool { lock.withLock { stoppedPorts.contains(port) } }
    }
    static let requests = Requests()
    // Router stop is asynchronous; this intercepted transport lives for the test process.
    // Invalidating a per-call session before queued actor teardown can raise an Objective-C exception.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouterEventProtocol.self]
        return URLSession(configuration: configuration)
    }()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.received(request.url!)
        if request.url?.path.hasPrefix("/session/") == true {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: OpenCodeProtocolFixture.metadata(request.url!.lastPathComponent))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard request.url?.host == "127.0.0.1", request.url?.path == "/event" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let port = request.url!.port!
        if port == 12112 { return }
        if port == 12114 {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return
        }
        if (12107...12109).contains(port), Self.requests.requests(port).count == 1 {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if port == 12130 {
            for data in OpenCodeFixtures.defaultModelLifecycle {
                client?.urlProtocol(self, didLoad: Data("data: ".utf8) + data + Data("\n\n".utf8))
            }
            Self.requests.loaded(port)
            return
        }
        if port == 12110 {
            if Self.requests.requests(port).count == 1 {
                client?.urlProtocolDidFinishLoading(self)
            }
            Self.requests.loaded(port)
            return
        }
        if (12107...12109).contains(port) {
            var payloads = [OpenCodeFixtures.userSubmittedWork, OpenCodeFixtures.promptReceived,
                            OpenCodeFixtures.userSubmittedWork]
            if port == 12108 { payloads.append(OpenCodeFixtures.inputRequested) }
            if port == 12109 { payloads += [OpenCodeFixtures.turnSucceeded, OpenCodeFixtures.idle] }
            for data in payloads {
                client?.urlProtocol(self, didLoad: Data("data: ".utf8) + data + Data("\n\n".utf8))
            }
            Self.requests.loaded(port)
            return // A valid subscription stays open, unlike an established-stream EOF.
        }
        if [12102, 12103].contains(request.url?.port) {
            for data in [OpenCodeFixtures.promptReceived, OpenCodeFixtures.turnSucceeded, OpenCodeFixtures.idle] {
                client?.urlProtocol(self, didLoad: Data("data: ".utf8) + data + Data("\n\n".utf8))
            }
            client?.urlProtocolDidFinishLoading(self)
            Self.requests.loaded(request.url!.port!)
        }
    }
    override func stopLoading() { if let port = request.url?.port { Self.requests.stopped(port) } }
}

#if !canImport(FoundationNetworking)
extension RouterEventProtocol: @unchecked Sendable {}
#endif

struct TerminalStatusRouterTests {
    private let now = Date(timeIntervalSince1970: 100)
    private let first = HarnessSessionID("ses-fixture-1")
    private let second = HarnessSessionID("ses-fixture-2")

    private func withRouter(_ body: (TerminalStatusRouter) throws -> Void) rethrows {
        let queue = DispatchQueue(label: "router-test")
        try queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
            try body(router)
            router.terminalEnded()
        }
    }

    @Test func startSetsActivityWithCapabilities() {
        withRouter { router in
            router.receive(.start(.claudeCode, port: nil), at: now)
            #expect(router.activity?.harness == .claudeCode)
            #expect(router.activity?.capabilities == [.started, .inputRequested, .succeeded, .failed, .sessionBinding])
            #expect(router.activity?.status.monitoring == .pushOnly)
            #expect(router.activity?.ended == false)
            router.receive(.start(.codexCLI, port: nil), at: now)
            #expect(router.activity?.capabilities == [.succeeded, .sessionBinding])
            router.receive(.start(.opencode, port: 12101), at: now)
            #expect(router.activity?.capabilities == [.started, .inputRequested, .inputProvided, .succeeded, .failed, .cancelled, .retry, .liveMonitoring])
        }
    }

    @Test func claudeStopFailureEndsTheWorkingTurn() {
        withRouter { router in
            let session = HarnessSessionID("ses-fixture-1")
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ParsedSignal(.bindSession(session)), at: now)
            router.receive(ParsedSignal(.status(.executionStarted), session: session), at: now)
            #expect(router.activity?.status.agent == .working)
            router.receive(ClaudeCodeFixtures.turnFailed, from: .claudeCode, at: now.addingTimeInterval(1))
            #expect(router.activity?.status.agent == .failed)
            #expect(router.activity?.status.lastTurnResult?.status == .failed)
            #expect(router.activity?.status.lastTurnResult?.session == session)
        }
    }

    @Test func permissionEvidencePreservesResultAndRejectsForeignSessions() {
        withRouter { router in
            let session = HarnessSessionID("synthetic-session")
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ParsedSignal(.bindSession(session)), at: now)
            router.receive(ParsedSignal(.status(.executionStarted), session: session), at: now)
            router.receive(ParsedSignal(.status(.executionSucceeded), session: session, outcome: "prompt:fixture-1"),
                           at: now.addingTimeInterval(1))
            let result = router.activity?.status.lastTurnResult

            router.receive(ClaudeFilePermissionFixtures.write, from: .claudeCode, at: now.addingTimeInterval(2))
            #expect(router.activity?.status.agent == .waitingForInput)
            #expect(router.activity?.status.boundSession == session)
            #expect(router.activity?.status.lastTurnResult == result)
            #expect(router.activity?.status.evidence?.source == .claudeHook)
            #expect(router.activity?.status.evidence?.selectedSession == session)
            #expect(router.activity?.status.evidence?.permissionTool == "Write")
            #expect(router.activity?.status.evidence?.pendingRequests == 0)

            let before = router.activity
            router.receive(ParsedSignal(.evidence(StatusEvidence(
                source: .claudeHook, event: "permission.request", observedAt: now.addingTimeInterval(3),
                permissionTool: "Edit"
            )), session: second), at: now.addingTimeInterval(3))
            #expect(router.activity == before)
        }
    }

    @Test func codexNotifyEvidenceKeepsCompletionOnlyCapabilities() {
        withRouter { router in
            router.receive(.start(.codexCLI, port: nil), at: now)
            router.receive(CodexFixtures.turnSucceeded, from: .codex, at: now.addingTimeInterval(1))
            #expect(router.activity?.capabilities == [.succeeded, .sessionBinding])
            #expect(router.activity?.status.agent == .completed)
            #expect(router.activity?.status.evidence?.source == .codexNotify)
            #expect(router.activity?.status.evidence?.transport == "notify")
            #expect(router.activity?.status.lastTurnResult?.outcome == "turn:turn-fixture-1")
        }
    }

    @Test func endKeepsLastStatusAndMarksEnded() {
        withRouter { router in
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, at: now)
            router.receive(.end(.claudeCode, exitStatus: 0), at: now)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.ended == true)
            router.receive(ClaudeCodeFixtures.turnSucceeded, from: .claudeCode, at: now)
            #expect(router.activity?.status.agent == .working)
        }
    }

    @Test func endForOtherKindIsIgnored() {
        withRouter { router in
            router.receive(.end(.claudeCode, exitStatus: 0), at: now)
            #expect(router.activity == nil)
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(.end(.codexCLI, exitStatus: 1), at: now)
            #expect(router.activity?.ended == false)
        }
    }

    private enum HistoryPath: CaseIterable { case active, ended, cleared }

    @Test(arguments: [HarnessKind.claudeCode, .codexCLI, .opencode], [HarnessKind.claudeCode, .codexCLI, .opencode])
    func newStartResetsBindingAndStatusButKeepsAttentionSequence(previous: HarnessKind, next: HarnessKind) {
        for history in HistoryPath.allCases {
            withRouter { router in
                #expect(router.activity == nil)
                router.receive(.start(previous, port: previous == .opencode ? 12101 : nil), at: now)
                #expect(router.activity?.status.attentionSequence == 0)
                router.receive(ParsedSignal(.bindSession(first)), at: now)
                router.receive(ParsedSignal(.status(.executionStarted), session: first), at: now)
                router.receive(ParsedSignal(.status(.executionSucceeded), session: first), at: now.addingTimeInterval(4))
                router.receive(ParsedSignal(.attention("Approval needed")), at: now.addingTimeInterval(5))
                router.receive(ParsedSignal(.attention("Approval needed")), at: now.addingTimeInterval(6))
                router.noteUserInput()
                #expect(router.activity?.status.attentionSequence == 2)
                #expect(router.activity?.status.attention == "Approval needed")
                #expect(router.activity?.status.since == now.addingTimeInterval(4))
                #expect(router.activity?.status.lastTurnDuration == .seconds(4))
                #expect(router.activity?.status.isStale == true)
                if history != .active {
                    let status = router.activity?.status
                    router.receive(.end(previous, exitStatus: 0), at: now.addingTimeInterval(7))
                    #expect(router.activity?.ended == true)
                    #expect(router.activity?.status == status)
                }
                if history == .cleared {
                    router.noteUserInput()
                    router.noteUserInput()
                    #expect(router.activity == nil)
                }
                router.receive(.start(next, port: next == .opencode ? 12101 : nil), at: now.addingTimeInterval(10))
                #expect(router.activity?.harness == next)
                let evidenceSource: StatusEvidence.Source = switch next {
                case .opencode: .openCodeSSE
                case .claudeCode: .claudeHook
                case .codexCLI: .codexNotify
                case .shell: .shell
                }
                #expect(router.activity?.status == TerminalStatus(agent: .idle,
                    monitoring: next == .opencode ? .unavailable : .pushOnly, attentionSequence: 2,
                    evidence: StatusEvidence(source: evidenceSource, event: "harness.started",
                        observedAt: now.addingTimeInterval(10), ignoredReason: next == .opencode ? .bridgeUnavailable : nil)))
                #expect(router.activity?.ended == false)
                let expectedCapabilities: AdapterCapabilities = switch next {
                case .claudeCode: [.started, .inputRequested, .succeeded, .failed, .sessionBinding]
                case .codexCLI: [.succeeded, .sessionBinding]
                case .opencode: [.started, .inputRequested, .inputProvided, .succeeded, .failed, .cancelled, .retry, .liveMonitoring]
                case .shell: []
                }
                #expect(router.activity?.capabilities == expectedCapabilities)
                router.receive(ParsedSignal(.attention("Approval needed")), at: now.addingTimeInterval(11))
                #expect(router.activity?.status == TerminalStatus(agent: .idle,
                    monitoring: next == .opencode ? .unavailable : .pushOnly,
                    attention: "Approval needed", attentionSequence: 3,
                    evidence: StatusEvidence(source: evidenceSource, event: "attention", observedAt: now.addingTimeInterval(11))))
            }
        }
    }

    @Test func ignoredAnnouncementsPreserveSequenceAndActiveMonitorGeneration() async throws {
        let queue = DispatchQueue(label: "router-ignored-generation")
        let (signals, continuation) = AsyncStream<ParsedSignal>.makeStream()
        let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session,
            monitorSignals: { _ in signals }, onChange: {})
        defer { continuation.finish(); queue.sync { router.terminalEnded() } }
        try queue.sync {
            router.receive(.start(.opencode, port: 12106), at: now)
            router.receive(ParsedSignal(.bindSession(first)), at: now)
            router.receive(ParsedSignal(.status(.executionStarted), session: first), at: now)
            router.receive(ParsedSignal(.attention("Approval needed")), at: now)
            router.receive(ParsedSignal(.attention("Approval needed")), at: now)
            let before = router.activity
            #expect(before?.status.attentionSequence == 2)
            for event in [ShellIntegrationEvent.start(.shell, port: nil), .start(.opencode, port: nil),
                          .start(.opencode, port: 0), .start(.opencode, port: 65536),
                          .start(.claudeCode, port: 1234), .start(.codexCLI, port: 1234),
                          .end(.codexCLI, exitStatus: 0)] {
                router.receive(event, at: now.addingTimeInterval(1))
                router.receive(try JSONEncoder().encode(event), from: .shellIntegration, at: now)
                #expect(router.activity == before)
            }
            router.receive(Data("invalid announcement".utf8), from: .shellIntegration, at: now)
            router.receive(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, at: now)
            router.receive(CodexFixtures.turnSucceeded, from: .codex, at: now)
            router.receive(OpenCodeFixtures.turnSucceeded, from: .terminal, at: now)
            router.receive(ParsedSignal(.attention("wrong session"), session: second), at: now)
            #expect(router.activity == before)
        }
        continuation.yield(ParsedSignal(.attention("Approval needed")))
        let deadline = ContinuousClock.now + TestDeadline.progress
        while queue.sync(execute: { router.activity?.status.attentionSequence != 3 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.sync {
            #expect(router.activity?.status.attentionSequence == 3)
            #expect(router.activity?.status.attention == "Approval needed")
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.boundSession == first)
            #expect(router.activity?.status.since == now)
            #expect(router.activity?.ended == false)
        }
    }

    @Test func terminalEndWhileRunningMarksEnded() {
        withRouter { router in
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, at: now)
            router.terminalEnded()
            #expect(router.activity?.ended == true)
            #expect(router.activity?.status.agent == .working)
            router.receive(.start(.codexCLI, port: nil), at: now)
            #expect(router.activity?.harness == .claudeCode)
        }
    }

    @Test func attentionDoesNotChangeStatus() {
        withRouter { router in
            router.receive(.start(.codexCLI, port: nil), at: now)
            router.receive(ParsedSignal(.attention("safe\u{202E}\u{0001}" + String(repeating: "x", count: 250))), at: now)
            #expect(router.activity?.status.attention == "safe" + String(repeating: "x", count: 196))
            #expect(router.activity?.status.agent == .idle)
        }
    }

    @Test func terminalNotificationBecomesAttention() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed(Array("not status: completed\u{1B}]9;hello\u{202E}\u{7}".utf8))
        #expect(screen.drainEvents() == [.attention("hello")])
        screen.feed(Array("\u{7}\u{1B}]777;notify;Title;Body\u{7}".utf8))
        #expect(screen.drainEvents() == [.bell, .attention("Title: Body")])
        screen.feed(Array("\u{1B}]9;4;1;50\u{7}".utf8))
        #expect(screen.drainEvents().isEmpty)
    }

    @Test func reconnectTransportAloneCannotRecoverLostMonitoring() {
        withRouter { router in
            router.receive(.start(.opencode, port: 12101), at: now)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.promptReceived) { router.receive(signal, at: now) }
            router.receive(ParsedSignal(.monitoring(.lost)), at: now)
            router.receive(ParsedSignal(.monitoring(.live)), at: now)
            #expect(router.activity?.status.monitoring == .lost)
            #expect(router.activity?.status.agent == .disconnected)
        }
    }

    @Test(arguments: [AgentEvent.inputRequested, .executionSucceeded, .executionFailed, .executionCancelled])
    func userInputMarksWaitingStale(event: AgentEvent) {
        withRouter { router in
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ParsedSignal(.status(event), session: first), at: now)
            let before = router.activity?.status.agent
            router.noteUserInput()
            #expect(router.activity?.status.isStale == true)
            #expect(router.activity?.status.agent == before)
        }
    }

    @Test func typingClearsEndedHistoryButNotActiveWork() {
        withRouter { router in
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, at: now)
            router.noteUserInput()
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.isStale == false)
            router.receive(.end(.claudeCode, exitStatus: 130), at: now)
            router.noteUserInput()
            #expect(router.activity == nil)
        }
    }

    @Test func wrongKindAndSessionCannotChangeActivity() {
        withRouter { router in
            router.receive(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, at: now)
            #expect(router.activity == nil)
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, at: now)
            router.receive(CodexFixtures.turnSucceeded, from: .codex, at: now)
            router.receive(ClaudeCodeFixtures.sessionCleared, from: .claudeCode, at: now)
            router.receive(ParsedSignal(.status(.executionSucceeded), session: second), at: now)
            router.receive(ParsedSignal(.status(.executionSucceeded)), at: now)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.boundSession == first)
        }
    }

    @Test func replayedCompletionAndRelaunchKeepTheCurrentResult() {
        withRouter { router in
            let session = HarnessSessionID("synthetic-session")
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ParsedSignal(.bindSession(session)), at: now)
            router.receive(ParsedSignal(.status(.executionStarted), session: session), at: now)
            router.receive(ParsedSignal(.status(.executionSucceeded), session: session, outcome: "prompt:fixture-1"),
                           at: now.addingTimeInterval(1))
            let result = router.activity?.status.lastTurnResult

            router.receive(ClaudeFilePermissionFixtures.write, from: .claudeCode, at: now.addingTimeInterval(2))
            #expect(router.activity?.status.agent == .waitingForInput)
            #expect(router.activity?.status.lastTurnResult == result)
            let waiting = router.activity
            // The completion delivered again is a replay, not a new result for the current request.
            router.receive(ParsedSignal(.status(.executionSucceeded), session: session, outcome: "prompt:fixture-1"),
                           at: now.addingTimeInterval(3))
            #expect(router.activity == waiting)

            // A new launch starts a new status; the previous conversation's late events cannot
            // attach to the conversation bound after it.
            router.receive(.start(.claudeCode, port: nil), at: now.addingTimeInterval(4))
            router.receive(ParsedSignal(.bindSession(second)), at: now.addingTimeInterval(5))
            let relaunched = router.activity
            #expect(relaunched?.status.boundSession == second)
            #expect(relaunched?.status.lastTurnResult == nil)
            router.receive(ClaudeFilePermissionFixtures.write, from: .claudeCode, at: now.addingTimeInterval(6))
            router.receive(ParsedSignal(.status(.executionSucceeded), session: session, outcome: "prompt:late"),
                           at: now.addingTimeInterval(7))
            #expect(router.activity == relaunched)
        }
    }

    @Test func oldSessionCompletionCannotBecomeTheNewSessionsResult() {
        withRouter { router in
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ParsedSignal(.bindSession(first)), at: now)
            router.receive(ParsedSignal(.status(.executionStarted), session: first), at: now)
            router.receive(ParsedSignal(.attention("Approval needed")), at: now)
            router.receive(.start(.claudeCode, port: nil), at: now.addingTimeInterval(1))
            router.receive(ParsedSignal(.bindSession(second)), at: now.addingTimeInterval(2))
            #expect(router.activity?.status.boundSession == second)
            #expect(router.activity?.status.attentionSequence == 1)
            #expect(router.activity?.status.lastTurnResult == nil)
            let switched = router.activity
            router.receive(ParsedSignal(.status(.executionSucceeded), session: first, outcome: "prompt:old"),
                           at: now.addingTimeInterval(3))
            #expect(router.activity == switched)
            router.receive(ParsedSignal(.status(.executionSucceeded), session: second, outcome: "prompt:new"),
                           at: now.addingTimeInterval(4))
            #expect(router.activity?.status.lastTurnResult?.session == second)
            #expect(router.activity?.status.lastTurnResult?.outcome == "prompt:new")
        }
    }

    @Test func validatedMonitorMaySwitchRootBindings() {
        withRouter { router in
            router.receive(.start(.opencode, port: 12101), at: now)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.turnSucceeded) { router.receive(signal, at: now) }
            router.receive(OpenCodeFixtures.userSubmittedWork, from: .openCode, at: now)
            #expect(router.activity?.status.boundSession == nil)
            #expect(router.activity?.status.agent == .idle)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.promptReceived) { router.receive(signal, at: now) }
            #expect(router.activity?.status.boundSession == first)
            #expect(router.activity?.status.agent == .working)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.turnSucceeded) { router.receive(signal, at: now) }
            #expect(router.activity?.status.agent == .completed)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.secondPromptReceived) { router.receive(signal, at: now.addingTimeInterval(10)) }
            #expect(router.activity?.status.boundSession == second)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.lastTurnDuration == nil)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.turnSucceeded) { router.receive(signal, at: now) }
            #expect(router.activity?.status.boundSession == second)
            #expect(router.activity?.status.agent == .working)
        }
    }

    #if !canImport(FoundationNetworking)
    @Test func defaultModelLifecyclePublishesCompletedInsteadOfIdleOrWorking() async throws {
        let queue = DispatchQueue(label: "router-default-opencode")
        let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
        defer { queue.sync { router.terminalEnded() } }
        queue.sync { router.receive(.openCodeStart(port: 12130, context: .init(workingDirectory: OpenCodeProtocolFixture.directory, home: "/synthetic/home")), at: now) }
        let deadline = ContinuousClock.now + TestDeadline.progress
        while queue.sync(execute: { router.activity?.status.agent != .completed }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let activity = queue.sync { router.activity }
        #expect(activity?.status.agent == .completed)
        #expect(activity?.status.monitoring == .live)
        #expect(activity?.status.boundSession == first)
    }

    @Test(arguments: [12107, 12108, 12109])
    func startupRefusalThenHeldSubscriptionRoutesRealMonitorEvents(port: Int) async throws {
        let queue = DispatchQueue(label: "router-startup-refusal-\(port)")
        let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
        defer { queue.sync { router.terminalEnded() } }
        queue.sync { router.receive(.openCodeStart(port: port, context: .init(workingDirectory: OpenCodeProtocolFixture.directory, home: "/synthetic/home")), at: now) }
        let expected: AgentStatus = port == 12108 ? .waitingForInput : port == 12109 ? .completed : .working
        let deadline = ContinuousClock.now + TestDeadline.progress
        while queue.sync(execute: { router.activity?.status.agent != expected
            || router.activity?.status.monitoring != .live }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.sync {
            #expect(router.activity?.status.boundSession == first)
            #expect(router.activity?.status.agent == expected)
            #expect(router.activity?.status.monitoring == .live)
            #expect(router.activity?.ended == false)
        }
        #expect(RouterEventProtocol.requests.requests(port).filter { $0.path == "/event" }.map(\.absoluteString)
            == Array(repeating: "http://127.0.0.1:\(port)/event", count: 2))
    }

    @Test func establishedEOFThenRealReconnectedHeadersCannotClearRouterLoss() async throws {
        let queue = DispatchQueue(label: "router-reconnected-headers")
        let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
        defer { queue.sync { router.terminalEnded() } }
        queue.sync { router.receive(.start(.opencode, port: 12110), at: now) }
        let deadline = ContinuousClock.now + TestDeadline.progress
        while RouterEventProtocol.requests.requests(12110).count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(RouterEventProtocol.requests.requests(12110).count == 2)
        try await Task.sleep(for: .milliseconds(50))
        queue.sync {
            #expect(router.activity?.status.monitoring == .lost)
            #expect(router.activity?.status.agent == .disconnected)
            #expect(router.activity?.status.boundSession == nil)
        }
    }

    @Test(arguments: [12112, 12114])
    func stoppedStartupGenerationCannotLoseNewOpenCodeAfterOldDeadline(port: Int) async throws {
        let queue = DispatchQueue(label: "router-startup-generation-\(port)")
        let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
        defer { queue.sync { router.terminalEnded() } }
        queue.sync { router.receive(.start(.opencode, port: port), at: now) }
        let deadline = ContinuousClock.now + TestDeadline.progress
        while RouterEventProtocol.requests.requests(port).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!RouterEventProtocol.requests.requests(port).isEmpty)
        let attemptsAtStop = queue.sync {
            let attempts = RouterEventProtocol.requests.requests(port).count
            router.receive(.end(.opencode, exitStatus: 0), at: now)
            router.receive(.start(.opencode, port: port + 1), at: now)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.secondPromptReceived) { router.receive(signal, at: now) }
            return attempts
        }
        let liveDeadline = ContinuousClock.now + TestDeadline.progress
        while queue.sync(execute: { router.activity?.status.monitoring != .live }), ContinuousClock.now < liveDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(5_100))
        queue.sync {
            #expect(router.activity?.status.boundSession == second)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.monitoring == .live)
            #expect(router.activity?.ended == false)
        }
        if port == 12112 {
            #expect(RouterEventProtocol.requests.requests(port).count == 1)
            #expect(RouterEventProtocol.requests.hasStopped(port))
        } else {
            // Refused attempts retry before the stop if the first one is observed late, and stop is
            // asynchronous, so one due retry may still land. An unstopped monitor makes three in this wait.
            #expect(RouterEventProtocol.requests.requests(port).count <= attemptsAtStop + 1)
        }
    }

    @Test func releasingRouterCancelsItsOwnedMonitor() async throws {
        let queue = DispatchQueue(label: "router-release-test")
        var router: TerminalStatusRouter? = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
        queue.sync { router?.receive(.start(.opencode, port: 12104), at: now) }
        let deadline = ContinuousClock.now + TestDeadline.progress
        while RouterEventProtocol.requests.requests(12104).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!RouterEventProtocol.requests.requests(12104).isEmpty)
        weak let released = router
        router = nil
        // A monitor signal being applied on the queue holds a transient strong reference. Only a
        // retain cycle outlives this wait.
        let releaseDeadline = ContinuousClock.now + TestDeadline.progress
        while released != nil, ContinuousClock.now < releaseDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(released == nil)
        // Teardown observes its own phase; the startup wait above may already have used most of
        // the single shared deadline.
        let stopDeadline = ContinuousClock.now + TestDeadline.progress
        while !RouterEventProtocol.requests.hasStopped(12104), ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(RouterEventProtocol.requests.hasStopped(12104))
    }

    @Test func queuedOldGenerationCannotRebindAfterOpenCodeRestart() async throws {
        let queue = DispatchQueue(label: "router-generation-test")
        let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
        // Hold only the terminal queue: the real monitor/URLProtocol still produces callbacks, and
        // waiting for it must not happen on the queue because that would block the very task whose
        // callback the hold is meant to postpone.
        let release = DispatchSemaphore(value: 0)
        // Every exit path, including a thrown readiness wait, must unblock the held queue; otherwise
        // it stays stranded behind `release.wait()` and the assertions/teardown deadlock.
        defer { release.signal() }
        queue.async {
            router.receive(.openCodeStart(port: 12103, context: .init(workingDirectory: OpenCodeProtocolFixture.directory, home: "/synthetic/home")), at: now)
            release.wait()
            router.receive(.end(.opencode, exitStatus: 0), at: now)
            router.receive(.start(.opencode, port: 12101), at: now)
            for signal in OpenCodeAdapter.parse(OpenCodeFixtures.secondPromptReceived) { router.receive(signal, at: now) }
        }
        let loadedDeadline = ContinuousClock.now + TestDeadline.progress
        while !RouterEventProtocol.requests.hasLoaded(12103), ContinuousClock.now < loadedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(RouterEventProtocol.requests.hasLoaded(12103))
        try await Task.sleep(for: .milliseconds(50))
        release.signal()
        // The held block has applied the end once this runs. A hold outlasting the 500ms backoff
        // legitimately reconnects the still-current monitor before that point.
        let attemptsAtEnd = queue.sync { RouterEventProtocol.requests.requests(12103).filter { $0.path == "/event" }.count }
        // Let the stale application, enqueued while the terminal queue was held, run against the
        // new generation before observing the state.
        try await Task.sleep(for: .milliseconds(100))
        queue.sync {
            #expect(router.activity?.status.boundSession == second)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.ended == false)
            router.terminalEnded()
        }
        // Stop is asynchronous, so one due retry may still land.
        #expect(RouterEventProtocol.requests.requests(12103).filter { $0.path == "/event" }.count <= attemptsAtEnd + 1)
    }

    @Test func monitorLossAndOldGenerationCannotCompleteNewHarness() async throws {
        let queue = DispatchQueue(label: "router-monitor-test")
        let router = TerminalStatusRouter(queue: queue, session: RouterEventProtocol.session, onChange: {})
        queue.sync { router.receive(.openCodeStart(port: 12102, context: .init(workingDirectory: OpenCodeProtocolFixture.directory, home: "/synthetic/home")), at: now) }
        let deadline = ContinuousClock.now + TestDeadline.progress
        while queue.sync(execute: { router.activity?.status.monitoring != .lost }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.sync {
            #expect(router.activity?.status.monitoring == .lost)
            #expect(router.activity?.status.agent == .disconnected)
            router.receive(.end(.opencode, exitStatus: 0), at: now)
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(ClaudeCodeFixtures.userSubmittedWork, from: .claudeCode, at: now)
        }
        try await Task.sleep(for: .milliseconds(650))
        queue.sync {
            #expect(router.activity?.harness == .claudeCode)
            #expect(router.activity?.status.agent == .working)
            #expect(router.activity?.status.monitoring == .pushOnly)
            router.terminalEnded()
        }
    }
    #endif
}
