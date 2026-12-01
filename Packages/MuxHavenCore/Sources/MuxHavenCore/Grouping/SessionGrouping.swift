import Foundation

/// The group a session is shown in. Assigned once at creation; changed only by the user.
public enum GroupKey: Hashable, Codable, Sendable {
    case repository(commonDirectory: String)
    case directory(path: String)
    case workspace(UUID)
}

/// A user-created group. Claimed repositories are common-directory paths.
public struct Workspace: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var claimedRepositories: [String]
    /// A launch directory reference. Optional so preferences written before this field still decode.
    public var directory: String?

    public init(id: UUID = UUID(), name: String, claimedRepositories: [String] = [], directory: String? = nil) {
        self.id = id
        self.name = name
        self.claimedRepositories = claimedRepositories
        self.directory = directory
    }
}

public enum GroupAssigner {
    /// Creation-time precedence: chosen workspace, first claiming workspace, repository, directory.
    public static func assign(
        launchDirectory: URL,
        repository: RepositoryInfo?,
        chosenWorkspace: UUID?,
        workspaces: [Workspace]
    ) -> GroupKey {
        if let chosen = chosenWorkspace, workspaces.contains(where: { $0.id == chosen }) {
            return .workspace(chosen)
        }
        guard let repository else {
            return .directory(path: launchDirectory.standardizedFileURL.path)
        }
        let common = repository.commonDirectory.standardizedFileURL.path
        if let claiming = workspaces.first(where: { workspace in
            workspace.claimedRepositories.contains { URL(fileURLWithPath: $0).standardizedFileURL.path == common }
        }) {
            return .workspace(claiming.id)
        }
        return .repository(commonDirectory: common)
    }
}

/// What the grouping needs to know about one session.
public struct SessionSummary: Equatable, Sendable {
    public let id: TerminalSessionID
    public let group: GroupKey
    public let createdAt: Date
    public let lastActivityAt: Date
    public let pinned: Bool
    public let isRunning: Bool
    public let isEnded: Bool
    /// When the session started needing the user; nil when it does not.
    public let needsYouSince: Date?

    public init(
        id: TerminalSessionID, group: GroupKey, createdAt: Date, lastActivityAt: Date,
        pinned: Bool, isRunning: Bool, isEnded: Bool, needsYouSince: Date?
    ) {
        self.id = id
        self.group = group
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
        self.pinned = pinned
        self.isRunning = isRunning
        self.isEnded = isEnded
        self.needsYouSince = needsYouSince
    }
}

public struct GroupSection: Equatable, Sendable {
    public let key: GroupKey
    /// Live sessions: saved manual order, falling back to pinned then creation order.
    public let sessions: [TerminalSessionID]
    /// Ended sessions in manual order, falling back to creation order.
    public let ended: [TerminalSessionID]
    public let needsYouCount: Int
    public let runningCount: Int
}

public enum SessionGrouping {
    /// Keeps groups in the persisted/manual `previousKeys` order;
    /// groups not in it follow in their current order.
    public static func keepingOrder(_ sections: [GroupSection], previousKeys: [GroupKey]) -> [GroupSection] {
        let position = Dictionary(previousKeys.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return sections.enumerated().sorted { lhs, rhs in
            switch (position[lhs.element.key], position[rhs.element.key]) {
            case let (l?, r?): l < r
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// Orders groups by attention, then running state, then activity; empty workspaces come last.
    public static func sections(for sessions: [SessionSummary], workspaces: [Workspace], sessionOrder: [TerminalSessionID] = []) -> [GroupSection] {
        let byGroup = Dictionary(grouping: sessions, by: \.group)
        let positions = Dictionary(sessionOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let ranked = byGroup.map { key, members in
            (section: section(key: key, members: members, positions: positions), rank: Rank(members: members, key: key))
        }
        .sorted { $0.rank < $1.rank }
        .map(\.section)

        let emptyWorkspaces = workspaces
            .filter { byGroup[.workspace($0.id)] == nil }
            .map { GroupSection(key: .workspace($0.id), sessions: [], ended: [], needsYouCount: 0, runningCount: 0) }
        return ranked + emptyWorkspaces
    }

    private static func section(key: GroupKey, members: [SessionSummary], positions: [TerminalSessionID: Int]) -> GroupSection {
        let ordered = members.sorted { lhs, rhs in
            if lhs.isEnded != rhs.isEnded { return !lhs.isEnded }
            switch (positions[lhs.id], positions[rhs.id]) {
            case let (l?, r?): return l < r
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil):
                if !lhs.isEnded, !rhs.isEnded, lhs.pinned != rhs.pinned { return lhs.pinned }
                return lhs.createdAt == rhs.createdAt ? lhs.id.rawValue.uuidString < rhs.id.rawValue.uuidString : lhs.createdAt < rhs.createdAt
            }
        }
        return GroupSection(
            key: key,
            sessions: ordered.filter { !$0.isEnded }.map(\.id),
            ended: ordered.filter(\.isEnded).map(\.id),
            needsYouCount: members.filter { $0.needsYouSince != nil }.count,
            runningCount: members.filter(\.isRunning).count
        )
    }

    /// Sort key for a non-empty group; smaller sorts first.
    private struct Rank: Comparable {
        let tier: Int
        let recency: Date
        let tieBreaker: String

        init(members: [SessionSummary], key: GroupKey) {
            if let latest = members.compactMap(\.needsYouSince).max() {
                tier = 0
                recency = latest
            } else {
                tier = members.contains(where: \.isRunning) ? 1 : 2
                recency = members.map(\.lastActivityAt).max() ?? .distantPast
            }
            tieBreaker = String(describing: key)
        }

        static func < (lhs: Rank, rhs: Rank) -> Bool {
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.recency != rhs.recency { return lhs.recency > rhs.recency }
            return lhs.tieBreaker < rhs.tieBreaker
        }
    }
}
