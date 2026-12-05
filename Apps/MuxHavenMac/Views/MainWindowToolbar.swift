#if os(macOS)
import MuxHavenCore
import SwiftUI

/// Shared window actions; command ownership and session behavior stay in the model.
/// On a session page a session group precedes the global group (UI icon spec §6.2).
struct MainWindowToolbar: ToolbarContent {
    let model: AppModel

    var body: some ToolbarContent {
        if case .session(let id) = model.route, let session = model.session(id) {
            if model.openCodeSurfaceToggle(id) != nil || model.openCodeTabStripState(id) != nil {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        if let target = model.openCodeSurfaceToggle(id) {
                            OpenCodeSurfaceControl(model: model, terminalID: id, target: target)
                        }
                        if let state = model.openCodeTabStripState(id) {
                            OpenCodeNativeTabStrip(model: model, terminalID: id, state: state)
                                .frame(width: max(180, min(760, model.openCodeTabsDetailWidth - 270)))
                        }
                    }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if let child = model.agentChild(for: session) {
                    Button {
                        Task { await model.returnAgentChildToMain(child) }
                    } label: {
                        Label(Strings.returnToMain, systemImage: "arrow.uturn.backward")
                    }
                    .help(Strings.returnToMainHelp)
                    .accessibilityIdentifier("agent-return-to-main")
                }
                if model.readOnlySessions.contains(id), session.process.isLive {
                    Button {
                        model.takeControlTarget = id
                    } label: {
                        Label(Strings.takeControl, systemImage: "lock")
                    }
                    .help(Strings.readOnlyTerminal)
                    .accessibilityIdentifier("terminal-take-control")
                }
                if !session.process.isLive {
                    Button {
                        model.recoveryTarget = session
                    } label: {
                        Label(Strings.restoreSession, systemImage: "arrow.counterclockwise")
                    }
                    .help(Strings.retainedScreenHelp)
                    .accessibilityIdentifier("terminal-restore")
                }
                if let spec = StatusIndicatorSpec.make(label: session.presentedStatusLabel, process: session.process) {
                    // A fresh button per session, so switching sessions neither bounces nor keeps a popover open.
                    SessionStatusButton(model: model, session: session, spec: spec)
                        .id(session.id)
                }
                Button { model.openRepositoryReview() } label: {
                    Label(Strings.changes, systemImage: "doc.text.magnifyingglass")
                }
                .help(Strings.changes)
                .accessibilityIdentifier("repository-changes")
                Menu {
                    SessionActions(model: model, session: session)
                } label: {
                    Label(Strings.more, systemImage: "ellipsis")
                }
                .menuIndicator(.hidden)
                .help(Strings.more)
                .accessibilityIdentifier("terminal-session-actions")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.openAutomations() } label: {
                Label(Strings.automations, systemImage: "calendar.badge.clock")
            }
            .help(Strings.automationsHelp)
            .accessibilityIdentifier("toolbar-automations")
            if !model.sessionsNeedingYou.isEmpty {
                Button {
                    model.openNextNeedingYou()
                } label: {
                    Label(Strings.needsYou(model.sessionsNeedingYou.count), systemImage: "hand.raised.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.orange)
                }
                .tint(.orange)
                .help(Strings.openNextNeedingYou)
                .accessibilityLabel("\(Strings.needsYou(model.sessionsNeedingYou.count)) · \(Strings.openNextNeedingYou)")
            }
            Menu {
                if model.agentOrchestrationSupport {
                    Button(Strings.newMainSession) { Task { await model.newAgentMain() } }
                    Divider()
                }
                Button(Strings.newShell) { Task { await model.newShell() } }
                Button(Strings.newShellInFolder) { Task { await model.newShellInFolder() } }
                Divider()
                Button(Strings.newWorkspaceMenu) {
                    model.workspaceNamePrompt = WorkspaceNamePrompt(purpose: .create)
                }
            } label: {
                Label(Strings.newSession, systemImage: "plus")
                    .accessibilityLabel(Strings.newSession)
            } primaryAction: {
                model.showLaunchPanel()
            }
            .help(Strings.newSessionMenu)
        }
    }
}

/// The GUI/TUI surface choice for an OpenCode record. The Host still owns authorization,
/// generation and version checks; this control only exposes the advisory choice.
private struct OpenCodeSurfaceControl: View {
    let model: AppModel
    let terminalID: TerminalSessionID
    let target: OpenCodeSurface

    private var current: OpenCodeSurface { target == .conversation ? .tui : .conversation }

    var body: some View {
        Picker(Strings.openCodeSurfaceToggle, selection: Binding(
            get: { current.rawValue },
            set: { raw in
                guard let next = OpenCodeSurface(rawValue: raw), next != current else { return }
                let conversation = model.conversationModel(for: terminalID)
                let draft = conversation.draft
                Task {
                    await model.switchSurface(
                        terminalID, to: next, draft: draft.isEmpty ? nil : draft
                    )
                }
            }
        )) {
            Label(Strings.openCodeConversationSurface, systemImage: "bubble.left")
                .tag(OpenCodeSurface.conversation.rawValue)
            Label(Strings.openCodeTerminalSurface, systemImage: "terminal")
                .tag(OpenCodeSurface.tui.rawValue)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .help(Strings.openCodeSurfaceToggle)
        .disabled(model.openCodeSurfaceSwitching.contains(terminalID))
        .accessibilityLabel(Strings.openCodeSurfaceToggle)
        .accessibilityIdentifier("opencode-surface-toggle")
    }
}

/// The session's status indicator in the toolbar; clicking shows its details.
private struct SessionStatusButton: View {
    let model: AppModel
    let session: TerminalSession
    let spec: StatusIndicatorSpec
    @State private var showing = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            StatusIndicator(spec: spec, showsElapsed: true)
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            SessionStatusPopover(model: model, session: session)
        }
        .accessibilityIdentifier("terminal-session-status")
    }
}
#endif
