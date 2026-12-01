#if canImport(Darwin)
import Dispatch
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

/// Focused evidence for the Host-owned generation reader's result authority.
/// Nothing here launches a provider process; the bridge snapshot is synthetic.
struct OpenCodeGenerationOwnershipTests {
    private let launch = UUID(uuidString: "00000000-0000-0000-0000-0000000000B9")!
    private let date = Date(timeIntervalSince1970: 5000)

    private func snapshot(bridgeID: UUID, sequence: UInt64 = 1, root: String = "ses-a",
                          activity: AgentStatus = .working, complete: Bool = true,
                          turnID: String? = nil,
                          outcome: OpenCodeBridgeSnapshot.Outcome? = nil) -> OpenCodeBridgeSnapshot {
        var report = OpenCodeBridgeSnapshot(
            bridgeID: bridgeID, sequence: sequence, selectionGeneration: 1,
            selectedSessionID: root, rootSessionID: root, activity: activity, complete: complete,
            sessions: [.init(id: root)], outcome: outcome, sdk: "v2", revision: 2
        )
        report.turnID = turnID
        report.providerVersion = "2.2.5"
        return report
    }

    private func router(_ queue: DispatchQueue) -> TerminalStatusRouter {
        TerminalStatusRouter(queue: queue, session: .shared,
                             monitorSignals: { _ in AsyncStream { $0.finish() } }, onChange: {})
    }

    private func start(_ router: TerminalStatusRouter, at date: Date) {
        var context = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
        context.profile = .v2_1_4
        context.reportedVersion = "2.2.5"
        context.bridgeID = launch
        router.receive(.openCodeStartV2(context: context), at: date)
    }

