import Foundation
import MuxHavenCore
import MuxHavenIngress

/// Exact provider permission shapes the operator may allow a peer to settle.
///
/// This is deliberately a second, narrower parse of the original provider
/// payload: the #111 admission is for a trusted human viewer and admits a wider
/// Read range. A peer is only allowed to decide these literal operations, and
/// the provider still receives its original untouched fields.
enum AgentMessagingSafePermission: String, Equatable, Sendable {
    case bashPwd = "pwd"
    case bashGitStatusShort = "git status --short"
    case readDevNull = "/dev/null"

    static func parse(_ payload: Data) -> Self? {
        guard payload.count <= 65_536,
              let detail = ClaudePermissionPayload.parse(payload),
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let tool = object["tool_name"] as? String,
              let input = object["tool_input"] as? [String: Any],
              (object["session_id"] as? String).flatMap(ClaudeManagedEventParser.validIdentifier) == detail.session
        else { return nil }
        switch tool {
        case "Bash":
            let allowed: Set<String> = ["command", "description"]
            guard Set(input.keys).isSubset(of: allowed),
                  let command = input["command"] as? String else { return nil }
            if let description = input["description"] {
                guard let description = description as? String,
                      ClaudePermissionPayload.printable(description) != nil else { return nil }
            }
            switch command {
            case "pwd": return .bashPwd
            case "git status --short": return .bashGitStatusShort
            default: return nil
            }
        case "Read":
            // A range or any extra field changes what the tool reads; only the
            // literal device path without offset/limit is peer-answerable.
            guard Set(input.keys) == ["file_path"],
                  input["file_path"] as? String == "/dev/null" else { return nil }
            return .readDevNull
        default:
            return nil
        }
    }
}

/// Host-side binding for one request a peer may answer. The provider socket
/// attempt is never sent to a peer; it is retained only to redeem the exact
/// waiter that produced the opaque request ID.
struct AgentMessagingPendingRequest: Equatable, Sendable {
    enum Answer: Equatable, Sendable {
        case question(ClaudeQuestionDetail)
        case permission(detail: ClaudePermissionDetail, safe: AgentMessagingSafePermission)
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
        case .permission:
            return .answerablePermission(requestID: requestID.uuidString)
        }
    }

    var isQuestion: Bool {
        if case .question = answer { return true }
        return false
    }
}
