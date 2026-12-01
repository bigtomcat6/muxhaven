import Dispatch
import Foundation
import MuxHavenCore

/// Value state confined to the terminal queue. Readiness belongs to a real attachment,
/// independently of its input grant; only a fresh rendered report renews its lease.
struct OpenCodeTabPresentation: Sendable {
    private struct Client: Sendable {
        var revision: Int?; var sequence: UInt64?; var expires: Date?; var admitted: Bool
        var needsRestorationRetry = false
    }
    private struct Transition: Sendable {
        var request: OpenCodeTabPresentationRequest; var peer: UUID; var deadline: Date
        var receipt: OpenCodeTabPresentationReceipt?; var outputConsumed = false
    }
    private let queue: DispatchQueue
    private let now: @Sendable () -> Date
    private let peer: @Sendable () -> UUID?
    private let send: @Sendable (OpenCodeBridgeControlMessage, UUID) throws -> Void
    private let modeChanged: @Sendable (OpenCodeTabPresentationMode) -> Void
    private let deadline: @Sendable (Date?) -> Void
    private var clients: [UUID: Client] = [:]
    private var state: OpenCodeNativeTabsState?
    private var observedAt: Date?
    private var observedPeer: UUID?
    private var transition: Transition?
    private var sequence: UInt64 = 0
    private var nativeConfirmed = true
    private var blockedGeneration: UInt64?
    private var restorationAttempted = false
    private var authorizedExpiry: Date?
    private(set) var mode: OpenCodeTabPresentationMode = .native

    init(queue: DispatchQueue, now: @escaping @Sendable () -> Date = { Date() }, peer: @escaping @Sendable () -> UUID?,
         send: @escaping @Sendable (OpenCodeBridgeControlMessage, UUID) throws -> Void,
         modeChanged: @escaping @Sendable (OpenCodeTabPresentationMode) -> Void,
         deadline: @escaping @Sendable (Date?) -> Void) {
        self.queue = queue; self.now = now; self.peer = peer; self.send = send
        self.modeChanged = modeChanged; self.deadline = deadline
    }
    mutating func attach(_ id: UUID, revision: Int?) {
        dispatchPrecondition(condition: .onQueue(queue))
        // Negotiated clients can render the TUI body without the native strip and
        // must never be held hostage by a failed restoration. Legacy clients still
        // require verified native presentation before their first frame.
        clients[id] = Client(revision: revision, admitted: nativeConfirmed || revision == 1,
                             needsRestorationRetry: revision == 1 && !nativeConfirmed)
        if !nativeConfirmed {
            // A new explicit admission may retry a failed restoration. Readiness
            // heartbeats never reset this guard; only another explicit attachment
            // or the fallback lifecycle cadence does.
            if transition == nil { restorationAttempted = false }
            invalidateReadiness(); restore()
        } else { reconcile(at: now()) }
    }
    mutating func ready(_ id: UUID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, at date: Date) {
        guard mode != .native, let state, eligible(at: date), state.bridgeID == bridgeID, state.snapshot.layoutGeneration == layoutGeneration,
              state.reportSequence == reportSequence, var client = clients[id], client.revision == 1,
              client.admitted,
              client.sequence.map({ reportSequence > $0 }) ?? true else { return }
        client.sequence = reportSequence; client.expires = date.addingTimeInterval(15); clients[id] = client
        reconcile(at: date)
    }
    mutating func withdraw(_ id: UUID) {
        guard clients[id] != nil else { return }
        clients[id]?.expires = nil
        // Keep its sequence: withdrawing and replaying the same report is not a renewal.
        restore()
    }
    mutating func detach(_ id: UUID) {
        guard clients.removeValue(forKey: id) != nil else { return }
        if clients.isEmpty { restore() } else { reconcile(at: now()) }
    }
    mutating func observe(_ value: OpenCodeNativeTabsState, at date: Date) {
        let newPeer = peer()
        if state?.bridgeID != value.bridgeID {
            // A different bridge lifetime never inherits authority to hide this TUI.
            nativeConfirmed = true; transition = nil; deadline(nil); authorizedExpiry = nil
            restorationAttempted = false; blockedGeneration = nil; invalidateReadiness(resetSequence: true)
            for id in clients.keys { clients[id]?.needsRestorationRetry = false }
        }
        let changed = state?.snapshot.layoutGeneration != value.snapshot.layoutGeneration || observedPeer != newPeer
        if changed { invalidateReadiness(); blockedGeneration = nil; restorationAttempted = false }
        if state?.bridgeID != value.bridgeID || value.reportSequence > (state?.reportSequence ?? 0) { observedAt = date }
        else if value.reportSequence < (state?.reportSequence ?? 0) { return }
        state = value; observedPeer = newPeer
        if changed && !nativeConfirmed { restore() }
        reconcile(at: date)
    }
    mutating func receive(_ receipt: OpenCodeTabPresentationReceipt, from sender: UUID) {
        guard let pending = transition, peer() == sender, pending.peer == sender,
              receipt.bridgeID == pending.request.bridgeID, receipt.layoutGeneration == pending.request.layoutGeneration,
              receipt.presentationSequence == pending.request.presentationSequence else { return }
        guard now() < pending.deadline else { expire(at: now()); return }
        // Contradictory receipts cannot establish either geometry postcondition.
        guard !(receipt.hidden && receipt.restored) else { return }
        transition?.receipt = receipt
        completeTransitionIfReady()
    }
    mutating func consumeOutputFence(_ token: UUID) {
        guard let pending = transition, pending.request.outputFence == token, peer() == pending.peer else { return }
        guard now() < pending.deadline else { expire(at: now()); return }
        transition?.outputConsumed = true
        completeTransitionIfReady()
    }
    private mutating func completeTransitionIfReady() {
        guard let pending = transition, let receipt = pending.receipt, peer() == pending.peer else { return }
        guard !(receipt.restored || receipt.hidden) || pending.outputConsumed else { return }
        guard now() < pending.deadline else { expire(at: now()); return }
        transition = nil; deadline(nil)
        if pending.request.mode == .native {
            guard receipt.restored && !receipt.hidden else { retryNegotiatedRestoration(); setMode(.native); return }
            nativeConfirmed = true; authorizedExpiry = nil
            for id in clients.keys { clients[id]?.admitted = true; clients[id]?.needsRestorationRetry = false }
            reconcile(at: now())
        } else if receipt.hidden && !receipt.restored && eligible(at: now()) {
            guard let expiry = pending.request.expiresAtMilliseconds, expiry > Int64(now().timeIntervalSince1970 * 1000),
                  clients.values.allSatisfy({ $0.expires.map { $0 > now() } == true }) else { restore(); return }
            authorizedExpiry = pending.request.expiresAtMilliseconds.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            setMode(.external)
        } else {
            blockedGeneration = pending.request.layoutGeneration
            if receipt.restored && !receipt.hidden { nativeConfirmed = true }
            restore()
        }
    }
    mutating func expire(at date: Date) {
        if let pending = transition, date >= pending.deadline {
            transition = nil; deadline(nil)
            if pending.request.mode == .native { retryNegotiatedRestoration() }
            else { blockedGeneration = pending.request.layoutGeneration; restore() }
        }
        reconcile(at: date)
    }
    mutating func end() {
        state = nil; observedAt = nil; observedPeer = nil; transition = nil; deadline(nil)
        nativeConfirmed = true; restorationAttempted = false; authorizedExpiry = nil; blockedGeneration = nil
        invalidateReadiness(resetSequence: true)
        for id in clients.keys { clients[id]?.admitted = true; clients[id]?.needsRestorationRetry = false }
        setMode(.native)
    }
    /// Existing five-second lifecycle observation. A negotiated attachment admitted
    /// during an unconfirmed restoration keeps one bounded retry cadence without a
    /// second timer or a renderer poll; it stops when confirmation, detach or end
    /// removes the need.
    mutating func lifecycleTick(at date: Date) {
        expire(at: date)
        guard !nativeConfirmed, transition == nil, mode == .native,
              clients.values.contains(where: { $0.needsRestorationRetry }) else { return }
        restorationAttempted = false
        restore()
    }
    func canServeNativeAttachment(_ id: UUID) -> Bool { clients[id]?.admitted == true }

