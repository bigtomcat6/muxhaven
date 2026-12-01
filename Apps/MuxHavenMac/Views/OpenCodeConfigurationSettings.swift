#if os(macOS)
import AppKit
import SwiftUI
import MuxHavenCore

struct OpenCodeConfigurationSettings: View {
    let model: AppModel
    @State private var adding = false
    @State private var renaming: OpenCodeConfigurationReference?
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(model.preferences.openCodeConfigurations) { entry in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name)
                        Text(entry.path).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                        if !FileManager.default.isReadableFile(atPath: entry.path) {
                            Label(Strings.configurationUnavailableShort, systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    Menu {
                        Button(Strings.rename) { renaming = entry }
                        Button(Strings.reselectConfiguration) { Task { await reselect(entry) } }
                        Button(Strings.revealConfiguration) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)]) }
                        Button(Strings.removeConfiguration, role: .destructive) {
                            do { try model.removeOpenCodeConfiguration(id: entry.id); problem = nil }
                            catch { problem = Strings.configurationSaveFailed }
                        }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help(Strings.more).accessibilityLabel(entry.name)
                }
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            Button(Strings.addConfiguration) { adding = true }
                .accessibilityIdentifier("opencode-add-configuration")
        } header: {
            Text(Strings.openCodeConfigurations)
        } footer: {
            Text(Strings.configurationHelp).font(.callout).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $adding) { OpenCodeConfigurationEditor(model: model) { _ in } }
        .sheet(item: $renaming) { entry in OpenCodeConfigurationEditor(model: model, existing: entry) { _ in } }
    }

    private func reselect(_ entry: OpenCodeConfigurationReference) async {
        guard let file = await OpenCodeConfigurationFilePicker.chooseFile(startingAt: URL(fileURLWithPath: entry.path)) else { return }
        do { try model.reselectOpenCodeConfiguration(id: entry.id, file: file); problem = nil }
        catch { problem = Strings.configurationSaveFailed }
    }
}
#endif
