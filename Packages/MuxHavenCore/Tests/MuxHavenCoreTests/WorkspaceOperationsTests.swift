import Foundation
import Testing
@testable import MuxHavenCore

struct WorkspaceOperationsTests {
    private let repo = RepositoryInfo(
        gitDirectory: URL(fileURLWithPath: "/src/app/.git"), commonDirectory: URL(fileURLWithPath: "/src/app/.git"),
        worktreeRoot: URL(fileURLWithPath: "/src/app"), displayName: "app"
    )
    private var repoGroup: GroupKey { .repository(commonDirectory: "/src/app/.git") }

    @Test func claimAffectsOnlyNewAssignments() {
        let directory = URL(fileURLWithPath: "/src/app/Sources")
        var workspace = Workspace(name: "Work")
        #expect(GroupAssigner.assign(launchDirectory: directory, repository: repo, chosenWorkspace: nil,
                                     workspaces: [workspace]) == repoGroup)
        workspace.claimedRepositories.append("/src/app/.git")
        #expect(GroupAssigner.assign(launchDirectory: directory, repository: repo, chosenWorkspace: nil,
                                     workspaces: [workspace]) == .workspace(workspace.id))
        // Existing sessions are only offered for a move: the ones in the repository's own group.
        let inRepo = WorkspaceMember(id: TerminalSessionID(), group: repoGroup, launchDirectory: directory, repository: repo)
        let elsewhere = WorkspaceMember(id: TerminalSessionID(), group: .workspace(UUID()), launchDirectory: directory,
                                        repository: repo)
        #expect(WorkspaceOperations.sessionsMovableByClaim(repositoryCommonDirectory: "/src/app/.git",
                                                            members: [inRepo, elsewhere]) == [inRepo.id])
    }

    @Test func deletingReturnsSessionsToTheirOwnGroups() {
        let deleted = UUID()
        let fromRepo = WorkspaceMember(id: TerminalSessionID(), group: .workspace(deleted),
                                       launchDirectory: URL(fileURLWithPath: "/src/app"), repository: repo)
        let fromFolder = WorkspaceMember(id: TerminalSessionID(), group: .workspace(deleted),
                                         launchDirectory: URL(fileURLWithPath: "/tmp/notes"), repository: nil)
        let untouched = WorkspaceMember(id: TerminalSessionID(), group: repoGroup,
                                        launchDirectory: URL(fileURLWithPath: "/src/app"), repository: repo)
        let moves = WorkspaceOperations.groupsAfterDeleting(deleted, members: [fromRepo, fromFolder, untouched],
                                                            destination: nil)
        #expect(moves == [fromRepo.id: repoGroup, fromFolder.id: .directory(path: "/tmp/notes")])
    }

    @Test func deletingCanMoveSessionsToAnotherWorkspace() {
        let deleted = UUID(), other = UUID()
        let member = WorkspaceMember(id: TerminalSessionID(), group: .workspace(deleted),
                                     launchDirectory: URL(fileURLWithPath: "/tmp"), repository: nil)
        #expect(WorkspaceOperations.groupsAfterDeleting(deleted, members: [member], destination: other)
                == [member.id: .workspace(other)])
    }

    @Test func moveTargetsExcludeTheCurrentGroup() {
        let empty = Workspace(name: "Empty"), used = Workspace(name: "Used")
        let folder = GroupKey.directory(path: "/tmp")
        let targets = WorkspaceOperations.moveTargets(
            current: folder, groups: [folder, repoGroup, .workspace(used.id)], workspaces: [used, empty]
        )
        #expect(targets == [repoGroup, .workspace(used.id), .workspace(empty.id)])
    }

    @Test func legacyWorkspaceJSONWithoutDirectoryDecodesAsNil() throws {
        let legacy = Data(#"""
        {"id":"11111111-2222-3333-4444-555555555555","name":"Legacy","claimedRepositories":[]}
        """#.utf8)
        let workspace = try JSONDecoder().decode(Workspace.self, from: legacy)
        #expect(workspace.directory == nil)
    }

    @Test func nameAndClaimChangesKeepWorkspaceDirectory() throws {
        var workspace = Workspace(
            name: "Work", claimedRepositories: ["/src/app/.git"], directory: "/src/work"
        )
        workspace.name = "Renamed"
        workspace.claimedRepositories.append("/src/other/.git")
        #expect(workspace.directory == "/src/work")
        let restored = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspace))
        #expect(restored == workspace)
        #expect(restored.directory == "/src/work")
    }
}
