#if os(macOS)
import MuxHavenCore
import SwiftUI

/// Persistent sidebar on the left; Home, Settings or one session's terminal on the right.
///
/// The window lays out the sidebar itself rather than using `NavigationSplitView`, whose macOS 26
/// sidebar always floats on its own glass panel; here it shares the window's plane (sidebar frame
/// design §4).
struct ContentView: View {
    @Bindable var model: AppModel
    @State private var renameText = ""
    @State private var quickSwitchDismissalTask: Task<Void, Never>?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasNativeOpenCodeTabs: Bool {
        guard case .session(let id) = model.route else { return false }
        return model.openCodeTabStripState(id) != nil
    }

    var body: some View {
        HStack(spacing: 0) {
            SidebarColumn(model: model)
                // Keeps the resize handle, which straddles the edge, above the detail column.
                .zIndex(1)
            VStack(spacing: 0) {
                if model.isDemo { NoticeBar(.info, symbol: "theatermasks", text: Strings.demoBanner) }
                if let warning = model.quickSwitchPersistenceWarning {
                    NoticeBar(.warning, symbol: "exclamationmark.triangle", text: warning)
                }
                if let problem = model.connectionProblem ?? model.retentionWarning {
                    NoticeBar(.warning, symbol: "exclamationmark.triangle", text: problem,
                              actionTitle: Strings.backgroundSettings) { BackgroundHostService.openSettings() }
                }
                if let notice = model.openCodeSurfaceNotice {
                    NoticeBar(.info, symbol: "info.circle", text: notice)
                }
                if let problem = model.agentOrchestrationProblem {
                    NoticeBar(.warning, symbol: "person.2.slash", text: problem)
                }
                switch model.route {
                case .home:
                    HomeView(model: model)
                case .settings:
                    SettingsView(model: model)
                case .session(let id):
                    SessionPageView(model: model, terminalID: id).id(id)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.openCodeTabsDetailWidth = $0 }
            .modifier(DetailCard(model: model, color: model.detailCardColor(for: model.route)))
        }
        .background(SidebarRevealDriver(model: model, visible: model.sidebarVisible, reduceMotion: reduceMotion))
        // The title bar shows the window's backdrop, so sidebar and title bar read as one plane.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .navigationTitle(model.windowTitle(for: model.route))
        .navigationSubtitle(model.windowSubtitle(for: model.route))
        .toolbar(removing: hasNativeOpenCodeTabs ? .title : nil)
        .toolbar {
            SidebarTitlebarItem(model: model)
            MainWindowToolbar(model: model)
        }
        .environment(\.windowIsVisible, model.windowIsVisible)
        // Reaches under the title bar, whose own background is hidden above; otherwise a transparent
        // window shows the desktop through it.
        .background {
            WindowTranslucency(enabled: model.terminalProfile.backgroundOpacity < 1,
                               theme: model.preferences.appearance)
                .ignoresSafeArea()
        }
        .background(WindowStateObserver(onChange: { isKey, isVisible in
            model.windowIsKey = isKey
            // AppModel pauses only branch display reads; Host health remains independent.
            if model.windowIsVisible != isVisible { model.windowIsVisible = isVisible }
        }, onWindow: { window in
            // App commands compare this exact window with the live key window.
            model.localWorkspaceWindow = window
        }))
        .onAppear {
            model.showWindow = { [openWindow] in openWindow(id: "main") }
            model.openAutomationsWindow = { [openWindow] in openWindow(id: "automations") }
        }
        .alert(Strings.couldntStart, isPresented: isPresented(\.launchError)) {
            Button(Strings.ok) {}
        } message: {
            Text(model.launchError ?? "")
        }
        .alert(Strings.openCodeActionFailed, isPresented: isPresented(\.openCodeTabActionError)) {
            Button(Strings.ok) {}
        } message: { Text(model.openCodeTabActionError ?? "") }
        .alert(Strings.projectOrderSaveTitle, isPresented: isPresented(\.projectOrderError)) {
            Button(Strings.ok) {}
        } message: {
            Text(model.projectOrderError ?? "")
        }
        .alert(Strings.sessionOrderSaveTitle, isPresented: isPresented(\.sessionOrderError)) {
            Button(Strings.ok) {}
        } message: { Text(model.sessionOrderError ?? "") }
        .alert(Strings.renameTitle, isPresented: isPresented(\.renameTarget)) {
            TextField(Strings.name, text: $renameText)
            Button(Strings.rename) {
                if let id = model.renameTarget { model.rename(id, to: renameText) }
            }
            Button(Strings.cancel, role: .cancel) {}
        }
        .onChange(of: model.renameTarget) { _, target in
            renameText = target.flatMap(model.session).map(model.displayName) ?? ""
        }
        .alert(endTitle, isPresented: isPresented(\.endTarget)) {
            Button(endActionTitle, role: .destructive) {
                guard let target = model.endTarget else { return }
                Task {
                    switch target.disposition {
                    case .end: await model.endSession(target.session)
                    case .endAndForget(let review): await model.endSessionAndForget(review)
                    }
                }
            }
            Button(Strings.cancel, role: .cancel) {}
        } message: {
            Text(endMessage)
        }
        .confirmationDialog(Strings.takeControlHelp, isPresented: isPresented(\.takeControlTarget)) {
            Button(Strings.takeControl) {
                if let id = model.takeControlTarget { Task { await model.takeControl(id) } }
            }
            Button(Strings.cancel, role: .cancel) { model.cancelOpenCodeTabIntent() }
        }
        .alert(Strings.restoreFound, isPresented: $model.restorePrompt) {
            Button(Strings.reviewSessions) {
                model.goHome()
                model.recoveryTarget = model.recoveryCandidates.first
            }
            Button(Strings.later, role: .cancel) {}
        } message: { Text(Strings.restoreFoundHelp) }
        .sheet(item: $model.recoveryTarget) { session in
            RecoveryForm(model: model, session: session)
        }
        .sheet(item: $model.hostUpgradePresentation) { _ in
            HostUpgradeReview(model: model)
        }
        .sheet(item: $model.launchPanel) { context in
            LaunchPanel(model: model, context: context)
        }
        .sheet(item: $model.quickSwitch, onDismiss: {
            quickSwitchDismissalTask?.cancel()
            quickSwitchDismissalTask = Task { @MainActor in
                await model.finishQuickSwitchDismissal()
                quickSwitchDismissalTask = nil
            }
        }) { presentation in
            QuickSwitchPanel(model: model, presentation: presentation).interactiveDismissDisabled()
        }
        .sheet(item: $model.repositoryReview, onDismiss: { model.finishRepositoryReviewDismissal() }) { review in
            ChangesPanel(model: model, review: review).interactiveDismissDisabled()
        }
        .onChange(of: model.repositoryReviewSelection) { _, _ in model.reconcileRepositoryReviewSelection() }
        .onDisappear {
            quickSwitchDismissalTask?.cancel()
            model.cancelRepositoryReview()
            model.finishRepositoryReviewDismissal()
        }
        .sheet(item: $model.workspaceNamePrompt) { prompt in
            WorkspaceEditor(model: model, prompt: prompt)
        }
        .alert(claimTitle, isPresented: isPresented(\.claimMovePrompt)) {
            // Default answer: no (UI spec §4.3).
            Button(Strings.dontMove) {}
                .keyboardShortcut(.defaultAction)
            Button(Strings.move) {
                if let prompt = model.claimMovePrompt { model.move(prompt.sessions, to: .workspace(prompt.workspace)) }
            }
        } message: {
            Text(Strings.claimMessage)
        }
        .confirmationDialog(Text(deleteEmptyTitle), isPresented: deleteEmptyConfirmation,
                            presenting: pendingDeletionWorkspace) { workspace in
            Button(Strings.delete, role: .destructive) {
                guard model.workspaces.contains(where: { $0.id == workspace.id }) else { return }
                if model.deleteWorkspaceTarget == workspace.id { model.deleteWorkspaceTarget = nil }
                _ = model.deleteWorkspace(workspace.id, sendingSessionsTo: nil)
            }
            Button(Strings.cancel, role: .cancel) {}
        } message: { _ in
            Text(Strings.deleteEmptyMessage)
        }
        .sheet(item: deleteWorkspacePresentation) { workspace in
            WorkspaceDeletionSheet(model: model, workspace: workspace)
        }
        .onChange(of: model.deleteWorkspaceTarget) { _, target in
            // A pending workspace that no longer exists ends the presentation without deleting.
            if let target, !model.workspaces.contains(where: { $0.id == target }) {
                model.deleteWorkspaceTarget = nil
            }
        }
        .onChange(of: model.workspaces) { _, workspaces in
            // Source disappearance ends either presentation without issuing a deletion.
            if let target = model.deleteWorkspaceTarget,
               !workspaces.contains(where: { $0.id == target }) {
                model.deleteWorkspaceTarget = nil
            }
        }
    }

    /// The pending workspace, or nil when it no longer exists.
    private var pendingDeletionWorkspace: Workspace? {
        guard let id = model.deleteWorkspaceTarget else { return nil }
        return model.workspaces.first { $0.id == id }
    }

    /// One pending workspace drives either the empty confirmation or the sheet, never both.
    private var deleteEmptyConfirmation: Binding<Bool> {
        let presentedID = pendingDeletionWorkspace?.id
        let isEmpty = pendingDeletionWorkspace.map { model.newestDirectory(in: .workspace($0.id)) == nil } ?? false
        return Binding(
            get: { presentedID != nil && isEmpty },
            set: { presented in
                if !presented, model.deleteWorkspaceTarget == presentedID {
                    model.deleteWorkspaceTarget = nil
                }
            }
        )
    }

    private var deleteWorkspacePresentation: Binding<Workspace?> {
        let presented = pendingDeletionWorkspace
        let isEmpty = presented.map { model.newestDirectory(in: .workspace($0.id)) == nil } ?? true
        return Binding(
            get: { presented != nil && !isEmpty ? presented : nil },
            set: { workspace in
                // Only this presentation's pending target; a newer one stays untouched.
                if workspace == nil, model.deleteWorkspaceTarget == presented?.id {
                    model.deleteWorkspaceTarget = nil
                }
            }
        )
    }

    private var deleteEmptyTitle: String {
        pendingDeletionWorkspace.map { Strings.deleteTitle(model.groupTitle(.workspace($0.id))) } ?? ""
    }

    private var claimTitle: String {
        guard let prompt = model.claimMovePrompt else { return "" }
        return Strings.claimTitle(prompt.sessions.count, prompt.repositoryName)
    }

    private var endTitle: String {
        if isEndAndForget {
            return Strings.endAndForgetTitle(model.endTarget?.displayName ?? "")
        }
        let name = model.endTarget.flatMap { model.session($0.session) }.map(model.displayName) ?? ""
        return Strings.endTitle(name)
    }

    private var isEndAndForget: Bool {
        guard case .endAndForget = model.endTarget?.disposition else { return false }
        return true
    }

    private var endActionTitle: String {
        isEndAndForget ? Strings.endAndForget : Strings.endSession
    }

    private var endMessage: String {
        guard let target = model.endTarget else { return "" }
        if case .endAndForget = target.disposition { return Strings.endAndForgetMessage }
        return model.session(target.session)?.surface == .conversation
            ? Strings.nativeConversationEndMessage : Strings.endMessage
    }

    /// Presents while the optional is set and clears it on dismissal.
    private func isPresented<Value>(_ keyPath: ReferenceWritableKeyPath<AppModel, Value?>) -> Binding<Bool> {
        Binding(get: { model[keyPath: keyPath] != nil }, set: { if !$0 { model[keyPath: keyPath] = nil } })
    }
}

/// Night Slate's detail column: a rounded card inset from the window edges so the window's
/// chrome color frames it (Night Slate design §3). The inner padding keeps a terminal's square
/// corners inside the rounded edge. The structure stays the same without a color, so switching
/// themes keeps attached terminals. Without the sidebar, the leading edge is framed too.
private struct DetailCard: ViewModifier {
    let model: AppModel
    let color: NSColor?

