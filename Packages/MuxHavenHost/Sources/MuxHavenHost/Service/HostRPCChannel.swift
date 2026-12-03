#if canImport(Darwin)
import Foundation
import MuxHavenCore

final class HostRPCChannel: @unchecked Sendable {
    let socket: HostSocketConnection
    // Maps are protected by lock. The recursive read gate orders registration/send/cancel;
    // a synchronous send failure may complete its read before send returns. No await holds it.
    private let lock = NSLock()
    private let repositoryGate = NSRecursiveLock()
    private struct RepositoryWaiter {
        let continuation: CheckedContinuation<HostResponse, any Error>
        let timeout: Task<Void, Never>
        let control: RepositoryReadControl
    }
    private var repositoryPending: [UUID: RepositoryWaiter] = [:]
    private struct PassiveWaiter {
        let continuation: CheckedContinuation<HostResponse, any Error>
        let timeout: Task<Void, Never>
        let generation: UUID?
    }
    /// At most one owner-qualified passive read per request ID; bounded in count
    /// so a repeated Settings refresh cannot accumulate waiters.
    private var passivePending: [UUID: PassiveWaiter] = [:]
    private static let passivePendingLimit = 4
    private var worktreePayloads: [UUID: (UUID?, WorktreeCreation)] = [:]
    private struct PendingAttempt {
        let generation: UUID?
        let operation: HostRequest.Operation
        let token: UUID
        var waiters: [CheckedContinuation<HostResponse, any Error>]
        var stream: AsyncStream<HostResponse>.Continuation?
        var timeout: Task<Void, Never>?
    }
    private var pending: [UUID: PendingAttempt] = [:]
    private var streams: [UUID: AsyncStream<HostResponse>.Continuation] = [:]
    /// Sleep seam for ordinary attempt deadlines; tests drive a gate instead of waiting.
    private let timeoutWait: @Sendable (Duration) async throws -> Void
    var isClosed: Bool { socket.isClosed }
    func pendingCallerCount(for id: UUID) -> Int { lock.withLock { pending[id]?.waiters.count ?? 0 } }

    init(paths: HostServicePaths,
         timeoutWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
        self.timeoutWait = timeoutWait
        socket = try HostSocketConnection.connect(paths: paths)
        socket.start(onFrame: { [weak self] data in self?.receive(data) }, onClose: { [weak self] in self?.failed() })
    }

