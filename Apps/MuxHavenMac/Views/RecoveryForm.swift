#if os(macOS)
import SwiftUI
import MuxHavenCore
import MuxHavenHost

struct RecoveryForm: View {
    @Bindable var model: AppModel
    let session: TerminalSession
    @Environment(\.dismiss) private var dismiss
    @State private var sessionID: String
    @State private var directory: String
    @State private var home: String
    @State private var dataHome: String
    @State private var configHome: String
    @State private var databaseOverride: String
    @State private var stateHome: String
    @State private var configurationPath: String
    @State private var resumeEarlier = false
    @State private var newConversation = false
    @State private var flow: RecoveryFormModel
    @State private var showParentConfirmation = false
    @State private var restoreTask: Task<Void, Never>?

    init(model: AppModel, session: TerminalSession) {
        self.model = model; self.session = session
        _flow = State(initialValue: RecoveryFormModel(preflight: {
            try await model.preflightRecovery(session)
        }) { target, configuration, newConversation in
            try await model.recover(session, configuration: configuration, target: target, newConversation: newConversation)
        })
        let target = session.openCodeResume
        _sessionID = State(initialValue: session.surface == .conversation ? "" : target?.sessionID.rawValue ?? "")
        _directory = State(initialValue: target?.launch.workingDirectory ?? session.workingDirectory)
        _home = State(initialValue: target?.launch.home ?? FileManager.default.homeDirectoryForCurrentUser.path)
        _dataHome = State(initialValue: target?.launch.dataHome ?? "")
        _configHome = State(initialValue: target?.launch.configHome ?? "")
        _databaseOverride = State(initialValue: target?.launch.databaseOverride ?? "")
        _stateHome = State(initialValue: target?.launch.stateHome ?? "")
        _configurationPath = State(initialValue: session.openCodeConfiguration?.path ?? target?.configuration?.path ?? "")
    }

