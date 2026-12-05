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
    @Test func onlyTheExactFocusedLocalWorkspaceAllowsLocalCommands() {
        let local = NSObject(), remote = NSObject()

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
        let local = NSObject(), remote = NSObject(), unknown = NSObject()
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
            #expect(!model.performLocalWorkspaceCommand(remoteOrUnknown) {
                await model.newAgentMain()
            })
            #expect(model.launchError == nil)
            #expect(model.sessions.isEmpty)
        }
    }

    @Test func focusedLocalWindowKeepsLegitimateLocalCommands() async throws {
        _ = NSApplication.shared // Quick Switch captures the AppKit first responder.
        let model = AppModel(host: UnavailableTerminalHost(reason: Strings.hostAuthenticating),
                             isDemo: false)
        let local = NSObject()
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

    @Test(arguments: [true, false])
    func folderShellRequiresLocalFocusAfterPickerReturns(keepsLocalFocus: Bool) async {
        let reason = "Synthetic launch refused"
        let model = AppModel(host: UnavailableTerminalHost(reason: reason), isDemo: false)
        let local = NSObject(), remote = NSObject()
        var liveFocus = focus(keyWindow: local, localWindow: local)
        let pickerStarted = AsyncStream<Void>.makeStream()
        let pickedDirectory = AsyncStream<URL>.makeStream()
        let command = Task {
            await model.newShellInFolder(chooseDirectory: { _ in
                pickerStarted.continuation.yield()
                var selection = pickedDirectory.stream.makeAsyncIterator()
                return await selection.next()
            }, currentFocus: { _ in liveFocus })
        }

        var started = pickerStarted.stream.makeAsyncIterator()
        _ = await started.next()
        if !keepsLocalFocus { liveFocus = focus(keyWindow: remote, localWindow: local) }
        pickedDirectory.continuation.yield(URL(fileURLWithPath: "/synthetic-folder"))
        pickedDirectory.continuation.finish()
        await command.value

        // The inert Host reports this reason only if shell creation was attempted.
        #expect(model.launchError == (keepsLocalFocus ? reason : nil))
    }

    private func focus(appIsActive: Bool = true, appIsHidden: Bool = false,
                       keyWindow: NSObject?, localWindow: NSObject?,
                       hasAttachedSheet: Bool = false,
                       hasApplicationModal: Bool = false) -> LocalWorkspaceFocus {
        LocalWorkspaceFocus(appIsActive: appIsActive, appIsHidden: appIsHidden,
                            keyWindowID: keyWindow.map(ObjectIdentifier.init),
                            localWindowID: localWindow.map(ObjectIdentifier.init),
                            hasAttachedSheet: hasAttachedSheet,
                            hasApplicationModal: hasApplicationModal)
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
