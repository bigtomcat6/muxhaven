import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore
@testable import MuxHavenHost
import Testing

private final class FixtureEventProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // No sockets or providers: every request is intercepted, including accidental extra GETs.
        if request.url?.path.hasPrefix("/session/") == true {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: OpenCodeProtocolFixture.metadata(request.url!.lastPathComponent))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: request.url?.path == "/event" ? 200 : 404,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if request.url?.port == 12005 { return }
        let payloads: [Data]
        switch request.url?.port {
        case 12006:
            payloads = [OpenCodeFixtures.turnSucceeded, OpenCodeFixtures.promptReceived,
                OpenCodeFixtures.turnSucceeded, OpenCodeFixtures.idle, OpenCodeFixtures.secondPromptReceived,
                OpenCodeFixtures.turnSucceeded,
                Data(String(decoding: OpenCodeFixtures.turnSucceeded, as: UTF8.self)
                    .replacingOccurrences(of: "ses-fixture-1", with: "ses-fixture-2")
                    .replacingOccurrences(of: "msg-fixture-10", with: "msg-fixture-20").utf8),
                Data(String(decoding: OpenCodeFixtures.idle, as: UTF8.self)
                    .replacingOccurrences(of: "ses-fixture-1", with: "ses-fixture-2").utf8)]
        case 12007: payloads = OpenCodeFixtures.defaultModelLifecycle
        case 12008:
            let nextPrompt = Data(String(decoding: OpenCodeFixtures.promptWithoutVariant, as: UTF8.self)
                .replacingOccurrences(of: "msg-fixture-10", with: "msg-fixture-11").utf8)
            payloads = [OpenCodeFixtures.promptWithoutVariant, OpenCodeFixtures.successWithoutVariant,
                OpenCodeFixtures.userSubmittedWork, OpenCodeFixtures.idle, nextPrompt, OpenCodeFixtures.userSubmittedWork,
                OpenCodeFixtures.turnCancelled, OpenCodeFixtures.userSubmittedWork, OpenCodeFixtures.idle]
        case 12009: payloads = [OpenCodeFixtures.promptWithoutVariant, OpenCodeFixtures.userSubmittedWork,
            OpenCodeFixtures.inputRequested, OpenCodeFixtures.permissionRejected,
            Data(String(decoding: OpenCodeFixtures.turnSucceeded, as: UTF8.self)
                .replacingOccurrences(of: "\"finish\":\"stop\"", with: "\"finish\":\"tool-calls\"").utf8), OpenCodeFixtures.idle]
        case 12002: payloads = [Data(repeating: 120, count: 1_048_577)]
        case 12003: payloads = Array(repeating: OpenCodeFixtures.userSubmittedWork, count: 150)
        case 12004:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return
        default: payloads = [OpenCodeFixtures.userSubmittedWork, OpenCodeFixtures.turnSucceeded]
        }
        for payload in payloads {
            client?.urlProtocol(self, didLoad: Data("data: ".utf8) + payload + Data("\n\n".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

#if !canImport(FoundationNetworking)
extension FixtureEventProtocol: @unchecked Sendable {}
#endif

private actor Delays {
    var values: [Duration] = []
    func sleep(_ duration: Duration) async throws {
        values.append(duration)
        if values.count >= 6 { try await Task.sleep(for: .seconds(60)) }
    }
}

#if !canImport(FoundationNetworking)
private final class MonitorClock: @unchecked Sendable {
    private let lock = NSLock()
    private let origin = ContinuousClock.now
    private var elapsed: Duration = .zero
    private var waiters: [UUID: (Duration, AsyncStream<Void>.Continuation)] = [:]
    var now: ContinuousClock.Instant { lock.withLock { origin + elapsed } }
    var pending: Int { lock.withLock { waiters.count } }
    func advance(_ duration: Duration) {
        let ready = lock.withLock {
            elapsed += duration
            return waiters.values.filter { $0.0 <= elapsed }.map { $0.1 }
        }
        for continuation in ready { continuation.yield(()); continuation.finish() }
    }
    func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        let id = UUID(), pair = AsyncStream<Void>.makeStream()
        lock.withLock { waiters[id] = (elapsed + duration, pair.continuation) }
        defer { _ = lock.withLock { waiters.removeValue(forKey: id) } }
        for await _ in pair.stream { break }
        try Task.checkCancellation()
    }
}

private actor MonitorObservations {
    var values: [ParsedSignal] = []
    func append(_ value: ParsedSignal) { values.append(value) }
}

/// Hold a cancelled worker alive until the test explicitly permits its exit.
private final class MonitorDrainGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false
    private var cancellationObserved = false
    private var recorded: [String] = []
    var waiting: Bool { lock.withLock { waiter != nil } }
    var cancelled: Bool { lock.withLock { cancellationObserved } }
    var events: [String] { lock.withLock { recorded } }

    func sleep(_: Duration) async throws {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resume = lock.withLock {
                    if released { return true }
                    waiter = continuation
                    return false
                }
                if resume { continuation.resume() }
            }
            record("workerExited")
        } onCancel: {
            lock.withLock { cancellationObserved = true }
        }
    }

    func record(_ event: String) { lock.withLock { recorded.append(event) } }
    func release() {
        let pending = lock.withLock {
            released = true
            defer { waiter = nil }
            return waiter
        }
        pending?.resume()
    }
}

