import Foundation

/// Versioned, structural TUI observations. No transcript or tool argument enters this protocol.
public struct OpenCodeBridgeSnapshot: Codable, Equatable, Sendable {
    public struct Session: Codable, Equatable, Sendable {
        public let id: String
        public let parentID: String?
        public init(id: String, parentID: String? = nil) { self.id = id; self.parentID = parentID }
    }
    public struct Request: Codable, Equatable, Sendable {
        public let id: String
        public let kind: String
        public let sessionID: String
        public init(id: String, kind: String, sessionID: String) {
            self.id = id; self.kind = kind; self.sessionID = sessionID
        }
    }
    public struct Outcome: Codable, Equatable, Sendable {
        public let status: AgentStatus
        public let id: String
        public init(status: AgentStatus, id: String) { self.status = status; self.id = id }
    }
    public var nativeTabs: OpenCodeNativeTabsSnapshot?
    public var tabAttention: TabAttention?
    public var providerVersion: String?
    public var revision: Int
    public var bridgeID: UUID
    public var sequence: UInt64
    public var selectionGeneration: UInt64
    public var sdk: String
    public var selectedSessionID: String?
    public var rootSessionID: String?
    public var activity: AgentStatus
    public var complete: Bool
    /// Transport evidence is independent of snapshot completeness; absent in older plugins.
    public var upstreamConnected: Bool?
    public var sessions: [Session]
    public var requests: [Request]
    public var activeSessionIDs: [String]
    public var outcome: Outcome?
    public var disposed: Bool?
    public var turnID: String?

    public struct TabRequest: Codable, Equatable, Sendable {
        public var id: String
        public var kind: OpenCodeRequestKind
        public var sessionID: String
        public var rootSessionID: String
        public init(id: String, kind: OpenCodeRequestKind, sessionID: String, rootSessionID: String) {
            self.id = id; self.kind = kind; self.sessionID = sessionID; self.rootSessionID = rootSessionID
        }
    }
    public struct TabAttention: Codable, Equatable, Sendable {
        public var scopeGeneration: UInt64
        public var rootSessionIDs: [String]
        public var sessions: [Session]
        public var requests: [TabRequest]
        public var complete: Bool
        public init(scopeGeneration: UInt64, rootSessionIDs: [String], sessions: [Session], requests: [TabRequest], complete: Bool) {
            self.scopeGeneration = scopeGeneration; self.rootSessionIDs = rootSessionIDs
            self.sessions = sessions; self.requests = requests; self.complete = complete
        }
    }

    public init(bridgeID: UUID, sequence: UInt64, selectionGeneration: UInt64,
                selectedSessionID: String?, rootSessionID: String?, activity: AgentStatus, complete: Bool,
                sessions: [Session], requests: [Request] = [], activeSessionIDs: [String] = [],
                outcome: Outcome? = nil, sdk: String = "v1", revision: Int = 1, disposed: Bool? = nil) {
        self.revision = revision; self.bridgeID = bridgeID; self.sequence = sequence
        self.selectionGeneration = selectionGeneration; self.selectedSessionID = selectedSessionID
        self.rootSessionID = rootSessionID; self.activity = activity; self.complete = complete
        self.sessions = sessions; self.requests = requests; self.activeSessionIDs = activeSessionIDs
        self.outcome = outcome; self.sdk = sdk; self.disposed = disposed
    }
}
