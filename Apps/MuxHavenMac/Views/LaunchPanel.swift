#if os(macOS)
import MuxHavenCore
import MuxHavenHost
import SwiftUI

/// ⌘N (UI spec §8): harness, directory, optional first prompt and workspace. Return starts the
/// session; a failure stays in the panel and creates nothing.
struct LaunchPanel: View {
    let model: AppModel
    private let contextID: UUID
    @State private var harness: HarnessKind
    @State private var directory: String
    @State private var workspace: UUID?
    @State private var openCodeConfiguration: OpenCodeConfigurationReference?
    @State private var firstPrompt = ""
    /// Whether each harness was found; missing while it is still being looked for.
    @State private var found: [HarnessKind: HarnessLocator.Resolution] = [:]
    @State private var problem: String?
    @State private var launching = false
    @State private var launchTask: Task<Void, Never>?

    init(model: AppModel, context: LaunchPanelContext) {
        self.model = model
        contextID = context.id
        _harness = State(initialValue: context.harness)
        _directory = State(initialValue: context.directory)
        _workspace = State(initialValue: context.workspace)
        _openCodeConfiguration = State(initialValue: context.openCodeConfiguration)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Strings.newSession)
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 20)
            harnessTiles
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .disabled(launching)
            Form {
                if harness == .opencode {
                    Section { OpenCodeConfigurationPicker(model: model, selection: $openCodeConfiguration) }
                }
                Section(Strings.directory) {
                    HStack {
                        TextField(Strings.directory, text: $directory)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.body.monospaced())
                        recentMenu
                        Button {
                            Task { await browse() }
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help(Strings.browse)
                        .accessibilityLabel(Strings.browse)
                    }
                }
                if let form = model.worktreeLaunch { WorktreeLaunchControls(model: model, form: form) }
                if AppModel.firstPromptSupported, harness != .shell {
                    Section(Strings.firstPrompt) {
                        TextField(Strings.firstPrompt, text: $firstPrompt, axis: .vertical)
                            .labelsHidden()
                            .lineLimit(2...4)
                    }
                }
                if !model.workspaces.isEmpty {
                    Section {
                        Picker(Strings.workspace, selection: $workspace) {
                            Text(Strings.automaticGroup).tag(UUID?.none)
                            Divider()
                            ForEach(model.workspaces) { workspace in
                                Text(workspace.name).tag(UUID?.some(workspace.id))
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            .disabled(launching)

            HStack(spacing: 10) {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if launching { ProgressView().controlSize(.small) }
                SheetCancelButton(isEnabled: model.worktreeLaunch?.canCancel ?? true) {
                    launchTask?.cancel()
                    if model.launchPanel?.id == contextID { model.launchPanel = nil }
                }.fixedSize()
                LaunchStartButton(isEnabled: !launching && !model.updatingBackgroundHost && (model.worktreeLaunch?.canStart ?? true)) { start() }
                    .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 560)
        .frame(maxHeight: 760)
        .task { await locateHarnesses() }
        .task(id: directory) {
            guard let form = model.worktreeLaunch else { return }
            form.sourceDirectory = (directory as NSString).expandingTildeInPath
            await form.reload(host: model.host)
        }
        .onDisappear {
            launchTask?.cancel()
            if model.launchPanel?.id == contextID { model.launchPanel = nil }
        }
    }

    /// Four equal harness tiles, then how to install any that are missing (UI icon spec §9.1).
    private var harnessTiles: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Strings.harness).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(HarnessKind.allCases, id: \.self) { kind in
                    HarnessTile(kind: kind, resolution: found[kind], selected: harness == kind) {
                        harness = kind
                        problem = nil
                    }
                }
            }
            ForEach(HarnessKind.allCases.filter { found[$0] == .missing }, id: \.self) { kind in
                if let command = kind.installCommand {
                    Text("\(kind.displayName) · \(Strings.installWith(command))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var recentMenu: some View {
        let recents = model.preferences.recentDirectories
        let workspaces = model.workspaces.compactMap { workspace in
            model.launchDirectory(in: .workspace(workspace.id)).map { (workspace, $0) }
        }
        return Menu {
            if !recents.isEmpty {
                Section(Strings.recent) {
                    ForEach(recents, id: \.self) { path in
                        Button((path as NSString).abbreviatingWithTildeInPath) { choose(path) }
                    }
                }
            }
            if !workspaces.isEmpty {
                Section(Strings.workspaces) {
                    ForEach(workspaces, id: \.0.id) { workspace, path in
                        Button(workspace.name) { choose(path, workspace: workspace.id) }
                    }
                }
            }
        } label: {
            Image(systemName: "clock.arrow.circlepath")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(recents.isEmpty && workspaces.isEmpty)
        .help(Strings.recent)
        .accessibilityLabel(Strings.recent)
    }

    private func choose(_ path: String, workspace: UUID? = nil) {
        directory = path
        if let workspace { self.workspace = workspace }
        problem = nil
    }

    private func browse() async {
        let start = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        guard let chosen = await FolderPicker.chooseDirectory(
            startingAt: start, prompt: Strings.choose, message: Strings.chooseSessionFolderMessage
        ) else { return }
        choose(chosen.path)
    }

    private func locateHarnesses() async {
        await withTaskGroup(of: (HarnessKind, HarnessLocator.Resolution).self) { group in
            for kind in HarnessKind.allCases {
                group.addTask { [locator = model.harnessLocator] in (kind, await locator.resolution(for: kind)) }
            }
            for await (kind, isFound) in group { found[kind] = isFound }
        }
    }

    private func start() {
        guard !launching, !model.updatingBackgroundHost, model.worktreeLaunch?.canStart != false else { return }
        let location = model.worktreeLaunch?.location ?? .currentDirectory
        launching = true
        problem = nil
        let request = LaunchRequest(
            harness: harness, directory: (directory as NSString).expandingTildeInPath,
            firstPrompt: firstPrompt, workspace: workspace,
            openCodeConfiguration: harness == .opencode ? openCodeConfiguration : nil,
            location: location
        )
        launchTask = Task {
            // Transient failures are never installation evidence; Start always permits a retry.
            let result = await model.harnessLocator.resolution(for: request.harness)
            guard !Task.isCancelled, model.launchPanel?.id == contextID else { return }
            found[request.harness] = result
            if result.url != nil { problem = await model.launch(request, available: [request.harness]) }
            else { problem = result.problem(for: request.harness) }
            launching = false
            launchTask = nil
        }
    }
}

/// One harness as a tile: its mark and name; dimmed and disabled when it is not installed.
private struct HarnessTile: View {
    let kind: HarnessKind
    let resolution: HarnessLocator.Resolution?
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(spacing: 6) {
                HarnessMark(kind: kind, size: 20)
                Text(kind.displayName).lineLimit(1)
                switch resolution {
                case .missing?:
                    Text(Strings.notFound).font(.caption).foregroundStyle(.secondary)
                case .failed?:
                    Label(Strings.discoveryRetry, systemImage: "arrow.clockwise")
                        .font(.caption).foregroundStyle(.orange).lineLimit(1)
                case nil, .found?:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity)
            .padding(10)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? Color.accentColor.opacity(0.08) : Color.clear)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: selected ? 1.5 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if resolution == nil {
                    ProgressView().controlSize(.mini).padding(6)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .opacity(resolution == .missing ? 0.45 : 1)
        .disabled(resolution == .missing)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(kind.displayName)
        .accessibilityValue(statusText)
    }

    private var statusText: String {
        switch resolution {
        case nil: Strings.lookingFor
        case .missing?: Strings.notFound
        case .failed?: Strings.discoveryRetry
        case .found?: ""
        }
    }
}

extension HarnessKind {
    /// How to install the harness, shown when it is not found.
    var installCommand: String? {
        switch self {
        case .shell: nil
        case .opencode: "npm install -g opencode-ai"
        case .claudeCode: "npm install -g @anthropic-ai/claude-code"
        case .codexCLI: "npm install -g @openai/codex"
        }
    }
}
#endif
