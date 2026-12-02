import Foundation
import MuxHavenCore

struct AgentMessagingOpenCodeRoot: Equatable, Sendable {
    let session: HarnessSessionID
    let directory: String
    /// The exact owned service generation that produced this binding. A later
    /// dispatch must resolve and revalidate this generation, never a replacement
    /// that happens to expose the same root.
    let serviceGeneration: UUID

    var gateKey: AgentMessagingDeliveryGate.Root { .init(generation: serviceGeneration, session: session) }
}

/// Everything the Host can prove about a delivery target at one observation.
struct AgentMessagingTargetState: Equatable, Sendable {
    let session: TerminalSession
    /// Bounded OpenCode discovery result; the public catalogue applies the
    /// live operator policy after all discovery completes.
    let pendingRequest: AgentMessagingPending?
    let nativeViewActive: Bool
    let openCodeRoot: AgentMessagingOpenCodeRoot?
    var pendingRootLifetime: OpenCodePeerRootLifetime? = nil

    var harness: HarnessKind {
        session.recoveryHarness ?? session.activity?.harness ?? session.harness
    }
}

enum AgentMessagingRefusal: String, Equatable, Sendable {
    case unsupportedReceiver
    case ambiguousTarget
    case targetNotFound
    case invalidMessage
    case messageTooLarge
    case invalidSender
    case senderNotLive
    case claudeNotBusy
    case noVerifiedClaudeSession
    case claudeComposerUnverified
    case claudeQueueFull
    case claudeMessageTooLarge
    case openCodeNotReady
    case openCodeRootUnavailable
    case openCodeMonitoringUnavailable
    case nativeViewActive
    case deliveryUnavailable
    case deliveryFailed
    case selfTarget
    case answerDisabled
    case answerNotFound
    case answerNotPending
    case answerExpired
    case answerMismatch
    case answerHumanOnly
    case answerUnknown
    case answerUnsupported
    case answerUnavailable
}

enum AgentMessagingPlan: Equatable, Sendable {
    case openCode(terminalID: TerminalSessionID, root: AgentMessagingOpenCodeRoot)
    case claudeQueue(terminalID: TerminalSessionID, session: HarnessSessionID)
    case unsupported(harness: HarnessKind)
    case refused(AgentMessagingRefusal)
}

enum AgentMessagingPlanner {
    static func availability(_ state: AgentMessagingTargetState) -> AgentMessagingAvailability {
        switch plan(state) {
        case .openCode: return .receivesNow
        case .claudeQueue: return .queues
        case .unsupported: return .unsupported
        case .refused: return .unreceptive
        }
    }

    static func plan(_ state: AgentMessagingTargetState) -> AgentMessagingPlan {
        let session = state.session
        guard session.process.isLive else { return .refused(.targetNotFound) }
        switch state.harness {
        case .shell, .codexCLI:
            return .unsupported(harness: state.harness)
        case .claudeCode:
            return claudePlan(state)
        case .opencode:
            return openCodePlan(state)
        }
    }

    private static func claudePlan(_ state: AgentMessagingTargetState) -> AgentMessagingPlan {
        guard let activity = state.session.activity, activity.harness == .claudeCode, !activity.ended,
              activity.status.monitoring != .lost else {
            return .refused(.claudeComposerUnverified)
        }
        switch activity.status.agent {
        case .working, .retrying:
            guard let session = activity.status.boundSession else { return .refused(.noVerifiedClaudeSession) }
            return .claudeQueue(terminalID: state.session.id, session: session)
        case .waitingForInput:
            // A permission or question wait is still a live, session-bound turn.
            // Queueing must not dismiss it; the next eligible Stop delivers only
            // after the wait has cleared.
            guard let session = activity.status.boundSession else { return .refused(.noVerifiedClaudeSession) }
            return .claudeQueue(terminalID: state.session.id, session: session)
        default:
            // The Host cannot prove an empty composer in an idle managed TUI.
            return .refused(.claudeComposerUnverified)
        }
    }

    private static func openCodePlan(_ state: AgentMessagingTargetState) -> AgentMessagingPlan {
        guard let activity = state.session.activity, activity.harness == .opencode, !activity.ended,
              activity.status.monitoring == .live else {
            return .refused(.openCodeMonitoringUnavailable)
        }
        guard !state.nativeViewActive else { return .refused(.nativeViewActive) }
        guard let root = state.openCodeRoot, activity.status.boundSession == root.session else {
            return .refused(.openCodeRootUnavailable)
        }
        return .openCode(terminalID: state.session.id, root: root)
    }
}

enum AgentMessagingSenderIssueText {
    static func text(_ issue: AgentMessagingSenderIssue) -> String {
        switch issue {
        case .invalidTerminalIdentity:
            return "The sender terminal identity is invalid"
        case .missingCredential:
            return "The sender terminal credential is missing"
        case .invalidCredential:
            return "The sender terminal credential is invalid or no longer live"
        }
    }
}

