#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI

struct OpenCodeTabStripLayout {
    enum Direction { case left, right }
    struct Partition { var visible: [HarnessSessionID]; var overflow: [HarnessSessionID] }
    static func move(_ id: HarnessSessionID, toward direction: Direction, tabs: [OpenCodeNativeTab]) -> OpenCodeTabOperation? {
        guard let index = tabs.firstIndex(where: { $0.sessionID == id }) else { return nil }
        switch direction {
        case .left:
            guard index > 0 else { return nil }
            return .move(sessionID: id, before: tabs[index - 1].sessionID)
        case .right:
            guard index + 1 < tabs.count else { return nil }
            return .move(sessionID: id, before: index + 2 < tabs.count ? tabs[index + 2].sessionID : nil)
        }
    }
    static func partition(tabs: [OpenCodeNativeTab], selectedID: HarnessSessionID?, availableWidth: CGFloat) -> Partition {
        let ids = tabs.map(\.sessionID)
        let count = max(1, Int(max(0, availableWidth - 72) / 150))
        var visible = Array(ids.prefix(count))
        if let selectedID, ids.contains(selectedID), !visible.contains(selectedID) {
            if !visible.isEmpty { visible.removeLast() }; visible.append(selectedID)
        }
        let chosen = Set(visible)
        return .init(visible: ids.filter { chosen.contains($0) }, overflow: ids.filter { !chosen.contains($0) })
    }
}

private struct OpenCodeTabDrag: Codable {
    let terminal: UUID
    let bridge: UUID
    let root: String
}

/// A native toolbar item; terminal attachment identity never depends on the active root.
struct OpenCodeNativeTabStrip: View {
    let model: AppModel
    let terminalID: TerminalSessionID
    let state: OpenCodeNativeTabsState
    @State private var availableWidth: CGFloat = 260

