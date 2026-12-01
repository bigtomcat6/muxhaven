#if os(macOS)
import MuxHavenCore
import SwiftUI

struct AutomationsEditorView: View {
    let appModel: AppModel
    let model: AutomationsModel
    @Bindable var editor: AutomationEditorModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(editor.isReplacement ? Strings.automationReplaceTitle : Strings.automationCreateTitle)
                .font(.title3.weight(.semibold))
                .padding([.horizontal, .top], 20)
            Text(AutomationServiceText.title(editor.context.service))
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 2)
            Form {
                nameSection
                scheduleSection
                actionSection
                if !editor.isReplacement {
                    creatorSection
                }
                fallbackSection
            }
            .formStyle(.grouped)
            .disabled(editor.isSubmitting)
            footer
        }
        .frame(width: 620)
        .frame(maxHeight: 760)
        .accessibilityIdentifier("automation-editor")
        .interactiveDismissDisabled(editor.isSubmitting)
        .onAppear { requestFolderGate() }
        .onChange(of: editor.creatorID) { _, _ in requestFolderGate() }
        .alert(Strings.automationReplaceConfirmationTitle,
               isPresented: $editor.confirmingReplacement) {
            Button(Strings.automationReplace) {
                model.submitEditor(replacementConfirmed: true)
            }
            Button(Strings.cancel, role: .cancel) {}
        } message: {
            Text(Strings.automationReplaceConfirmation)
        }
    }

    private var nameSection: some View {
        Section(Strings.automationName) {
            TextField(Strings.automationName, text: $editor.name)
                .labelsHidden()
                .accessibilityIdentifier("automation-name")
        }
    }

    private var scheduleSection: some View {
        Section(Strings.automationSchedule) {
            Picker(Strings.automationSchedule, selection: $editor.scheduleKind) {
                Text(Strings.automationAt).tag(AutomationScheduleKind.at)
                Text(Strings.automationEveryLabel).tag(AutomationScheduleKind.every)
                Text(Strings.automationCron).tag(AutomationScheduleKind.cron)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("automation-schedule")
            switch editor.scheduleKind {
            case .at:
                DatePicker(Strings.automationDateTime, selection: $editor.atDate,
                           in: Date()..., displayedComponents: [.date, .hourAndMinute])
                    .accessibilityIdentifier("automation-date")
            case .every:
                HStack {
                    TextField(Strings.automationInterval, value: $editor.intervalValue, format: .number)
                        .frame(width: 90)
                    Picker(Strings.automationIntervalUnit, selection: $editor.intervalUnit) {
                        Text(Strings.automationSecondsUnit).tag(AutomationIntervalUnit.seconds)
                        Text(Strings.automationMinutesUnit).tag(AutomationIntervalUnit.minutes)
                        Text(Strings.automationHoursUnit).tag(AutomationIntervalUnit.hours)
                        Text(Strings.automationDaysUnit).tag(AutomationIntervalUnit.days)
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("automation-interval")
                }
                Text(intervalMinimumHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .cron:
                TextField(Strings.automationCronExpression, text: $editor.cronExpression)
                    .font(.body.monospaced())
                    .accessibilityIdentifier("automation-cron")
                Text(cronPreview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var actionSection: some View {
        Section(Strings.automationAction) {
            Picker(Strings.automationAction, selection: $editor.actionKind) {
                Text(Strings.automationPrompt).tag(AutomationActionKind.prompt)
                Text(Strings.automationCodeMode).tag(AutomationActionKind.code)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("automation-action")
            TextEditor(text: $editor.actionText)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 110)
                .accessibilityLabel(actionTextLabel)
                .accessibilityIdentifier("automation-action-text")
        }
    }

    private var creatorSection: some View {
        Section(Strings.automationCreator) {
            if editor.context.creators.isEmpty {
                Text(Strings.automationsNoCreator).foregroundStyle(.secondary)
            } else {
                Picker(Strings.automationCreator, selection: $editor.creatorID) {
                    ForEach(editor.context.creators) { creator in
                        Text(creatorName(creator)).tag(Optional(creator.id))
                    }
                }
                .accessibilityIdentifier("automation-creator")
                Text(Strings.automationCreatorHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var fallbackSection: some View {
        Section(Strings.automationDraftFallback) {
            Text(Strings.automationShellDraftOnly)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Strings.automationMCPEventHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !editor.isReplacement, editor.context.creators.isEmpty {
                Text(Strings.automationDraftFallbackHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if folderGate?.isEnabled == true {
                AutomationDraftMenu(appModel: appModel, model: model,
                                    destination: .editor(editor))
                    .accessibilityIdentifier("automation-editor-draft")
            } else {
                folderGateStatus
            }
        }
    }

    @ViewBuilder
    private var folderGateStatus: some View {
        if folderGate == nil || folderGate == .checking {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(Strings.automationsLoading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if let message = folderGate?.authoringMessage {
            Label(message, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("automation-folder-gate")
        }
    }

    private var folderGate: AutomationFolderGate? {
        let destination = AutomationDraftDestination.editor(editor)
        return model.folderGate(for: destination.service, directory: destination.directory)
    }

    private func requestFolderGate() {
        let destination = AutomationDraftDestination.editor(editor)
        model.requestFolderGate(service: destination.service,
                                directory: destination.directory)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let problem = editor.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if editor.isSubmitting { ProgressView().controlSize(.small) }
            Button(Strings.cancel) { dismiss() }
                .disabled(editor.isSubmitting)
                .accessibilityIdentifier("automation-cancel")
            Button(editor.isReplacement ? Strings.automationReplace : Strings.create) {
                if editor.isReplacement {
                    editor.confirmingReplacement = true
                } else {
                    model.submitEditor()
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(editor.isSubmitting || editor.submissionsSuspended
                      || folderGate?.isEnabled != true)
            .accessibilityIdentifier("automation-submit")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var intervalMinimumHelp: String {
        editor.actionKind == .code
            ? Strings.automationIntervalMinimumCode
            : Strings.automationIntervalMinimumOther
    }

    private var cronPreview: String {
        let trimmed = editor.cronExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        switch AutomationCron.summary(trimmed) {
        case .raw:
            return Strings.automationCronRaw
        case let summary:
            return AutomationScheduleText.cronText(summary)
        }
    }

    private func creatorName(_ creator: AutomationCreatorCandidate) -> String {
        if let session = appModel.session(creator.terminalID) {
            return appModel.displayName(session)
        }
        return creator.jump.session.rawValue
    }

    private var actionTextLabel: String {
        switch editor.actionKind {
        case .prompt: return Strings.automationPromptText
        case .code: return Strings.automationScriptText
        }
    }
}
#endif