    private var harness: HarnessKind { session.recoveryHarness ?? session.harness }
    private var isOpenCode: Bool { harness == .opencode || resumeEarlier }
    private var isClaude: Bool { harness == .claudeCode }
    private var canRestoreClaude: Bool {
        isClaude && model.canRestoreClaudeCodeSession(session)
    }
    private var usesSavedTabs: Bool { session.surface == .conversation && sessionID.isEmpty && !newConversation }
    private var canResumeEarlier: Bool { harness != .opencode && harness != .claudeCode && session.openCodeResume != nil }
    private var hasVerifiedConversationRecovery: Bool {
        if isClaude { return canRestoreClaude }
        return harness == .opencode || harness == .shell
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Strings.restoreSession).font(.title3.weight(.semibold))
                Text(model.displayName(session)).foregroundStyle(.secondary)
                if isOpenCode, let observed = session.openCodeResume?.observedAt {
                    Text("\(Strings.lastConfirmedConversation) · \(observed.formatted(.dateTime.year().month().day().hour().minute()))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding([.horizontal, .top], 20)
            Form {
                if canResumeEarlier {
                    Section { Toggle(Strings.resumeEarlierOpenCode, isOn: $resumeEarlier) }
                }
                if isOpenCode {
                    Section {
                        Toggle(session.surface == .conversation ? Strings.openNewNativeConversation : Strings.openNewOpenCode,
                               isOn: $newConversation)
                        LabeledContent(Strings.conversationID) {
                            TextField(Strings.conversationID, text: $sessionID, prompt: Text(verbatim: "ses_…"))
                                .labelsHidden()
                                .font(.body.monospaced())
                                .multilineTextAlignment(.trailing)
                                .disabled(newConversation)
                                .accessibilityIdentifier("recovery-session-id")
                        }
                        .help(session.surface == .conversation ? Strings.nativeConversationRecoveryHelp : Strings.conversationIDHelp)
                        TextField(Strings.directory, text: $directory)
                            .disabled(usesSavedTabs)
                        if session.surface == .conversation {
                            LabeledContent(Strings.selectedConversation,
                                value: session.openCodeConversationSelected?.rawValue ?? Strings.home)
                            DisclosureGroup(Strings.savedConversationTabs) {
                                ForEach(session.openCodeConversationTabs ?? [], id: \.self) { tab in
                                    Text(tab.rawValue).textSelection(.enabled)
                                }
                            }
                        }
                    } footer: {
                        Text(session.surface == .conversation ? Strings.nativeConversationRecoveryHelp : Strings.resumeConfirmationHelp)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if isClaude {
                    Section {
                        Text(canRestoreClaude ? Strings.claudeCodeRestoreHelp : Strings.claudeCodeRestoreUnavailable)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        LabeledContent(Strings.directory) {
                            Text(session.workingDirectory).textSelection(.enabled).truncationMode(.middle)
                        }
                    }
                    Section {
                        Button(Strings.startFreshSession) {
                            restoreTask = Task {
                                await flow.restore(target: nil, configuration: nil,
                                                   newConversation: true)
                            }
                        }
                    } footer: {
                        if canRestoreClaude {
                            Text(Strings.claudeCodeStartFreshHelp)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Section {
                        Text(Strings.shellReopenHelp).foregroundStyle(.secondary)
                        LabeledContent(Strings.directory) {
                            Text(session.workingDirectory).textSelection(.enabled).truncationMode(.middle)
                        }
                    }
                }
                if !hasVerifiedConversationRecovery && !isClaude {
                    Section {
                        Text(Strings.conversationRecoveryUnsupported)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(Strings.startFreshSession) {
                            restoreTask = Task {
                                await flow.restore(target: nil, configuration: nil,
                                                   newConversation: true)
                            }
                        }
                    }
                }
                if isOpenCode || session.openCodeConfiguration != nil {
                    Section {
                        LabeledContent(Strings.configuration) {
                            Menu {
                                Button(Strings.openCodeDefault) { configurationPath = "" }
                                ForEach(model.preferences.openCodeConfigurations) { reference in
                                    Button(reference.name) { configurationPath = reference.path }
                                }
                                Divider()
                                Button(Strings.otherFile) {
                                    Task {
                                        if let url = await OpenCodeConfigurationFilePicker.chooseFile() { configurationPath = url.path }
                                    }
                                }
                            } label: {
                                Text(configurationName)
                            }
                            .fixedSize()
                        }
                        if !configurationPath.isEmpty {
                            Text(configurationPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .truncationMode(.middle)
                            .accessibilityIdentifier("recovery-config-path")
                        }
                    }
                }
                if isOpenCode {
                    Section {
                        DisclosureGroup(Strings.storageContext) {
                            TextField("HOME", text: $home)
                            TextField("XDG_DATA_HOME", text: $dataHome)
                            TextField("XDG_CONFIG_HOME", text: $configHome)
                            TextField("XDG_STATE_HOME", text: $stateHome)
                            TextField("OPENCODE_DB", text: $databaseOverride)
                        }
                        .disabled(usesSavedTabs)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(flow.busy)
            HStack {
                if let problem = flow.problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
                Spacer()
                if flow.busy { ProgressView().controlSize(.small) }
                Button(Strings.cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(flow.busy)
                Button(Strings.restoreNow) { restoreTask = Task { await restore() } }
                    .keyboardShortcut(.defaultAction).disabled(flow.busy || !(hasVerifiedConversationRecovery || resumeEarlier) || (isOpenCode && sessionID.isEmpty && !newConversation && !usesSavedTabs))
                    .accessibilityIdentifier("restore-session-confirm")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 570)
        .interactiveDismissDisabled(flow.busy)
        .onDisappear { restoreTask?.cancel(); restoreTask = nil }
        .onChange(of: flow.proposal) { _, proposal in showParentConfirmation = proposal != nil }
        .alert(proposalTitle(flow.proposal), isPresented: $showParentConfirmation, presenting: flow.proposal) { _ in
            Button(Strings.cancel, role: .cancel) { flow.cancelProposal() }
            Button(Strings.restoreNow) { restoreTask = Task { await flow.confirmProposal() } }
        } message: { proposal in
            Text(proposalMessage(proposal))
        }
    }

    private func proposalTitle(_ proposal: RecoveryFormModel.Proposal?) -> String {
        guard let proposal else { return Strings.restoreMainConversation }
        if proposal.requiresRuntimeConfirmation { return Strings.restoreV2Conversation }
        if proposal.target.launch.workingDirectory != proposal.enteredDirectory { return Strings.restoreOriginalDirectory }
        return Strings.restoreMainConversation
    }

    private func proposalMessage(_ proposal: RecoveryFormModel.Proposal) -> String {
        let changesDirectory = proposal.target.launch.workingDirectory != proposal.enteredDirectory
        let help = proposal.requiresRuntimeConfirmation ? Strings.v2RecoveryConfirmationHelp
            : changesDirectory ? Strings.originalDirectoryRecoveryHelp
            : Strings.mainConversationRecoveryHelp
        var lines = [help, "",
            "\(Strings.savedConversationID): \(proposal.originalID.rawValue)",
            "\(Strings.mainConversationID): \(proposal.target.sessionID.rawValue)"]
        if changesDirectory {
            lines.append("\(Strings.enteredDirectory): \(proposal.enteredDirectory)")
            lines.append("\(Strings.conversationDirectory): \(proposal.target.launch.workingDirectory)")
        }
        return lines.joined(separator: "\n")
    }

    /// The saved reference matching the chosen path, else the file's name, else OpenCode default.
    private var configurationName: String {
        if configurationPath.isEmpty { return Strings.openCodeDefault }
        if let reference = model.preferences.openCodeConfigurations.first(where: { $0.path == configurationPath }) {
            return reference.name
        }
        return URL(fileURLWithPath: configurationPath).lastPathComponent
    }

    private func restore() async {
        flow.problem = nil
        let selected: OpenCodeConfigurationReference? = configurationPath.isEmpty ? nil :
            OpenCodeConfigurationReference(id: session.openCodeConfiguration?.id ?? UUID(),
                name: session.openCodeConfiguration?.name ?? URL(fileURLWithPath: configurationPath).lastPathComponent, path: configurationPath)
        var target: OpenCodeResumeContext?
        if isOpenCode, !usesSavedTabs {
            var launch = OpenCodeLaunchContext(workingDirectory: directory, home: home,
                dataHome: dataHome.isEmpty ? nil : dataHome, configHome: configHome.isEmpty ? nil : configHome,
                stateHome: stateHome.isEmpty ? nil : stateHome)
            launch.profile = session.openCodeResume?.launch.profile
            launch.reportedVersion = session.openCodeResume?.launch.reportedVersion
            launch.databaseOverride = databaseOverride.isEmpty ? nil : databaseOverride
            target = OpenCodeResumeContext(sessionID: HarnessSessionID(sessionID), launch: launch,
                configuration: selected, observedAt: Date(), evidence: .explicitSelection)
            guard newConversation ? launch.isValid : target?.isValid == true else { flow.problem = Strings.invalidRecoveryTarget; return }
        }
        await flow.restore(target: target, configuration: selected, newConversation: newConversation)
    }
}
#endif
