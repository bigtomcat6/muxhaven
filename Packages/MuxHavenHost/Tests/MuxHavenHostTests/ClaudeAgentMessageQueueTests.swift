import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

struct ClaudeAgentMessageQueueTests {
    private let terminal = TerminalSessionID()
    private let session = HarnessSessionID("00000000-0000-4000-8000-000000000001")
    private let successor = HarnessSessionID("00000000-0000-4000-8000-000000000002")

    private func stop(_ session: HarnessSessionID, promptID: String? = nil,
                      active: Bool? = false) -> ClaudeManagedEvent {
        ClaudeManagedEvent(session: session, transcriptPath: nil,
                           payload: .stop(promptID: promptID, hasBackgroundWork: false),
                           stopHookActive: active)
    }

    private func dequeue(_ queue: inout ClaudeAgentMessageQueue, _ event: ClaudeManagedEvent,
                         target: TerminalSessionID? = nil,
                         live: Bool = true, permission: Bool = false,
                         orchestrationMain: Bool = false) -> String? {
        queue.dequeue(for: event, terminal: target ?? terminal,
                      isLiveLaunch: live, hasPendingRequest: permission,
                      isOrchestrationMain: orchestrationMain)
    }

    @Test func queuedMessagesDeliverInOrderAndAreRemovedBeforeReturning() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let first = queue.append("first", session: session)
        let second = queue.append("second", session: session)
        #expect(first && second)
        #expect(queue.count == 2)

