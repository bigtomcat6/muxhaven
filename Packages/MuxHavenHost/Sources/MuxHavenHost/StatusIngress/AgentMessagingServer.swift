#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenIngress

/// Dedicated peer-messaging listener. It owns only framing, same-UID peer
/// admission, bounded concurrency and lifecycle. Sender authorization, target
/// resolution and delivery are supplied by the Host's async handler.
final class AgentMessagingServer: @unchecked Sendable {
    typealias Handler = @Sendable (AgentMessagingRequest) async -> AgentMessagingResponse

    private let socketURL: URL
    private let handler: Handler
    private let handlerTimeout: Duration
    private let beforeTimeoutClaim: (@Sendable () async -> Void)?
    private let lock = NSLock()
    private var worker: AgentMessagingWorker?

    /// `handlerTimeout` bounds one handler. It defaults to the listener's
    /// production window; tests may shorten it to observe the one-shot expiry.
    init(socketURL: URL, handlerTimeout: Duration = .seconds(10),
         beforeTimeoutClaim: (@Sendable () async -> Void)? = nil,
         handler: @escaping Handler) {
        self.socketURL = socketURL
        self.handler = handler
        self.handlerTimeout = handlerTimeout
        self.beforeTimeoutClaim = beforeTimeoutClaim
    }

    func start() throws(StatusIngressError) {
        lock.lock(); defer { lock.unlock() }
        if let worker, !worker.finished { throw .socketExists }
        _ = try IngressSocket.address(socketURL)
        let directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
        let path = directory.url.appendingPathComponent(socketURL.lastPathComponent)
        var address = try IngressSocket.address(path)
        var existing = stat()
        if fstatat(directory.fd, path.lastPathComponent, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            throw .socketExists
        }
        guard errno == ENOENT else { throw .socketFailure(errno) }
        let fd = try IngressSocket.make()
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = errno; close(fd)
            throw error == EADDRINUSE ? .socketExists : .socketFailure(error)
        }
        guard let identity = directory.socketInfo(path.lastPathComponent),
              identity.st_mode & S_IFMT == S_IFSOCK, identity.st_uid == geteuid() else {
            close(fd); throw .unsafeDirectory
        }
        guard fchmodat(directory.fd, path.lastPathComponent, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              listen(fd, 16) == 0 else {
            let error = errno; close(fd)
            directory.removeSocket(path.lastPathComponent, identity: identity)
            throw .socketFailure(error)
        }
        let created = AgentMessagingWorker(
            fd: fd, directory: directory, name: path.lastPathComponent,
            identity: identity, handlerTimeout: handlerTimeout, beforeTimeoutClaim: beforeTimeoutClaim, handler: handler)
        worker = created
        created.start()
    }

    func stop() {
        lock.withLock { worker }?.stop()
    }

    deinit { stop() }
}

private final class AgentMessagingWorker: @unchecked Sendable {
    /// Run-loop-owned state; only the poll loop reads or closes an admitted peer.
    private final class Peer: @unchecked Sendable {
        let fd: Int32
        let deadline = ContinuousClock.now + .milliseconds(500)
        var bytes = Data()
        init(fd: Int32) { self.fd = fd }
    }

    /// Lock-guarded pending state; completion and timeout claim the item once.
    private final class Pending: @unchecked Sendable {
        let fd: Int32
        let request: AgentMessagingRequest
        let deadline: ContinuousClock.Instant
        var completed = false
        var task: Task<Void, Never>?
        init(fd: Int32, request: AgentMessagingRequest, deadline: ContinuousClock.Instant) {
            self.fd = fd
            self.request = request
            self.deadline = deadline
        }
    }

    private static let maximumPeers = 8
    private static let maximumPending = 4
    private static let writeTimeout: Duration = .milliseconds(250)