/// Only the transport is synthetic; URLSession streaming, validation and monitor lifecycle are real.
private final class StartupEventProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case refusal, error(URLError.Code), hang
        case response(Int, String, Bool), eof, streamError
    }
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private let actions: [Action]
        private var urls: [URL] = []
        private var active: StartupEventProtocol?
        private var stops = 0
        init(_ actions: [Action]) { self.actions = actions }
        var requests: [URL] { lock.withLock { urls } }
        var stopped: Int { lock.withLock { stops } }
        func start(_ transport: StartupEventProtocol) -> Action {
            lock.withLock {
                urls.append(transport.request.url!)
                active = transport
                return actions[min(urls.count - 1, actions.count - 1)]
            }
        }
        func stop() { lock.withLock { stops += 1; active = nil } }
        func headers() { lock.withLock { active }?.respond(status: 200, mime: "text/event-stream", mismatch: false) }
    }
    final class Scripts: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int: Script] = [:]
        func install(_ script: Script, port: Int) { lock.withLock { values[port] = script } }
        func get(_ port: Int) -> Script? { lock.withLock { values[port] } }
    }
    static let scripts = Scripts()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let port = request.url?.port, let script = Self.scripts.get(port),
              request.url?.host == "127.0.0.1", request.url?.path == "/event",
              request.value(forHTTPHeaderField: "Accept") == "text/event-stream" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        switch script.start(self) {
        case .refusal: client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        case .error(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .hang: break
        case .response(let status, let mime, let mismatch): respond(status: status, mime: mime, mismatch: mismatch)
        case .eof:
            respond(status: 200, mime: "text/event-stream", mismatch: false)
            client?.urlProtocolDidFinishLoading(self)
        case .streamError:
            respond(status: 200, mime: "text/event-stream", mismatch: false)
            client?.urlProtocol(self, didLoad: Data(": established\n\n".utf8))
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }
    }
    func respond(status: Int, mime: String, mismatch: Bool) {
        let url = mismatch ? URL(string: "http://127.0.0.1:\(request.url!.port!)/wrong")! : request.url!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": mime, "Location": "http://127.0.0.1:\(request.url!.port!)/wrong"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
    override func stopLoading() { if let port = request.url?.port { Self.scripts.get(port)?.stop() } }
}
#endif

