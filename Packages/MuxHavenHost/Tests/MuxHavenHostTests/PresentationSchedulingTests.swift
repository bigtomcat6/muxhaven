import Dispatch
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(1)))
struct PresentationSchedulingTests {
    @Test func idleOutputHasNoBatchingDelay() {
        var cadence = PresentationCadence()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        #expect(cadence.deadline(at: start) == start)
        cadence.beganEncoding(at: start)
        let afterIdle = start + .milliseconds(100)
        #expect(cadence.deadline(at: afterIdle) == afterIdle)
    }

    @Test func sustainedOutputKeepsItsDeadlineAndRespectsThe120HzBudget() {
        var cadence = PresentationCadence()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        cadence.beganEncoding(at: start)
        let next = start + .nanoseconds(8_333_334)
        // Frequent output cannot postpone the pending frame or create an unbounded burst.
        for offset in 0..<9 {
            #expect(cadence.deadline(at: start + .milliseconds(offset)) == next)
        }
        #expect(cadence.deadline(at: next) == next)
    }

    @Test func encodingWorkDoesNotAddAnotherFrameInterval() {
        var cadence = PresentationCadence()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        cadence.beganEncoding(at: start)
        let afterEncoding = start + .milliseconds(4)
        #expect(cadence.deadline(at: afterEncoding) == start + .nanoseconds(8_333_334))
    }

    @Test func aLateQueueWakeDoesNotCatchUpWithBackToBackEncodes() {
        var cadence = PresentationCadence()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        cadence.beganEncoding(at: start)
        let late = start + .milliseconds(40)
        #expect(cadence.deadline(at: late) == late)
        cadence.beganEncoding(at: late)
        #expect(cadence.deadline(at: late) == late + .nanoseconds(8_333_334))
    }

    @Test func firstOutputIsPublishedOnTheNextQueueTurnAndCoalescesPendingWrites() async throws {
        let queue = DispatchQueue(label: "MuxHaven.test.first-presentation")
        let state = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            return try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp",
                title: "Presentation", harness: .shell), queue: queue, changes: changes)
        }
        defer { queue.sync { state.finish() } }
        let attachment = queue.sync { state.attach() }
        var updates = attachment.updates.makeAsyncIterator()
        let initial = try #require(await updates.next())
        let replica = ReplicaTerminal(columns: 80, rows: 24)
        if case .bytes(let bytes) = initial { replica.feed(bytes) }

        // Detach on the next queue turn. A prompt first encode must precede this marker;
        // a producer-side debounce leaves the changed screen unpublished when it detaches.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                for text in ["first ", "second ", "final"] {
                    state.dataReceived(slice: Array(text.utf8)[...])
                }
                if var pending = state.attachments[attachment.id]?.encoder {
                    #expect(!pending.update(from: state.screen).isEmpty,
                            "The encode must wait until this queue turn yields")
                } else {
                    Issue.record("The attachment disappeared before the queue yielded")
                }
                queue.async {
                    state.detach(attachment.id)
                    done.resume()
                }
            }
        }
        var frames = 0
        while let update = await updates.next() {
            if case .bytes(let bytes) = update {
                frames += 1
                replica.feed(bytes)
            }
        }
        #expect(frames == 1)
        #expect(replica.terminal.contentSnapshot(region: .viewport).rows.first?.text == "first second final")
    }

    @Test func sequentialOutputUsesTheProductionEncodeBudget() async throws {
        let queue = DispatchQueue(label: "MuxHaven.test.presentation-budget")
        let state = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            return try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp",
                title: "Presentation budget", harness: .shell), queue: queue, changes: changes)
        }
        defer { queue.sync { state.finish() } }
        let attachment = queue.sync { state.attach() }
        var updates = attachment.updates.makeAsyncIterator()
        _ = try #require(await updates.next())

        let start = DispatchTime.now().uptimeNanoseconds
        for index in 0..<6 {
            queue.sync { state.dataReceived(slice: Array("\(index) ".utf8)[...]) }
            var received = false
            while let update = await updates.next() {
                if case .bytes = update { received = true; break }
            }
            try #require(received)
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        // A lower bound enforces throttling, not machine speed. A busy runner may be slower.
        #expect(elapsed >= 5 * 8_333_334,
                "Six separate encodes must span at least five budget intervals")
        queue.sync { state.detach(attachment.id) }
    }
}
