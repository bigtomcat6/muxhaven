import Foundation

/// A session as workspace operations see it: its current group and where it was launched.
public struct WorkspaceMember: Equatable, Sendable {
    public let id: TerminalSessionID
    public let group: GroupKey
    public let launchDirectory: URL
    public let repository: RepositoryInfo?

    public init(id: TerminalSessionID, group: GroupKey, launchDirectory: URL, repository: RepositoryInfo?) {
        self.id = id
        self.group = group
        self.launchDirectory = launchDirectory
        self.repository = repository
    }
}

/// Moves that only the user starts (UI spec §4.3–§4.4); nothing here moves a session on its own.
public enum WorkspaceOperations {
    /// The repository or directory group of the session's launch directory.
    public static func homeGroup(launchDirectory: URL, repository: RepositoryInfo?) -> GroupKey {
        GroupAssigner.assign(launchDirectory: launchDirectory, repository: repository, chosenWorkspace: nil, workspaces: [])
    }

    /// New groups for the sessions of a deleted workspace: `destination`, or each session's home
    /// group when nil. Sessions in other groups are not listed.
    public static func groupsAfterDeleting(
        _ workspace: UUID, members: [WorkspaceMember], destination: UUID?
    ) -> [TerminalSessionID: GroupKey] {
        var moves: [TerminalSessionID: GroupKey] = [:]
        for member in members where member.group == .workspace(workspace) {
            moves[member.id] = destination.map(GroupKey.workspace)
                ?? homeGroup(launchDirectory: member.launchDirectory, repository: member.repository)
        }
        return moves
    }

    /// "Move to…" targets: every group that has sessions and every workspace, without the current group.
    public static func moveTargets(current: GroupKey, groups: [GroupKey], workspaces: [Workspace]) -> [GroupKey] {
        var seen: Set<GroupKey> = [current]
        return (groups + workspaces.map { .workspace($0.id) }).filter { seen.insert($0).inserted }
    }

    /// Sessions a new claim could move: those still in the repository's own group (asked once; default no).
    public static func sessionsMovableByClaim(repositoryCommonDirectory: String, members: [WorkspaceMember]) -> [TerminalSessionID] {
        let key = GroupKey.repository(commonDirectory: URL(fileURLWithPath: repositoryCommonDirectory).standardizedFileURL.path)
        return members.filter { $0.group == key }.map(\.id)
    }
}
