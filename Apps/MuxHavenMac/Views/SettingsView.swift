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
                if let deviceAccess = model.deviceAccess {
                    PassiveLANSharingSettings(model: deviceAccess)
                }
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
            // The surface was installed with the authenticated Host. This only
            // reads the already-connected owner; it never installs, resolves or
            // reruns runtime/host selection work.
            await model.deviceAccess?.refreshSharing()
            await model.refreshHostDistributionOrders()
        }
    }
}

/// Passive LAN sharing status. It shows only what the exact running managed
/// owner reports; it cannot enable sharing, open a listener, pair a device or
/// take remote input. Refresh re-reads the already-connected owner.
struct PassiveLANSharingSettings: View {
    @Bindable var model: DeviceAccessModel

    var body: some View {
        Section {
            LabeledContent(Strings.lanSharingStatus) {
                Text(statusText).foregroundStyle(.secondary)
            }
            if let status = model.sharingStatus {
                if let interface = status.interface {
                    LabeledContent(Strings.lanSharingInterface, value: interface)
                        .textSelection(.enabled)
                }
            }
            Button(Strings.lanSharingRefresh) {
                Task { await model.refreshSharing() }
            }
            .disabled(model.sharingBusy)
            .accessibilityIdentifier("refresh-lan-sharing-status")
            if let problem = model.sharingProblem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(Strings.lanSharing)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(Strings.lanSharingStatusHelp)
                Text(Strings.lanSharingSignedBuildNotice)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusText: String {
        guard let status = model.sharingStatus else {
            return model.sharingBusy ? Strings.remoteSynchronizing : Strings.lanSharingStatusUnavailable
        }
        switch status.availability {
        case .unsupported: return Strings.remoteUnsupported
        case .disabled: return Strings.lanSharingStatusOff
        case .available, .unavailable: return Strings.lanSharingStatusUnavailable
        }
    }
}
#endif
