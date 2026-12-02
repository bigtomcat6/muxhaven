#if os(macOS)
import AppKit
import MuxHavenCore
import MuxHavenHost

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let isDemo = ProcessInfo.processInfo.environment["MUXHAVEN_DEMO"] == "1"
    let model: AppModel
    private var keyMonitor: Any?
    /// One window model for the app lifetime. Closing the window stops its polling, but an
    /// already-submitted mutation still owns and reports its outcome.
    lazy var automations = AutomationsModel(provider: HostAutomationsProvider(appModel: model))
    /// Device-keyed remote workspaces. The default factory is intentionally unavailable:
    /// pairing, Keychain identity and the owning Host's LAN listener are not part of this
    /// checkpoint, so the window entry stays disabled and truthful instead of fabricating
    /// a device or falling back to a local transport.
    let remoteWindows = RemoteDeviceWindowModel()

    override init() {
        let demo = Self.isDemo
        model = AppModel(
            host: demo
                ? DemoTerminalHost(seedDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
                : UnavailableTerminalHost(reason: Strings.hostAuthenticating),
            isDemo: demo,
            preferencesStore: demo ? BackgroundHostService.demoPreferencesStore() : nil)
        super.init()
        if !demo { model.connectionProblem = Strings.hostAuthenticating }
    }

    /// Before the window exists, so it never shows the wrong appearance first.
    func applicationWillFinishLaunching(_ notification: Notification) {
        model.applyAppearance = Self.applyAppearance
        Self.applyAppearance(model.preferences.appearance)
    }

    /// Night Slate is dark-only; nil follows the system. It is app-wide because SwiftUI resets a
    /// window's appearance, and a dark `preferredColorScheme` keeps rendering dark after returning
    /// to nil. Changing it re-lays out every window, so it happens only at launch and on a theme
    /// change, never from a view's layout.
    private static func applyAppearance(_ theme: AppearanceTheme) {
        NSApp.appearance = theme == .nightSlate ? NSAppearance(named: .darkAqua) : nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if Self.isDemo {
            Task { await model.start() }
        } else {
            Task { await Self.installAuthenticatedComposition(for: model) }
        }
        // ⌘W on a detail page returns Home and keeps sessions running.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "w" else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.model.route != .home,
                      self.model.windowIsKey,
                      let window = NSApp.keyWindow, event.window === window,
                      window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
                self.model.goHome()
                return true
            }
            return handled ? nil : event
        }
    }

    /// The personal preference store and every namespace-owned client are opened
    /// only after the bundled support candidate passes the authenticated,
    /// non-publishing inspection and namespace binding.
    private static func installAuthenticatedComposition(for model: AppModel) async {
        do {
            let composition = try await BackgroundHostService.prepareComposition()
            BackgroundHostService.install(composition)
            model.installAuthenticatedComposition(
                host: composition.host,
                preferencesStore: composition.preferences,
                hostLifecycle: composition.lifecycle,
                hostUpgrades: composition.upgrades)
            applyAppearance(model.preferences.appearance)
            await model.start()
        } catch {
            model.connectionProblem = Strings.hostNamespaceUnavailable
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await model.refreshTerminalProfile() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let live = model.sessions.filter { $0.process.isLive }.map(\.id)
        if live.isEmpty {
            Task {
                do {
                    try await model.prepareToQuit(ending: nil)
                    // Remote clients own no local PTY. Release their attachments and grants
                    // before exiting; the local Host lifecycle remains authoritative for its
                    // own terminals.
                    await remoteWindows.closeAll()
                    NSApp.reply(toApplicationShouldTerminate: true)
                } catch {
                    model.launchError = Strings.quitFailed
                    NSApp.reply(toApplicationShouldTerminate: false)
                }
            }
            return .terminateLater
        }
        let alert = NSAlert()
        alert.messageText = Strings.quitTitle
        alert.informativeText = Strings.retainedQuitMessage + "\n\n" + Strings.runningCount(live.count) + "\n" + model.sessions.filter { live.contains($0.id) }.map(model.displayName).joined(separator: "\n")
        alert.addButton(withTitle: Strings.keepRunningQuit)
        if !live.isEmpty { alert.addButton(withTitle: Strings.endTasksQuit) }
        alert.addButton(withTitle: Strings.cancel)
        let response = alert.runModal()
        let end = !live.isEmpty && response == .alertSecondButtonReturn
        guard response == .alertFirstButtonReturn || end else { return .terminateCancel }
        Task {
            do {
                try await model.prepareToQuit(ending: end ? live : nil)
                await remoteWindows.closeAll()
                NSApp.reply(toApplicationShouldTerminate: true)
            } catch {
                model.launchError = Strings.quitFailed
                NSApp.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
}
#endif