    private let fd: Int32
    private let directory: IngressDirectory
    private let name: String
    private let identity: stat
    private let handlerTimeout: Duration
    private let beforeTimeoutClaim: (@Sendable () async -> Void)?
    private let handler: AgentMessagingServer.Handler
    private let lock = NSLock()
    private var stopping = false
    private var done = false
    private var pending: [ObjectIdentifier: Pending] = [:]
    private let group = DispatchGroup()
    private let queue = DispatchQueue(label: "MuxHaven.agent-messaging-ingress")
    private let key = DispatchSpecificKey<Bool>()
    var finished: Bool { lock.withLock { done } }

    init(fd: Int32, directory: IngressDirectory, name: String, identity: stat,
         handlerTimeout: Duration, beforeTimeoutClaim: (@Sendable () async -> Void)?,
         handler: @escaping AgentMessagingServer.Handler) {
        self.fd = fd; self.directory = directory; self.name = name
        self.identity = identity; self.handlerTimeout = handlerTimeout; self.handler = handler
        self.beforeTimeoutClaim = beforeTimeoutClaim
        queue.setSpecific(key: key, value: true)
    }

    func start() {
        group.enter()
        queue.async { self.run(); self.group.leave() }
    }

    func stop() {
        lock.withLock { stopping = true }
        if DispatchQueue.getSpecific(key: key) != true { group.wait() }
    }