    /// Only the exact turn this reader claimed is a duplicate of the Host
    /// observer's evidence. An ordinary reporter's different turn is untouched.
    @Test func suppressionIsExactToTheClaimedTurn() {
        let publications = OpenCodeExecutionPublications()
        let terminal = TerminalSessionID()
        let service = OpenCodeServiceLaunch(terminalID: terminal, bridgeID: launch)
        publications.bind(service, root: "ses-a")
        publications.protect(service, start: "v2:execution:evt_start")

        #expect(publications.suppress(service, report: snapshot(bridgeID: launch,
            turnID: "v2:execution:evt_start")))
        #expect(!publications.suppress(service, report: snapshot(bridgeID: launch,
            turnID: "v2:execution:evt_other")))
        #expect(!publications.suppress(service, report: snapshot(bridgeID: launch, turnID: nil,
            outcome: .init(status: .completed, id: "v2:event:evt_other"))))
        // A gap releases the claim: the ordinary reporter already published and
        // the reader no longer owns that turn.
        publications.release(service, start: "v2:execution:evt_start")
        #expect(!publications.suppress(service, report: snapshot(bridgeID: launch,
            turnID: "v2:execution:evt_start")))

        // A wrong root is outside this launch's ownership regardless of claim.
        let other = OpenCodeServiceLaunch(terminalID: terminal, bridgeID: UUID())
        publications.bind(other, root: "ses-a")
        publications.protect(other, start: "v2:execution:evt_start")
        #expect(!publications.suppress(other, report: snapshot(bridgeID: launch,
            root: "ses-wrong", turnID: "v2:execution:evt_start")))
    }

    /// A fresh authoritative completion keeps the existing attention policy: one
    /// completion transition, one result, and a replay is silent.
    @Test func freshObservedCompletionProducesOneAttentionTransition() throws {
        let queue = DispatchQueue(label: "fresh-observed-completion")
        try queue.sync {
            let router = self.router(queue)
            defer { router.terminalEnded() }
            start(router, at: date)
            router.receive(try JSONEncoder().encode(
                snapshot(bridgeID: launch, activity: .working, turnID: "v2:execution:evt_start")
            ), from: .openCodePlugin, at: date)
            let before = try #require(router.activity)

            let result = AgentTurnResult(status: .completed, session: HarnessSessionID("ses-a"),
                                         outcome: "v2:event:evt_end", finishedAt: date.addingTimeInterval(2),
                                         duration: .seconds(2))
            #expect(router.publishObservedResult(.init(id: "v2:execution:evt_start", result: result), bridgeID: launch))
            let observed = try #require(router.activity)
            #expect(observed.status.agent == .completed)
            #expect(observed.status.lastTurnResult == result)
            #expect(observed.status.lastTurnDuration == .seconds(2))
            #expect(AttentionTransition.between(before, observed, session: TerminalSessionID())
                .filter { $0.kind == .completed }.count == 1)

            // The same exact identity delivered again is history, not a new completion.
            #expect(router.publishObservedResult(.init(id: "v2:execution:evt_start", result: result), bridgeID: launch))
            let replay = try #require(router.activity)
            #expect(replay.status.lastTurnResult == result)
            #expect(AttentionTransition.between(observed, replay, session: TerminalSessionID()).isEmpty)
        }
    }

    /// Reporter-first: an ordinary TUI reporter already published the exact
    /// result identity. The Host observer's later delivery must not duplicate
    /// the result or raise a second completion notification.
    @Test func ordinaryReporterFirstIsNotDuplicatedByTheObserver() throws {
        let queue = DispatchQueue(label: "reporter-first")
        try queue.sync {
            let router = self.router(queue)
            defer { router.terminalEnded() }
            start(router, at: date)
            router.receive(try JSONEncoder().encode(
                snapshot(bridgeID: launch, activity: .working, turnID: "v2:execution:evt_start")
            ), from: .openCodePlugin, at: date)
            let before = try #require(router.activity)
            router.receive(try JSONEncoder().encode(
                snapshot(bridgeID: launch, sequence: 2, activity: .idle, turnID: "v2:execution:evt_start",
                         outcome: .init(status: .completed, id: "v2:event:evt_end"))
            ), from: .openCodePlugin, at: date.addingTimeInterval(2))
            let published = try #require(router.activity)
            #expect(published.status.lastTurnResult?.outcome == "v2:event:evt_end")
            #expect(AttentionTransition.between(before, published, session: TerminalSessionID())
                .filter { $0.kind == .completed }.count == 1)

            let exact = AgentTurnResult(status: .completed, session: HarnessSessionID("ses-a"),
                                        outcome: "v2:event:evt_end", finishedAt: date.addingTimeInterval(2),
                                        duration: .seconds(2))
            #expect(router.publishObservedResult(.init(id: "v2:execution:evt_start", result: exact), bridgeID: launch))
            let after = try #require(router.activity)
            #expect(after.status.lastTurnResult == published.status.lastTurnResult)
            #expect(AttentionTransition.between(published, after, session: TerminalSessionID()).isEmpty)
        }
    }

    @Test func lateTurnAIsHistoryWhileTurnBWorks() throws {
        let queue = DispatchQueue(label: "late-turn-a")
        try queue.sync {
            let router = self.router(queue)
            defer { router.terminalEnded() }
            start(router, at: date)
            for (sequence, id) in [(1, "evt_a"), (2, "evt_b")] {
                router.receive(try JSONEncoder().encode(snapshot(bridgeID: launch,
                    sequence: UInt64(sequence), turnID: "v2:execution:\(id)")), from: .openCodePlugin, at: date)
            }
            let before = try #require(router.activity)
            let result = AgentTurnResult(status: .completed, session: HarnessSessionID("ses-a"),
                outcome: "v2:event:evt_a_end", finishedAt: date, duration: .seconds(1))
            #expect(router.publishObservedResult(.init(id: "v2:execution:evt_a", result: result), bridgeID: launch))
            let after = try #require(router.activity)
            #expect(after.status.agent == .working)
            #expect(after.status.lastTurnResult == result)
            #expect(AttentionTransition.between(before, after, session: TerminalSessionID()).isEmpty)
        }
    }

    @Test func stagedOrdinaryOutcomePublishesOnceOnlyToTheVerifiedReplacement() throws {
        let queue = DispatchQueue(label: "staged-ordinary-outcome")
        let publications = OpenCodeExecutionPublications()
        let source = OpenCodeServiceLaunch(terminalID: TerminalSessionID(), bridgeID: launch)
        let replacement = OpenCodeServiceLaunch(terminalID: TerminalSessionID(), bridgeID: launch)
        let operation = UUID(), id = "v2:execution:evt_ordinary"
        publications.bind(source, root: "ses-a")
        publications.stage(operation, source: source, replacement: replacement.terminalID, root: "ses-a")
        let original = router(queue), target = router(queue)
        defer { queue.sync { original.terminalEnded(); target.terminalEnded() } }
        try queue.sync {
            for (router, owner) in [(original, source), (target, replacement)] {
                start(router, at: date)
                router.suppressBridgeResult = { publications.suppress(owner, report: $0, turn: $1, announcesOutcome: $2) }
                router.receive(try JSONEncoder().encode(snapshot(bridgeID: launch, turnID: id)),
                               from: .openCodePlugin, at: date)
                router.receive(try JSONEncoder().encode(snapshot(bridgeID: launch, sequence: 2,
                    activity: .idle, turnID: id, outcome: .init(status: .completed, id: "v2:event:evt_ordinary_end"))),
                               from: .openCodePlugin, at: date.addingTimeInterval(1))
                #expect(router.activity?.status.lastTurnResult == nil)
            }
        }
        publications.bind(replacement, root: "ses-a")
        publications.install(replacement.terminalID) { launch, turn in
            queue.sync { target.publishObservedResult(turn, bridgeID: launch.bridgeID) }
        }
        let before = try #require(queue.sync { target.activity })
        publications.finish(operation, target: replacement)
        let after = try #require(queue.sync { target.activity })
        #expect(after.status.lastTurnResult?.outcome == "v2:event:evt_ordinary_end")
        #expect(AttentionTransition.between(before, after, session: replacement.terminalID).filter { $0.kind == .completed }.count == 1)
        publications.finish(operation, target: replacement)
        #expect(queue.sync { target.activity } == after)
        #expect(queue.sync { original.activity?.status.lastTurnResult } == nil)
    }

    /// Carried history is silent: adoption seeds the identity and the attention
    /// floor, and a replay of that exact result raises nothing.
    @Test func carriedHistoryIsSilent() throws {
        let queue = DispatchQueue(label: "carried-history")
        try queue.sync {
            let source = self.router(queue)
            defer { source.terminalEnded() }
            start(source, at: date)
            source.receive(try JSONEncoder().encode(
                snapshot(bridgeID: launch, activity: .working, turnID: "v2:execution:evt_carried")
            ), from: .openCodePlugin, at: date)
            source.receive(try JSONEncoder().encode(
                snapshot(bridgeID: launch, sequence: 2, activity: .idle,
                         turnID: "v2:execution:evt_carried",
                         outcome: .init(status: .completed, id: "v2:event:evt_carried"))
            ), from: .openCodePlugin, at: date.addingTimeInterval(2))
            let history = source.surfaceHistory()
            let carried = try #require(history.lastTurnResult)

            let target = self.router(queue)
            defer { target.terminalEnded() }
            start(target, at: date)
            target.receive(try JSONEncoder().encode(
                snapshot(bridgeID: launch, activity: .idle)
            ), from: .openCodePlugin, at: date)
            let before = try #require(target.activity)
            #expect(target.adoptSurfaceHistory(history))
            let adopted = try #require(target.activity)
            #expect(adopted.status.lastTurnResult == carried)
            #expect(AttentionTransition.between(before, adopted, session: TerminalSessionID()).isEmpty)

            #expect(target.publishObservedResult(.init(id: "v2:execution:evt_carried", result: carried), bridgeID: launch))
            let after = try #require(target.activity)
            #expect(after.status.lastTurnResult == carried)
            #expect(AttentionTransition.between(adopted, after, session: TerminalSessionID()).isEmpty)
        }
    }
}
#endif
