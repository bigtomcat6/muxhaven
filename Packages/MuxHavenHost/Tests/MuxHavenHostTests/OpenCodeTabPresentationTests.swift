import Dispatch
import Foundation
import MuxHavenCore
import Synchronization
import Testing
@testable import MuxHavenHost

struct OpenCodeTabPresentationTests {
    private final class Fixture: Sendable {
        struct Events: Sendable { var sent: [OpenCodeTabPresentationRequest] = []; var peer: UUID? = UUID(); var now = Date(timeIntervalSince1970: 100) }
        final class Storage: Sendable { let value = Mutex(Events()) }
        let events = Storage()
        let queue = DispatchQueue(label: "tab-presentation-test")
        let coordinator = Mutex<OpenCodeTabPresentation?>(nil)
        let bridge = UUID()
        init() {
            let events = events
            coordinator.withLock { $0 = .init(queue: queue, now: { events.value.withLock { $0.now } }, peer: { events.value.withLock { $0.peer } },
                send: { message, _ in if case .presentation(let request) = message { events.value.withLock { $0.sent.append(request) } } },
                modeChanged: { _ in }, deadline: { _ in }) }
            observe()
        }
        func call(_ action: (inout OpenCodeTabPresentation) -> Void) { queue.sync { coordinator.withLock { action(&$0!) } } }
        func observe(sequence: UInt64 = 1, generation: UInt64 = 1, complete: Bool = true, enabled: Bool = true, route: OpenCodeNativeRoute = .home) {
            let state = OpenCodeNativeTabsState(bridgeID: bridge, reportSequence: sequence,
                snapshot: .init(layoutGeneration: generation, enabled: enabled, route: route, tabs: [], canCreate: true, canReopen: false, complete: complete),
                controlsAvailable: complete, presentation: .native)
            call { $0.observe(state, at: events.value.withLock { $0.now }) }
        }
        func attach(revision: Int? = 1) -> UUID { let id = UUID(); call { $0.attach(id, revision: revision) }; return id }
        func ready(_ id: UUID, sequence: UInt64 = 1, generation: UInt64 = 1) { call { $0.ready(id, bridgeID: bridge, layoutGeneration: generation, reportSequence: sequence, at: events.value.withLock { $0.now }) } }
        var sent: [OpenCodeTabPresentationRequest] { events.value.withLock { $0.sent } }
        var mode: OpenCodeTabPresentationMode { var result: OpenCodeTabPresentationMode = .native; call { result = $0.mode }; return result }
        func canServe(_ id: UUID) -> Bool { var result = false; call { result = $0.canServeNativeAttachment(id) }; return result }
        func reply(_ request: OpenCodeTabPresentationRequest? = nil, hidden: Bool, restored: Bool, peer: UUID? = nil) {
            let request = request ?? sent.last!
            let receipt = OpenCodeTabPresentationReceipt(bridgeID: bridge, layoutGeneration: request.layoutGeneration,
                presentationSequence: request.presentationSequence, restored: restored, hidden: hidden)
            if let token = request.outputFence { call { $0.consumeOutputFence(token) } }
            call { $0.receive(receipt, from: peer ?? events.value.withLock { $0.peer! }) }
        }
        func advance(_ seconds: TimeInterval) { let now = events.value.withLock { $0.now.addTimeInterval(seconds); return $0.now }; call { $0.expire(at: now) } }
        func lifecycleTick(_ seconds: TimeInterval = 5) { let now = events.value.withLock { $0.now.addTimeInterval(seconds); return $0.now }; call { $0.lifecycleTick(at: now) } }
        func hide() -> UUID { let id = attach(); ready(id); reply(hidden: true, restored: false); return id }
    }
    @Test func completeAloneNeverHidesAndAllRealAttachmentsMustRender() {
        let f = Fixture(); #expect(f.sent.isEmpty)
        let a = f.attach(), b = f.attach()
        #expect(f.mode == .preparing); f.ready(a); #expect(f.sent.isEmpty)
        f.ready(b, generation: 0); #expect(f.sent.isEmpty)
        f.ready(b); #expect(f.sent.last?.mode == .external); #expect(f.mode == .preparing)
        #expect(f.sent.last?.expiresAtMilliseconds == 115_000)
        f.reply(hidden: true, restored: false); #expect(f.mode == .external)
        #expect(f.canServe(a) && f.canServe(b))
    }
    @Test func legacyFirstFrameWaitsForVerifiedNativeRestoration() {
        let f = Fixture(), existing = f.hide(), legacy = f.attach(revision: nil)
        #expect(f.mode == .native); #expect(!f.canServe(legacy)); #expect(f.canServe(existing))
        let restore = f.sent.last!; #expect(restore.mode == .native)
        f.reply(restore, hidden: true, restored: true); #expect(!f.canServe(legacy))
        f.reply(restore, hidden: false, restored: true, peer: UUID()); #expect(!f.canServe(legacy))
        f.reply(restore, hidden: false, restored: true); #expect(f.canServe(legacy))
    }
    @Test func failedOrMissingRestorationNeverAdmitsAndDoesNotRehide() {
        let f = Fixture(), existing = f.hide(), new = f.attach(revision: nil)
        f.reply(hidden: false, restored: false); f.advance(2)
        #expect(!f.canServe(new)); #expect(f.canServe(existing)); #expect(f.mode == .native)
        let count = f.sent.count; f.advance(20); #expect(f.sent.count == count)
    }
    @Test func freshHeartbeatMustBeRenderedAndReplayCannotRenewLease() {
        let f = Fixture(), a = f.hide(); f.advance(5); f.observe(sequence: 2)
        let count = f.sent.count; f.ready(a); #expect(f.sent.count == count)
        f.ready(a, sequence: 2); #expect(f.sent.last?.expiresAtMilliseconds == 120_000)
        f.reply(hidden: true, restored: false)
        f.advance(10); f.observe(sequence: 2); f.ready(a, sequence: 2); f.advance(5)
        #expect(f.sent.last?.mode == .native); #expect(f.mode == .native)
    }
    @Test func generationAndIncompleteStateRequireFreshReadiness() {
        let f = Fixture(), a = f.hide(); let old = f.sent.last!
        f.observe(sequence: 2, generation: 2); #expect(f.sent.last?.mode == .native)
        f.reply(old, hidden: true, restored: false); #expect(f.mode != .external)
        f.reply(hidden: false, restored: true); #expect(f.mode == .preparing)
        f.ready(a); #expect(f.mode != .external)
        f.ready(a, sequence: 2, generation: 2); f.reply(hidden: true, restored: false)
        f.observe(sequence: 3, generation: 2, complete: false); #expect(f.mode == .native)
    }
    @Test func withdrawDetachUnknownRouteAndPeerLossRestore() {
        let f = Fixture(), a = f.hide(); f.call { $0.withdraw(a) }; #expect(f.sent.last?.mode == .native)
        let g = Fixture(), b = g.hide(); g.call { $0.detach(b) }; #expect(g.sent.last?.mode == .native)
        let h = Fixture(); _ = h.hide(); h.observe(sequence: 2, generation: 2, route: .other); #expect(h.mode == .native)
        let j = Fixture(); _ = j.hide(); j.events.value.withLock { $0.peer = nil }; j.advance(1)
        #expect(j.mode == .native); let new = j.attach(revision: nil); #expect(!j.canServe(new))
    }
    @Test func recoveryFromIncompleteProjectionRequiresFreshRenderedReadiness() {
        let f = Fixture(), a = f.hide()
        f.observe(sequence: 2, complete: false)
        f.reply(hidden: false, restored: true)
        let count = f.sent.count
        f.observe(sequence: 3)
        #expect(f.sent.count == count)
        #expect(f.mode == .preparing)
        f.ready(a, sequence: 3)
        #expect(f.sent.last?.mode == .external)
    }
    @Test func legacyHandoffCannotReplayAnEarlierRenderedReport() {
        let f = Fixture(), a = f.hide(), legacy = f.attach(revision: nil)
        f.reply(hidden: false, restored: true)
        f.call { $0.detach(legacy) }
        let count = f.sent.count
        f.ready(a)
        #expect(f.sent.count == count)
        f.observe(sequence: 2); f.ready(a, sequence: 2)
        #expect(f.sent.last?.mode == .external)
    }
    @Test func expiredReadinessCannotBeConfirmedByADelayedHideReceipt() {
        let f = Fixture(), a = f.attach(), b = f.attach()
        f.ready(a); f.advance(0.1); f.ready(b)
        f.reply(hidden: true, restored: false)
        f.advance(14.8); f.observe(sequence: 2); f.ready(a, sequence: 2)
        f.events.value.withLock { $0.now.addTimeInterval(0.3) }
        f.reply(hidden: true, restored: false)
        #expect(f.mode == .native)
        #expect(f.sent.last?.mode == .native)
    }
    @Test func readinessWhileRestoringCannotAuthorizeTheNextPreparingPhase() {
        let f = Fixture(), a = f.hide()
        f.call { $0.withdraw(a) }
        f.observe(sequence: 2); f.ready(a, sequence: 2)
        let count = f.sent.count
        f.reply(hidden: false, restored: true)
        #expect(f.sent.count == count)
        #expect(f.mode == .preparing)
        f.ready(a, sequence: 2)
        #expect(f.sent.count == count + 1)
    }
    @Test func failedRestorationCannotStartAnotherHideLease() {
        let f = Fixture(), a = f.hide(), legacy = f.attach(revision: nil)
        f.reply(hidden: false, restored: false)
        f.call { $0.detach(legacy) }
        f.observe(sequence: 2)
        let count = f.sent.count
        f.ready(a, sequence: 2)
        #expect(f.sent.count == count)
        #expect(f.mode == .native)
    }
    @Test func lateRestorationCannotAdmitAfterItsDeadline() {
        let f = Fixture(); _ = f.hide(); let new = f.attach(revision: nil)
        f.events.value.withLock { $0.now.addTimeInterval(2) }
        f.reply(hidden: false, restored: true)
        #expect(!f.canServe(new))
    }
    @Test func explicitAttachmentRetryGetsFreshRestorationAfterTimeout() {
        for revision in [nil, 1] as [Int?] {
            let f = Fixture(); _ = f.hide(); let expired = f.attach(revision: nil), old = f.sent.last!
            f.advance(2.001); f.reply(old, hidden: false, restored: true)
            #expect(!f.canServe(expired))
            f.call { $0.detach(expired) }; f.observe(sequence: 2)
            let count = f.sent.count, retry = f.attach(revision: revision)
            #expect(f.sent.count == count + 1)
            #expect(f.canServe(retry) == (revision == 1))
            f.reply(old, hidden: false, restored: true); #expect(f.canServe(retry) == (revision == 1))
            f.reply(hidden: false, restored: true)
            #expect(f.canServe(retry)); #expect(!f.canServe(expired))
        }
    }
    @Test func failedRestorationKeepsNegotiatedAttachmentAndRetriesOnLifecycle() {
        let f = Fixture(), existing = f.hide(), rejoining = f.attach(revision: 1)
        #expect(f.canServe(existing) && f.canServe(rejoining))
        let restore = f.sent.last!; #expect(restore.mode == .native)
        f.reply(restore, hidden: false, restored: false)
        #expect(f.mode == .native); #expect(f.canServe(rejoining))
        let count = f.sent.count
        f.lifecycleTick()
        #expect(f.sent.count == count + 1); #expect(f.sent.last?.mode == .native)
        f.reply(f.sent.last!, hidden: false, restored: true)
        #expect(f.canServe(rejoining))
        let confirmed = f.sent.count
        f.lifecycleTick(); f.lifecycleTick()
        #expect(f.sent.count == confirmed)
    }
    @Test func failedRestorationRetriesWhileAnExistingClientRemains() {
        let f = Fixture(), client = f.hide()
        f.call { $0.withdraw(client) }
        let restore = f.sent.last!; #expect(restore.mode == .native)
        f.reply(restore, hidden: false, restored: false)
        #expect(f.mode == .native); #expect(f.canServe(client))
        let count = f.sent.count
        f.lifecycleTick()
        #expect(f.sent.count == count + 1); #expect(f.sent.last?.mode == .native)
        f.call { $0.detach(client) }
        let settled = f.sent.count
        f.lifecycleTick(); f.lifecycleTick()
        #expect(f.sent.count == settled)
    }
    @Test func timedOutRestorationKeepsNegotiatedAttachmentUntilItDetaches() {
        let f = Fixture(), existing = f.hide(), attachment = f.attach(revision: 1)
        let restore = f.sent.last!; #expect(restore.mode == .native)
        f.advance(2.001)
        #expect(f.mode == .native); #expect(f.canServe(attachment))
        let count = f.sent.count
        f.lifecycleTick()
        #expect(f.sent.count == count + 1); #expect(f.sent.last?.mode == .native)
        f.reply(f.sent.last!, hidden: false, restored: false)
        f.lifecycleTick()
        #expect(f.sent.count == count + 2)
        f.call { $0.detach(attachment) }
        let retained = f.sent.count
        f.lifecycleTick()
        #expect(f.sent.count == retained + 1)
        f.call { $0.detach(existing) }
        let ended = f.sent.count
        f.lifecycleTick(); f.lifecycleTick()
        #expect(f.sent.count == ended)
    }
    @Test func endingTheTerminalStopsRestorationRetries() {
        let f = Fixture(), client = f.hide()
        f.call { $0.withdraw(client) }
        f.reply(f.sent.last!, hidden: false, restored: false)
        let count = f.sent.count
        f.call { $0.end() }
        f.lifecycleTick(); f.lifecycleTick()
        #expect(f.sent.count == count)
        #expect(f.canServe(client))
    }
    @Test func restorationReceiptWaitsForItsCanonicalOutputFenceInEitherOrder() throws {
        let f = Fixture(); _ = f.hide(); let legacy = f.attach(revision: nil), restore = f.sent.last!
        let token = try #require(restore.outputFence)
        f.call { $0.receive(.init(bridgeID: f.bridge, layoutGeneration: restore.layoutGeneration,
            presentationSequence: restore.presentationSequence, restored: true, hidden: false),
            from: f.events.value.withLock { $0.peer! }) }
        #expect(!f.canServe(legacy))
        f.call { $0.consumeOutputFence(UUID()) }; #expect(!f.canServe(legacy))
        f.call { $0.consumeOutputFence(token) }; #expect(f.canServe(legacy))
        let g = Fixture(); _ = g.hide(); let next = g.attach(revision: nil), request = g.sent.last!
        g.call { $0.consumeOutputFence(request.outputFence!) }; #expect(!g.canServe(next))
        g.reply(hidden: false, restored: true); #expect(g.canServe(next))
    }
    @Test func fractionalClockDoesNotRenewWithoutANewRenderedReport() {
        let f = Fixture(); f.advance(0.123456); let a = f.hide()
        let count = f.sent.count; f.observe(); f.ready(a)
        #expect(f.sent.count == count)
    }
    @Test func hideFailureAndDeadlineDoNotLoopOnEachHeartbeat() {
        let f = Fixture(), a = f.attach(); f.ready(a); f.reply(hidden: false, restored: true)
        let count = f.sent.count; f.observe(sequence: 2); f.ready(a, sequence: 2)
        #expect(f.sent.count == count); #expect(f.mode == .native)
        let g = Fixture(), b = g.attach(); g.ready(b); g.advance(2)
        #expect(g.sent.last?.mode == .native); #expect(g.mode == .native)
    }
}
