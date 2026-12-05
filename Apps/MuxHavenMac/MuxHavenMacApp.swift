#if os(macOS)
import SwiftUI

@main
struct MuxHavenMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("MuxHaven", id: "main") {
            ContentView(model: appDelegate.model)
                .frame(minWidth: 820, minHeight: 520)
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
                    Button(Strings.newMainSession) { Task { await appDelegate.model.newAgentMain() } }
                    Divider()
                }
                Button(Strings.newSessionMenu) { appDelegate.model.showLaunchPanel() }
                    .keyboardShortcut("n", modifiers: .command)
                Button(Strings.newShell) { Task { await appDelegate.model.newShell() } }
                    .keyboardShortcut("t", modifiers: .command)
                Button(Strings.newShellInFolder) { Task { await appDelegate.model.newShellInFolder() } }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Divider()
                Button(Strings.observationTitle) { openWindow(id: "ssh-observation") }
                Button(Strings.newWorkspaceMenu) {
                    appDelegate.model.workspaceNamePrompt = WorkspaceNamePrompt(purpose: .create)
                }
            }
            CommandMenu(Strings.sessionMenu) {
                Button(Strings.quickSwitchTitle) { appDelegate.model.openQuickSwitch() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button(Strings.home) { appDelegate.model.goHome() }
                    .keyboardShortcut("0", modifiers: .command)
                Button(Strings.openNextNeedingYou) { appDelegate.model.openNextNeedingYou() }
                    .keyboardShortcut("j", modifiers: .command)
            }
            CommandMenu(Strings.automationsMenu) {
                Button(Strings.openAutomations) { openWindow(id: "automations") }
                    .keyboardShortcut("a", modifiers: [.command, .option])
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
