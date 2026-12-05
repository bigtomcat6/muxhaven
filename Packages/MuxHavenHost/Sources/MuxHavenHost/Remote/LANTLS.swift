#if os(macOS)
import Darwin
import Foundation
import Network
import Security
import Synchronization
import MuxHavenCore

public enum LANTLSError: Error, Equatable, Sendable {
    case invalidBinding, interfaceUnavailable, invalidCertificate, untrustedPeer, pinMismatch
    case handshakeTimedOut, closed, busy, invalidSize, capacityExceeded
}

/// A local selection, never an advertised endpoint. nil port requests kernel allocation.
public struct LANListenerBinding: Sendable {
    public let address: String
    public let port: UInt16?
    public let interface: String
    fileprivate let scope: String?

    public init(address: String, port: UInt16?, interface: String) throws {
        try self.init(selectedAddress: address, port: port, interface: interface)
        try validateAddress()
    }

    /// Validates the durable selection without consulting the live network.
    init(selectedAddress address: String, port: UInt16?, interface: String) throws {
        let endpoint: LANEndpoint
        do { endpoint = try LANEndpoint(address: address, port: port ?? 1, scope: nil) }
        catch RemoteContractError.localScopeRequired {
            endpoint = try LANEndpoint(address: address, port: port ?? 1, scope: interface)
        }
        guard !interface.isEmpty, interface.utf8.count < Int(IFNAMSIZ),
              interface.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45, 46, 95].contains($0) }) else {
            throw LANTLSError.invalidBinding
        }
        self.address = address; self.port = port; self.interface = interface; self.scope = endpoint.scope
    }

    fileprivate var host: NWEndpoint.Host {
        .init(scope.map { address + "%" + $0 } ?? address)
    }

    fileprivate func validateAddress() throws {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0 else { throw LANTLSError.interfaceUnavailable }
        defer { freeifaddrs(addresses) }
        var cursor = addresses
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard String(cString: entry.pointee.ifa_name) == interface,
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let sockaddr = entry.pointee.ifa_addr,
                  sockaddr.pointee.sa_family == AF_INET || sockaddr.pointee.sa_family == AF_INET6 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sockaddr, socklen_t(sockaddr.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let numeric = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self).split(separator: "%")[0]
                if NWEndpoint.Host(String(numeric)) == NWEndpoint.Host(address) { return }
            }
        }
        throw LANTLSError.invalidBinding
    }
}

/// Task 4 supplies an authoritative, thread-safe local-store lookup; no network or UI work here.
public protocol TLSCurrentTrust: Sendable {
    func isCurrentlyTrusted(_ deviceID: DeviceID) throws -> Bool
}

public enum TLSAdmissionPolicy: Sendable {
    /// Certificate authentication only. This grants no session authorization.
    case pairing
    case registeredPeers(any TLSCurrentTrust)

    fileprivate func validate(_ deviceID: DeviceID) throws {
        if case .registeredPeers(let trust) = self, try !trust.isCurrentlyTrusted(deviceID) {
            throw LANTLSError.untrustedPeer
        }
    }
}

public struct TLSPeerEvidence: Sendable {
    public let deviceID: DeviceID
    public let certificateDER: Data
    public let tlsVersion: UInt16
    public let earlyDataAccepted: Bool
}

