#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI

/// The singleton Automations window. Its own content observes window visibility, so
/// polling stops when this window is covered or miniaturized without touching the main
/// window's route or key state.
struct AutomationsView: View {
    let appModel: AppModel
    @Bindable var model: AutomationsModel

    var body: some View {
        VStack(spacing: 0) {
            banners
            content
            footer
        }
        .frame(minWidth: 840, minHeight: 520)
        .navigationTitle(Strings.automations)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.requestRefresh()
                } label: {
                    Label(Strings.refresh, systemImage: "arrow.clockwise")
                }
                .disabled(model.isLoading)
                .help(Strings.automationsRefreshHelp)
                .accessibilityIdentifier("automations-refresh")
                AutomationDraftMenu(appModel: appModel)
                    .disabled(model.hostState == .unsupported)
                    .accessibilityIdentifier("automations-draft")
            }
        }
        .background(WindowStateObserver(onChange: { _, isVisible in
            model.setVisible(isVisible)
        }))
        .onAppear { model.setVisible(true) }
        .onDisappear { model.setVisible(false) }
        .sheet(item: $model.editor) { editor in
            AutomationsEditorView(appModel: appModel, model: model, editor: editor)
        }
        .alert(Strings.automationDeleteTitle,
               isPresented: deleteConfirmation) {
            Button(Strings.delete, role: .destructive) {
                if let target = model.deleteTarget { model.delete(target) }
            }
            Button(Strings.cancel, role: .cancel) { model.deleteTarget = nil }
        } message: {
            Text(Strings.automationDeleteMessage)
        }
    }

    @ViewBuilder
    private var banners: some View {
        if let notice = model.notice {
            AutomationNoticeBanner(model: model, notice: notice)
        }
        if let problem = model.problem {
            HStack(spacing: 10) {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Spacer(minLength: 0)
                Button(Strings.retry) { model.requestRefresh() }
                    .disabled(!model.isVisible || model.isLoading)
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        if let problem = appModel.automationDraftProblem {
            HStack(spacing: 10) {
                Label(problem, systemImage: "text.bubble")
                    .foregroundStyle(.orange)
                Spacer(minLength: 0)
                Button(Strings.dismiss) { appModel.automationDraftProblem = nil }
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.hostState {
        case .loading where model.services.isEmpty:
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(Strings.automationsLoading).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unsupported:
            ContentUnavailableView {
                Label(Strings.automations, systemImage: "calendar.badge.clock")
            } description: {
                Text(Strings.automationsHostUnsupported + " " + Strings.outdatedHostActionGuidance)
            } actions: {
                Button(Strings.retry) { model.requestRefresh() }
                Button(Strings.openSettings) { appModel.showSettings() }
            }
            .accessibilityIdentifier("automations-host-gate")
        case .failed(let message) where model.services.isEmpty:
            ContentUnavailableView {
                Label(Strings.automationsLoadFailed, systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button(Strings.retry) { model.requestRefresh() }
                AutomationDraftMenu(appModel: appModel)
            }
        default:
            if model.services.isEmpty {
                ContentUnavailableView {
                    Label(Strings.automationsNoServices, systemImage: "server.rack")
                } description: {
                    Text(Strings.automationsNoServicesHelp)
                } actions: {
                    AutomationDraftMenu(appModel: appModel)
                }
            } else {
                HSplitView {
                    listPane
                        .frame(minWidth: 330, idealWidth: 400, maxWidth: 520)
                    detailPane
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var listPane: some View {
        List(selection: $model.selectedReference) {
            ForEach(model.services) { section in
                Section {
                    serviceRows(section)
                } header: {
                    serviceHeader(section)
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("automations-list")
    }

    @ViewBuilder
    private func serviceRows(_ section: OpenCodeAutomationServiceSection) -> some View {
        if let message = availabilityMessage(section) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: availabilitySymbol(section))
                    .foregroundStyle(availabilityTint(section))
                VStack(alignment: .leading, spacing: 4) {
                    Text(message)
                    if section.failure != nil, !section.rows.isEmpty {
                        Text(Strings.automationsRetainedRows).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        if section.failure != nil {
                            Button(Strings.retry) { model.requestRefresh() }
                        }
                        AutomationDraftMenu(appModel: appModel, model: model,
                            destination: .init(service: section.service, directory: section.service.serverDirectory))
                    }
                    .font(.caption)
                    if section.automationCommandAvailable == false {
                        Text(Strings.automationCommandUnavailable)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        ForEach(section.groups, id: \.status) { group in
            groupHeader(group)
            if !model.collapsedGroups.contains(group.status) {
                ForEach(group.rows, id: \.automationID) { row in
                    automationRow(row, section: section)
                        .tag(model.reference(for: row, in: section))
                }
            }
        }
        if section.availability == .enabled, section.rows.isEmpty, section.failure == nil {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(Strings.automationsEmptyService).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    AutomationDraftMenu(appModel: appModel, model: model,
                        destination: .init(service: section.service, directory: section.service.serverDirectory),
                        titleVisible: false)
                }
                Text(section.automationCommandAvailable == false
                     ? Strings.automationCommandUnavailable
                     : Strings.automationsEmptyServiceHelp)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .font(.callout)
            .padding(.vertical, 2)
        }
    }

    private func serviceHeader(_ section: OpenCodeAutomationServiceSection) -> some View {
        let title = AutomationServiceText.title(section.service)
        let detail = AutomationServiceText.detail(section.service)
        let creators = AutomationRowPresentation.creatorCandidates(in: section)
        return HStack(spacing: 8) {
            Image(systemName: "server.rack").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if section.availability == .enabled, section.failure == nil {
                Button {
                    model.beginCreate(service: section.service)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(creators.isEmpty)
                .help(creators.isEmpty ? Strings.automationsNoCreator : Strings.automationCreate)
                .accessibilityLabel(Strings.automationCreate)
                .accessibilityIdentifier("automation-create-\(section.service.serviceGeneration.uuidString)")
            }
        }
        .padding(.vertical, 3)
    }

    private func groupHeader(_ group: OpenCodeAutomationGroup) -> some View {
        Button {
            model.toggleGroup(group.status)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: model.collapsedGroups.contains(group.status)
                      ? "chevron.right" : "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(groupTitle(group.status))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: "\(group.rows.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Strings.automationStatusGroupAccessibility(
            groupTitle(group.status), group.rows.count,
            collapsed: model.collapsedGroups.contains(group.status)))
    }

    private func automationRow(_ row: OpenCodeAutomationRow,
                               section: OpenCodeAutomationServiceSection) -> some View {
        let reference = model.reference(for: row, in: section)
        return HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(statusTint(row.status))
                .frame(width: 7, height: 7)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(AutomationScheduleText.summary(row.trigger)).lineLimit(1)
                Text(AutomationActionText.summary(row.action))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(AutomationFolderText.abbreviated(row.directory))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if model.mutatingReferences.contains(reference) {
                ProgressView().controlSize(.small)
            } else if let outcome = row.lastOutcome {
                Image(systemName: AutomationOutcomeText.symbol(outcome))
                    .font(.caption)
                    .foregroundStyle(outcomeTint(outcome))
                    .accessibilityLabel(AutomationOutcomeText.text(outcome))
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("automation-row-\(row.automationID)")
        .contextMenu {
            rowActions(row, section: section)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Strings.automationRowAccessibility(
            schedule: AutomationScheduleText.summary(row.trigger),
            action: AutomationActionText.summary(row.action),
            folder: AutomationFolderText.abbreviated(row.directory),
            status: groupTitle(row.status.group)))
    }

    @ViewBuilder
    private func rowActions(_ row: OpenCodeAutomationRow,
                            section: OpenCodeAutomationServiceSection) -> some View {
        let reference = model.reference(for: row, in: section)
        let editable = model.editability(for: row, in: section)
        let available = section.availability == .enabled && section.failure == nil
        if row.status == .active {
            Button(Strings.pause) { model.pause(row, in: section) }
                .disabled(!available || model.mutatingReferences.contains(reference))
        } else if row.status == .paused {
            Button(Strings.resume) { model.resume(row, in: section) }
                .disabled(!available || model.mutatingReferences.contains(reference))
        }
        Button(Strings.automationReplace) { model.beginReplace(row, in: section) }
            .disabled(!editable.isEnabled || !available
                      || model.mutatingReferences.contains(reference))
            .help(editDisabledText(editable))
        Divider()
        Button(Strings.delete, role: .destructive) { model.deleteTarget = reference }
            .disabled(!available || model.mutatingReferences.contains(reference))
    }

    @ViewBuilder
    private var detailPane: some View {
        if let row = model.selectedRow, let section = model.selectedSection {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    detailHeader(row, section: section)
                    detailFields(row, section: section)
                    lastRunView(row)
                    detailMetadata(row)
                    editabilityNotice(row, section: section)
                    detailActions(row, section: section)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("automation-detail")
        } else {
            ContentUnavailableView(Strings.automationsSelectRow, systemImage: "calendar.badge.clock")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detailHeader(_ row: OpenCodeAutomationRow,
                              section: OpenCodeAutomationServiceSection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !row.name.isEmpty {
                Text(row.name).font(.title3.weight(.semibold)).textSelection(.enabled)
            }
            Text(AutomationScheduleText.summary(row.trigger))
                .font(row.name.isEmpty ? .title3.weight(.semibold) : .headline)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Label(groupTitle(row.status.group), systemImage: "circle.fill")
                    .font(.caption)
                    .foregroundStyle(statusTint(row.status))
                if model.mutatingReferences.contains(model.reference(for: row, in: section)) {
                    ProgressView().controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private func detailFields(_ row: OpenCodeAutomationRow,
                              section: OpenCodeAutomationServiceSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            detailValue(Strings.automationWhen, value: AutomationScheduleText.detail(row.trigger))
            VStack(alignment: .leading, spacing: 4) {
                Text(Strings.automationDo).font(.caption).foregroundStyle(.secondary)
                Text(AutomationActionText.kind(row.action)).font(.subheadline.weight(.medium))
                Text(AutomationActionText.detail(row.action))
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            detailValue(Strings.folder, value: row.directory, selectable: true)
            detailValue(Strings.automationCreator, value: creatorText(row))
            detailValue(Strings.automationService,
                        value: "\(AutomationServiceText.title(section.service)) · \(AutomationServiceText.detail(section.service))")
            if let jump = row.creatorJump, appModel.session(jump.terminalID) != nil {
                jumpRow(Strings.automationCreatorSession, jump: jump, reference: model.reference(for: row, in: section))
            }
            if let jump = row.recipientJump, appModel.session(jump.terminalID) != nil {
                jumpRow(Strings.automationWakeTarget, jump: jump, reference: model.reference(for: row, in: section))
            }
            detailValue(Strings.automationRunCount, value: String(row.runCount))
            if let due = row.nextDueAt {
                detailValue(Strings.automationDue,
                            value: due.formatted(date: .abbreviated, time: .shortened))
            }
            if let expires = row.expiresAt {
                detailValue(Strings.automationExpires,
                            value: expires.formatted(date: .abbreviated, time: .shortened))
            }
        }
    }

    private func jumpRow(_ label: String, jump: OpenCodeAutomationJump, reference: OpenCodeAutomationReference) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(appModel.session(jump.terminalID).map(appModel.displayName) ?? jump.session.rawValue)
                Button(Strings.automationOpenSession) {
                    Task { await appModel.openAutomationSession(jump, from: reference) }
                }
                .buttonStyle(.link)
            }
        }
    }

    private func lastRunView(_ row: OpenCodeAutomationRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Strings.automationLastRun).font(.subheadline.weight(.semibold))
            if row.lastRunAt == nil, row.lastOutcome == nil {
                Text(Strings.automationNeverRun).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 12) {
                    if let outcome = row.lastOutcome {
                        Label(AutomationOutcomeText.text(outcome), systemImage: AutomationOutcomeText.symbol(outcome))
                            .foregroundStyle(outcomeTint(outcome))
                    } else {
                        Text(Strings.automationOutcomeUnknown).foregroundStyle(.orange)
                    }
                    if let date = row.lastRunAt {
                        Text(date.formatted(date: .abbreviated, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }
            if let shell = row.shellOutput {
                detailValue(Strings.automationShellExit, value: shellExitText(shell.exit))
                if !shell.output.isEmpty {
                    let bounded = boundedOutput(shell.output)
                    outputView(text: bounded.text, truncated: bounded.truncated)
                }
            } else if let output = row.lastOutput, !output.isEmpty {
                let bounded = boundedOutput(output)
                outputView(text: bounded.text, truncated: bounded.truncated)
            }
        }
    }

    private func boundedOutput(_ text: String) -> (text: String, truncated: Bool) {
        let limit = 16_384
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit)), true)
    }

    private func outputView(text: String, truncated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Strings.automationOutput).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            if truncated {
                Text(Strings.automationOutputTruncated)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func detailMetadata(_ row: OpenCodeAutomationRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            detailValue(Strings.automationUpdated,
                        value: row.updatedAt.formatted(date: .abbreviated, time: .standard))
        }
    }

    private func editabilityNotice(_ row: OpenCodeAutomationRow,
                                   section: OpenCodeAutomationServiceSection) -> some View {
        let editability = model.editability(for: row, in: section)
        return Group {
            if case .disabled(let reason) = editability {
                Label(Strings.automationEditDisabled(reason), systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func detailActions(_ row: OpenCodeAutomationRow,
                               section: OpenCodeAutomationServiceSection) -> some View {
        let reference = model.reference(for: row, in: section)
        let editability = model.editability(for: row, in: section)
        let available = section.availability == .enabled && section.failure == nil
        let folderGate = model.folderGate(for: row, in: section)
        let folderReady = folderGate?.isEnabled == true
        let mutating = model.mutatingReferences.contains(reference)
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(spacing: 10) {
                if row.status == .active {
                    Button(Strings.pause) { model.pause(row, in: section) }
                        .disabled(!available || mutating)
                        .accessibilityIdentifier("automation-pause")
                } else if row.status == .paused {
                    Button(Strings.resume) { model.resume(row, in: section) }
                        .disabled(!available || mutating)
                        .accessibilityIdentifier("automation-resume")
                }
                Button(Strings.automationReplace) { model.beginReplace(row, in: section) }
                    .disabled(!editability.isEnabled || !available || !folderReady || mutating)
                    .help(editDisabledText(editability))
                    .accessibilityIdentifier("automation-replace")
                Spacer(minLength: 0)
                Button(Strings.delete, role: .destructive) {
                    model.deleteTarget = reference
                }
                .disabled(!available || mutating)
                .accessibilityIdentifier("automation-delete")
            }
            if !editability.isEnabled || row.status == .active {
                if folderReady {
                    AutomationDraftMenu(appModel: appModel, model: model,
                                        destination: .row(row, in: section))
                        .font(.callout)
                } else {
                    folderGateStatus(folderGate)
                }
            }
        }
    }

    @ViewBuilder
    private func folderGateStatus(_ gate: AutomationFolderGate?) -> some View {
        if gate == nil || gate == .checking {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(Strings.automationsLoading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if let message = gate?.authoringMessage {
            Label(message, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func detailValue(_ label: String, value: String, selectable: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            if selectable {
                Text(value).font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(value).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let updated = model.lastUpdated {
                Text(Strings.automationLastUpdated(updated.formatted(date: .omitted, time: .standard)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.isVisible {
                Text(Strings.automationsVisibleRefresh)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var deleteConfirmation: Binding<Bool> {
        Binding(get: { model.deleteTarget != nil },
                set: { if !$0 { model.deleteTarget = nil } })
    }

    private func creatorText(_ row: OpenCodeAutomationRow) -> String {
        if let jump = row.creatorJump, let session = appModel.session(jump.terminalID) {
            return appModel.displayName(session)
        }
        return row.creator?.rawValue ?? Strings.unknownValue
    }

    private func groupTitle(_ group: OpenCodeAutomationStatusGroup) -> String {
        switch group {
        case .active: return Strings.active
        case .paused: return Strings.paused
        case .done: return Strings.done
        case .unknown: return Strings.automationUnknownStatus
        }
    }

    private func availabilityMessage(_ section: OpenCodeAutomationServiceSection) -> String? {
        if let failure = section.failure {
            return AutomationFailureText.message(failure)
        }
        switch section.availability {
        case .enabled: return nil
        case .disabled: return Strings.automationServiceDisabled
        case .unsupported(let version): return Strings.automationServiceVersionUnsupported(version)
        case .unknown: return Strings.automationServiceAvailabilityUnknown
        }
    }

    private func availabilitySymbol(_ section: OpenCodeAutomationServiceSection) -> String {
        if section.failure != nil { return "exclamationmark.triangle" }
        switch section.availability {
        case .enabled: return "checkmark.circle"
        case .disabled: return "pause.circle"
        case .unsupported: return "questionmark.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    private func availabilityTint(_ section: OpenCodeAutomationServiceSection) -> Color {
        if section.failure != nil { return .red }
        switch section.availability {
        case .enabled: return .secondary
        case .disabled, .unsupported, .unknown: return .orange
        }
    }

    private func editDisabledText(_ editability: AutomationEditability) -> String {
        switch editability {
        case .enabled: return ""
        case .disabled(let reason): return Strings.automationEditDisabled(reason)
        }
    }

    private func shellExitText(_ exit: OpenCodeAutomationShellExit) -> String {
        switch exit {
        case .code(let code): return String(code)
        case .unknown: return Strings.unknownValue
        case .unavailable: return Strings.automationExitNotReported
        }
    }

    private func statusTint(_ status: OpenCodeAutomationStatus) -> Color {
        switch status {
        case .active: return .green
        case .paused: return .orange
        case .done: return .secondary
        case .unknown: return .orange
        }
    }

    private func outcomeTint(_ outcome: OpenCodeAutomationOutcome) -> Color {
        switch AutomationOutcomeText.tint(outcome) {
        case .positive: return .green
        case .negative: return .red
        case .warning: return .orange
        case .neutral: return .secondary
        }
    }
}

private struct AutomationNoticeBanner: View {
    let model: AutomationsModel
    let notice: AutomationsNotice

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                Text(notice.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.dismissNotice()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Strings.dismiss)
            }
            .font(.callout)
            if let cleanup = notice.cleanup {
                Text(verbatim: "\(Strings.automationNewID): \(cleanup.replacement.automationID) · \(Strings.automationOriginalID): \(cleanup.original.automationID)")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                if model.canRetryCleanup(cleanup) {
                    HStack(spacing: 8) {
                        if model.cleanupRetrying {
                            ProgressView().controlSize(.small)
                        }
                        Button(Strings.automationDeleteOriginal) { model.retryCleanup() }
                            .disabled(model.cleanupRetrying)
                            .accessibilityIdentifier("automation-cleanup-retry")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .accessibilityIdentifier("automation-notice")
    }

    private var tint: Color {
        switch notice.kind {
        case .info: return .accentColor
        case .warning: return .orange
        case .error: return .red
        }
    }

    private var symbol: String {
        switch notice.kind {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle"
        case .error: return "exclamationmark.octagon"
        }
    }
}

private struct WorkspaceDraftFolder: Identifiable {
    let id: UUID
    let name: String
    let path: String
}

struct AutomationDraftMenu: View {
    let appModel: AppModel
    var model: AutomationsModel?
    /// Nil keeps the ordinary saved-folder menu. A row/editor association pins the
    /// draft to its exact service generation and folder instead of offering another
    /// folder that could reroute the draft to a different service.
    var destination: AutomationDraftDestination?
    var titleVisible = true

    var body: some View {
        Menu {
            if let destination {
                Section(Strings.folder) {
                    Button(abbreviated(destination.directory)) { open(destination) }
                }
            } else {
                if !recents.isEmpty {
                    Section(Strings.recent) {
                        ForEach(recents, id: \.self) { path in
                            Button(abbreviated(path)) { open(path) }
                        }
                    }
                }
                if !workspaces.isEmpty {
                    Section(Strings.workspaces) {
                        ForEach(workspaces) { workspace in
                            Button(workspace.name) { open(workspace.path) }
                        }
                    }
                }
            }
        } label: {
            if titleVisible {
                Label(Strings.automationUseDraft, systemImage: "text.bubble")
            } else {
                Image(systemName: "text.bubble")
            }
        }
        .disabled(appModel.automationDraftInProgress || !hasAnyFolder)
        .help(draftHelp)
        .task(id: destination) {
            if let destination,
               model?.folderGate(for: destination.service, directory: destination.directory) == nil {
                model?.requestFolderGate(service: destination.service, directory: destination.directory)
            }
        }
    }

    private var recents: [String] {
        var seen = Set<String>()
        return appModel.preferences.recentDirectories.filter {
            seen.insert($0).inserted
        }
    }

    private var workspaces: [WorkspaceDraftFolder] {
        var seen = Set<String>()
        return appModel.workspaces.compactMap { workspace in
            guard let path = appModel.launchDirectory(in: .workspace(workspace.id)),
                  seen.insert(path).inserted else { return nil }
            return WorkspaceDraftFolder(id: workspace.id, name: workspace.name, path: path)
        }
    }

    private var hasAnyFolder: Bool {
        if let destination { return model?.canOpenDraft(at: destination) == true }
        return !recents.isEmpty || !workspaces.isEmpty
    }

    private var draftHelp: String {
        guard let destination else { return Strings.automationDraftHelp }
        return model?.folderGate(for: destination.service, directory: destination.directory)?.authoringMessage
            ?? (model?.draftCommandAvailable(at: destination) == false
                ? Strings.automationCommandUnavailable : Strings.automationDraftHelp)
    }

    private func abbreviated(_ path: String) -> String {
        AutomationFolderText.abbreviated(path)
    }

    private func open(_ path: String) {
        appModel.automationDraftProblem = nil
        Task { await appModel.openAutomationDraft(in: path) }
    }

    private func open(_ destination: AutomationDraftDestination) {
        appModel.automationDraftProblem = nil
        Task {
            await appModel.openAutomationDraft(
                in: destination.directory, service: destination.service)
        }
    }
}
#endif
