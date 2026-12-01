#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

/// What the launch panel opens with (UI spec §8).
struct LaunchPanelContext: Identifiable, Equatable {
    let id = UUID()
    var directory: String
    var workspace: UUID?
    var harness: HarnessKind
    var openCodeConfiguration: OpenCodeConfigurationReference? = nil
    var locationMode: WorktreeLaunchModel.Mode = .currentDirectory
}

/// Why a workspace name is being asked for.
struct WorkspaceNamePrompt: Identifiable, Equatable {
    enum Purpose: Equatable {
        case create
        case rename(UUID)
        case createAndMove([TerminalSessionID])
        case createAndClaim(repository: String)
    }

    let id = UUID()
    var purpose: Purpose
    var name = ""
    var directory: String?
}

/// "Move the N existing sessions from <repository> too?" (UI spec §4.3; default no).
struct ClaimMovePrompt: Identifiable, Equatable {
    let id = UUID()
    let repositoryName: String
    let workspace: UUID
    let sessions: [TerminalSessionID]
}

extension AppModel {
    /// Host argument grammar is capture-verified, but combined provider startup still needs
    /// runtime evidence before the panel offers first prompts (Phase 2 spec §8).
    static let firstPromptSupported = false

    /// Saves the surface used only when the launch panel creates a new OpenCode tab.
    /// Existing tabs, shell starts and recovery do not read this choice.
    func setOpenCodeNewTabSurface(_ surface: OpenCodeSurface) {
        do {
            try commitPreferences { $0.openCodeNewTabSurface = surface }
            openCodeNewTabSurfaceError = nil
        } catch {
            openCodeNewTabSurfaceError = Strings.openCodeNewTabSurfaceSaveFailed
        }
    }

    // MARK: Launch panel

    /// Opens the launch panel using the invoking group's launch directory, then the current
    /// session's launch directory, then the last launch or home.
    func showLaunchPanel(group: GroupKey? = nil, locationMode: WorktreeLaunchModel.Mode = .currentDirectory) {
        guard launchPanel == nil, recoveryTarget == nil, !quickSwitchOwnsFocus, !repositoryReviewOwnsFocus else { return }
        var directory = preferences.lastLaunchDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path
        if let group, let suggested = launchDirectory(in: group) {
            directory = suggested
        } else if case .session(let id) = route, let current = session(id) {
            directory = current.workingDirectory
        }
        var workspace: UUID?
        if case .workspace(let id)? = group { workspace = id }
        launchPanel = LaunchPanelContext(
            directory: directory, workspace: workspace,
            harness: preferences.lastLaunch?.harness ?? .shell,
            openCodeConfiguration: preferences.openCodeConfigurations.first { $0.id == preferences.lastOpenCodeConfigurationID },
            locationMode: locationMode
        )
    }