    func body(content: Content) -> some View {
        let inset: CGFloat = color == nil ? 0 : 6
        content
            .padding(inset)
            .background(Color(nsColor: color ?? .clear), in: .rect(cornerRadius: color == nil ? 0 : 10))
            .padding([.trailing, .bottom], inset)
            .padding(.leading, inset * (1 - model.sidebarReveal))
    }
}

/// The sidebar and its resize handle, sliding by narrowing the column.
///
/// The sidebar stays mounted while hidden, because rebuilding its lists stalled the first frames
/// of showing it. Its own view keeps per-frame reveal updates from re-evaluating `ContentView`.
private struct SidebarColumn: View {
    @Bindable var model: AppModel

    var body: some View {
        SidebarView(model: model)
            .frame(width: model.sidebarWidth)
            // Overflows past the window's leading edge, where it needs no clipping.
            .frame(width: model.sidebarEdge, alignment: .trailing)
            .overlay(alignment: .trailing) {
                if model.sidebarReveal > 0 {
                    SidebarResizeHandle(width: $model.sidebarWidth,
                                        showsLine: model.preferences.appearance != .nightSlate)
                }
            }
            .allowsHitTesting(model.sidebarVisible)
            .disabled(model.sidebarReveal == 0)
            .accessibilityHidden(!model.sidebarVisible)
            // Status animations stop while the mounted sidebar is off screen.
            .environment(\.windowIsVisible, model.windowIsVisible && model.sidebarReveal > 0)
    }
}

/// Lets a translucent terminal background show what is behind the window, and paints the
/// theme's backdrop color elsewhere.
///
/// Only windows displaying a terminal stop painting their own background. This view paints
/// everywhere except the terminal, so the sidebar and other areas keep their usual backdrop.
struct WindowTranslucency: NSViewRepresentable {
    let enabled: Bool
    var theme = AppearanceTheme.terminalApp

