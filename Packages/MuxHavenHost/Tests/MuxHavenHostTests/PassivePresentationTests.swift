import Dispatch
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(1)))
struct PassivePresentationTests {
    private func makeState(_ label: String) throws -> (DispatchQueue, HostedTerminal.State) {
        let queue = DispatchQueue(label: "MuxHaven.test.\(label)")
        let state = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            return try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp",
                title: label, harness: .shell), queue: queue, changes: changes)
        }
        return (queue, state)
    }

    @Test func resetCarriesTheGridCapturedWithItsBytes() async throws {
        let (queue, state) = try makeState("passive-grid-reset")
        defer { queue.sync { state.finish() } }
        let attachment = try queue.sync { try state.attachPassive() }
        var updates = attachment.updates.makeAsyncIterator()

        let initial = try #require(await updates.next())
        guard case .passive(.reset(sequence: 1, grid: let initialGrid, bytes: _)) = initial else {
            Issue.record("The first passive event must be a reset")
            return
        }
        #expect(initialGrid == (try TerminalGrid(columns: 80, rows: 24)))

        // Establish a previous frame so the resize is a genuine grid change, then queue
        // the resize and its reset on the terminal's own serial queue.
        queue.sync {
            state.dataReceived(slice: Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)[...])
            state.encode()
        }
        let delta = try #require(await updates.next())
        guard case .passive(.delta(let deltaSequence, _)) = delta else {
            Issue.record("Expected a passive delta before the resize")
            return
        }
        #expect(deltaSequence == 2)

        try queue.sync {
            try state.resize(columns: 40, rows: 12)
            state.encode()
        }
        let changed = try #require(await updates.next())
        guard case .passive(.reset(let sequence, let grid, let bytes)) = changed else {
            Issue.record("A grid change must produce a reset")
            return
        }
        #expect(sequence == 3)
        #expect(grid == (try TerminalGrid(columns: 40, rows: 12)))
        // The bytes must render into exactly the grid carried by the same event.
        let replica = ReplicaTerminal(columns: grid.columns, rows: grid.rows)
        replica.feed(bytes)
        expectConverged(state.screen, replica, historyLines: TerminalLimits.scrollbackLines)
    }

    @Test func aResetRetiresOnlyTheOptedInPassiveProducerBeforeBuffering() async throws {
        let (queue, state) = try makeState("passive-reset-cut")
        defer { queue.sync { state.finish() } }
        let (ends, ended) = AsyncStream<Void>.makeStream()
        let (synthetic, legacy) = try queue.sync {
            (try state.attachPassive(retireOnReset: true, onEnd: {
                ended.yield(())
                ended.finish()
            }), try state.attachPassive())
        }
        var syntheticUpdates = synthetic.updates.makeAsyncIterator()
        var legacyUpdates = legacy.updates.makeAsyncIterator()
        _ = try #require(await syntheticUpdates.next())
        _ = try #require(await legacyUpdates.next())

        queue.sync {
            state.encode(forceFullResync: true)
            #expect(state.attachments[synthetic.id] == nil)
            #expect(state.attachments[legacy.id] != nil)
        }
        var end = ends.makeAsyncIterator()
        _ = try #require(await end.next())
        #expect(await syntheticUpdates.next() == nil)
        guard case .passive(.reset(sequence: 2, grid: _, bytes: _)) = await legacyUpdates.next() else {
            Issue.record("The legacy passive observer must still get the replacement reset")
            return
        }
    }

    @Test func aDroppedPassiveFrameRetiresTheAttachmentWithoutReplayingIt() async throws {
        let (queue, state) = try makeState("passive-drop")
        defer { queue.sync { state.finish() } }
        let attachment = try queue.sync { try state.attachPassive() }
        var updates = attachment.updates.makeAsyncIterator()
        _ = try #require(await updates.next())

        // Both encodes run in one queue turn: the one-slot passive buffer holds the
        // first delta and reports the second as dropped. That is true detected loss,
        // so the producer retires this attachment instead of scheduling an unbounded
        // stream of replacement full resets.
        queue.sync {
            state.dataReceived(slice: Array("first ".utf8)[...])
            state.encode()
            state.dataReceived(slice: Array("second ".utf8)[...])
            state.encode()
        }
        let firstDelta = try #require(await updates.next())
        guard case .passive(.delta(let firstSequence, _)) = firstDelta else {
            Issue.record("Expected the queued passive delta")
            return
        }
        #expect(firstSequence == 2)

        // The loss is terminal for this attachment: its stream ends and no replacement
        // reset or replayed delta is delivered, so the gap is never hidden behind a
        // frame that looks contiguous with the one before it.
        let afterLoss = await updates.next()
        #expect(afterLoss == nil)
    }

    /// A stalled passive consumer does not trigger unbounded resets or block progress
    /// for local input. When the one-slot passive buffer cannot deliver, the producer
    /// retires only the affected remote attachment immediately on true loss rather than
    /// spinning on a full slot. Local/Unix buffers and #11 input scheduling are unchanged.
    @Test func stalledPassiveConsumerRetiresAttachmentInsteadOfUnboundedResets() async throws {
        let (queue, state) = try makeState("passive-stalled")
        defer { queue.sync { state.finish() } }
        let attachment = try queue.sync { try state.attachPassive() }
        var updates = attachment.updates.makeAsyncIterator()

        // Consume the initial reset so the consumer is "caught up", then stall it: the
        // test never reads again until both producer encodes below have run inside one
        // queue turn. The one-slot buffer holds the first delta and reports the second
        // as dropped — true detected loss.
        _ = try #require(await updates.next())
        let stalled = queue.sync { () -> (present: Bool, needsResync: Bool) in
            state.dataReceived(slice: Array("first ".utf8)[...])
            state.encode()
            state.dataReceived(slice: Array("second ".utf8)[...])
            state.encode()
            let current = state.attachments[attachment.id]
            return (current != nil, current?.needsResync ?? false)
        }

        // The bounded loss policy retires only this attachment. It must not leave the
        // attachment behind with a pending full-resync rebuild scheduled on the queue.
        #expect(!stalled.present)
        #expect(!stalled.needsResync)

        // The buffered delta may still drain, but the stream must end and must never
        // deliver a replacement reset as if it were contiguous with the last frame.
        let first = await updates.next()
        let second = await updates.next()
        #expect(second == nil)
        if let first, case .passive(.reset) = first {
            Issue.record("A retired attachment must not deliver a replacement reset")
        }

        // Local input still progresses: a fresh passive viewer receives its own reset,
        // proving the stalled consumer did not block the terminal queue.
        let attachment2 = try queue.sync { try state.attachPassive() }
        var updates2 = attachment2.updates.makeAsyncIterator()
        let fresh = try #require(await updates2.next())
        guard case .passive(.reset) = fresh else {
            Issue.record("A new passive viewer must receive a fresh reset")
            return
        }
    }
}
