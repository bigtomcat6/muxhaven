import Dispatch
import Foundation
import MuxHavenCore
import Synchronization

/// A value owned by the terminal queue. Its owner schedules the single deadline on that same queue.
/// No timer captures a separate mutable owner or escapes this queue's synchronization boundary.
struct OpenCodeTabCommandCoordinator: Sendable {
    struct Context: Sendable {
        var tabs: OpenCodeNativeTabsState?
        var attention: OpenCodeAttentionState?
        var peer: UUID?
        var authorized: Bool
    }
    private struct Pending: Sendable {
        struct Interim: Sendable {
            let route: OpenCodeNativeRoute
            let layoutGeneration: UInt64
            let active: HarnessSessionID?
        }
        var command: OpenCodeTabCommand
        let peer: UUID
        let before: OpenCodeNativeTabsState
        let attentionTarget: OpenCodeAttentionTarget?
        let until: ContinuousClock.Instant
        var receipt: OpenCodeTabReceipt?
        var interim: Interim?
        let completion: @Sendable (Result<Void, OpenCodeTabError>) -> Void
    }
    private let queue: DispatchQueue
    private let now: @Sendable () -> ContinuousClock.Instant
    private let current: @Sendable () -> Context
    private let send: @Sendable (OpenCodeBridgeControlMessage, UUID) throws -> Void
    private let deadline: @Sendable (UUID, ContinuousClock.Instant) -> Void
    private var sequence: UInt64 = 0
    private var pending: Pending?

