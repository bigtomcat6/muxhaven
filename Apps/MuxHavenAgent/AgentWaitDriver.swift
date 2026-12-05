import Foundation
import MuxHavenCore

/// Testable event loop for the helper's `wait` verb.
///
/// The Host's RPC timeout is shorter than a useful interactive wait, so the
/// helper issues bounded wire waits and continues after an explicit `.timedOut`.
/// The wire operation ID stays stable for the whole command: a duplicate or
/// reordered attempt can then be recognized as the same wait. The printed event
/// is complete before the ACK is sent, and a failed stdout write never ACKs.
struct AgentWaitDriver: Sendable {
    /// Comfortably inside the transport's request deadline.
    static let subdeadlineMilliseconds = 20_000
    static let acknowledgeAttempts = 3

    typealias Perform = @Sendable (AgentCommand, UUID) async throws -> AgentCommandReply
    typealias Emit = @Sendable (AgentOrchestrationEvent) throws -> Void

    let perform: Perform
    let emit: Emit

    func run() async throws {
        let waitOperationID = UUID()
        while true {
            try Task.checkCancellation()
            let reply = try await perform(
                .wait(timeoutMilliseconds: Self.subdeadlineMilliseconds),
                waitOperationID)
            switch reply {
            case .timedOut:
                continue
            case .event(let event):
                guard let claimID = event.claimID else {
                    throw AgentCLIError.eventMissingClaim
                }
                // Nothing may observe a resolved event without its JSON having
                // reached stdout in full.
                try emit(event)
                try await acknowledge(eventID: event.id, claimID: claimID)
                return
            default:
                throw AgentCLIError.protocolViolation("wait returned \(reply)")
            }
        }
    }

    private func acknowledge(eventID: UUID, claimID: UUID) async throws {
        let operationID = UUID()
        var lastError: (any Error)?
        for attempt in 1...Self.acknowledgeAttempts {
            do {
                let reply = try await perform(
                    .acknowledgeEvent(eventID: eventID, claimID: claimID),
                    operationID)
                guard case .accepted = reply else {
                    throw AgentCLIError.protocolViolation(
                        "acknowledgeEvent returned \(reply)")
                }
                return
            } catch {
                lastError = error
                guard attempt < Self.acknowledgeAttempts else { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw lastError ?? AgentCLIError.protocolViolation("acknowledgeEvent failed")
    }
}

enum AgentCLIError: Error, Equatable, LocalizedError {
    case hostUnavailable
    case eventMissingClaim
    case protocolViolation(String)
    case acknowledgeFailed

    var errorDescription: String? {
        switch self {
        case .hostUnavailable:
            "The agent orchestration Host is unavailable. Start this terminal from the current MuxHaven Host."
        case .eventMissingClaim:
            "The Host delivered an event without a claim; it was not acknowledged."
        case .protocolViolation(let detail):
            "The agent orchestration Host returned an unexpected reply: \(detail)"
        case .acknowledgeFailed:
            "The event was printed but the Host did not acknowledge it; it may be delivered again."
        }
    }
}
