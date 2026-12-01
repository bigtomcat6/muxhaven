import Dispatch
import Foundation
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
#endif

/// The lock owns the worker lifetime; only that worker touches descriptors and peer buffers.
final class OpenCodeBridgeControlServer: @unchecked Sendable {
    private let socketURL: URL
    private let onMessage: @Sendable (UUID, OpenCodeBridgeControlMessage) -> Void
    private let onClose: @Sendable (UUID) -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    #if canImport(Darwin)
    private var worker: OpenCodeControlWorker?
    #endif

    init(socketURL: URL, onMessage: @escaping @Sendable (UUID, OpenCodeBridgeControlMessage) -> Void,
         onClose: @escaping @Sendable (UUID) -> Void, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.socketURL = socketURL; self.onMessage = onMessage; self.onClose = onClose; self.now = now
    }
    func start() throws {
        #if canImport(Darwin)
        try lock.withLock {
            guard worker == nil else { throw StatusIngressError.socketExists }
            let directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
            let path = directory.url.appendingPathComponent(socketURL.lastPathComponent)
            guard directory.socketInfo(path.lastPathComponent) == nil, errno == ENOENT else { throw StatusIngressError.socketExists }
            var address = try IngressSocket.address(path)
            let fd = try IngressSocket.make()
            let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            } }
            guard result == 0 else { let code = errno; Darwin.close(fd); throw StatusIngressError.socketFailure(code) }
            guard let identity = directory.socketInfo(path.lastPathComponent), identity.st_mode & S_IFMT == S_IFSOCK,
                  identity.st_uid == geteuid() else { Darwin.close(fd); throw StatusIngressError.unsafeDirectory }
            guard fchmodat(directory.fd, path.lastPathComponent, 0o600, AT_SYMLINK_NOFOLLOW) == 0, listen(fd, 32) == 0 else {
                let code = errno; Darwin.close(fd); directory.removeSocket(path.lastPathComponent, identity: identity)
                throw StatusIngressError.socketFailure(code)
            }
            let created = OpenCodeControlWorker(fd: fd, directory: directory, name: path.lastPathComponent,
                identity: identity, now: now, onMessage: onMessage, onClose: onClose)
            worker = created; created.start()
        }
        #else
        throw StatusIngressError.unsupportedPlatform
        #endif
    }
    func stop() {
        #if canImport(Darwin)
        lock.withLock { worker }?.stop()
        #endif
    }
    func send(_ message: OpenCodeBridgeControlMessage, to peer: UUID) throws {
        guard message.allowed(from: .host) else { throw OpenCodeBridgeControlWire.Invalid.message }
        let bytes = try OpenCodeBridgeControlWire.encode(message)
        #if canImport(Darwin)
        guard let worker = lock.withLock({ worker }) else { throw StatusIngressError.socketFailure(ENOTCONN) }
        try worker.enqueue(.send(peer, bytes))
        #else
        throw StatusIngressError.unsupportedPlatform
        #endif
    }
    func close(_ peer: UUID) {
        #if canImport(Darwin)
        // Best effort if teardown already owns all descriptors.
        lock.withLock { worker }?.enqueueCleanup(.close(peer))
        #endif
    }
    func renewLease(_ peer: UUID) {
        #if canImport(Darwin)
        lock.withLock { worker }?.enqueueCleanup(.renew(peer))
        #endif
    }
    deinit { stop() }
}

#if canImport(Darwin)
/// Peer state is worker-local. The lock protects only bounded cross-queue actions and stop/join flags.
private final class OpenCodeControlWorker: @unchecked Sendable {
    enum Action { case send(UUID, Data), close(UUID), renew(UUID) }
    private struct Peer {
        let id = UUID(), fd: Int32, pid: Int32
        var admittedAt: ContinuousClock.Instant
        var lease: ContinuousClock.Instant?
        var frameStarted: ContinuousClock.Instant?
        var writeStarted: ContinuousClock.Instant?
        var hello = false
        var input = Data(), output = Data()
    }
    let fd: Int32, directory: IngressDirectory, name: String, identity: stat
    let now: @Sendable () -> ContinuousClock.Instant
    let onMessage: @Sendable (UUID, OpenCodeBridgeControlMessage) -> Void
    let onClose: @Sendable (UUID) -> Void
    private let lock = NSLock(), group = DispatchGroup()
    private var stopping = false, done = false
    private var actions: [Action] = []
    private let queue = DispatchQueue(label: "MuxHaven.opencode-control")
    private let key = DispatchSpecificKey<Bool>()

