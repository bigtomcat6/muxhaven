#if os(macOS)
import SwiftUI

/// Shared name and optional folder form for creating or editing a workspace.
/// Cancelling changes nothing; a failed save stays visible and does not move or claim sessions.
struct WorkspaceEditor: View {
    let model: AppModel
    let prompt: WorkspaceNamePrompt
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var directory: String?
    @State private var problem: String?
    @State private var browseTask: Task<Void, Never>?

    init(model: AppModel, prompt: WorkspaceNamePrompt) {
        self.model = model
        self.prompt = prompt
        _name = State(initialValue: prompt.name)
        _directory = State(initialValue: prompt.directory)
    }

    private var isEditing: Bool {
        if case .rename = prompt.purpose { return true }
        return false
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isEditing ? Strings.editWorkspace : Strings.newWorkspace)
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField(Strings.name, text: $name)
                        .accessibilityIdentifier("workspace-name")
                    LabeledContent(Strings.directory) {
                        HStack(spacing: 8) {
                            Text(directory ?? Strings.noDirectory)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(directory == nil ? .secondary : .primary)
                                .textSelection(.enabled)
                            Button(Strings.choose) { chooseDirectory() }
                            if directory != nil {
                                Button(Strings.clear) { directory = nil }
                            }
                        }
                    }
                } footer: {
                    Text(Strings.workspaceDirectoryHelp).font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if let problem { Text(problem).foregroundStyle(.red) }
                Spacer()
                Button(Strings.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(Strings.save) { save() }.keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 480)
        .onDisappear { browseTask?.cancel() }
    }

    private func chooseDirectory() {
        browseTask?.cancel()
        browseTask = Task {
            let start = directory.map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser
            guard let chosen = await FolderPicker.chooseDirectory(
                startingAt: start, prompt: Strings.choose,
                message: Strings.chooseWorkspaceFolderMessage,
                canCreateDirectories: false
            ), !Task.isCancelled, model.workspaceNamePrompt?.id == prompt.id else { return }
            directory = chosen.path
            problem = nil
        }
    }

    private func save() {
        var submitted = prompt
        submitted.name = name
        submitted.directory = directory
        problem = model.submitWorkspaceName(submitted)
    }
}
#endif
