#if os(macOS)
import AppKit
import SwiftUI
import MuxHavenCore

struct WorktreeLaunchControls: View {
    let model: AppModel
    @Bindable var form: WorktreeLaunchModel

    var body: some View {
        Section(Strings.launchLocation) {
            HStack {
                ForEach(WorktreeLaunchModel.Mode.allCases, id: \.self) { mode in
                    Button(title(mode)) { form.mode = mode; form.problem = nil }
                        .buttonStyle(.bordered)
                        .tint(form.mode == mode ? .accentColor : nil)
                        .disabled(mode != .currentDirectory && !form.isSupported)
                }
                Spacer(minLength: 0)
                if form.isLoading { ProgressView().controlSize(.small) }
                Button(Strings.worktreeRefresh) { Task { await form.reload(host: model.host) } }
                    .disabled(form.isCreating || form.isLoading)
            }
            if form.isCreating { Label(Strings.worktreePreparing, systemImage: "arrow.triangle.branch").font(.caption) }
            if form.mode == .existingWorktree {
                Picker(Strings.existingWorktree, selection: $form.selectedPath) {
                    Text(Strings.choose).tag(String?.none)
                    ForEach(form.worktrees) { item in
                        Text(label(item)).tag(String?.some(item.path)).disabled(!form.isUsable(item))
                    }
                }
                if let item = form.worktrees.first(where: { $0.path == form.selectedPath }) {
                    Text(Strings.worktreeSessionCount(model.worktreeSessionCount(item))).font(.caption).foregroundStyle(.secondary)
                }
            }
            if form.mode == .newWorktree {
                TextField(Strings.worktreeBranch, text: $form.newBranch)
                TextField(Strings.worktreeBase, text: $form.baseCommit).font(.body.monospaced())
                HStack {
                    TextField(Strings.worktreeDestination, text: $form.destination).font(.body.monospaced())
                    Button(Strings.worktreeParent) {
                        Task {
                            let initial = URL(fileURLWithPath: form.destination).deletingLastPathComponent()
                            guard let parent = await FolderPicker.chooseDirectory(startingAt: initial, prompt: Strings.choose, message: Strings.worktreeParent), form.isValid else { return }
                            let leaf = URL(fileURLWithPath: form.destination).lastPathComponent
                            form.destination = parent.appendingPathComponent(leaf).path
                        }
                    }
                }
                Text(Strings.worktreeCheckoutHelp).font(.caption).foregroundStyle(.secondary)
            }
            if form.mode != .currentDirectory {
                Text(Strings.worktreeIsolationHelp).font(.caption).foregroundStyle(.secondary)
                if let problem = form.problem { Text(problem).font(.caption).foregroundStyle(.orange) }
            }
            if !form.isSupported && !form.isLoading { Text(Strings.worktreeUnsupported).font(.caption).foregroundStyle(.secondary) }
            if let path = form.retainedDirectory {
                VStack(alignment: .leading, spacing: 5) {
                    Text(Strings.worktreePreserved).font(.caption.weight(.semibold))
                    Text(AttentionText.sanitize(path)).font(.caption.monospaced()).textSelection(.enabled)
                    Button(Strings.worktreeReuse) { form.reuseRetainedWorktree() }
                        .disabled(!form.canReuseRetainedWorktree || form.isCreating)
                }
            }
        }
    }
    private func title(_ mode: WorktreeLaunchModel.Mode) -> String {
        switch mode {
        case .currentDirectory: Strings.currentDirectory
        case .existingWorktree: Strings.existingWorktree
        case .newWorktree: Strings.newWorktree
        }
    }
    private func label(_ value: GitWorktree) -> String {
        var parts = [value.branch ?? value.commit.map { String($0.prefix(12)) } ?? "", AttentionText.sanitize(value.path)]
        if value.isBare { parts.append(Strings.worktreeBare) }
        else if value.isLocked { parts.append(Strings.worktreeLocked) }
        else if value.isPrunable { parts.append(Strings.worktreePrunable) }
        else if !form.isUsable(value) { parts.append(Strings.worktreeMissing) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// SwiftUI's default shortcut can preempt the native editor's active marked text.
/// This sheet-local Return equivalent gives that editor first refusal, like Escape.
struct LaunchStartButton: NSViewRepresentable {
    var isEnabled: Bool
    let start: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(start) }
    func makeNSView(context: Context) -> StartButton {
        let button = StartButton(title: Strings.start, target: context.coordinator, action: #selector(Coordinator.clicked))
        button.bezelStyle = .rounded; button.keyEquivalent = "\r"; button.keyEquivalentModifierMask = []
        button.isEnabled = isEnabled
        return button
    }
    func updateNSView(_ button: StartButton, context: Context) { context.coordinator.start = start; button.isEnabled = isEnabled }
    static func dismantleNSView(_ button: StartButton, coordinator: Coordinator) { button.target = nil }
    @MainActor final class Coordinator: NSObject {
        var start: () -> Void
        init(_ start: @escaping () -> Void) { self.start = start }
        @objc func clicked() { start() }
    }
    final class StartButton: NSButton {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            return super.performKeyEquivalent(with: event)
        }
    }
}
#endif
