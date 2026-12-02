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

    @Test func aDroppedPassiveFrameIsReplacedByAResetNotAContiguousDelta() async throws {
        let (queue, state) = try makeState("passive-drop")
        defer { queue.sync { state.finish() } }
        let attachment = try queue.sync { try state.attachPassive() }
        var updates = attachment.updates.makeAsyncIterator()
        _ = try #require(await updates.next())

        // Leave the first delta queued and produce a second one. The one-slot passive
        // buffer reports the newer event as dropped; the producer must advance the
        // sequence and schedule a complete reset instead of replaying the delta.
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

        // Any queued producer retry or this explicit encode must deliver a reset. The
        // consumer could not have seen the dropped delta, and no later delta may look
        // contiguous with the frame before it.
        queue.sync { state.encode() }
        let replacement = try #require(await updates.next())
        guard case .passive(.reset(let sequence, let grid, let bytes)) = replacement else {
            Issue.record("A dropped passive frame must be replaced by a reset")
            return
        }
        #expect(sequence > firstSequence + 1)
        #expect(grid == (try TerminalGrid(columns: 80, rows: 24)))
        let replica = ReplicaTerminal(columns: grid.columns, rows: grid.rows)
        replica.feed(bytes)
        expectConverged(state.screen, replica, historyLines: TerminalLimits.scrollbackLines)
    }
}