    func request(_ request: HostRequest, stream: AsyncStream<HostResponse>.Continuation? = nil, cancellation: OpenCodeTabCancellation? = nil) async throws -> HostResponse {
        guard request.operation.isWorktreeMutation else { return try await ordinaryRequest(request, stream: stream, cancellation: cancellation) }
        return try await withTaskCancellationHandler { try await ordinaryRequest(request, stream: stream, cancellation: cancellation) } onCancel: {
            self.repositoryGate.withLock {
                guard self.lock.withLock({
                    guard case .createWorktree(let payload) = request.operation,
                          let registered = self.worktreePayloads[request.id] else { return false }
                    return registered.0 == request.generation && registered.1 == payload && self.pending[request.id] != nil
                }) else { return }
                do { try self.socket.send(HostRequest(generation: request.generation, operation: .cancel(request.id))) }
                catch { self.socket.close() }
            }
        }
    }
    private func ordinaryRequest(_ request: HostRequest, stream: AsyncStream<HostResponse>.Continuation?, cancellation: OpenCodeTabCancellation?) async throws -> HostResponse {
        if case .createWorktree(let payload) = request.operation {
            if Task.isCancelled { throw RepositoryProblem.cancelled }
            guard [payload.sourceDirectory, payload.destination, payload.newBranch, payload.baseCommit].reduce(0, { $0 + $1.utf8.count }) <= 262_144 else { throw RepositoryProblem.tooLarge }
            let bytes = try JSONEncoder().encode(request)
            guard bytes.count <= 524_288 else { throw RepositoryProblem.tooLarge }
            let same = lock.withLock { () -> Bool in
                if let old = worktreePayloads[request.id] { return old.0 == request.generation && old.1 == payload }
                return true
            }
            guard same else { throw RepositoryProblem.invalidRequest }
        }
        return try await withCheckedThrowingContinuation { continuation in
            guard cancellation?.isCancelled != true else { continuation.resume(throwing: TerminalHostError.openCodeTabs(.cancelled)); return }
            let token = UUID()
            repositoryGate.withLock {
                if request.operation.isWorktreeMutation, Task.isCancelled { continuation.resume(throwing: RepositoryProblem.cancelled); return }
                let first = lock.withLock { () -> Bool? in
                    guard !socket.isClosed, repositoryPending[request.id] == nil,
                          (pending[request.id]?.waiters.count ?? 0) < 128 else { return nil }
                    if var existing = pending[request.id] {
                        // A coalesced retry must be the same semantic operation on the
                        // same generation. A stream cannot be shared with a caller that
                        // expects a single response.
                        guard stream == nil, existing.stream == nil,
                              existing.operation == request.operation,
                              existing.generation == request.generation else {
                            continuation.resume(throwing: failure("register.collision", request: request))
                            return false
                        }
                        existing.waiters.append(continuation)
                        pending[request.id] = existing
                        return false
                    }
                    guard streams[request.id] == nil else { return nil }
                    if case .createWorktree(let payload) = request.operation {
                        if let old = worktreePayloads[request.id], old.0 != request.generation || old.1 != payload {
                            continuation.resume(throwing: RepositoryProblem.invalidRequest); return false
                        }
                        guard worktreePayloads[request.id] != nil || worktreePayloads.count < 128 else {
                            continuation.resume(throwing: RepositoryProblem.busy); return false
                        }
                        worktreePayloads[request.id] = (request.generation, payload)
                    } else if worktreePayloads[request.id] != nil { return nil }
                    pending[request.id] = PendingAttempt(
                        generation: request.generation, operation: request.operation,
                        token: token, waiters: [continuation], stream: stream
                    )
                    if let stream { streams[request.id] = stream }
                    return true
                }
                guard let first else { continuation.resume(throwing: failure("register.unavailable", request: request)); return }
                guard first else { return } // One transmission, every coalesced caller receives its result.
                do { try socket.send(request) }
                catch {
                    _ = failure("request.sendFailed", request: request)
                    socket.close()
                }
                // Recovery may perform two bounded login probes and a read-only history check.
                // A surface switch can run two 15-second readiness periods, tab restoration
                // and the commit after dispatch, so it gets its own bound. Expiry reports an
                // unconfirmed outcome without closing the shared channel.
                let timeout: Int
                if case .createWorktree = request.operation { timeout = 90 }
                else if case .recover = request.operation { timeout = 60 }
                else if case .switchSurface = request.operation { timeout = 120 }
                else if case .openCodeAutomation(let automation, _) = request.operation,
                        automation.requiresExtendedDeadline { timeout = 120 }
                else { timeout = 30 }
                let timeoutWait = self.timeoutWait
                let timer = Task { [weak self] in
                    do { try await timeoutWait(.seconds(timeout)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.expire(request.id, token: token)
                }
                let installed = lock.withLock { () -> Bool in
                    guard var attempt = pending[request.id], attempt.token == token else { return false }
                    attempt.timeout = timer
                    pending[request.id] = attempt
                    return true
                }
                if !installed { timer.cancel() }
            }
        }
    }

    /// Only the attempt that registered the deadline may close the socket. A late
    /// timer from a completed attempt cannot terminate a replacement with the same id.
    /// A switch deadline reports an unconfirmed post-dispatch outcome: the Host may
    /// still commit, so abandoning the waiter must not end the shared connection.
    private func expire(_ id: UUID, token: UUID) {
        let expired = lock.withLock { () -> PendingAttempt? in
            guard let attempt = pending[id], attempt.token == token else { return nil }
            return pending.removeValue(forKey: id)
        }
        guard let expired else { return }
        let context = expired.operation.failureContext
        HostFailureDiagnostics.record("request.deadline", operation: context.name, role: .client,
                                      request: id, connection: socket.id, terminal: context.terminal,
                                      attachment: context.attachment, generation: expired.generation)
        expired.timeout?.cancel()
        if case .switchSurface = expired.operation {
            for waiter in expired.waiters { waiter.resume(throwing: TerminalHostError.surfaceSwitchOutcomeUnknown) }
            return
        }
        for waiter in expired.waiters { waiter.resume(throwing: TerminalHostError.notRunning) }
        socket.close()
    }

    /// Repository deadlines/cancellation complete only their continuation, never a healthy
    /// socket. Ordinary create/recover/request timeout behavior is intentionally unchanged.
    func requestRepository(_ request: HostRequest) async throws -> HostResponse {
        if Task.isCancelled { throw RepositoryProblem.cancelled }
        let rawBytes: Int
        switch request.operation {
        case .worktrees(let directory), .repositorySnapshot(let directory): rawBytes = directory.utf8.count
        case .repositoryDiff(let directory, let path, _): rawBytes = directory.utf8.count + path.utf8.count
        default: throw RepositoryProblem.invalidRequest
        }
        guard rawBytes <= 262_144 else { throw RepositoryProblem.tooLarge }
        let encoded: Data
        do { encoded = try JSONEncoder().encode(request) }
        catch { throw RepositoryProblem.invalidRequest }
        guard encoded.count <= 524_288 else { throw RepositoryProblem.tooLarge }
        let id = request.id, generation = request.generation, control = RepositoryReadControl()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                repositoryGate.withLock {
                    if let problem = control.problem { continuation.resume(throwing: problem); return }
                    let failure = lock.withLock { () -> RepositoryProblem? in
                        guard !socket.isClosed else { return .changed }
                        guard repositoryPending.count < 18 else { return .busy }
                        guard repositoryPending[id] == nil, pending[id] == nil, streams[id] == nil else { return .invalidRequest }
                        let timer = Task { [weak self] in
                            do { try await Task.sleep(for: .seconds(10)) } catch { return }
                            control.stop(.timedOut)
                            self?.finishRepositoryRead(id, generation: generation, problem: control.problem ?? .timedOut, cancel: true)
                        }
                        repositoryPending[id] = RepositoryWaiter(continuation: continuation, timeout: timer, control: control)
                        return nil
                    }
                    if let failure { continuation.resume(throwing: failure); return }
                    do { try socket.send(request) }
                    catch { finishRepositoryRead(id, generation: generation, problem: .changed, cancel: false) }
                }
            }
        } onCancel: {
            control.stop(.cancelled)
            self.finishRepositoryRead(id, generation: generation, problem: control.problem ?? .cancelled, cancel: true)
        }
    }

