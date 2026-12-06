#if os(macOS)
import MuxHavenCore
import SwiftUI

/// Floating children of one agent main, shown over its terminal. Rows carry the
/// Host-reported name, localized status and latest update; an approval is visibly
/// highlighted. Nothing here starts, ends or takes over a process.
struct AgentFamilyFloatingPanel: View {
    @Bindable var model: AppModel
    let main: TerminalSession

    private var children: [AgentChildStatus] { model.agentChildren(of: main) }

    var body: some View {
        if !children.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "person.2.fill")
                        .foregroundStyle(.secondary)
                    Text(Strings.agentChildren)
                        .font(.caption.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(verbatim: "\(children.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(children, id: \.childID) { child in
                            AgentChildRow(model: model, child: child)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
            .padding(10)
            .frame(width: 300)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.quaternary, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .accessibilityIdentifier("agent-family-panel")
        }
    }
}

/// One floating row. A click opens the child's existing terminal; an approval
/// request opens the exact pending request when the Host identified it.
private struct AgentChildRow: View {
    @Bindable var model: AppModel
    let child: AgentChildStatus

    private var name: String { model.agentChildName(child) }

    private var update: String? {
        guard let value = child.latestUpdate else { return nil }
        let text = AttentionText.sanitize(value)
        return text.isEmpty ? nil : text
    }

    private var needsApproval: Bool { child.pendingApprovalID != nil }

    private var approvalHelp: String? {
        guard needsApproval else { return nil }
        let descriptions = child.pendingRequestDescriptions.compactMap { description -> String? in
            let text = AttentionText.sanitize(description)
            return text.isEmpty ? nil : text
        }
        return descriptions.isEmpty ? Strings.agentNoticeTitle(.approvalRequired)
            : descriptions.joined(separator: "\n")
    }

    var body: some View {
        Button {
            model.openAgentChild(child)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                StatusIndicator(spec: .agent(child.activity))
                    .frame(width: 14, height: 14)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(name)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if child.isUserControlled {
                            Image(systemName: "person.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(Strings.returnToMain)
                        }
                    }
                    .font(.callout)
                    HStack(spacing: 4) {
                        Text(Strings.agentStatus(child.activity))
                        if let update {
                            Text(verbatim: "·")
                            Text(update)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if needsApproval {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(Strings.agentNoticeTitle(.approvalRequired))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 7)
                    .fill(needsApproval ? AnyShapeStyle(Color.orange.opacity(0.14)) : AnyShapeStyle(.clear))
            }
        }
        .buttonStyle(.plain)
        .help(approvalHelp ?? update ?? name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
    }

    private var accessibilityLabel: String {
        var parts = [name, Strings.agentStatus(child.activity)]
        if let update { parts.append(update) }
        if needsApproval { parts.append(Strings.agentNoticeTitle(.approvalRequired)) }
        return parts.joined(separator: ", ")
    }
}

/// One indented child below its main in the sidebar. The ordinary row list skips
/// the same terminal, so a child never appears twice or in an unrelated group.
struct AgentChildSidebarRow: View {
    @Bindable var model: AppModel
    let child: AgentChildStatus

    private var name: String { model.agentChildName(child) }

    private var update: String? {
        guard let value = child.latestUpdate else { return nil }
        let text = AttentionText.sanitize(value)
        return text.isEmpty ? nil : text
    }

    private var needsApproval: Bool { child.pendingApprovalID != nil }

    var body: some View {
        Button {
            model.openAgentChild(child)
        } label: {
            HStack(spacing: 6) {
                StatusIndicator(spec: .agent(child.activity))
                    .frame(width: 14, height: 14)
                Text(name)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(Strings.agentStatus(child.activity))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if needsApproval {
                    Image(systemName: "hand.raised.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(update ?? name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        var parts = [name, Strings.agentStatus(child.activity)]
        if let update { parts.append(update) }
        if needsApproval { parts.append(Strings.agentNoticeTitle(.approvalRequired)) }
        return parts.joined(separator: ", ")
    }
}
#endif