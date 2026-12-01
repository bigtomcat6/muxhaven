#if os(macOS)
import SwiftUI
import MuxHavenCore

/// One exact, user-reviewed terminal upgrade. The sheet never shows transfer
/// protocol, journal or service-file detail, and it never promises scrollback,
/// jobs or provider conversation restoration beyond the reviewed kind.
struct HostUpgradeReview: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let presentation = model.hostUpgradePresentation {
                content(presentation)
            } else {
                ProgressView()
                    .frame(width: 520, height: 120)
            }
        }
        .onChange(of: model.hostUpgradePresentation == nil) { _, dismissed in
            if dismissed { dismiss() }
        }
    }

    @ViewBuilder private func content(_ presentation: HostUpgradePresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch presentation {
            case .review(let review):
                reviewContent(review)
            case .unsupported(let unsupported):
                unsupportedContent(unsupported)
            }
        }
        .padding(20)
        .frame(width: 600)
        .interactiveDismissDisabled(model.hostUpgradeInProgress)
    }

    @ViewBuilder private func reviewContent(_ review: HostUpgradeReviewPresentation) -> some View {
        Text(Strings.upgradeTerminalTitle).font(.title3.weight(.semibold))
        Text(review.source.displayName).foregroundStyle(.secondary)
        LabeledContent(Strings.upgradeSource) {
            VStack(alignment: .leading, spacing: 2) {
                Text(review.plan.route.current.terminalID.rawValue.uuidString)
                    .font(.caption.monospaced()).textSelection(.enabled)
                Text(review.source.info?.buildIdentity?.hostBuild?.key.rawValue
                     ?? Strings.unknownBuild)
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            }
        }
        LabeledContent(Strings.upgradeTarget) {
            VStack(alignment: .leading, spacing: 2) {
                Text(review.plan.target.rawValue)
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                if let target = review.target {
                    Text("\(Strings.hostRuntimePhase(target.runtime.phase)) · \(Strings.runningCount(target.liveCount))")
                        .font(.caption2)
                        .foregroundStyle(target.problem == nil ? Color.secondary : Color.orange)
                }
            }
        }
        restorationRows(review.plan.context.restoration)
        Text(Strings.upgradeEndWarning(surface: review.source.session.surface))
            .font(.callout).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        Text(Strings.upgradeNoRestorePromise)
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let progress = model.hostUpgradeProgress {
            Text(progress.issue.map(Strings.hostLifecycleIssue) ?? Strings.hostUpgradePhase(progress.phase))
                .font(.callout).foregroundStyle(progress.phase == .failed ? .red : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if let problem = model.hostUpgradeProblem {
            Text(problem).font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button(cancelTitle) { cancelOrDismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(model.hostUpgradeInProgress)
            Spacer()
            if model.hostUpgradeInProgress { ProgressView().controlSize(.small) }
            if model.hostUpgradeProgress?.canRetry == true {
                Button(Strings.upgradeRetry) {
                    Task { await model.retryHostUpgrade() }
                }
                .disabled(model.hostUpgradeInProgress)
            } else if model.hostUpgradeProgress?.canResume == true {
                Button(model.hostUpgradeProgress?.canCheck == true
                       ? Strings.upgradeCheck : Strings.upgradeContinue) {
                    Task { await model.retryHostUpgrade() }
                }
                .disabled(model.hostUpgradeInProgress)
            }
            Button(Strings.upgradeConfirm, role: .destructive) {
                Task { await model.confirmHostUpgrade(review.plan) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(model.hostUpgradeInProgress
                      || model.hostUpgradeProgress?.canRetry == true
                      || model.hostUpgradeProgress != nil)
        }
    }

    @ViewBuilder private func unsupportedContent(_ unsupported: HostUpgradeUnsupportedPresentation) -> some View {
        Text(Strings.upgradeUnavailableTitle).font(.title3.weight(.semibold))
        Text(unsupported.source.displayName).foregroundStyle(.secondary)
        Text(unsupported.reason.message)
            .fixedSize(horizontal: false, vertical: true)
        if !unsupported.alternatives.isEmpty {
            Text(Strings.upgradeChooseAlternative).font(.headline)
            ForEach(unsupported.alternatives.indices, id: \.self) { index in
                let restoration = unsupported.alternatives[index]
                Button {
                    Task {
                        await model.reviewHostUpgrade(unsupported.source.session,
                                                      restoration: restoration)
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(Strings.hostRestorationKind(restoration))
                        Text(Strings.hostRestorationDirectory(restoration))
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle)
                    }
                }
            }
        }
        HStack {
            Spacer()
            Button(Strings.dismiss) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private var cancelTitle: String {
        if model.hostUpgradeProgress == nil || model.hostUpgradeProgress?.canCancel == true {
            return Strings.upgradeCancelBeforeEnd
        }
        return Strings.dismiss
    }

    private func cancelOrDismiss() {
        if model.hostUpgradeProgress == nil || model.hostUpgradeProgress?.canCancel == true {
            Task {
                await model.cancelHostUpgrade()
                if model.hostUpgradePresentation == nil { dismiss() }
            }
        } else {
            dismiss()
        }
    }

    @ViewBuilder private func restorationRows(_ restoration: HostRestoration) -> some View {
        LabeledContent(Strings.upgradeRestoration,
                       value: Strings.hostRestorationKind(restoration))
        LabeledContent(Strings.directory,
                       value: Strings.hostRestorationDirectory(restoration))
        switch restoration {
        case .shell:
            EmptyView()
        case .openCode(let resume):
            LabeledContent(Strings.conversationID,
                           value: resume.sessionID.rawValue)
            configurationRows(resume.configuration)
            storageRows(resume.launch)
        case .openCodeConversation(let conversation):
            Text(Strings.nativeConversationRestorationHelp)
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent(Strings.selectedConversation,
                           value: Strings.hostRestorationSelected(conversation))
            DisclosureGroup(Strings.savedConversationTabs) {
                ForEach(conversation.tabs, id: \.self) { tab in
                    Text(tab.rawValue).textSelection(.enabled)
                }
            }
            .font(.caption)
            configurationRows(conversation.configuration)
            storageRows(conversation.launch)
        case .freshHarness(let harness, _, let configuration):
            LabeledContent(Strings.harness, value: harness.displayName)
            configurationRows(configuration)
        case .claudeCode(let session, _):
            LabeledContent(Strings.harness, value: HarnessKind.claudeCode.displayName)
            LabeledContent(Strings.conversationID, value: session.sessionID.rawValue)
            Text(Strings.claudeCodeRestoreHelp)
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func configurationRows(_ configuration: OpenCodeConfigurationReference?) -> some View {
        if let configuration {
            LabeledContent(Strings.configuration, value: configuration.name)
            Text(configuration.path).font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
        }
    }

    private func storageRows(_ launch: OpenCodeLaunchContext) -> some View {
        DisclosureGroup(Strings.storageContext) {
            LabeledContent("HOME", value: launch.home)
            if let dataHome = launch.dataHome {
                LabeledContent("XDG_DATA_HOME", value: dataHome)
            }
            if let configHome = launch.configHome {
                LabeledContent("XDG_CONFIG_HOME", value: configHome)
            }
            if let stateHome = launch.stateHome {
                LabeledContent("XDG_STATE_HOME", value: stateHome)
            }
            if let database = launch.databaseOverride {
                LabeledContent("OPENCODE_DB", value: database)
            }
        }
        .font(.caption)
    }
}
#endif
