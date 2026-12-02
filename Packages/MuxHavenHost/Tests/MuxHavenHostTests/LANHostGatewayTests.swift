#if os(macOS)
import Foundation
import Darwin
import SwiftTerm
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

private enum GatewayTestError: Error, Equatable {
    case closed, unexpectedMessage, timeout
}

private let testBuild = RuntimeBuildIdentity(version: "test", build: "test")

/// Deterministic transport. The test feeds complete frames and drains complete frames; the
/// gateway still exercises its real framing decoder, scheduler and write ordering.
private final class SyntheticGatewayChannel: LANGatewayChannel, @unchecked Sendable {
    private struct State {
        var closed = false
        var blocked = false
        var closeBlocked = false
        var closePending = false
        var closes: [CheckedContinuation<Void, Never>] = []
        var reads = 0
        var rejectedWrites = 0
        var pendingWrites: [(Data, CheckedContinuation<Void, any Error>)] = []
        /// Bounded hold: after this many further writes, every later frame parks. Used to place
        /// a deterministic cut between the successor descriptor and the snapshot chunks that
        /// actually deliver it.
        var holdAfter: Int?
        var writesSinceHold = 0
    }

    let peer: TLSPeerEvidence
    private let inbound: AsyncStream<Data>.Continuation
    private let outbound: AsyncStream<Data>.Continuation
    private var inboundIterator: AsyncStream<Data>.Iterator
    private var outboundIterator: AsyncStream<Data>.Iterator
    private let state = Mutex(State())
    let writeAdmissionGate = GatewayReadGate()

    init(deviceID: DeviceID, tlsVersion: UInt16 = 0x0304, earlyData: Bool = false) {
        peer = TLSPeerEvidence(deviceID: deviceID, certificateDER: Data([1]),
                               tlsVersion: tlsVersion, earlyDataAccepted: earlyData)
        let inboundPair = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let outboundPair = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        inbound = inboundPair.continuation
        outbound = outboundPair.continuation
        inboundIterator = inboundPair.stream.makeAsyncIterator()
        outboundIterator = outboundPair.stream.makeAsyncIterator()
    }

    var isClosed: Bool { state.withLock { $0.closed } }
    var isClosePending: Bool { state.withLock { $0.closePending } }
    var readCount: Int { state.withLock { $0.reads } }
    var rejectedWrites: Int { state.withLock { $0.rejectedWrites } }
    var hasPendingWrite: Bool { state.withLock { !$0.pendingWrites.isEmpty } }

    func read(maxBytes: Int) async throws -> Data? {
        guard (1...1_048_576).contains(maxBytes) else { throw LANGatewayError.invalidMessage }
        guard let bytes = await inboundIterator.next() else { return nil }
        state.withLock { $0.reads += 1 }
        return bytes
    }

    func write(_ bytes: Data, admitting: @escaping LANGatewayWriteAdmission) async throws {
        await writeAdmissionGate.arriveAndWait()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            do {
                try admitting {
                    try state.withLock { value in
                        guard !value.closed else { throw GatewayTestError.closed }
                        // A bounded hold parks writes after N successful frames so a test can
                        // place a cut between the successor descriptor and the snapshot chunks
                        // that actually deliver it. The counter only advances on admitted writes;
                        // blocked or closed transports never consume the budget.
                        let parked = value.blocked
                            || (value.holdAfter.map { value.writesSinceHold >= $0 } ?? false)
                        if parked {
                            value.pendingWrites.append((bytes, continuation))
                        } else {
                            value.writesSinceHold += 1
                            outbound.yield(bytes)
                            continuation.resume()
                        }
                    }
                }
            } catch {
                state.withLock { $0.rejectedWrites += 1 }
                continuation.resume(throwing: error)
            }
        }
    }

    func close() async {
        let wait = state.withLock { value -> Bool in
            guard !value.closed, value.closeBlocked else { return false }
            value.closePending = true
            return true
        }
        if wait {
            await withCheckedContinuation { continuation in
                var resumeNow = false
                state.withLock { value in
                    if value.closed || !value.closeBlocked { resumeNow = true }
                    else { value.closes.append(continuation) }
                }
                if resumeNow { continuation.resume() }
            }
        }
        settleClose()
    }

    /// Simulates a transport whose close cannot complete while the connection is torn down.
    func blockClose() { state.withLock { $0.closeBlocked = true } }

    /// Lets a simulated blocked close finish, as an abandoned kernel close eventually would.
    func finishBlockedClose() {
        var pending: [CheckedContinuation<Void, Never>] = []
        state.withLock { value in
            value.closeBlocked = false
            pending = value.closes
            value.closes.removeAll()
        }
        for continuation in pending { continuation.resume() }
    }

    private func settleClose() {
        var pendingWrites: [(Data, CheckedContinuation<Void, any Error>)] = []
        var pendingCloses: [CheckedContinuation<Void, Never>] = []
        let alreadyClosed = state.withLock { value -> Bool in
            guard !value.closed else { return true }
            value.closed = true
            value.closePending = false
            pendingWrites = value.pendingWrites
            value.pendingWrites.removeAll()
            pendingCloses = value.closes
            value.closes.removeAll()
            return false
        }
        guard !alreadyClosed else { return }
        for (_, continuation) in pendingWrites {
            continuation.resume(throwing: GatewayTestError.closed)
        }
        for continuation in pendingCloses { continuation.resume() }
        inbound.finish()
        outbound.finish()
    }

    func feed(_ message: RemoteMessage) throws {
        inbound.yield(try RemoteWireCodec.encode(message))
    }

    func feed(raw: Data) { inbound.yield(raw) }

    func blockWrites() { state.withLock { $0.blocked = true } }

    /// Parks writes after exactly `count` further successful frames have been admitted. The
    /// counter resets on every call so a test can place multiple deterministic stalls; it
    /// only advances on admitted writes, never on blocked or closed transports.
    func holdAfterWrites(_ count: Int) {
        state.withLock { value in
            value.holdAfter = max(count, 0)
            value.writesSinceHold = 0
        }
    }

    func unblockWrites() {
        var pending: [(Data, CheckedContinuation<Void, any Error>)] = []
        state.withLock { value in
            value.blocked = false
            value.holdAfter = nil
            value.writesSinceHold = 0
            pending = value.pendingWrites
            value.pendingWrites.removeAll()
        }
        for (bytes, continuation) in pending {
            outbound.yield(bytes)
            continuation.resume()
        }
    }

    func nextMessage(skipHeartbeats: Bool = true) async throws -> RemoteMessage {
        guard let message = try await nextMessageOrNil(skipHeartbeats: skipHeartbeats) else {
            throw GatewayTestError.closed
        }
        return message
    }

    func nextMessageOrNil(skipHeartbeats: Bool = true) async throws -> RemoteMessage? {
        while let frame = await outboundIterator.next() {
            guard frame.count > 4 else { throw GatewayTestError.unexpectedMessage }
            let message = try RemoteMessage.decodeFrame(Data(frame.dropFirst(4)))
            if skipHeartbeats, case .heartbeat = message.payload { continue }
            return message
        }
        return nil
    }
}

private final class GatewayTestClient {
    let channel: SyntheticGatewayChannel
    private(set) var connectionID: UUID
    private(set) var generation: UUID
    private var sequence: UInt64 = 1

    init(channel: SyntheticGatewayChannel) {
        self.channel = channel
        connectionID = UUID()
        generation = UUID()
    }

    func sendHello(hostID: UUID, minimum: Int = 1, maximum: Int = 1,
                   capabilities: RemoteCapabilities = [.view, .requestControl]) throws {
        try send(payload: .hello(RemoteHello(minimumVersion: minimum, maximumVersion: maximum,
                                             hostID: hostID, build: testBuild,
                                             capabilities: capabilities)))
    }

    func adopt(hello message: RemoteMessage) {
        connectionID = message.connectionID
        generation = message.generation
        sequence = max(sequence, message.sequence + 1)
    }

    func send(payload: RemoteMessage.Payload, requestID: UUID = UUID()) throws {
        try sendRaw(payload: payload, requestID: requestID, sequence: sequence)
        sequence += 1
    }

    func sendRaw(payload: RemoteMessage.Payload, requestID: UUID = UUID(),
                 sequence: UInt64) throws {
        try channel.feed(try RemoteMessage(requestID: requestID, connectionID: connectionID,
                                          generation: generation, sequence: sequence,
                                          payload: payload))
    }

    func attach(_ session: RemoteSessionReference) throws {
        try send(payload: .attach(.request(session: session)))
    }

    @discardableResult
    func requestControl(session: RemoteSessionReference, attachmentID: UUID,
                        deviceID: DeviceID,
                        appliedSnapshot: AppliedSnapshot? = nil) throws -> UUID {
        let request = ControlRequest(id: UUID(), deviceID: deviceID,
                                     connectionID: connectionID, generation: generation,
                                     session: session, attachmentID: attachmentID,
                                     appliedSnapshot: appliedSnapshot)
        let envelopeID = UUID()
        try send(payload: .requestControl(request), requestID: envelopeID)
        return envelopeID
    }

    func sendInput(_ grant: ControlGrant, sequence: UInt64, event: RemoteInputEvent,
                   appliedSnapshot: AppliedSnapshot? = nil) throws {
        try send(payload: .input(RemoteInput(grant: grant, inputSequence: sequence, event: event,
                                             appliedSnapshot: appliedSnapshot)))
    }

    func prove(_ proof: AppliedSnapshot) throws {
        try send(payload: .appliedSnapshot(proof))
    }
}

private final class GatewayTrust: LANGatewayTrust, @unchecked Sendable {
    private struct State {
        var trusted: Set<DeviceID>
        var disabled = false
    }
    private let state: Mutex<State>
    private let observers = Mutex<[UUID: AsyncStream<RemoteAccessChange>.Continuation]>([:])
    private let depthKey = UUID().uuidString
    private let maximumDepth = Mutex(0)

    var proofDepth: Int { Thread.current.threadDictionary[depthKey] as? Int ?? 0 }
    var maximumProofDepth: Int { maximumDepth.withLock { $0 } }

    init(ids: Set<DeviceID>, disabled: Bool = false) {
        state = Mutex(State(trusted: ids, disabled: disabled))
    }

    func isCurrentlyTrusted(_ deviceID: DeviceID) throws -> Bool {
        state.withLock { !$0.disabled && $0.trusted.contains(deviceID) }
    }
    func writeAdmission(for deviceID: DeviceID) -> LANGatewayWriteAdmission {
        return { submit in
            let depth = self.proofDepth + 1
            self.maximumDepth.withLock { $0 = max($0, depth) }
            // Report reentry without blocking on the nonrecursive trust mutex.
            guard depth == 1 else { throw GatewayTestError.unexpectedMessage }
            Thread.current.threadDictionary[self.depthKey] = depth
            defer { Thread.current.threadDictionary.removeObject(forKey: self.depthKey) }
            try self.state.withLock { value in
                guard !value.disabled, value.trusted.contains(deviceID) else {
                    throw LANTLSError.untrustedPeer
                }
                try submit()
            }
        }
    }
    var isAccessDisabled: Bool { state.withLock { $0.disabled } }

    /// Mirrors the durable store: one bounded stream per observer, removed on termination.
    func accessChanges() -> AsyncStream<RemoteAccessChange> {
        let id = UUID()
        let pair = AsyncStream<RemoteAccessChange>.makeStream(bufferingPolicy: .bufferingOldest(64))
        observers.withLock { $0[id] = pair.continuation }
        pair.continuation.onTermination = { [weak self] _ in
            _ = self?.observers.withLock { $0.removeValue(forKey: id) }
        }
        return pair.stream
    }

    /// Denies the device without notifying observers, like a store read that changed
    /// independently of this Host's published lifecycle events.
    func setTrusted(_ ids: Set<DeviceID>) { state.withLock { $0.trusted = ids } }

    /// Denies and publishes in the durable store's order so the prompt fence is observable.
    func revoke(_ deviceID: DeviceID) {
        state.withLock { _ = $0.trusted.remove(deviceID) }
        publish(.revokedInbound(deviceID))
    }

    func disableAccess() {
        state.withLock { $0.disabled = true }
        publish(.accessDisabled)
    }

    private func publish(_ change: RemoteAccessChange) {
        for subscriber in observers.withLock({ Array($0.values) }) {
            if case .dropped = subscriber.yield(change) { subscriber.finish() }
        }
    }
}

/// Parks source reads until the test releases them, so authorization loss can be placed
/// deterministically inside a `sessions()`/`preview()` suspension.
private final class GatewayReadGate: @unchecked Sendable {
    private struct State {
        var blocked = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    var isWaiting: Bool { state.withLock { !$0.waiters.isEmpty } }

    func block() { state.withLock { $0.blocked = true } }