    private func run() {
        var peers: [Peer] = []
        defer {
            for peer in peers { close(peer.fd) }
            let drained = lock.withLock { () -> [Pending] in
                let items = Array(pending.values)
                pending.removeAll()
                for item in items {
                    item.completed = true
                    item.task?.cancel()
                    item.task = nil
                }
                return items
            }
            for item in drained { close(item.fd) }
            close(fd)
            directory.removeSocket(name, identity: identity)
            lock.withLock { done = true }
        }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while !lock.withLock({ stopping }) {
            var polls = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)] +
                peers.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            let result = poll(&polls, nfds_t(polls.count), 20)
            if result < 0 && errno != EINTR { return }
            if lock.withLock({ stopping }) { return }
            var completed: [Int] = []
            var index = 0
            while index < peers.count {
                if ContinuousClock.now >= peers[index].deadline {
                    completed.append(index)
                    index += 1
                    continue
                }
                guard polls[index + 1].revents != 0 else {
                    index += 1
                    continue
                }
                let peer = peers[index]
                let count = recv(peer.fd, &buffer, buffer.count, 0)
                if count > 0 {
                    guard peer.bytes.count + count <= AgentMessagingProtocol.maximumRequestBytes else {
                        completed.append(index)
                        index += 1
                        continue
                    }
                    peer.bytes.append(contentsOf: buffer.prefix(count))
                    guard let newline = peer.bytes.firstIndex(of: 0x0A) else {
                        index += 1
                        continue
                    }
                    let trailing = peer.bytes[peer.bytes.index(after: newline)...]
                    guard trailing.allSatisfy({ $0 == 0x0A || $0 == 0x0D || $0 == 0x20 || $0 == 0x09 }) else {
                        peers.remove(at: index)
                        close(peer.fd)
                        completed = completed.map { $0 > index ? $0 - 1 : $0 }
                        break
                    }
                    let frame = Data(peer.bytes[..<newline])
                    // The version is checked before any handler side effect. An
                    // older launch, or a frame with no version at all, receives a
                    // current-version refusal so its client can report an upgrade
                    // instead of silently acting on another build's request.
                    struct VersionProbe: Decodable { let version: Int? }
                    guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: frame) else {
                        peers.remove(at: index)
                        close(peer.fd)
                        completed = completed.map { $0 > index ? $0 - 1 : $0 }
                        break
                    }
                    guard probe.version == AgentMessagingProtocol.version else {
                        peers.remove(at: index)
                        refuse(AgentMessagingReceiptText.versionMismatch, to: peer.fd)
                        close(peer.fd)
                        completed = completed.map { $0 > index ? $0 - 1 : $0 }
                        break
                    }
                    guard let request = try? JSONDecoder().decode(AgentMessagingRequest.self, from: frame) else {
                        // Same version, malformed shape: zero handler effects.
                        peers.remove(at: index)
                        close(peer.fd)
                        completed = completed.map { $0 > index ? $0 - 1 : $0 }
                        break
                    }
                    peers.remove(at: index)
                    completed = completed.map { $0 > index ? $0 - 1 : $0 }
                    if !request.isWellFormed {
                        refuse("Not sent — the Host rejected an invalid request.", to: peer.fd)
                        close(peer.fd)
                    } else if lock.withLock({ pending.count }) >= Self.maximumPending {
                        refuse("Not sent — the Host messaging endpoint is busy.", to: peer.fd)
                        close(peer.fd)
                    } else {
                        start(request, fd: peer.fd)
                    }
                    break
                } else if count == 0 {
                    completed.append(index)
                    index += 1
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    completed.append(index)
                    index += 1
                } else {
                    index += 1
                }
            }
            for index in completed.sorted(by: >) {
                close(peers.remove(at: index).fd)
            }
            if polls[0].revents & Int16(POLLIN) != 0 {
                for _ in 0..<16 {
                    let accepted = accept(fd, nil, nil)
                    if accepted < 0 { break }
                    guard peers.count < Self.maximumPeers, IngressSocket.isOwner(accepted) else {
                        close(accepted); continue
                    }
                    var one: Int32 = 1
                    guard setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &one,
                                     socklen_t(MemoryLayout.size(ofValue: one))) == 0 else {
                        close(accepted); continue
                    }
                    do { try IngressSocket.configure(accepted) }
                    catch { close(accepted); continue }
                    peers.append(Peer(fd: accepted))
                }
            }
        }
    }

    private func start(_ request: AgentMessagingRequest, fd: Int32) {
        let item = Pending(fd: fd, request: request, deadline: .now + handlerTimeout)
        let handler = handler
        lock.withLock {
            pending[ObjectIdentifier(item)] = item
            item.task = Task.detached(priority: .high) { [weak self] in
                let response = await handler(request)
                self?.finish(item, response: response)
            }
        }
        Task.detached(priority: .high) { [weak self] in
            try? await Task.sleep(until: item.deadline, clock: .continuous)
            guard let self else { return }
            await self.beforeTimeoutClaim?()
            self.finish(item, response: nil)
        }
    }

    /// Completion writes and closes on the handler's thread. The lock claims the
    /// item exactly once, so the timeout and a late handler cannot both write.
    private func finish(_ item: Pending, response: AgentMessagingResponse?) {
        let timedOut = lock.withLock { () -> Bool? in
            guard !item.completed else { return nil }
            let expired = response == nil || ContinuousClock.now >= item.deadline
            item.completed = true
            pending.removeValue(forKey: ObjectIdentifier(item))
            if response == nil { item.task?.cancel() }
            item.task = nil
            return expired
        }
        guard let timedOut else { return }
        defer { close(item.fd) }
        // A runnable timer is not needed to enforce the deadline at reply claim.
        guard !timedOut, let response else {
            refuse(AgentMessagingReceiptText.unknownHostTimeout, to: item.fd, outcome: .unknown)
            return
        }
        let expected: Bool
        switch item.request.operation {
        case .list: expected = response.sessions != nil
        case .send, .answer: expected = response.receipt != nil
        }
        let final = response.version == AgentMessagingProtocol.version
            && response.isValid && expected
            ? response
            : AgentMessagingResponse.receipt(
                .refused("Not sent — the Host returned an incomplete messaging response."))
        write(final, to: item.fd)
    }

    private func refuse(_ explanation: String, to fd: Int32, outcome: AgentMessagingReceipt.Outcome = .refused) {
        write(.receipt(.init(outcome: outcome, explanation: explanation)), to: fd)
    }

    private func write(_ response: AgentMessagingResponse, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response),
              data.count <= AgentMessagingProtocol.maximumResponseBytes else { return }
        data.append(0x0A)
        let deadline = ContinuousClock.now + Self.writeTimeout
        var offset = 0
        while offset < data.count {
            guard ContinuousClock.now < deadline else { return }
            let sent = data.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                do { try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: deadline) }
                catch { return }
            } else { return }
        }
    }
}
#endif
