#if os(macOS)
import Foundation
import Security
import MuxHavenCore

public enum PairingError: Error, Equatable, Sendable {
    case expired, staleApproval, busy, invalidMessage, invalidSecret, invalidInvitation, cancelled
}

/// Time is supplied only at the local boundary. No peer timestamp controls deadlines.
public protocol PairingClock: Sendable {
    func now() -> TimeInterval
    func sleep(until deadline: TimeInterval) async throws
}
public struct MonotonicPairingClock: PairingClock {
    private let origin = ContinuousClock().now
    public init() {}
    public func now() -> TimeInterval {
        let elapsed = origin.duration(to: ContinuousClock().now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }
    public func sleep(until deadline: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(max(0, deadline - now())))
    }
}
public struct PendingPairingApproval: Equatable, Sendable {
    public let attemptID: UUID
    public let peer: DeviceID
    public let label: String
}
public struct PairingCommitOutcome: Equatable, Sendable {
    public let peer: DeviceID
    public let acknowledgementDelivered: Bool
}

/// Local-owner administration only. This actor is never a RemoteMessage dispatcher.
/// Its owner must cancel before releasing it. All Tasks/channels/listeners belong to a
/// generation; resources returned after an awaited startup are closed when superseded.
public actor PairingCoordinator {
    private let identity: DeviceTLSIdentity
    private let hostID: UUID
    private let binding: LANListenerBinding
    private let store: RemoteAccessStore
    private let clock: any PairingClock
    private let startListener: @Sendable (LANListenerBinding, DeviceTLSIdentity) async throws -> TLSListener
    private let acknowledge: @Sendable (UUID, UUID, TLSChannel) async throws -> Void
    private var generation = UUID()
    private var invitation: PairingInvitation?
    private var deadline: TimeInterval?
    private var listener: TLSListener?
    private var accepting: Task<Void, Never>?
    private var expiring: Task<Void, Never>?
    private var reads: [UUID: Task<Void, Never>] = [:]
    private var channels: [UUID: TLSChannel] = [:]
    private var pending: (approval: PendingPairingApproval, channelID: UUID)?
    private var invalidSecrets = 0
    private var outboundTask: Task<Void, Error>?
    private var outboundAttempt: UUID?
    public private(set) var lastCommit: PairingCommitOutcome?

    public init(identity: DeviceTLSIdentity, hostID: UUID, binding: LANListenerBinding,
                store: RemoteAccessStore, clock: any PairingClock = MonotonicPairingClock()) {
        self.identity = identity; self.hostID = hostID; self.binding = binding
        self.store = store; self.clock = clock
        startListener = { binding, identity in try await LANTLS.listen(binding: binding, identity: identity, policy: .pairing) }
        acknowledge = { attempt, host, channel in try await PairingWire.write(.approved(attemptID: attempt, hostID: host), to: channel) }
    }

    // The external async startup boundary can be suspended after a real native handoff.
    init(identity: DeviceTLSIdentity, hostID: UUID, binding: LANListenerBinding,
         store: RemoteAccessStore, clock: any PairingClock,
         startListener: @escaping @Sendable (LANListenerBinding, DeviceTLSIdentity) async throws -> TLSListener,
         acknowledge: @escaping @Sendable (UUID, UUID, TLSChannel) async throws -> Void = { attempt, host, channel in
             try await PairingWire.write(.approved(attemptID: attempt, hostID: host), to: channel)
         }) {
        self.identity = identity; self.hostID = hostID; self.binding = binding
        self.store = store; self.clock = clock; self.startListener = startListener; self.acknowledge = acknowledge
    }

    deinit {
        accepting?.cancel(); expiring?.cancel(); outboundTask?.cancel()
        for task in reads.values { task.cancel() }
    }

    public func begin(endpoint: LANEndpoint) async throws -> PairingInvitation {
        let token = UUID()
        generation = token
        let old = detachResources()
        await stop(old)
        guard generation == token else { throw PairingError.cancelled }
        // The caller supplies the regular endpoint for this exact owner-selected address.
        guard endpoint.address == binding.address else { throw PairingError.invalidInvitation }
        let ephemeral = try LANListenerBinding(address: binding.address, port: nil, interface: binding.interface)
        let created = try await startListener(ephemeral, identity)
        guard generation == token, !Task.isCancelled else { await created.stop(); throw PairingError.cancelled }
        var secret = Data(count: 32)
        let result = secret.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard result == errSecSuccess else { await created.stop(); throw PairingError.invalidInvitation }
        let value = try PairingInvitation(deviceID: identity.deviceID, pairingEndpoint: created.boundEndpoint,
                                          serviceEndpoint: endpoint, secret: secret)
        listener = created; invitation = value; invalidSecrets = 0; lastCommit = nil
        let limit = clock.now() + 120
        deadline = limit
        let clock = self.clock
        expiring = Task { [weak self] in
            do { try await clock.sleep(until: limit); await self?.expire(token: token) }
            catch { /* Cancellation belongs to generation cleanup. */ }
        }
        accepting = Task { [weak self] in
            do {
                while let channel = try await created.acceptNext() {
                    guard let self else { await channel.close(); await created.stop(); return }
                    await self.accept(channel, token: token)
                }
            } catch { /* A listener error uses the same teardown as a normal end. */ }
            await self?.listenerEnded(token: token)
        }
        return value
    }

    public func currentInvitation() async -> PairingInvitation? {
        await expireIfNeeded(); return invitation
    }
    public func pendingApproval() async -> PendingPairingApproval? {
        await expireIfNeeded(); return pending?.approval
    }

    func remainingLifetime() async -> TimeInterval {
        await expireIfNeeded()
        guard let deadline else { return 0 }
        return max(0, deadline - clock.now())
    }

    public func approve(attemptID: UUID, peer: DeviceID) async throws {
        await expireIfNeeded()
        guard let active = pending, active.approval.attemptID == attemptID, active.approval.peer == peer,
              let channel = channels[active.channelID], channel.peer.deviceID == peer, invitation != nil else { throw PairingError.staleApproval }
        let token = generation
        try await channel.recheckCurrentTrust()
        await expireIfNeeded()
        guard generation == token, pending?.approval == active.approval, invitation != nil else { throw PairingError.staleApproval }
        try Task.checkCancellation()
        // No await between current/expiry validation and the durable transaction.
        try store.commitPairing(attemptID: attemptID, peer: peer, label: active.approval.label)
        pending = nil; invitation = nil; deadline = nil
        expiring?.cancel(); expiring = nil
        var delivered = false
        do { try await acknowledge(attemptID, hostID, channel); delivered = true }
        catch { /* Trust is committed. A lost ACK is reconciled using pinned regular mTLS. */ }
        guard generation == token else { return }
        lastCommit = PairingCommitOutcome(peer: peer, acknowledgementDelivered: delivered)
        await endInvitation()
    }
    public func reject(attemptID: UUID) async throws {
        await expireIfNeeded()
        guard pending?.approval.attemptID == attemptID else { throw PairingError.staleApproval }
        await endInvitation()
    }
    /// Explicit shutdown ends both directions. Inbound invitation outcomes use
    /// endInvitation() so an independent outbound attempt keeps its own lifetime.
    public func cancel() async {
        outboundTask?.cancel()
        await endInvitation()
    }

    /// Import is bounded and local. Callers own the explicit trusted transfer UI.
    public nonisolated static func parseInvitation(_ data: Data) throws -> PairingInvitation {
        guard !data.isEmpty, data.count <= 8192 else { throw PairingError.invalidInvitation }
        return try JSONDecoder().decode(PairingInvitation.self, from: data)
    }

    /// A persists the server pin/service endpoint before it can transmit the secret.
    /// Only the exact pinned TLS peer may return a commit acknowledgement.
    public func pair(invitation: PairingInvitation, label: String, localScope: String? = nil) async throws {
        guard label.utf8.count <= 256 else { throw PairingError.invalidMessage }
        guard outboundAttempt == nil else { throw PairingError.busy }
        let operation = UUID(); outboundAttempt = operation
        defer { if outboundAttempt == operation { outboundAttempt = nil; outboundTask = nil } }
        let limit = clock.now() + 120
        let clock = self.clock
        let task = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.exchange(invitation: invitation, label: label, localScope: localScope, deadline: limit) }
                group.addTask { try await clock.sleep(until: limit); throw PairingError.expired }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }
        outboundTask = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func exchange(invitation: PairingInvitation, label: String, localScope: String?, deadline: TimeInterval) async throws {
        try Task.checkCancellation()
        guard clock.now() < deadline else { throw PairingError.expired }
        _ = try store.savePending(invitation)
        let endpoint = try invitation.pairingEndpoint.connectingEndpoint(localScope: localScope)
        let channel = try await LANTLS.connect(endpoint: endpoint, identity: identity, expectedPeer: invitation.deviceID)
        do {
            try Task.checkCancellation()
            try await PairingWire.write(.request(secret: invitation.secret, label: label), to: channel)
            guard case .pending(let attempt) = try await PairingWire.read(from: channel) else { throw PairingError.invalidMessage }
            guard case .approved(let approvedAttempt, let host) = try await PairingWire.read(from: channel),
                  approvedAttempt == attempt else { throw PairingError.invalidMessage }
            try Task.checkCancellation()
            guard clock.now() < deadline else { throw PairingError.expired }
            try store.confirmPeer(channel.peer.deviceID, hostID: host)
            await channel.close()
        } catch { await channel.close(); throw error }
    }

    /// Task 9 calls after decoding a regular hello on its pinned TLS channel. This
    /// recovers pending state without another invitation, approval or reverse grant.
    public func reconcile(channel: TLSChannel, hello: RemoteHello) async throws {
        try await channel.recheckCurrentTrust()
        guard hello.minimumVersion <= 1, hello.maximumVersion >= 1 else { throw RemoteContractError.unsupportedVersion }
        try store.confirmPeer(channel.peer.deviceID, hostID: hello.hostID)
    }

    private func accept(_ channel: TLSChannel, token: UUID) async {
        guard generation == token, invitation != nil, channels.count < 4 else { await channel.close(); return }
        let id = UUID(); channels[id] = channel
        reads[id] = Task { [weak self] in
            do {
                let message = try await PairingWire.read(from: channel)
                await self?.received(message, channelID: id, token: token)
            } catch { await self?.discard(id, token: token) }
        }
    }
    private func received(_ message: PairingExchange, channelID: UUID, token: UUID) async {
        await expireIfNeeded()
        guard token == generation, let invitation, let channel = channels[channelID] else { return }
        guard case .request(let secret, let label) = message, label.utf8.count <= 256 else {
            await discard(channelID, token: token); return
        }
        guard constantTimeEqual(secret, invitation.secret) else {
            invalidSecrets += 1
            if invalidSecrets >= 5 { await endInvitation() } else { await discard(channelID, token: token) }
            return
        }
        guard pending == nil else { await discard(channelID, token: token); return }
        let approval = PendingPairingApproval(attemptID: UUID(), peer: channel.peer.deviceID, label: label)
        pending = (approval, channelID)
        do { try await PairingWire.write(.pending(attemptID: approval.attemptID), to: channel) }
        catch {
            // A disconnected pending peer cannot be substituted. Keep the key-bound
            // approval until owner rejection/expiry; commit + lost ACK is recoverable.
        }
    }
    private func discard(_ id: UUID, token: UUID) async {
        guard generation == token else { return }
        reads.removeValue(forKey: id)
        if let channel = channels.removeValue(forKey: id) { await channel.close() }
    }
    private func expireIfNeeded() async {
        if let deadline, clock.now() >= deadline { await endInvitation() }
    }
    private func expire(token: UUID) async {
        guard token == generation else { return }
        await expireIfNeeded()
    }
    private func listenerEnded(token: UUID) async {
        guard token == generation else { return }
        await endInvitation()
    }
    /// Bumps the generation before releasing inbound resources so stale callbacks cannot
    /// revive a rejected, expired, consumed or failed invitation. Outbound state is untouched.
    private func endInvitation() async {
        generation = UUID()
        await stop(detachResources())
    }
    private struct Resources: Sendable {
        let listener: TLSListener?
        let channels: [TLSChannel]
    }
    private func detachResources() -> Resources {
        accepting?.cancel(); accepting = nil; expiring?.cancel(); expiring = nil
        for task in reads.values { task.cancel() }; reads.removeAll()
        let resources = Resources(listener: listener, channels: Array(channels.values))
        listener = nil; channels.removeAll(); invitation = nil; deadline = nil; pending = nil
        return resources
    }
    private func stop(_ resources: Resources) async {
        for channel in resources.channels { await channel.close() }
        await resources.listener?.stop()
    }
}