    private func finishRepositoryRead(_ id: UUID, generation: UUID?, problem: RepositoryProblem, cancel: Bool) {
        let target = repositoryGate.withLock { () -> RepositoryWaiter? in
            guard let target = lock.withLock({ repositoryPending.removeValue(forKey: id) }) else { return nil }
            target.control.stop(problem); target.timeout.cancel()
            if cancel {
                do { try socket.send(HostRequest(generation: generation, operation: .cancel(id))) }
                catch { socket.close() } // Actual transport failure/congestion, not the domain cancellation.
            }
            return target
        }
        target?.continuation.resume(throwing: target?.control.problem ?? problem)
    }

    /// One owner-qualified passive read with its own deadline. It reuses the
    /// repository-read isolation shape: expiry completes only this read, asks
    /// the Host to cancel this exact request ID and never closes the shared
    /// socket, stream or another caller's attempt. A later exact response after
    /// expiry has no registered waiter and is ignored. Ordinary Host commands
    /// keep their existing deadlines and behaviors.
    func requestPassive(_ request: HostRequest) async throws -> HostResponse {
        if Task.isCancelled { throw DeviceAdministrationError.unavailable }
        let id = request.id, generation = request.generation
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                repositoryGate.withLock {
                    let refusal = lock.withLock { () -> DeviceAdministrationError? in
                        guard !socket.isClosed else { return .unavailable }
                        guard passivePending.count < Self.passivePendingLimit else { return .busy }
                        guard passivePending[id] == nil, pending[id] == nil,
                              repositoryPending[id] == nil, streams[id] == nil else { return .busy }
                        let timeoutWait = self.timeoutWait
                        let timer = Task { [weak self] in
                            do { try await timeoutWait(.seconds(10)) } catch { return }
                            guard let self, !Task.isCancelled else { return }
                            self.expirePassive(id)
                        }
                        passivePending[id] = PassiveWaiter(continuation: continuation,
                                                           timeout: timer, generation: generation)
                        return nil
                    }
                    if let refusal { continuation.resume(throwing: refusal); return }
                    do { try socket.send(request) }
                    catch {
                        finishPassive(id)
                        socket.close() // Actual transport failure, not the read deadline.
                    }
                    // Cancellation can race registration; release this exact
                    // waiter and request instead of waiting for the deadline.
                    if Task.isCancelled { finishPassive(id, cancel: true) }
                }
            }
        } onCancel: {
            finishPassive(id, cancel: true)
        }
    }

    private func expirePassive(_ id: UUID) {
        finishPassive(id, cancel: true)
    }

    /// Removes only this passive read's waiter. A caller-side deadline or
    /// cancellation asks the Host to cancel that exact request and never ends
    /// the shared connection.
    private func finishPassive(_ id: UUID, cancel: Bool = false) {
        let target = lock.withLock { passivePending.removeValue(forKey: id) }
        guard let target else { return }
        target.timeout.cancel()
        if cancel {
            do { try socket.send(HostRequest(generation: target.generation, operation: .cancel(id))) }
            catch { socket.close() } // Actual transport failure, not the read deadline.
        }
        target.continuation.resume(throwing: DeviceAdministrationError.unavailable)
    }

    func open(
        _ request: HostRequest,
        bufferingPolicy: AsyncStream<HostResponse>.Continuation.BufferingPolicy = .bufferingOldest(128)
    ) async throws -> (HostResponse, AsyncStream<HostResponse>) {
        let pair = AsyncStream<HostResponse>.makeStream(bufferingPolicy: bufferingPolicy)
        pair.continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            removeStream(request.id)
            try? socket.send(HostRequest(generation: request.generation, operation: .cancel(request.id)))
        }
        let first: HostResponse
        do {
            first = try await self.request(request, stream: pair.continuation)
        } catch {
            // A rejected/open-failed stream was never the owner of this request id;
            // its termination must not cancel the attempt that refused the collision.
            pair.continuation.onTermination = nil
            pair.continuation.finish()
            throw error
        }
        if case .failure(let error) = first.body { removeStream(request.id); throw error }
        if case .controlFailure(let error) = first.body { removeStream(request.id); throw error }
        return (first, pair.stream)
    }

    private func receive(_ bytes: Data) {
        guard let response = try? JSONDecoder().decode(HostResponse.self, from: bytes) else {
            HostFailureDiagnostics.record("response.decodeFailed", role: .client, connection: socket.id)
            socket.close(); return
        }
        let passive = lock.withLock { passivePending.removeValue(forKey: response.id) }
        if let passive {
            passive.timeout.cancel()
            passive.continuation.resume(returning: response)
            return
        }
        let targets = lock.withLock {
            worktreePayloads.removeValue(forKey: response.id)
            let attempt = pending.removeValue(forKey: response.id)
            attempt?.timeout?.cancel()
            if case .failure(.notRunning) = response.body {
                let context = attempt?.operation.failureContext
                HostFailureDiagnostics.record("response.notRunning", operation: context?.name ?? "unknown", role: .client,
                                              request: response.id, connection: socket.id, terminal: context?.terminal,
                                              attachment: context?.attachment, generation: response.generation)
            }
            return (attempt?.waiters ?? [], streams[response.id], repositoryPending.removeValue(forKey: response.id))
        }
        if let read = targets.2 {
            read.timeout.cancel()
            if let problem = read.control.problem { read.continuation.resume(throwing: problem) }
            else { read.continuation.resume(returning: response) }
        } else if !targets.0.isEmpty { for waiter in targets.0 { waiter.resume(returning: response) } }
        else if let stream = targets.1 {
            switch stream.yield(response) {
            case .dropped:
                HostFailureDiagnostics.record("response.streamOverflow", role: .client, request: response.id, connection: socket.id, generation: response.generation)
                socket.close()
            case .enqueued, .terminated: break
            @unknown default: socket.close()
            }
        }
    }

    private func removeStream(_ id: UUID) { lock.withLock { streams.removeValue(forKey: id) }?.finish() }

    /// Finishes one locally abandoned stream without transmitting a second cancel.
    /// Used when a conversation reattaches after a sequence gap: the server cancel
    /// already removed that attachment, and the old continuation must not leak.
    func discard(_ id: UUID) {
        let stream = lock.withLock { streams.removeValue(forKey: id) }
        stream?.onTermination = nil
        stream?.finish()
    }

    private func failed() {
        let (targets, attempts) = lock.withLock {
            // Stream-only closes include normal detach/shutdown; report only failing waiters.
            for (id, attempt) in pending {
                let context = attempt.operation.failureContext
                HostFailureDiagnostics.record("connection.failed", operation: context.name, role: .client,
                                              request: id, connection: socket.id, terminal: context.terminal,
                                              attachment: context.attachment, generation: attempt.generation,
                                              count: attempt.waiters.count)
            }
            let attempts = Array(pending.values)
            let result = (attempts.flatMap(\.waiters), Array(streams.values), Array(repositoryPending.values))
            pending.removeAll(); streams.removeAll(); repositoryPending.removeAll(); worktreePayloads.removeAll()
            return (result, attempts)
        }
        let passive = lock.withLock { () -> [PassiveWaiter] in
            let waiters = Array(passivePending.values)
            passivePending.removeAll()
            return waiters
        }
        for waiter in passive {
            waiter.timeout.cancel()
            waiter.continuation.resume(throwing: DeviceAdministrationError.unavailable)
        }
        for attempt in attempts { attempt.timeout?.cancel() }
        for waiter in targets.0 { waiter.resume(throwing: TerminalHostError.notRunning) }
        for stream in targets.1 { stream.finish() }
        for read in targets.2 {
            read.timeout.cancel(); read.control.stop(.changed)
            read.continuation.resume(throwing: read.control.problem ?? .changed)
        }
    }
    func close() { socket.close() }

    private func failure(_ cause: StaticString, request: HostRequest) -> TerminalHostError {
        let context = request.operation.failureContext
        return HostFailureDiagnostics.notRunning(cause, operation: context.name, role: .client,
            request: request.id, connection: socket.id, terminal: context.terminal,
            attachment: context.attachment, generation: request.generation)
    }
}
/// Shared only by a read's task, deadline and socket callback; every access is locked.
private final class RepositoryReadControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped: RepositoryProblem?
    var problem: RepositoryProblem? { lock.withLock { stopped } }
    func stop(_ problem: RepositoryProblem) { lock.withLock { if stopped == nil { stopped = problem } } }
}

#endif