    init(queue: DispatchQueue, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         current: @escaping @Sendable () -> Context,
         send: @escaping @Sendable (OpenCodeBridgeControlMessage, UUID) throws -> Void,
         deadline: @escaping @Sendable (UUID, ContinuousClock.Instant) -> Void) {
        self.queue = queue; self.now = now; self.current = current; self.send = send; self.deadline = deadline
    }
    mutating func begin(_ requested: OpenCodeTabCommand, completion: @escaping @Sendable (Result<Void, OpenCodeTabError>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        if pending != nil { finish(.failure(.cancelled), cancel: true) }
        let context = current()
        guard context.authorized else { completion(.failure(.readOnly)); return }
        guard let tabs = context.tabs, tabs.snapshot.complete, tabs.controlsAvailable, let peer = context.peer else { completion(.failure(.unavailable)); return }
        guard requested.bridgeID == tabs.bridgeID, requested.layoutGeneration == tabs.snapshot.layoutGeneration else { completion(.failure(.staleTarget)); return }
        let ids = tabs.snapshot.tabs.map(\.sessionID)
        var attentionTarget: OpenCodeAttentionTarget?
        switch requested.operation {
        case .select(let id), .close(let id):
            guard tabs.snapshot.enabled, ids.contains(id) else { completion(.failure(.staleTarget)); return }
        case .open(let id):
            // Opening adds one native tab. A disabled tab strip cannot open; an existing
            // id is a select instead. Neither is a stale target.
            guard tabs.snapshot.enabled, !ids.contains(id) else { completion(.failure(.unavailable)); return }
        case .move(let id, let anchor):
            guard tabs.snapshot.enabled, ids.contains(id), anchor.map({ $0 != id && ids.contains($0) }) ?? true else { completion(.failure(.staleTarget)); return }
        case .new:
            guard tabs.snapshot.canCreate else { completion(.failure(.unavailable)); return }
        case .reopen:
            guard tabs.snapshot.canReopen else { completion(.failure(.unavailable)); return }
        case .focusAttention(let navigation):
            guard let attention = context.attention, attention.complete, attention.navigationAvailable,
                  navigation.bridgeID == tabs.bridgeID, navigation.key.bridgeID == tabs.bridgeID,
                  navigation.scopeGeneration == attention.scopeGeneration,
                  let target = attention.targets.first(where: { $0.key == navigation.key }),
                  !tabs.snapshot.enabled || ids.contains(target.rootSessionID) else { completion(.failure(.staleTarget)); return }
            attentionTarget = target
        }
        guard sequence < 9_007_199_254_740_991 else { completion(.failure(.unavailable)); return }
        sequence += 1
        var command = requested; command.sequence = sequence
        pending = Pending(command: command, peer: peer, before: tabs, attentionTarget: attentionTarget,
            until: now() + .seconds(2), completion: completion)
        do {
            try send(.command(command), peer)
            deadline(command.id, pending!.until)
        } catch { finish(.failure(.unavailable), cancel: false) }
    }
    mutating func receive(_ receipt: OpenCodeTabReceipt, from peer: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let value = pending, value.peer == peer, current().peer == peer,
              receipt.commandID == value.command.id, receipt.bridgeID == value.command.bridgeID,
              receipt.sequence == value.command.sequence else { return }
        switch receipt.disposition {
        case .confirmed:
            guard let barrier = receipt.observedReportSequence, barrier > value.before.reportSequence else { return }
            pending?.receipt = receipt; considerCompletion()
        case .staleTarget: finish(.failure(.staleTarget), cancel: false)
        case .unavailable: finish(.failure(.unavailable), cancel: false)
        case .cancelled: finish(.failure(.cancelled), cancel: false)
        }
    }
    mutating func reportUpdated(_ report: OpenCodeBridgeSnapshot) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let value = pending else { return }
        let context = current()
        guard context.authorized, context.peer == value.peer, context.tabs?.bridgeID == value.command.bridgeID else { invalidate(); return }
        guard report.bridgeID == value.command.bridgeID, report.sequence > value.before.reportSequence,
              let tabs = context.tabs, tabs.reportSequence == report.sequence else { return }
        // Native membership changes hydrate a new SDK scope. An incomplete interim
        // observation cannot confirm or admit work; the existing two-second deadline
        // still bounds this already-authorized command while it waits for proof.
        guard tabs.snapshot.complete, tabs.controlsAvailable else { return }
        guard permitted(tabs.snapshot, for: value) else { finish(.failure(.cancelled), cancel: true); return }
        considerCompletion()
    }
    mutating func cancel(_ id: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        if pending?.command.id == id { finish(.failure(.cancelled), cancel: true) }
    }
    mutating func invalidate() {
        dispatchPrecondition(condition: .onQueue(queue))
        if pending != nil { finish(.failure(.cancelled), cancel: true) }
    }
    mutating func expire(at instant: ContinuousClock.Instant) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let value = pending, instant >= value.until { finish(.failure(.unconfirmed), cancel: true) }
    }
    private mutating func considerCompletion() {
        guard let value = pending else { return }
        guard now() < value.until else { finish(.failure(.unconfirmed), cancel: true); return }
        let context = current()
        guard context.authorized, context.peer == value.peer else { invalidate(); return }
        guard let barrier = value.receipt?.observedReportSequence, let tabs = context.tabs,
              tabs.bridgeID == value.command.bridgeID, tabs.reportSequence >= barrier,
              tabs.snapshot.complete, tabs.controlsAvailable, matches(tabs.snapshot, for: value) else { return }
        finish(.success(()), cancel: false)
    }
    private func matches(_ tabs: OpenCodeNativeTabsSnapshot, for value: Pending) -> Bool {
        let ids = tabs.tabs.map(\.sessionID), before = value.before.snapshot, prior = before.tabs.map(\.sessionID)
        switch value.command.operation {
        case .select(let id): return tabs.route == .session(id) && ids.contains(id)
        case .open(let id): return ids.contains(id) && ids.firstIndex(of: id).map { $0 >= prior.count } == true
        case .focusAttention:
            guard let target = value.attentionTarget else { return false }
            return tabs.route == .session(target.key.sessionID)
        case .new: return tabs.route == .home
        case .close(let id):
            guard ids == prior.filter({ $0 != id }) else { return false }
            if before.tabs.first(where: \.active)?.sessionID != id { return tabs.route == before.route }
            if let interim = value.interim {
                return tabs.route == interim.route && tabs.tabs.first(where: \.active)?.sessionID == interim.active
            }
            return ids.isEmpty ? tabs.route == .home : tabs.tabs.contains(where: \.active)
        case .move(let id, let anchor):
            var order = prior.filter { $0 != id }
            let index = anchor.flatMap { order.firstIndex(of: $0) } ?? order.count
            order.insert(id, at: index)
            return ids == order && tabs.route == before.route
        case .reopen:
            let new = Set(ids).subtracting(prior)
            return new.count == 1 && ids.filter({ !new.contains($0) }) == prior
                && tabs.tabs.contains { $0.active && new.contains($0.sessionID) }
        }
    }
    private mutating func permitted(_ tabs: OpenCodeNativeTabsSnapshot, for value: Pending) -> Bool {
        if matches(tabs, for: value) { return true }
        let before = value.before.snapshot
        // Until membership commits, later observations must repeat the latched frame.
        // A second selection or an unrelated layout edit invalidates the command.
        if let interim = pending?.interim {
            return tabs.route == interim.route && tabs.layoutGeneration == interim.layoutGeneration
                && tabs.tabs.map(\.sessionID) == before.tabs.map(\.sessionID)
                && tabs.tabs.first(where: \.active)?.sessionID == interim.active
        }
        if tabs.route == before.route && tabs.tabs.map(\.sessionID) == before.tabs.map(\.sessionID) { return true }
        // OpenCode 2.2.5 closes an active tab by selecting the next open tab first;
        // the asynchronous tab-list write removes the target afterwards. Admit only
        // the first such pre-membership transition, then lock its route and layout.
        // The receipt barrier and matches still require the committed membership.
        if case .close(let id) = value.command.operation,
           before.tabs.first(where: \.active)?.sessionID == id,
           tabs.tabs.map(\.sessionID) == before.tabs.map(\.sessionID) {
            switch tabs.route {
            case .home:
                guard before.tabs.count == 1, !tabs.tabs.contains(where: \.active) else { return false }
                pending?.interim = .init(route: .home, layoutGeneration: tabs.layoutGeneration, active: nil)
                return true
            case .session(let next):
                guard before.tabs.count > 1, next != id,
                      before.tabs.contains(where: { $0.sessionID == next }),
                      tabs.tabs.first(where: \.active)?.sessionID == next else { return false }
                pending?.interim = .init(route: .session(next), layoutGeneration: tabs.layoutGeneration, active: next)
                return true
            case .other:
                return false
            }
        }
        if case .focusAttention = value.command.operation, let target = value.attentionTarget {
            return tabs.route == .session(target.rootSessionID) && tabs.tabs.map(\.sessionID) == before.tabs.map(\.sessionID)
        }
        return false
    }
    private mutating func finish(_ result: Result<Void, OpenCodeTabError>, cancel: Bool) {
        guard let value = pending else { return }
        pending = nil
        if cancel {
            do { try send(.cancel(commandID: value.command.id, sequence: value.command.sequence), value.peer) }
            catch {
                // A disconnected peer cannot acknowledge cancellation; the waiter still fails, never succeeds.
                FileHandle.standardError.write(Data("MuxHaven: OpenCode tab cancellation was not delivered; waiter cancelled\n".utf8))
            }
        }
        value.completion(result)
    }
}

/// Cancellation can arrive before queue admission. Mutex makes that one bit safely visible without an isolation escape.
final class OpenCodeTabCancellation: Sendable {
    private let cancelled = Mutex(false)
    func cancel() { cancelled.withLock { $0 = true } }
    var isCancelled: Bool { cancelled.withLock { $0 } }
}