public enum LANTLS {
    public static func connect(endpoint: LANEndpoint, identity: DeviceTLSIdentity, expectedPeer: DeviceID) async throws -> TLSChannel {
        let queue = DispatchQueue(label: "com.muxhaven.lan.client")
        let verification = TLSVerificationOutcome()
        let parameters = try parameters(identity: identity, policy: .pairing, pin: expectedPeer, queue: queue, verification: verification)
        let address = endpoint.scope.map { endpoint.address + "%" + $0 } ?? endpoint.address
        let connection = NWConnection(host: .init(address), port: .init(rawValue: endpoint.port)!, using: parameters)
        let transport = TLSConnection(connection: connection, queue: queue, policy: .pairing, pin: expectedPeer, verification: verification)
        verification.setHandler { [weak transport] error in transport?.finish(error) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    transport.begin { continuation.resume(with: $0) }
                }
            }
        } onCancel: { queue.async { transport.finish(CancellationError()) } }
    }

    public static func listen(binding: LANListenerBinding, identity: DeviceTLSIdentity, policy: TLSAdmissionPolicy) async throws -> TLSListener {
        let interface = try await InterfaceSelection(binding: binding).resolve()
        try Task.checkCancellation()
        try binding.validateAddress()
        let queue = DispatchQueue(label: "com.muxhaven.lan.listener")
        let parameters = try parameters(identity: identity, policy: policy, pin: nil, queue: queue)
        parameters.requiredInterface = interface
        parameters.requiredLocalEndpoint = .hostPort(host: binding.host, port: .init(rawValue: binding.port ?? 0)!)
        let listener = try NWListener(using: parameters)
        return try await TLSListener.start(listener: listener, binding: binding, policy: policy, queue: queue)
    }

    static func parameters(identity: DeviceTLSIdentity, policy: TLSAdmissionPolicy, pin: DeviceID?, queue: DispatchQueue, verification: TLSVerificationOutcome? = nil) throws -> NWParameters {
        guard let localIdentity = sec_identity_create(identity.identity) else { throw LANTLSError.invalidCertificate }
        // One-to-one NetworkConnection has no explicit start/cancel (including idle close).
        // Reserve and start handshakes without issuing any application send/receive.
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, localIdentity)
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(options.securityProtocolOptions, true)
        // 0-RTT requires resumption/PSK. Disable resumption and tickets as well as Fast Open;
        // the public legacy options have no independent early-data enable switch.
        sec_protocol_options_set_tls_tickets_enabled(options.securityProtocolOptions, false)
        let tcp = NWProtocolTCP.Options()
        tcp.enableFastOpen = false
        let parameters = NWParameters(tls: options, tcp: tcp)
        parameters.allowFastOpen = false
        sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
        sec_protocol_options_set_tls_false_start_enabled(options.securityProtocolOptions, false)
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { metadata, trust, complete in
            do {
                let nativeTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard SecTrustSetNetworkFetchAllowed(nativeTrust, false) == errSecSuccess else { throw LANTLSError.invalidCertificate }
                let evidence = try peerEvidence(metadata)
                if let pin, evidence.deviceID != pin { throw LANTLSError.pinMismatch }
                try policy.validate(evidence.deviceID)
                complete(true)
            } catch {
                let failure = error as? LANTLSError ?? .invalidCertificate
                verification?.record(failure)
                complete(false)
                verification?.reject(failure)
            }
        }, queue)
        return parameters
    }

    fileprivate static func peerEvidence(_ metadata: sec_protocol_metadata_t) throws -> TLSPeerEvidence {
        var count = 0
        var der: Data?
        let available = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            count += 1
            guard count == 1 else { return }
            let native = sec_certificate_copy_ref(certificate).takeRetainedValue()
            let data = SecCertificateCopyData(native)
            guard CFDataGetLength(data) <= 16 * 1024 else { return }
            der = data as Data
        }
        guard available, count == 1, let der else { throw LANTLSError.invalidCertificate }
        try DeviceCertificate.validate(certificateDER: der, now: Date())
        let deviceID = try DeviceCertificate.deviceID(certificateDER: der)
        return TLSPeerEvidence(deviceID: deviceID, certificateDER: der,
                               tlsVersion: sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata).rawValue,
                               earlyDataAccepted: sec_protocol_metadata_get_early_data_accepted(metadata))
    }
}

