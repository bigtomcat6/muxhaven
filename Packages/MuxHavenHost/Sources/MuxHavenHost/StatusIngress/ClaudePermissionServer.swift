#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenIngress

/// Owns the sibling permission listener. It is deliberately separate from the
/// fire-and-forget status ingress: each admitted helper connection is held for
/// one human decision while remaining within its own bounded capacity.
final class ClaudePermissionServer: @unchecked Sendable {
    /// Calls the one-shot ACK writer inside the terminal/watch admission check.
    /// A false result must never install or publish a GUI question.
    typealias Admit = @Sendable (ClaudePermissionIngress.Request, UUID, @Sendable () -> Bool) async -> Void

    var admit: Admit?
    var onClose: (@Sendable (ClaudePermissionIngress.Request, UUID) async -> Void)?
    var isListening: Bool { lock.withLock { worker != nil } }
    private let socketURL: URL
    private let humanTimeout: Duration
    private let admissionTimeout: Duration
    private let lock = NSLock()
    private var worker: PermissionIngressWorker?

    /// `admissionTimeout` defaults to the helper's end-to-end budget. Tests widen
    /// it so admission ordering does not race cooperative-pool scheduling.
    init(socketURL: URL, humanTimeout: Duration = ClaudePermissionIngress.humanTimeout,
         admissionTimeout: Duration = ClaudePermissionIngress.admissionTimeout) {
        self.socketURL = socketURL
        self.humanTimeout = humanTimeout
        self.admissionTimeout = admissionTimeout
    }

    func start() throws {
        try lock.withLock {
            guard worker == nil else { throw StatusIngressError.socketExists }
            let created = try PermissionIngressWorker(
                socketURL: socketURL, humanTimeout: humanTimeout, admissionTimeout: admissionTimeout,
                admit: { [weak self] request, attempt, acknowledge in
                    if let admit = self?.admit { await admit(request, attempt, acknowledge) }
                },
                onClose: { [weak self] request, attempt in
                    if let onClose = self?.onClose { await onClose(request, attempt) }
                })
            try created.start()
            worker = created
        }
    }

    func stop() {
        lock.withLock { worker }?.stop()
    }

    /// Read-only proof for agent discovery; never admits or extends a wait.
    func isWaiting(_ requestID: UUID, attempt: UUID) -> Bool {
        lock.withLock { worker }?.isWaiting(requestID, attempt: attempt) == true
    }

    /// Claims and writes the first verdict. Returns true only after the complete
    /// reply is on the socket; callers must not clear status on false.
    @discardableResult
    func commitDecision(_ requestID: UUID, _ decision: ClaudePermissionDecision, attempt: UUID? = nil) -> Bool {
        let kind: ClaudePermissionIngress.Reply.Kind = decision == .allow ? .allow : .deny
        return lock.withLock { worker }?.commit(requestID, attempt: attempt, kind: kind) ?? false
    }

    /// Claims and writes the first typed question answer as the provider's
    /// complete allow (`questions` plus `answers`). Returns true only after the
    /// complete reply is on the socket. The Host must still resurrect this exact
    /// request/session binding before calling.
    @discardableResult
    func commitQuestionAnswers(_ requestID: UUID,
                               _ answers: ClaudePermissionIngress.QuestionAnswers,
                               attempt: UUID? = nil) -> Bool {
        guard answers.isValid else { return false }
        return lock.withLock {
            worker?.commit(requestID, attempt: attempt, kind: .allow,
                           questionAnswers: answers)
        } ?? false
    }

    /// Claims and writes the first bounded Stop continuation. The Host FIFO owner
    /// must call this only after revalidating the live session and its queue item.
    @discardableResult
    func commitStopContinuation(_ requestID: UUID,
                                _ continuation: ClaudePermissionIngress.StopContinuation,
                                attempt: UUID? = nil) -> Bool {
        guard continuation.isValid else { return false }
        return lock.withLock {
            worker?.commit(requestID, attempt: attempt, kind: .stop, continuation: continuation)
        } ?? false
    }

    @discardableResult
    func revoke(_ requestID: UUID, attempt: UUID? = nil) -> Bool {
        lock.withLock { worker }?.commit(requestID, attempt: attempt, kind: .unavailable) ?? false
    }

    deinit { stop() }
}

private final class PermissionIngressWorker: @unchecked Sendable {
    private final class Peer {
        let fd: Int32
        let attempt = UUID()
        var bytes = Data()
        var request: ClaudePermissionIngress.Request?
        var acknowledged = false
        var decisionDeadline: ContinuousClock.Instant?
        var decision: ClaudePermissionIngress.Reply.Kind?
        let admissionDeadline: ContinuousClock.Instant
        init(fd: Int32, admissionTimeout: Duration) {
            self.fd = fd
            admissionDeadline = ContinuousClock.now + admissionTimeout
        }
    }