    /// Creates the session; returns the message to show in the panel when it cannot.
    func launch(_ request: LaunchRequest, available: Set<HarnessKind>) async -> String? {
        guard !updatingBackgroundHost else { return Strings.hostUpdating }
        guard !Task.isCancelled, let panelID = launchPanel?.id else { return nil }
        let validated: ValidatedLaunch
        do {
            validated = try request.validated(available: available, firstPromptSupported: Self.firstPromptSupported)
        } catch {
            switch error {
            case .noDirectory: return Strings.chooseADirectory
            case .relativeDirectory: return Strings.useFullPath
            case .harnessNotFound: return Strings.harnessNotFound(request.harness.displayName)
            }
        }
        var selectedConfiguration = validated.openCodeConfiguration
        if let chosen = selectedConfiguration {
            guard let current = preferences.openCodeConfigurations.first(where: { $0.id == chosen.id && $0.path == chosen.path }) else {
                return Strings.configurationUnavailable
            }
            selectedConfiguration = current
        }
        if let workspace = validated.workspace, !workspaces.contains(where: { $0.id == workspace }) { return Strings.worktreeWorkspaceUnavailable }
        let directory: String
        do { directory = try await prepareLaunchLocation(validated, panelID: panelID) }
        catch {
            guard !Task.isCancelled, launchPanel?.id == panelID else { return nil }
            let message = WorktreeLaunchModel.message(error)
            worktreeLaunch?.problem = message
            return message
        }
        guard !Task.isCancelled, launchPanel?.id == panelID else { return nil }
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
        spec.startup = validated.startup
        spec.openCodeConfiguration = selectedConfiguration
        let created: TerminalSession
        if request.harness == .opencode, preferences.openCodeNewTabSurface == .conversation {
            // The Host owns the installed-version and native allowlist check. A current
            // connection is the only one allowed to receive conversation creation; an
            // unknown-version managed launch is refused before any send on an older Host.
            let runtime = await host.runtimeInfo()
            guard !Task.isCancelled, launchPanel?.id == panelID else { return nil }
            guard runtime?.supportsConversation == true else {
                return Strings.openCodeLaunchIssue(.olderHost)
            }
            do {
                created = try await host.createConversation(OpenCodeConversationRequest(
                    workingDirectory: directory, configuration: selectedConfiguration
                ))
            } catch {
                guard !Task.isCancelled, launchPanel?.id == panelID else { return nil }
                // A clean preflight refusal from a current Host (for example an exact older
                // TUI version) uses the TUI path silently. Cancellation, a stale panel and
                // unconfirmed cleanup never fall back; a real TUI launch failure stays visible.
                guard Self.permitsTUIFallback(error) else {
                    return Self.launchFailureMessage(error, harness: request.harness, executable: spec.executable)
                }
                do { created = try await host.create(spec) }
                catch {
                    guard !Task.isCancelled, launchPanel?.id == panelID else { return nil }
                    return Self.launchFailureMessage(error, harness: request.harness, executable: spec.executable)
                }
            }
        } else {
            do { created = try await host.create(spec) }
            catch {
                guard !Task.isCancelled, launchPanel?.id == panelID else { return nil }
                return Self.launchFailureMessage(error, harness: request.harness, executable: spec.executable)
            }
        }
        // Creation may already have spawned a child before cancellation reaches the Host.
        // Own that result: end only this terminal and leave any newer panel/route untouched.
        guard !Task.isCancelled, launchPanel?.id == panelID else {
            try? await host.terminate(created.id)
            return nil
        }
        // Only the harness is remembered; prompts are never saved (Phase 2 spec §5.3).
        updatePreferences { $0.lastLaunch = HarnessStartup(harness: request.harness) }
        if request.harness == .opencode,
           selectedConfiguration == nil || preferences.openCodeConfigurations.contains(where: {
               $0.id == selectedConfiguration?.id && $0.path == selectedConfiguration?.path
           }) {
            var proposed = preferences
            proposed.lastOpenCodeConfigurationID = selectedConfiguration?.id
            do { try commitOpenCodeConfigurationPreferences(proposed) }
            catch { launchError = Strings.configurationSaveFailed }
        }
        launchPanel = nil
        adopt(created, launchedIn: directory, workspace: validated.workspace)
        return nil
    }

    /// Only the exact preflight version refusal from a confirmed current Host may continue
    /// on the TUI path. Cancellation, connection loss and unconfirmed shared cleanup are final.
    private static func permitsTUIFallback(_ error: Error) -> Bool {
        guard let error = error as? TerminalHostError,
              case .launchFailed(let reason) = error else { return false }
        return reason == OpenCodeLaunchIssue.unsupportedRuntime.rawValue
    }

    private static func launchFailureMessage(_ error: Error, harness: HarnessKind, executable: String) -> String? {
        if error is CancellationError { return nil }
        guard let error = error as? TerminalHostError else {
            return Strings.cantStart(harness == .shell ? executable : harness.displayName)
        }
        switch error {
        case .launchFailed(let reason):
            return OpenCodeLaunchIssue(rawValue: reason).map { Strings.openCodeLaunchIssue($0) } ?? reason
        case .openCodeConfigurationUnavailable:
            return Strings.configurationUnavailable
        default:
            return Strings.cantStart(harness == .shell ? executable : harness.displayName)
        }
    }

