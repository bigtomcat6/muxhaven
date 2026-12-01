#if os(macOS)
import SwiftUI
import MuxHavenCore

/// Confirms deleting a non-empty workspace and picks where its sessions go.
///
/// The destination is picker content rather than alert actions: however many other
/// workspaces exist, the footer stays at Cancel and Delete workspace.
struct WorkspaceDeletionSheet: View {
    @Bindable var model: AppModel
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    /// Every presentation starts back at the sessions' own groups.
    @State private var destination: UUID? = nil
    @State private var submitted = false

    private var destinations: [Workspace] {
        model.workspaces.filter { $0.id != workspace.id }
    }

    /// A destination removed while the sheet was open must be reselected explicitly,
    /// not silently treated as "Back to their own groups".
    private var destinationIsValid: Bool {
        guard let destination else { return true }
        return destinations.contains { $0.id == destination }
    }

    private var sourceExists: Bool {
        model.workspaces.contains { $0.id == workspace.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Strings.deleteTitle(model.groupTitle(.workspace(workspace.id))))
                    .font(.title3.weight(.semibold))
                Text(Strings.deleteMessage)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .top], 20)

            Form {
                Picker(Strings.moveTo, selection: $destination) {
                    Text(Strings.backToOwnGroups).tag(UUID?.none)
                    ForEach(destinations) { other in
                        Text(other.name).tag(UUID?.some(other.id))
                    }
                }
                .pickerStyle(.menu)
                .disabled(submitted)
                .accessibilityIdentifier("workspace-deletion-destination")
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(Strings.cancel) { cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(submitted)
                    .accessibilityIdentifier("workspace-deletion-cancel")
                Button(Strings.deleteWorkspace, role: .destructive) { confirm() }
                    .disabled(submitted || !destinationIsValid)
                    .accessibilityIdentifier("workspace-deletion-confirm")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 420)
        .onAppear {
            // A reused sheet body must not carry a previous selection or submission.
            destination = nil
            submitted = false
        }
        .onChange(of: sourceExists) { _, exists in
            if !exists { dismiss() }
        }
        .onDisappear(perform: releasePendingIfUnconsumed)
    }

    /// One confirmation requests one deletion. The pending target is consumed first,
    /// and only this presentation's target, so the next sheet starts clean.
    private func confirm() {
        guard !submitted, destinationIsValid, sourceExists else {
            submitted = true
            if model.deleteWorkspaceTarget == workspace.id { model.deleteWorkspaceTarget = nil }
            dismiss()
            return
        }
        submitted = true
        if model.deleteWorkspaceTarget == workspace.id { model.deleteWorkspaceTarget = nil }
        _ = model.deleteWorkspace(workspace.id, sendingSessionsTo: destination)
        dismiss()
    }

    private func cancel() {
        submitted = true
        if model.deleteWorkspaceTarget == workspace.id { model.deleteWorkspaceTarget = nil }
        dismiss()
    }

    /// Escape or a system dismissal clears only this presentation's pending target.
    private func releasePendingIfUnconsumed() {
        if !submitted, model.deleteWorkspaceTarget == workspace.id { model.deleteWorkspaceTarget = nil }
    }
}
#endif