/// Only an outbound connection owns this callback; listener verification is never shared
/// between peers. Registration is synchronized; rejection invokes it on the TLS queue.
final class TLSVerificationOutcome: Sendable {
    private let recorded = Mutex<LANTLSError?>(nil)
    var failure: LANTLSError? { recorded.withLock { $0 } }
    func record(_ error: LANTLSError) { recorded.withLock { $0 = error } }
    private let handler = Mutex<(@Sendable (LANTLSError) -> Void)?>(nil)
    func setHandler(_ value: @escaping @Sendable (LANTLSError) -> Void) { handler.withLock { $0 = value } }
    func reject(_ error: LANTLSError) { handler.withLock { $0 }?(error) }
}

/// All mutable connection state and Network callbacks are confined to queue. No callback spawns Tasks.
private final class TLSConnection: @unchecked Sendable {
    let connection: NWConnection
    let queue: DispatchQueue
    let policy: TLSAdmissionPolicy
    let pin: DeviceID?
    let verification: TLSVerificationOutcome?
    var onClose: (@Sendable () -> Void)?
    var completion: (@Sendable (Result<TLSChannel, any Error>) -> Void)?
    var deadline: DispatchWorkItem?
    var closed = false
    var ready = false
    var readContinuation: CheckedContinuation<Data?, any Error>?
    var writeContinuation: CheckedContinuation<Void, any Error>?

    init(connection: NWConnection, queue: DispatchQueue, policy: TLSAdmissionPolicy, pin: DeviceID?, verification: TLSVerificationOutcome? = nil) {
        self.connection = connection; self.queue = queue; self.policy = policy; self.pin = pin; self.verification = verification
    }

    func begin(_ completion: @escaping @Sendable (Result<TLSChannel, any Error>) -> Void) {
        guard !closed else { completion(.failure(CancellationError())); return }
        self.completion = completion
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                // A channel denotes one handshake/transport lifetime. Never silently re-admit
                // a reconnect under a gateway's existing connection identity or control grant.
                guard !self.ready else { self.finish(LANTLSError.closed); return }
                do {
                    guard let metadata = self.connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
                        throw LANTLSError.invalidCertificate
                    }
                    let peer = try LANTLS.peerEvidence(metadata.securityProtocolMetadata)
                    guard peer.tlsVersion >= 0x0304, !peer.earlyDataAccepted else { throw LANTLSError.invalidCertificate }
                    if let pin = self.pin, pin != peer.deviceID { throw LANTLSError.pinMismatch }
                    try self.policy.validate(peer.deviceID)
                    self.ready = true
                    self.deadline?.cancel(); self.deadline = nil
                    let callback = self.completion; self.completion = nil
                    callback?(.success(TLSChannel(transport: self, peer: peer)))
                } catch { self.finish(error) }
            case .failed(let error): self.finish(error)
            case .cancelled: self.finish(LANTLSError.closed)
            case .waiting(let error): self.finish(error)
            case .preparing:
                if self.ready { self.finish(LANTLSError.closed) }
            default: break
            }
        }
        let deadline = DispatchWorkItem { [weak self] in self?.finish(LANTLSError.handshakeTimedOut) }
        self.deadline = deadline
        queue.asyncAfter(deadline: .now() + 10, execute: deadline)
        connection.start(queue: queue)
    }

    func finish(_ error: any Error = LANTLSError.closed) {
        guard !closed else { return }
        let error: any Error = verification?.failure ?? error
        closed = true; ready = false
        deadline?.cancel(); deadline = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        let callback = completion; completion = nil
        callback?(.failure(error))
        readContinuation?.resume(throwing: error); readContinuation = nil
        writeContinuation?.resume(throwing: error); writeContinuation = nil
        let notify = onClose; onClose = nil; notify?()
    }

    deinit { connection.cancel() }
}

public final class TLSChannel: Sendable {
    public let peer: TLSPeerEvidence
    private let transport: TLSConnection
    fileprivate var transportID: ObjectIdentifier { ObjectIdentifier(transport) }
    fileprivate init(transport: TLSConnection, peer: TLSPeerEvidence) { self.transport = transport; self.peer = peer }

