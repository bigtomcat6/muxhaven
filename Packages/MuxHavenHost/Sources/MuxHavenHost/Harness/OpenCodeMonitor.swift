import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore

/// One ordered consumer, explicit stop. Prompt candidates require same-instance root metadata.
public actor OpenCodeMonitor {
    private let port: Int
    private let session: URLSession
    private var turns: OpenCodeTurnState
    private let directory: String?
    private var identities: [HarnessSessionID: OpenCodeSessionMetadata] = [:]
    private var identityOrder: [HarnessSessionID] = []
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let startupSleep: @Sendable (Duration) async throws -> Void
    private var task: Task<Void, Never>?
    private var connectionTask: Task<Void, Error>?
    private var startupTimer: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var startupDeadline: ContinuousClock.Instant?
    private var stream: AsyncStream<ParsedSignal>?
    private var continuation: AsyncStream<ParsedSignal>.Continuation?
    private var stopped = false
    private enum StreamError: Error { case invalidResponse, oversizedEvent }

    /// An existing binding is a hint, revalidated before use; success still needs a captured prompt.
    public init(port: Int, session: URLSession, boundSession: HarnessSessionID? = nil, workingDirectory: String? = nil) {
        self.port = port; self.session = session; turns = OpenCodeTurnState(boundSession: boundSession)
        directory = workingDirectory
        sleep = { try await Task.sleep(for: $0) }
        now = { ContinuousClock.now }; startupSleep = { try await Task.sleep(for: $0) }
    }

    init(port: Int, session: URLSession, boundSession: HarnessSessionID?,
         sleep: @escaping @Sendable (Duration) async throws -> Void,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         startupSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.port = port; self.session = session; turns = OpenCodeTurnState(boundSession: boundSession); self.sleep = sleep
        directory = nil
        self.now = now; self.startupSleep = startupSleep
    }

    public func signals() -> AsyncStream<ParsedSignal> {
        if let stream { return stream }
        let pair = AsyncStream<ParsedSignal>.makeStream(bufferingPolicy: .bufferingOldest(128))
        stream = pair.stream
        continuation = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.stop() } }
        #if canImport(FoundationNetworking)
        // Swift 6.2 FoundationNetworking has no public URLSession.bytes(for:delegate:).
        pair.continuation.yield(ParsedSignal(.monitoring(.unavailable)))
        pair.continuation.finish()
        stopped = true
        #else
        if stopped { pair.continuation.finish() }
        else {
            let deadline = now() + .seconds(15)
            startupDeadline = deadline
            startupTimer = Task { [weak self, startupSleep, now] in
                do { try await startupSleep(max(.zero, now().duration(to: deadline))) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.startupExpired()
            }
            startupTask = startupTimer
            task = Task { await run() }
        }
        #endif
        return pair.stream
    }

    /// Returns only after every owned worker has exited; the session owner may
    /// invalidate its URLSession immediately afterwards. Concurrent callers join
    /// the same retained workers rather than treating cancellation as completion.
    public func stop() async {
        let workers = requestStop()
        await workers.run?.value
        _ = await workers.connection?.result
        await workers.timer?.value
        task = nil
        connectionTask = nil
        startupTask = nil
    }

    /// Internal worker shutdown must not join its own run task.
    private func requestStop() -> (run: Task<Void, Never>?, connection: Task<Void, Error>?, timer: Task<Void, Never>?) {
        let workers = (run: task, connection: connectionTask, timer: startupTask)
        stopped = true
        task?.cancel()
        connectionTask?.cancel()
        startupTask?.cancel()
        startupTimer?.cancel(); startupTimer = nil
        startupDeadline = nil
        continuation?.finish(); continuation = nil
        return workers
    }

    private func run() async {
        guard (1...65535).contains(port) else {
            _ = await deliver(ParsedSignal(.monitoring(.lost)))
            _ = requestStop(); return
        }
        var delay = Duration.milliseconds(500)
        while !stopped && !Task.isCancelled {
            let connection = Task { try await consume() }
            connectionTask = connection
            do {
                try await connection.value
                if !connection.isCancelled {
                    guard await reportLost() else { return }
                }
            } catch {
                // Only a pre-subscription refusal may wait for the single startup deadline.
                if !connection.isCancelled && !(startupDeadline.map { now() < $0 } == true
                     && (error as? URLError)?.code == .cannotConnectToHost) {
                    guard await reportLost() else { return }
                }
            }
            connectionTask = nil
            guard !stopped && !Task.isCancelled else { return }
            do { try await sleep(delay) } catch { return }
            delay = min(delay * 2, .seconds(8))
        }
    }

    private func reportLost() async -> Bool {
        turns.transportLost()
        startupDeadline = nil
        startupTimer?.cancel(); startupTimer = nil
        guard !stopped && !Task.isCancelled else { return false }
        return await deliver(ParsedSignal(.monitoring(.lost)))
    }

    private func startupExpired() async {
        guard !stopped, let deadline = startupDeadline, now() >= deadline else { return }
        let timer = startupTimer
        startupTimer = nil
        let connection = connectionTask
        _ = await reportLost()
        timer?.cancel()
        connection?.cancel()
    }

    private func consume() async throws {
        #if !canImport(FoundationNetworking)
        try Task.checkCancellation()
        guard !stopped else { return }
        let url = URL(string: "http://127.0.0.1:\(port)\(OpenCodeAdapter.eventPath)")!
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoOpenCodeRedirects())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType == "text/event-stream", http.url == url else { throw StreamError.invalidResponse }
        try Task.checkCancellation()
        guard !stopped else { return }
        if let deadline = startupDeadline, now() >= deadline {
            await startupExpired()
            throw StreamError.invalidResponse
        }
        startupDeadline = nil
        startupTimer?.cancel(); startupTimer = nil
        guard await deliver(ParsedSignal(.monitoring(.live))) else { return }
        var decoder = SSEDecoder()
        for try await byte in bytes {
            try Task.checkCancellation()
            if stopped { return }
            let events = decoder.feed(Data([byte]))
            guard decoder.discardedEventCount == 0 else { throw StreamError.oversizedEvent }
            for event in events {
                guard let observation = OpenCodeAdapter.observation(Data(event.data.utf8)),
                      let id = observation.session else { continue }
                if case .prompt(_, let message, let created) = observation {
                    guard turns.needsPrompt(message, created: created) else { continue }
                } else if id != turns.boundSession { continue }
                // The reader awaits one bounded lookup: later events cannot overtake binding.
                let identity = try await identity(for: id)
                try Task.checkCancellation()
                guard !stopped else { return }
                guard identity.isRoot else { continue }
                for signal in try turns.apply(observation) {
                    guard await deliver(signal) else { return }
                }
            }
        }
        // /session/status is documented, but no captured response establishes snapshot semantics.
        #endif
    }

    private func identity(for id: HarnessSessionID) async throws -> OpenCodeSessionMetadata {
        if let known = identities[id] { return known }
        let identity = try await OpenCodeSessionMetadata.load(id, port: port, session: session, directory: directory)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        // Eviction only causes another authoritative lookup; it never promotes an unknown session.
        if identityOrder.count == 128 { identities.removeValue(forKey: identityOrder.removeFirst()) }
        identityOrder.append(id); identities[id] = identity
        return identity
    }

    private func deliver(_ signal: ParsedSignal) async -> Bool {
        while !stopped && !Task.isCancelled, let continuation {
            switch continuation.yield(signal) {
            case .enqueued: return true
            case .terminated: return false
            case .dropped:
                // bufferingOldest keeps the queue unchanged: retain and retry this exact signal.
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return false }
            @unknown default: return false
            }
        }
        return false
    }
}