    init(fd: Int32, directory: IngressDirectory, name: String, identity: stat,
         now: @escaping @Sendable () -> ContinuousClock.Instant,
         onMessage: @escaping @Sendable (UUID, OpenCodeBridgeControlMessage) -> Void,
         onClose: @escaping @Sendable (UUID) -> Void) {
        self.fd = fd; self.directory = directory; self.name = name; self.identity = identity
        self.now = now; self.onMessage = onMessage; self.onClose = onClose
        queue.setSpecific(key: key, value: true)
    }
    func start() { group.enter(); queue.async { self.run(); self.group.leave() } }
    func stop() { lock.withLock { stopping = true }; if DispatchQueue.getSpecific(key: key) != true { group.wait() } }
    func enqueue(_ action: Action) throws {
        try lock.withLock {
            guard !stopping, !done, actions.count < 64 else { throw StatusIngressError.socketFailure(ENOBUFS) }
            actions.append(action)
        }
    }
    func enqueueCleanup(_ action: Action) {
        lock.withLock {
            guard !stopping, !done else { return }
            // A flooded action mailbox fails closed instead of losing a control revocation.
            if actions.count >= 64 { stopping = true } else { actions.append(action) }
        }
    }
    private func run() {
        var peers: [Peer] = []
        defer {
            for peer in peers { Darwin.close(peer.fd); onClose(peer.id) }
            Darwin.close(fd); directory.removeSocket(name, identity: identity)
            lock.withLock { done = true; actions.removeAll() }
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !lock.withLock({ stopping }) {
            let work = lock.withLock { let work = actions; actions.removeAll(keepingCapacity: true); return work }
            for action in work {
                let id: UUID
                switch action { case .send(let value, _), .close(let value), .renew(let value): id = value }
                guard let index = peers.firstIndex(where: { $0.id == id }) else { continue }
                switch action {
                case .close: Darwin.close(peers.remove(at: index).fd); onClose(id)
                case .renew:
                    if peers[index].hello { peers[index].lease = now() + .seconds(15) }
                case .send(_, let data):
                    guard peers[index].output.count + data.count <= 8192 else {
                        Darwin.close(peers.remove(at: index).fd); onClose(id); continue
                    }
                    if peers[index].output.isEmpty { peers[index].writeStarted = now() }
                    peers[index].output.append(data)
                }
            }
            var polls = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)] + peers.map {
                pollfd(fd: $0.fd, events: Int16(POLLIN) | ($0.output.isEmpty ? 0 : Int16(POLLOUT)), revents: 0)
            }
            let result = poll(&polls, nfds_t(polls.count), 20)
            if result < 0 && errno != EINTR { return }
            if lock.withLock({ stopping }) { return }
            var dropped: [Int] = []
            for index in peers.indices {
                var peer = peers[index]
                let instant = now()
                var drop = peer.lease.map { instant >= $0 } ?? (instant >= peer.admittedAt + .milliseconds(250))
                if let started = peer.frameStarted, instant >= started + .milliseconds(250) { drop = true }
                if let started = peer.writeStarted, instant >= started + .milliseconds(250) { drop = true }
                let flags = polls[index + 1].revents
                if !drop, flags & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                    let count = recv(peer.fd, &buffer, buffer.count, 0)
                    if count > 0 {
                        if peer.input.isEmpty { peer.frameStarted = instant }
                        peer.input.append(contentsOf: buffer.prefix(count))
                        while peer.input.count >= 4 {
                            let size = peer.input.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                            guard size > 0, size <= 4096 else { drop = true; break }
                            guard peer.input.count >= size + 4 else { break }
                            let payload = Data(peer.input.dropFirst(4).prefix(size)); peer.input.removeFirst(size + 4)
                            do {
                                let message = try OpenCodeBridgeControlWire.decode(payload)
                                guard message.allowed(from: .plugin) else { throw OpenCodeBridgeControlWire.Invalid.message }
                                if !peer.hello {
                                    guard case .hello(_, _, _, let pid) = message, pid == peer.pid else { throw OpenCodeBridgeControlWire.Invalid.identity }
                                    peer.hello = true
                                } else {
                                    guard peer.lease != nil else { throw OpenCodeBridgeControlWire.Invalid.message }
                                    if case .hello = message { throw OpenCodeBridgeControlWire.Invalid.message }
                                }
                                onMessage(peer.id, message)
                            } catch { drop = true; break }
                            peer.frameStarted = peer.input.isEmpty ? nil : instant
                        }
                    } else if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) { drop = true }
                }
                if !drop, !peer.output.isEmpty, flags & Int16(POLLOUT) != 0 {
                    let count = peer.output.withUnsafeBytes { Darwin.send(peer.fd, $0.baseAddress, $0.count, 0) }
                    if count > 0 { peer.output.removeFirst(count); if peer.output.isEmpty { peer.writeStarted = nil } }
                    else if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) { drop = true }
                }
                peers[index] = peer
                if drop { dropped.append(index) }
            }
            for index in dropped.reversed() { let peer = peers.remove(at: index); Darwin.close(peer.fd); onClose(peer.id) }
            if polls[0].revents & Int16(POLLIN) != 0 {
                for _ in 0..<32 {
                    let accepted = accept(fd, nil, nil); if accepted < 0 { break }
                    var pid: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                    guard peers.count < 32, IngressSocket.isOwner(accepted),
                          getsockopt(accepted, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else { Darwin.close(accepted); continue }
                    do { try IngressSocket.configure(accepted) }
                    catch { Darwin.close(accepted); continue }
                    var one: Int32 = 1
                    guard setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else { Darwin.close(accepted); continue }
                    peers.append(Peer(fd: accepted, pid: pid, admittedAt: now()))
                }
            }
        }
    }
}
#endif