// Explicit pairing-only allowlist. Regular session and admin tags cannot decode here.
enum PairingExchange: Codable, Sendable {
    case request(secret: Data, label: String)
    case pending(attemptID: UUID)
    case approved(attemptID: UUID, hostID: UUID)
}

enum PairingWire {
    static func write(_ message: PairingExchange, to channel: TLSChannel) async throws {
        let payload = try JSONEncoder().encode(message)
        guard payload.count <= 8192 else { throw PairingError.invalidMessage }
        let length = UInt32(payload.count)
        let prefix = Data([UInt8(length >> 24), UInt8((length >> 16) & 255), UInt8((length >> 8) & 255), UInt8(length & 255)])
        try await channel.write(prefix + payload)
    }
    static func read(from channel: TLSChannel) async throws -> PairingExchange {
        let header = try await readExactly(4, from: channel)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...8192).contains(count) else { throw PairingError.invalidMessage }
        let payload = try await readExactly(count, from: channel)
        return try JSONDecoder().decode(PairingExchange.self, from: payload)
    }
    private static func readExactly(_ count: Int, from channel: TLSChannel) async throws -> Data {
        var bytes = Data()
        while bytes.count < count {
            guard let part = try await channel.read(maxBytes: count - bytes.count), !part.isEmpty else { throw PairingError.invalidMessage }
            bytes.append(part)
        }
        return bytes
    }
}

private func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == 32, rhs.count == 32 else { return false }
    var difference: UInt8 = 0
    for index in 0..<32 { difference |= lhs[index] ^ rhs[index] }
    return difference == 0
}
#endif
