#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI

/// One session's terminal below the toolbar; status, read-only and restore live in the toolbar
/// (UI icon spec §6.3).
struct SessionPageView: View {
    @Bindable var model: AppModel
    let terminalID: TerminalSessionID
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
                        TerminalPresentationPage(model: model, terminalID: terminalID,
                                                 session: session, profile: profile,
                                                 permissionModel: claudePermission,
                                                 permissionDisplayVisible: permissionDisplayVisible)
                            // A profile rebuild replaces the mounted owner, its attempt and
                            // every piece of evidence collected by the previous attachment.
                            .id(TerminalAttachmentView.ProfileKey(profile))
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

/// One mounted screen attachment. Its identity is the profile, so a rebuilt renderer
/// starts with a fresh attempt and cannot accept a late callback from its predecessor.
private struct TerminalPresentationPage: View {
    let model: AppModel
    let terminalID: TerminalSessionID
    let session: TerminalSession
    let profile: TerminalProfile
    let permissionModel: ClaudePermissionModel
    let permissionDisplayVisible: Bool
    @State private var attempt = UUID()
    @State private var status: TerminalPresentationStatus = .idle

    var body: some View {
        ZStack {
            if status.keepsRendererMounted {
                TerminalAttachmentView(
                    host: model.host, terminalID: terminalID,
                    profile: profile, allowsInput: session.process.isLive, process: session.process,
                    onAttachmentEvent: { [model, terminalID] in
                        model.reportOpenCodeTabsAttachmentEvent(terminalID, event: $0)
                    },
                    attempt: attempt,
                    onPresentationStatusChange: { reportedAttempt, reportedStatus in
                        // The second attempt check rejects a callback from a replaced
                        // attachment that arrived after this page was rebuilt.
                        guard reportedAttempt == attempt else { return }
                        status = reportedStatus
                    },
                    permissionModel: permissionModel,
                    permissionDisplayVisible: permissionDisplayVisible
                )
                // Rotating the attempt must also replace the renderer and connection;
                // otherwise the new attempt could never accept its own status.
                .id(attempt)
                .opacity(session.process.isLive ? 1 : 0.6)
                .overlay(alignment: .topTrailing) {
                    if status == .disconnected { disconnectedStatus }
                }
                if let overlay = TerminalPresentationOverlay(status: status) {
                    overlay
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            } else {
                connectionFailure
            }
        }
    }

    private var connectionFailure: some View {
        VStack(spacing: 12) {
            Text(Strings.terminalConnectionFailed).foregroundStyle(.secondary)
            if TerminalPresentationState.isEnded(session.process) {
                Text(Strings.retainedScreenHelp).foregroundStyle(.secondary)
            }
            reconnectButton
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: model.detailCardColor(for: .session(terminalID)) ?? .windowBackgroundColor))
    }

    private var disconnectedStatus: some View {
        HStack(spacing: 8) {
            Text(Strings.terminalScreenDisconnected)
                .font(.callout)
                .allowsHitTesting(false)
            reconnectButton
        }
        .padding(8)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(.regularMaterial)
                .allowsHitTesting(false)
        }
        .padding(8)
    }

    @ViewBuilder private var reconnectButton: some View {
        if status.offersReconnect(for: session.process) {
            Button(Strings.reconnect) {
                attempt = UUID()
                status = .idle
            }
        }
    }
}

/// A non-interactive status card over the terminal while its screen connection is
/// still being established. It never becomes a hit-test barrier, so a genuinely
/// quiet terminal keeps accepting keyboard and pointer input.
private struct TerminalPresentationOverlay: View {
    let status: TerminalPresentationStatus

    init?(status: TerminalPresentationStatus) {
        switch status {
        case .idle, .attaching, .awaitingFirstOutput:
            self.status = status
        case .synchronized, .connectionFailure, .disconnected:
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            if showsProgress {
                ProgressView().controlSize(.small)
            }
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding()
        .accessibilityElement(children: .combine)
    }

    private var showsProgress: Bool {
        switch status {
        case .idle, .attaching, .awaitingFirstOutput: true
        case .synchronized, .connectionFailure, .disconnected: false
        }
    }

    private var message: String {
        switch status {
        case .idle: Strings.openingTerminal
        case .attaching: Strings.connectingToHost
        case .awaitingFirstOutput: Strings.awaitingTerminalScreen
        case .synchronized, .connectionFailure, .disconnected: ""
        }
    }
}
#endif