    /// One read and one write may be outstanding. There is no transport application queue.
    public func read(maxBytes: Int) async throws -> Data? {
        guard (1...1_048_576).contains(maxBytes) else { throw LANTLSError.invalidSize }
        let state = transport
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                state.queue.async {
                    guard state.ready, !state.closed else { continuation.resume(throwing: LANTLSError.closed); return }
                    guard state.readContinuation == nil else { continuation.resume(throwing: LANTLSError.busy); return }
                    state.readContinuation = continuation
                    state.connection.receive(minimumIncompleteLength: 1, maximumLength: maxBytes) { bytes, _, complete, error in
                        guard let continuation = state.readContinuation else { return }
                        state.readContinuation = nil
                        if let error { continuation.resume(throwing: error); state.finish(error) }
                        else {
                            continuation.resume(returning: bytes?.isEmpty == false ? bytes : nil)
                            if complete { state.finish() }
                        }
                    }
                }
            }
        } onCancel: { state.queue.async { state.finish(CancellationError()) } }
    }

    public func write(_ bytes: Data) async throws {
        try await write(bytes, admitting: { try $0() })
    }

    public func write(_ bytes: Data, admitting: @escaping LANGatewayWriteAdmission) async throws {
        guard bytes.count <= 1_048_576 else { throw LANTLSError.invalidSize }
        let state = transport
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.queue.async {
                    guard state.ready, !state.closed else { continuation.resume(throwing: LANTLSError.closed); return }
                    guard state.writeContinuation == nil else { continuation.resume(throwing: LANTLSError.busy); return }
                    do {
                        try admitting {
                            state.writeContinuation = continuation
                            state.connection.send(content: bytes, completion: .contentProcessed { error in
                                guard let continuation = state.writeContinuation else { return }
                                state.writeContinuation = nil
                                if let error { continuation.resume(throwing: error); state.finish(error) }
                                else { continuation.resume() }
                            })
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { state.queue.async { state.finish(CancellationError()) } }
    }

    /// Must be repeated by the eventual session gateway immediately at authorization admission.
    public func recheckCurrentTrust() async throws {
        let state = transport
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            state.queue.async {
                do {
                    guard state.ready, !state.closed else { throw LANTLSError.closed }
                    try DeviceCertificate.validate(certificateDER: self.peer.certificateDER, now: Date())
                    try state.policy.validate(self.peer.deviceID)
                    continuation.resume()
                } catch { state.finish(error); continuation.resume(throwing: error) }
            }
        }
    }

    public func close() async {
        let state = transport
        await withCheckedContinuation { continuation in state.queue.async { state.finish(); continuation.resume() } }
    }
    deinit { let state = transport; state.queue.async { state.finish() } }
}

public struct TLSListenerStatistics: Sendable {
    public let activeHandshakes: Int
    public let maximumConcurrentHandshakes: Int
    public let establishedClients: Int
    public let readyChannels: Int
    public let timedOutHandshakes: Int
}

/// queue owns all state, including the synchronous pre-start reservation and the four-slot ready queue.
public final class TLSListener: @unchecked Sendable {
    public let boundEndpoint: LANEndpoint
    private let listener: NWListener
    private let queue: DispatchQueue
    private let policy: TLSAdmissionPolicy
    private var pending: [UUID: TLSConnection] = [:]
    private var established: [UUID: TLSConnection] = [:]
    private var ready: [TLSChannel] = []
    private var waiter: CheckedContinuation<TLSChannel?, any Error>?
    private var stopped = false
    private var maximumHandshakes = 0
    private var timeouts = 0

    private init(listener: NWListener, endpoint: LANEndpoint, policy: TLSAdmissionPolicy, queue: DispatchQueue) {
        self.listener = listener; boundEndpoint = endpoint; self.policy = policy; self.queue = queue
    }

    fileprivate static func start(listener: NWListener, binding: LANListenerBinding, policy: TLSAdmissionPolicy, queue: DispatchQueue) async throws -> TLSListener {
        let startup = ListenerStartup(listener: listener, binding: binding, policy: policy, queue: queue)
        return try await startup.run()
    }

    fileprivate func configure() {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped, self.pending.count < 8 else { connection.cancel(); return }
            let id = UUID()
            let transport = TLSConnection(connection: connection, queue: self.queue, policy: self.policy, pin: nil)
            self.pending[id] = transport
            self.maximumHandshakes = max(self.maximumHandshakes, self.pending.count)
            let transportID = ObjectIdentifier(transport)
            transport.onClose = { [weak self] in
                self?.established.removeValue(forKey: id)
                self?.ready.removeAll { $0.transportID == transportID }
            }
            transport.begin { [weak self] result in
                guard let self else { transport.finish(); return }
                self.pending.removeValue(forKey: id)
                switch result {
                case .success(let channel):
                    guard !self.stopped, self.established.count < 4, self.ready.count < 4 else { transport.finish(LANTLSError.capacityExceeded); return }
                    self.established[id] = transport
                    if let waiter = self.waiter { self.waiter = nil; waiter.resume(returning: channel) }
                    else { self.ready.append(channel) }
                case .failure(let error):
                    if (error as? LANTLSError) == .handshakeTimedOut { self.timeouts += 1 }
                }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in self?.stateDidChange(state) }
    }

    private func stateDidChange(_ state: NWListener.State) {
        switch state {
        case .failed(let error): shutdown(error)
        case .cancelled: shutdown(LANTLSError.closed)
        default: break
        }
    }

    public func acceptNext() async throws -> TLSChannel? {
        return try await withTaskCancellationHandler {
            while true {
                try Task.checkCancellation()
                guard let channel = try await nextReadyChannel() else { return nil }
                do {
                    try await channel.recheckCurrentTrust()
                    return channel
                } catch {
                    // A peer that fails its post-handshake recheck or disconnects loses
                    // only its own channel. Listener failure, stop or cancellation ends accept.
                    await channel.close()
                }
            }
        } onCancel: { self.queue.async { self.shutdown(CancellationError()) } }
    }

    private func nextReadyChannel() async throws -> TLSChannel? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if self.stopped { continuation.resume(returning: nil) }
                else if !self.ready.isEmpty { continuation.resume(returning: self.ready.removeFirst()) }
                else if self.waiter != nil { continuation.resume(throwing: LANTLSError.busy) }
                else { self.waiter = continuation }
            }
        }
    }

    public func stop() async {
        await withCheckedContinuation { continuation in queue.async { self.shutdown(); continuation.resume() } }
    }

    public func statistics() async -> TLSListenerStatistics {
        await withCheckedContinuation { continuation in queue.async {
            continuation.resume(returning: TLSListenerStatistics(activeHandshakes: self.pending.count,
                maximumConcurrentHandshakes: self.maximumHandshakes, establishedClients: self.established.count,
                readyChannels: self.ready.count, timedOutHandshakes: self.timeouts))
        } }
    }

    private func shutdown(_ error: (any Error)? = nil) {
        guard !stopped else { return }
        stopped = true; listener.cancel(); listener.newConnectionHandler = nil; listener.stateUpdateHandler = nil
        let pending = Array(self.pending.values); self.pending.removeAll()
        let established = Array(self.established.values); self.established.removeAll()
        for transport in pending + established { transport.finish(error ?? LANTLSError.closed) }
        ready.removeAll()
        if let error { waiter?.resume(throwing: error) } else { waiter?.resume(returning: nil) }
        waiter = nil
    }

    deinit { listener.cancel(); for state in pending.values { state.connection.cancel() }; for state in established.values { state.connection.cancel() } }

    /// queue owns startup state. Cancellation owns the native listener only until
    /// handoff; stale native callbacks still forward terminal states to the new owner.
    final class ListenerStartup: @unchecked Sendable {
        private enum Lifecycle {
            case pending
            case failed(any Error)
            case handedOff
        }
        let listener: NWListener
        let binding: LANListenerBinding
        let policy: TLSAdmissionPolicy
        let queue: DispatchQueue
        private var continuation: CheckedContinuation<TLSListener, any Error>?
        private var lifecycle = Lifecycle.pending
        private weak var owner: TLSListener?

        init(listener: NWListener, binding: LANListenerBinding, policy: TLSAdmissionPolicy, queue: DispatchQueue) {
            self.listener = listener; self.binding = binding; self.policy = policy; self.queue = queue
        }
        func run() async throws -> TLSListener {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in queue.async {
                    if case .failed(let error) = self.lifecycle { continuation.resume(throwing: error); return }
                    guard case .pending = self.lifecycle else { continuation.resume(throwing: LANTLSError.closed); return }
                    self.continuation = continuation
                    self.listener.stateUpdateHandler = { self.stateDidChange($0) }
                    self.listener.newConnectionHandler = { $0.cancel() }
                    self.listener.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 5) { self.fail(LANTLSError.interfaceUnavailable) }
                } }
            } onCancel: { self.queue.async { self.cancel() } }
        }
        func cancel() { fail(CancellationError()) }

        func stateDidChange(_ state: NWListener.State) {
            switch lifecycle {
            case .failed: return
            case .handedOff:
                owner?.stateDidChange(state)
                return
            case .pending: break
            }
            switch state {
            case .ready:
                do {
                    guard let port = listener.port?.rawValue, port > 0 else { throw LANTLSError.invalidBinding }
                    try binding.validateAddress()
                    let endpoint = try LANEndpoint(address: binding.address, port: port, scope: binding.scope)
                    let result = TLSListener(listener: listener, endpoint: endpoint, policy: policy, queue: queue)
                    result.configure()
                    owner = result
                    lifecycle = .handedOff
                    let continuation = self.continuation; self.continuation = nil
                    continuation?.resume(returning: result)
                } catch { fail(error) }
            case .failed(let error), .waiting(let error): fail(error)
            case .cancelled: fail(LANTLSError.closed)
            default: break
            }
        }
        private func fail(_ error: any Error) {
            guard case .pending = lifecycle else { return }
            lifecycle = .failed(error)
            listener.stateUpdateHandler = nil; listener.cancel()
            let continuation = self.continuation; self.continuation = nil
            continuation?.resume(throwing: error)
        }
    }
}

