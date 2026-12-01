#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI

/// One session's terminal below the toolbar; status, read-only and restore live in the toolbar
/// (UI icon spec §6.3).
struct SessionPageView: View {
    @Bindable var model: AppModel
    let terminalID: TerminalSessionID
    @State private var screenUnavailable = false
    @State private var claudePermission = ClaudePermissionModel()
    @Environment(\.windowIsVisible) private var windowIsVisible
    @Environment(\.scenePhase) private var scenePhase

    /// Permission watching belongs to the selected terminal's actual display. A hidden,
    /// minimized, covered or inactive window stops the subscription; the toolbar status is
    /// independent and is never changed by this view.
    private var permissionDisplayVisible: Bool {
        windowIsVisible && scenePhase == .active && model.route == .session(terminalID)
    }

    var body: some View {
        if let session = model.session(terminalID) {
            Group {
                if session.surface == .conversation {
                    ConversationPage(model: model, terminalID: terminalID)
                } else {
                    let profile = model.terminalProfile.forSession(session)
                    VStack(spacing: 0) {
                        ClaudePermissionBanner(model: claudePermission)
                        ZStack {
                            if screenUnavailable {
                                VStack(spacing: 12) {
                                    Text(session.process.isLive ? Strings.readOnlyTerminal : Strings.retainedScreenHelp).foregroundStyle(.secondary)
                                    if session.process.isLive {
                                        Button(Strings.reconnect) { screenUnavailable = false }
                                    }
                                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(Color(nsColor: model.detailCardColor(for: .session(terminalID)) ?? .windowBackgroundColor))
                            } else {
                                TerminalAttachmentView(host: model.host, terminalID: terminalID, profile: profile,
                                    allowsInput: session.process.isLive, onUnavailable: { screenUnavailable = true },
                                    onAttachmentEvent: { [model, terminalID] in model.reportOpenCodeTabsAttachmentEvent(terminalID, event: $0) },
                                    permissionModel: claudePermission,
                                    permissionDisplayVisible: permissionDisplayVisible)
                                    .id(TerminalAttachmentView.ProfileKey(profile))
                                    .opacity(session.process.isLive ? 1 : 0.6)
                            }
                        }
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                AgentFamilyFloatingPanel(model: model, main: session)
                    .padding(12)
            }
            .onAppear {
                claudePermission.setDispatchGuard { [model, terminalID] in
                    model.route == .session(terminalID)
                        && model.windowIsVisible
                        && NSApplication.shared.isActive
                }
            }
            .onDisappear {
                claudePermission.detach()
                model.withdrawOpenCodeTabs(terminalID)
                if model.route != .session(terminalID) {
                    Task { [model, terminalID] in
                        guard model.route != .session(terminalID) else { return }
                        await model.reportControl(terminalID, controlling: true)
                    }
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
#endif