    func release() {
        let waiters = state.withLock { value -> [CheckedContinuation<Void, Never>] in
            value.blocked = false
            let waiters = value.waiters
            value.waiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func arriveAndWait() async {
        await withCheckedContinuation { continuation in
            var admitted = false
            state.withLock { value in
                if value.blocked { value.waiters.append(continuation) } else { admitted = true }
            }
            if admitted { continuation.resume() }
        }
    }
}

private final class GatewayTarget: RemoteControlTerminal, @unchecked Sendable {
    struct State {
        var live = true
        var inputs: [[UInt8]] = []
        var focused: Bool?
        var grid: (columns: Int, rows: Int)?
        var detached: [UUID] = []
        var controlAttachment: UUID?
        /// Holds admitted input as if it were still queued for the kernel, so a test can
        /// observe a presentation cut discarding it before it reaches the PTY.
        var holding = false
        var held: [RemoteInputEvent] = []
        var cutEpochs: [UUID] = []
    }
    let terminalID: TerminalSessionID
    private let state = Mutex(State())

    init(terminalID: TerminalSessionID) { self.terminalID = terminalID }

    var isLive: Bool { state.withLock { $0.live } }
    var inputs: [[UInt8]] { state.withLock { $0.inputs } }
    var focused: Bool? { state.withLock { $0.focused } }
    var grid: (columns: Int, rows: Int)? { state.withLock { $0.grid } }
    var detached: [UUID] { state.withLock { $0.detached } }
    var controlAttachment: UUID? { state.withLock { $0.controlAttachment } }
    var cutEpochs: [UUID] { state.withLock { $0.cutEpochs } }
    var heldInputCount: Int { state.withLock { $0.held.count } }
    let clearingControl = Mutex<(@Sendable () -> Void)?>(nil)

    func detach(_ id: UUID) { state.withLock { $0.detached.append(id) } }
    func holdInputs() { state.withLock { $0.holding = true } }

    /// Applies input a kernel write would have executed after admission.
    func flushHeldInputs() {
        let held = state.withLock { value -> [RemoteInputEvent] in
            let held = value.held
            value.held.removeAll()
            return held
        }
        for event in held { apply(event) }
    }

    private func apply(_ event: RemoteInputEvent) {
        switch event {
        case .input(let bytes): state.withLock { $0.inputs.append(Array(bytes)) }
        case .focus(let focused): state.withLock { $0.focused = focused }
        case .resize(let grid): state.withLock { $0.grid = (grid.columns, grid.rows) }
        }
    }

    func controlInputBarrier(epoch: UUID?, attachment: UUID?, bounded: Bool,
                             remoteAdmission: RemoteEffectAdmission?) {
        if epoch == nil { clearingControl.withLock { $0 }?() }
        state.withLock { value in
            if value.controlAttachment != nil, attachment == nil { value.focused = false }
            value.controlAttachment = attachment
        }
    }

    func cutControlInput(epoch: UUID, attachment: UUID,
                         remoteAdmission: RemoteEffectAdmission?) {
        state.withLock { value in
            guard value.controlAttachment == attachment else { return }
            value.held.removeAll()
            value.cutEpochs.append(epoch)
        }
    }

    func admitControlInput(epoch: UUID, attachment: UUID, event: RemoteInputEvent,
                           completion: (@Sendable (Result<Void, any Error>) -> Void)?) throws {
        let held = state.withLock { value -> Bool in
            guard value.holding else { return false }
            value.held.append(event)
            return true
        }
        if !held { apply(event) }
        completion?(.success(()))
    }
}

private final class GatewaySource: LANHostSessionSource, @unchecked Sendable {
    private struct State {
        var sessions: [TerminalSession]
        var targets: [TerminalSessionID: GatewayTarget] = [:]
        var grids: [TerminalSessionID: TerminalGrid]
        var streams: [UUID: AsyncStream<PresentationUpdate>.Continuation] = [:]
        var streamTerminals: [UUID: TerminalSessionID] = [:]
        var streamGrids: [UUID: TerminalGrid] = [:]
        var streamSequences: [UUID: UInt64] = [:]
        var attachCount = 0
        var detachCount = 0
        var sessionReads = 0
        var previewLines: [Int] = []
        var deniedAttempts: Set<TerminalSessionID> = []
    }
    private let state: Mutex<State>
    let readGate = GatewayReadGate()
    private let defaultGrid: TerminalGrid
    private let initialBytes: [UInt8]
    private let initialResetSequence: UInt64
    private let terminal: HostedTerminal?

    init(sessions: [TerminalSession], grid: TerminalGrid, initialBytes: [UInt8] = [0x41],
         initialResetSequence: UInt64 = 1, terminal: HostedTerminal? = nil) {
        self.defaultGrid = grid
        self.initialBytes = initialBytes
        self.initialResetSequence = initialResetSequence
        self.terminal = terminal
        state = Mutex(State(sessions: sessions, grids: sessions.reduce(into: [:]) { result, session in
            result[session.id] = grid
        }))
    }

    var attachCount: Int { state.withLock { $0.attachCount } }
    var detachCount: Int { state.withLock { $0.detachCount } }
    var sessionReads: Int { state.withLock { $0.sessionReads } }
    var previewLines: [Int] { state.withLock { $0.previewLines } }
    func denyManagedAttempt(_ id: TerminalSessionID) { state.withLock { _ = $0.deniedAttempts.insert(id) } }

    func sessions() async -> [TerminalSession] {
        state.withLock { $0.sessionReads += 1 }
        await readGate.arriveAndWait()
        return state.withLock { $0.sessions }
    }

    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        state.withLock { $0.previewLines.append(lines) }
        return (0..<lines).map { "line \($0)" }
    }

    func previewRemote(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        try requireManagedAttempt(id)
        return try await preview(id, lines: lines)
    }

    private func requireManagedAttempt(_ id: TerminalSessionID) throws {
        guard state.withLock({ !$0.deniedAttempts.contains(id) && $0.sessions.contains { $0.id == id } }) else {
            throw LANGatewayError.sessionUnavailable
        }
    }

    func attachRemote(_ id: TerminalSessionID,
                      onEnd: @escaping @Sendable () -> Void) async throws -> LANHostAttachment {
        try requireManagedAttempt(id)
        if let terminal, terminal.terminalID == id, let grid = terminal.currentGrid() {
            return LANHostAttachment(attachment: try terminal.attachPassive(onEnd: onEnd), control: terminal,
                                     grid: grid, currentGrid: { terminal.currentGrid() })
        }
        let target = state.withLock { value -> GatewayTarget in
            if let existing = value.targets[id] { return existing }
            let created = GatewayTarget(terminalID: id)
            value.targets[id] = created
            return created
        }
        let grid = state.withLock { $0.grids[id] ?? defaultGrid }
        let attachmentID = UUID()
        let pair = AsyncStream<PresentationUpdate>.makeStream(bufferingPolicy: .bufferingNewest(16))
        state.withLock { value in
            value.streams[attachmentID] = pair.continuation
            value.streamTerminals[attachmentID] = id
            value.streamGrids[attachmentID] = grid
            value.streamSequences[attachmentID] = 1
            value.attachCount += 1
        }
        // Production attach awaits admission, so the first update is already a full reset.
        pair.continuation.yield(.passive(.reset(sequence: initialResetSequence, grid: grid, bytes: initialBytes)))
        let attachment = TerminalAttachment(id: attachmentID, terminalID: id,
                                            updates: pair.stream, controlling: false)
        return LANHostAttachment(attachment: attachment, control: target, grid: grid,
                                 currentGrid: { [weak self] in self?.currentGrid(id) })
    }

    func detachRemote(_ attachmentID: UUID) async {
        terminal?.detach(attachmentID)
        var continuation: AsyncStream<PresentationUpdate>.Continuation?
        state.withLock { value in
            continuation = value.streams.removeValue(forKey: attachmentID)
            value.streamTerminals.removeValue(forKey: attachmentID)
            value.streamGrids.removeValue(forKey: attachmentID)
            value.streamSequences.removeValue(forKey: attachmentID)
            if continuation != nil { value.detachCount += 1 }
        }
        continuation?.finish()
    }

    func emit(attachmentID: UUID, bytes: [UInt8]) {
        let entry = state.withLock { value -> (AsyncStream<PresentationUpdate>.Continuation, UInt64, TerminalGrid?)? in
            guard let continuation = value.streams[attachmentID],
                  let terminal = value.streamTerminals[attachmentID] else { return nil }
            let grid = value.grids[terminal] ?? defaultGrid
            let previous = value.streamGrids[attachmentID]
            let sequence = (value.streamSequences[attachmentID] ?? 0) + 1
            value.streamSequences[attachmentID] = sequence
            if previous != grid {
                value.streamGrids[attachmentID] = grid
                return (continuation, sequence, grid)
            }
            return (continuation, sequence, nil)
        }
        guard let (continuation, sequence, resetGrid) = entry else { return }
        if let resetGrid {
            continuation.yield(.passive(.reset(sequence: sequence, grid: resetGrid, bytes: bytes)))
        } else {
            continuation.yield(.passive(.delta(sequence: sequence, bytes: bytes)))
        }
    }

    func setGrid(_ id: TerminalSessionID, columns: Int, rows: Int) throws {
        let grid = try TerminalGrid(columns: columns, rows: rows)
        state.withLock { $0.grids[id] = grid }
    }

    /// Delivers an arbitrary passive event without maintaining the source's own linear
    /// sequence bookkeeping, so a test can inject a deliberate continuity gap.
    func emitPassive(attachmentID: UUID, update: PassivePresentationUpdate) {
        let continuation = state.withLock { $0.streams[attachmentID] }
        continuation?.yield(.passive(update))
    }

    func finishStream(attachmentID: UUID) {
        state.withLock { $0.streams[attachmentID] }?.finish()
    }

    func currentGrid(_ id: TerminalSessionID) -> TerminalGrid? {
        state.withLock { $0.grids[id] ?? defaultGrid }
    }
}

private final class GatewayLocalPeer {
    let peer: HostPeer
    private let descriptors: [Int32]

    init() throws {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw GatewayTestError.unexpectedMessage
        }
        descriptors = sockets
        peer = try HostPeer.verifiedUnix(descriptor: sockets[0])
    }

    func finish() { for descriptor in descriptors { Darwin.close(descriptor) } }
}

private final class GatewayTestClock: LANGatewayClock, @unchecked Sendable {
    private struct Waiter {
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }
    private struct State {
        var now = ContinuousClock.now
        var waiters: [UUID: Waiter] = [:]
    }
    private let state = Mutex(State())

    func now() -> ContinuousClock.Instant { state.withLock { $0.now } }

    func sleep(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var immediate = false
                state.withLock { value in
                    if value.now >= deadline { immediate = true }
                    else { value.waiters[id] = Waiter(deadline: deadline, continuation: continuation) }
                }
                if immediate { continuation.resume(); return }
                // Close the cancellation race between installing the handler and storing
                // the waiter: a cancelled task must not leave an unresumed continuation.
                if Task.isCancelled {
                    let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
                    waiter?.continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration, wakeSleepers: Bool = true) {
        var due: [Waiter] = []
        state.withLock { value in
            value.now = value.now + duration
            guard wakeSleepers else { return }
            let ids = value.waiters.filter { $0.value.deadline <= value.now }.map(\.key)
            for id in ids {
                if let waiter = value.waiters.removeValue(forKey: id) { due.append(waiter) }
            }
        }
        for waiter in due { waiter.continuation.resume() }
    }

    func hasWaiter(until deadline: ContinuousClock.Instant) -> Bool {
        state.withLock { value in value.waiters.values.contains { $0.deadline == deadline } }
    }

    var sleeperCount: Int { state.withLock { $0.waiters.count } }
}

private struct GatewayFixture {
    let owner: HostReference
    let deviceID: DeviceID
    let clock: GatewayTestClock
    let trust: GatewayTrust
    let source: GatewaySource
    let coordinator: HostAccessCoordinator
    let gateway: LANHostGateway
    let local: GatewayLocalPeer
    let strict: TerminalSession
    let relaxed: TerminalSession
    let grid: TerminalGrid

    static func make(disabled: Bool = false, terminal: HostedTerminal? = nil,
                     controlClock: GatewayTestClock? = nil, initialResetSequence: UInt64 = 1,
                     continuity: LANHostContinuitySeam = .disabled) async throws -> GatewayFixture {
        let local = try GatewayLocalPeer()
        let clock = GatewayTestClock()
        let owner = HostReference(hostID: UUID(), generation: UUID())
        let deviceID = try DeviceID(spkiSHA256: Data(repeating: 7, count: 32))
        let trust = GatewayTrust(ids: [deviceID], disabled: disabled)
        let grid = try TerminalGrid(columns: 80, rows: 24)
        let strict = terminal?.snapshot() ?? TerminalSession(title: "alpha terminal", workingDirectory: "/tmp/alpha",
                                     harness: .shell, process: .running)
        let relaxed = TerminalSession(title: "beta terminal", workingDirectory: "/tmp/beta",
                                      harness: .shell, process: .running)
        let source = GatewaySource(sessions: [strict, relaxed], grid: grid,
                                   initialResetSequence: initialResetSequence, terminal: terminal)
        let coordinator = HostAccessCoordinator(owner: owner,
                                                now: { (controlClock ?? clock).now() })
        let gateway = LANHostGateway(owner: owner, trust: trust, coordinator: coordinator,
                                     source: source, clock: clock, continuity: continuity)
        return GatewayFixture(owner: owner, deviceID: deviceID, clock: clock, trust: trust,
                              source: source, coordinator: coordinator, gateway: gateway,
                              local: local, strict: strict, relaxed: relaxed, grid: grid)
    }

