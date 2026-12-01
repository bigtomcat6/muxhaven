#if os(macOS)
import MuxHavenCore
import SwiftUI

struct HomeView: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if !model.recoveryCandidates.isEmpty {
                NoticeBar(.info, symbol: "arrow.counterclockwise",
                          text: Strings.recoveryNotice(model.recoveryCandidates.count),
                          actionTitle: Strings.review) {
                    model.recoveryTarget = model.recoveryCandidates.first
                }
            }
            if model.sections.isEmpty {
                ContentUnavailableView {
                    Label(Strings.emptyTitle, systemImage: "terminal")
                } description: {
                    Text(Strings.emptyBody)
                } actions: {
                    HStack {
                        Button(Strings.newSessionMenu) { model.showLaunchPanel() }
                            .buttonStyle(.borderedProminent)
                        Button(Strings.newShell) { Task { await model.newShell() } }
                    }
                    if model.moreHistory { loadMore }
                }
            } else {
                ScrollView {
                    HomeColumn(preferredWidth: 720) {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(model.sessionSections, id: \.key) { section in
                                GroupCard(model: model, section: section)
                            }
                            if model.moreHistory {
                                loadMore.frame(maxWidth: .infinity)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(20)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.18, extraBounce: 0), value: model.sessionSections.map { $0.sessions + $0.ended })
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: model.detailCardColor(for: .home) ?? .windowBackgroundColor))
    }

    private var loadMore: some View {
        Button(Strings.loadMoreHistory) { Task { await model.loadMoreHistory() } }
    }
}

/// Home's centered column (sidebar frame design §4): a fixed reading width like the reference's
/// content column, widening when rows need more room, never wider than the page.
struct HomeColumn: Layout {
    let preferredWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let width = columnWidth(content, available: proposal.width)
        return CGSize(width: width, height: content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }

    private func columnWidth(_ content: LayoutSubview, available: CGFloat?) -> CGFloat {
        let wanted = max(preferredWidth, content.sizeThatFits(.unspecified).width)
        return available.map { min(wanted, $0) } ?? wanted
    }
}

private struct GroupCard: View {
    @Bindable var model: AppModel
    let section: GroupSection
    @State private var hovering = false
    @FocusState private var focusedAction: GroupAction?

    private enum GroupAction: Hashable { case add, more }

    var body: some View {
        let collapsed = model.collapsedGroups.contains(section.key)
        let branches = Set((section.sessions + section.ended).compactMap(model.branch))
        let isEmpty = section.sessions.isEmpty && section.ended.isEmpty
        let isDropTarget = model.sessionDrag?.group == section.key
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: section.key.symbolName).foregroundStyle(.secondary)
                Text(model.groupTitle(section.key)).font(.headline).lineLimit(1)
                if model.isMuted(section.key) { MutedMark() }
                if branches.count == 1, let branch = branches.first {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                summary
                Group {
                    Button {
                        model.showLaunchPanel(group: section.key)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                    .focused($focusedAction, equals: .add)
                    .help(Strings.newSessionHere)
                    .accessibilityLabel(Strings.newSessionHere)
                    Menu {
                        GroupActions(model: model, key: section.key)
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .focused($focusedAction, equals: .more)
                    .help(Strings.more)
                    .accessibilityLabel(Strings.more)
                }
                .opacity(hovering || focusedAction != nil ? 1 : 0)
                Button {
                    if collapsed { model.collapsedGroups.remove(section.key) } else { model.collapsedGroups.insert(section.key) }
                } label: {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(collapsed ? Strings.expand : Strings.collapse)
            }
            .padding(.bottom, collapsed ? 0 : 8)
            .contextMenu { GroupActions(model: model, key: section.key) }

            if !collapsed, isEmpty {
                Divider()
                Text(Strings.dragSessionsHere)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            if !collapsed {
                ForEach(section.sessions, id: \.self) { id in
                    if let session = model.session(id) {
                        Divider()
                        SessionRow(model: model, session: session, group: section.key, showBranch: branches.count > 1)
                    }
                }
                if !section.ended.isEmpty {
                    Divider()
                    DisclosureGroup(Strings.endedCount(section.ended.count)) {
                        ForEach(section.ended, id: \.self) { id in
                            if let session = model.session(id) {
                                SessionRow(model: model, session: session, group: section.key, showBranch: branches.count > 1)
                            }
                        }
                    }
                    .font(.callout)
                    .padding(.top, 6)
                }
            }
        }
        .padding(14)
        .background {
            let shape = RoundedRectangle(cornerRadius: 12)
            if model.preferences.appearance == .nightSlate {
                shape.fill(Color(nsColor: NightSlate.raised))
                    .overlay(shape.strokeBorder(Color(nsColor: NightSlate.raisedBorder)))
            } else {
                shape.fill(.quinary)
            }
        }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .onHover { hovering = $0 }
        .sessionDropTarget(model: model, group: section.key)
    }

    /// Static counts of current waiting and working sessions; never animated (UI icon spec §7.2).
    @ViewBuilder private var summary: some View {
        let counts = StatusIndicatorSpec.summary(section.sessions.compactMap(model.session).map {
            StatusIndicatorSpec.make(label: $0.presentedStatusLabel, process: $0.process)
        })
        if counts.waiting > 0 {
            summaryItem(symbol: "hand.raised.fill", tint: .orange, count: counts.waiting, status: Strings.waitingForYou)
        }
        if counts.working > 0 {
            summaryItem(symbol: "progress.indicator", tint: .blue, count: counts.working, status: Strings.working)
        }
    }

    private func summaryItem(symbol: String, tint: Color, count: Int, status: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(count, format: .number).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.caption)
        .help("\(status) \(count)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(status) \(count)")
    }
}

private struct SessionRow: View {
    let model: AppModel
    let session: TerminalSession
    let group: GroupKey
    let showBranch: Bool