/// Routes bounded control delivery onto existing terminal queues, never independent Tasks.
/// The lock protects endpoint/peer maps; each mailbox locks its own bounded pending storage.
final class OpenCodeControlRoutes: @unchecked Sendable {
    private let lock = NSLock()
    private var endpoints: [TerminalSessionID: Mailbox] = [:]
    private var peers: [UUID: TerminalSessionID] = [:]
    func insert(_ terminal: TerminalSessionID, queue: DispatchQueue,
                receive: @escaping @Sendable (UUID, OpenCodeBridgeControlMessage?) -> Void) {
        lock.withLock { endpoints.updateValue(Mailbox(queue: queue, receive: receive), forKey: terminal)?.stop() }
    }
    func receive(_ peer: UUID, _ message: OpenCodeBridgeControlMessage) {
        lock.withLock {
            if case .hello(let terminal, _, _, _) = message, endpoints[terminal] != nil { peers[peer] = terminal }
            guard let terminal = peers[peer] else { return }
            endpoints[terminal]?.enqueue(peer, message)
        }
    }
    func closed(_ peer: UUID) {
        lock.withLock {
            guard let terminal = peers.removeValue(forKey: peer) else { return }
            endpoints[terminal]?.enqueue(peer, nil)
        }
    }
    func remove(_ terminal: TerminalSessionID) {
        lock.withLock { endpoints.removeValue(forKey: terminal)?.stop(); peers = peers.filter { $0.value != terminal } }
    }
    func removeAll() { lock.withLock { for endpoint in endpoints.values { endpoint.stop() }; endpoints.removeAll(); peers.removeAll() } }
    private final class Mailbox: @unchecked Sendable {
        let queue: DispatchQueue
        let receive: @Sendable (UUID, OpenCodeBridgeControlMessage?) -> Void
        let lock = NSLock()
        var pending: [(UUID, OpenCodeBridgeControlMessage?)] = []
        var overflow: Set<UUID> = []
        var scheduled = false, stopped = false
        init(queue: DispatchQueue, receive: @escaping @Sendable (UUID, OpenCodeBridgeControlMessage?) -> Void) { self.queue = queue; self.receive = receive }
        func enqueue(_ peer: UUID, _ message: OpenCodeBridgeControlMessage?) {
            lock.withLock {
                guard !stopped else { return }
                if pending.count < 32 && overflow.isEmpty { pending.append((peer, message)) }
                else { overflow.insert(peer) }
                if !scheduled { scheduled = true; queue.async { [weak self] in self?.drain() } }
            }
        }
        func drain() {
            let items = lock.withLock { () -> [(UUID, OpenCodeBridgeControlMessage?)] in
                let items = stopped ? [] : pending + overflow.map { ($0, nil) }
                pending.removeAll(); overflow.removeAll(); scheduled = false; return items
            }
            for (peer, message) in items { receive(peer, message) }
        }
        func stop() { lock.withLock { stopped = true; pending.removeAll(); overflow.removeAll() } }
    }
}
