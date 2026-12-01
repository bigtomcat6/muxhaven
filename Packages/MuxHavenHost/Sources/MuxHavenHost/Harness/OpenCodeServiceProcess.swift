#if canImport(Darwin)
import Foundation
import Dispatch
import Darwin
import MuxHavenCore

/// All mutable descriptors, waiters, health state, signals and waitpid calls
/// belong to `queue`. The unreaped child reserves its PID until this same queue
/// consumes its exit.
final class OpenCodeServiceProcess: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MuxHaven.opencode-service-process")
    private let password = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
    private var pid: pid_t = 0
    private var input: Int32 = -1
    private var output: DispatchSourceRead?
    private var errors: DispatchSourceRead?
    private var childExit: DispatchSourceProcess?
    private var line = Data()
    private var errorTail = Data()
    private var readiness: Result<URL, OpenCodeServiceError>?
    private var healthResult: Result<OpenCodeServiceEndpoint, OpenCodeServiceError>?
    private var healthWaiters: [CheckedContinuation<OpenCodeServiceEndpoint, any Error>] = []
    private var healthRequest: OpenCodeServicePreparedRequest?
    private var startupVersion: String?
    private var startupDeadline: ContinuousClock.Instant?
    private var stopWaiters: [CheckedContinuation<Void, any Error>] = []
    private var stopping = false
    private var privateEndpoint: OpenCodeServiceEndpoint?
    private var keepReaperAlive: OpenCodeServiceProcess?
    let exited: AsyncStream<Int32>
    private let exitContinuation: AsyncStream<Int32>.Continuation

    private init() {
        let pair = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        exited = pair.stream; exitContinuation = pair.continuation
    }

    var endpoint: OpenCodeServiceEndpoint { queue.sync { privateEndpoint! } }
    var retainedOutputBytes: Int { queue.sync { line.count + errorTail.count } }
    /// The exact owned child still serves the verified endpoint. A token lookup
    /// must pass this before it can expose a service generation.
    var isLive: Bool { queue.sync { pid > 0 && !stopping && privateEndpoint != nil } }

    static func start(snapshot: OpenCodeServiceSnapshot,
                      agentMessage: OpenCodeAgentMessageBinding? = nil,
                      until deadline: ContinuousClock.Instant) async throws -> OpenCodeServiceProcess {
        let owner = OpenCodeServiceProcess()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                    owner.queue.async {
                        do { try owner.spawn(snapshot: snapshot, agentMessage: agentMessage, deadline: deadline); c.resume() }
                        catch { c.resume(throwing: error) }
                    }
                }
                // Readiness starts the health request on the owner queue below.
                // The caller observes only that outcome; it never starts the request.
                let endpoint = try await owner.health()
                // Final admission on the owner queue: a success memoized before an
                // early child exit, stop or cancellation must not publish a dead
                // endpoint to a caller that was held before resuming.
                try owner.admitStart(endpoint, cancelled: Task.isCancelled)
                return owner
            } onCancel: {
                owner.queue.async { owner.completeReady(.failure(.cancelled)); owner.beginStop() }
            }
        } catch {
            try await owner.stop()
            throw (error as? OpenCodeServiceError) ?? .unavailable
        }
    }

    private func spawn(snapshot: OpenCodeServiceSnapshot,
                       agentMessage: OpenCodeAgentMessageBinding?,
                       deadline: ContinuousClock.Instant) throws {
        guard !stopping else { throw OpenCodeServiceError.cancelled }
        guard .now < deadline else { throw OpenCodeServiceError.startupTimedOut }
        if let agentMessage {
            guard OpenCodeAgentMessageSocket.isValid(agentMessage.socketURL),
                  !agentMessage.token.isEmpty, agentMessage.token.utf8.count <= 512,
                  agentMessage.token.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw OpenCodeServiceError.invalidRequest
            }
        }
        try snapshot.runtime.validateExecutable()
        var pipes: [[Int32]] = []
        var adopted = false
        defer { if !adopted { for pair in pipes { for fd in pair { close(fd) } } } }
        for _ in 0..<3 {
            var pair: [Int32] = [0, 0]
            guard pipe(&pair) == 0 else { throw OpenCodeServiceError.unavailable }
            pipes.append(pair)
            for fd in pair { guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw OpenCodeServiceError.unavailable } }
        }
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw OpenCodeServiceError.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw OpenCodeServiceError.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[0][0], STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[1][1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[2][1], STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, snapshot.workingDirectory) == 0 else { throw OpenCodeServiceError.unavailable }
        let path = snapshot.runtime.executable.path
        let arguments: [String] = [path, "serve", "--stdio", "--hostname", "127.0.0.1", "--port", "0"]
        let args = arguments.map { strdup($0) }
        var environment = snapshot.serverEnvironment
        // The snapshot intentionally drops every inherited MUXHAVEN_* value.
        // Only this owning Host may re-add the dedicated peer socket and the
        // fresh credential for this exact service generation.
        if let agentMessage {
            environment[MuxHavenEnvironment.agentMessagingSocket] = agentMessage.socketURL.path
            environment[MuxHavenEnvironment.agentMessagingToken] = agentMessage.token
        }
        environment["OPENCODE_PASSWORD"] = password; environment["OPENCODE_SERVER_PASSWORD"] = password
        let values = environment.map { strdup($0.key + "=" + $0.value) }
        defer { for value in args + values { free(value) } }
        guard (args + values).allSatisfy({ $0 != nil }) else { throw OpenCodeServiceError.unavailable }
        var argv = args + [nil], envp = values + [nil], created: pid_t = 0
        guard posix_spawn(&created, path, &actions, &attributes, &argv, &envp) == 0 else { throw OpenCodeServiceError.unavailable }
        pid = created; input = pipes[0][1]
        // Health uses the exact startup version and deadline of this child, so a
        // later caller never gets to extend or shorten the startup budget.
        startupVersion = snapshot.runtime.version; startupDeadline = deadline
        close(pipes[0][0]); close(pipes[1][1]); close(pipes[2][1]); adopted = true
        keepReaperAlive = self
        output = reader(pipes[1][0], isError: false)
        errors = reader(pipes[2][0], isError: true)
        let source = DispatchSource.makeProcessSource(identifier: created, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in self?.reap() }; childExit = source; source.resume()
        let delay = max(0, Self.seconds(ContinuousClock.now.duration(to: deadline)))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, healthResult == nil else { return }
            completeReady(.failure(.startupTimedOut)); failHealth(.startupTimedOut); beginStop()
        }
    }

    private func reader(_ fd: Int32, isError: Bool) -> DispatchSourceRead {
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self, weak source] in
            guard let self else { source?.cancel(); return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            // Bound each turn so floods cannot starve the reaper or stop timers.
            for _ in 0..<16 {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
                guard count > 0 else { source?.cancel(); return }
                if isError {
                    errorTail.append(contentsOf: buffer.prefix(count))
                    if errorTail.count > 16_384 { errorTail = errorTail.suffix(16_384) }
                } else if readiness == nil {
                    line.append(contentsOf: buffer.prefix(count))
                    if let newline = line.firstIndex(of: 10) {
                        struct Ready: Decodable { let url: URL }
                        do {
                            guard newline <= 16_384 else { throw OpenCodeServiceError.unavailable }
                            let url = try JSONDecoder().decode(Ready.self, from: line.prefix(upTo: newline)).url
                            try OpenCodeServiceWire.validateEndpointURL(url)
                            completeReady(.success(url))
                        } catch { completeReady(.failure(.unavailable)); beginStop() }
                        line.removeAll(keepingCapacity: false)
                    } else if line.count > 16_384 { line.removeAll(); completeReady(.failure(.unavailable)); beginStop() }
                }
            }
        }
        source.resume(); return source
    }

    /// The caller only observes the one-shot health outcome. The validated
    /// readiness URL starts that request on `queue`, so an unscheduled or
    /// suspended caller cannot delay the startup health check.
    private func health() async throws -> OpenCodeServiceEndpoint {
        try await withCheckedThrowingContinuation { c in
            queue.async { [self] in
                if let healthResult { c.resume(with: healthResult.mapError { $0 as any Error }) }
                else if let readiness, case .failure(let error) = readiness { c.resume(throwing: error) }
                else { healthWaiters.append(c) }
            }
        }
    }

    /// Final admission on the owner queue. A caller that was held after the
    /// health result arrived still fails closed when its exact child has
    /// exited, is stopping, or the caller was cancelled.
    private func admitStart(_ endpoint: OpenCodeServiceEndpoint, cancelled: Bool) throws {
        var failure: OpenCodeServiceError?
        queue.sync {
            if cancelled { failure = .cancelled }
            else if stopping || pid <= 0 || privateEndpoint != endpoint { failure = .unavailable }
        }
        if let failure { throw failure }
        // Cancellation can race while queue.sync waits for a busy owner queue.
        if Task.isCancelled { throw OpenCodeServiceError.cancelled }
    }

    private func completeReady(_ result: Result<URL, OpenCodeServiceError>) {
        guard readiness == nil else { return }
        readiness = result
        switch result {
        case .success(let url): startHealth(url)
        case .failure(let error): failHealth(error)
        }
    }

    /// Health starts at most once, from the validated readiness URL, and its
    /// result is memoized so an early failure is never lost before a waiter joins.
    /// The request built from that validated URL is submitted synchronously here,
    /// on the owner queue, so startup health never waits for a new task to be scheduled.
    private func startHealth(_ url: URL) {
        guard healthRequest == nil, healthResult == nil else { return }
        guard let version = startupVersion, let deadline = startupDeadline else {
            failHealth(.unavailable)
            return
        }
        let endpoint = OpenCodeServiceEndpoint(url: url, password: password)
        do {
            let parts = try Self.requestParts(endpoint: endpoint, path: "/api/info", method: "GET", until: deadline)
            let prepared = OpenCodeServicePreparedRequest(request: parts.request, expectedURL: parts.url,
                                                          configuration: parts.configuration) { [self] response in
                let result = response
                    .mapError { ($0 as? OpenCodeServiceError) ?? .unavailable }
                    .flatMap { data -> Result<OpenCodeServiceEndpoint, OpenCodeServiceError> in
                        struct Health: Decodable { let version: String }
                        do {
                            guard try JSONDecoder().decode(Health.self, from: data).version == version else {
                                throw OpenCodeServiceError.unsupported
                            }
                            return .success(endpoint)
                        } catch {
                            return .failure((error as? OpenCodeServiceError) ?? .unavailable)
                        }
                    }
                queue.async { [self] in finishHealth(result) }
            }
            healthRequest = prepared
            prepared.submit()
        } catch {
            failHealth((error as? OpenCodeServiceError) ?? .unavailable)
        }
    }

    /// Completes health once. The endpoint becomes observable only for a
    /// verified result that arrived within the original startup deadline, while
    /// the exact child is still owned and not stopping. Any failure owns the
    /// immediate stop on this queue; the caller only joins the cleanup later.
    private func finishHealth(_ result: Result<OpenCodeServiceEndpoint, OpenCodeServiceError>) {
        guard healthResult == nil else { return }
        let effective: Result<OpenCodeServiceEndpoint, OpenCodeServiceError>
        switch result {
        case .success(let endpoint):
            if let deadline = startupDeadline, ContinuousClock.now >= deadline {
                effective = .failure(.startupTimedOut)
            } else if pid > 0 && !stopping {
                effective = .success(endpoint)
            } else {
                effective = .failure(.unavailable)
            }
        case .failure:
            effective = result
        }
        healthResult = effective
        healthRequest = nil
        if case .success(let endpoint) = effective { privateEndpoint = endpoint }
        if case .failure = effective { beginStop() }
        let waiters = healthWaiters; healthWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: effective.mapError { $0 as any Error }) }
    }

    /// Failure, cancellation, child exit and the startup deadline all complete
    /// the in-flight health request instead of leaving its callers suspended.
    private func failHealth(_ error: OpenCodeServiceError) {
        healthRequest?.cancel(); healthRequest = nil
        finishHealth(.failure(error))
    }

    func stop() async throws {
        try await withCheckedThrowingContinuation { c in
            queue.async { [self] in
                guard pid > 0 else { c.resume(); return }
                stopWaiters.append(c); beginStop()
            }
        }
    }

    /// Used by owner teardown without blocking its actor; the retained reaper joins exit.
    func closeLease() { queue.async { [self] in beginStop() } }

    private func beginStop() {
        guard !stopping else { return }
        stopping = true
        completeReady(.failure(.cancelled))
        failHealth(.cancelled)
        guard pid > 0 else { return }
        if input >= 0 { close(input); input = -1 }
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.signalOwned(SIGTERM) }
        queue.asyncAfter(deadline: .now() + 4) { [weak self] in self?.signalOwned(SIGKILL) }
    }

    private func signalOwned(_ signal: Int32) {
        guard pid > 0 else { return }
        // PID cannot be reused: waitpid is serialized with this call on this queue.
        if kill(pid, signal) != 0 && errno != ESRCH {
            FileHandle.standardError.write(Data("MuxHaven: owned OpenCode service signal failed\n".utf8))
        }
    }

    private func reap() {
        guard pid > 0 else { return }
        var status: Int32 = 0, result: pid_t
        repeat { result = waitpid(pid, &status, 0) } while result < 0 && errno == EINTR
        let reaped = result == pid
        pid = 0
        if input >= 0 { close(input); input = -1 }
        output?.cancel(); output = nil; errors?.cancel(); errors = nil; childExit?.cancel(); childExit = nil
        completeReady(.failure(.unavailable))
        failHealth(.unavailable)
        let code = status & 0x7f == 0 ? (status >> 8) & 0xff : -(status & 0x7f)
        exitContinuation.yield(code); exitContinuation.finish()
        let waiters = stopWaiters; stopWaiters.removeAll()
        for waiter in waiters {
            if reaped { waiter.resume() } else { waiter.resume(throwing: OpenCodeServiceError.unavailable) }
        }
        keepReaperAlive = nil
    }

    func interrupt(_ root: HarnessSessionID, until deadline: ContinuousClock.Instant) async throws -> Bool {
        let prepared = try prepareInterrupt(root, until: deadline)
        defer { prepared.cancel() }
        prepared.submit()
        return try await finishInterrupt(prepared)
    }

    /// Builds the authenticated, redirect-rejecting request and its task without
    /// starting network work. The owner resumes the task only after admitting the
    /// irreversible submission.
    func prepareInterrupt(_ root: HarnessSessionID,
                          until deadline: ContinuousClock.Instant) throws -> OpenCodeServicePreparedRequest {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard !root.rawValue.isEmpty, let component = root.rawValue.addingPercentEncoding(withAllowedCharacters: unreserved) else { throw OpenCodeServiceError.invalidRequest }
        let parts = try Self.requestParts(endpoint: endpoint, path: "/api/session/" + component + "/interrupt",
                                          method: "POST", until: deadline)
        return OpenCodeServicePreparedRequest(request: parts.request, expectedURL: parts.url,
                                              configuration: parts.configuration)
    }

    func finishInterrupt(_ prepared: OpenCodeServicePreparedRequest) async throws -> Bool {
        struct Result: Decodable { let interrupted: Bool }
        let data = try await prepared.response()
        return try JSONDecoder().decode(Result.self, from: data).interrupted
    }

    /// Builds one authenticated peer-answer reply without starting network work.
    /// The caller submits only after its final live lease/root and pending
    /// membership check, so a release cannot be followed by a stale POST.
    func prepareAgentMessageQuestionReply(_ root: HarnessSessionID, formID: String,
                                          body: Data,
                                          until deadline: ContinuousClock.Instant) throws -> OpenCodeServicePreparedRequest {
        guard body.count <= AgentMessagingProtocol.maximumRequestBytes else {
            throw OpenCodeServiceError.invalidRequest
        }
        let rootComponent = try Self.pathComponent(root.rawValue)
        let formComponent = try Self.pathComponent(formID)
        let parts = try Self.requestParts(
            endpoint: endpoint,
            path: "/api/session/" + rootComponent + "/form/" + formComponent + "/reply",
            method: "POST", body: body, until: deadline
        )
        return OpenCodeServicePreparedRequest(
            request: parts.request, expectedURL: parts.url,
            configuration: parts.configuration, headersOnly: true,
            acceptedStatuses: [204]
        )
    }

    func prepareAgentMessagePermissionReply(_ root: HarnessSessionID, requestID: String,
                                            body: Data,
                                            until deadline: ContinuousClock.Instant) throws -> OpenCodeServicePreparedRequest {
        guard body.count <= AgentMessagingProtocol.maximumRequestBytes else {
            throw OpenCodeServiceError.invalidRequest
        }
        let rootComponent = try Self.pathComponent(root.rawValue)
        let requestComponent = try Self.pathComponent(requestID)
        let parts = try Self.requestParts(
            endpoint: endpoint,
            path: "/api/session/" + rootComponent + "/permission/" + requestComponent + "/reply",
            method: "POST", body: body, until: deadline
        )
        return OpenCodeServicePreparedRequest(
            request: parts.request, expectedURL: parts.url,
            configuration: parts.configuration, headersOnly: true,
            acceptedStatuses: [204]
        )
    }

    private static func pathComponent(_ value: String) throws -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard !value.isEmpty,
              let component = value.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw OpenCodeServiceError.invalidRequest
        }
        return component
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// Immutable delegate: all redirects are rejected before forwarding authentication.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    }

    private struct RequestParts {
        let request: URLRequest
        let url: URL
        let configuration: URLSessionConfiguration
    }

    private static func requestParts(endpoint: OpenCodeServiceEndpoint, path: String,
                                     method: String, body: Data? = nil,
                                     until deadline: ContinuousClock.Instant) throws -> RequestParts {
        let remaining = seconds(ContinuousClock.now.duration(to: deadline))
        guard remaining > 0 else { throw OpenCodeServiceError.startupTimedOut }
        try OpenCodeServiceWire.validateEndpointURL(endpoint.url)
        guard path.hasPrefix("/"), !path.hasPrefix("//"), var components = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false) else { throw OpenCodeServiceError.invalidRequest }
        components.percentEncodedPath = path
        guard let url = components.url else { throw OpenCodeServiceError.invalidRequest }
        var request = URLRequest(url: url, timeoutInterval: min(remaining, 2))
        request.httpMethod = method
        request.setValue("Basic " + Data(("opencode:" + endpoint.password).utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = min(remaining, 2)
        return RequestParts(request: request, url: url, configuration: configuration)
    }

    static func request(endpoint: OpenCodeServiceEndpoint, path: String, method: String = "GET", until deadline: ContinuousClock.Instant) async throws -> Data {
        let parts = try requestParts(endpoint: endpoint, path: path, method: method, until: deadline)
        let session = URLSession(configuration: parts.configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: parts.request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == parts.url else { throw OpenCodeServiceError.unavailable }
        var result = Data()
        for try await byte in bytes {
            guard result.count < 16_384 else { throw OpenCodeServiceError.unavailable }
            result.append(byte)
        }
        return result
    }
}

/// A prepared bounded HTTP request whose task is started only by the admitted
/// synchronous submission. Interrupt awaits `response()`; startup health uses
/// the optional one-shot completion so it submits from the owner queue without
/// creating a Swift task. Redirects stay rejected, the request deadline and
/// Basic authentication are unchanged, and the decoded response remains bounded.
final class OpenCodeServicePreparedRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let request: URLRequest
    private let expectedURL: URL
    private var session: URLSession!
    private var task: URLSessionDataTask!
    private var buffer = Data()
    private var responseFailure: (any Error)?
    private let headersOnly: Bool
    /// When set, a headers-only request accepts exactly these statuses. Other
    /// statuses surface as `OpenCodeV2TransportError.httpStatus` rather than a
    /// generic service failure, so a settled form (409) or missing permission
    /// (404) is a definite non-success and never an ambiguous outcome.
    private let acceptedStatuses: Set<Int>?
    private var receivedAcceptedHeaders = false
    private var completed: Result<Data, any Error>?
    private var continuation: CheckedContinuation<Data, any Error>?
    /// Optional one-shot observer used by startup health, which must not create
    /// a Swift task just to await the same bounded request. Interrupt keeps
    /// using `response()`.
    private let completion: (@Sendable (Result<Data, any Error>) -> Void)?
    private var deliveredCompletion = false
    private var submitted = false

    init(request: URLRequest, expectedURL: URL, configuration: URLSessionConfiguration,
         headersOnly: Bool = false, acceptedStatuses: Set<Int>? = nil,
         completion: (@Sendable (Result<Data, any Error>) -> Void)? = nil) {
        self.request = request
        self.expectedURL = expectedURL
        self.headersOnly = headersOnly
        self.acceptedStatuses = acceptedStatuses
        self.completion = completion
        super.init()
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        task = session.dataTask(with: request)
    }

    /// Synchronous local submission starts the already-prepared task; it never
    /// waits for a response. Callers submit from the queue or lock that owns
    /// their irreversible submission decision.
    func submit() {
        lock.withLock {
            guard !submitted else { return }
            submitted = true
            task.resume()
        }
    }

    func response() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let existing: Result<Data, any Error>? = lock.withLock {
                    if let completed { return completed }
                    self.continuation = continuation
                    return nil
                }
                if let existing { continuation.resume(with: existing) }
            }
        } onCancel: {
            cancel()
        }
    }

    func cancel() {
        lock.lock()
        if completed == nil { completed = .failure(OpenCodeServiceError.unavailable) }
        let result: Result<Data, any Error> = completed ?? .failure(OpenCodeServiceError.unavailable)
        let callback = continuation
        continuation = nil
        let completion = takeCompletion()
        let session = session
        lock.unlock()
        session?.invalidateAndCancel()
        if let callback { callback.resume(throwing: OpenCodeServiceError.unavailable) }
        // Invalidation normally yields `didComplete`, but settling the optional
        // observer here guarantees startup health cannot wait on that callback.
        if let completion { completion(result) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if headersOnly {
            if let http = response as? HTTPURLResponse, http.url == expectedURL {
                let accepted = acceptedStatuses.map { $0.contains(http.statusCode) }
                    ?? (200..<300).contains(http.statusCode)
                if accepted {
                    lock.withLock { receivedAcceptedHeaders = true }
                } else {
                    recordFailure(OpenCodeV2TransportError.httpStatus(http.statusCode))
                }
            } else {
                recordFailure(OpenCodeV2TransportError.invalidResponse)
            }
            // A peer receipt acknowledges headers only. Never read a body.
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == expectedURL else {
            recordFailure(OpenCodeServiceError.unavailable)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflow: Bool = lock.withLock {
            guard completed == nil, responseFailure == nil else { return false }
            guard buffer.count + data.count <= 16_384 else { return true }
            buffer.append(data)
            return false
        }
        if overflow { recordFailure(OpenCodeServiceError.unavailable) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let result: Result<Data, any Error>
        if let completed {
            result = completed
        } else if let responseFailure {
            result = .failure(responseFailure)
        } else if receivedAcceptedHeaders {
            result = .success(Data())
        } else if headersOnly {
            result = .failure(error ?? OpenCodeV2TransportError.invalidResponse)
        } else if let error {
            result = .failure((error as? OpenCodeServiceError) ?? .unavailable)
        } else {
            result = .success(buffer)
        }
        completed = result
        let callback = continuation
        continuation = nil
        let completion = takeCompletion()
        lock.unlock()
        session.invalidateAndCancel()
        if let callback { callback.resume(with: result) }
        if let completion { completion(result) }
    }

    /// Caller holds `lock`. The async and callback observers are independent,
    /// and each is delivered at most once even when cancellation races completion.
    private func takeCompletion() -> (@Sendable (Result<Data, any Error>) -> Void)? {
        guard let completion, !deliveredCompletion else { return nil }
        deliveredCompletion = true
        return completion
    }

    private func recordFailure(_ error: any Error) {
        let cancelTask: Bool = lock.withLock {
            guard completed == nil, responseFailure == nil else { return false }
            responseFailure = error
            return submitted
        }
        if cancelTask { task.cancel() }
    }
}
#endif
