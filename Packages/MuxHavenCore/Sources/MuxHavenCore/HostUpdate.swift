import Foundation

/// The exact set a user reviewed for an explicit "End all and update". The
/// terminal list is derived from immutable attempt bindings; it is not a
/// separately editable set. The directory revision is the initial compare-and-
/// swap lineage, not a terminal-set version.
public struct HostUpdateReview: Codable, Equatable, Sendable {
    public let id: UUID
    public let directoryRevision: UInt64
    public let target: HostBuildKey
    public let authority: HostMaintenanceAuthority
    public let attempts: [HostMaintenanceReviewedAttempt]
    public var terminals: [HostedTerminalReference] {
        attempts.map(\.route.current)
    }

    public init(id: UUID, directoryRevision: UInt64,
                attempts: [HostMaintenanceReviewedAttempt], target: HostBuildKey,
                authority: HostMaintenanceAuthority) {
        self.id = id
        self.directoryRevision = directoryRevision
        self.target = target
        self.authority = authority
        self.attempts = attempts
    }

    private enum CodingKeys: String, CodingKey {
        case id, directoryRevision, target, authority, attempts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let directoryRevision = try container.decode(UInt64.self, forKey: .directoryRevision)
        let target = try container.decode(HostBuildKey.self, forKey: .target)
        let authority = try container.decode(HostMaintenanceAuthority.self, forKey: .authority)
        let attempts = try container.decode([HostMaintenanceReviewedAttempt].self,
                                            forKey: .attempts)
        try Self.validate(attempts)
        self.init(id: id, directoryRevision: directoryRevision,
                  attempts: attempts, target: target, authority: authority)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(directoryRevision, forKey: .directoryRevision)
        try container.encode(target, forKey: .target)
        try container.encode(authority, forKey: .authority)
        try container.encode(attempts, forKey: .attempts)
    }

    /// A decoded review must bind each record and terminal once and assign each
    /// nil-or-UUID effect identity at most once. The directory repeats the
    /// check because reviews can also be constructed in memory.
    public static func validate(_ attempts: [HostMaintenanceReviewedAttempt]) throws {
        guard Set(attempts.map(\.route.recordID)).count == attempts.count,
              Set(attempts.map(\.route.current)).count == attempts.count,
              Set(attempts.compactMap(\.effectID)).count
                == attempts.compactMap(\.effectID).count else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "review attempts must bind unique records, terminals and effects"))
        }
    }
}

/// One reviewed attempt that could not be confirmed ended, together with the
/// exact owner/build evidence that is actually known. It is never inferred from
/// a missing UI row or a quiet socket.
public struct HostUpdateIssue: Codable, Equatable, Sendable {
    public let owner: HostReference?
    public let build: HostBuildKey?
    public let terminal: HostedTerminalReference?
    public let issue: HostLifecycleIssue

    public init(owner: HostReference?, build: HostBuildKey?,
                terminal: HostedTerminalReference?, issue: HostLifecycleIssue) {
        self.owner = owner
        self.build = build
        self.terminal = terminal
        self.issue = issue
    }
}

/// Truthful outcome of one reviewed update. A partial result names affirmative
/// ends/retirements and every owner or terminal whose outcome is unresolved; it
/// is deliberately not a success Boolean.
public struct HostUpdateResult: Codable, Equatable, Sendable {
    public let reviewID: UUID
    public let target: HostBuildKey
    public let ended: [HostedTerminalReference]
    public let retired: [HostBuildKey]
    public let targetActivated: Bool
    public let unresolved: [HostUpdateIssue]

    public init(reviewID: UUID, target: HostBuildKey,
                ended: [HostedTerminalReference], retired: [HostBuildKey],
                targetActivated: Bool, unresolved: [HostUpdateIssue]) {
        self.reviewID = reviewID
        self.target = target
        self.ended = ended
        self.retired = retired
        self.targetActivated = targetActivated
        self.unresolved = unresolved
    }
}

public enum HostRetirementResult: Codable, Equatable, Sendable {
    case retired(HostBuildKey)
    case deferred(HostBuildKey, HostLifecycleIssue)
}

/// Durable summary of one reviewed maintenance intent. Authority is a separate
/// active/revoked fact; accumulated statuses and results do not grant effects.
public struct HostUpdateMaintenance: Codable, Equatable, Sendable {
    public let review: HostUpdateReview
    public let authorityActive: Bool
    public let statuses: [HostMaintenanceEffectStatus]
    public let result: HostUpdateResult?

    public init(review: HostUpdateReview, authorityActive: Bool,
                statuses: [HostMaintenanceEffectStatus], result: HostUpdateResult?) {
        self.review = review
        self.authorityActive = authorityActive
        self.statuses = statuses
        self.result = result
    }
}

/// Durable evidence read from the owner's ended-operation acknowledgement. A
/// route by itself is not an end; `missing` is unresolved, never ended.
public enum HostTerminalEndState: String, Codable, Sendable {
    case ended, active, unresolved, missing
}
