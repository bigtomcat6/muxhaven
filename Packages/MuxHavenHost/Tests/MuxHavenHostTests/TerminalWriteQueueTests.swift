import Foundation
import SwiftTerm
import Testing
@testable import MuxHavenHost

struct TerminalWriteQueueTests {
    private final class Completions: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [TerminalWriteQueue.Outcome] = []
        func withLock<T>(_ body: (inout [TerminalWriteQueue.Outcome]) -> T) -> T { lock.withLock { body(&values) } }
    }
    private func next(_ writes: inout TerminalWriteQueue) throws -> TerminalWriteQueue.Write {
        let write = writes.next()
        return try #require(write)
    }

    @Test func repliesAndInputShareOneCompletionOrderedFIFO() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([27, 91, 49, 110], isReply: true) == true)
        let first = try next(&writes)
        #expect(writes.enqueue([65, 66], isReply: false) { value in completed.withLock { $0.append(value) } } == true)
        #expect(writes.enqueue([27, 91, 50, 110], isReply: true) == true)
        #expect(writes.next() == nil, "No second write before the first completion")
        #expect(completed.withLock { $0 } == [])
        writes.complete(first.id, succeeded: true)
        let second = try next(&writes)
        #expect(second.bytes == [65, 66])
        #expect(writes.next() == nil)
        writes.complete(second.id, succeeded: true)
        #expect(completed.withLock { $0 } == [.written])
        let third = try next(&writes)
        #expect(third.bytes == [27, 91, 50, 110])
        writes.complete(third.id, succeeded: true)
        #expect(writes.next() == nil)
    }

    @Test func replyBudgetIncludesInFlightBytesAndRejectsOverflow() throws {
        var writes = TerminalWriteQueue()
        #expect(writes.enqueue(Array(repeating: 65, count: 32_768), isReply: true) == true)
        let active = try next(&writes)
        #expect(writes.enqueue(Array(repeating: 66, count: 32_768), isReply: true) == true)
        #expect(writes.enqueue([67], isReply: true) == false)
        #expect(writes.next() == nil)
        writes.complete(active.id, succeeded: true)
        // Completing, not merely submitting, frees the budget.
        #expect(writes.enqueue(Array(repeating: 68, count: 32_768), isReply: true) == true)
        #expect(writes.enqueue([69], isReply: true) == false)
        let pending = try next(&writes)
        #expect(pending.bytes == Array(repeating: 66, count: 32_768) + Array(repeating: 68, count: 32_768))
    }

    @Test func failedWriteSettlesAllInputWithoutReplay() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([65], isReply: false) { value in completed.withLock { $0.append(value) } } == true)
        let active = try next(&writes)
        #expect(writes.enqueue([66], isReply: false) { value in completed.withLock { $0.append(value) } } == true)
        #expect(writes.enqueue([27, 91, 110], isReply: true) == true)
        writes.complete(active.id, succeeded: false)
        #expect(completed.withLock { $0 } == [.notRunning, .notRunning])
        #expect(writes.next() == nil)
        #expect(writes.enqueue([67], isReply: false) == false)
        writes.complete(active.id, succeeded: true)
        #expect(completed.withLock { $0 } == [.notRunning, .notRunning], "A late completion must not resume input twice")
    }

    @Test func terminalExitKeepsAcceptedWriteUntilItsRealCompletionAndRejectsQueuedInput() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([65], isReply: false) { value in completed.withLock { $0.append(value) } })
        let active = try next(&writes)
        #expect(writes.enqueue([66], isReply: false) { value in completed.withLock { $0.append(value) } })
        writes.finishAfterExit()
        #expect(completed.withLock { $0 } == [.notRunning], "Unsent input fails, but the accepted write still owns its completion")
        #expect(writes.next() == nil && !writes.enqueue([67], isReply: false))
        writes.complete(active.id, succeeded: true)
        #expect(completed.withLock { $0 } == [.notRunning, .written], "A successful kernel write must not become notRunning because exit arrived first")
        writes.complete(active.id, succeeded: false)
        #expect(completed.withLock { $0 } == [.notRunning, .written])
    }
    @Test func terminalExitStillReportsAnActuallyFailedAcceptedWrite() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([65], isReply: false) { value in completed.withLock { $0.append(value) } })
        let active = try next(&writes)
        writes.finishAfterExit()
        writes.complete(active.id, succeeded: false)
        #expect(completed.withLock { $0 } == [.notRunning])
        #expect(writes.next() == nil)
    }

    @Test func closedChannelAfterACompleteKernelWriteAcceptsOnlyThatWrite() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([65], isReply: false) { value in completed.withLock { $0.append(value) } })
        let active = try next(&writes)
        #expect(writes.enqueue([66], isReply: false) { value in completed.withLock { $0.append(value) } })
        let healthy = writes.complete(active.id, result: .failure(.writeFailed(code: 89, bytesWritten: 1)), expectedBytes: 1)
        #expect(!healthy, "A closed stream must not continue writing")
        #expect(completed.withLock { $0 } == [.written, .notRunning], "Only the fully written input succeeds; unsent work fails")
        #expect(!writes.enqueue([67], isReply: false) && writes.next() == nil)
    }
    @Test func partialKernelWriteStillFailsWithoutReplay() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([65,66], isReply: false) { value in completed.withLock { $0.append(value) } })
        let active = try next(&writes)
        let healthy = writes.complete(active.id, result: .failure(.writeFailed(code: 89, bytesWritten: 1)), expectedBytes: 2)
        #expect(!healthy)
        #expect(completed.withLock { $0 } == [.notRunning])
        #expect(writes.next() == nil && !writes.enqueue([67], isReply: false))
    }

    @Test func stoppingSettlesBlockedInputAndIgnoresLateCompletion() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([65], isReply: false) { value in completed.withLock { $0.append(value) } } == true)
        let active = try next(&writes)
        #expect(writes.enqueue([66], isReply: false) { value in completed.withLock { $0.append(value) } } == true)
        writes.stop()
        writes.stop()
        writes.complete(active.id, succeeded: true)
        #expect(completed.withLock { $0 } == [.notRunning, .notRunning])
        #expect(writes.next() == nil)
        #expect(writes.enqueue([27, 91, 110], isReply: true) == false)
    }

    @Test(arguments: [true, false])
    func naturalExitWaitsForTheOwnedWriteResult(succeeded: Bool) throws {
        var writes = TerminalWriteQueue()
        let activeCompleted = Completions(), pendingCompleted = Completions()
        #expect(writes.enqueue([10], isReply: false) { value in activeCompleted.withLock { $0.append(value) } } == true)
        let active = try next(&writes)
        #expect(writes.enqueue([65], isReply: false) { value in pendingCompleted.withLock { $0.append(value) } } == true)
        writes.stop(preservingActiveWrite: true)
        #expect(activeCompleted.withLock { $0 }.isEmpty, "Exit alone does not establish the transport's write result")
        #expect(pendingCompleted.withLock { $0 } == [.notRunning])
        #expect(writes.next() == nil)
        #expect(writes.enqueue([66], isReply: false) == false)
        writes.complete(active.id, succeeded: succeeded)
        writes.complete(active.id, succeeded: !succeeded)
        #expect(activeCompleted.withLock { $0 } == [succeeded ? .written : .notRunning])
    }

    @Test func explicitCleanupStillCancelsAWriteRetainedAcrossExit() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        #expect(writes.enqueue([10], isReply: false) { value in completed.withLock { $0.append(value) } } == true)
        let active = try next(&writes)
        writes.stop(preservingActiveWrite: true)
        writes.stop()
        writes.complete(active.id, succeeded: true)
        #expect(completed.withLock { $0 } == [.notRunning])
    }

    @Test func contextPublicationCancelsOnlyPendingInputAndKeepsRepliesInOrder() throws {
        var writes = TerminalWriteQueue()
        let completed = Completions()
        let epoch = UUID()
        #expect(writes.enqueue([1], isReply: true) { value in completed.withLock { $0.append(value) } })
        let active = try next(&writes)
        #expect(writes.enqueue([2], isReply: true, epoch: epoch) == true)
        #expect(writes.enqueue([65], isReply: false, epoch: epoch) { value in completed.withLock { $0.append(value) } })
        #expect(writes.enqueue([3], isReply: true) == true)

        writes.cancelPendingUserInput()
        #expect(completed.withLock { $0 } == [.contextPublication])
        #expect(writes.next() == nil)
        writes.complete(active.id, succeeded: true)
        #expect(completed.withLock { $0 } == [.contextPublication, .written])
        let epochReply = try next(&writes)
        #expect(epochReply.bytes == [2] && epochReply.epoch == epoch)
        writes.complete(epochReply.id, succeeded: true)
        #expect(try next(&writes).bytes == [3])
    }
}