/// Explanation text is returned to the CLI as the send receipt. It never claims
/// delivery from an acknowledgement or a queue write.
enum AgentMessagingReceiptText {
    static func refusal(_ refusal: AgentMessagingRefusal, candidates: [AgentMessagingSession] = []) -> String {
        switch refusal {
        case .unsupportedReceiver:
            return "Not sent — this receiver cannot receive peer messages."
        case .ambiguousTarget:
            let names = candidates.map { "\($0.name) (\($0.shortID))" }.joined(separator: ", ")
            return "Not sent — ambiguous target. Candidates: \(names)."
        case .targetNotFound:
            return "Not sent — target not found among live MuxHaven terminals."
        case .invalidMessage:
            return "Not sent — the message is empty or contains a NUL byte."
        case .messageTooLarge:
            return "Not sent — the message exceeds the \(AgentMessagingProtocol.maximumMessageBytes)-byte limit."
        case .invalidSender:
            return "Not sent — the sender terminal identity is invalid."
        case .senderNotLive:
            return "Not sent — the sender terminal is no longer live."
        case .claudeNotBusy:
            return "Not sent — the Claude session is not a verified live turn."
        case .noVerifiedClaudeSession:
            return "Not sent — no verified Claude session is bound to this terminal."
        case .claudeComposerUnverified:
            return "Not sent — cannot verify an empty Claude composer."
        case .claudeQueueFull:
            return "Not sent — the Claude message queue is full."
        case .claudeMessageTooLarge:
            return "Not sent — the stamped peer envelope exceeds the Claude Stop-continuation limit."
        case .openCodeNotReady:
            return "Not sent — the OpenCode target is not verified ready."
        case .openCodeRootUnavailable:
            return "Not sent — the OpenCode target has no verified bound root."
        case .openCodeMonitoringUnavailable:
            return "Not sent — OpenCode monitoring is not live for this target."
        case .nativeViewActive:
            return "Not sent — the target has an owned or acquiring native conversation view."
        case .deliveryUnavailable:
            return "Not sent — the verified delivery transport is unavailable."
        case .deliveryFailed:
            return "Not sent — the delivery request failed."
        case .selfTarget:
            return "Not answered — a terminal cannot answer its own request."
        case .answerDisabled:
            return "Not answered — peer answers are disabled by Host launch policy."
        case .answerNotFound:
            return "Not answered — no matching pending request was found on the target."
        case .answerNotPending:
            return "Not answered — that request is no longer pending."
        case .answerExpired:
            return "Not answered — the request expired or its helper is no longer available."
        case .answerMismatch:
            return "Not answered — the answer does not match the pending request."
        case .answerHumanOnly:
            return "Not answered — this permission is reserved for the human."
        case .answerUnknown:
            return "Answer outcome unknown — the answer may have been delivered. Do not retry automatically."
        case .answerUnsupported:
            return "Not answered — this pending request cannot be answered from the agent socket."
        case .answerUnavailable:
            return "Not answered — the target is not currently answerable from the agent socket."
        }
    }

    static let queuedClaude = "Queued — not delivered. The matching Claude Stop hook may deliver it once."
    /// The target has an active wait. The message is still only a bounded queue
    /// receipt, and the wait is never dismissed by this path.
    static let queuedClaudePending = "Queued — not delivered. Claude is waiting for a response; the message remains queued until a later eligible Stop."
    static let submittedOpenCode = "Submitted to OpenCode — acknowledgement is not proof of a reply or a completed turn."
    static let unknownOpenCode = "Delivery is unknown — the OpenCode request was sent, but the Host did not receive a bounded result. Do not retry automatically."
    /// A provider answer is transport submission. The TUI may already have won
    /// in Claude before the helper socket write; the Host cannot prove otherwise.
    static let submittedClaudeAnswer = "Submitted to Claude — transport acceptance only. The TUI may already have answered this request."
    static let submittedOpenCodeAnswer = "Submitted to OpenCode — acknowledgement is not proof that the TUI did not already answer."
    /// A second CLI attempt for the same exact request is refused without a
    /// second POST, while still disclosing that the first attempt was submitted.
    static let alreadySubmittedOpenCodeAnswer = "Not sent again — this exact request was already submitted by this Host. The prior submission remains the only attempt."
    /// The listener stopped waiting for its bounded handler. The request may
    /// already have been delivered, so this is never reported as a refusal.
    static let unknownHostTimeout = "Delivery is unknown — the Host stopped waiting for the messaging handler. The request may have been delivered. Do not retry automatically."
    /// A same-version listener answers a mismatched request with an upgrade
    /// diagnostic instead of invoking the handler.
    static let versionMismatch = "Not sent — the Host and this launch use different agent messaging versions. Update the Host and relaunch the terminal."
}