    static func title(for tab: OpenCodeNativeTab) -> String {
        let title = OpenCodeTabTitle.sanitize(tab.title)
        return title.isEmpty ? Strings.openCodeUntitled : title
    }
    private var selectedID: HarnessSessionID? { state.snapshot.tabs.first(where: \.active)?.sessionID }
    private var partition: OpenCodeTabStripLayout.Partition {
        OpenCodeTabStripLayout.partition(tabs: state.snapshot.tabs, selectedID: selectedID, availableWidth: availableWidth)
    }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(state.snapshot.tabs.filter { partition.visible.contains($0.sessionID) }, id: \.sessionID) { tab in
                tabButton(tab)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .draggable(dragValue(tab.sessionID))
                    .dropDestination(for: String.self) { values, _ in accept(values, before: tab.sessionID) }
            }
            Button { model.performOpenCodeTabOperation(terminalID, operation: .new) } label: {
                Image(systemName: "plus").frame(width: 24, height: 26)
            }
            .help(Strings.openCodeNewTab).accessibilityLabel(Strings.openCodeNewTab)
            .disabled(!state.snapshot.canCreate)
            .accessibilityIdentifier("opencode-tab-new")
            Menu {
                ForEach(state.snapshot.tabs.filter { partition.overflow.contains($0.sessionID) }, id: \.sessionID) { tab in
                    Button { model.performOpenCodeTabOperation(terminalID, operation: .select(tab.sessionID)) } label: {
                        Label(Self.title(for: tab), systemImage: tab.active ? "checkmark" : (tab.attention ? "hand.raised.fill" : "square"))
                    }
                }
                if !partition.overflow.isEmpty { Divider() }
                if let selectedID { moveActions(selectedID) }
                Button(Strings.openCodeReopenTab) { model.performOpenCodeTabOperation(terminalID, operation: .reopen) }
                    .disabled(!state.snapshot.canReopen)
            } label: { Image(systemName: "chevron.down").frame(width: 24, height: 26) }
            .menuIndicator(.hidden).help(Strings.openCodeTabMenu).accessibilityLabel(Strings.openCodeTabMenu)
            .dropDestination(for: String.self) { values, _ in accept(values, before: nil) }
            .accessibilityIdentifier("opencode-tab-overflow")
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .background(OpenCodeTabMount { ready in
            model.reportOpenCodeTabsRendered(terminalID, bridgeID: state.bridgeID,
                layoutGeneration: state.snapshot.layoutGeneration, reportSequence: state.reportSequence, ready: ready)
        })
        .onDisappear {
            model.reportOpenCodeTabsRendered(terminalID, bridgeID: state.bridgeID,
                layoutGeneration: state.snapshot.layoutGeneration, reportSequence: state.reportSequence, ready: false)
        }
        .accessibilityIdentifier("opencode-native-tabs")
    }
    private func tabButton(_ tab: OpenCodeNativeTab) -> some View {
        HStack(spacing: 4) {
            Button { model.performOpenCodeTabOperation(terminalID, operation: .select(tab.sessionID)) } label: {
                HStack(spacing: 5) {
                    if tab.attention { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
                    else if tab.busy { ProgressView().controlSize(.mini) }
                    else if tab.unread != nil { Circle().fill(tab.unread == .error ? Color.red : Color.accentColor).frame(width: 5, height: 5) }
                    Text(Self.title(for: tab)).lineLimit(1).truncationMode(.tail)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .help(Self.title(for: tab)).accessibilityLabel(Self.title(for: tab))
            .accessibilityValue(tab.attention ? Strings.waitingForYou : tab.busy ? Strings.working : tab.unread == .error ? Strings.failed : tab.unread == .activity ? Strings.needsAttention : "")
            .accessibilityAddTraits(tab.active ? .isSelected : [])
            Button { model.performOpenCodeTabOperation(terminalID, operation: .close(tab.sessionID)) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 18, height: 22)
            }
            .help(Strings.openCodeCloseTab).accessibilityLabel(Strings.openCodeCloseTab + " · " + Self.title(for: tab))
        }
        .font(.system(size: 12))
        .padding(.leading, 9).padding(.trailing, 3).padding(.vertical, 2)
        .background(tab.active ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .contextMenu {
            Button(Strings.openCodeCloseTab) { model.performOpenCodeTabOperation(terminalID, operation: .close(tab.sessionID)) }
            Divider()
            moveActions(tab.sessionID)
            }
    }
    @ViewBuilder private func moveActions(_ id: HarnessSessionID) -> some View {
        Button(Strings.openCodeMoveTabLeft) { requestMove(id, toward: .left) }
            .disabled(OpenCodeTabStripLayout.move(id, toward: .left, tabs: state.snapshot.tabs) == nil)
        Button(Strings.openCodeMoveTabRight) { requestMove(id, toward: .right) }
            .disabled(OpenCodeTabStripLayout.move(id, toward: .right, tabs: state.snapshot.tabs) == nil)
    }
    private func requestMove(_ id: HarnessSessionID, toward direction: OpenCodeTabStripLayout.Direction) {
        guard let current = model.session(terminalID)?.openCodeNativeTabs, current.bridgeID == state.bridgeID,
              let operation = OpenCodeTabStripLayout.move(id, toward: direction, tabs: current.snapshot.tabs) else { return }
        model.performOpenCodeTabOperation(terminalID, operation: operation)
    }
    private func dragValue(_ id: HarnessSessionID) -> String {
        guard let bytes = try? JSONEncoder().encode(OpenCodeTabDrag(terminal: terminalID.rawValue, bridge: state.bridgeID, root: id.rawValue)) else { return "" }
        return String(decoding: bytes, as: UTF8.self)
    }
    private func accept(_ values: [String], before: HarnessSessionID?) -> Bool {
        guard values.count == 1, values[0].utf8.count < 1024,
              let drag = try? JSONDecoder().decode(OpenCodeTabDrag.self, from: Data(values[0].utf8)),
              drag.terminal == terminalID.rawValue, let current = model.openCodeTabStripState(terminalID), current.bridgeID == drag.bridge,
              current.snapshot.tabs.contains(where: { $0.sessionID.rawValue == drag.root }),
              before.map({ anchor in current.snapshot.tabs.contains { $0.sessionID == anchor } }) ?? true,
              before?.rawValue != drag.root else { return false }
        model.performOpenCodeTabOperation(terminalID, operation: .move(sessionID: .init(drag.root), before: before)); return true
    }
}

/// AppKit supplies actual toolbar visibility (including native overflow/clipping), which
/// SwiftUI onAppear alone cannot establish. Geometry/window events trigger checks; no polling.
struct OpenCodeTabMount: NSViewRepresentable {
    let report: (Bool) -> Void
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.report = report; view.checkAfterLayout() }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }
    final class Probe: NSView {
        var report: (Bool) -> Void = { _ in }
        private var observers: [NSObjectProtocol] = []
        private var scheduled = false
        // Visibility observation must not intercept the toolbar's pointer/drag events.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); removeObservers()
            if let window {
                for name in [NSWindow.didResizeNotification, NSWindow.didChangeOcclusionStateNotification,
                             NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                    observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.checkAfterLayout() }
                    })
                }
            }
            checkAfterLayout()
        }
        override func layout() { super.layout(); checkAfterLayout() }
        override func viewDidHide() { super.viewDidHide(); checkAfterLayout() }
        override func viewDidUnhide() { super.viewDidUnhide(); checkAfterLayout() }
        func checkAfterLayout() {
            guard !scheduled else { return }; scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }; scheduled = false
                let visible = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
                report(visible && !isHiddenOrHasHiddenAncestor && bounds.width >= 120 && bounds.height >= 24
                    && visibleRect.width >= bounds.width - 1 && visibleRect.height >= bounds.height - 1)
            }
        }
        func stop() { removeObservers(); report(false); report = { _ in } }
        private func removeObservers() { for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers.removeAll() }
    }
}
#endif