/// The path monitor is temporary; exact address ownership is separately validated with getifaddrs.
/// queue owns the continuation, completion flag and monitor callbacks.
private final class InterfaceSelection: @unchecked Sendable {
    let binding: LANListenerBinding
    let monitor: NWPathMonitor
    let queue = DispatchQueue(label: "com.muxhaven.lan.interface")
    var continuation: CheckedContinuation<NWInterface, any Error>?
    var finished = false
    init(binding: LANListenerBinding) {
        self.binding = binding
        monitor = binding.interface == "lo0" ? NWPathMonitor(requiredInterfaceType: .loopback) : NWPathMonitor()
    }
    func resolve() async throws -> NWInterface {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in queue.async {
                guard !self.finished else { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                self.monitor.pathUpdateHandler = { path in
                    if let interface = path.availableInterfaces.first(where: { $0.name == self.binding.interface }) {
                        self.complete(.success(interface))
                    } else { self.complete(.failure(LANTLSError.interfaceUnavailable)) }
                }
                self.monitor.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 5) { self.complete(.failure(LANTLSError.interfaceUnavailable)) }
            } }
        } onCancel: { self.queue.async { self.complete(.failure(CancellationError())) } }
    }
    func complete(_ result: Result<NWInterface, any Error>) {
        guard !finished else { return }; finished = true
        monitor.pathUpdateHandler = nil; monitor.cancel()
        continuation?.resume(with: result); continuation = nil
    }
}
#endif