        #expect(dequeue(&queue, stop(session, promptID: "prompt-1")) == "first")
        #expect(queue.count == 1)
        #expect(dequeue(&queue, stop(session, promptID: "prompt-2")) == "second")
        #expect(queue.count == 0)
        #expect(dequeue(&queue, stop(session, promptID: "prompt-3")) == nil)
    }

    @Test func queueIsBoundedAndRejectsEmptyOrOversizedText() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let empty = queue.append("", session: session)
        let oversized = queue.append(String(repeating: "x", count: ClaudeAgentMessageQueue.maximumMessageBytes + 1),
                                      session: session)
        let nul = queue.append("bad\0text", session: session)
        #expect(!empty && !oversized && !nul)
        #expect(queue.count == 0)

        for index in 0..<ClaudeAgentMessageQueue.capacity {
            let appended = queue.append("message-\(index)", session: session)
            #expect(appended)
        }
        let overflow = queue.append("overflow", session: session)
        #expect(!overflow)
        #expect(queue.count == ClaudeAgentMessageQueue.capacity)
    }

    @Test func aDifferentSessionDiscardsPendingMessagesAndTheReplayGuard() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let old = queue.append("old question", session: session)
        let old2 = queue.append("old question 2", session: session)
        #expect(old && old2)
        #expect(dequeue(&queue, stop(session, promptID: "prompt-1")) == "old question")
        #expect(dequeue(&queue, stop(session, promptID: "prompt-1")) == nil,
                "The same Stop is one-shot")
        #expect(queue.count == 1)

        let new = queue.append("new question", session: successor)
        #expect(new)
        #expect(queue.session == successor)
        #expect(queue.count == 1, "The previous session's message is not replayed")
        #expect(dequeue(&queue, stop(successor, promptID: "prompt-1")) == "new question",
                "The guard belongs to the previous session")
    }

    @Test func sessionBindingDiscardsPendingTextAndTheReplayGuard() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let first = queue.append("first", session: session)
        let second = queue.append("second", session: session)
        #expect(first && second)
        #expect(dequeue(&queue, stop(session, promptID: "prompt-1")) == "first")
        queue.bind(session: session)
        #expect(queue.count == 1, "Binding the same session keeps its FIFO")

        queue.bind(session: successor)
        #expect(queue.count == 0)
        queue.bind(session: session)
        #expect(queue.count == 0)

        let third = queue.append("third", session: session)
        #expect(third)
        #expect(dequeue(&queue, stop(session, promptID: "prompt-1")) == "third",
                "A session transition clears the previous replay guard")
    }

    @Test func stopMustBeExplicitlyInactiveAndForTheBoundSession() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let appended = queue.append("message", session: session)
        #expect(appended)

        #expect(dequeue(&queue, stop(session, promptID: "p", active: nil)) == nil)
        #expect(dequeue(&queue, stop(session, promptID: "p", active: true)) == nil)
        #expect(dequeue(&queue, stop(successor, promptID: "p")) == nil)
        #expect(queue.count == 1, "Every rejected Stop leaves the FIFO untouched")
    }

    @Test func deliveryRequiresALiveLaunchWithNoPendingPermission() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let appended = queue.append("message", session: session)
        #expect(appended)

        #expect(dequeue(&queue, stop(session, promptID: "p"), target: TerminalSessionID()) == nil)
        #expect(dequeue(&queue, stop(session, promptID: "p"), live: false) == nil)
        #expect(dequeue(&queue, stop(session, promptID: "p"), permission: true) == nil)
        #expect(queue.count == 1)
        #expect(dequeue(&queue, stop(session, promptID: "p")) == "message")
    }

    @Test func onlyStopPayloadsMayDequeue() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let appended = queue.append("message", session: session)
        #expect(appended)
        let prompt = ClaudeManagedEvent(session: session, transcriptPath: nil,
                                        payload: .userPromptSubmit(prompt: "work", promptID: "prompt-1"),
                                        stopHookActive: false)
        #expect(dequeue(&queue, prompt) == nil)
        #expect(queue.count == 1)
    }

    @Test func aReplayedStopCannotConsumeAnotherMessage() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let first = queue.append("first", session: session)
        let second = queue.append("second", session: session)
        #expect(first && second)
        #expect(dequeue(&queue, stop(session, promptID: "prompt-1")) == "first")
        #expect(dequeue(&queue, stop(session, promptID: "prompt-1")) == nil)
        #expect(queue.count == 1, "A replay of the same Stop leaves the next item queued")
        #expect(dequeue(&queue, stop(session, promptID: "prompt-2")) == "second")
    }

    @Test func anUnidentifiedStopIsAlsoOneShotForTheSession() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let first = queue.append("first", session: session)
        let second = queue.append("second", session: session)
        #expect(first && second)
        #expect(dequeue(&queue, stop(session, promptID: nil)) == "first")
        #expect(dequeue(&queue, stop(session, promptID: nil)) == nil)
        #expect(queue.count == 1)
    }

    @Test func orchestrationMainRejectsAnyDeliveredStopUntilTheSessionChanges() {
        var queue = ClaudeAgentMessageQueue(terminal: terminal)
        let first = queue.append("first", session: session)
        let second = queue.append("second", session: session)
        let third = queue.append("third", session: session)
        #expect(first && second && third)

        #expect(dequeue(&queue, stop(session, promptID: "prompt-a"),
                       orchestrationMain: true) == "first")
        #expect(dequeue(&queue, stop(session, promptID: "prompt-b"),
                       orchestrationMain: true) == "second")
        #expect(dequeue(&queue, stop(session, promptID: "prompt-a"),
                       orchestrationMain: true) == nil,
                "A delayed replay must not consume a message queued after a newer Stop")
        #expect(queue.count == 1)
        #expect(dequeue(&queue, stop(session, promptID: "prompt-c"),
                       orchestrationMain: true) == "third")
        #expect(dequeue(&queue, stop(session, promptID: "prompt-b"),
                       orchestrationMain: true) == nil)

        let successorMessage = queue.append("successor", session: successor)
        #expect(successorMessage)
        #expect(dequeue(&queue, stop(successor, promptID: "prompt-a"),
                       orchestrationMain: true) == "successor",
                "A delivered prompt identity belongs to one harness session")

        // Ordinary #114 sessions keep the existing last-Stop-only guard.
        var ordinary = ClaudeAgentMessageQueue(terminal: terminal)
        let ordinaryFirst = ordinary.append("first", session: session)
        let ordinarySecond = ordinary.append("second", session: session)
        let ordinaryThird = ordinary.append("third", session: session)
        #expect(ordinaryFirst && ordinarySecond && ordinaryThird)
        #expect(dequeue(&ordinary, stop(session, promptID: "prompt-a")) == "first")
        #expect(dequeue(&ordinary, stop(session, promptID: "prompt-b")) == "second")
        #expect(dequeue(&ordinary, stop(session, promptID: "prompt-a")) == "third",
                "Without the orchestration flag only the latest Stop prompt is guarded")
    }
}
