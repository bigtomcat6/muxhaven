#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

@MainActor
struct WorkspaceLaunchDirectoryTests {
    init() { _ = NSApplication.shared }

    @Test(arguments: [false, true])
    func emptyClaimedWorkspaceUsesRepositoryInsteadOfAnotherProject(onSessionPage: Bool) throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try makeRepository(in: root, name: "quant")
        let workspace = Workspace(name: "Quant", claimedRepositories: [repository.appendingPathComponent(".git").path])
        let model = makeModel(workspace: workspace, onSessionPage: onSessionPage)

        model.showLaunchPanel(group: .workspace(workspace.id))

        #expect(model.launchPanel?.directory == repository.path)
        #expect(model.launchPanel?.workspace == workspace.id)
        #expect(model.newestDirectory(in: .workspace(workspace.id)) == nil)
        #expect(model.preferences.lastLaunchDirectory == "/synthetic/last-project")
    }

    @Test func workspaceWithSessionsKeepsItsNewestSessionDirectory() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try makeRepository(in: root, name: "quant")
        let workspace = Workspace(name: "Quant", claimedRepositories: [repository.appendingPathComponent(".git").path])
        let model = makeModel(workspace: workspace)
        let group = GroupKey.workspace(workspace.id)
        model.apply([
            terminal(directory: "/synthetic/older", group: group, created: 1),
            terminal(directory: "/synthetic/newer", group: group, created: 2),
            terminal(directory: "/synthetic/unrelated", group: .directory(path: "/synthetic/unrelated"), created: 3)
        ])

        model.showLaunchPanel(group: group)

        #expect(model.launchPanel?.directory == "/synthetic/newer")
        #expect(model.launchPanel?.workspace == workspace.id)
    }

    @Test(arguments: [false, true])
    func unassociatedWorkspaceKeepsExistingFallback(onSessionPage: Bool) {
        let workspace = Workspace(name: "Unassociated")
        let model = makeModel(workspace: workspace, onSessionPage: onSessionPage)

        model.showLaunchPanel(group: .workspace(workspace.id))

        #expect(model.launchPanel?.directory == (onSessionPage ? "/synthetic/current-project" : "/synthetic/last-project"))
        #expect(model.launchPanel?.workspace == workspace.id)
    }

    @Test func emptyWorkspaceSkipsMissingClaimsAndUsesFirstVerifiedRepository() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeRepository(in: root, name: "first")
        let second = try makeRepository(in: root, name: "second")
        let workspace = Workspace(name: "Projects", claimedRepositories: [
            root.appendingPathComponent("missing/.git").path,
            first.appendingPathComponent(".git").path,
            second.appendingPathComponent(".git").path
        ])
        let model = makeModel(workspace: workspace)

        model.showLaunchPanel(group: .workspace(workspace.id))

        #expect(model.launchPanel?.directory == first.path)
    }

    @Test func unresolvableClaimsDoNotLaunchInsideGitMetadata() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try makeRepository(in: root, name: "quant")
        let foreign = root.appendingPathComponent("foreign.git")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        // The candidate worktree now resolves to a different common directory than the saved claim.
        try Data((foreign.path + "\n").utf8).write(to: repository.appendingPathComponent(".git/commondir"))
        let workspace = Workspace(name: "Unavailable", claimedRepositories: [
            repository.appendingPathComponent(".git").path,
            foreign.path,
            root.appendingPathComponent("missing/.git").path
        ])
        let model = makeModel(workspace: workspace)

        model.showLaunchPanel(group: .workspace(workspace.id))

        #expect(model.launchPanel?.directory == "/synthetic/last-project")
        #expect(model.launchPanel?.workspace == workspace.id)
    }

    private func makeModel(workspace: Workspace, onSessionPage: Bool = false) -> AppModel {
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        model.updatePreferences {
            $0.workspaces = [workspace]
            $0.lastLaunchDirectory = "/synthetic/last-project"
        }
        if onSessionPage {
            let session = terminal(directory: "/synthetic/current-project",
                                   group: .directory(path: "/synthetic/current-project"), created: 1)
            model.apply([session])
            model.open(session.id)
        }
        return model
    }

    private func terminal(directory: String, group: GroupKey, created: TimeInterval) -> TerminalSession {
        TerminalSession(title: "Synthetic shell", workingDirectory: directory, harness: .shell,
                        process: .running, createdAt: Date(timeIntervalSince1970: created),
                        metadata: SessionMetadata(group: group))
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("workspace-launch-" + UUID().uuidString)
    }

    private func makeRepository(in root: URL, name: String) throws -> URL {
        let repository = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
        return repository
    }
}
#endif