    func enableSharing() async throws {
        try await coordinator.configureSharing(enabled: true, owner: try local.peer.localOwner())
    }

    func finish() { local.finish() }
}

private struct AttachedStream {
    let attachment: RemoteAttachment
    var chunks: [RemoteSnapshotChunk] = []
    var synchronized: Bool = false
}

private func bootstrap(_ fixture: GatewayFixture,
                       channel: SyntheticGatewayChannel? = nil)
    async throws -> (SyntheticGatewayChannel, GatewayTestClient) {
    let channel = channel ?? SyntheticGatewayChannel(deviceID: fixture.deviceID)
    await fixture.gateway.accept(channel)
    let client = GatewayTestClient(channel: channel)
    try client.sendHello(hostID: fixture.owner.hostID)
    let reply = try await channel.nextMessage()
    guard case .hello(let hello) = reply.payload else { throw GatewayTestError.unexpectedMessage }
    guard hello.hostID == fixture.owner.hostID else { throw GatewayTestError.unexpectedMessage }
    client.adopt(hello: reply)
    return (channel, client)
}

private func readAttach(_ channel: SyntheticGatewayChannel,
                        rejectingTransition: Bool = false) async throws -> AttachedStream {
    var result: AttachedStream?
    while true {
        let message = try await channel.nextMessage()
        switch message.payload {
        case .continuityTransition:
            guard !rejectingTransition else { throw GatewayTestError.unexpectedMessage }
            continue
        case .attach(.attached(let attachment)):
            result = AttachedStream(attachment: attachment)
        case .snapshot(let chunk):
            guard result != nil else { throw GatewayTestError.unexpectedMessage }
            result?.chunks.append(chunk)
        case .ack(.synchronized(let attachmentID, let snapshotID)):
            guard var value = result, value.attachment.attachmentID == attachmentID,
                  value.attachment.snapshotID == snapshotID else {
                throw GatewayTestError.unexpectedMessage
            }
            value.synchronized = true
            return value
        case .error(let failure):
            throw failure
        default:
            continue
        }
    }
}

/// Skips presentation and heartbeat traffic until the next lifetime transition record arrives.
private func readTransition(_ channel: SyntheticGatewayChannel) async throws -> SnapshotLifetimeTransition {
    while true {
        let message = try await channel.nextMessage()
        switch message.payload {
        case .continuityTransition(let transition): return transition
        case .error(let failure): throw failure
        default: continue
        }
    }
}

/// Reads only the successor descriptor, leaving the snapshot chunks and synchronization ACK
/// queued behind a held transport. A test uses this to place a cut between "the client can
/// name the successor" and "the successor's bytes were actually delivered".
private func readAttachDescriptor(_ channel: SyntheticGatewayChannel) async throws -> RemoteAttachment {
    while true {
        let message = try await channel.nextMessage()
        switch message.payload {
        case .continuityTransition: continue
        case .attach(.attached(let attachment)): return attachment
        case .error(let failure): throw failure
        default: continue
        }
    }
}

private func requireTarget(_ fixture: GatewayFixture,
                           _ id: TerminalSessionID) throws -> GatewayTarget {
    try #require(fixture.source.target(id))
}

/// Consumes frames until the peer closes, returning whether a typed error was observed.
private func drainUntilClosed(_ channel: SyntheticGatewayChannel) async throws -> Bool {
    var sawError = false
    while let message = try await channel.nextMessageOrNil() {
        if case .error = message.payload { sawError = true }
    }
    return sawError
}

/// An idle transport can report a diagnostic; closing under backpressure takes priority.
private func expectAccessDeniedOrClosed(_ channel: SyntheticGatewayChannel) async throws {
    if let message = try await channel.nextMessageOrNil() {
        #expect(message.payload == .error(.accessDenied))
        #expect(try await channel.nextMessageOrNil() == nil)
    }
}

private func waitForTarget(_ fixture: GatewayFixture,
                           _ id: TerminalSessionID) async throws -> GatewayTarget {
    for _ in 0..<100 {
        if let target = fixture.source.target(id) { return target }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw GatewayTestError.timeout
}

/// Yields instead of sleeping: the gateway tasks are actor-local and resume on the next
/// executor turn after the test clock or a frame advances them.
private func waitForClosed(_ channel: SyntheticGatewayChannel) async -> Bool {
    for _ in 0..<500 {
        if channel.isClosed { return true }
        await Task.yield()
    }
    return channel.isClosed
}

private func waitForClosePending(_ channel: SyntheticGatewayChannel) async -> Bool {
    for _ in 0..<500 {
        if channel.isClosePending { return true }
        await Task.yield()
    }
    return channel.isClosePending
}

private func waitForReads(_ channel: SyntheticGatewayChannel, atLeast count: Int) async -> Bool {
    for _ in 0..<500 {
        if channel.readCount >= count { return true }
        await Task.yield()
    }
    return channel.readCount >= count
}

private func waitForClockWaiter(_ clock: GatewayTestClock,
                                until deadline: ContinuousClock.Instant) async -> Bool {
    for _ in 0..<500 {
        if clock.hasWaiter(until: deadline) { return true }
        await Task.yield()
    }
    return clock.hasWaiter(until: deadline)
}

private func waitForSessionReads(_ source: GatewaySource, above count: Int) async -> Bool {
    for _ in 0..<500 {
        if source.sessionReads > count { return true }
        await Task.yield()
    }
    return source.sessionReads > count
}

private func waitForGatewayCondition(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw GatewayTestError.timeout }
        await Task.yield()
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct LANHostGatewayTests {
    @Test func rejectsUnknownDisabledAndPlaintextPeersBeforeAnyFrame() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        let unknown = try DeviceID(spkiSHA256: Data(repeating: 9, count: 32))
        let rejected = SyntheticGatewayChannel(deviceID: unknown)
        await fixture.gateway.accept(rejected)
        let rejectedClosed = await rejected.isClosed
        #expect(rejectedClosed)
        let rejectedReply = try await rejected.nextMessageOrNil()
        #expect(rejectedReply == nil)

        let early = SyntheticGatewayChannel(deviceID: fixture.deviceID, earlyData: true)
        await fixture.gateway.accept(early)
        let earlyClosed = await early.isClosed
        #expect(earlyClosed)

        let oldTLS = SyntheticGatewayChannel(deviceID: fixture.deviceID, tlsVersion: 0x0303)
        await fixture.gateway.accept(oldTLS)
        let oldTLSClosed = await oldTLS.isClosed
        #expect(oldTLSClosed)

        let disabled = try await GatewayFixture.make(disabled: true)
        defer { disabled.finish() }
        let refused = SyntheticGatewayChannel(deviceID: disabled.deviceID)
        await disabled.gateway.accept(refused)
        let refusedClosed = await refused.isClosed
        #expect(refusedClosed)
        #expect(disabled.source.attachCount == 0)
        await fixture.gateway.stop()
        await disabled.gateway.stop()
    }

    @Test func helloRequiresExactOwnerAndCompatibleVersion() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()

        let wrongHostChannel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await fixture.gateway.accept(wrongHostChannel)
        let wrongHost = GatewayTestClient(channel: wrongHostChannel)
        try wrongHost.sendHello(hostID: UUID())
        let wrongHostReply = try await wrongHostChannel.nextMessage()
        guard case .error(.incompatible) = wrongHostReply.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        _ = try await drainUntilClosed(wrongHostChannel)
        let wrongHostClosed = await wrongHostChannel.isClosed
        #expect(wrongHostClosed)

        let oldVersionChannel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await fixture.gateway.accept(oldVersionChannel)
        let oldVersion = GatewayTestClient(channel: oldVersionChannel)
        try oldVersion.sendHello(hostID: fixture.owner.hostID, minimum: 2, maximum: 2)
        let oldVersionError = try await drainUntilClosed(oldVersionChannel)
        #expect(oldVersionError)
        let oldVersionClosed = await oldVersionChannel.isClosed
        #expect(oldVersionClosed)
        await fixture.gateway.stop()
    }

    @Test func authenticatedPeerThatNeverHellosExpires() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        let channel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await fixture.gateway.accept(channel)
        // The deadline task may not have registered its clock waiter yet. Advance in
        // one-second steps with yields; whichever step it registers in, it fires within
        // the five-second budget.
        for _ in 0..<12 {
            fixture.clock.advance(by: .seconds(1))
            await Task.yield()
            if await channel.isClosed { break }
        }
        let closed = await channel.isClosed
        #expect(closed)
        let reply = try await channel.nextMessageOrNil()
        #expect(reply == nil)
        #expect(fixture.source.attachCount == 0)
        await fixture.gateway.stop()
    }

