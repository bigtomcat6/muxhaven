import Dispatch
import Foundation
import MuxHavenCore
import Synchronization
import Testing
@testable import MuxHavenHost

struct OpenCodeTabCommandTests {
    private final class Storage: Sendable {
        struct Value: Sendable {
            var context: OpenCodeTabCommandCoordinator.Context
            var now = ContinuousClock.now
            var sent: [OpenCodeBridgeControlMessage] = []
            var outcomes: [UUID: OpenCodeTabError] = [:]
            var confirmed: Set<UUID> = []
        }
        let value: Mutex<Value>
        init(_ context: OpenCodeTabCommandCoordinator.Context) { value = Mutex(Value(context: context)) }
    }
    private final class Fixture: Sendable {
        let queue = DispatchQueue(label: "tab-command-test")
        let storage: Storage
        let coordinator = Mutex<OpenCodeTabCommandCoordinator?>(nil)
        let bridge = UUID(), peer = UUID()
        init() {
            let tabs = OpenCodeNativeTabsSnapshot(layoutGeneration: 1, enabled: true, route: .session(.init("ses-a")),
                tabs: ["ses-a", "ses-b", "ses-c"].map { .init(sessionID: .init($0), title: $0, active: $0 == "ses-a", busy: false, attention: false) }, canCreate: true, canReopen: true, complete: true)
            let attention = OpenCodeAttentionState(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true,
                targets: [.init(key: .init(bridgeID: bridge, kind: .form, requestID: "f", sessionID: .init("ses-child")), rootSessionID: .init("ses-b"), firstObservedAt: Date(), admissionOrder: 1)])
            storage = Storage(.init(tabs: .init(bridgeID: bridge, reportSequence: 1, snapshot: tabs, controlsAvailable: true, presentation: .native), attention: attention, peer: peer, authorized: true))
            let storage = storage
            coordinator.withLock { $0 = .init(queue: queue, now: { storage.value.withLock { $0.now } },
                current: { storage.value.withLock { $0.context } },
                send: { message, _ in storage.value.withLock { $0.sent.append(message) } }, deadline: { _, _ in }) }
        }
        func begin(_ operation: OpenCodeTabOperation, generation: UInt64 = 1) -> UUID {
            let command = OpenCodeTabCommand(id: UUID(), bridgeID: bridge, layoutGeneration: generation, sequence: 999, operation: operation)
            let storage = storage
            queue.sync { coordinator.withLock { $0!.begin(command) { result in
                storage.value.withLock {
                    switch result { case .success: $0.confirmed.insert(command.id); case .failure(let error): $0.outcomes[command.id] = error }
                }
            } } }
            return command.id
        }
        var sent: [OpenCodeBridgeControlMessage] { storage.value.withLock { $0.sent } }
        var last: OpenCodeTabCommand { sent.compactMap { if case .command(let command) = $0 { command } else { nil } }.last! }
        func outcome(_ id: UUID) -> OpenCodeTabError? { storage.value.withLock { $0.outcomes[id] } }
        func confirmed(_ id: UUID) -> Bool { storage.value.withLock { $0.confirmed.contains(id) } }
        func acknowledge(_ command: OpenCodeTabCommand, peer: UUID? = nil, observed: UInt64? = 2) {
            let receipt = OpenCodeTabReceipt(commandID: command.id, bridgeID: command.bridgeID, sequence: command.sequence,
                disposition: .confirmed, observedReportSequence: observed)
            queue.sync { coordinator.withLock { $0!.receive(receipt, from: peer ?? self.peer) } }
        }
        func observe(route: OpenCodeNativeRoute, order: [String] = ["ses-a", "ses-b", "ses-c"], sequence: UInt64 = 2,
                     generation: UInt64 = 2, complete: Bool = true) {
            var tabs = storage.value.withLock { $0.context.tabs!.snapshot }; tabs.route = route
            tabs.tabs = order.map { id in .init(sessionID: .init(id), title: id,
                active: route == .session(.init(id)) || (id == "ses-b" && route == .session(.init("ses-child"))), busy: false, attention: false) }
            tabs.layoutGeneration = generation
            tabs.complete = complete
            storage.value.withLock { $0.context.tabs?.snapshot = tabs; $0.context.tabs?.reportSequence = sequence; $0.context.tabs?.controlsAvailable = complete }
            var report = OpenCodeBridgeSnapshot(bridgeID: bridge, sequence: sequence, selectionGeneration: 2,
                selectedSessionID: nil, rootSessionID: nil, activity: .idle, complete: true, sessions: [], sdk: "v2", revision: 3)
            report.nativeTabs = tabs
            queue.sync { coordinator.withLock { $0!.reportUpdated(report) } }
        }
        func expire(after duration: Duration) {
            let instant = storage.value.withLock { $0.now += duration; return $0.now }
            queue.sync { coordinator.withLock { $0!.expire(at: instant) } }
        }
        func invalidate() { queue.sync { coordinator.withLock { $0!.invalidate() } } }
    }
    @Test func receiptWaitsForMatchingAcceptedObservationAndHostChoosesSequence() {
        let f = Fixture(), id = f.begin(.select(.init("ses-b")))
        #expect(f.last.sequence == 1)
        f.acknowledge(f.last)
        #expect(!f.confirmed(id))
        f.observe(route: .session(.init("ses-b")))
        #expect(f.confirmed(id))
    }
    @Test func wrongPeerSequenceAndMissingBarrierCannotConfirm() {
        let f = Fixture(), id = f.begin(.select(.init("ses-b")))
        let command = f.last
        f.observe(route: .session(.init("ses-b")))
        f.acknowledge(command, peer: UUID())
        var wrong = command; wrong.sequence += 1; f.acknowledge(wrong)
        f.acknowledge(command, observed: nil)
        #expect(!f.confirmed(id)); f.expire(after: .seconds(2)); #expect(f.outcome(id) == .unconfirmed)
        #expect(f.sent.filter { if case .command = $0 { true } else { false } }.count == 1)
    }
    @Test func staleLayoutAndReadOnlyNeverDispatch() {
        let f = Fixture(), stale = f.begin(.select(.init("ses-b")), generation: 0)
        #expect(f.outcome(stale) == .staleTarget); #expect(f.sent.isEmpty)
        f.storage.value.withLock { $0.context.authorized = false }
        let denied = f.begin(.new); #expect(f.outcome(denied) == .readOnly); #expect(f.sent.isEmpty)
    }
    @Test func replacementCancelsPreviousAndLateReceiptCannotCompleteIt() {
        let f = Fixture(), first = f.begin(.select(.init("ses-b"))), old = f.last
        let second = f.begin(.select(.init("ses-c"))), next = f.last
        #expect(f.outcome(first) == .cancelled); #expect(next.sequence == 2)
        f.acknowledge(old); #expect(!f.confirmed(first))
        f.observe(route: .session(.init("ses-c"))); f.acknowledge(next)
        #expect(f.confirmed(second))
    }
    @Test func attentionAllowsRootThenExactChildButUnrelatedDepartureCancels() {
        let f = Fixture(), target = f.storage.value.withLock { $0.context.attention!.targets[0] }
        let id = f.begin(.focusAttention(.init(bridgeID: f.bridge, scopeGeneration: 1, key: target.key))), command = f.last
        f.observe(route: .session(.init("ses-b")), sequence: 2); f.acknowledge(command, observed: 3)
        #expect(f.outcome(id) == nil); #expect(!f.confirmed(id))
        f.observe(route: .session(.init("ses-child")), sequence: 3); #expect(f.confirmed(id))
        let g = Fixture(), other = g.begin(.select(.init("ses-b")))
        g.observe(route: .session(.init("ses-c"))); #expect(g.outcome(other) == .cancelled)
    }
    @Test func reorderCloseAndReopenRequireTheirActualMembership() {
        let f = Fixture(), id = f.begin(.move(sessionID: .init("ses-a"), before: nil)), command = f.last
        f.acknowledge(command); #expect(!f.confirmed(id))
        f.observe(route: .session(.init("ses-a")), order: ["ses-b", "ses-c", "ses-a"]); #expect(f.confirmed(id))
        let g = Fixture(), close = g.begin(.close(.init("ses-b"))), closing = g.last
        g.observe(route: .session(.init("ses-a")), order: ["ses-a", "ses-c"]); g.acknowledge(closing); #expect(g.confirmed(close))
    }
    @Test func closingWaitsForScopeHydrationWithoutConfirmingIncompleteObservation() {
        let f = Fixture(), id = f.begin(.close(.init("ses-b"))), command = f.last
        f.observe(route: .session(.init("ses-a")), order: ["ses-a", "ses-c"], complete: false)
        #expect(f.outcome(id) == nil)
        f.acknowledge(command, observed: 3)
        #expect(!f.confirmed(id))
        f.observe(route: .session(.init("ses-a")), order: ["ses-a", "ses-c"], sequence: 3)
        #expect(f.confirmed(id))
    }
    @Test func incompleteScopeStillTimesOutAndNeverReplaysTheCommand() {
        let f = Fixture(), id = f.begin(.close(.init("ses-b")))
        f.observe(route: .session(.init("ses-a")), order: ["ses-a", "ses-c"], complete: false)
        #expect(f.outcome(id) == nil)
        f.expire(after: .seconds(2))
        #expect(f.outcome(id) == .unconfirmed)
        #expect(f.sent.filter { if case .command = $0 { true } else { false } }.count == 1)
    }
    @Test func activeCloseAllowsNextTabRouteBeforeMembershipCommitButNeedsReceiptAndMembership() {
        let f = Fixture()
        f.observe(route: .session(.init("ses-b")), order: ["ses-c", "ses-a", "ses-b"], sequence: 1, generation: 4)
        let id = f.begin(.close(.init("ses-b")), generation: 4), command = f.last
        // OpenCode 2.2.5 selects the next tab before the asynchronous tab-list write lands.
        // The first layout generation is arbitrary, not necessarily one greater.
        f.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-a", "ses-b"], sequence: 2, generation: 7)
        #expect(f.outcome(id) == nil)
        #expect(!f.confirmed(id))
        #expect(!f.sent.contains { if case .cancel = $0 { true } else { false } })
        f.acknowledge(command, observed: 3)
        #expect(!f.confirmed(id))
        f.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-a"], sequence: 3, generation: 11)
        #expect(f.confirmed(id))
    }
    @Test func activeCloseCancelsWhenFirstCommittedSnapshotShowsWrongSuccessor() {
        let f = Fixture()
        f.observe(route: .session(.init("ses-b")), order: ["ses-c", "ses-a", "ses-b"], sequence: 1, generation: 4)
        let id = f.begin(.close(.init("ses-b")), generation: 4), command = f.last
        f.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-a", "ses-b"], sequence: 2, generation: 7)
        f.acknowledge(command, observed: 3)
        #expect(f.outcome(id) == nil)
        #expect(!f.confirmed(id))

        f.observe(route: .session(.init("ses-c")), order: ["ses-c", "ses-a"], sequence: 3, generation: 11)
        #expect(!f.confirmed(id))
        #expect(f.outcome(id) == .cancelled)
        #expect(f.sent.filter { if case .cancel = $0 { true } else { false } }.count == 1)
    }
    @Test func activeCloseLocksFirstInterimSuccessorAndItsLayout() {
        let f = Fixture()
        f.observe(route: .session(.init("ses-b")), order: ["ses-c", "ses-a", "ses-b"], sequence: 1, generation: 4)
        let id = f.begin(.close(.init("ses-b")), generation: 4)
        f.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-a", "ses-b"], sequence: 2, generation: 7)
        #expect(f.outcome(id) == nil)
        // A second selection while membership is uncommitted must not be accepted.
        f.observe(route: .session(.init("ses-c")), order: ["ses-c", "ses-a", "ses-b"], sequence: 3, generation: 8)
        #expect(f.outcome(id) == .cancelled)
        #expect(f.sent.filter { if case .cancel = $0 { true } else { false } }.count == 1)

        let g = Fixture()
        g.observe(route: .session(.init("ses-b")), order: ["ses-c", "ses-a", "ses-b"], sequence: 1, generation: 4)
        let changed = g.begin(.close(.init("ses-b")), generation: 4)
        g.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-a", "ses-b"], sequence: 2, generation: 7)
        #expect(g.outcome(changed) == nil)
        // The locked interim frame cannot change its layout generation either.
        g.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-a", "ses-b"], sequence: 3, generation: 9)
        #expect(g.outcome(changed) == .cancelled)
        #expect(g.sent.filter { if case .cancel = $0 { true } else { false } }.count == 1)
    }
    @Test func activeCloseRejectsForeignRouteOrMembershipAndIncompleteObservation() {
        let f = Fixture()
        f.observe(route: .session(.init("ses-b")), order: ["ses-c", "ses-a", "ses-b"], sequence: 1)
        let id = f.begin(.close(.init("ses-b")), generation: 2)
        f.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-a", "ses-b"], sequence: 2, complete: false)
        #expect(f.outcome(id) == nil)
        #expect(!f.sent.contains { if case .cancel = $0 { true } else { false } })
        f.observe(route: .session(.init("ses-foreign")), order: ["ses-c", "ses-a", "ses-b"], sequence: 3)
        #expect(f.outcome(id) == .cancelled)

        let g = Fixture()
        g.observe(route: .session(.init("ses-b")), order: ["ses-c", "ses-a", "ses-b"], sequence: 1)
        let unrelated = g.begin(.close(.init("ses-b")), generation: 2)
        g.observe(route: .session(.init("ses-a")), order: ["ses-c", "ses-b"], sequence: 2)
        #expect(g.outcome(unrelated) == .cancelled)

        let h = Fixture()
        h.observe(route: .session(.init("ses-b")), order: ["ses-c", "ses-a", "ses-b"], sequence: 1)
        let inactive = h.begin(.close(.init("ses-a")), generation: 2)
        h.observe(route: .session(.init("ses-c")), order: ["ses-c", "ses-a", "ses-b"], sequence: 2)
        #expect(h.outcome(inactive) == .cancelled)
    }
    @Test(arguments: [false, true]) func closeLastAllowsNativeHomeBeforeMembershipCommitButNeedsBothForConfirmation(child: Bool) {
        let f = Fixture()
        f.observe(route: .session(.init(child ? "ses-child" : "ses-b")), order: ["ses-b"], sequence: 2)
        let id = f.begin(.close(.init("ses-b")), generation: 2), command = f.last
        f.observe(route: .home, order: ["ses-b"], sequence: 3)
        #expect(f.outcome(id) == nil)
        #expect(!f.confirmed(id))
        f.observe(route: .home, order: [], sequence: 4)
        f.acknowledge(command, observed: 4)
        #expect(f.confirmed(id))
    }
    @Test func alreadyCancelledCallerDoesNotAdmitACommandOrEndItsTerminal() async throws {
        let terminal = try HostedTerminal(spec: .init(executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp", title: "fixture", harness: .shell))
        defer { try? terminal.terminate() }
        let attachment = terminal.attach()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await terminal.performTabOperation(attachmentID: attachment.id, bridgeID: UUID(), layoutGeneration: 1, operation: .new)
        }
        do { try await task.value; Issue.record("A cancelled caller must fail") }
        catch { #expect(error as? OpenCodeTabError == .cancelled) }
        #expect(terminal.snapshot().process.isLive)
        terminal.detach(attachment.id)
    }
    @Test func lossAndExactDeadlineCancelWithoutReplay() {
        let f = Fixture(), id = f.begin(.new), command = f.last
        f.expire(after: .milliseconds(1999)); #expect(f.outcome(id) == nil)
        f.expire(after: .milliseconds(1)); #expect(f.outcome(id) == .unconfirmed)
        f.acknowledge(command); #expect(!f.confirmed(id))
        let g = Fixture(), other = g.begin(.new); g.invalidate(); #expect(g.outcome(other) == .cancelled)
    }
}