    private mutating func invalidateReadiness(resetSequence: Bool = false) {
        for id in clients.keys {
            if resetSequence { clients[id]?.sequence = nil }
            clients[id]?.expires = nil
        }
    }
    private func eligible(at date: Date) -> Bool {
        guard let state, state.controlsAvailable, state.snapshot.complete, state.snapshot.enabled,
              state.snapshot.route != .other, let observedAt, date.timeIntervalSince(observedAt) < 15,
              peer() != nil, observedPeer == peer(), !clients.isEmpty,
              clients.values.allSatisfy({ $0.revision == 1 }), blockedGeneration != state.snapshot.layoutGeneration else { return false }
        return true
    }
    private mutating func reconcile(at date: Date) {
        guard eligible(at: date) else { restore(); return }
        if transition?.request.mode == .native { return }
        if !nativeConfirmed && mode == .native { restore(); return }
        guard clients.values.allSatisfy({ $0.expires.map { $0 > date } == true }) else {
            if !nativeConfirmed { restore() } else { setMode(.preparing) }
            return
        }
        if nativeConfirmed { setMode(.preparing) }
        guard transition == nil, let expiry = clients.values.compactMap(\.expires).min() else { return }
        if mode == .external, let authorizedExpiry, Int64(expiry.timeIntervalSince1970 * 1000) <= Int64((authorizedExpiry.timeIntervalSince1970 * 1000).rounded()) { return }
        request(.external, expiry: expiry)
    }
    private mutating func restore() {
        invalidateReadiness()
        setMode(.native)
        guard !nativeConfirmed else { return }
        if transition?.request.mode == .native { return }
        transition = nil; deadline(nil)
        guard !restorationAttempted else { return }
        restorationAttempted = true
        request(.native, expiry: nil)
    }
    private mutating func retryNegotiatedRestoration() {
        for id in clients.keys where clients[id]?.revision == 1 { clients[id]?.needsRestorationRetry = true }
    }
    private mutating func request(_ mode: OpenCodeTabPresentationMode, expiry: Date?) {
        guard let state, let peer = peer(), sequence < UInt64.max else { return }
        sequence += 1
        let request = OpenCodeTabPresentationRequest(bridgeID: state.bridgeID, layoutGeneration: state.snapshot.layoutGeneration,
            presentationSequence: sequence, mode: mode, expiresAtMilliseconds: expiry.map { Int64($0.timeIntervalSince1970 * 1000) })
        if mode == .external { nativeConfirmed = false; restorationAttempted = false }
        let until = now().addingTimeInterval(2)
        transition = Transition(request: request, peer: peer, deadline: until); deadline(until)
        do { try send(.presentation(request), peer) }
        catch {
            transition = nil; deadline(nil); setMode(.native)
            if mode == .native { retryNegotiatedRestoration() }
        }
    }
    private mutating func setMode(_ value: OpenCodeTabPresentationMode) {
        guard mode != value else { return }; mode = value; modeChanged(value)
    }
}
