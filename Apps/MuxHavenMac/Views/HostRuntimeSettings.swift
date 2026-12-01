#if os(macOS)
import SwiftUI
import MuxHavenCore

/// Settings section for independent Host selection and reviewed maintenance.
/// Desktop provenance, the executing Host, its build key and capabilities are
/// deliberately separate rows; an unchanged Host key never becomes an update
/// prompt merely because the desktop build changed.
struct HostRuntimeSettings: View {
    @Bindable var model: AppModel
    @State private var clearingRetiredSessions = false

    var body: some View {
        Section {
            LabeledContent(Strings.applicationBuild,
                           value: Strings.runtimeBuild(model.applicationBuildIdentity))
            LabeledContent(Strings.hostRunningIdentity) {
                Text(model.hostExecutionDistributionBuild(
                    for: model.hostRuntimeInfo?.buildIdentity))
            }
            LabeledContent(Strings.hostBuildKey) {
                Text(model.hostRuntimeInfo?.buildIdentity?.hostBuild?.key.rawValue
                     ?? Strings.unknownBuild)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            LabeledContent(Strings.hostCapabilities) {
                Text(Strings.capabilitySummary(model.hostRuntimeInfo))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.hostStatusCompatibility == .unknown {
                Text(Strings.unknownHostStatusSupport)
                    .font(.callout).foregroundStyle(.secondary)
            } else if model.hostStatusCompatibility == .older {
                Text(Strings.olderHostStatusSupport)
                    .font(.callout).foregroundStyle(.orange)
            }
            if let connectionProblem = model.connectionProblem {
                Text(connectionProblem)
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(Strings.backgroundService)
        } footer: {
            Text(Strings.hostUpdateHelp)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Section {
            if let selected = model.hostRuntimeSettings.selected {
                LabeledContent(Strings.selectedHostForNewTerminals) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selected.runtime.key.rawValue)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle)
                        Text(model.hostDistributionBuild(for: selected))
                            .font(.caption).foregroundStyle(.secondary)
                        Text("\(Strings.hostRuntimePhase(selected.runtime.phase)) · \(Strings.runningCount(selected.liveCount))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                LabeledContent(Strings.selectedHostForNewTerminals,
                               value: Strings.hostRuntimeUnavailable)
            }
            if let problem = model.hostRuntimeSettings.newWorkProblem {
                Text(problem).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Strings.hostCandidateApproval)
                    .font(.caption).foregroundStyle(.secondary)
                Button(Strings.hostUseSelectedForNewWork) {
                    Task { await model.acceptSelectedHostForNewWork() }
                }
                .disabled(model.hostLifecycle == nil)
            }
            adoptionRow
            ForEach(model.hostRuntimeSettings.candidates, id: \.runtime.key) { summary in
                runtimeRow(summary)
            }
            if !model.hostRuntimeSettings.candidates.isEmpty {
                Button(Strings.hostUseCandidateForNewWork) {
                    Task { await model.activateCurrentHostCandidate() }
                }
                .disabled(model.hostLifecycle == nil)
            }
            ForEach(model.hostRuntimeSettings.draining, id: \.runtime.key) { summary in
                runtimeRow(summary)
            }
            ForEach(model.hostRuntimeSettings.retiring, id: \.runtime.key) { summary in
                runtimeRow(summary)
            }
            ForEach(model.hostRuntimeSettings.retired, id: \.runtime.key) { summary in
                runtimeRow(summary)
            }
            if !model.hostRuntimeSettings.retired.isEmpty || !model.preferences.hiddenRetiredHostIDs.isEmpty {
                Button(Strings.hostClearRetiredSessions) {
                    clearingRetiredSessions = true
                    Task {
                        defer { clearingRetiredSessions = false }
                        await model.hideRetiredEndedSessions()
                    }
                }
                .disabled(clearingRetiredSessions || !model.canClearRetiredSessions)
                if !model.preferences.hiddenRetiredHostIDs.isEmpty {
                    Button(Strings.hostRestoreRetiredSessions) { model.restoreHiddenRetiredSessions() }
                        .disabled(clearingRetiredSessions)
                }
                Text(Strings.hostClearRetiredSessionsHelp)
                    .font(.caption).foregroundStyle(.secondary)
                if let problem = model.hiddenRetiredSessionProblem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }
            }
        } header: {
            Text(Strings.hostRuntimes)
        }

        Section {
            DisclosureGroup {
                if let result = model.hostRuntimeSettings.update {
                    LabeledContent(Strings.hostMaintenanceTargetActivated,
                                   value: result.targetActivated ? Strings.hostRuntimeHealthy
                                       : Strings.hostRuntimeUnavailable)
                    LabeledContent(Strings.hostMaintenanceEnded,
                                   value: Strings.endedCount(result.ended.count))
                    if !result.retired.isEmpty {
                        Text(Strings.hostMaintenanceRetired + " " +
                             result.retired.map(\.rawValue).joined(separator: Strings.listSeparator))
                            .font(.caption).textSelection(.enabled)
                    }
                    if !result.unresolved.isEmpty {
                        Text(Strings.hostMaintenanceUnresolved)
                            .font(.callout).foregroundStyle(.orange)
                        ForEach(result.unresolved.indices, id: \.self) { index in
                            Text(Strings.hostLifecycleIssue(result.unresolved[index].issue))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let report = model.hostReconciliationReport {
                    LabeledContent(Strings.lastHostCheck) {
                        Text(model.hostRuntimeSettings.lastCheckHealthy ? Strings.hostRuntimeHealthy
                             : Strings.hostRuntimeUnavailable)
                    }
                    if !report.retirements.isEmpty {
                        Text(Strings.hostMaintenanceDeferred)
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(model.hostRuntimeSettings.deferredRetirements.indices,
                                id: \.self) { index in
                            let deferred = model.hostRuntimeSettings.deferredRetirements[index]
                            Text(deferred.0.rawValue + " · " + Strings.hostLifecycleIssue(deferred.1))
                                .font(.caption2).textSelection(.enabled)
                        }
                    }
                    ForEach(report.issues.indices, id: \.self) { index in
                        Text(Strings.hostLifecycleIssue(report.issues[index]))
                            .font(.caption).foregroundStyle(.orange)
                    }
                    ForEach(report.ownerIssues.keys.sorted { $0.uuidString < $1.uuidString },
                            id: \.self) { owner in
                        if let issue = report.ownerIssues[owner] {
                            Text(owner.uuidString + " · " + Strings.hostLifecycleIssue(issue))
                                .font(.caption2).foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }
                    }
                    if !model.hostRetainedUpgrades.isEmpty {
                        Divider()
                        Text(Strings.hostRetainedUpgrades)
                            .font(.caption).foregroundStyle(.secondary)
                        Text(Strings.hostRetainedUpgradesHelp)
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(model.hostRetainedUpgrades) { retained in
                            retainedUpgradeRow(retained)
                        }
                    }
                    if let problem = model.hostRetainedUpgradeProblem {
                        Text(problem).font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } label: {
                Text(Strings.hostDiagnostics)
            }
            .task { await model.refreshHostUpgradeDiagnostics() }
        }
    }

    /// One durable retained reservation. Only a `.prepared` row exposes the
    /// existing pre-effect release; later or uncertain phases remain visible and
    /// fenced, with no replay or broader cancellation control.
    private func retainedUpgradeRow(_ retained: HostRetainedUpgrade) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(model.sessions.first { $0.recordID == retained.recordID }
                .map { model.displayName($0) }
                ?? retained.terminalID.rawValue.uuidString)
                .font(.callout)
            Text(Strings.hostUpgradePhase(retained.phase))
                .font(.caption).foregroundStyle(.secondary)
            if let issue = retained.issue {
                Text(Strings.hostLifecycleIssue(issue))
                    .font(.caption).foregroundStyle(.orange)
            }
            Text(retained.operationID.uuidString)
                .font(.caption2.monospaced())
                .textSelection(.enabled)
            if retained.canRelease {
                Button(Strings.hostRetainedUpgradeRelease) {
                    Task { await model.releaseRetainedHostUpgrade(retained.operationID) }
                }
                .disabled(model.hostRetainedUpgradeReleaseInProgress)
                Text(Strings.hostRetainedUpgradeReleaseHelp)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var adoptionRow: some View {
        switch model.hostRuntimeSettings.adoption {
        case .unavailable:
            EmptyView()
        case .legacyWaiting(let namespace, let socket, let catalogue):
            VStack(alignment: .leading, spacing: 2) {
                Text(Strings.hostAdoptionWaiting)
                Text(namespace).font(.caption).foregroundStyle(.secondary)
                Text(socket.path).font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Text(catalogue.path).font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Button(Strings.hostAdoptLegacyHost) {
                    Task { await model.adoptLegacyHost() }
                }
                .disabled(model.hostLifecycle == nil || model.hostAdoptionInProgress)
                Text(Strings.hostAdoptLegacyHostHelp)
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .pending:
            if model.hostAdoptionInProgress {
                ProgressView(Strings.hostAdoptionPending)
            } else {
                Button(Strings.hostContinueLegacyAdoption) {
                    Task { await model.adoptLegacyHost() }
                }
                .disabled(model.hostLifecycle == nil)
                Text(Strings.hostContinueLegacyAdoptionHelp)
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .adopted:
            Text(Strings.hostAdoptionAdopted).foregroundStyle(.secondary)
        case .blocked(let issue):
            Text(Strings.hostAdoptionBlocked).foregroundStyle(.orange)
            Text(Strings.hostLifecycleIssue(issue))
                .font(.caption).foregroundStyle(.secondary)
        }
        if let problem = model.hostAdoptionProblem {
            Text(problem).font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func runtimeRow(_ summary: HostRuntimeSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(summary.runtime.key.rawValue)
                .font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
            Text(model.hostDistributionBuild(for: summary))
                .font(.caption).foregroundStyle(.secondary)
            Text("\(Strings.hostRuntimePhase(summary.runtime.phase)) · \(Strings.runningCount(summary.liveCount))")
                .font(.caption).foregroundStyle(.secondary)
            if let problem = summary.problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if summary.info != nil, summary.runtime.phase != .retired {
                Text(Strings.hostRuntimeHealthy)
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(Strings.hostRuntimeUnavailable)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(Strings.capabilitySummary(summary.info))
                .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

#endif