    var body: some View {
        let pinned = model.store.entries[session.id]?.pinned ?? false
        let name = model.displayName(session)
        let spec = StatusIndicatorSpec.make(label: session.presentedStatusLabel, process: session.process)
        let waitingText: String? = if let attention = session.openCodeAttention, !attention.targets.isEmpty {
            "\(Strings.pendingRequests): \(attention.targets.count)"
        } else { spec?.showsAttentionLine == true ? session.attentionText : nil }
        let permissionText = spec?.showsAttentionLine == true
            ? Strings.attentionSummary(session.activity?.status.evidence) : nil
        let title = waitingText == nil ? session.attentionText ?? AttentionText.sanitize(session.title) : AttentionText.sanitize(session.title)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                model.open(session.id)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        HarnessMark(kind: session.currentHarness)
                            .opacity(session.process.isLive ? 1 : 0.5)
                        Text(name).fontWeight(.medium).lineLimit(1)
                            .foregroundStyle(session.process.isLive ? .primary : .secondary)
                        if pinned {
                            Image(systemName: "pin").font(.caption2).foregroundStyle(.secondary)
                                .accessibilityLabel(Strings.pinned)
                        }
                        if title != name, !title.isEmpty {
                            Text(title).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if showBranch, let branch = model.branch(session.id) {
                            Label(branch, systemImage: "arrow.triangle.branch")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if let spec {
                            StatusIndicator(spec: spec, showsElapsed: true)
                        }
                    }
                    if let waitingText, !waitingText.isEmpty {
                        Text(waitingText)
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .padding(.leading, 24)
                    }
                    if let permissionText {
                        Text(permissionText)
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 24)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if pinned {
                PreviewLines(model: model, terminalID: session.id)
            }
        }
        .padding(.vertical, 8)
        .contextMenu { SessionActions(model: model, session: session) }
        .sessionDragSource(model: model, session: session)
        .sessionDropTarget(model: model, group: group, target: session.id)
    }
}

/// Last lines of a pinned session, read-only, refreshed about once per second while the window
/// can be seen.
private struct PreviewLines: View {
    let model: AppModel
    let terminalID: TerminalSessionID
    @Environment(\.windowIsVisible) private var windowIsVisible
    @State private var lines: [String] = []

    private struct PreviewKey: Hashable {
        let terminalID: TerminalSessionID
        let visible: Bool
    }

    var body: some View {
        Text(lines.isEmpty ? " " : lines.joined(separator: "\n"))
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .padding(.leading, 24)
            .task(id: PreviewKey(terminalID: terminalID, visible: windowIsVisible)) {
                guard windowIsVisible else { return }
                while !Task.isCancelled {
                    let fetched = (try? await model.host.preview(terminalID, lines: 3)) ?? []
                    lines = fetched.map(AttentionText.sanitize)
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}
#endif
