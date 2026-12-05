import Foundation
import Synchronization
import MuxHavenCore

/// The sole synchronous admission reservoir for one control epoch. Queued and sent-but-unacked
/// events keep the same reservation; no task or stream carries an uncharged input payload.
public final class RemoteInputPipeline: Sendable {
    public enum Failure: Error, Equatable, Sendable { case invalidated, overflow, unknownResult, staleGrant }
    private struct State {
        var grant: ControlGrant?
        var queued: [RemoteInputEvent] = []
        var sent: [(sequence: UInt64, bytes: Int)] = []
        var bytes = 0
        var next: UInt64 = 1
        var acknowledged: UInt64 = 0
        var invalid = false
    }
    private let storage = Mutex(State())
    private let onReady: @Sendable () -> Void
    public init(onReady: @escaping @Sendable () -> Void = {}) { self.onReady = onReady }
    public var outstandingBytes: Int { storage.withLock { $0.bytes } }
    public var outstandingEvents: Int { storage.withLock { $0.queued.count + $0.sent.count } }
    public func enqueue(_ event: RemoteInputEvent, grant: ControlGrant) throws {
        try storage.withLock { state in
            guard !state.invalid else { throw Failure.invalidated }
            guard grant.nextInputSequence > 0, state.grant == nil || state.grant == grant else { throw Failure.staleGrant }
            if state.grant == nil { state.grant = grant; state.next = grant.nextInputSequence; state.acknowledged = grant.nextInputSequence - 1 }
            let charge = Self.charge(event)
            if case .resize = event, let last = state.queued.last, case .resize = last {
                state.queued[state.queued.count - 1] = event
                return
            }
            guard charge <= 65_536 - state.bytes, state.queued.count + state.sent.count < 256 else {
                Self.clear(&state); throw Failure.overflow
            }
            state.bytes += charge; state.queued.append(event)
        }
        onReady()
    }
    /// Single writer only. Sequence assignment follows coalescing and starts at the grant baseline.
    public func next() throws -> RemoteInput? {
        try storage.withLock { state in
            guard !state.invalid else { throw Failure.invalidated }
            guard !state.queued.isEmpty, let grant = state.grant else { return nil }
            guard state.next < UInt64.max else { Self.clear(&state); throw Failure.unknownResult }
            let event = state.queued.removeFirst()
            let result = RemoteInput(grant: grant, inputSequence: state.next, event: event)
            state.sent.append((state.next, Self.charge(event))); state.next += 1
            return result
        }
    }
    public func acknowledge(sequence: UInt64) throws {
        try storage.withLock { state in
            guard !state.invalid else { throw Failure.invalidated }
            guard sequence >= state.acknowledged, sequence < state.next else { Self.clear(&state); throw Failure.unknownResult }
            while let first = state.sent.first, first.sequence <= sequence {
                state.bytes -= first.bytes; state.sent.removeFirst()
            }
            state.acknowledged = sequence
        }
    }
    public func invalidate() { storage.withLock { Self.clear(&$0) } }
    /// Closing releases every payload immediately, retaining only the sent sequence interval
    /// needed to validate an ACK that is already in flight before the actor detaches the view.
    func invalidateRetainingAcknowledgementRange() -> ClosedRange<UInt64>? {
        storage.withLock { state in
            let range = !state.invalid && state.grant != nil ? state.acknowledged...(state.next - 1) : nil
            Self.clear(&state)
            return range
        }
    }
    private static func charge(_ event: RemoteInputEvent) -> Int {
        if case .input(let data) = event { return data.count }
        return 0
    }
    private static func clear(_ state: inout State) {
        state.invalid = true; state.grant = nil; state.queued.removeAll(); state.sent.removeAll(); state.bytes = 0
    }
}
