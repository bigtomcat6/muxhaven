#if os(macOS)
import MuxHavenCore
import SwiftUI

/// Read-only details behind the toolbar status button (UI icon spec §6.4).
struct SessionStatusPopover: View {
    let model: AppModel
    let session: TerminalSession

    var body: some View {
        Form {
            if let spec = StatusIndicatorSpec.make(label: session.presentedStatusLabel, process: session.process) {
                LabeledContent(Strings.status) {
                    StatusIndicator(spec: spec, showsElapsed: true, showsText: true)
                }
            }
            LabeledContent(Strings.harness) {
                HStack(spacing: 4) {
                    HarnessMark(kind: session.currentHarness)
                    Text(session.currentHarness.displayName)
                }
            }
            if let terminalInfo = model.terminalRuntimeInfo[session.id] {
                LabeledContent(Strings.hostBuildKey) {
                    Text(terminalInfo.buildIdentity?.hostBuild?.key.rawValue
                         ?? Strings.unknownBuild)
                        .font(.caption.monospaced()).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                }
                LabeledContent(Strings.hostCapabilities,
                               value: Strings.capabilitySummary(terminalInfo))
            } else if !model.isDemo {
                LabeledContent(Strings.hostRunningIdentity, value: Strings.hostRuntimeUnavailable)
            }
            LabeledContent(Strings.observedCapabilities) {
                Text(Strings.capabilitySummary(session.activity?.capabilities ?? []))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let limitation = model.sessionHostStatusLimitation(session) {
                Text(limitation).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.isDemo, let limitation = Strings.correlationLimitation(
                harness: session.activity?.harness, capabilities: session.activity?.capabilities ?? []) {
                LabeledContent(Strings.statusCorrelation) {
                    Text(limitation).fixedSize(horizontal: false, vertical: true)
                }
            }
            if session.openCodeConfiguration != nil || session.currentHarness == .opencode || session.harness == .opencode {
                LabeledContent(Strings.configuration) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.openCodeConfiguration?.name ?? Strings.openCodeDefault)
                        if let path = session.openCodeConfiguration?.path {
                            Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                .lineLimit(2).truncationMode(.middle)
                        }
                    }
                }
                .accessibilityIdentifier("opencode-session-configuration")
            }
            LabeledContent(Strings.directory) {
                Text(session.workingDirectory).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
            }
            LabeledContent(Strings.process, value: Strings.processLabel(session.process))
            if let attention = session.openCodeAttention, !attention.targets.isEmpty {
                LabeledContent(Strings.pendingRequests, value: String(attention.targets.count))
                ForEach(model.openCodeAttentionDetails(session)) { detail in
                    LabeledContent(detail.kind) {
                        VStack(alignment: .leading) {
                            Text(detail.title).lineLimit(2).help(detail.title)
                            if detail.owner != detail.target.rootSessionID {
                                Text(Strings.openCodeChildConversation).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !attention.complete || !attention.navigationAvailable {
                    Text(Strings.openCodeRequestsUnconfirmed).font(.callout).foregroundStyle(.secondary)
                }
            }
            if let problem = model.openCodeTabsPresentationProblem, session.openCodeNativeTabs != nil {
                Text(problem).font(.callout).foregroundStyle(.secondary)
            }
            if let result = session.activity?.status.lastTurnResult {
                LabeledContent(Strings.previousTurnResult, value: Strings.turnResult(result.status))
                LabeledContent(Strings.finishedAt) {
                    Text(result.finishedAt, format: .dateTime.hour().minute().second())
                }
            }
            if let evidence = session.activity?.status.evidence {
                LabeledContent(Strings.statusSource, value: Strings.evidenceSource(evidence.source))
                if let transport = evidence.transport {
                    LabeledContent(Strings.statusTransport, value: Strings.evidenceTransport(transport))
                }
                if let summary = Strings.attentionSummary(evidence) {
                    LabeledContent(Strings.permissionRequest) {
                        Text(summary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                LabeledContent(Strings.lastObservation) {
                    Text(evidence.observedAt, format: .dateTime.hour().minute().second())
                }
                if let selected = evidence.selectedSession {
                    LabeledContent(Strings.selectedConversation) {
                        Text(selected.rawValue).textSelection(.enabled).lineLimit(2)
                    }
                }
                if let root = evidence.rootSession, root != evidence.selectedSession {
                    LabeledContent(Strings.rootConversation) {
                        Text(root.rawValue).textSelection(.enabled).lineLimit(2)
                    }
                }
                LabeledContent(session.openCodeAttention == nil ? Strings.pendingRequests : Strings.openCodeSelectedRequests, value: String(evidence.pendingRequests))
                if evidence.backgroundTasks > 0 {
                    LabeledContent(Strings.activeChildSessions, value: String(evidence.backgroundTasks))
                }
                if let reason = evidence.ignoredReason {
                    Text(Strings.evidenceReason(reason)).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.columns)
        .frame(width: 400, alignment: .leading)
        .padding(14)
        .task(id: session.id) { await model.refreshRuntimeInfo(for: session.id) }
    }
}
#endif
