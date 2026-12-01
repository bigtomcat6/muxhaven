#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI

/// One conversation surface: model/attachment ownership, the always-visible selected-
/// conversation Refresh control, recovery banners, and the native timeline. The composer
/// and keys remain Task 15.
struct ConversationPage: View {
    @Bindable var model: AppModel
    let terminalID: TerminalSessionID
    @State private var conversation: ConversationModel?
    @State private var detachTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            header
            banners
            content
        }
        .background(Color(nsColor: NightSlate.page))
        .task(id: terminalID) {
            let value = model.conversationModel(for: terminalID)
            conversation = value
            await detachTask?.value
            await value.attach()
        }
        .onDisappear {
            let value = conversation
            detachTask = Task { await value?.detach() }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let conversation, conversation.canGoBack {
                Button {
                    Task { await conversation.goBack() }
                } label: {
                    Label(Strings.openCodeConversationBack, systemImage: "chevron.backward")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            Spacer(minLength: 8)
            Button {
                Task { await conversation?.refresh() }
            } label: {
                Label(Strings.openCodeRefresh, systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(conversation?.canRefresh != true)
            .help(Strings.openCodeRefreshUnavailable)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var banners: some View {
        if let error = conversation?.actionError {
            NoticeBar(.warning, symbol: "exclamationmark.triangle", text: error)
        }
        if let state = conversation?.state {
            if state.gap {
                recoveryBar(Strings.openCodeConversationGap, symbol: "bolt.horizontal.circle")
            }
            ForEach(Array(state.syncReasons.enumerated()), id: \.offset) { _, reason in
                recoveryBar(syncText(reason), symbol: "arrow.clockwise.circle")
            }
        }
    }

    private func recoveryBar(_ text: String, symbol: String) -> some View {
        NoticeBar(
            .warning, symbol: symbol, text: text,
            actionTitle: conversation?.canRefresh == true ? Strings.openCodeRefresh : nil,
            action: conversation?.canRefresh == true ? {
                Task { await conversation?.refresh() }
            } : nil
        )
    }

    @ViewBuilder
    private var content: some View {
        if let conversation, let state = conversation.state {
            let rows = ConversationRows.make(state)
            VStack(spacing: 0) {
                if rows.isEmpty {
                    VStack(spacing: 10) {
                        if state.sessionID == nil, !state.bottom.location.isEmpty {
                            Text(state.bottom.location)
                                .font(.system(.title3, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        if state.sessionID == nil {
                            let configuration = [
                                state.bottom.agent, state.bottom.provider, state.bottom.model
                            ].filter { !$0.isEmpty }
                            if !configuration.isEmpty {
                                Text(configuration.joined(separator: " · "))
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Image(systemName: "text.bubble")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text(ConversationPageText.empty)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ConversationTimelineHost(
                        conversation: conversation,
                        state: state,
                        rows: rows,
                        detailRevision: conversation.toolDetailCacheBytes,
                        onSwitchToTUI: {
                            Task {
                                await model.switchSurface(
                                    terminalID, to: .tui, draft: conversation.draft
                                )
                            }
                        }
                    )
                    .frame(maxWidth: 800)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ConversationBottomArea(appModel: model, conversation: conversation)
            }
        } else if conversation?.actionError == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func syncText(_ reason: OpenCodeConversationSyncReason) -> String {
        switch reason {
        case .recovering: Strings.openCodeConversationRecovering
        case .readFailed: Strings.openCodeConversationReadFailed
        case .locallyOmitted: Strings.openCodeConversationOmitted
        case .ephemeralTextUnavailable: Strings.openCodeConversationEphemeral
        }
    }
}

private struct ConversationTimelineHost: NSViewRepresentable {
    let conversation: ConversationModel
    let state: OpenCodeConversationState
    let rows: [ConversationRow]
    let detailRevision: Int
    let onSwitchToTUI: () -> Void

    func makeNSView(context: Context) -> ConversationTimelineView {
        let view = ConversationTimelineView()
        configure(view)
        view.apply(
            rows: rows, state: state,
            expandedGroups: expandedGroups, expandedTools: expandedTools,
            detailRevision: detailRevision
        )
        return view
    }

    func updateNSView(_ view: ConversationTimelineView, context: Context) {
        configure(view)
        view.apply(
            rows: rows, state: state,
            expandedGroups: expandedGroups, expandedTools: expandedTools,
            detailRevision: detailRevision
        )
    }

    private var expandedGroups: Set<String> {
        Set(rows.compactMap { row -> String? in
            guard case .group(let group) = row,
                  conversation.isGroupExpanded(group.id) else { return nil }
            return group.id
        })
    }

    private var expandedTools: Set<String> {
        Set(rows.compactMap { row -> String? in
            guard case .entry(let entry) = row,
                  case .tool = entry.kind,
                  conversation.isToolExpanded(entry.id) else { return nil }
            return entry.id
        })
    }

    private func configure(_ view: ConversationTimelineView) {
        view.detailProvider = { [weak conversation] request in
            conversation?.toolDetail(for: request)
        }
        view.onToggleGroup = { [weak conversation] id in
            conversation?.toggleGroup(id)
        }
        view.onToggleTool = { [weak conversation] id in
            conversation?.toggleTool(id)
        }
        view.onVisibleDetailRequestsChanged = { [weak conversation] requests in
            conversation?.updateToolDetailViewport(requests)
        }
        view.onLoadOlder = { [weak view, weak conversation] in
            guard let view, let conversation else { return false }
            view.captureAnchor(rowID: view.captureFirstVisibleAnchor() ?? "")
            return await conversation.loadOlder()
        }
        view.onCopyReply = { [weak conversation] footer in
            _ = conversation?.copyReply(using: footer)
        }
        view.onForkReply = { [weak conversation] footer in
            Task { await conversation?.fork(before: footer.nextMessageID) }
        }
        view.onShowSession = { [weak conversation] session in
            Task { await conversation?.showSession(session) }
        }
        view.onSwitchToTUI = onSwitchToTUI
        view.onRevert = { [weak conversation] rowID in
            Task { await conversation?.revert(rowID: rowID) }
        }
    }
}

private extension ConversationModel {
    func revert(rowID: String) async {
        guard let entry = state?.entries.first(where: { $0.id == rowID }) else { return }
        await perform(.revert(messageID: entry.messageID))
    }
}
#endif
