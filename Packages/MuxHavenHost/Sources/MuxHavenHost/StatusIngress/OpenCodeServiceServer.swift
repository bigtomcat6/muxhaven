#if canImport(Darwin)
import Foundation
import Dispatch
import Darwin
import MuxHavenCore
import MuxHavenIngress

/// The lock owns listener/admission state; the engine actor owns requests and bound leases.
final class OpenCodeServiceServer: @unchecked Sendable {
    private let socketURL: URL
    private let engine: OpenCodeServiceEngine
    private let lock = NSLock()
    private let listenerQueue = DispatchQueue(label: "MuxHaven.opencode-service-listener")
    private let closed = DispatchGroup()
    private let firstFrameTimeout: Int
    private var listener: DispatchSourceRead?
    private var admitted = 0
    private var handoffTasks: [UUID: Task<Void, Never>] = [:]
    private var startedHandoffsForTesting = 0
    private var completedHandoffsForTesting = 0
    private var handoffBarrierForTesting: (@Sendable () async -> Void)?
    private var stopped = false
    private var stopTask: Task<Void, Never>?
    private var stopAttemptsForTesting = 0
    private var stopBarrierForTesting: (@Sendable () async -> Void)?
    private var deinitHandoffProbeForTesting: (@Sendable (Bool) -> Void)?

