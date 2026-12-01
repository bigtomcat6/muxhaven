#if os(macOS)
import SwiftUI
import MuxHavenCore

struct OpenCodeConfigurationPicker: View {
    let model: AppModel
    @Binding var selection: OpenCodeConfigurationReference?
    @State private var adding = false
    @State private var problem: String?

    private var selectedID: Binding<UUID?> {
        Binding(get: { selection?.id }, set: { id in
            selection = model.resolveOpenCodeConfigurationSelection(id: id, current: selection)
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(Strings.configuration) {
                Menu {
                    Picker(Strings.openCodeConfigurations, selection: selectedID) {
                        Text(Strings.openCodeDefault).tag(UUID?.none)
                        ForEach(model.preferences.openCodeConfigurations) { entry in
                            Text(entry.name).tag(UUID?.some(entry.id))
                        }
                        if let selected = selection, !model.preferences.openCodeConfigurations.contains(where: { $0.id == selected.id }) {
                            Text(selected.name + " — " + Strings.configurationUnavailableShort).tag(UUID?.some(selected.id))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Divider()
                    Button(Strings.addConfiguration) { adding = true }
                } label: {
                    Text(selection?.name ?? Strings.openCodeDefault)
                }
                .fixedSize()
                .help(selection?.path ?? "")
                .accessibilityIdentifier("opencode-configuration-picker")
            }
            if let selected = selection, !FileManager.default.isReadableFile(atPath: selected.path) {
                HStack {
                    Label(Strings.configurationUnavailableShort, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button(Strings.reselectConfiguration) { Task { await reselect(selected) } }
                        .controlSize(.small)
                }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
        }
        .sheet(isPresented: $adding) {
            OpenCodeConfigurationEditor(model: model) { selection = $0 }
        }
    }

    private func reselect(_ selected: OpenCodeConfigurationReference) async {
        guard let file = await OpenCodeConfigurationFilePicker.chooseFile(startingAt: URL(fileURLWithPath: selected.path)) else { return }
        do {
            if model.preferences.openCodeConfigurations.contains(where: { $0.id == selected.id }) {
                try model.reselectOpenCodeConfiguration(id: selected.id, file: file)
                selection = model.preferences.openCodeConfigurations.first { $0.id == selected.id }
            } else {
                selection = try model.registerOpenCodeConfiguration(name: selected.name, file: file)
            }
            problem = nil
        } catch { problem = Strings.configurationSaveFailed }
    }
}

/// Shared name/file form for registration and renaming; cancellation never changes preferences.
struct OpenCodeConfigurationEditor: View {
    let model: AppModel
    var existing: OpenCodeConfigurationReference? = nil
    let saved: (OpenCodeConfigurationReference) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var file: URL?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(existing == nil ? Strings.addConfiguration : Strings.rename)
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField(Strings.name, text: $name)
                        .accessibilityIdentifier("opencode-configuration-name")
                    LabeledContent(Strings.configurationFile) {
                        HStack {
                            Text(file?.path ?? "")
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                            if existing == nil {
                                Button(Strings.choose) { Task {
                                    if let chosen = await OpenCodeConfigurationFilePicker.chooseFile(startingAt: file) { file = chosen }
                                } }
                            }
                        }
                    }
                } footer: {
                    Text(Strings.configurationHelp).font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if let problem { Text(problem).foregroundStyle(.red) }
                Spacer()
                Button(Strings.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(Strings.saveConfiguration) { save() }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || file == nil)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 440)
        .onAppear {
            if let existing { name = existing.name; file = URL(fileURLWithPath: existing.path) }
        }
    }

    private func save() {
        guard let file else { return }
        do {
            let entry: OpenCodeConfigurationReference
            if let existing {
                try model.renameOpenCodeConfiguration(id: existing.id, name: name)
                guard let renamed = model.preferences.openCodeConfigurations.first(where: { $0.id == existing.id }) else { return }
                entry = renamed
            } else {
                entry = try model.registerOpenCodeConfiguration(name: name, file: file)
            }
            saved(entry)
            dismiss()
        } catch OpenCodeConfigurationEditError.invalidReference { problem = Strings.configurationNameRequired }
        catch { problem = Strings.configurationSaveFailed }
    }
}
#endif