    @Test func verifiedPeerWithoutLocalSharingGetsNoSessionSurface() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        let channel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await fixture.gateway.accept(channel)
        let client = GatewayTestClient(channel: channel)
        try client.sendHello(hostID: fixture.owner.hostID)
        let sawError = try await drainUntilClosed(channel)
        #expect(sawError)
        let closed = await channel.isClosed
        #expect(closed)
        #expect(fixture.source.attachCount == 0)
        await fixture.gateway.stop()
    }

    @Test func catalogueIsDisplayOnlyClippedAndBounded() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let longTitle = String(repeating: "界", count: 200)
        let longSession = TerminalSession(title: longTitle, workingDirectory: "/tmp/long",
                                          harness: .shell, process: .running)
        let longSource = GatewaySource(sessions: [fixture.strict, longSession],
                                       grid: fixture.grid)
        let testClock = fixture.clock
        let longCoordinator = HostAccessCoordinator(owner: fixture.owner,
                                                    now: { testClock.now() })
        let longGateway = LANHostGateway(owner: fixture.owner, trust: fixture.trust,
                                         coordinator: longCoordinator, source: longSource,
                                         clock: fixture.clock)
        try await longCoordinator.configureSharing(enabled: true,
                                                   owner: try fixture.local.peer.localOwner())
        let channel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await longGateway.accept(channel)
        let client = GatewayTestClient(channel: channel)
        try client.sendHello(hostID: fixture.owner.hostID)
        let hello = try await channel.nextMessage()
        client.adopt(hello: hello)
        try client.send(payload: .catalogue(.subscribe))
        let message = try await channel.nextMessage()
        guard case .catalogue(.update(let records)) = message.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(records.count == 2)
        #expect(records[0].reference == RemoteSessionReference(hostID: fixture.owner.hostID,
                                                               terminalID: fixture.strict.id))
        #expect(records[1].title.utf8.count <= RemoteProtocolLimits.maximumLabelBytes)
        #expect(records[1].title.hasSuffix("…"))
        let encoded = try JSONEncoder().encode(records)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        let keys = Set(object.flatMap { $0.keys })
        #expect(keys.isDisjoint(with: ["environment", "argv", "configuration",
                                       "executable", "recovery", "launchEnvironment"]))
        #expect(records.allSatisfy { $0.reference.hostID == fixture.owner.hostID })
        await longGateway.stop()
        await fixture.gateway.stop()
    }

    /// Snapshot continuity is dormant: the Host neither advertises nor negotiates the bit.
    /// A request that carries a continuity binding must fail closed at the gateway before the
    /// coordinator records any ask, even though the binding matches this attachment.
    @Test func boundRequestControlFailsClosedWithoutPendingApproval() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let owner = try fixture.local.peer.localOwner()
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        let attachmentID = attached.attachment.attachmentID
        let binding = AppliedSnapshot(
            session: session, attachmentID: attachmentID,
            applied: PassiveStreamPosition(attachmentID: attachmentID,
                                           snapshotID: attached.attachment.snapshotID,
                                           position: 1))
        _ = try client.requestControl(session: session, attachmentID: attachmentID,
                                      deviceID: fixture.deviceID, appliedSnapshot: binding)

        let pending = try? await waitForPending(fixture, channel: channel)
        let closed = await channel.isClosed
        #expect(pending == nil)
        #expect(closed)
        if closed { try await expectAccessDeniedOrClosed(channel) }
        let status = try await fixture.coordinator.status(owner: owner)
        #expect(status.pendingControl.isEmpty)
        #expect(status.activeControllers.isEmpty)
        let target = fixture.source.target(fixture.strict.id)
        #expect(target == nil || target?.controlAttachment == nil)
        await fixture.gateway.stop()
    }

    /// The unbound legacy request/input path stays byte-compatible and admitted; only the
    /// new bound input record is rejected, before any coordinator sequence advance or PTY
    /// admission.
    @Test func boundInputFailsClosedBeforeAdmissionWhileUnboundLegacyStillWorks() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let owner = try fixture.local.peer.localOwner()
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        let attachmentID = attached.attachment.attachmentID
        let binding = AppliedSnapshot(
            session: session, attachmentID: attachmentID,
            applied: PassiveStreamPosition(attachmentID: attachmentID,
                                           snapshotID: attached.attachment.snapshotID,
                                           position: 1))

        _ = try client.requestControl(session: session, attachmentID: attachmentID,
                                      deviceID: fixture.deviceID)
        let pending = try await waitForPending(fixture, channel: channel)
        let grant = try await fixture.coordinator.approve(requestID: pending.request.id,
                                                         owner: owner)
        let granted = try await channel.nextMessage()
        guard case .ack(.controlGranted(let echoed)) = granted.payload, echoed == grant else {
            throw GatewayTestError.unexpectedMessage
        }

        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        let accepted = try await channel.nextMessage()
        guard case .ack(.input(let id, let epoch, let sequence)) = accepted.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(id == attachmentID && epoch == grant.epoch && sequence == 1)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])

        try client.sendInput(grant, sequence: 2, event: .input(Data([66])),
                             appliedSnapshot: binding)
        let rejected = try await channel.nextMessageOrNil()
        #expect(rejected?.payload == .error(.accessDenied))
        let closed = await waitForClosed(channel)
        #expect(closed)
        #expect(target.inputs == [[65]])
        #expect(target.grid == nil)
    }

    /// The synthetic seam is internal and never advertised: a peer that offers the continuity
    /// capability still gets a hello without it. A reset then fences the existing grant's input
    /// lane before the successor snapshot leaves the Host.
    @Test func syntheticContinuitySeamFencesResetInputUntilAppliedProof() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let channel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await fixture.gateway.accept(channel)
        let client = GatewayTestClient(channel: channel)
        try client.sendHello(hostID: fixture.owner.hostID,
                             capabilities: [.view, .requestControl, .snapshotContinuity])
        let hello = try await channel.nextMessage()
        guard case .hello(let reply) = hello.payload else { throw GatewayTestError.unexpectedMessage }
        #expect(!reply.capabilities.contains(.snapshotContinuity))
        client.adopt(hello: hello)

        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        let first = try await channel.nextMessage()
        guard case .ack(.input(_, _, 1)) = first.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        let activeEpochs = try await fixture.coordinator
            .status(owner: try fixture.local.peer.localOwner()).activeControllers
            .map(\.identity.epoch)
        #expect(activeEpochs == [grant.epoch])

        let predecessor = PassiveStreamPosition(attachmentID: attachment.attachmentID,
                                                snapshotID: attachment.snapshotID, position: 1)
        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let transition = try await readTransition(channel)
        #expect(transition.session == session)
        #expect(transition.attachmentID == attachment.attachmentID)
        #expect(transition.predecessor == predecessor)
        #expect(transition.successor.attachmentID == attachment.attachmentID)
        #expect(transition.successor.snapshotID != attachment.snapshotID)
        #expect(transition.successor.position == 2)
        let successor = try await readAttach(channel)
        #expect(successor.attachment.snapshotID == transition.successor.snapshotID)

        // No applied proof yet: even the exact next input sequence must fail closed before
        // the coordinator or the PTY. The still-current grant is not consent to type into a
        // screen the client has not proven it applied.
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])
        #expect(target.grid == nil)
        await fixture.gateway.stop()
    }

    /// Once the client proves it applied the exact successor, the preserved grant continues the
    /// same monotone input sequence. The proof itself is never an input acknowledgement.
    @Test func provenSeatPreservesTheGrantAndContinuesOneMonotoneSequence() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, _)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }

        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let transition = try await readTransition(channel)
        _ = try await readAttach(channel)
        try client.prove(AppliedSnapshot(session: session, attachmentID: attachment.attachmentID,
                                         applied: transition.successor))

        // The next frame is the input ACK, not an ACK for the proof: snapshot application is
        // never promoted to input acceptance.
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])))
        let accepted = try await channel.nextMessage()
        guard case .ack(.input(let id, let epoch, let sequence)) = accepted.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(id == attachment.attachmentID)
        #expect(epoch == grant.epoch)
        #expect(sequence == 2)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65], [66]])

        // Replaying the acknowledged seat fails closed; a proof never reopens old input.
        try client.sendInput(grant, sequence: 2, event: .input(Data([67])))
        try await expectAccessDeniedOrClosed(channel)
        #expect(target.inputs == [[65], [66]])
        await fixture.gateway.stop()
    }

    /// Old work cut: input admitted into the terminal queue before the reset is discarded at the
    /// cut, while the exact same grant continues one monotone sequence after the successor is
    /// proven. No predecessor-lane effect can inherit the successor snapshot.
    @Test func cutDiscardsQueuedPredecessorInputBeforeTheSuccessor() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        let target = try requireTarget(fixture, fixture.strict.id)
        target.holdInputs()

        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, 1)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(target.heldInputCount == 1)

        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let transition = try await readTransition(channel)
        _ = try await readAttach(channel)

        #expect(target.cutEpochs == [grant.epoch])
        target.flushHeldInputs()
        #expect(target.inputs.isEmpty)
        #expect(target.controlAttachment == attachment.attachmentID)

        try client.prove(AppliedSnapshot(session: session, attachmentID: attachment.attachmentID,
                                         applied: transition.successor))
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])))
        guard case .ack(.input(_, _, 2)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        target.flushHeldInputs()
        #expect(target.inputs == [[66]])
        #expect(target.grid == nil)
        await fixture.gateway.stop()
    }

    /// A failed continuity proof ends the connection. The reconnect is a fresh read-only
    /// attachment: no controller, pending approval or old grant input survives it.
    @Test func nonproofAfterCutReconnectsReadOnlyWithNoOldGrantOrInput() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, 1)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }

        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        _ = try await readTransition(channel)
        _ = try await readAttach(channel)
        // No successor proof: the retired lifetime is stale and closes this connection.
        try client.prove(AppliedSnapshot(
            session: session, attachmentID: attachment.attachmentID,
            applied: PassiveStreamPosition(attachmentID: attachment.attachmentID,
                                           snapshotID: attachment.snapshotID, position: 1)))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))

        let (reconnected, reconnectedClient) = try await bootstrap(fixture)
        try reconnectedClient.attach(session)
        _ = try await readAttach(reconnected)
        let status = try await fixture.coordinator.status(owner: try fixture.local.peer.localOwner())
        #expect(status.activeControllers.isEmpty)
        #expect(status.pendingControl.isEmpty)
        // The old grant is bound to the retired connection and cannot even be framed under the
        // new one; an input frame that reuses the old attachment/epoch on the new connection is
        // rejected by the Host before the PTY.
        #expect(throws: RemoteContractError.invalidPayload) {
            try reconnectedClient.sendInput(grant, sequence: 2, event: .input(Data([66])))
        }
        let staleLaneGrant = ControlGrant(deviceID: fixture.deviceID,
                                          connectionID: reconnectedClient.connectionID,
                                          generation: reconnectedClient.generation,
                                          session: session,
                                          attachmentID: attachment.attachmentID,
                                          epoch: grant.epoch, permissions: .all,
                                          nextInputSequence: 1)
        try reconnectedClient.sendInput(staleLaneGrant, sequence: 1,
                                        event: .input(Data([66])))
        try await expectAccessDeniedOrClosed(reconnected)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])
        await fixture.gateway.stop()
    }

    /// A proof that names the retired lifetime cannot unfence its successor.
    @Test func retiredLifetimeProofFailsClosedWithoutAdmission() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, _)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        _ = try await readTransition(channel)
        _ = try await readAttach(channel)

        try client.prove(AppliedSnapshot(
            session: session, attachmentID: attachment.attachmentID,
            applied: PassiveStreamPosition(attachmentID: attachment.attachmentID,
                                           snapshotID: attachment.snapshotID, position: 1)))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])
        #expect(target.grid == nil)
        await fixture.gateway.stop()
    }

    /// A proof may only name a position this Host actually delivered in the current lifetime.
    @Test func undeliveredPositionProofFailsClosedWithoutAdmission() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, _)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let transition = try await readTransition(channel)
        _ = try await readAttach(channel)

        try client.prove(AppliedSnapshot(
            session: session, attachmentID: attachment.attachmentID,
            applied: PassiveStreamPosition(attachmentID: attachment.attachmentID,
                                           snapshotID: transition.successor.snapshotID,
                                           position: transition.successor.position + 1)))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])
        await fixture.gateway.stop()
    }

    /// A proof for the wrong Host session never matches this attachment, even with the exact
    /// successor position.
    @Test func foreignSessionProofFailsClosedWithoutAdmission() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (_, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, _)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let transition = try await readTransition(channel)
        _ = try await readAttach(channel)

        try client.prove(AppliedSnapshot(
            session: RemoteSessionReference(hostID: UUID(), terminalID: fixture.strict.id),
            attachmentID: attachment.attachmentID, applied: transition.successor))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])
        await fixture.gateway.stop()
    }

    /// A proof for an older successor can never unfence a newer cut, so no old frame or queued
    /// effect inherits the newest lifetime.
    @Test func retiredSuccessorProofCannotUnfenceANewerCut() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, _)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }

        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let firstCut = try await readTransition(channel)
        _ = try await readAttach(channel)
        try client.prove(AppliedSnapshot(session: session, attachmentID: attachment.attachmentID,
                                         applied: firstCut.successor))
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])))
        guard case .ack(.input(_, _, _)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }

        try fixture.source.setGrid(fixture.strict.id, columns: 120, rows: 40)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x43])
        let secondCut = try await readTransition(channel)
        _ = try await readAttach(channel)
        #expect(secondCut.predecessor?.snapshotID == firstCut.successor.snapshotID)
        #expect(secondCut.successor.snapshotID != firstCut.successor.snapshotID)

        try client.prove(AppliedSnapshot(session: session, attachmentID: attachment.attachmentID,
                                         applied: firstCut.successor))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65], [66]])
        await fixture.gateway.stop()
    }

    /// A successor becomes nameable by a client as soon as its descriptor is written, but only
    /// a completed snapshot write may unfence input. A transport that stalls the successor's own
    /// chunks must never be read as delivery: the bound input stays unadmitted, and teardown
    /// resumes the wait instead of stranding the connection's reader.
    @Test func stalledSuccessorDeliveryNeverAdmitsABoundInput() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, 1)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }

        // Let the transition record and the successor descriptor drain, then park everything
        // after them: the snapshot chunks and the synchronization ACK never leave the Host.
        channel.holdAfterWrites(2)
        defer { channel.unblockWrites() }
        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let transition = try await readTransition(channel)
        let successor = try await readAttachDescriptor(channel)
        #expect(successor.snapshotID == transition.successor.snapshotID)

        // The client can already name the successor position. The Host must wait for the exact
        // delivery instead of admitting input into a screen the client has not applied.
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])),
                             appliedSnapshot: AppliedSnapshot(
                                session: session, attachmentID: attachment.attachmentID,
                                applied: transition.successor))
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])

        // Teardown while the successor is still undelivered. A stranded wait would keep the
        // reader parked and make stop() never return; nothing may reach the PTY either way.
        await fixture.gateway.stop()
        #expect(target.inputs == [[65]])
        #expect(target.grid == nil)
        #expect(await waitForClosed(channel))
    }

    /// An input binding must name the current successor lifetime. The wire contract already
    /// pins the attachment and session, so the representable mismatch is a retired snapshot
    /// ID: the Host must refuse it rather than reinterpret the frame as the legacy unbound
    /// lane, and nothing may reach the coordinator's sequence or the PTY.
    @Test func inputBoundToARetiredLifetimeFailsClosedBeforeAdmission() async throws {
        let fixture = try await GatewayFixture.make(continuity: .synthetic)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, 1)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let transition = try await readTransition(channel)
        _ = try await readAttach(channel)
        #expect(transition.predecessor?.snapshotID == attachment.snapshotID)

        // Right attachment and session, but the binding names the lifetime the cut retired.
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])),
                             appliedSnapshot: AppliedSnapshot(
                                session: session, attachmentID: attachment.attachmentID,
                                applied: PassiveStreamPosition(
                                    attachmentID: attachment.attachmentID,
                                    snapshotID: attachment.snapshotID,
                                    position: transition.predecessor?.position ?? 1)))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])
        #expect(target.grid == nil)
        await fixture.gateway.stop()
    }

    /// Production default: a contiguous Host reset keeps established synchronization and input
    /// exactly as the approved legacy plan says, and emits no continuity record.
    @Test func legacyResetKeepsEstablishedInputAndEmitsNoTransitionRecord() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, grant) = try await continuityGrant(fixture, channel, client)
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        guard case .ack(.input(_, _, _)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }

        try fixture.source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        fixture.source.emit(attachmentID: attachment.attachmentID, bytes: [0x42])
        let successor = try await readAttach(channel, rejectingTransition: true)
        #expect(successor.attachment.snapshotID != attachment.snapshotID)
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])))
        guard case .ack(.input(_, _, 2)) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65], [66]])

        // The dormant proof record remains rejected before it can touch this connection.
        try client.prove(AppliedSnapshot(
            session: session, attachmentID: successor.attachment.attachmentID,
            applied: PassiveStreamPosition(attachmentID: successor.attachment.attachmentID,
                                           snapshotID: successor.attachment.snapshotID, position: 2)))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
    }

    /// A client-sent transition record is never authority: the Host is the sole producer.
    @Test func clientTransitionRecordIsNeverAuthority() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (session, attachment, _) = try await continuityGrant(fixture, channel, client)
        try client.send(payload: .continuityTransition(SnapshotLifetimeTransition(
            session: session, attachmentID: attachment.attachmentID, predecessor: nil,
            successor: PassiveStreamPosition(attachmentID: attachment.attachmentID,
                                             snapshotID: attachment.snapshotID, position: 1))))
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
    }

    @Test func viewerCannotInputWithoutAGrantAndControlNeedsLocalApproval() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        #expect(attached.attachment.grid == fixture.grid)
        #expect(attached.synchronized)
        #expect(!attached.chunks.isEmpty)

        // A fabricated grant names this authenticated device but not the Host-minted
        // connection, so the production coordinator rejects it before any PTY write.
        let forged = ControlGrant(deviceID: fixture.deviceID,
                                  connectionID: client.connectionID,
                                  generation: client.generation, session: session,
                                  attachmentID: attached.attachment.attachmentID,
                                  epoch: UUID(), permissions: .all, nextInputSequence: 1)
        try client.sendInput(forged, sequence: 1, event: .input(Data([65])))
        try await expectAccessDeniedOrClosed(channel)
        let sessions = await fixture.source.sessions()
        #expect(sessions.contains { $0.id == fixture.strict.id })
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs.isEmpty)
        await fixture.gateway.stop()
    }

    @Test func passiveViewerNeverFocusesResizesOrMutatesTheHost() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        // The canonical Host grid is reported to the viewer, never adopted from it.
        #expect(attached.attachment.grid == fixture.grid)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs.isEmpty)
        #expect(target.focused == nil)
        #expect(target.grid == nil)
        #expect(target.detached.isEmpty)
        let before = await fixture.source.sessions()
        let strict = try #require(before.first { $0.id == fixture.strict.id })
        #expect(strict == fixture.strict)

        // Detaching releases only this presentation; the terminal and its identity stay.
        try client.send(payload: .detach(RemoteAttachmentReference(
            session: session, attachmentID: attached.attachment.attachmentID)))
        let message = try await channel.nextMessage()
        guard case .ack(.accepted) = message.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(target.detached == [attached.attachment.attachmentID])
        #expect(target.isLive)
        #expect(target.inputs.isEmpty)
        #expect(target.focused == nil)
        #expect(target.grid == nil)
        #expect(fixture.source.detachCount == 1)
        #expect(await fixture.source.sessions() == before)
        await fixture.gateway.stop()
    }

    @Test func approvedControlAcceptsExactSequenceAndRejectsReplay() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        try client.requestControl(session: session,
                                  attachmentID: attached.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let pending = try await waitForPending(fixture, channel: channel)
        #expect(pending.request.attachmentID == attached.attachment.attachmentID)
        _ = try await fixture.coordinator.approve(requestID: pending.request.id,
                                                 owner: try fixture.local.peer.localOwner())
        let grantMessage = try await channel.nextMessage()
        guard case .ack(.controlGranted(let grant)) = grantMessage.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(grant.deviceID == fixture.deviceID)
        #expect(grant.session == session)
        #expect(grant.attachmentID == attached.attachment.attachmentID)

        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        let accepted = try await channel.nextMessage()
        guard case .ack(.input(let id, let epoch, let sequence)) = accepted.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(id == attached.attachment.attachmentID)
        #expect(epoch == grant.epoch)
        #expect(sequence == 1)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs == [[65]])

        // Replay of the same sequence is refused and closes only this peer.
        try client.sendInput(grant, sequence: 1, event: .input(Data([66])))
        try await expectAccessDeniedOrClosed(channel)
        #expect(target.inputs == [[65]])
        #expect(target.isLive)
        await fixture.gateway.stop()
    }

    /// The grant acknowledgement answers the exact ask envelope the peer sent, captured by
    /// the coordinator before the pending approval was published. A local owner can approve
    /// as soon as the approval appears; the later event still carries that original ID.
    @Test func immediateLocalApprovalEchoesTheOriginalRequestEnvelope() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        let envelope = try client.requestControl(
            session: session, attachmentID: attached.attachment.attachmentID,
            deviceID: fixture.deviceID)
        let pending = try await waitForPending(fixture, channel: channel)
        let grant = try await fixture.coordinator.approve(
            requestID: pending.request.id, owner: try fixture.local.peer.localOwner())
        let message = try await channel.nextMessage()
        #expect(message.requestID == envelope)
        #expect(message.requestID != pending.request.id)
        guard case .ack(.controlGranted(let echoed)) = message.payload, echoed == grant else {
            throw GatewayTestError.unexpectedMessage
        }
        await fixture.gateway.stop()
    }

    /// A second local approval for the attachment that still controls issues a fresh epoch
    /// and answers the second ask envelope. The connection keeps the new grant usable
    /// instead of treating the epoch replacement as lost control.
    @Test func reapprovalOfAControllingAttachmentMintsAndEchoesAFreshEpoch() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let owner = try fixture.local.peer.localOwner()
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        let attachmentID = attached.attachment.attachmentID

        let firstEnvelope = try client.requestControl(
            session: session, attachmentID: attachmentID, deviceID: fixture.deviceID)
        let firstPending = try await waitForPending(fixture, channel: channel)
        let firstGrant = try await fixture.coordinator.approve(
            requestID: firstPending.request.id, owner: owner)
        let firstMessage = try await channel.nextMessage()
        #expect(firstMessage.requestID == firstEnvelope)
        guard case .ack(.controlGranted(let firstEcho)) = firstMessage.payload,
              firstEcho == firstGrant else {
            throw GatewayTestError.unexpectedMessage
        }

        let secondEnvelope = try client.requestControl(
            session: session, attachmentID: attachmentID, deviceID: fixture.deviceID)
        let secondPending = try await waitForPending(fixture, channel: channel)
        let secondGrant = try await fixture.coordinator.approve(
            requestID: secondPending.request.id, owner: owner)
        let secondMessage = try await channel.nextMessage()
        #expect(secondMessage.requestID == secondEnvelope)
        #expect(secondMessage.requestID != firstEnvelope)
        guard case .ack(.controlGranted(let secondEcho)) = secondMessage.payload,
              secondEcho == secondGrant else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(secondGrant.epoch != firstGrant.epoch)
        #expect(secondGrant.attachmentID == attachmentID)
        #expect(secondGrant.session == session)

        let releaseID = UUID()
        try client.send(payload: .release(firstGrant), requestID: releaseID)
        let released = try await channel.nextMessage()
        try #require(released.requestID == releaseID)
        try #require(released.payload == .ack(.accepted))

        // A different authenticated connection cannot use this history, even for
        // the same device. Bind the synthetic envelope to that connection.
        let (otherChannel, otherClient) = try await bootstrap(fixture)
        let foreignGrant = ControlGrant(
            deviceID: firstGrant.deviceID, connectionID: otherClient.connectionID,
            generation: firstGrant.generation, session: firstGrant.session,
            attachmentID: attachmentID, epoch: firstGrant.epoch,
            permissions: firstGrant.permissions, nextInputSequence: firstGrant.nextInputSequence)
        try otherClient.send(payload: .release(foreignGrant))
        try await expectAccessDeniedOrClosed(otherChannel)

        try client.sendInput(secondGrant, sequence: 1, event: .input(Data([65])))
        let accepted = try await channel.nextMessage()
        guard case .ack(.input(let id, let epoch, let sequence)) = accepted.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(id == attachmentID)
        #expect(epoch == secondGrant.epoch)
        #expect(sequence == 1)
        #expect(try requireTarget(fixture, fixture.strict.id).inputs == [[65]])
        #expect(!(await channel.isClosed))

        // A real reclaim must still close the peer with a stale release ACK in flight.
        channel.blockWrites()
        defer { channel.unblockWrites() }
        try client.send(payload: .release(firstGrant))
        try await waitForGatewayCondition { channel.hasPendingWrite }
        try await fixture.coordinator.reclaim(terminalID: session.terminalID, owner: owner)
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
    }

    /// A delayed acknowledgement for a superseded grant still names its own ask envelope,
    /// never the newer request on the attachment or any Host-minted grant/epoch identity.
    @Test func delayedSupersededGrantEchoesOnlyItsOriginalRequestEnvelope() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let owner = try fixture.local.peer.localOwner()
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        let attachmentID = attached.attachment.attachmentID

        // Hold the first grant acknowledgement in the transport while a release and a fresh
        // request supersede it. All correlated receipts must remain attributable to their
        // own ask even when they arrive after newer work.
        channel.blockWrites()
        let firstEnvelope = try client.requestControl(
            session: session, attachmentID: attachmentID, deviceID: fixture.deviceID)
        let firstPending = try await waitForPending(fixture, channel: channel)
        let firstGrant = try await fixture.coordinator.approve(
            requestID: firstPending.request.id, owner: owner)
        try await waitForGatewayCondition { channel.hasPendingWrite }

        try client.send(payload: .release(firstGrant))
        try await waitForNoActiveController(fixture)
        let secondEnvelope = try client.requestControl(
            session: session, attachmentID: attachmentID, deviceID: fixture.deviceID)
        let secondPending = try await waitForPending(fixture, channel: channel)
        let secondGrant = try await fixture.coordinator.approve(
            requestID: secondPending.request.id, owner: owner)
        #expect(firstEnvelope != secondEnvelope)
        #expect(firstPending.request.id != secondPending.request.id)

        channel.unblockWrites()
        var granted: [(requestID: UUID, grant: ControlGrant)] = []
        while granted.count < 2 {
            let message = try await channel.nextMessage()
            guard case .ack(.controlGranted(let value)) = message.payload else { continue }
            granted.append((message.requestID, value))
        }
        #expect(granted[0].requestID == firstEnvelope)
        #expect(granted[0].grant == firstGrant)
        #expect(granted[1].requestID == secondEnvelope)
        #expect(granted[1].grant == secondGrant)
        #expect(granted[1].requestID != firstEnvelope)
        await fixture.gateway.stop()
    }

    @Test func detachAcknowledgesAndNeverTerminatesTheTerminal() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        try client.send(payload: .detach(RemoteAttachmentReference(
            session: session, attachmentID: attached.attachment.attachmentID)))
        let message = try await channel.nextMessage()
        guard case .ack(.accepted) = message.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.isLive)
        #expect(target.detached.contains(attached.attachment.attachmentID))
        #expect(fixture.source.detachCount == 1)
        let status = try await fixture.coordinator.status(owner: try fixture.local.peer.localOwner())
        #expect(status.activeControllers.isEmpty)
        await fixture.gateway.stop()
    }

    @Test func limitsAuthenticatedClientsAndAttachmentsPerClient() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        var clients: [(SyntheticGatewayChannel, GatewayTestClient)] = []
        for _ in 0..<RemoteProtocolLimits.maximumClients {
            clients.append(try await bootstrap(fixture))
        }
        let fifth = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await fixture.gateway.accept(fifth)
        let fifthClosed = await fifth.isClosed
        #expect(fifthClosed)
        let fifthReply = try await fifth.nextMessageOrNil()
        #expect(fifthReply == nil)

        let (channel, client) = clients[0]
        for session in [fixture.strict, fixture.relaxed] {
            try client.attach(RemoteSessionReference(hostID: fixture.owner.hostID,
                                                     terminalID: session.id))
            _ = try await readAttach(channel)
        }
        try client.attach(RemoteSessionReference(hostID: fixture.owner.hostID,
                                                 terminalID: fixture.strict.id))
        try await expectAccessDeniedOrClosed(channel)
        #expect(fixture.source.attachCount == 2)
        await fixture.gateway.stop()
    }

    @Test func heartbeatRefreshesOnPongAndExpiresAtTwentySeconds() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)

        fixture.clock.advance(by: .seconds(5))
        let first = try await channel.nextMessage(skipHeartbeats: false)
        guard case .heartbeat(.ping(let challenge)) = first.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try client.send(payload: .heartbeat(.pong(challenge)))
        // Prove the read loop processed the pong before advancing the clock: frames are
        // consumed in order, so this catalogue reply follows the pong.
        try client.send(payload: .catalogue(.subscribe))
        let pongBarrier = try await channel.nextMessage()
        guard case .catalogue(.update) = pongBarrier.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        // A valid pong refreshes liveness. Without another response, the connection must
        // close exactly 20 seconds after that response.
        fixture.clock.advance(by: .seconds(10))
        let later = try await channel.nextMessage(skipHeartbeats: false)
        guard case .heartbeat(.ping) = later.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        fixture.clock.advance(by: .seconds(10))
        let reply = try await channel.nextMessageOrNil(skipHeartbeats: false)
        #expect(reply == nil)
        let closed = await channel.isClosed
        #expect(closed)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.isLive)
        await fixture.gateway.stop()
        #expect(target.detached.contains(attached.attachment.attachmentID))
    }

    @Test func livenessExpiresExactlyTwentySecondsAfterTheLastResponse() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)

        let firstPing = fixture.clock.now() + .seconds(5)
        let initialRegistered = await waitForClockWaiter(fixture.clock, until: firstPing)
        #expect(initialRegistered)
        fixture.clock.advance(by: .seconds(5))
        let ping = try await channel.nextMessage(skipHeartbeats: false)
        guard case .heartbeat(.ping(let challenge)) = ping.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        // Admit the pong two seconds after the probe, but only once the probe cadence has
        // gone back to sleep. The five-second ping grid therefore stays anchored at the
        // hello while the last valid response lands off-grid.
        let nextPing = fixture.clock.now() + .seconds(5)
        let gridRegistered = await waitForClockWaiter(fixture.clock, until: nextPing)
        #expect(gridRegistered)
        fixture.clock.advance(by: .seconds(2))
        try client.send(payload: .heartbeat(.pong(challenge)))
        try client.send(payload: .catalogue(.subscribe))
        _ = try await channel.nextMessage()
        #expect(await waitForClockWaiter(fixture.clock, until: fixture.clock.now() + .seconds(20)))
        #expect(fixture.clock.sleeperCount == 2) // One ping cadence and one expiry.

        // Ticks that used to double as the expiry check must not close the refreshed peer.
        for _ in 0..<13 { fixture.clock.advance(by: .seconds(1)); await Task.yield() }
        #expect(!channel.isClosed)
        for _ in 0..<6 { fixture.clock.advance(by: .seconds(1)); await Task.yield() }
        #expect(!channel.isClosed)
        // The deadline is anchored to the last response, not to a later ping tick.
        fixture.clock.advance(by: .seconds(1))
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
        #expect(fixture.clock.sleeperCount == 0)
    }

    @Test(arguments: [false, true])
    func deadlineIsEnforcedEvenWhenTheReadRunsBeforeTheTimer(inputFirst: Bool) async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID, terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        try client.requestControl(session: session, attachmentID: attached.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let requested = try await waitForPending(fixture, channel: channel)
        let grant = try await fixture.coordinator.approve(
            requestID: requested.request.id, owner: try fixture.local.peer.localOwner())
        let reply = try await channel.nextMessage()
        try #require(reply.payload == .ack(.controlGranted(grant)))
        let initial = fixture.clock.now()
        try #require(await waitForClockWaiter(fixture.clock, until: initial + .seconds(5)))
        try #require(await waitForClockWaiter(fixture.clock, until: initial + .seconds(20)))
        fixture.clock.advance(by: .seconds(5))
        let ping = try await channel.nextMessage(skipHeartbeats: false)
        guard case .heartbeat(.ping(let challenge)) = ping.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try #require(await waitForClockWaiter(fixture.clock, until: initial + .seconds(10)))

        fixture.clock.advance(by: .seconds(15), wakeSleepers: false)
        if inputFirst {
            try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        } else {
            try client.send(payload: .heartbeat(.pong(challenge)))
        }
        try client.send(payload: .catalogue(.subscribe))
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
        #expect(fixture.clock.sleeperCount == 0)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs.isEmpty)
    }

    @Test func admittedControlIsFencedBeforeABlockedTransportClose() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        try client.requestControl(session: session,
                                  attachmentID: attached.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let pending = try await waitForPending(fixture, channel: channel)
        let grant = try await fixture.coordinator.approve(
            requestID: pending.request.id, owner: try fixture.local.peer.localOwner())
        let granted = try await channel.nextMessage()
        guard case .ack(.controlGranted(let emitted)) = granted.payload, emitted == grant else {
            throw GatewayTestError.unexpectedMessage
        }
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.controlAttachment == attached.attachment.attachmentID)

        // Stall the terminal barrier as well as transport close. Socket close must begin
        // independently of that barrier, and a pending read cannot dispatch new work.
        let barrier = DispatchSemaphore(value: 0)
        target.clearingControl.withLock { $0 = { barrier.wait() } }
        defer { barrier.signal(); channel.finishBlockedClose() }
        channel.blockClose()
        let expiry = fixture.clock.now()
            + .seconds(Int64(RemoteProtocolLimits.heartbeatTimeout))
        let expiryRegistered = await waitForClockWaiter(fixture.clock, until: expiry)
        #expect(expiryRegistered)
        fixture.clock.advance(by: .seconds(Int64(RemoteProtocolLimits.heartbeatTimeout)))
        let closePending = await waitForClosePending(channel)
        #expect(closePending)

        let reads = channel.readCount
        try client.send(payload: .preview(.request(session: session, lines: 1)))
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        if closePending { #expect(await waitForReads(channel, atLeast: reads + 1)) }
        barrier.signal()
        channel.finishBlockedClose()
        await fixture.gateway.disconnect(deviceID: fixture.deviceID)
        #expect(fixture.source.previewLines.isEmpty)
        #expect(target.inputs.isEmpty)
        #expect(target.detached.contains(attached.attachment.attachmentID))
        let status = try await fixture.coordinator.status(owner: try fixture.local.peer.localOwner())
        #expect(status.activeControllers.isEmpty)
    }

    @Test func terminalEffectsUseTheConnectionProofThroughPTYHandoff() async throws {
        typealias WriteCompletion = @Sendable (Result<Int, LocalProcessError>) -> Void
        let earlier: [UInt8] = [76]
        let submissions = Mutex<[(bytes: [UInt8], depth: Int)]>([])
        let blocked = Mutex<WriteCompletion?>(nil)
        let probe = Mutex<GatewayTrust?>(nil)
        let terminal = try HostedTerminal(
            spec: TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: "/tmp",
                                     title: "synthetic control queue", harness: .shell),
            write: { bytes, completion in
                let depth = probe.withLock { $0?.proofDepth ?? 0 }
                submissions.withLock { $0.append((bytes, depth)) }
                if bytes == earlier { blocked.withLock { $0 = completion } }
                else { completion(.success(bytes.count)) }
            })
        func finishEarlier() {
            blocked.withLock { slot in
                let completion = slot
                slot = nil
                return completion
            }?(.success(earlier.count))
        }
        defer { finishEarlier(); try? terminal.terminate() }
        try await waitForGatewayCondition { terminal.isLive }
        let fixture = try await GatewayFixture.make(terminal: terminal)
        defer { fixture.finish() }
        probe.withLock { $0 = fixture.trust }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID, terminalID: terminal.terminalID)
        try client.attach(session)
        let attached = try await readAttach(channel)
        try client.requestControl(session: session, attachmentID: attached.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let pending = try await waitForPending(fixture, channel: channel)
        let grant = try await fixture.coordinator.approve(
            requestID: pending.request.id, owner: try fixture.local.peer.localOwner())
        guard case .ack(.controlGranted(let emitted)) = try await channel.nextMessage().payload,
              emitted == grant else { throw GatewayTestError.unexpectedMessage }

        func accept(_ sequence: UInt64, _ event: RemoteInputEvent) async throws {
            try client.sendInput(grant, sequence: sequence, event: event)
            let reply = try await channel.nextMessage()
            guard case .ack(.input(grant.attachmentID, grant.epoch, sequence)) = reply.payload else {
                throw GatewayTestError.unexpectedMessage
            }
        }
        func focusReport() -> [[UInt8]] {
            terminal.withStateForTesting { state in
                // Enabling focus reporting sends the emulator's current focus state.
                state.screen.feed(Array("\u{1b}[?1004h".utf8))
                return state.screen.drainReplies()
            }
        }
        let focusIn: [UInt8] = [27, 91, 73]
        let focusOut: [UInt8] = [27, 91, 79]
        #expect(focusReport() == [focusOut])
        // An idle outbox must submit the focus reply under a fresh proof, not
        // recurse into that proof from the focus effect. Check bytes and depth.
        try await accept(1, .focus(true))
        try await accept(2, .focus(false))
        #expect(submissions.withLock { $0.map(\.bytes) } == [focusIn, focusOut])
        #expect(submissions.withLock { $0.map(\.depth) } == [1, 1])

        let prior = Task { try await terminal.sendInput(earlier) }
        try await waitForGatewayCondition { blocked.withLock { $0 != nil } }
        try await accept(3, .focus(true))
        #expect(focusReport() == [focusIn])
        #expect(submissions.withLock { $0.map(\.bytes) } == [focusIn, focusOut, earlier])

        let initialGrid = terminal.currentGrid()
        let cancelled = Mutex<[Bool]>([])
        for event in [RemoteInputEvent.input(Data([82])), .focus(false),
                      .resize(try TerminalGrid(columns: 90, rows: 31))] {
            try terminal.admitControlInput(epoch: grant.epoch, attachment: grant.attachmentID,
                                           event: event) { result in
                let notRunning: Bool
                if case .failure(let error) = result { notRunning = (error as? TerminalHostError) == .notRunning }
                else { notRunning = false }
                cancelled.withLock { $0.append(notRunning) }
            }
        }
        #expect(cancelled.withLock { $0.isEmpty })
        // Deny synchronously but do not deliver the observer event: only the
        // connection proof protects accepted work while durable cleanup waits.
        fixture.trust.setTrusted([])
        finishEarlier()
        try await prior.value
        try await waitForGatewayCondition { cancelled.withLock { $0.count == 3 } }
        #expect(cancelled.withLock { $0 } == [true, true, true])
        #expect(focusReport() == [focusIn])
        #expect(terminal.currentGrid() == initialGrid)
        try await terminal.sendInput([78])
        #expect(submissions.withLock { $0.map(\.bytes) } == [focusIn, focusOut, earlier, [78]])
        #expect(fixture.trust.maximumProofDepth == 1)

        await fixture.gateway.disconnect(deviceID: fixture.deviceID)
        #expect(terminal.isLive)
        #expect(channel.isClosed)
        await fixture.gateway.stop()
    }

    @Test func deniedRequestDoesNotDropAnUnrelatedGrant() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let owner = try fixture.local.peer.localOwner()
        let first = RemoteSessionReference(hostID: fixture.owner.hostID, terminalID: fixture.strict.id)
        let second = RemoteSessionReference(hostID: fixture.owner.hostID, terminalID: fixture.relaxed.id)
        try client.attach(first)
        let a = try await readAttach(channel)
        try client.requestControl(session: first, attachmentID: a.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let requested = try await waitForPending(fixture, channel: channel)
        let grant = try await fixture.coordinator.approve(requestID: requested.request.id, owner: owner)
        let granted = try await channel.nextMessage()
        #expect(granted.payload == .ack(.controlGranted(grant)))

        try client.attach(second)
        let b = try await readAttach(channel)
        let envelope = try client.requestControl(session: second, attachmentID: b.attachment.attachmentID,
                                                 deviceID: fixture.deviceID)
        let denied = try await waitForPending(fixture, channel: channel)
        try await fixture.coordinator.deny(requestID: denied.request.id, owner: owner)
        let outcome = try await channel.nextMessage()
        #expect(outcome.requestID == envelope)
        #expect(outcome.requestID != denied.request.id)
        #expect(outcome.payload == .error(.accessDenied))
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        let ack = try await channel.nextMessageOrNil()
        #expect(ack?.payload == .ack(.input(attachmentID: grant.attachmentID, epoch: grant.epoch,
                                          acceptedSequence: 1)))
        await fixture.gateway.stop()
    }

    /// Expiry answers the exact original ask envelope and is nonfatal: the viewer keeps its
    /// synchronized read-only view and an unrelated grant stays usable.
    @Test func expiredControlEchoesItsOriginalEnvelopeAndKeepsTheViewerConnected() async throws {
        let controlClock = GatewayTestClock()
        let fixture = try await GatewayFixture.make(controlClock: controlClock)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let owner = try fixture.local.peer.localOwner()
        let first = RemoteSessionReference(hostID: fixture.owner.hostID,
                                           terminalID: fixture.strict.id)
        let second = RemoteSessionReference(hostID: fixture.owner.hostID,
                                            terminalID: fixture.relaxed.id)
        try client.attach(first)
        let a = try await readAttach(channel)
        try client.requestControl(session: first, attachmentID: a.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let requested = try await waitForPending(fixture, channel: channel)
        let grant = try await fixture.coordinator.approve(requestID: requested.request.id, owner: owner)
        #expect(try await channel.nextMessage().payload == .ack(.controlGranted(grant)))

        try client.attach(second)
        let b = try await readAttach(channel)
        let envelope = try client.requestControl(session: second,
                                                 attachmentID: b.attachment.attachmentID,
                                                 deviceID: fixture.deviceID)
        _ = try await waitForPending(fixture, channel: channel)
        controlClock.advance(by: .seconds(RemoteProtocolLimits.controlRequestLifetime))
        #expect(try await fixture.coordinator.status(owner: owner).pendingControl.isEmpty)
        let outcome = try await channel.nextMessage()
        #expect(outcome.requestID == envelope)
        #expect(outcome.payload == .error(.timeout))
        #expect(!(await channel.isClosed))

        // The view and the unrelated grant survive the expired consent.
        try client.send(payload: .catalogue(.subscribe))
        guard case .catalogue(.update) = try await channel.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try client.sendInput(grant, sequence: 1, event: .input(Data([65])))
        let ack = try await channel.nextMessage()
        guard case .ack(.input(let id, let epoch, let sequence)) = ack.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(id == grant.attachmentID)
        #expect(epoch == grant.epoch)
        #expect(sequence == 1)
        await fixture.gateway.stop()
    }

    @Test func slowPeerDoesNotBlockLocalOwnerOrAnotherClient() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (slowChannel, slowClient) = try await bootstrap(fixture)
        slowChannel.blockWrites()
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try slowClient.attach(session)
        // The blocked presentation writer must not hold the connection consumer or the
        // local owner. Register a local attachment and write through the production path.
        let localAttachment = UUID()
        let target = try await waitForTarget(fixture, fixture.strict.id)
        _ = try await fixture.coordinator.register(
            peer: fixture.local.peer, terminalID: fixture.strict.id,
            attachmentID: localAttachment, target: target)
        try await fixture.coordinator.localEvent(
            peer: fixture.local.peer, terminalID: fixture.strict.id,
            attachmentID: localAttachment, event: .input(Data([76])))
        #expect(target.inputs == [[76]])

        // A second authenticated client has an independent transport and queue.
        let (fastChannel, fastClient) = try await bootstrap(fixture)
        try fastClient.send(payload: .catalogue(.subscribe))
        let catalogue = try await fastChannel.nextMessage()
        guard case .catalogue(.update(let records)) = catalogue.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(records.count == 2)

        slowChannel.unblockWrites()
        let attached = try await readAttach(slowChannel)
        #expect(attached.synchronized)
        #expect(target.isLive)
        await fixture.gateway.stop()
    }

    @Test func snapshotIsChunkedAndAGridChangeStartsAFreshSnapshot() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let large = [UInt8](repeating: 0x5A, count: 300_000)
        let source = GatewaySource(sessions: [fixture.strict], grid: fixture.grid,
                                   initialBytes: large)
        let testClock = fixture.clock
        let coordinator = HostAccessCoordinator(owner: fixture.owner,
                                                now: { testClock.now() })
        let gateway = LANHostGateway(owner: fixture.owner, trust: fixture.trust,
                                     coordinator: coordinator, source: source,
                                     clock: fixture.clock)
        try await coordinator.configureSharing(enabled: true,
                                               owner: try fixture.local.peer.localOwner())
        let channel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await gateway.accept(channel)
        let client = GatewayTestClient(channel: channel)
        try client.sendHello(hostID: fixture.owner.hostID)
        client.adopt(hello: try await channel.nextMessage())
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attachment = try await readAttach(channel)
        #expect(attachment.chunks.count == 2)
        #expect(attachment.chunks.allSatisfy { $0.bytes.count <= RemoteProtocolLimits.maximumSnapshotChunkBytes })
        #expect(attachment.chunks.map(\.chunkIndex) == [0, 1])
        #expect(attachment.chunks.last?.isLast == true)

        try source.setGrid(fixture.strict.id, columns: 100, rows: 30)
        source.emit(attachmentID: attachment.attachment.attachmentID, bytes: [0x42])
        let reattached = try await readAttach(channel)
        #expect(reattached.attachment.grid.columns == 100)
        #expect(reattached.attachment.grid.rows == 30)
        #expect(reattached.chunks.map(\.bytes) == [Data([0x42])])

        source.emit(attachmentID: attachment.attachment.attachmentID, bytes: [0x43])
        let delta = try await channel.nextMessage()
        guard case .delta(let value) = delta.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(value.bytes == Data([0x43]))
        await gateway.stop()
    }

    @Test func releaseKeepsTheConnectionReadOnlyAndDoesNotReplayInput() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        try client.requestControl(session: session,
                                  attachmentID: attached.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let pending = try await waitForPending(fixture, channel: channel)
        _ = try await fixture.coordinator.approve(requestID: pending.request.id,
                                                 owner: try fixture.local.peer.localOwner())
        let grantMessage = try await channel.nextMessage()
        guard case .ack(.controlGranted(let grant)) = grantMessage.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        try client.send(payload: .release(grant))
        let released = try await channel.nextMessage()
        guard case .ack(.accepted) = released.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        // The attachment and connection remain usable for read-only operations.
        try client.send(payload: .catalogue(.subscribe))
        let catalogue = try await channel.nextMessage()
        guard case .catalogue(.update) = catalogue.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        let status = try await fixture.coordinator.status(owner: try fixture.local.peer.localOwner())
        #expect(status.activeControllers.isEmpty)
        #expect(status.pendingControl.isEmpty)
        // The old grant can never resume input.
        try client.sendInput(grant, sequence: 2, event: .input(Data([66])))
        try await expectAccessDeniedOrClosed(channel)
        let target = try requireTarget(fixture, fixture.strict.id)
        #expect(target.inputs.isEmpty)
        await fixture.gateway.stop()
    }

    @Test func rejectsNonIncreasingSequenceAndOversizedAnnouncements() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        try client.sendRaw(payload: .catalogue(.subscribe), sequence: 2)
        _ = try await channel.nextMessage()
        try client.sendRaw(payload: .catalogue(.subscribe), sequence: 2)
        try await expectAccessDeniedOrClosed(channel)
        let channelClosed = await channel.isClosed
        #expect(channelClosed)

        let oversizedChannel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await fixture.gateway.accept(oversizedChannel)
        var announced = Data([0x00, 0x10, 0x00, 0x01]) // 1 MiB + 1
        announced.append(Data(repeating: 0, count: 16))
        oversizedChannel.feed(raw: announced)
        let oversizedError = try await drainUntilClosed(oversizedChannel)
        #expect(oversizedError)
        let oversizedClosed = await oversizedChannel.isClosed
        #expect(oversizedClosed)
        await fixture.gateway.stop()
    }

    @Test func helloOnlyPeerClosesWhenTheOwnerGenerationIsInvalidated() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, _) = try await bootstrap(fixture)
        await fixture.coordinator.invalidateGeneration()
        try await waitForGatewayCondition { channel.isClosed }
        let leftover = try await channel.nextMessageOrNil()
        #expect(leftover == nil)
        await fixture.gateway.stop()
    }

    @Test func helloOnlyPeerClosesOnDisableEvenIfSharingIsImmediatelyReenabled() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, _) = try await bootstrap(fixture)
        await fixture.coordinator.disableRemoteSharing()
        try await fixture.enableSharing()
        try await waitForGatewayCondition { channel.isClosed }

        let (fresh, client) = try await bootstrap(fixture)
        try client.send(payload: .catalogue(.subscribe))
        guard case .catalogue(.update) = try await fresh.nextMessage().payload else {
            throw GatewayTestError.unexpectedMessage
        }
        await fixture.gateway.stop()
    }

    @Test func queuedCatalogueIsDiscardedWhenDurableTrustDeniesThePeer() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        channel.blockWrites()
        try client.send(payload: .heartbeat(.ping(UUID())))
        try await waitForGatewayCondition { channel.hasPendingWrite }
        let reads = channel.readCount
        try client.send(payload: .catalogue(.subscribe))
        // The next read cannot happen until the preceding reply has been enqueued.
        try client.send(payload: .heartbeat(.ping(UUID())))
        try #require(await waitForReads(channel, atLeast: reads + 2))
        fixture.trust.setTrusted([])
        channel.unblockWrites()
        // This write was already admitted by the synthetic transport.
        guard case .heartbeat(.pong) = try await channel.nextMessage(skipHeartbeats: false).payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
        let leftover = try await channel.nextMessageOrNil()
        #expect(leftover == nil)
    }

    @Test func selectedCatalogueIsCheckedAtTransportAdmission() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        channel.writeAdmissionGate.block()
        defer { channel.writeAdmissionGate.release() }
        try client.send(payload: .catalogue(.subscribe))
        try await waitForGatewayCondition { channel.writeAdmissionGate.isWaiting }
        fixture.trust.setTrusted([])
        channel.writeAdmissionGate.release()
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
        let leftover = try await channel.nextMessageOrNil()
        #expect(leftover == nil)
    }

    @Test func fatalViewFailureClosesWithoutDrainingAStalledWriteOrQueuedCatalogue() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        channel.blockWrites()
        try client.send(payload: .heartbeat(.ping(UUID())))
        try await waitForGatewayCondition { channel.hasPendingWrite }
        try client.send(payload: .catalogue(.subscribe))
        fixture.source.denyManagedAttempt(fixture.strict.id)
        try client.send(payload: .preview(.request(session: RemoteSessionReference(
            hostID: fixture.owner.hostID, terminalID: fixture.strict.id), lines: 3)))
        do { try await waitForGatewayCondition { channel.isClosed } }
        catch {
            await fixture.gateway.stop()
            throw error
        }
        let leftover = try await channel.nextMessageOrNil()
        #expect(leftover == nil)
        await fixture.gateway.stop()
    }

    @Test func catalogueMembershipDoesNotGrantPreviewWhenManagedAttemptIsDenied() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        fixture.source.denyManagedAttempt(fixture.strict.id)
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.send(payload: .preview(.request(session: session, lines: 3)))
        try await expectAccessDeniedOrClosed(channel)
        #expect(fixture.source.previewLines.isEmpty)
        await fixture.gateway.stop()
    }

    @Test func durableTrustRevocationBlocksHelloOnlyViewingWithoutAPublishedEvent() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        // The durable record now denies the device, but no lifecycle event is delivered:
        // only the per-request durable revalidation can refuse this preview.
        fixture.trust.setTrusted([])
        try client.send(payload: .preview(.request(
            session: RemoteSessionReference(hostID: fixture.owner.hostID,
                                            terminalID: fixture.strict.id), lines: 2)))
        try await expectAccessDeniedOrClosed(channel)
        #expect(fixture.source.previewLines.isEmpty)
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
    }

    @Test(arguments: [false, true])
    func durableTrustEventsCloseHelloOnlyConnectionsPromptly(accessDisabled: Bool) async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, _) = try await bootstrap(fixture)
        // A durable-store event can retire the connection without another request or an
        // explicit coordinator revoke call.
        if accessDisabled { fixture.trust.disableAccess() }
        else { fixture.trust.revoke(fixture.deviceID) }
        #expect(await waitForClosed(channel))
        let leftover = try await channel.nextMessageOrNil()
        #expect(leftover == nil)
        #expect(fixture.source.attachCount == 0)
        await fixture.gateway.stop()
    }

    @Test func catalogueIsRevalidatedAfterTheSourceReadSuspends() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        fixture.source.readGate.block()
        let reads = fixture.source.sessionReads
        try client.send(payload: .catalogue(.subscribe))
        #expect(await waitForSessionReads(fixture.source, above: reads))
        // Sharing is withdrawn while the catalogue read is suspended; its result must not
        // be emitted afterwards.
        await fixture.coordinator.disableRemoteSharing()
        fixture.source.readGate.release()
        let reply = try await channel.nextMessageOrNil()
        #expect(reply == nil)
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
    }

    @Test func attachDoesNotReachTheSourceAfterASuspendedSharingLoss() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        fixture.source.readGate.block()
        let reads = fixture.source.sessionReads
        try client.attach(session)
        #expect(await waitForSessionReads(fixture.source, above: reads))
        await fixture.coordinator.disableRemoteSharing()
        fixture.source.readGate.release()
        let reply = try await channel.nextMessageOrNil()
        #expect(reply == nil)
        #expect(fixture.source.attachCount == 0)
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
    }

    @Test func previewWithholdsItsResultAfterASuspendedSharingLoss() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        fixture.source.readGate.block()
        let reads = fixture.source.sessionReads
        try client.send(payload: .preview(.request(session: session, lines: 3)))
        #expect(await waitForSessionReads(fixture.source, above: reads))
        await fixture.coordinator.disableRemoteSharing()
        fixture.source.readGate.release()
        let reply = try await channel.nextMessageOrNil()
        #expect(reply == nil)
        #expect(fixture.source.previewLines.isEmpty)
        #expect(await waitForClosed(channel))
        await fixture.gateway.stop()
    }

    @Test func previewRequiresTheExactOwnerAndALiveSession() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()

        let (foreignChannel, foreignClient) = try await bootstrap(fixture)
        try foreignClient.send(payload: .preview(.request(
            session: RemoteSessionReference(hostID: UUID(), terminalID: fixture.strict.id),
            lines: 1)))
        try await expectAccessDeniedOrClosed(foreignChannel)
        #expect(fixture.source.previewLines.isEmpty)
        #expect(await waitForClosed(foreignChannel))

        let (unknownChannel, unknownClient) = try await bootstrap(fixture)
        try unknownClient.send(payload: .preview(.request(
            session: RemoteSessionReference(hostID: fixture.owner.hostID,
                                            terminalID: TerminalSessionID()), lines: 1)))
        try await expectAccessDeniedOrClosed(unknownChannel)
        #expect(fixture.source.previewLines.isEmpty)
        #expect(await waitForClosed(unknownChannel))

        // The authorized case returns the current terminal's bounded lines.
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.send(payload: .preview(.request(session: session, lines: 3)))
        let reply = try await channel.nextMessage()
        guard case .preview(.lines(let echoed, let lines)) = reply.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        #expect(echoed == session)
        #expect(lines.count == 3)
        #expect(fixture.source.previewLines == [3])
        await fixture.gateway.stop()
    }

    @Test func catalogueActivityKeepsTypedStatusAndOmitsFreeFormAndProviderIDs() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let activity = HarnessActivity(
            harness: .claudeCode,
            capabilities: [.started, .inputRequested],
            status: TerminalStatus(
                agent: .waitingForInput, monitoring: .pushOnly,
                boundSession: HarnessSessionID("provider-bound-session"),
                attention: "free-form attention text", since: since, attentionSequence: 9,
                lastTurnResult: AgentTurnResult(
                    status: .completed, session: HarnessSessionID("provider-turn-session"),
                    outcome: "free-form outcome", finishedAt: since, duration: .seconds(2)),
                evidence: StatusEvidence(
                    source: .claudeHook, event: "free-form evidence event",
                    selectedSession: HarnessSessionID("provider-evidence-session"),
                    permissionTool: "Write", transport: "free-form transport")),
            ended: false)
        let monitored = TerminalSession(title: "monitored terminal",
                                        workingDirectory: "/tmp/monitored",
                                        harness: .claudeCode, activity: activity,
                                        process: .running)
        let source = GatewaySource(sessions: [monitored], grid: fixture.grid)
        let testClock = fixture.clock
        let coordinator = HostAccessCoordinator(owner: fixture.owner, now: { testClock.now() })
        let gateway = LANHostGateway(owner: fixture.owner, trust: fixture.trust,
                                     coordinator: coordinator, source: source,
                                     clock: testClock)
        try await coordinator.configureSharing(enabled: true,
                                               owner: try fixture.local.peer.localOwner())
        let channel = SyntheticGatewayChannel(deviceID: fixture.deviceID)
        await gateway.accept(channel)
        let client = GatewayTestClient(channel: channel)
        try client.sendHello(hostID: fixture.owner.hostID)
        client.adopt(hello: try await channel.nextMessage())
        try client.send(payload: .catalogue(.subscribe))
        let message = try await channel.nextMessage()
        guard case .catalogue(.update(let records)) = message.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        let record = try #require(records.first)
        #expect(record.activity?.harness == .claudeCode)
        #expect(record.activity?.capabilities == [.started, .inputRequested])
        #expect(record.activity?.status.agent == .waitingForInput)
        #expect(record.activity?.status.monitoring == .pushOnly)
        #expect(record.activity?.status.since == since)
        #expect(record.activity?.ended == false)
        #expect(record.activity?.status.boundSession == nil)
        #expect(record.activity?.status.attention == nil)
        #expect(record.activity?.status.evidence == nil)
        #expect(record.activity?.status.lastTurnResult == nil)
        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        for freeForm in ["provider-bound-session", "provider-turn-session",
                         "provider-evidence-session", "free-form attention text",
                         "free-form outcome", "free-form evidence event",
                         "free-form transport"] {
            #expect(!json.contains(freeForm))
        }
        await gateway.stop()
        await fixture.gateway.stop()
    }

    @Test func passiveProducerLossRetiresAuthorityDuringABlockedSnapshot() async throws {
        let terminal = try HostedTerminal(spec: TerminalLaunchSpec(
            executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp",
            title: "synthetic passive loss", harness: .shell))
        defer { try? terminal.terminate() }
        try await waitForGatewayCondition { terminal.isLive }
        let localView = terminal.attach()
        var localUpdates = localView.updates.makeAsyncIterator()
        _ = try #require(await localUpdates.next())

        let fixture = try await GatewayFixture.make(terminal: terminal)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let owner = try fixture.local.peer.localOwner()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID, terminalID: terminal.terminalID)
        try client.attach(session)
        let attachmentID = try await readAttach(channel).attachment.attachmentID
        try client.requestControl(session: session, attachmentID: attachmentID, deviceID: fixture.deviceID)
        let request = try await waitForPending(fixture, channel: channel).request
        let grant = try await fixture.coordinator.approve(requestID: request.id, owner: owner)
        try #require(await channel.nextMessage().payload == .ack(.controlGranted(grant)))
        try client.requestControl(session: session, attachmentID: attachmentID, deviceID: fixture.deviceID)
        let renewal = try await waitForPending(fixture, channel: channel).request

        channel.writeAdmissionGate.block()
        channel.blockClose()
        defer { channel.writeAdmissionGate.release(); channel.finishBlockedClose() }
        terminal.withStateForTesting { $0.encode(forceFullResync: true) }
        try await waitForGatewayCondition { channel.writeAdmissionGate.isWaiting }
        terminal.withStateForTesting { state in
            // A reset pump cannot read EOF until the snapshot drains. Produce both
            // deltas on one terminal queue turn with that transport still suspended.
            for text in ["first ", "second "] {
                state.dataReceived(slice: Array(text.utf8)[...])
                state.encode()
            }
            #expect(state.attachments[attachmentID] == nil)
        }
        let status = try await fixture.coordinator.status(owner: owner)
        #expect(status.pendingControl.isEmpty)
        #expect(status.activeControllers.isEmpty)
        await #expect(throws: RemoteControlAccessError.stale) {
            _ = try await fixture.coordinator.approve(requestID: renewal.id, owner: owner)
        }
        try await waitForGatewayCondition { channel.isClosePending }
        guard case .bytes = await localUpdates.next() else {
            Issue.record("The local renderer did not receive presentation after passive loss")
            return
        }

        channel.writeAdmissionGate.release()
        try await waitForGatewayCondition { channel.rejectedWrites == 1 }
        channel.finishBlockedClose()
        try await waitForGatewayCondition { channel.isClosed }
        #expect(try await channel.nextMessageOrNil() == nil)

        // A fresh connection to the same device has no grant; intentional detach of its
        // real producer still acknowledges without closing the connection.
        let (replacement, reconnect) = try await bootstrap(fixture)
        try reconnect.attach(session)
        let fresh = try await readAttach(replacement).attachment
        #expect(fresh.attachmentID != attachmentID)
        #expect(try await fixture.coordinator.status(owner: owner).activeControllers.isEmpty)
        try reconnect.send(payload: .detach(.init(session: session, attachmentID: fresh.attachmentID)))
        #expect(try await replacement.nextMessage().payload == .ack(.accepted))
        await fixture.gateway.stop()
        #expect(terminal.isLive)
    }

    /// A skipped passive reset sequence closes the connection rather than preserving
    /// pending approvals or control grants. The producer sequence must be exact (delta = +1,
    /// reset = +1) to maintain continuity; any gap is fatal to this attachment and its
    /// connection because the old framing cannot prove its grid was captured with the new bytes.
    @Test(arguments: [false, true])
    func lostPresentationClosesConnectionAndInvalidatesPendingWork(earlyEOF: Bool) async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let (otherChannel, otherClient) = try await bootstrap(fixture)
        let otherSession = RemoteSessionReference(hostID: fixture.owner.hostID,
                                                  terminalID: fixture.relaxed.id)
        try otherClient.attach(otherSession)
        let otherID = try await readAttach(otherChannel).attachment.attachmentID
        try otherClient.requestControl(session: otherSession, attachmentID: otherID,
                                       deviceID: fixture.deviceID)
        let otherRequest = try await waitForPending(fixture, channel: otherChannel).request
        let owner = try fixture.local.peer.localOwner()
        let otherGrant = try await fixture.coordinator.approve(requestID: otherRequest.id, owner: owner)
        try #require(await otherChannel.nextMessage().payload == .ack(.controlGranted(otherGrant)))
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        #expect(attached.synchronized)

        // Request control to establish a pending approval.
        _ = try client.requestControl(
            session: session, attachmentID: attached.attachment.attachmentID,
            deviceID: fixture.deviceID)
        _ = try await waitForPending(fixture, channel: channel)

        // A terminal diagnostic may itself stall. Retirement must start without it.
        channel.blockWrites()
        channel.blockClose()
        defer { channel.unblockWrites(); channel.finishBlockedClose() }
        if earlyEOF {
            fixture.source.finishStream(attachmentID: attached.attachment.attachmentID)
        } else {
            fixture.source.emitPassive(
                attachmentID: attached.attachment.attachmentID,
                update: .reset(sequence: 4, grid: fixture.grid, bytes: [0x42]))
        }
        try await waitForGatewayCondition { channel.isClosePending || channel.hasPendingWrite }
        #expect(channel.isClosePending)

        let status = try await fixture.coordinator.status(owner: owner)
        #expect(status.pendingControl.isEmpty)
        #expect(status.activeControllers.map(\.identity.epoch) == [otherGrant.epoch])
        channel.unblockWrites()
        channel.finishBlockedClose()
        await fixture.gateway.stop()
    }

    /// An initial passive reset with a sequence other than 1 is rejected.
    @Test func initialResetMustStartAtSequenceOne() async throws {
        // The source is configured to yield reset(5) instead of reset(1) on first attach.
        let fixture = try await GatewayFixture.make(initialResetSequence: 5)
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)

        // The pump reads the initial reset(5); handleUpdate must reject because
        // passiveSequence starts at 0 and requires exactly 1.
        // The client sees an error and the connection closes; no attachment is established.
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
    }

    /// A passive delta that jumps more than +1 past the last applied event closes the
    /// connection. The delta sequence must be exactly passiveSequence + 1.
    @Test func passiveDeltaMustBeExactlyNextSequence() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        #expect(attached.synchronized)

        // Source emitted sequence 1. Next expected is 2. Inject delta(4) via source.
        fixture.source.emitPassive(
            attachmentID: attached.attachment.attachmentID,
            update: .delta(sequence: 4, bytes: [0x42]))

        // Must be rejected and connection closed.
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
    }

    /// A passive reset that jumps more than +1 past the last applied event closes the
    /// connection. The reset sequence must be exactly passiveSequence + 1.
    @Test func passiveResetMustBeExactlyNextSequence() async throws {
        let fixture = try await GatewayFixture.make()
        defer { fixture.finish() }
        try await fixture.enableSharing()
        let (channel, client) = try await bootstrap(fixture)
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        #expect(attached.synchronized)

        // Sequence 1 applied. Next expected reset is 2. Inject reset(4) via source.
        fixture.source.emitPassive(
            attachmentID: attached.attachment.attachmentID,
            update: .reset(sequence: 4, grid: fixture.grid, bytes: [0x42]))

        // Must be rejected and connection closed.
        try await expectAccessDeniedOrClosed(channel)
        #expect(await waitForClosed(channel))
    }

    /// Production construction must prove the durable store belongs to this exact stable
    /// Host. A store opened for another Host, or with no durable owner binding, must never
    /// be able to admit peers to this Host's sessions.
    @Test func productionGatewayRequiresTrustStoreBoundToOwningHost() async throws {
        let root = try trustTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = try SessionStore(directory: root.appendingPathComponent("sessions"))
        let matching = try RemoteAccessStore(directory: root.appendingPathComponent("matching"),
                                             expectedHostID: sessions.hostID)
        let other = try RemoteAccessStore(directory: root.appendingPathComponent("other"),
                                          expectedHostID: UUID())
        let unbound = try RemoteAccessStore(directory: root.appendingPathComponent("unbound"))
        let host = try PersistentTerminalHost(local: LocalTerminalHost(), store: sessions)
        #expect(throws: RemoteAccessStoreError.hostChanged) {
            _ = try LANHostGateway(host: host, trust: other)
        }
        #expect(throws: RemoteAccessStoreError.hostUnbound) {
            _ = try LANHostGateway(host: host, trust: unbound)
        }
        let gateway = try LANHostGateway(host: host, trust: matching)
        await gateway.stop()
        await host.shutdown()
    }

    private func waitForPending(_ fixture: GatewayFixture,
                                channel: SyntheticGatewayChannel) async throws -> DeviceControlApproval {
        for _ in 0..<100 {
            let status = try await fixture.coordinator.status(owner: try fixture.local.peer.localOwner())
            if let pending = status.pendingControl.first { return pending }
            if await channel.isClosed { throw GatewayTestError.closed }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw GatewayTestError.timeout
    }

    /// Attach, request control and receive the Host-minted grant for one synthetic connection.
    private func continuityGrant(_ fixture: GatewayFixture,
                                 _ channel: SyntheticGatewayChannel,
                                 _ client: GatewayTestClient)
        async throws -> (RemoteSessionReference, RemoteAttachment, ControlGrant) {
        let session = RemoteSessionReference(hostID: fixture.owner.hostID,
                                             terminalID: fixture.strict.id)
        try client.attach(session)
        let attached = try await readAttach(channel)
        try client.requestControl(session: session,
                                  attachmentID: attached.attachment.attachmentID,
                                  deviceID: fixture.deviceID)
        let pending = try await waitForPending(fixture, channel: channel)
        _ = try await fixture.coordinator.approve(requestID: pending.request.id,
                                                  owner: try fixture.local.peer.localOwner())
        let granted = try await channel.nextMessage()
        guard case .ack(.controlGranted(let grant)) = granted.payload else {
            throw GatewayTestError.unexpectedMessage
        }
        return (session, attached.attachment, grant)
    }

    private func waitForNoActiveController(_ fixture: GatewayFixture) async throws {
        let owner = try fixture.local.peer.localOwner()
        for _ in 0..<100 {
            if try await fixture.coordinator.status(owner: owner).activeControllers.isEmpty { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw GatewayTestError.timeout
    }
}

private extension GatewaySource {
    func target(_ id: TerminalSessionID) -> GatewayTarget? {
        state.withLock { $0.targets[id] }
    }
}
#endif
