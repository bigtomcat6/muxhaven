#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI

struct SidebarView: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let rowInsets = EdgeInsets()
    private let iconColumnWidth: CGFloat = 16
    private let iconSpacing: CGFloat = 8
    /// How far a project's rows sit inside its header, leaving room for the tree line's branch
    /// (sidebar frame design §3).
    private let childIndent: CGFloat = 18

    var body: some View {
        VStack(spacing: 0) {
            DevicePicker()
                .padding(.horizontal, 8)
                .padding(.top, 4)
            automationsButton
            projects
            HostFooter(model: model)
                .padding(8)
        }
    }

    private var automationsButton: some View {
        Button { model.openAutomations() } label: {
            HStack(spacing: iconSpacing) {
                Image(systemName: "calendar.badge.clock")
                    .frame(width: iconColumnWidth)
                Text(Strings.automations)
                Spacer(minLength: 4)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .padding(.top, 2)
        .help(Strings.automationsHelp)
        .accessibilityLabel(Strings.automations)
        .accessibilityHint(Strings.automationsHelp)
        .accessibilityIdentifier("sidebar-automations")
    }

    private var projects: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Strings.projects)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 10)
            projectList
        }
        .frame(maxHeight: .infinity)
    }

    private var projectList: some View {
        List(selection: selection) {
            ForEach(model.sidebarSections, id: \.key) { section in
                Section {
                    SidebarProjectHeader(model: model, key: section.key,
                                         iconColumnWidth: iconColumnWidth, iconSpacing: iconSpacing)
                        .listRowInsets(rowInsets)
                        .sidebarSelection(false)
                    if !model.collapsedGroups.contains(section.key) {
                        let ids = section.sessions + section.ended
                        let visibleIDs = ids.filter { id in
                            guard let session = model.session(id) else { return false }
                            return !model.isPlacedAgentChild(session)
                        }
                        ForEach(visibleIDs, id: \.self) { id in
                            if let session = model.session(id) {
                                row(session)
                                    .padding(.leading, childIndent)
                                    .treeGuide(id == visibleIDs.last ? .lastBranch : .branch,
                                               iconColumnWidth: iconColumnWidth, indent: childIndent)
                                    .sessionDragSource(model: model, session: session)
                                    .sessionDropTarget(model: model, group: section.key, target: id)
                                    .opacity(model.projectDrag?.source == section.key ? 0.3 : 1)
                                    .tag(AppModel.Route.session(id))
                                    .listRowInsets(rowInsets)
                                    .sidebarSelection(model.route == .session(id))
                                ForEach(model.agentChildren(of: session), id: \.childID) { child in
                                    AgentChildSidebarRow(model: model, child: child)
                                        .padding(.leading, childIndent + 18)
                                        .listRowInsets(rowInsets)
                                        .sidebarSelection(model.agentTerminalSession(for: child).map {
                                            model.route == .session($0.id)
                                        } ?? false)
                                }
                            }
                        }
                        if ids.isEmpty {
                            Text(Strings.dragSessionsHere)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                // Where a row's icon would be, so the branch points at it.
                                .padding(.leading, childIndent)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .treeGuide(.lastBranch, iconColumnWidth: iconColumnWidth, indent: childIndent)
                                .listRowInsets(rowInsets)
                                .sessionDropTarget(model: model, group: section.key)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .contentMargins(.horizontal, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .animation(reduceMotion ? nil : .snappy(duration: 0.18, extraBounce: 0), value: model.sidebarSections.map(\.key))
        .animation(reduceMotion ? nil : .snappy(duration: 0.18, extraBounce: 0), value: model.sidebarSections.map { $0.sessions + $0.ended })
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.projectDrag?.source)
        .onDrop(of: [ProjectDragTransfer.contentType, SessionDragTransfer.contentType], delegate: ProjectOrderDrop(model: model))
        .onKeyPress(.return) {
            guard case .session(let id) = model.route else { return .ignored }
            model.openAttention(id); return .handled
        }
        .accessibilityIdentifier("sidebar-project-list")
    }

    private func row(_ session: TerminalSession) -> some View {
        let name = model.displayName(session)
        let status = StatusIndicatorSpec.sidebar(session, read: model.store.entries[session.id]?.read ?? ReadState())
        return HStack(spacing: iconSpacing) {
            HarnessMark(kind: session.currentHarness, size: iconColumnWidth)
                .opacity(session.process.isLive ? 1 : 0.5)
            Text(name)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(session.process.isLive ? .primary : .secondary)
            Spacer(minLength: 4)
            if model.store.entries[session.id]?.pinned == true {
                Image(systemName: "pin").font(.caption2).foregroundStyle(.secondary)
            }
            if let status {
                StatusIndicator(spec: status)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { model.open(session.id) }
        .accessibilityAction { model.open(session.id) }
        .contextMenu { SessionActions(model: model, session: session) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Strings.sessionRowAccessibility(
            name: name, harness: session.currentHarness.displayName,
            pinned: model.store.entries[session.id]?.pinned == true, status: status?.statusText))
    }

    var selection: Binding<AppModel.Route?> {
        Binding(get: { model.route }, set: { next in
            guard let next else { return }
            let source: SidebarSelectionSource
            switch NSApp.currentEvent?.type {
            case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp: source = .pointer
            case .keyDown: source = .keyboard
            default: source = .programmatic
            }
            model.selectSidebarRoute(next, source: source)
        })
    }

}


/// The devices whose sessions the sidebar shows (sidebar frame design §4). Unselected devices
/// show only their icon. Only this Mac exists until dual-Mac support.
private struct DevicePicker: View {
    var body: some View {
        HStack(spacing: 4) {
            DeviceItem(symbol: "laptopcomputer", name: Strings.thisMac, selected: true)
            Spacer(minLength: 0)
        }
    }
}

private struct DeviceItem: View {
    let symbol: String
    let name: String
    let selected: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            if selected { Text(name).lineLimit(1) }
        }
        .font(.callout)
        .foregroundStyle(selected ? .primary : .secondary)
        .padding(.horizontal, selected ? 10 : 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(selected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
        .help(name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The sidebar footer (sidebar frame design §3): background Host health and live terminals.
/// It opens Settings and shows the selection fill there.
private struct HostFooter: View {
    let model: AppModel

    var body: some View {
        let healthy = model.connectionProblem == nil && model.retentionWarning == nil
        let live = model.sessions.filter(\.process.isLive).count
        let limit = TerminalLimits.maxLiveTerminals
        Button {
            model.showSettings()
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(healthy ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(Strings.host)
                Text(verbatim: "\(live)/\(limit)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Image(systemName: "gearshape")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(model.route == .settings ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
            .overlay(Capsule().strokeBorder(.quaternary))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(Strings.settings)
        .accessibilityLabel(Strings.hostFooterAccessibility(healthy: healthy, live: live, limit: limit))
        .accessibilityHint(Strings.settings)
        .accessibilityIdentifier("sidebar-settings")
    }
}
#endif
