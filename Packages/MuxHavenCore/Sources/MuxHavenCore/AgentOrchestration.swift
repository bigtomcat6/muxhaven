import Foundation

/// Launch request for one Host-owned agent main terminal.
public struct AgentMainLaunchRequest: Codable, Equatable, Sendable {
    public var workingDirectory: String
    /// Delivered once the main terminal is ready; nil starts without a prompt.
    public var firstPrompt: String?

    public init(workingDirectory: String, firstPrompt: String? = nil) {
        self.workingDirectory = workingDirectory
        self.firstPrompt = firstPrompt
    }
}

/// The only permission answers an orchestrating main may give for a child.
public enum AgentPermissionDecision: String, Codable, Equatable, Sendable {
    case allow
    case reject
}

/// Commands an agent main sends to the Host through the same-UID RPC.
public enum AgentCommand: Codable, Equatable, Sendable {
    /// Starts one Host-owned child terminal in `directory` with an initial task.
    case spawn(directory: String, task: String)
    /// Sends user-visible text to one child.
    case send(child: SessionRecordID, text: String)
    /// Answers one pending structured form request.
    case answer(child: SessionRecordID, requestID: String, values: [String: OpenCodeFormValue])
    /// Answers one pending permission request. The Host maps `.allow` to once.
    case permit(child: SessionRecordID, requestID: String, decision: AgentPermissionDecision)
    case stop(child: SessionRecordID)
    /// Current children of the calling agent main.
    case list
    case status(child: SessionRecordID)
    /// Blocks for at most the given interval; the Host returns `.timedOut` when
    /// no event arrives. Retries keep the caller's wire operation ID.
    case wait(timeoutMilliseconds: Int)
    /// Redeems one event exactly once. The claim ID is minted for the delivery.
    case acknowledgeEvent(eventID: UUID, claimID: UUID)
    case notifyUser(message: String)
}

public enum AgentCommandReply: Codable, Equatable, Sendable {
    case spawned(SessionRecordID)
    case accepted
    case children([AgentChildStatus])
    case status(AgentChildStatus)
    case event(AgentOrchestrationEvent)
    case timedOut
}

/// One event delivered to an agent main. The stored event has no claim ID; the
/// Host sets one for each delivery so acknowledgement is exact and replay-safe.
public struct AgentOrchestrationEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case waiting
        case permission
        case completed
        case failed
        case attention
    }

    /// Stable across redelivery of the same event.
    public let id: UUID
    public var claimID: UUID?
    public let childID: SessionRecordID
    public let kind: Kind
    public let observedAt: Date
    public let detail: String?
    public let requestID: String?
    public let result: AgentTurnResult?

    public init(
        id: UUID,
        claimID: UUID? = nil,
        childID: SessionRecordID,
        kind: Kind,
        observedAt: Date,
        detail: String? = nil,
        requestID: String? = nil,
        result: AgentTurnResult? = nil
    ) {
        self.id = id
        self.claimID = claimID
        self.childID = childID
        self.kind = kind
        self.observedAt = observedAt
        self.detail = detail
        self.requestID = requestID
        self.result = result
    }
}

/// One child as reported to an agent main or the orchestration UI.
public struct AgentChildStatus: Codable, Equatable, Sendable {
    public var parentID: SessionRecordID
    public var childID: SessionRecordID
    public var terminalID: TerminalSessionID?
    public var title: String
    public var activity: AgentStatus?
    public var lastTurnResult: AgentTurnResult?
    public var isActive: Bool
    public var isUserControlled: Bool
    public var pendingApprovalID: String?
    public var latestUpdate: String?
    public var recentMessages: [String]
    public var pendingRequestDescriptions: [String]
    public var changedFiles: [String]

    public init(
        parentID: SessionRecordID,
        childID: SessionRecordID,
        terminalID: TerminalSessionID? = nil,
        title: String,
        activity: AgentStatus? = nil,
        lastTurnResult: AgentTurnResult? = nil,
        isActive: Bool = false,
        isUserControlled: Bool = false,
        pendingApprovalID: String? = nil,
        latestUpdate: String? = nil,
        recentMessages: [String] = [],
        pendingRequestDescriptions: [String] = [],
        changedFiles: [String] = []
    ) {
        self.parentID = parentID
        self.childID = childID
        self.terminalID = terminalID
        self.title = title
        self.activity = activity
        self.lastTurnResult = lastTurnResult
        self.isActive = isActive
        self.isUserControlled = isUserControlled
        self.pendingApprovalID = pendingApprovalID
        self.latestUpdate = latestUpdate
        self.recentMessages = recentMessages
        self.pendingRequestDescriptions = pendingRequestDescriptions
        self.changedFiles = changedFiles
    }
}

/// A durable notice shown in the orchestration UI.
public struct AgentNotice: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case userRequested
        case approvalRequired
        case unhandledFailure
    }

    public var id: UUID
    public var parentID: SessionRecordID
    public var childID: SessionRecordID?
    public var kind: Kind
    public var message: String
    public var requestID: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        parentID: SessionRecordID,
        childID: SessionRecordID? = nil,
        kind: Kind,
        message: String,
        requestID: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.parentID = parentID
        self.childID = childID
        self.kind = kind
        self.message = message
        self.requestID = requestID
        self.createdAt = createdAt
    }
}

/// Human-initiated orchestration UI operations. None of these grant input to a
/// child that the Host currently treats as user-controlled.
public enum AgentUIRequest: Codable, Equatable, Sendable {
    case snapshot
    case returnControl(child: SessionRecordID)
    case acknowledgeNotice(id: UUID)
}

public struct AgentFamilySnapshot: Codable, Equatable, Sendable {
    public var mainIDs: [SessionRecordID]
    public var children: [AgentChildStatus]
    public var notices: [AgentNotice]
    /// Local facade coverage, not supplied by a single Host. Only these
    /// catalogue rows may infer ordinary status from absence in the family.
    public var classifiedTerminalIDs: Set<TerminalSessionID>?
    public var hasUnavailableOwners: Bool?

    public init(
        mainIDs: [SessionRecordID] = [],
        children: [AgentChildStatus] = [],
        notices: [AgentNotice] = []
    ) {
        self.mainIDs = mainIDs
        self.children = children
        self.notices = notices
    }
}

/// Failures of the local agent-orchestration RPC. Only this local, same-UID
/// surface carries these values; remote observation and control never do.
public enum AgentOrchestrationError: String, Codable, Equatable, Sendable, Error, LocalizedError {
    case unsupported
    case invalidCredential
    case notOwned
    case userInControl
    case approvalRequired
    case invalidRequest
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .unsupported:
            "This background Host does not support agent orchestration. Update it before using an agent main."
        case .invalidCredential:
            "The agent orchestration credential is not valid for this Host."
        case .notOwned:
            "This agent main does not own that child."
        case .userInControl:
            "The user currently controls that terminal."
        case .approvalRequired:
            "That action needs a pending approval to be answered first."
        case .invalidRequest:
            "The agent orchestration request is not valid."
        case .unavailable:
            "Agent orchestration is temporarily unavailable."
        }
    }
}