    func makeNSView(context: Context) -> WindowBackdrop { WindowBackdrop() }

    func updateNSView(_ view: WindowBackdrop, context: Context) {
        view.theme = theme
        view.enabled = enabled
    }

    final class WindowBackdrop: NSView {
        var enabled = false {
            didSet { if enabled != oldValue { apply() } }
        }
        var theme = AppearanceTheme.terminalApp {
            didSet { if theme != oldValue { apply() } }
        }
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if observer == nil {
                observer = NotificationCenter.default.addObserver(
                    forName: TerminalContainerView.geometryDidChange, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                }
            }
            apply()
        }

        private var backdropColor: NSColor { theme == .nightSlate ? NightSlate.chrome : .windowBackgroundColor }

        private func apply() {
            guard let window else { return }
            let translucent = enabled && !displayedTerminals.isEmpty
            let background: NSColor = translucent ? .clear : backdropColor
            if window.isOpaque != !translucent { window.isOpaque = !translucent }
            if window.backgroundColor != background { window.backgroundColor = background }
            needsDisplay = true
        }

        private var displayedTerminals: [TerminalContainerView] {
            guard let window else { return [] }
            return TerminalContainerView.live.allObjects.filter {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard enabled else { return }
            let backdrop = NSBezierPath(rect: bounds)
            for container in displayedTerminals {
                backdrop.appendRect(convert(container.bounds, from: container))
            }
            backdrop.windingRule = .evenOdd
            backdropColor.setFill()
            backdrop.fill()
        }
    }
}

/// Reports whether the window is key, so a session counts as read only when the user can see it,
/// and whether it is visible at all, so status effects stop while it is covered or miniaturized.
struct WindowStateObserver: NSViewRepresentable {
    let onChange: (_ isKey: Bool, _ isVisible: Bool) -> Void
    var onWindow: ((NSWindow?) -> Void)?

    func makeNSView(context: Context) -> Hook { Hook(onChange: onChange, onWindow: onWindow) }
    func updateNSView(_ view: Hook, context: Context) {}

    final class Hook: NSView {
        private let onChange: (_ isKey: Bool, _ isVisible: Bool) -> Void
        private let onWindow: ((NSWindow?) -> Void)?
        private var observers: [NSObjectProtocol] = []

        init(onChange: @escaping (_ isKey: Bool, _ isVisible: Bool) -> Void,
             onWindow: ((NSWindow?) -> Void)? = nil) {
            self.onChange = onChange
            self.onWindow = onWindow
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            onWindow?(window)
            guard let window else {
                // A detached workspace must not retain key or visible authority.
                onChange(false, false)
                return
            }
            let windowNames = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                               NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                               NSWindow.didDeminiaturizeNotification]
            for name in windowNames {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
            report()
        }

        private func report() {
            guard let window else { return onChange(false, false) }
            let appVisible = !NSApp.isHidden
            onChange(appVisible && window.isKeyWindow,
                     appVisible && window.occlusionState.contains(.visible) && !window.isMiniaturized)
        }
    }
}
#endif