    private let fd: Int32
    private let directory: IngressDirectory
    private let name: String
    private let identity: stat
    private let humanTimeout: Duration
    private let admissionTimeout: Duration
    private let admit: ClaudePermissionServer.Admit
    private let onClose: @Sendable (ClaudePermissionIngress.Request, UUID) async -> Void
    // Owns peer state, full frame writes, and close: a verdict cannot race FD reuse.
    private let lock = NSLock()
    private var stopping = false
    private var peers: [Peer] = []
    private var pending: [UUID: Peer] = [:]
    private let group = DispatchGroup()
    private let queue = DispatchQueue(label: "MuxHaven.claude-permission-ingress")
    private let key = DispatchSpecificKey<Bool>()
    private let maximumBytes = StatusIngressMessage.maximumEncodedBytes * 2

    init(socketURL: URL, humanTimeout: Duration, admissionTimeout: Duration,
         admit: @escaping ClaudePermissionServer.Admit,
         onClose: @escaping @Sendable (ClaudePermissionIngress.Request, UUID) async -> Void) throws {
        _ = try IngressSocket.address(socketURL)
        directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
        name = socketURL.lastPathComponent
        let path = directory.url.appendingPathComponent(name)
        var address = try IngressSocket.address(path)
        let socketFD = try IngressSocket.make()
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = errno; close(socketFD)
            throw error == EADDRINUSE ? StatusIngressError.socketExists : .socketFailure(error)
        }
        guard let created = directory.socketInfo(name), created.st_mode & S_IFMT == S_IFSOCK,
              created.st_uid == geteuid() else { close(socketFD); throw StatusIngressError.unsafeDirectory }
        guard fchmodat(directory.fd, name, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              listen(socketFD, 16) == 0 else {
            let error = errno; close(socketFD)
            directory.removeSocket(name, identity: created)
            throw StatusIngressError.socketFailure(error)
        }
        fd = socketFD
        identity = created
        self.humanTimeout = humanTimeout
        self.admissionTimeout = admissionTimeout
        self.admit = admit
        self.onClose = onClose
        queue.setSpecific(key: key, value: true)
    }

    func start() throws { group.enter(); queue.async { self.run(); self.group.leave() } }

    func stop() {
        lock.withLock { stopping = true }
        if DispatchQueue.getSpecific(key: key) != true { group.wait() }
    }

    func isWaiting(_ requestID: UUID, attempt: UUID) -> Bool {
        lock.withLock {
            guard !stopping, let peer = pending[requestID], peer.attempt == attempt,
                  peer.decision == nil, let deadline = peer.decisionDeadline,
                  ContinuousClock.now < deadline else { return false }
            return peerIsWaiting(peer.fd)
        }
    }

    /// Called by the GUI answer path. The complete frame is written while the
    /// claim is held; a send failure returns false and leaves status untouched.
    @discardableResult
    func commit(_ requestID: UUID, attempt: UUID?, kind: ClaudePermissionIngress.Reply.Kind,
                continuation: ClaudePermissionIngress.StopContinuation? = nil,
                questionAnswers: ClaudePermissionIngress.QuestionAnswers? = nil) -> Bool {
        switch kind {
        case .stop:
            guard let continuation, continuation.isValid, questionAnswers == nil else { return false }
        case .allow:
            guard continuation == nil,
                  questionAnswers.map({ $0.isValid }) ?? true else { return false }
        default:
            guard continuation == nil, questionAnswers == nil else { return false }
        }
        return lock.withLock {
            guard !stopping, let peer = pending[requestID], attempt == nil || peer.attempt == attempt,
                  peer.decision == nil, let deadline = peer.decisionDeadline,
                  ContinuousClock.now < deadline, peerIsWaiting(peer.fd) else { return false }
            return sendDecision(kind, continuation: continuation, questionAnswers: questionAnswers,
                                requestID: requestID, peer: peer)
        }
    }

    private func run() {
        defer {
            lock.withLock {
                for peer in peers { finish(peer, decision: nil) }
                peers.removeAll()
            }
            close(fd)
            directory.removeSocket(name, identity: identity)
        }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while !lock.withLock({ stopping }) {
            var polls = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
            let snapshot = lock.withLock { peers }
            polls += snapshot.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            let result = poll(&polls, nfds_t(polls.count), 25)
            if result < 0 && errno != EINTR { return }
            if lock.withLock({ stopping }) { return }
            var dropped: [Peer] = []
            for (index, peer) in snapshot.enumerated() {
                if lock.withLock({ advance(peer, readable: polls[index + 1].revents != 0, buffer: &buffer) }) {
                    dropped.append(peer)
                }
            }
            if !dropped.isEmpty {
                let droppedIDs = Set(dropped.map(ObjectIdentifier.init))
                lock.withLock { peers.removeAll { droppedIDs.contains(ObjectIdentifier($0)) } }
            }
            if polls[0].revents & Int16(POLLIN) != 0 {
                for _ in 0..<16 {
                    let accepted = accept(fd, nil, nil)
                    if accepted < 0 { break }
                    guard lock.withLock({ peers.count }) < 16, IngressSocket.isOwner(accepted) else {
                        close(accepted); continue
                    }
                    do { try IngressSocket.configure(accepted) }
                    catch { close(accepted); continue }
                    lock.withLock {
                        peers.append(Peer(fd: accepted, admissionTimeout: admissionTimeout))
                    }
                }
            }
        }
    }

