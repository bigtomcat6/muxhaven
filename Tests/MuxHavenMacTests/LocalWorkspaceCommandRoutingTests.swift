#if os(macOS)
import AppKit
import Foundation
import Testing
import MuxHavenHost
@testable import MuxHavenMac

/// Deterministic window-identity routing fixtures only. These tests never launch
/// the app, activate a real key window, touch a Host, Network, Keychain or a
/// physical device.
@MainActor @Suite(.serialized)
struct LocalWorkspaceCommandRoutingTests {
    init() { _ = NSApplication.shared }

    @Test func onlyTheExactFocusedLocalWorkspaceAllowsLocalCommands() {
        let local = window(), remote = window()
        defer { local.close(); remote.close() }

        #expect(focus(keyWindow: local, localWindow: local).isFocused)
        #expect(!focus(keyWindow: remote, localWindow: local).isFocused)
        #expect(!focus(keyWindow: nil, localWindow: local).isFocused)
        #expect(!focus(keyWindow: local, localWindow: nil).isFocused)
        #expect(!focus(appIsActive: false, keyWindow: local, localWindow: local).isFocused)
        #expect(!focus(appIsHidden: true, keyWindow: local, localWindow: local).isFocused)
        #expect(!focus(keyWindow: local, localWindow: local, hasAttachedSheet: true).isFocused)
        #expect(!focus(keyWindow: local, localWindow: local, hasApplicationModal: true).isFocused)
    }

    @Test func remoteOrUnknownKeyWindowCannotReachLocalMutations() async {
        let model = AppModel(host: UnavailableTerminalHost(reason: Strings.hostAuthenticating),
                             isDemo: false)
        let local = window(), remote = window(), unknown = window()
        defer { local.close(); remote.close(); unknown.close() }
        model.localWorkspaceWindow = local
        model.route = .settings
        let remoteFocus = focus(keyWindow: remote, localWindow: local)
        let unknownFocus = focus(keyWindow: unknown, localWindow: local)

        for remoteOrUnknown in [remoteFocus, unknownFocus] {
            #expect(!model.performLocalWorkspaceCommand(remoteOrUnknown) {
                model.showLaunchPanel()
            })
            #expect(model.launchPanel == nil)
            #expect(!model.performLocalWorkspaceCommand(remoteOrUnknown) {
                model.goHome()
            })
            #expect(model.route == .settings)
            #expect(!model.performLocalWorkspaceCommand(remoteOrUnknown) {
                model.workspaceNamePrompt = WorkspaceNamePrompt(purpose: .create)
            })
            #expect(model.workspaceNamePrompt == nil)
            #expect(!model.performLocalWorkspaceCommand(remoteOrUnknown) {
                _ = model.openQuickSwitch()
            })
            #expect(model.quickSwitch == nil)
            #expect(!model.performLocalWorkspaceCommand(remoteOrUnknown) {
                await model.newShell()
            })
            #expect(model.launchError == nil)
            #expect(model.sessions.isEmpty)
        }
    }

    @Test func focusedLocalWindowKeepsLegitimateLocalCommands() async throws {
        let model = AppModel(host: UnavailableTerminalHost(reason: Strings.hostAuthenticating),
                             isDemo: false)
        let local = window()
        defer { local.close() }
        model.localWorkspaceWindow = local
        let localFocus = focus(keyWindow: local, localWindow: local)

        #expect(model.performLocalWorkspaceCommand(localFocus) { model.showLaunchPanel() })
        #expect(model.launchPanel != nil)
        model.launchPanel = nil
        model.route = .settings
        #expect(model.performLocalWorkspaceCommand(localFocus) { model.goHome() })
        #expect(model.route == .home)
        #expect(model.performLocalWorkspaceCommand(localFocus) {
            model.workspaceNamePrompt = WorkspaceNamePrompt(purpose: .create)
        })
        #expect(model.workspaceNamePrompt != nil)
        model.workspaceNamePrompt = nil
        #expect(model.performLocalWorkspaceCommand(localFocus) { _ = model.openQuickSwitch() })
        #expect(model.quickSwitch != nil)
        model.cancelQuickSwitch()
        await model.finishQuickSwitchDismissal()

        var ran = false
        #expect(model.performLocalWorkspaceCommand(localFocus) {
            await Task.yield()
            ran = true
        })
        try await settle { ran }
    }

    private func focus(appIsActive: Bool = true, appIsHidden: Bool = false,
                       keyWindow: NSWindow?, localWindow: NSWindow?,
                       hasAttachedSheet: Bool = false,
                       hasApplicationModal: Bool = false) -> LocalWorkspaceFocus {
        LocalWorkspaceFocus(appIsActive: appIsActive, appIsHidden: appIsHidden,
                            keyWindow: keyWindow, localWindow: localWindow,
                            hasAttachedSheet: hasAttachedSheet,
                            hasApplicationModal: hasApplicationModal)
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func settle(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Condition not met before the settle deadline")
    }
}
#endif
