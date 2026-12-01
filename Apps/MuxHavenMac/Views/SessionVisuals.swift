#if os(macOS)
import MuxHavenCore
import SwiftUI

extension TerminalSession {
    /// The harness running now, or the kind the terminal was launched as.
    var currentHarness: HarnessKind {
        if let activity, !activity.ended { return activity.harness }
        return harness
    }

    /// The latest attention text from a running harness, sanitized.
    var attentionText: String? {
        guard let activity, !activity.ended, let text = activity.status.attention, !text.isEmpty else { return nil }
        return AttentionText.sanitize(text)
    }
}

extension GroupKey {
    /// Every kind of group uses the same symbol (sidebar frame design §3).
    var symbolName: String { "folder" }
}

/// Actions shared by the Home context menu and the session page's More menu.
struct SessionActions: View {
    let model: AppModel
    let session: TerminalSession

    var body: some View {
        let pinned = model.store.entries[session.id]?.pinned ?? false
        Button(pinned ? Strings.unpin : Strings.pin) { model.setPinned(session.id, !pinned) }
        Button(Strings.renameMenu) { model.renameTarget = session.id }
        Button(Strings.newConfiguredSession) { model.showOpenCodeLaunchPanel(from: session) }
        if model.canOfferHostUpgrade(session) {
            Button(Strings.hostUpgradeTerminal) {
                Task { await model.explainHostUpgrade(session) }
            }
            .help(Strings.hostUpgradeTerminalHelp)
        }
        Menu(Strings.moveTo) {
            ForEach(model.moveTargets(for: session.id), id: \.self) { key in
                Button {
                    model.move([session.id], to: key)
                } label: {
                    Label(model.groupTitle(key), systemImage: key.symbolName)
                }
            }
            Divider()
            Button(Strings.newWorkspaceMenu) {
                model.workspaceNamePrompt = WorkspaceNamePrompt(purpose: .createAndMove([session.id]))
            }
        }
        Divider()
        if session.process.isLive {
            Button(Strings.endSessionMenu, role: .destructive) {
                model.endTarget = AppModel.EndRequest(session: session.id,
                                                      displayName: model.displayName(session),
                                                      disposition: .end)
            }
            if model.canOfferEndAndForget(session) {
                Button(Strings.endAndForgetMenu, role: .destructive) {
                    Task { await model.reviewEndAndForget(session.id) }
                }
            }
        } else {
            Button(Strings.forget) { Task { await model.forget(session.id) } }
        }
    }
}

/// Actions for a group, shared by Home card headers and sidebar section headers.
struct GroupActions: View {
    let model: AppModel
    let key: GroupKey

    var body: some View {
        Button(Strings.newSessionHereMenu) { model.showLaunchPanel(group: key) }
        let muted = model.isMuted(key)
        Button(muted ? Strings.unmute : Strings.mute) { model.setMuted(key, !muted) }
        if let repository = model.repositoryDirectory(of: key) {
            Menu(Strings.addToWorkspace) {
                let claimedBy = model.claimingWorkspace(of: repository)
                ForEach(model.workspaces) { workspace in
                    Toggle(workspace.name, isOn: Binding(
                        get: { claimedBy == workspace.id },
                        set: { $0 ? model.claim(repository: repository, for: workspace.id) : model.releaseClaim(on: repository) }
                    ))
                }
                if !model.workspaces.isEmpty { Divider() }
                Button(Strings.newWorkspaceMenu) {
                    model.workspaceNamePrompt = WorkspaceNamePrompt(purpose: .createAndClaim(repository: repository))
                }
            }
        }
        if case .workspace(let id) = key {
            let claimed = model.workspaces.first { $0.id == id }?.claimedRepositories ?? []
            if !claimed.isEmpty {
                Menu(Strings.claimedRepositories) {
                    ForEach(claimed, id: \.self) { repository in
                        Toggle(model.groupTitle(.repository(commonDirectory: repository)), isOn: Binding(
                            get: { true }, set: { if !$0 { model.releaseClaim(on: repository) } }
                        ))
                    }
                }
            }
            Divider()
            let workspace = model.workspaces.first { $0.id == id }
            Button(Strings.editWorkspaceMenu) {
                model.workspaceNamePrompt = WorkspaceNamePrompt(
                    purpose: .rename(id), name: workspace?.name ?? model.groupTitle(key),
                    directory: workspace?.directory
                )
            }
            Button(Strings.deleteWorkspaceMenu, role: .destructive) { model.deleteWorkspaceTarget = id }
        }
    }
}

/// Shown after a muted group's name.
struct MutedMark: View {
    var body: some View {
        Image(systemName: "bell.slash")
            .font(.caption)
            .foregroundStyle(.secondary)
            .help(Strings.muted)
            .accessibilityLabel(Strings.muted)
    }
}
#endif