    /// Runs with the peer lock held. Admission can suspend without blocking the listener.
    private func advance(_ peer: Peer, readable: Bool, buffer: inout [UInt8]) -> Bool {
        if let decision = peer.decision {
            finish(peer, decision: decision)
            return true
        }
        if ContinuousClock.now >= (peer.decisionDeadline ?? peer.admissionDeadline) {
            finish(peer, decision: .unavailable)
            return true
        }
        guard readable else { return false }
        let count = recv(peer.fd, &buffer, buffer.count, 0)
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return false }
        guard count > 0, peer.request == nil, peer.bytes.count + count <= maximumBytes else {
            finish(peer, decision: nil)
            return true
        }
        peer.bytes.append(contentsOf: buffer.prefix(count))
        guard let newline = peer.bytes.firstIndex(of: 0x0A) else { return false }
        guard newline == peer.bytes.index(before: peer.bytes.endIndex),
              let request = try? JSONDecoder().decode(ClaudePermissionIngress.Request.self,
                                                       from: Data(peer.bytes[..<newline])),
              request.version == ClaudePermissionIngress.version,
              pending[request.requestID] == nil else {
            finish(peer, decision: nil)
            return true
        }
        peer.request = request
        pending[request.requestID] = peer
        let attempt = peer.attempt
        Task { [self] in
            await admit(request, attempt) { self.acknowledge(request.requestID, attempt: attempt) }
            lock.withLock {
                guard let peer = pending[request.requestID], peer.attempt == attempt, !peer.acknowledged else { return }
                if peer.decision == nil { _ = sendDecision(.unavailable, requestID: request.requestID, peer: peer) }
            }
        }
        return false
    }

    private func acknowledge(_ requestID: UUID, attempt: UUID) -> Bool {
        lock.withLock {
            guard !stopping, let peer = pending[requestID], peer.attempt == attempt,
                  !peer.acknowledged, peer.decision == nil, ContinuousClock.now < peer.admissionDeadline,
                  peerIsWaiting(peer.fd) else { return false }
            do { try send(kind: .accepted, requestID: requestID, to: peer.fd) }
            catch { peer.decision = .unavailable; return false }
            peer.acknowledged = true
            peer.decisionDeadline = ContinuousClock.now + humanTimeout
            return true
        }
    }

    private func peerIsWaiting(_ fd: Int32) -> Bool {
        // A live helper keeps its write side open and sends exactly one frame.
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
    }

    private func sendDecision(_ kind: ClaudePermissionIngress.Reply.Kind,
                              continuation: ClaudePermissionIngress.StopContinuation? = nil,
                              questionAnswers: ClaudePermissionIngress.QuestionAnswers? = nil,
                              requestID: UUID, peer: Peer) -> Bool {
        do {
            try send(kind: kind, continuation: continuation, questionAnswers: questionAnswers,
                     requestID: requestID, to: peer.fd)
        } catch { peer.decision = .unavailable; return false }
        peer.decision = kind
        return true
    }

    private func finish(_ peer: Peer, decision: ClaudePermissionIngress.Reply.Kind?) {
        if let request = peer.request {
            pending.removeValue(forKey: request.requestID)
            if let decision, peer.decision == nil {
                _ = sendDecision(decision, requestID: request.requestID, peer: peer)
            }
            if peer.acknowledged, peer.decision != .allow, peer.decision != .deny {
                let attempt = peer.attempt
                Task { await onClose(request, attempt) }
            }
        }
        close(peer.fd)
    }

    private func send(kind: ClaudePermissionIngress.Reply.Kind,
                      continuation: ClaudePermissionIngress.StopContinuation? = nil,
                      questionAnswers: ClaudePermissionIngress.QuestionAnswers? = nil,
                      requestID: UUID, to fd: Int32) throws {
        let version = questionAnswers == nil
            ? ClaudePermissionIngress.version
            : ClaudePermissionIngress.QuestionAnswers.replyVersion
        var frame = try JSONEncoder().encode(ClaudePermissionIngress.Reply(
            version: version, requestID: requestID, kind: kind,
            continuation: continuation, questionAnswers: questionAnswers))
        frame.append(0x0A)
        var offset = 0
        while offset < frame.count {
            let sent = frame.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else { throw StatusIngressError.socketFailure(sent == 0 ? EPIPE : errno) }
        }
    }

}
#endif
