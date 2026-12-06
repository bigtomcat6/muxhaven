import Foundation
import MuxHavenCore

/// A bounded, launch- and session-scoped FIFO of peer messages for one managed
/// Claude terminal.
///
/// The queue is only a receipt: the Host decides when a target is positively
/// busy and when a Stop may answer. A different harness session starts a new
/// scope and discards both pending text and the replay guard. No message is
/// ever replayed across a launch or session change.
///
/// An ordinary managed Claude terminal keeps the #114 one-shot guard for the
/// most recently delivered Stop prompt. The Host-created orchestration main
/// additionally retains delivered Stop prompts for its live session up to a
/// fixed bound, so a delayed replay cannot consume a message queued for a newer
/// turn.
struct ClaudeAgentMessageQueue: Equatable, Sendable {
    static let capacity = 8
    /// The delivered Stop prompt identities retained for an orchestration main.
    /// The oldest identity is evicted first, which keeps the guard bounded for
    /// the life of one live harness session.
    static let deliveredPromptHistoryLimit = 64
    /// The Host's Stop continuation reason bound. The Host stamps sender and
    /// reply details into the stored text, so the queue applies the same bound
    /// before the ingress encoder sees it.
    static let maximumMessageBytes = 8_192

    let terminal: TerminalSessionID
    private(set) var session: HarnessSessionID?
    var count: Int { pending.count }

    private var pending: [String] = []
    private var deliveredStopPromptID: String?
    private var deliveredStopPromptHistory: [String] = []
    private var deliveredUnidentifiedStop = false

    init(terminal: TerminalSessionID) {
        self.terminal = terminal
    }

    /// Binds this launch to its current harness session. A different session
    /// discards pending text and the replay guard so a clear/resume transition
    /// cannot replay the previous conversation's messages.
    mutating func bind(session: HarnessSessionID) {
        guard self.session != session else { return }
        self.session = session
        pending.removeAll(keepingCapacity: true)
        deliveredStopPromptID = nil
        deliveredStopPromptHistory.removeAll(keepingCapacity: true)
        deliveredUnidentifiedStop = false
    }

    /// Queues one message that the Host has already stamped with sender and
    /// reply details. The caller must only append while the target is busy.
    @discardableResult
    mutating func append(_ message: String, session: HarnessSessionID) -> Bool {
        bind(session: session)
        guard !message.isEmpty,
              message.utf8.count <= Self.maximumMessageBytes,
              !message.utf8.contains(0) else { return false }
        guard pending.count < Self.capacity else { return false }
        pending.append(message)
        return true
    }

    /// Returns at most one continuation reason for a live Stop with no pending
    /// permission or question. The item is removed before the reason is returned.
    /// `stop_hook_active` must be explicitly false; a missing or true value is
    /// silent, and a replayed Stop for the same prompt never consumes another
    /// queued item. An orchestration main refuses every Stop prompt it has
    /// already delivered for this live session, not only the most recent one.
    /// The Host appends only after positively observing a busy target, so a
    /// turn that has just ended may still receive one continuation.
    mutating func dequeue(for event: ClaudeManagedEvent, terminal: TerminalSessionID,
                          isLiveLaunch: Bool, hasPendingRequest: Bool,
                          isOrchestrationMain: Bool = false) -> String? {
        guard terminal == self.terminal,
              isLiveLaunch, !hasPendingRequest,
              event.stopHookActive == false,
              let session, event.session == session,
              case let .stop(promptID, _) = event.payload else { return nil }
        if let promptID {
            if isOrchestrationMain {
                guard !deliveredStopPromptHistory.contains(promptID) else { return nil }
            } else {
                guard deliveredStopPromptID != promptID else { return nil }
            }
        } else {
            guard !deliveredUnidentifiedStop else { return nil }
        }
        guard !pending.isEmpty else { return nil }
        let message = pending.removeFirst()
        if let promptID {
            if isOrchestrationMain {
                deliveredStopPromptHistory.append(promptID)
                if deliveredStopPromptHistory.count > Self.deliveredPromptHistoryLimit {
                    deliveredStopPromptHistory.removeFirst(
                        deliveredStopPromptHistory.count - Self.deliveredPromptHistoryLimit)
                }
            } else {
                deliveredStopPromptID = promptID
            }
        } else {
            deliveredUnidentifiedStop = true
        }
        return message
    }
}
