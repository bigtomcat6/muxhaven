import Foundation

public enum OpenCodeRequestKind: String, Codable, Sendable { case permission, form }

public struct OpenCodeAttentionKey: Codable, Hashable, Sendable {
    public var bridgeID: UUID
    public var kind: OpenCodeRequestKind
    public var requestID: String
    public var sessionID: HarnessSessionID
    public init(bridgeID: UUID, kind: OpenCodeRequestKind, requestID: String, sessionID: HarnessSessionID) {
        self.bridgeID = bridgeID
        self.kind = kind
        self.requestID = requestID
        self.sessionID = sessionID
    }
}

public struct OpenCodeAttentionTarget: Codable, Equatable, Sendable {
    public var key: OpenCodeAttentionKey
    public var rootSessionID: HarnessSessionID
    public var firstObservedAt: Date
    public var admissionOrder: UInt64
    public init(key: OpenCodeAttentionKey, rootSessionID: HarnessSessionID, firstObservedAt: Date, admissionOrder: UInt64) {
        self.key = key
        self.rootSessionID = rootSessionID
        self.firstObservedAt = firstObservedAt
        self.admissionOrder = admissionOrder
    }
}

public struct OpenCodeAttentionState: Codable, Equatable, Sendable {
    public var bridgeID: UUID
    public var scopeGeneration: UInt64
    public var complete: Bool
    public var navigationAvailable: Bool
    public var targets: [OpenCodeAttentionTarget]
    public init(bridgeID: UUID, scopeGeneration: UInt64, complete: Bool, navigationAvailable: Bool, targets: [OpenCodeAttentionTarget]) {
        self.bridgeID = bridgeID
        self.scopeGeneration = scopeGeneration
        self.complete = complete
        self.navigationAvailable = navigationAvailable
        self.targets = targets
    }
    public var oldest: OpenCodeAttentionTarget? {
        targets.min {
            if $0.firstObservedAt != $1.firstObservedAt { return $0.firstObservedAt < $1.firstObservedAt }
            return $0.admissionOrder < $1.admissionOrder
        }
    }
}

public struct OpenCodeAttentionNavigation: Codable, Equatable, Sendable {
    public var bridgeID: UUID
    public var scopeGeneration: UInt64
    public var key: OpenCodeAttentionKey
    public init(bridgeID: UUID, scopeGeneration: UInt64, key: OpenCodeAttentionKey) {
        self.bridgeID = bridgeID
        self.scopeGeneration = scopeGeneration
        self.key = key
    }
}
