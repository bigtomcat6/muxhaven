import Foundation
import MuxHavenCore
import MuxHavenIngress

/// Host-side binding for one request a peer may answer. The provider socket
/// attempt is never sent to a peer; it is retained only to redeem the exact
/// waiter that produced the opaque request ID.
struct AgentMessagingPendingRequest: Equatable, Sendable {
    enum Answer: Equatable, Sendable {
        case question(ClaudeQuestionDetail)
        /// The exact #111 Bash/Read projection. Only its opaque identity is
        /// exposed to a peer; the provider still receives its untouched fields.
        case permission(ClaudePermissionDetail)
    }

    let terminal: TerminalSessionID
    let requestID: UUID
    let attempt: UUID
    let session: HarnessSessionID
    let promptID: String?
    let answer: Answer

    var pending: AgentMessagingPending {
        switch answer {
        case .question(let detail):
            return detail.pending(requestID: requestID)
        case .permission(let detail):
            return .answerablePermission(requestID: requestID.uuidString,
                                         tool: detail.toolName, summary: detail.summary)
        }
    }

    var isQuestion: Bool {
        if case .question = answer { return true }
        return false
    }
}