    init(socketURL: URL, registry: OpenCodeServiceRegistry, firstFrameTimeout: Int = 3,
         authorize: @escaping @Sendable (OpenCodeServiceAcquire, OpenCodeServiceClientIdentity) async throws -> OpenCodeServiceSnapshot) {
        self.socketURL = socketURL; self.firstFrameTimeout = firstFrameTimeout
        engine = .init(registry: registry, authorize: authorize)
    }
    var admittedPeerCount: Int { lock.withLock { admitted } }
    func start() throws {
        try lock.withLock {
            guard listener == nil, !stopped else { throw StatusIngressError.socketExists }
            let directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
            try directory.validateIdentity()
            guard directory.socketInfo(socketURL.lastPathComponent) == nil else { throw StatusIngressError.socketExists }
            var address = try IngressSocket.address(socketURL)
            let fd = try IngressSocket.make()
            let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            guard result == 0 else { close(fd); throw StatusIngressError.socketFailure(errno) }
            let name = socketURL.lastPathComponent
            guard let identity = directory.socketInfo(name), identity.st_mode & S_IFMT == S_IFSOCK, identity.st_uid == geteuid() else {
                close(fd); throw StatusIngressError.unsafeDirectory
            }
            var installed = false
            defer { if !installed { close(fd); directory.removeSocket(name, identity: identity) } }
            guard fchmodat(directory.fd, name, 0o600, AT_SYMLINK_NOFOLLOW) == 0, listen(fd, 16) == 0,
                  let current = directory.socketInfo(name), current.st_dev == identity.st_dev,
                  current.st_ino == identity.st_ino, current.st_uid == geteuid(), current.st_mode & 0o7777 == 0o600 else {
                throw StatusIngressError.unsafeDirectory
            }
            try directory.validateIdentity()
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: listenerQueue)
            let group = closed
            group.enter()
            source.setCancelHandler { close(fd); directory.removeSocket(name, identity: identity); group.leave() }
            source.setEventHandler { [weak self] in self?.acceptReady(fd) }
            listener = source; installed = true; source.resume()
        }
    }
    private func acceptReady(_ fd: Int32) {
        for _ in 0..<16 {
            let accepted = accept(fd, nil, nil)
            if accepted < 0 { return }
            let allowed = lock.withLock { () -> Bool in
                guard !stopped, admitted < 32 else { return false }; admitted += 1; return true
            }
            guard allowed else { close(accepted); continue }
            do {
                guard IngressSocket.isOwner(accepted) else { throw OpenCodeServiceError.invalidRequest }
                let identity = try OpenCodeClientProcess.identity(ofPeer: accepted)
                guard fcntl(accepted, F_SETFL, 0) == 0 else { throw OpenCodeServiceError.unavailable }
                // Bound partial first frames. The complete-request callback clears this while awaiting startup.
                var timeout = timeval(tv_sec: firstFrameTimeout, tv_usec: 0)
                guard setsockopt(accepted, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw OpenCodeServiceError.unavailable }
                let engine = engine
                var registered = false
                lock.withLock {
                    guard !stopped else { return }
                    // Construction is inside the admission lock so a rejected
                    // handoff never creates a connection whose descriptor would
                    // outlive this branch until deinit.
                    let connection = HostSocketConnection(descriptor: accepted, maxReceived: OpenCodeServiceWire.maximumEncodedBytes)
                    let id = UUID()
                    let barrier = handoffBarrierForTesting
                    let task = Task { [weak self] in
                        if let barrier { await barrier() }
                        await engine.add(connection, descriptor: accepted, identity: identity) { [weak self] in
                            self?.removedPeer()
                        }
                        self?.handoffFinished(id)
                    }
                    handoffTasks[id] = task
                    startedHandoffsForTesting += 1
                    registered = true
                }
                if !registered {
                    // No connection was constructed; close the accepted
                    // descriptor synchronously and release its admission.
                    close(accepted)
                    removedPeer()
                }
            } catch { close(accepted); removedPeer() }
        }
    }
    private func removedPeer() { lock.withLock { admitted -= 1 } }
    private func handoffFinished(_ id: UUID) {
        lock.withLock {
            guard handoffTasks.removeValue(forKey: id) != nil else { return }
            completedHandoffsForTesting += 1
        }
    }
    func stop() async {
        // Admission closure, listener ownership and the complete stop task are
        // selected and published in one lock turn. Every caller waits for that
        // same operation; `stopTask` is never read or replaced outside the lock.
        let task: Task<Void, Never> = lock.withLock {
            stopAttemptsForTesting += 1
            if let stopTask { return stopTask }
            stopped = true
            let source = listener
            listener = nil
            let engine = engine
            let closed = closed
            let barrier = stopBarrierForTesting
            // Admission is closed by `stopped`; every handoff registered before
            // this turn is captured here, and none can be added afterwards.
            // Ownership is released only after the engine has adopted or closed
            // each accepted socket, so stop cannot return with an untracked FD.
            let handoffs = Array(handoffTasks.values)
            let created = Task {
                if let barrier { await barrier() }
                source?.cancel()
                await engine.stop()
                for handoff in handoffs { await handoff.value }
                await withCheckedContinuation { continuation in
                    closed.notify(queue: .global()) { continuation.resume() }
                }
            }
            stopTask = created
            return created
        }
        await task.value
    }

    func setStopBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        lock.withLock { stopBarrierForTesting = barrier }
    }

    func setAcceptedHandoffBarrierForTesting(_ barrier: (@Sendable () async -> Void)?) {
        lock.withLock { handoffBarrierForTesting = barrier }
    }

    func acceptedHandoffCountForTesting() -> Int { lock.withLock { handoffTasks.count } }

    func startedHandoffCountForTesting() -> Int { lock.withLock { startedHandoffsForTesting } }

    func completedHandoffCountForTesting() -> Int { lock.withLock { completedHandoffsForTesting } }

    func admittedCountForTesting() -> Int { lock.withLock { admitted } }

    func setPeerRemovalProbeForTesting(_ probe: (@Sendable () -> Void)?) async {
        await engine.setPeerRemovalProbeForTesting(probe)
    }

    func trackedRequestCountForTesting() async -> Int { await engine.requestCountForTesting() }

    func engineStoppingForTesting() async -> Bool { await engine.stoppingForTesting() }

    func stopAttemptCountForTesting() -> Int {
        lock.withLock { stopAttemptsForTesting }
    }
    /// Removes broker ownership before the caller terminates a TUI. This must never
    /// take the End path: a late client-exit callback must not interrupt a healthy core.
    func retire(terminalID: TerminalSessionID) async throws {
        try await engine.retire(terminalID: terminalID)
    }

    func setDeinitHandoffProbeForTesting(_ probe: (@Sendable (Bool) -> Void)?) {
        deinitHandoffProbeForTesting = probe
    }

    func isStoppedForTesting() -> Bool {
        lock.withLock { stopped }
    }

    deinit {
        deinitHandoffProbeForTesting?(!stopped)
        guard !stopped else { return }
        listener?.cancel()
        // Emergency handoff only; the engine is retained independently of this
        // deinitializing broker.
        let engine = engine
        Task { await engine.stop() }
    }
}