@Suite(.timeLimit(.minutes(1)))
struct OpenCodeMonitorTests {
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureEventProtocol.self]
        return URLSession(configuration: configuration)
    }

    #if !canImport(FoundationNetworking)
    private func startupSession(port: Int, actions: [StartupEventProtocol.Action]) -> (URLSession, StartupEventProtocol.Script) {
        let script = StartupEventProtocol.Script(actions)
        StartupEventProtocol.scripts.install(script, port: port)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StartupEventProtocol.self] // Intercept ALL URLs, never fall through to a socket.
        return (URLSession(configuration: configuration), script)
    }

    private func waitUntil(_ condition: () async -> Bool,
                           sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + TestDeadline.progress
        while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await condition(), sourceLocation: sourceLocation)
    }

    private func observe(_ monitor: OpenCodeMonitor, into observations: MonitorObservations) async -> Task<Void, Never> {
        let stream = await monitor.signals()
        return Task { for await signal in stream { await observations.append(signal) } }
    }

    @Test(arguments: [false, true])
    func startupDeadlineIsFifteenSecondsTotalEvenDuringBackoffOrHangingHeaders(hanging: Bool) async throws {
        let port = hanging ? 12201 : 12202
        let (session, script) = startupSession(port: port, actions: hanging ? [.hang] : [.refusal])
        defer { session.invalidateAndCancel() }
        let clock = MonitorClock(), observations = MonitorObservations()
        let monitor = OpenCodeMonitor(port: port, session: session, boundSession: nil,
            sleep: { try await clock.sleep($0) }, now: { clock.now }, startupSleep: { try await clock.sleep($0) })
        let consumer = await observe(monitor, into: observations)
        try await waitUntil { clock.pending == (hanging ? 1 : 2) && !script.requests.isEmpty }
        if !hanging {
            for (duration, count) in [(Duration.milliseconds(500), 2), (.seconds(1), 3), (.seconds(2), 4)] {
                clock.advance(duration)
                try await waitUntil { script.requests.count == count && clock.pending == 2 }
            }
            clock.advance(.milliseconds(11_499))
            // A yielded backoff may still be queued; finish that retry before advancing the startup timer.
            try await waitUntil { script.requests.count == 5 && clock.pending == 2 }
        } else { clock.advance(.milliseconds(14_999)) }
        #expect(await observations.values.isEmpty)
        clock.advance(.milliseconds(1))
        try await waitUntil { await observations.values == [ParsedSignal(.monitoring(.lost))] }
        if hanging { try await waitUntil { script.stopped > 0 } }
        #expect(script.requests.allSatisfy { $0.absoluteString == "http://127.0.0.1:\(port)/event" })
        await monitor.stop(); await consumer.value
        try await waitUntil { clock.pending == 0 }
    }

    @Test func subscriptionJustBeforeDeadlineCancelsStartupTimer() async throws {
        let (session, script) = startupSession(port: 12203, actions: [.refusal, .hang])
        defer { session.invalidateAndCancel() }
        let clock = MonitorClock(), observations = MonitorObservations()
        let monitor = OpenCodeMonitor(port: 12203, session: session, boundSession: nil,
            sleep: { try await clock.sleep($0) }, now: { clock.now }, startupSleep: { try await clock.sleep($0) })
        let consumer = await observe(monitor, into: observations)
        try await waitUntil { clock.pending == 2 }
        clock.advance(.milliseconds(500))
        try await waitUntil { script.requests.count == 2 && clock.pending == 1 }
        clock.advance(.milliseconds(14_499))
        script.headers()
        try await waitUntil { await observations.values == [ParsedSignal(.monitoring(.live))] }
        try await waitUntil { clock.pending == 0 }
        clock.advance(.seconds(20))
        #expect(await observations.values == [ParsedSignal(.monitoring(.live))])
        await monitor.stop(); await consumer.value
        try await waitUntil { script.stopped > 0 }
    }

    @Test func slowLocalTUIStartupCanSubscribeAfterFiveSeconds() async throws {
        let (session, script) = startupSession(port: 12228, actions: [.hang])
        defer { session.invalidateAndCancel() }
        let clock = MonitorClock(), timerClock = MonitorClock(), observations = MonitorObservations()
        let monitor = OpenCodeMonitor(port: 12228, session: session, boundSession: nil,
            sleep: { try await clock.sleep($0) }, now: { clock.now }, startupSleep: { try await timerClock.sleep($0) })
        let consumer = await observe(monitor, into: observations)
        try await waitUntil { timerClock.pending == 1 && script.requests.count == 1 }
        clock.advance(.seconds(6))
        script.headers()
        try await waitUntil { await observations.values == [ParsedSignal(.monitoring(.live))] }
        await monitor.stop(); await consumer.value
        try await waitUntil { timerClock.pending == 0 }
    }

    @Test(arguments: [15_000, 15_001])
    func headersAtOrAfterDeadlineFailClosedEvenBeforeTimerRuns(milliseconds: Int) async throws {
        let port = milliseconds == 15_000 ? 12226 : 12227
        let (session, script) = startupSession(port: port, actions: [.hang])
        defer { session.invalidateAndCancel() }
        let clock = MonitorClock(), timerClock = MonitorClock(), observations = MonitorObservations()
        let monitor = OpenCodeMonitor(port: port, session: session, boundSession: nil,
            sleep: { try await clock.sleep($0) }, now: { clock.now }, startupSleep: { try await timerClock.sleep($0) })
        let consumer = await observe(monitor, into: observations)
        try await waitUntil { timerClock.pending == 1 && script.requests.count == 1 }
        clock.advance(.milliseconds(milliseconds)) // Deliberately do not schedule the timer callback.
        script.headers()
        try await waitUntil { await observations.values == [ParsedSignal(.monitoring(.lost))] }
        try await waitUntil { timerClock.pending == 0 }
        await monitor.stop(); await consumer.value
        try await waitUntil { clock.pending == 0 }
    }

    @Test(arguments: [0, 1, 2, 3, 4, 5, 6, 7], [false, true])
    func otherInitialErrorsFailClosedWithoutGraceOrRearming(index: Int, afterRefusal: Bool) async throws {
        let actions: [StartupEventProtocol.Action] = [.response(400, "text/event-stream", false),
            .response(401, "text/event-stream", false), .response(404, "text/event-stream", false),
            .response(200, "application/json", false), .response(302, "text/event-stream", false),
            .response(200, "text/event-stream", true), .error(.timedOut), .error(.networkConnectionLost)]
        let port = (afterRefusal ? 12230 : 12210) + index
        let (session, script) = startupSession(port: port,
            actions: (afterRefusal ? [.refusal] : []) + [actions[index], .refusal])
        defer { session.invalidateAndCancel() }
        let clock = MonitorClock(), observations = MonitorObservations()
        let monitor = OpenCodeMonitor(port: port, session: session, boundSession: nil,
            sleep: { try await clock.sleep($0) }, now: { clock.now }, startupSleep: { try await clock.sleep($0) })
        let consumer = await observe(monitor, into: observations)
        if afterRefusal {
            try await waitUntil { clock.pending == 2 }
            #expect(await observations.values.isEmpty)
            clock.advance(.milliseconds(500))
        }
        try await waitUntil { await observations.values == [ParsedSignal(.monitoring(.lost))] }
        try await waitUntil { clock.pending == 1 }
        clock.advance(afterRefusal ? .seconds(1) : .milliseconds(500))
        try await waitUntil { script.requests.count == (afterRefusal ? 3 : 2) && clock.pending == 1 }
        try await waitUntil { await observations.values == Array(repeating: ParsedSignal(.monitoring(.lost)), count: 2) }
        await monitor.stop(); await consumer.value
        try await waitUntil { clock.pending == 0 }
    }

    @Test(arguments: [false, true])
    func establishedEOFOrErrorLosesImmediatelyAndReconnectRefusalGetsNoGrace(error: Bool) async throws {
        let port = error ? 12220 : 12221
        let (session, script) = startupSession(port: port, actions: [error ? .streamError : .eof, .refusal])
        defer { session.invalidateAndCancel() }
        let clock = MonitorClock(), observations = MonitorObservations()
        let monitor = OpenCodeMonitor(port: port, session: session, boundSession: nil,
            sleep: { try await clock.sleep($0) }, now: { clock.now }, startupSleep: { try await clock.sleep($0) })
        let consumer = await observe(monitor, into: observations)
        try await waitUntil { await observations.values == [ParsedSignal(.monitoring(.live)), ParsedSignal(.monitoring(.lost))] }
        try await waitUntil { clock.pending == 1 }
        clock.advance(.milliseconds(500))
        try await waitUntil { script.requests.count == 2 && clock.pending == 1 }
        try await waitUntil { await observations.values == [ParsedSignal(.monitoring(.live)),
            ParsedSignal(.monitoring(.lost)), ParsedSignal(.monitoring(.lost))] }
        await monitor.stop(); await consumer.value
        try await waitUntil { clock.pending == 0 }
    }

    @Test(arguments: [false, true])
    func stopCancelsPendingStartupTimerAndConnectionOrBackoff(hanging: Bool) async throws {
        let port = hanging ? 12222 : 12223
        let (session, script) = startupSession(port: port, actions: hanging ? [.hang] : [.refusal])
        defer { session.invalidateAndCancel() }
        let clock = MonitorClock(), observations = MonitorObservations()
        let monitor = OpenCodeMonitor(port: port, session: session, boundSession: nil,
            sleep: { try await clock.sleep($0) }, now: { clock.now }, startupSleep: { try await clock.sleep($0) })
        let consumer = await observe(monitor, into: observations)
        try await waitUntil { clock.pending == (hanging ? 1 : 2) && !script.requests.isEmpty }
        await monitor.stop(); await consumer.value
        try await waitUntil { clock.pending == 0 }
        clock.advance(.seconds(10))
        #expect(await observations.values.isEmpty)
        #expect(script.requests.count == 1)
        if hanging { try await waitUntil { script.stopped > 0 } }
        var second = await monitor.signals().makeAsyncIterator()
        #expect(await second.next() == nil)
    }

    @Test func concurrentStopCallersDrainCancelledRunBeforeSessionInvalidation() async throws {
        let (session, script) = startupSession(port: 12240, actions: [.refusal])
        defer { session.invalidateAndCancel() }
        let gate = MonitorDrainGate()
        let monitor = OpenCodeMonitor(port: 12240, session: session, boundSession: nil,
            sleep: { try await gate.sleep($0) })
        var iterator = await monitor.signals().makeAsyncIterator()
        do {
            try await waitUntil { gate.waiting && script.requests.count == 1 }
            let first = Task {
                gate.record("firstRequested")
                await monitor.stop()
                gate.record("firstReturned")
            }
            let second = Task {
                gate.record("secondRequested")
                await monitor.stop()
                gate.record("secondReturned")
            }
            try await waitUntil { gate.cancelled && gate.events.contains("firstRequested")
                && gate.events.contains("secondRequested") }
            // Exercise the scheduling race while cancellation is acknowledged
            // and worker exit remains deterministically held by the gate.
            try await Task.sleep(for: .milliseconds(20))
            #expect(!gate.events.contains("firstReturned"))
            #expect(!gate.events.contains("secondReturned"))
            gate.release()
            await first.value
            session.invalidateAndCancel() // Safe immediately after either stop barrier completes.
            await second.value
            let events = gate.events
            let exited = try #require(events.firstIndex(of: "workerExited"))
            let firstReturned = try #require(events.firstIndex(of: "firstReturned"))
            let secondReturned = try #require(events.firstIndex(of: "secondReturned"))
            #expect(exited < firstReturned)
            #expect(exited < secondReturned)
            #expect(await iterator.next() == nil)
            #expect(script.requests.count == 1)
        } catch {
            gate.release()
            await monitor.stop()
            throw error
        }
    }

    @Test func stopDrainsStartupTaskAfterSubscriptionClearsActiveTimer() async throws {
        let (session, script) = startupSession(port: 12241, actions: [.response(200, "text/event-stream", false)])
        defer { session.invalidateAndCancel() }
        let timer = MonitorDrainGate()
        let monitor = OpenCodeMonitor(port: 12241, session: session, boundSession: nil,
            sleep: { try await Task.sleep(for: $0) }, startupSleep: { try await timer.sleep($0) })
        var iterator = await monitor.signals().makeAsyncIterator()
        do {
            #expect(await iterator.next() == ParsedSignal(.monitoring(.live)))
            try await waitUntil { timer.waiting && timer.cancelled }
            let stopping = Task {
                await monitor.stop()
                timer.record("stopReturned")
            }
            try await Task.sleep(for: .milliseconds(20))
            #expect(!timer.events.contains("stopReturned"))
            timer.release()
            await stopping.value
            session.invalidateAndCancel()
            let events = timer.events
            let exited = try #require(events.firstIndex(of: "workerExited"))
            let returned = try #require(events.firstIndex(of: "stopReturned"))
            #expect(exited < returned)
            #expect(await iterator.next() == nil)
            #expect(script.requests.count == 1)
        } catch {
            timer.release()
            await monitor.stop()
            throw error
        }
    }

    @Test func invalidPortFinishesWithoutWaitingOnItsOwnRunTask() async {
        let session = session()
        defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 0, session: session)
        var iterator = await monitor.signals().makeAsyncIterator()
        #expect(await iterator.next() == ParsedSignal(.monitoring(.lost)))
        #expect(await iterator.next() == nil)
        await monitor.stop()
    }

    @Test(arguments: [false, true])
    func realClockStartupBudgetIsBoundedToFifteenSeconds(hanging: Bool) async throws {
        let port = hanging ? 12224 : 12225
        let (session, _) = startupSession(port: port, actions: hanging ? [.hang] : [.refusal])
        defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: port, session: session)
        let start = ContinuousClock.now
        var iterator = await monitor.signals().makeAsyncIterator()
        #expect(await iterator.next() == ParsedSignal(.monitoring(.lost)))
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .seconds(15))
        #expect(elapsed < .seconds(16))
        await monitor.stop()
        #expect(await iterator.next() == nil)
    }

    @Test func unboundMonitorBindsAndRebindsOnlyOnCapturedPrompts() async {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12006, session: session, workingDirectory: OpenCodeProtocolFixture.directory)
        var iterator = await monitor.signals().makeAsyncIterator()
        let first = HarnessSessionID("ses-fixture-1"), second = HarnessSessionID("ses-fixture-2")
        for expected in [ParsedSignal(.monitoring(.live)),
            ParsedSignal(.bindSession(first), session: first), ParsedSignal(.status(.executionStarted), session: first),
            ParsedSignal(.status(.executionSucceeded), session: first, outcome: "message:msg-fixture-2"),
            ParsedSignal(.bindSession(second), session: second), ParsedSignal(.status(.executionStarted), session: second),
            ParsedSignal(.status(.executionSucceeded), session: second, outcome: "message:msg-fixture-2"), ParsedSignal(.monitoring(.lost))] {
            #expect(await iterator.next() == expected)
        }
        await monitor.stop()
        #expect(await iterator.next() == nil)
    }

    @Test func existingBindingHintWithoutCapturedPromptCannotAuthorizeSuccess() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12001, session: session, boundSession: HarnessSessionID("ses-fixture-1"), workingDirectory: OpenCodeProtocolFixture.directory)
        let stream = await monitor.signals()
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == ParsedSignal(.monitoring(.live)))
        #expect(await iterator.next() == ParsedSignal(.status(.resynchronized(.working)), session: HarnessSessionID("ses-fixture-1")))
        #expect(await iterator.next() == ParsedSignal(.monitoring(.lost)))
        await monitor.stop()
        #expect(await iterator.next() == nil)
    }

    @Test func busyObservationsDoNotRestartTheMeasuredPrompt() async {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12007, session: session, workingDirectory: OpenCodeProtocolFixture.directory)
        var iterator = await monitor.signals().makeAsyncIterator()
        let bound = HarnessSessionID("ses-fixture-1")
        let expected = [ParsedSignal(.monitoring(.live)), ParsedSignal(.bindSession(bound), session: bound),
            ParsedSignal(.status(.executionStarted), session: bound), ParsedSignal(.status(.resynchronized(.working)), session: bound),
            ParsedSignal(.status(.retryScheduled), session: bound), ParsedSignal(.status(.resynchronized(.working)), session: bound),
            ParsedSignal(.status(.resynchronized(.working)), session: bound),
            ParsedSignal(.status(.executionSucceeded), session: bound, outcome: "message:msg-fixture-2"),
            ParsedSignal(.monitoring(.lost))]
        var received: [ParsedSignal] = []
        while let signal = await iterator.next() {
            received.append(signal)
            if signal == ParsedSignal(.monitoring(.lost)) { break }
        }
        await monitor.stop()
        #expect(received == expected)
    }

    @Test func rejectedToolReturnsToIdleWithoutInventingAnOutcome() async {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12009, session: session, workingDirectory: OpenCodeProtocolFixture.directory)
        var iterator = await monitor.signals().makeAsyncIterator()
        let bound = HarnessSessionID("ses-fixture-1")
        let expected = [ParsedSignal(.monitoring(.live)), ParsedSignal(.bindSession(bound), session: bound),
            ParsedSignal(.status(.executionStarted), session: bound), ParsedSignal(.status(.resynchronized(.working)), session: bound),
            ParsedSignal(.status(.inputRequested), session: bound), ParsedSignal(.status(.inputProvided), session: bound),
            ParsedSignal(.status(.resynchronized(.idle)), session: bound), ParsedSignal(.monitoring(.lost))]
        var received: [ParsedSignal] = []
        while let signal = await iterator.next() {
            received.append(signal)
            if signal == ParsedSignal(.monitoring(.lost)) { break }
        }
        await monitor.stop()
        #expect(received == expected)
    }

    @Test func nextUserPromptInSameSessionRestartsWorkAfterOutcome() async {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12008, session: session, workingDirectory: OpenCodeProtocolFixture.directory)
        var iterator = await monitor.signals().makeAsyncIterator()
        let bound = HarnessSessionID("ses-fixture-1")
        let expected = [ParsedSignal(.monitoring(.live)), ParsedSignal(.bindSession(bound), session: bound),
            ParsedSignal(.status(.executionStarted), session: bound), ParsedSignal(.status(.resynchronized(.working)), session: bound),
            ParsedSignal(.status(.executionSucceeded), session: bound, outcome: "message:msg-fixture-2"),
            ParsedSignal(.status(.executionStarted), session: bound),
            ParsedSignal(.status(.resynchronized(.working)), session: bound),
            ParsedSignal(.status(.executionCancelled), session: bound, outcome: "event:evt-fixture-6"),
            ParsedSignal(.status(.resynchronized(.working)), session: bound), ParsedSignal(.monitoring(.lost))]
        var received: [ParsedSignal] = []
        while let signal = await iterator.next() {
            received.append(signal)
            if signal == ParsedSignal(.monitoring(.lost)) { break }
        }
        await monitor.stop()
        #expect(received == expected)
    }

    @Test func unboundOrDifferentSessionNeverAdoptsServerWideTraffic() async {
        for bound in [nil, HarnessSessionID("ses-fixture-2")] as [HarnessSessionID?] {
            let session = session(); defer { session.invalidateAndCancel() }
            let monitor = OpenCodeMonitor(port: 12001, session: session, boundSession: bound)
            var iterator = await monitor.signals().makeAsyncIterator()
            #expect(await iterator.next() == ParsedSignal(.monitoring(.live)))
            #expect(await iterator.next() == ParsedSignal(.monitoring(.lost)))
            await monitor.stop()
        }
    }

    @Test func reconnectBackoffDoublesCapsAndStopCancelsSleep() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let delays = Delays()
        let monitor = OpenCodeMonitor(port: 12004, session: session, boundSession: nil, sleep: { try await delays.sleep($0) })
        _ = await monitor.signals()
        for _ in 0..<200 {
            if await delays.values.count >= 6 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await delays.values == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(8)])
        await monitor.stop()
        let count = await delays.values.count
        try await Task.sleep(for: .milliseconds(20))
        #expect(await delays.values.count == count)
    }

    @Test func oversizedEventLosesMonitoringRatherThanSilentlySkippingAuthority() async {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12002, session: session)
        var iterator = await monitor.signals().makeAsyncIterator()
        #expect(await iterator.next() == ParsedSignal(.monitoring(.live)))
        #expect(await iterator.next() == ParsedSignal(.monitoring(.lost)))
        await monitor.stop()
    }

    @Test func stopDuringOpenStreamFinishesAndCannotRestart() async {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12005, session: session)
        var iterator = await monitor.signals().makeAsyncIterator()
        #expect(await iterator.next() == ParsedSignal(.monitoring(.live)))
        await monitor.stop()
        #expect(await iterator.next() == nil)
        var second = await monitor.signals().makeAsyncIterator()
        #expect(await second.next() == nil)
    }

    @Test func slowConsumerGetsAllAuthoritativeEventsInOrder() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12003, session: session, boundSession: HarnessSessionID("ses-fixture-1"), workingDirectory: OpenCodeProtocolFixture.directory)
        var iterator = await monitor.signals().makeAsyncIterator()
        #expect(await iterator.next() == ParsedSignal(.monitoring(.live)))
        try await Task.sleep(for: .milliseconds(50))
        for _ in 0..<150 {
            #expect(await iterator.next() == ParsedSignal(.status(.resynchronized(.working)), session: HarnessSessionID("ses-fixture-1")))
        }
        #expect(await iterator.next() == ParsedSignal(.monitoring(.lost)))
        await monitor.stop()
    }
    #else
    @Test func unavailablePublicStreamingAPIFailsClosedWithoutHTTP() async {
        let session = session(); defer { session.invalidateAndCancel() }
        let monitor = OpenCodeMonitor(port: 12001, session: session, workingDirectory: OpenCodeProtocolFixture.directory)
        var iterator = await monitor.signals().makeAsyncIterator()
        #expect(await iterator.next() == ParsedSignal(.monitoring(.unavailable)))
        #expect(await iterator.next() == nil)
        await monitor.stop()
    }
    #endif

    @Test func decoderMakesOversizeLossObservable() {
        var decoder = SSEDecoder(maximumEventBytes: 16)
        #expect(decoder.feed(Data("data: synthetic too large\n\ndata: ok\n\n".utf8)).map(\.data) == ["ok"])
        #expect(decoder.discardedEventCount == 1)
    }
}
