import Foundation
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
#endif

public final class StatusIngressServer: @unchecked Sendable {
    private let socketURL: URL
    private let onMessage: @Sendable (StatusIngressMessage) -> Void
    #if canImport(Darwin)
    private let lock = NSLock()
    private var worker: IngressWorker?
    #endif

    /// The trusted consumer must return promptly; messages are untrusted and not session-bound here.
    public init(socketURL: URL, onMessage: @escaping @Sendable (StatusIngressMessage) -> Void) {
        self.socketURL = socketURL
        self.onMessage = onMessage
    }

    public func start() throws(StatusIngressError) {
        #if canImport(Darwin)
        lock.lock(); defer { lock.unlock() }
        if let worker, !worker.finished { throw .socketExists }
        _ = try IngressSocket.address(socketURL)
        let directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
        let path = directory.url.appendingPathComponent(socketURL.lastPathComponent)
        var address = try IngressSocket.address(path)
        var existing = stat()
        if fstatat(directory.fd, path.lastPathComponent, &existing, AT_SYMLINK_NOFOLLOW) == 0 { throw .socketExists }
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
        guard let identity = directory.socketInfo(path.lastPathComponent), identity.st_mode & S_IFMT == S_IFSOCK,
              identity.st_uid == geteuid() else { close(fd); throw .unsafeDirectory }
        guard fchmodat(directory.fd, path.lastPathComponent, 0o600, AT_SYMLINK_NOFOLLOW) == 0, listen(fd, 16) == 0 else {
            let error = errno; close(fd); directory.removeSocket(path.lastPathComponent, identity: identity)
            throw .socketFailure(error)
        }
        let created = IngressWorker(fd: fd, directory: directory, name: path.lastPathComponent,
                                    identity: identity, onMessage: onMessage)
        worker = created
        created.start()
        #else
        throw .unsupportedPlatform
        #endif
    }

    public func stop() {
        #if canImport(Darwin)
        let current = lock.withLock { worker }
        current?.stop()
        #endif
    }

    deinit { stop() }
}

#if canImport(Darwin)
private final class IngressWorker: @unchecked Sendable {
    private struct Peer {
        let fd: Int32
        let deadline = ContinuousClock.now + .milliseconds(250)
        var bytes = Data()
    }
    private let fd: Int32
    private let directory: IngressDirectory
    private let name: String
    private let identity: stat
    private let onMessage: @Sendable (StatusIngressMessage) -> Void
    private let lock = NSLock()
    private var stopping = false
    private var done = false
    private let group = DispatchGroup()
    private let queue = DispatchQueue(label: "MuxHaven.status-ingress")
    private let key = DispatchSpecificKey<Bool>()
    var finished: Bool { lock.withLock { done } }

    init(fd: Int32, directory: IngressDirectory, name: String, identity: stat,
         onMessage: @escaping @Sendable (StatusIngressMessage) -> Void) {
        self.fd = fd; self.directory = directory; self.name = name
        self.identity = identity; self.onMessage = onMessage
        queue.setSpecific(key: key, value: true)
    }

    func start() {
        group.enter()
        queue.async { self.run(); self.group.leave() }
    }

    func stop() {
        lock.withLock { stopping = true }
        // Poll wakes within 20 ms; only the worker closes FDs, avoiding descriptor-reuse races.
        if DispatchQueue.getSpecific(key: key) != true { group.wait() }
    }

    private func run() {
        var peers: [Peer] = []
        defer {
            for peer in peers { close(peer.fd) }
            close(fd)
            directory.removeSocket(name, identity: identity)
            lock.withLock { done = true }
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !lock.withLock({ stopping }) {
            var polls = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)] +
                peers.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            let result = poll(&polls, nfds_t(polls.count), 20)
            if result < 0 && errno != EINTR { return }
            if lock.withLock({ stopping }) { return }
            var dropped: [Int] = []
            // Ready peers in the same poll retain admission order, not reverse removal order.
            for index in peers.indices {
                var drop = ContinuousClock.now >= peers[index].deadline
                if !drop && polls[index + 1].revents != 0 {
                    let count = recv(peers[index].fd, &buffer, buffer.count, 0)
                    if count > 0 {
                        if peers[index].bytes.count + count > StatusIngressMessage.maximumEncodedBytes { drop = true }
                        else { peers[index].bytes.append(contentsOf: buffer.prefix(count)) }
                    } else if count == 0 {
                        if let message = try? JSONDecoder().decode(StatusIngressMessage.self, from: peers[index].bytes) {
                            onMessage(message)
                        }
                        drop = true
                    } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { drop = true }
                }
                if drop { dropped.append(index) }
            }
            for index in dropped.reversed() { close(peers.remove(at: index).fd) }
            if polls[0].revents & Int16(POLLIN) != 0 {
                // Bound admission work and storage even under a continuous connection flood.
                for _ in 0..<16 {
                    let accepted = accept(fd, nil, nil)
                    if accepted < 0 { break }
                    guard peers.count < 16, IngressSocket.isOwner(accepted) else { close(accepted); continue }
                    do { try IngressSocket.configure(accepted) }
                    catch { close(accepted); continue }
                    peers.append(Peer(fd: accepted))
                }
            }
        }
    }
}
#endif