private actor OpenCodeServiceEngine {
    private final class Peer {
        let socket: HostSocketConnection
        let identity: OpenCodeServiceClientIdentity
        var task: Task<Void, Never>?
        var request: OpenCodeServiceRequest?
        var responseMade = false
        init(_ socket: HostSocketConnection, identity: OpenCodeServiceClientIdentity) { self.socket = socket; self.identity = identity }
    }
    private struct Reservation {
        let ticket: OpenCodeServiceTicket
        let owner: OpenCodeServiceClientIdentity
        let requestID: UUID
        let expiry: Task<Void, Never>
        var watcher: OpenCodeClientProcess?
    }
    private let registry: OpenCodeServiceRegistry
    private let authorize: @Sendable (OpenCodeServiceAcquire, OpenCodeServiceClientIdentity) async throws -> OpenCodeServiceSnapshot
    private var peers: [UUID: Peer] = [:]
    private var tickets: [UUID: Reservation] = [:]
    // A retired terminal is being replaced and can never own another lease. Terminal
    // IDs are never reused within a Host, so the mark stays for this engine's lifetime.
    private var retiredTerminals: Set<TerminalSessionID> = []
    private var requestTasks: [UUID: Task<Void, Never>] = [:]
    private var stopping = false
    private var joining: Task<Void, Never>?
    private var peerRemovalProbeForTesting: (@Sendable () -> Void)?

    init(registry: OpenCodeServiceRegistry,
         authorize: @escaping @Sendable (OpenCodeServiceAcquire, OpenCodeServiceClientIdentity) async throws -> OpenCodeServiceSnapshot) {
        self.registry = registry; self.authorize = authorize
    }
    func setPeerRemovalProbeForTesting(_ probe: (@Sendable () -> Void)?) {
        peerRemovalProbeForTesting = probe
    }
    func requestCountForTesting() -> Int { requestTasks.count }
    func stoppingForTesting() -> Bool { stopping }
    func add(_ socket: HostSocketConnection, descriptor: Int32, identity: OpenCodeServiceClientIdentity, closed: @escaping @Sendable () -> Void) {
        guard !stopping, peers.count < 32 else { socket.close(); closed(); return }
        let peer = Peer(socket, identity: identity); peers[socket.id] = peer
        socket.start(onFrame: { [weak self, weak socket] bytes in
            guard let socket else { return }
            var timeout = timeval(tv_sec: 0, tv_usec: 0)
            _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            do {
                let request = try OpenCodeServiceWire.decodeRequest(bytes)
                Task { await self?.receive(request, peerID: socket.id) }
            } catch { socket.close() }
        }, onClose: { [weak self, id = socket.id] in closed(); Task { await self?.remove(id) } })
    }
    private func receive(_ request: OpenCodeServiceRequest, peerID: UUID) {
        guard let peer = peers[peerID], peer.task == nil, !stopping else { peers[peerID]?.socket.close(); return }
        peer.request = request
        let token = UUID()
        let task = Task { [weak self] in
            await self?.handle(request, peerID: peerID)
            await self?.requestFinished(token)
        }
        peer.task = task
        // Keep the handle independently of peer removal: a disconnected peer's
        // request can still be suspended in owned authorization/capture work.
        requestTasks[token] = task
    }
    private func requestFinished(_ token: UUID) {
        requestTasks.removeValue(forKey: token)
    }
    private func handle(_ request: OpenCodeServiceRequest, peerID: UUID) async {
        guard let peer = peers[peerID] else { return }
        var body: OpenCodeServiceResponse.Body
        do {
            switch request.operation {
            case .acquire(let acquire):
                guard !retiredTerminals.contains(acquire.launch.terminalID) else { throw OpenCodeServiceError.unavailable }
                guard tickets.count < 32 else { throw OpenCodeServiceError.unavailable }
                let snapshot = try await authorize(acquire, peer.identity)
                // Authorization can suspend past retirement or shutdown; reject before
                // reserving a lease or starting a service that this terminal cannot own.
                guard !stopping, !retiredTerminals.contains(acquire.launch.terminalID) else {
                    throw OpenCodeServiceError.unavailable
                }
                try Task.checkCancellation()
                let ticket = try await registry.reserve(requestID: request.id, acquire: acquire, snapshot: snapshot, at: .now)
                // A retire that began during registry reservation must not let this acquire
                // install a lease for the terminal whose PTY is being torn down.
                guard !retiredTerminals.contains(acquire.launch.terminalID) else {
                    do { try await registry.release(ticket) } catch { Self.cleanupFailure() }
                    throw OpenCodeServiceError.unavailable
                }
                let expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(35)) } catch { return }
                    await self?.expire(ticket)
                }
                tickets[ticket.leaseID] = .init(ticket: ticket, owner: peer.identity, requestID: request.id, expiry: expiry)
                body = .reserved(ticket)
            case .awaitReady(let ticket):
                _ = try checked(ticket, owner: peer.identity)
                body = .ready(ticket, try await registry.awaitReady(ticket))
            case .bind(let ticket):
                let reservation = try checked(ticket, owner: peer.identity)
                let watcher: OpenCodeClientProcess
                if let existing = reservation.watcher {
                    watcher = existing
                } else {
                    watcher = try OpenCodeClientProcess.observeExit(of: peer.identity) { [weak self] in
                        Task { await self?.clientExited(ticket) }
                    }
                }
                do {
                    let endpoint = try await registry.bind(ticket, process: peer.identity)
                    guard try OpenCodeClientProcess.identity(of: peer.identity.pid) == peer.identity,
                          tickets[ticket.leaseID] != nil else { throw OpenCodeServiceError.invalidRequest }
                    tickets[ticket.leaseID]?.watcher = watcher
                    tickets[ticket.leaseID]?.expiry.cancel()
                    body = .bound(ticket, endpoint)
                } catch { watcher.cancel(); throw error }
            case .release(let ticket):
                _ = try checked(ticket, owner: peer.identity)
                try await drop(ticket); body = .released
            case .cancel(let requestID):
                guard let reservation = tickets.values.first(where: { $0.requestID == requestID }), reservation.owner == peer.identity,
                      reservation.watcher == nil else { throw OpenCodeServiceError.invalidRequest }
                try await drop(reservation.ticket); body = .released
            }
            try Task.checkCancellation()
        } catch {
            await abandon(request, owner: peer.identity)
            body = .failure((error as? OpenCodeServiceError) ?? .unavailable)
        }
        guard peers[peerID] === peer, !Task.isCancelled else {
            await abandon(request, owner: peer.identity); return
        }
        peer.responseMade = true
        do {
            let response = OpenCodeServiceResponse(id: request.id, body: body)
            _ = try OpenCodeServiceWire.encodeResponse(response)
            // Close only after queued bytes are written. Reserved leases then survive for the next RPC.
            try peer.socket.send(response) { [weak socket = peer.socket] _ in socket?.close() }
        } catch { peer.socket.close(); await abandon(request, owner: peer.identity) }
    }
    private func checked(_ ticket: OpenCodeServiceTicket, owner: OpenCodeServiceClientIdentity) throws -> Reservation {
        guard let reservation = tickets[ticket.leaseID], reservation.ticket == ticket, reservation.owner == owner else { throw OpenCodeServiceError.wrongGeneration }
        return reservation
    }
    private func drop(_ ticket: OpenCodeServiceTicket) async throws {
        guard let reservation = tickets[ticket.leaseID], reservation.ticket == ticket else { throw OpenCodeServiceError.wrongGeneration }
        tickets.removeValue(forKey: ticket.leaseID); reservation.expiry.cancel(); reservation.watcher?.cancel()
        if reservation.watcher != nil { try await registry.end([ticket]) }
        else { try await registry.release(ticket) }
    }
    private func clientExited(_ ticket: OpenCodeServiceTicket) async {
        guard tickets[ticket.leaseID]?.ticket == ticket else { return }
        do { try await drop(ticket) } catch { Self.cleanupFailure() }
    }
    /// The reservation is removed and its watcher is cancelled before awaiting release.
    /// A client-exit callback queued around that point then finds no reservation.
    func retire(terminalID: TerminalSessionID) async throws {
        // Mark before the first suspension so an acquire already inside authorize
        // rechecks the mark after reserving and releases its new lease.
        retiredTerminals.insert(terminalID)
        let reservations = Array(tickets.values.filter { $0.ticket.launch.terminalID == terminalID })
        // Drop every matching reservation before the first await: a peer exit queued
        // during a slow release must not find a watched lease and take the End path.
        for reservation in reservations {
            tickets.removeValue(forKey: reservation.ticket.leaseID)
            reservation.expiry.cancel()
            reservation.watcher?.cancel()
        }
        var failure: (any Error)?
        for reservation in reservations {
            do { try await registry.release(reservation.ticket) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
    private func expire(_ ticket: OpenCodeServiceTicket) async {
        guard tickets[ticket.leaseID]?.watcher == nil, tickets[ticket.leaseID]?.ticket == ticket else { return }
        do { try await drop(ticket) } catch { Self.cleanupFailure() }
    }
    private func abandon(_ request: OpenCodeServiceRequest, owner: OpenCodeServiceClientIdentity) async {
        let ticket: OpenCodeServiceTicket?
        switch request.operation {
        case .acquire: ticket = tickets.values.first { $0.requestID == request.id && $0.owner == owner }?.ticket
        case .awaitReady(let value), .bind(let value): ticket = tickets[value.leaseID]?.owner == owner && tickets[value.leaseID]?.ticket == value ? value : nil
        default: ticket = nil
        }
        if let ticket, tickets[ticket.leaseID]?.watcher == nil {
            do { try await drop(ticket) } catch { Self.cleanupFailure() }
        }
    }
    private func remove(_ id: UUID) async {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peerRemovalProbeForTesting?()
        peer.task?.cancel()
        if !peer.responseMade, let request = peer.request { await abandon(request, owner: peer.identity) }
    }
    func stop() async {
        if let joining { await joining.value; return }
        stopping = true
        let task = Task { await finishStop() }
        joining = task
        await task.value
    }
    private func finishStop() async {
        let active = Array(peers.values); peers.removeAll()
        for peer in active { peer.task?.cancel(); peer.socket.close() }
        // Disconnected peers have already left `peers`, but their owned request
        // task can still be suspended in authorization/capture. Capture every
        // retained handle before the first suspension and join it below.
        let tasks = Array(requestTasks.values)
        let reservations = Array(tickets.values); tickets.removeAll()
        for reservation in reservations { reservation.expiry.cancel(); reservation.watcher?.cancel() }
        do { try await registry.end(Set(reservations.map(\.ticket))) } catch { Self.cleanupFailure() }
        for peer in active { await peer.task?.value }
        for task in tasks { await task.value }
    }
    private static func cleanupFailure() { FileHandle.standardError.write(Data("MuxHaven: OpenCode broker lease cleanup failed\n".utf8)) }
}
#endif