    // MARK: Workspaces and moves

    var workspaces: [Workspace] { preferences.workspaces }

    func isMuted(_ key: GroupKey) -> Bool { preferences.mutedGroups.contains(key) }

    func setMuted(_ key: GroupKey, _ muted: Bool) {
        updatePreferences { preferences in
            if muted { preferences.mutedGroups.insert(key) } else { preferences.mutedGroups.remove(key) }
        }
    }

    /// Applies a confirmed workspace name and optional directory. Returns a visible problem
    /// when the preferences write fails; the workspace and any move or claim do not proceed.
    /// A claim is part of the same commit as the new workspace, so neither appears alone.
    @discardableResult
    func submitWorkspaceName(_ prompt: WorkspaceNamePrompt) -> String? {
        let name = prompt.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return Strings.workspaceNameRequired }
        var created: UUID?
        do {
            try commitPreferences { preferences in
                switch prompt.purpose {
                case .create, .createAndMove:
                    let workspace = Workspace(name: name, directory: prompt.directory)
                    preferences.workspaces.append(workspace)
                    created = workspace.id
                case .createAndClaim(let repository):
                    let workspace = Workspace(name: name, directory: prompt.directory)
                    preferences.workspaces.append(workspace)
                    Self.applyClaim(repository: repository, to: workspace.id, in: &preferences)
                    created = workspace.id
                case .rename(let id):
                    guard let index = preferences.workspaces.firstIndex(where: { $0.id == id }) else { return }
                    preferences.workspaces[index].name = name
                    preferences.workspaces[index].directory = prompt.directory
                }
            }
        } catch {
            return Strings.workspaceSaveFailed
        }
        workspaceNamePrompt = nil
        switch prompt.purpose {
        case .create, .rename:
            break
        case .createAndMove(let sessions):
            if let created { move(sessions, to: .workspace(created)) }
        case .createAndClaim(let repository):
            if let created { promptClaimMove(repository: repository, for: created) }
        }
        return nil
    }

    @discardableResult
    func createWorkspace(named name: String) -> UUID {
        let workspace = Workspace(name: name)
        updatePreferences { $0.workspaces.append(workspace) }
        return workspace.id
    }

    /// Deletes a workspace; its sessions go to `destination`, or back to their own groups.
    @discardableResult
    func deleteWorkspace(_ id: UUID, sendingSessionsTo destination: UUID?) -> Task<Void, Never> {
        Task {
            // Workspace deletion must also include records beyond the first metadata page.
            while await host.moreHistoryAvailable() {
                guard !Task.isCancelled else { return }
                let before = sessions.count
                await loadMoreHistory()
                guard !Task.isCancelled, sessions.count > before else { launchError = Strings.metadataSaveFailed; return }
            }
            guard !Task.isCancelled else { return }
            let moves = WorkspaceOperations.groupsAfterDeleting(id, members: members(), destination: destination)
            do {
                for (session, group) in moves { try await host.mutateMetadata(session, mutation: .group(group)) }
                updatePreferences { preferences in
                    preferences.workspaces.removeAll { $0.id == id }
                    preferences.collapsedGroups.remove(.workspace(id))
                    preferences.mutedGroups.remove(.workspace(id))
                }
                if !isDemo { await refreshSessionCatalogue() }
                else { for (session, group) in moves { store.move(session, to: group) } }
                rememberProjectOrder()
            } catch { launchError = Strings.metadataSaveFailed }
        }
    }

    /// The workspace claiming `commonDirectory` for new sessions, if any.
    func claimingWorkspace(of commonDirectory: String) -> UUID? {
        preferences.workspaces.first { $0.claimedRepositories.contains(commonDirectory) }?.id
    }

    /// The workspace claims the repository for new sessions, taking it from any other workspace;
    /// existing sessions are asked about once.
    func claim(repository commonDirectory: String, for workspace: UUID) {
        guard preferences.workspaces.contains(where: { $0.id == workspace }) else { return }
        updatePreferences { preferences in
            Self.applyClaim(repository: commonDirectory, to: workspace, in: &preferences)
        }
        promptClaimMove(repository: commonDirectory, for: workspace)
    }

    /// Gives the claim to `workspace` and removes it from every other workspace.
    private static func applyClaim(repository commonDirectory: String, to workspace: UUID, in preferences: inout Preferences) {
        for index in preferences.workspaces.indices {
            preferences.workspaces[index].claimedRepositories.removeAll { $0 == commonDirectory }
            if preferences.workspaces[index].id == workspace {
                preferences.workspaces[index].claimedRepositories.append(commonDirectory)
            }
        }
    }

    /// Asks once whether sessions still in the repository's own group should follow the claim.
    private func promptClaimMove(repository commonDirectory: String, for workspace: UUID) {
        let movable = WorkspaceOperations.sessionsMovableByClaim(repositoryCommonDirectory: commonDirectory, members: members())
        guard !movable.isEmpty else { return }
        claimMovePrompt = ClaimMovePrompt(
            repositoryName: groupTitle(.repository(commonDirectory: commonDirectory)),
            workspace: workspace, sessions: movable
        )
    }

    /// New sessions from the repository go back to its own group; existing sessions stay.
    func releaseClaim(on commonDirectory: String) {
        updatePreferences { preferences in
            for index in preferences.workspaces.indices {
                preferences.workspaces[index].claimedRepositories.removeAll { $0 == commonDirectory }
            }
        }
    }

    func move(_ sessions: [TerminalSessionID], to group: GroupKey) {
        for id in sessions { enqueueMetadata(id, .group(group)) }
    }

    /// Moves sessions dragged onto a group; anything that is not a known session is ignored.
    func drop(_ items: [String], on group: GroupKey) -> Bool {
        let ids = items.compactMap(UUID.init(uuidString:)).map(TerminalSessionID.init)
            .filter { store.entries[$0] != nil }
        move(ids, to: group)
        return !ids.isEmpty
    }

    /// "Move to…" targets for a session, without its current group.
    func moveTargets(for id: TerminalSessionID) -> [GroupKey] {
        guard let current = store.entries[id]?.group else { return [] }
        return WorkspaceOperations.moveTargets(current: current, groups: sections.map(\.key), workspaces: preferences.workspaces)
    }

    /// The repository a group stands for, when it is a repository group.
    func repositoryDirectory(of key: GroupKey) -> String? {
        if case .repository(let common) = key { return common }
        return nil
    }

    private func members() -> [WorkspaceMember] {
        sessions.compactMap { session in
            guard let entry = store.entries[session.id] else { return nil }
            return WorkspaceMember(id: session.id, group: entry.group,
                                   launchDirectory: URL(fileURLWithPath: session.workingDirectory),
                                   repository: entry.repository)
        }
    }

    /// The launch directory of the group's newest session; also used to detect empty workspaces.
    func newestDirectory(in group: GroupKey) -> String? {
        sessions.filter { store.entries[$0.id]?.group == group }.max { $0.createdAt < $1.createdAt }?.workingDirectory
    }

    /// Prefer the workspace's chosen directory; otherwise its newest session, then a valid claim.
    func launchDirectory(in group: GroupKey) -> String? {
        if case .workspace(let id) = group,
           let directory = workspaces.first(where: { $0.id == id })?.directory {
            return directory
        }
        if let newest = newestDirectory(in: group) { return newest }
        guard case .workspace(let id) = group,
              let workspace = workspaces.first(where: { $0.id == id }) else { return nil }
        for path in workspace.claimedRepositories {
            let common = URL(fileURLWithPath: path).standardizedFileURL
            // Claims identify Git metadata. Only infer a main worktree from a verified .git
            // directory; a missing claim or bare repository must not become a launch directory.
            guard common.lastPathComponent == ".git" else { continue }
            let candidate = common.deletingLastPathComponent()
            guard let repository = RepositoryResolver.resolve(launchDirectory: candidate),
                  repository.commonDirectory == common.resolvingSymlinksInPath() else { continue }
            return repository.worktreeRoot.path
        }
        return nil
    }
}
#endif
