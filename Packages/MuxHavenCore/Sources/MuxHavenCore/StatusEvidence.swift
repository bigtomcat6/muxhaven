import Foundation

/// Historical turn evidence, independent of the harness's current activity.
public struct AgentTurnResult: Codable, Equatable, Sendable {
    public let status: AgentStatus
    public let session: HarnessSessionID?
    public let outcome: String?
    public let finishedAt: Date
    public let duration: Duration?

    public init(status: AgentStatus, session: HarnessSessionID?, outcome: String?, finishedAt: Date, duration: Duration?) {
        self.status = status; self.session = session; self.outcome = outcome
        self.finishedAt = finishedAt; self.duration = duration
    }
}

/// Structural evidence only. Never store transcripts, tool arguments or raw event bodies here.
public struct StatusEvidence: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
        case openCodeSSE, openCodeTUI, claudeHook, codexNotify, shell
    }
    public enum Reason: String, Codable, Sendable {
        case wrongLaunch, staleSequence, staleSelection, invalidSnapshot, monitoringGap
        case snapshotIncomplete, unsupportedSchema, awaitingPrompt, bridgeUnavailable
    }
    public var source: Source
    public var event: String
    public var observedAt: Date
    public var selectedSession: HarnessSessionID?
    public var rootSession: HarnessSessionID?
    public var pendingRequests: Int
    public var backgroundTasks: Int
    public var ignoredReason: Reason?
    /// A known permission tool category, never its arguments. Optional for old catalogues.
    public var permissionTool: String?
    /// The verified integration carrying the observation, when it is known. Optional for old catalogues.
    public var transport: String?

    public init(source: Source, event: String, observedAt: Date = Date(),
                selectedSession: HarnessSessionID? = nil, rootSession: HarnessSessionID? = nil,
                pendingRequests: Int = 0, backgroundTasks: Int = 0, ignoredReason: Reason? = nil,
                permissionTool: String? = nil, transport: String? = nil) {
        self.source = source; self.event = event; self.observedAt = observedAt
        self.selectedSession = selectedSession; self.rootSession = rootSession
        self.pendingRequests = pendingRequests; self.backgroundTasks = backgroundTasks; self.ignoredReason = ignoredReason
        self.permissionTool = permissionTool; self.transport = transport
    }
}
