#if os(macOS)
import SwiftUI
import MuxHavenCore

@main
struct MuxHavenMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("MuxHaven", id: "main") {
            ContentView(model: appDelegate.model)
                .frame(minWidth: 820, minHeight: 520)
                .onAppear {
                    // The only link from a saved-device entry to its value-keyed
                    // window. No command installs this today: the production
                    // composition cannot yet resolve saved devices, so no enabled
                    // control opens a remote window.
                    appDelegate.remoteWindows.showWindow = { [openWindow] deviceID in
                        openWindow(id: "remote-workspace", value: deviceID)
                    }
                }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .sidebar) {
                Button(appDelegate.model.sidebarVisible ? Strings.hideSidebar : Strings.showSidebar) {
                    appDelegate.model.sidebarVisible.toggle()
                }
                .keyboardShortcut("s", modifiers: [.command, .control])
            }
            CommandGroup(replacing: .appSettings) {
                Button(Strings.settings) { appDelegate.model.showSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                if appDelegate.model.agentOrchestrationSupport {
                    Button(Strings.newMainSession) {
                        appDelegate.model.performLocalWorkspaceCommand {
                            await appDelegate.model.newAgentMain()
                        }
                    }
                    .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
                    Divider()
                }
                Button(Strings.newSessionMenu) {
                    appDelegate.model.performLocalWorkspaceCommand { appDelegate.model.showLaunchPanel() }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
                Button(Strings.newShell) {
                    appDelegate.model.performLocalWorkspaceCommand {
                        await appDelegate.model.newShell()
                    }
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
                Button(Strings.newShellInFolder) {
                    appDelegate.model.performLocalWorkspaceCommand {
                        await appDelegate.model.newShellInFolder()
                    }
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
                Divider()
                Button(Strings.observationTitle) { openWindow(id: "ssh-observation") }
                Button(Strings.newWorkspaceMenu) {
                    appDelegate.model.performLocalWorkspaceCommand {
                        appDelegate.model.workspaceNamePrompt = WorkspaceNamePrompt(purpose: .create)
                    }
                }
                .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
            }
            CommandMenu(Strings.sessionMenu) {
                Button(Strings.quickSwitchTitle) {
                    appDelegate.model.performLocalWorkspaceCommand {
                        _ = appDelegate.model.openQuickSwitch()
                    }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
                Button(Strings.home) {
                    appDelegate.model.performLocalWorkspaceCommand { appDelegate.model.goHome() }
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
                Button(Strings.openNextNeedingYou) {
                    appDelegate.model.performLocalWorkspaceCommand { appDelegate.model.openNextNeedingYou() }
                }
                .keyboardShortcut("j", modifiers: .command)
                .disabled(!appDelegate.model.localWorkspaceCommandsFocused)
            }
            CommandMenu(Strings.automationsMenu) {
                Button(Strings.openAutomations) { openWindow(id: "automations") }
                    .keyboardShortcut("a", modifiers: [.command, .option])
            }
            CommandMenu(Strings.devicesMenu) {
                // Present but disabled: the authenticated saved-device resource and
                // LAN identity are a later slice. No action can fabricate a device.
                Button(Strings.remoteWorkspace) {}
                    .disabled(true)
                    .help(Strings.remoteWindowCompositionUnavailable)
            }
        }
        WindowGroup(Strings.observationTitle, id: "ssh-observation") {
            SSHObservationView()
        }
        .defaultSize(width: 960, height: 560)
        Window(Strings.automations, id: "automations") {
            AutomationsView(appModel: appDelegate.model, model: appDelegate.automations)
                .frame(minWidth: 840, minHeight: 520)
        }
        .defaultSize(width: 1_020, height: 680)
        .defaultLaunchBehavior(.suppressed)
        // Device-keyed remote workspace windows. Production entry remains disabled
        // until the authenticated composition and LAN listener land; opening a
        // window today surfaces truthful unavailable state through the factory.
        // The scene deliberately has no owner/session commands: a remote window
        // can only present the narrow remote workspace and its client lifecycle.
        WindowGroup(Strings.remoteWorkspace, id: "remote-workspace", for: DeviceID.self) { $deviceID in
            if let deviceID, let model = appDelegate.remoteWindows.models[deviceID] {
                RemoteWorkspaceView(model: model,
                                    profile: appDelegate.model.terminalProfile,
                                    onClose: { Task { await appDelegate.remoteWindows.close(deviceID) } })
            } else {
                ContentUnavailableView(
                    Strings.remoteWorkspace,
                    systemImage: "network.slash",
                    description: Text(deviceID.map(appDelegate.remoteWindows.displayReason(for:))
                        ?? appDelegate.remoteWindows.displayReason))
            }
        }
        .defaultSize(width: 1_000, height: 680)
        .defaultLaunchBehavior(.suppressed)
        // Never restore a device window from a previous launch: reconnecting is
        // an explicit act and always starts a fresh read-only connection.
        .restorationBehavior(.disabled)
    }
}
#else
/// Allows the shared Swift package to compile on Linux CI; not a GUI replacement.
@main
enum MuxHavenMacUnsupportedPlatform {
    static func main() {
        print("MuxHavenMac requires macOS 26 or later.")
    }
}
#endif
