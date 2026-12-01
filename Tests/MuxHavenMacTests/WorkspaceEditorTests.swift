#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

@MainActor
struct WorkspaceEditorTests {
    init() { _ = NSApplication.shared }

    @Test func explicitDirectoryWinsAndClearingFallsBackToNewestSession() {
        let workspace = Workspace(name: "Projects", directory: "/synthetic/projects")
        let model = makeModel(workspaces: [workspace])
        let group = GroupKey.workspace(workspace.id)
        model.apply([terminal(directory: "/synthetic/newest", group: group, created: 2)])

        model.showLaunchPanel(group: group)
        #expect(model.launchPanel?.directory == "/synthetic/projects")
        #expect(model.newestDirectory(in: group) == "/synthetic/newest")

        #expect(model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .rename(workspace.id), name: "Projects", directory: nil
        )) == nil)
        #expect(model.workspaces.first?.directory == nil)

        model.launchPanel = nil
        model.showLaunchPanel(group: group)
        #expect(model.launchPanel?.directory == "/synthetic/newest")
    }

    @Test func editingPersistsNameAndDirectoryWithoutChangingIdentityClaimsOrSessions() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        let workspace = Workspace(
            name: "Old", claimedRepositories: ["/synthetic/repo/.git"], directory: "/synthetic/old"
        )
        let model = makeModel(store: store)
        model.updatePreferences { $0.workspaces = [workspace] }
        let group = GroupKey.workspace(workspace.id)
        let session = terminal(directory: "/synthetic/session", group: group, created: 1)
        model.apply([session])

        let failure = model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .rename(workspace.id), name: "  New name  ", directory: "/synthetic/new"
        ))

        #expect(failure == nil)
        let edited = try #require(model.workspaces.first)
        #expect(edited.id == workspace.id)
        #expect(edited.name == "New name")
        #expect(edited.claimedRepositories == workspace.claimedRepositories)
        #expect(edited.directory == "/synthetic/new")
        #expect(model.sessions.map(\.id) == [session.id])
        #expect(model.store.entries[session.id]?.group == group)
        #expect(try store.load().workspaces == [edited])
    }

    @Test func createPurposesPersistTheChosenDirectory() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        let model = makeModel(store: store)

        #expect(model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .create, name: "Plain", directory: "/synthetic/plain"
        )) == nil)
        let plain = try #require(model.workspaces.last)
        #expect(plain.directory == "/synthetic/plain")

        let session = terminal(directory: "/synthetic/elsewhere",
                               group: .directory(path: "/synthetic/elsewhere"), created: 1)
        model.apply([session])
        #expect(model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .createAndMove([session.id]), name: "Moved", directory: "/synthetic/moved"
        )) == nil)
        let moved = try #require(model.workspaces.last)
        #expect(moved.directory == "/synthetic/moved")
        await waitUntil { model.store.entries[session.id]?.group == .workspace(moved.id) }
        #expect(model.store.entries[session.id]?.group == .workspace(moved.id))

        #expect(model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .createAndClaim(repository: "/synthetic/repo/.git"),
            name: "Claimed", directory: "/synthetic/claimed"
        )) == nil)
        let claimed = try #require(model.workspaces.last)
        #expect(claimed.directory == "/synthetic/claimed")
        #expect(claimed.claimedRepositories == ["/synthetic/repo/.git"])
        #expect(try store.load().workspaces.compactMap(\.directory)
                == ["/synthetic/plain", "/synthetic/moved", "/synthetic/claimed"])
    }

    @Test func createAndClaimSavesClaimWithTheWorkspaceBeforeAskingToMove() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        let repository = "/synthetic/repo/.git"
        let existing = Workspace(name: "Existing", claimedRepositories: [repository])
        let model = makeModel(isDemo: false, store: store)
        model.updatePreferences { $0.workspaces = [existing] }
        let session = terminal(directory: "/synthetic/repo",
                               group: .repository(commonDirectory: repository), created: 1)
        model.apply([session])
        let prompt = WorkspaceNamePrompt(
            purpose: .createAndClaim(repository: repository),
            name: "Claimed", directory: "/synthetic/claimed"
        )
        model.workspaceNamePrompt = prompt

        #expect(model.submitWorkspaceName(prompt) == nil)
        let created = try #require(model.workspaces.last)
        #expect(created.name == "Claimed")
        #expect(created.directory == "/synthetic/claimed")
        #expect(created.claimedRepositories == [repository])
        #expect(model.workspaces.first?.claimedRepositories.isEmpty == true)
        #expect(model.workspaceNamePrompt == nil)
        #expect(model.claimMovePrompt?.workspace == created.id)
        #expect(model.claimMovePrompt?.sessions == [session.id])
        // Asking precedes moving: the session stays in its repository group until accepted.
        #expect(model.store.entries[session.id]?.group == .repository(commonDirectory: repository))
        let saved = try store.load()
        #expect(saved.workspaces.map(\.name) == ["Existing", "Claimed"])
        #expect(saved.workspaces.first?.claimedRepositories.isEmpty == true)
        #expect(saved.workspaces.last?.claimedRepositories == [repository])
    }

    @Test func failedCreateAndClaimKeepsTheEditorOpenAndChangesNoClaim() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeDirectory = root.appendingPathComponent("preferences")
        let store = PreferencesStore(directory: storeDirectory)
        let repository = "/synthetic/repo/.git"
        let existing = Workspace(name: "Existing", claimedRepositories: [repository])
        let model = makeModel(isDemo: false, store: store)
        model.updatePreferences { $0.workspaces = [existing] }
        #expect(try store.load().workspaces == [existing])
        // A real store whose next write fails: replace its directory with a file.
        try FileManager.default.removeItem(at: storeDirectory)
        try Data().write(to: storeDirectory)
        let session = terminal(directory: "/synthetic/repo",
                               group: .repository(commonDirectory: repository), created: 1)
        model.apply([session])
        let prompt = WorkspaceNamePrompt(
            purpose: .createAndClaim(repository: repository),
            name: "Claimed", directory: "/synthetic/claimed"
        )
        model.workspaceNamePrompt = prompt
        let before = model.preferences

        #expect(model.submitWorkspaceName(prompt) == Strings.workspaceSaveFailed)
        #expect(model.preferences == before)
        #expect(model.workspaces == [existing])
        #expect(model.workspaces.first?.claimedRepositories == [repository])
        #expect(model.workspaceNamePrompt == prompt)
        #expect(model.claimMovePrompt == nil)
        #expect(model.store.entries[session.id]?.group == .repository(commonDirectory: repository))
    }

    @Test func productionWithoutAStoreFailsWithoutPublishingTheWorkspace() {
        let repository = "/synthetic/repo/.git"
        let existing = Workspace(name: "Existing", claimedRepositories: [repository])
        let model = makeModel(isDemo: false)
        model.updatePreferences { $0.workspaces = [existing] }
        let session = terminal(directory: "/synthetic/repo",
                               group: .repository(commonDirectory: repository), created: 1)
        model.apply([session])
        let prompt = WorkspaceNamePrompt(
            purpose: .createAndClaim(repository: repository),
            name: "Claimed", directory: "/synthetic/claimed"
        )
        model.workspaceNamePrompt = prompt
        let before = model.preferences

        #expect(model.submitWorkspaceName(prompt) == Strings.workspaceSaveFailed)
        #expect(model.preferences == before)
        #expect(model.workspaces == [existing])
        #expect(model.workspaceNamePrompt == prompt)
        #expect(model.claimMovePrompt == nil)
    }

    @Test func demoWithoutAStoreKeepsInMemoryWorkspaces() {
        let model = makeModel()
        let prompt = WorkspaceNamePrompt(
            purpose: .create, name: "Offline", directory: "/synthetic/offline"
        )
        model.workspaceNamePrompt = prompt

        #expect(model.submitWorkspaceName(prompt) == nil)
        #expect(model.workspaces.map(\.name) == ["Offline"])
        #expect(model.workspaces.first?.directory == "/synthetic/offline")
        #expect(model.workspaceNamePrompt == nil)
    }

    @Test func blankNamesAndFailedSavesDoNotCreateMoveOrClaim() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let notADirectory = root.appendingPathComponent("preferences")
        try Data().write(to: notADirectory)
        let model = makeModel(store: PreferencesStore(directory: notADirectory))
        let repository = "/synthetic/repo/.git"
        let session = terminal(directory: "/synthetic/repo",
                               group: .repository(commonDirectory: repository), created: 1)
        model.apply([session])
        let before = model.preferences

        #expect(model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .create, name: "   ", directory: "/synthetic/blank"
        )) == Strings.workspaceNameRequired)
        #expect(model.preferences == before)

        #expect(model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .createAndClaim(repository: repository),
            name: "Claimed", directory: "/synthetic/claimed"
        )) == Strings.workspaceSaveFailed)
        #expect(model.workspaces.isEmpty)
        #expect(model.claimMovePrompt == nil)
        #expect(model.preferences == before)

        #expect(model.submitWorkspaceName(WorkspaceNamePrompt(
            purpose: .createAndMove([session.id]), name: "Moved", directory: "/synthetic/moved"
        )) == Strings.workspaceSaveFailed)
        await Task.yield()
        #expect(model.store.entries[session.id]?.group == .repository(commonDirectory: repository))
    }

    @Test func cancellingTheEditorChangesNothing() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        let workspace = Workspace(name: "Projects", directory: "/synthetic/projects")
        let model = makeModel(store: store)
        model.updatePreferences { $0.workspaces = [workspace] }
        let before = model.preferences

        model.workspaceNamePrompt = WorkspaceNamePrompt(
            purpose: .rename(workspace.id), name: "Draft", directory: "/synthetic/draft"
        )
        model.workspaceNamePrompt = nil

        #expect(model.preferences == before)
        #expect(try store.load().workspaces == [workspace])
    }

    private func makeModel(workspaces: [Workspace] = [], isDemo: Bool = true,
                           store: PreferencesStore? = nil) -> AppModel {
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")),
                             isDemo: isDemo, preferencesStore: store)
        if !workspaces.isEmpty { model.updatePreferences { $0.workspaces = workspaces } }
        return model
    }

    private func terminal(directory: String, group: GroupKey, created: TimeInterval) -> TerminalSession {
        TerminalSession(title: "Synthetic shell", workingDirectory: directory, harness: .shell,
                        process: .running, createdAt: Date(timeIntervalSince1970: created),
                        metadata: SessionMetadata(group: group))
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("workspace-editor-" + UUID().uuidString)
    }

    /// Lets the model's queued metadata task finish before asserting its demo-store effect.
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
#endif
