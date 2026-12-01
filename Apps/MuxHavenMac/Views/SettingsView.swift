#if os(macOS)
import SwiftUI
import MuxHavenCore

/// Settings in the main window's detail column (⌘,).
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle(Strings.shellIntegration, isOn: Binding(
                    get: { model.preferences.shellIntegration },
                    set: { model.setShellIntegration($0) }
                ))
            } header: {
                Text(Strings.general)
            } footer: {
                Text(Strings.shellIntegrationHelp + " " + Strings.appliesAfterRestart)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Toggle(Strings.preventIdleSleep, isOn: Binding(
                    get: { model.preferences.preventIdleSleep },
                    set: { model.setPreventIdleSleep($0) }
                ))
                .accessibilityIdentifier("prevent-idle-sleep")
                if let error = model.preventIdleSleepError { Text(error).foregroundStyle(.orange) }
            } footer: {
                Text(Strings.preventIdleSleepHelp)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                LabeledContent(Strings.externalEditor, value: model.preferences.externalEditorBundleIdentifier ?? Strings.editorNotSelected)
                Button(Strings.chooseEditor) { model.chooseExternalEditor() }
                if let error = model.externalEditorError { Text(error).foregroundStyle(.orange) }
            } footer: { Text(Strings.chooseEditorHelp).font(.callout).foregroundStyle(.secondary) }
            Section {
                Picker(Strings.theme, selection: Binding(
                    get: { model.preferences.appearance },
                    set: { theme in Task { await model.setAppearanceTheme(theme) } }
                )) {
                    Text(Strings.followTerminalApp).tag(AppearanceTheme.terminalApp)
                    Text(Strings.nightSlate).tag(AppearanceTheme.nightSlate)
                }
            } header: {
                Text(Strings.appearance)
            } footer: {
                Text(Strings.nightSlateHelp)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Picker(Strings.openCodeNewTabSurface, selection: Binding(
                    get: { model.preferences.openCodeNewTabSurface },
                    set: { model.setOpenCodeNewTabSurface($0) }
                )) {
                    Text(Strings.openCodeConversationSurface).tag(OpenCodeSurface.conversation)
                    Text(Strings.openCodeTerminalSurface).tag(OpenCodeSurface.tui)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("opencode-new-tab-surface")
                if let error = model.openCodeNewTabSurfaceError { Text(error).foregroundStyle(.orange) }
            } footer: {
                Text(Strings.openCodeNewTabSurfaceHelp)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.openCodeTabTakeoverAvailable {
                Section {
                    Toggle(Strings.openCodeNativeTabs, isOn: Binding(
                        get: { model.preferences.openCodeNativeTabs },
                        set: { model.setOpenCodeNativeTabs($0) }
                    ))
                    .accessibilityIdentifier("opencode-native-tab-takeover")
                } header: {
                    Text(Strings.openCodeTabMenu)
                } footer: {
                    Text(Strings.openCodeNativeTabsHelp)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            OpenCodeConfigurationSettings(model: model)
            if !model.isDemo {
                HostRuntimeSettings(model: model)
            }
        }
        .formStyle(.grouped)
        // Night Slate's card supplies the page color.
        .scrollContentBackground(model.preferences.appearance == .nightSlate ? .hidden : .automatic)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings-page")
        .task {
            await model.refreshRuntimeInfo()
            await model.refreshHostRuntimes()
            await model.refreshHostDistributionOrders()
        }
    }
}
#endif
