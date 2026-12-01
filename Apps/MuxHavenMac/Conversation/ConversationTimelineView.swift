#if os(macOS)
import AppKit
import MuxHavenCore

/// Native virtualized transcript. One column with TextKit-backed selectable cells; row
/// identity is the Core entry/group/footer ID so fragment-ended replacements reload only
/// affected rows. Block detail is requested only for the visible/nearby viewport.
@MainActor
final class ConversationTimelineView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private(set) var rows: [ConversationRow] = []
    private(set) var rowIDs: [String] = []
    private(set) var lastReloadedRowIDs: [String] = []
    private(set) var lastRestoredAnchorRowID: String?
    private(set) var pendingAnchorRowID: String?
    private(set) var isRunningRowTicking = false

    var state: OpenCodeConversationState?
    var expandedGroups: Set<String> = []
    var expandedTools: Set<String> = []
    var detailProvider: ((ConversationToolDetailRequest) -> OpenCodeToolDetail?)?
    var onToggleGroup: ((String) -> Void)?
    var onToggleTool: ((String) -> Void)?
    /// The view owns the paging request lifetime; the page supplies the actual read and
    /// reports success so the view can re-arm only after completion or failure.
    var onLoadOlder: (() async -> Bool)?
    var onVisibleDetailRequestsChanged: (([ConversationToolDetailRequest]) -> Void)?
    var onCopyReply: ((OpenCodeReplyFooter) -> Void)?
    var onForkReply: ((OpenCodeReplyFooter) -> Void)?
    var onShowSession: ((HarnessSessionID?) -> Void)?
    var onSwitchToTUI: (() -> Void)?
    var onRevert: ((String) -> Void)?
    private var lastDetailRevision = 0
    private var lastState: OpenCodeConversationState?

    private var runningTimer: Timer?
    private var lastDetailRequests: [ConversationToolDetailRequest] = []
    private var viewportRefreshScheduled = false
    private(set) var olderRequested = false
    private(set) var olderRetryBlocked = false
    private var olderTask: Task<Void, Never>?
    private var olderAttempt: UUID?
    private var wasAtBottom = false
    private let rowIdentifier = NSUserInterfaceItemIdentifier("ConversationTimelineRow")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NightSlate.page
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = NightSlate.page
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.intercellSpacing = .zero
        tableView.rowHeight = 24
        tableView.dataSource = self
        tableView.delegate = self
        tableView.autoresizingMask = [.width]
        scrollView.documentView = tableView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    func apply(
        rows newRows: [ConversationRow],
        state: OpenCodeConversationState? = nil,
        expandedGroups: Set<String> = [],
        expandedTools: Set<String> = [],
        detailRevision: Int = 0,
        now: Date = Date()
    ) {
        let oldRows = rows
        let oldExpandedGroups = self.expandedGroups
        let oldExpandedTools = self.expandedTools
        let oldDetailRevision = lastDetailRevision
        let oldState = lastState
        let oldIDs = rowIDs
        let newIDs = newRows.map(\.id)
        wasAtBottom = isAtBottom
        self.rows = newRows
        self.state = state
        self.expandedGroups = expandedGroups
        self.expandedTools = expandedTools
        self.now = now
        rowIDs = newIDs
        lastDetailRevision = detailRevision
        lastState = state

        if oldIDs == newIDs {
            var changed: [Int] = []
            for index in newRows.indices where index < oldRows.count {
                if oldRows[index] != newRows[index] { changed.append(index) }
            }
            for index in newRows.indices {
                guard case .group(let group) = newRows[index] else { continue }
                let oldValue = oldExpandedGroups.contains(group.id)
                let newValue = expandedGroups.contains(group.id)
                if oldValue != newValue, !changed.contains(index) { changed.append(index) }
            }
            for index in newRows.indices {
                guard case .entry(let entry) = newRows[index] else { continue }
                let oldValue = oldExpandedTools.contains(entry.id)
                let newValue = expandedTools.contains(entry.id)
                if oldValue != newValue, !changed.contains(index) { changed.append(index) }
            }
            if detailRevision != oldDetailRevision {
                for index in newRows.indices where rowNeedsDetailReload(newRows[index]) {
                    if !changed.contains(index) { changed.append(index) }
                }
            }
            for index in stateAffectedIndexes(
                rows: newRows, old: oldState, new: state
            ) where !changed.contains(index) {
                changed.append(index)
            }
            if !changed.isEmpty {
                tableView.reloadData(
                    forRowIndexes: IndexSet(changed),
                    columnIndexes: IndexSet(integer: 0)
                )
            }
            lastReloadedRowIDs = changed.map { newIDs[$0] }
        } else {
            tableView.reloadData()
            lastReloadedRowIDs = newIDs
        }

        if wasAtBottom { scrollToBottom() }
        if pendingAnchorRowID != nil { restoreAnchor() }
        updateRunningTimer()
        scheduleViewportRefresh()
        if oldState?.sessionID != state?.sessionID {
            resetOlderPaging()
        } else if newRows.isEmpty {
            resetOlderPaging()
        }
    }

    private var now = Date()

    func index(ofRowID id: String) -> Int? {
        rowIDs.firstIndex(of: id)
    }

    func captureAnchor(rowID: String) {
        pendingAnchorRowID = rowID
    }

    func restoreAnchor() {
        guard let id = pendingAnchorRowID, let index = index(ofRowID: id) else {
            pendingAnchorRowID = nil
            return
        }
        pendingAnchorRowID = nil
        lastRestoredAnchorRowID = id
        tableView.scrollRowToVisible(index)
    }

    func captureFirstVisibleAnchor() -> String? {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.location != NSNotFound, visible.length > 0,
              visible.location < rowIDs.count else { return nil }
        return rowIDs[visible.location]
    }

    private var isAtBottom: Bool {
        guard let document = scrollView.documentView else { return false }
        let visible = scrollView.contentView.bounds
        return visible.maxY >= document.frame.height - 4
    }

    private func scrollToBottom() {
        let count = rowIDs.count
        guard count > 0 else { return }
        tableView.scrollRowToVisible(count - 1)
    }

    private func updateRunningTimer() {
        let runningIndex = rows.firstIndex {
            if case .runningTurn = $0 { return true } else { return false }
        }
        let retryIndexes = rows.indices.filter { index in
            guard case .entry(let entry) = rows[index],
                  case .notice(let notice) = entry.kind,
                  notice.kind == .retry else { return false }
            return isRunningRowVisible(index)
        }
        let runningVisible = runningIndex.map(isRunningRowVisible) ?? false
        guard runningVisible || !retryIndexes.isEmpty else {
            runningTimer?.invalidate()
            runningTimer = nil
            isRunningRowTicking = false
            return
        }
        guard runningTimer == nil else { return }
        isRunningRowTicking = true
        runningTimer = Timer.scheduledTimer(
            timeInterval: 1, target: self,
            selector: #selector(tickRunningRow), userInfo: nil, repeats: true
        )
    }

    @objc private func tickRunningRow() {
        now = Date()
        var indexes = IndexSet()
        for index in rows.indices {
            switch rows[index] {
            case .runningTurn:
                indexes.insert(index)
            case .entry(let entry):
                if case .notice(let notice) = entry.kind, notice.kind == .retry {
                    indexes.insert(index)
                }
            default:
                break
            }
        }
        guard !indexes.isEmpty else { return }
        tableView.reloadData(
            forRowIndexes: indexes,
            columnIndexes: IndexSet(integer: 0)
        )
    }

    /// Rendering also reads message facts, options and the pending permission. Reload
    /// only rows whose stable identity depends on the changed state slice.
    private func stateAffectedIndexes(
        rows: [ConversationRow],
        old: OpenCodeConversationState?,
        new: OpenCodeConversationState?
    ) -> [Int] {
        guard old != new else { return [] }
        let oldFacts = Dictionary(uniqueKeysWithValues: (old?.messages ?? []).map { ($0.id, $0) })
        let newFacts = Dictionary(uniqueKeysWithValues: (new?.messages ?? []).map { ($0.id, $0) })
        var changedMessages: Set<String> = []
        for id in Set(oldFacts.keys).union(newFacts.keys) where oldFacts[id] != newFacts[id] {
            changedMessages.insert(id)
        }
        let optionsChanged = old?.options != new?.options
        let permissionChanged = old?.bottom.permission != new?.bottom.permission
        var indexes: [Int] = []
        for index in rows.indices {
            switch rows[index] {
            case .entry(let entry):
                let factRelated = changedMessages.contains(entry.messageID)
                if factRelated { indexes.append(index); continue }
                if permissionChanged, case .tool = entry.kind {
                    indexes.append(index)
                }
            case .group(let group):
                if group.members.contains(where: { changedMessages.contains($0.messageID) })
                    || permissionChanged {
                    indexes.append(index)
                }
            case .replyFooter(let footer, _):
                if changedMessages.contains(footer.boundaryMessageID) || optionsChanged {
                    indexes.append(index)
                }
            case .runningTurn:
                if optionsChanged { indexes.append(index) }
            case .compactionQueued:
                if new?.pendingCompactionID != old?.pendingCompactionID {
                    indexes.append(index)
                }
            }
        }
        return indexes
    }

    private func rowNeedsDetailReload(_ row: ConversationRow) -> Bool {
        switch row {
        case .entry(let entry):
            guard case .tool = entry.kind else { return false }
            return true
        case .group(let group):
            return group.members.contains {
                if case .tool = $0.kind { return true } else { return false }
            }
        default:
            return false
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            runningTimer?.invalidate()
            runningTimer = nil
            isRunningRowTicking = false
            resetOlderPaging()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func isRunningRowVisible(_ index: Int) -> Bool {
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.location != NSNotFound else { return window == nil }
        return visible.length == 0 ? window == nil
            : (visible.location..<(visible.location + visible.length)).contains(index)
    }

    @objc private func boundsChanged() {
        updateRunningTimer()
        scheduleViewportRefresh()
        if !wasAtBottom, isAtBottom { return }
        let offset = scrollView.contentView.bounds.origin.y
        if offset > 0 {
            viewportMovedAwayFromTop()
        }
        if offset <= 0 {
            requestOlderPageIfNeeded()
        }
    }

    /// Re-arms a failed older-page read only after the viewport leaves the top, so a
    /// failed request cannot retry in a tight scroll-notification loop.
    func viewportMovedAwayFromTop() {
        olderRetryBlocked = false
    }

    /// One owned older-page read at a time. A selection change or view removal resets
    /// the attempt token, so a late completion cannot end a newer read.
    func requestOlderPageIfNeeded() {
        guard !olderRequested, !olderRetryBlocked,
              state?.hasOlder == true, let load = onLoadOlder else { return }
        olderRequested = true
        let attempt = UUID()
        olderAttempt = attempt
        olderTask = Task { @MainActor [weak self] in
            let success = await load()
            self?.finishOlderRequest(attempt: attempt, success: success)
        }
    }

    private func finishOlderRequest(attempt: UUID, success: Bool) {
        guard olderAttempt == attempt else { return }
        olderAttempt = nil
        olderTask = nil
        olderRequested = false
        olderRetryBlocked = !success
    }

    private func resetOlderPaging() {
        olderTask?.cancel()
        olderTask = nil
        olderAttempt = nil
        olderRequested = false
        olderRetryBlocked = false
    }

    /// Coalesce scroll-driven work; a row that leaves the near viewport is dropped by the
    /// model as soon as the next coalesced request set is published.
    private func scheduleViewportRefresh() {
        guard !viewportRefreshScheduled else { return }
        viewportRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.viewportRefreshScheduled = false
            self.publishViewportRequests()
        }
    }

    private func publishViewportRequests() {
        guard !rows.isEmpty else {
            if !lastDetailRequests.isEmpty {
                lastDetailRequests = []
                onVisibleDetailRequestsChanged?([])
            }
            return
        }
        let visible = tableView.rows(in: tableView.visibleRect)
        let visibleRange: Range<Int>
        if visible.location == NSNotFound || visible.length == 0 {
            visibleRange = rows.indices
        } else {
            let page = max(1, visible.length)
            let lower = max(0, visible.location - page)
            let upper = min(rows.count, visible.location + visible.length + page)
            visibleRange = lower..<upper
        }
        let requests = ConversationViewportSelection.detailRequests(
            rows: rows, visibleRange: visibleRange,
            expandedGroups: expandedGroups, expandedTools: expandedTools,
            session: state?.sessionID?.rawValue
        )
        guard requests != lastDetailRequests else { return }
        lastDetailRequests = requests
        onVisibleDetailRequestsChanged?(requests)
    }

    // MARK: - Table data

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return 24 }
        let width = max(120, tableView.bounds.width)
        let rendered = ConversationRowRenderer.render(
            rows[row], state: state,
            expandedGroups: expandedGroups, expandedTools: expandedTools,
            now: now, detail: detailProvider
        )
        var height = ConversationRowRenderer.textHeight(rendered.text, width: width - 24)
        height += 12
        if rendered.hasAccessories { height += 26 }
        return max(24, ceil(height))
    }

    func tableView(
        _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard row < rows.count else { return nil }
        let cell = (tableView.makeView(withIdentifier: rowIdentifier, owner: self)
            as? ConversationCellView) ?? ConversationCellView()
        cell.identifier = rowIdentifier
        let rendered = ConversationRowRenderer.render(
            rows[row], state: state,
            expandedGroups: expandedGroups, expandedTools: expandedTools,
            now: now, detail: detailProvider
        )
        cell.configure(rendered: rendered)
        cell.onDisclosure = { [weak self] in
            guard let self else { return }
            switch self.rows[row] {
            case .group(let group): self.onToggleGroup?(group.id)
            case .entry(let entry):
                if case .tool = entry.kind { self.onToggleTool?(entry.id) }
            default: break
            }
        }
        cell.onCopy = { [weak self] in
            guard let self, case .replyFooter(let footer, _) = self.rows[row] else { return }
            self.onCopyReply?(footer)
        }
        cell.onFork = { [weak self] in
            guard let self, case .replyFooter(let footer, _) = self.rows[row] else { return }
            self.onForkReply?(footer)
        }
        cell.onOpen = { [weak self] in
            guard let self else { return }
            switch self.rows[row] {
            case .entry(let entry):
                switch entry.kind {
                case .subagent(let child):
                    self.onShowSession?(child.sessionID)
                case .completion(let completion):
                    self.onShowSession?(completion.childSessionID)
                default: break
                }
            default: break
            }
        }
        cell.onSwitchToTUI = { [weak self] in self?.onSwitchToTUI?() }
        cell.onRevert = { [weak self] in self?.onRevert?(self?.rows[row].id ?? "") }
        return cell
    }
}

// MARK: - Cell

@MainActor
private final class ConversationCellView: NSTableCellView {
    private let textView = NSTextView(frame: .zero)
    private var buttons: [NSButton] = []
    private var buttonKinds: [ConversationAccessoryKind] = []
    private var footerButtons: [NSButton] = []
    private var footerKinds: [ConversationAccessoryKind] = []
    private var showsFooterOnHover = false
    private var trackingArea: NSTrackingArea?
    private var rendered: ConversationRenderedRow?
    var onDisclosure: (() -> Void)?
    var onCopy: (() -> Void)?
    var onFork: (() -> Void)?
    var onOpen: (() -> Void)?
    var onSwitchToTUI: (() -> Void)?
    var onRevert: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        addSubview(textView)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    func configure(rendered: ConversationRenderedRow) {
        self.rendered = rendered
        for button in buttons + footerButtons { button.removeFromSuperview() }
        buttons = []
        footerButtons = []
        buttonKinds = []
        footerKinds = []
        showsFooterOnHover = rendered.showsFooterOnHover
        layer?.backgroundColor = (rendered.background ?? NightSlate.page).cgColor
        layer?.cornerRadius = rendered.background == nil ? 0 : 8
        textView.textStorage?.setAttributedString(rendered.text)
        textView.alignment = rendered.alignment

        for accessory in rendered.accessories {
            let button = NSButton(title: accessory.title, target: self, action: #selector(buttonPressed(_:)))
            button.isBordered = false
            button.font = .systemFont(ofSize: 11)
            button.contentTintColor = .secondaryLabelColor
            button.tag = buttons.count
            addSubview(button)
            buttons.append(button)
            buttonKinds.append(accessory.kind)
        }
        for accessory in rendered.footerAccessories {
            let button = NSButton(title: accessory.title, target: self, action: #selector(footerPressed(_:)))
            button.isBordered = false
            button.font = .systemFont(ofSize: 11)
            button.tag = footerButtons.count
            button.isHidden = showsFooterOnHover
            addSubview(button)
            footerButtons.append(button)
            footerKinds.append(accessory.kind)
        }
        needsLayout = true
    }

    @objc private func buttonPressed(_ sender: NSButton) {
        guard sender.tag < buttonKinds.count else { return }
        perform(buttonKinds[sender.tag])
    }

    @objc private func footerPressed(_ sender: NSButton) {
        guard sender.tag < footerKinds.count else { return }
        perform(footerKinds[sender.tag])
    }

    private func perform(_ kind: ConversationAccessoryKind) {
        switch kind {
        case .disclosure: onDisclosure?()
        case .openChild: onOpen?()
        case .switchToTUI: onSwitchToTUI?()
        case .revert: onRevert?()
        case .copy: onCopy?()
        case .fork: onFork?()
        }
    }

    override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        guard showsFooterOnHover else { return }
        footerButtons.forEach { $0.isHidden = false }
    }

    override func mouseExited(with event: NSEvent) {
        guard showsFooterOnHover else { return }
        footerButtons.forEach { $0.isHidden = true }
    }

    override func layout() {
        super.layout()
        let inset: CGFloat = 12
        let accessoryHeight: CGFloat = rendered?.hasAccessories == true ? 26 : 0
        var x = inset
        for button in buttons {
            let width = min(120, max(30, button.intrinsicContentSize.width))
            button.frame = NSRect(
                x: x, y: 4, width: width, height: 18
            )
            x += width + 8
        }
        var footerX = inset
        for button in footerButtons {
            let width = min(120, max(30, button.intrinsicContentSize.width))
            button.frame = NSRect(x: footerX, y: 4, width: width, height: 18)
            footerX += width + 8
        }
        textView.frame = NSRect(
            x: inset, y: 6 + accessoryHeight,
            width: max(0, bounds.width - inset * 2),
            height: max(0, bounds.height - 12 - accessoryHeight)
        )
    }
}

// MARK: - Rendering

struct ConversationRenderedRow {
    let text: NSAttributedString
    let alignment: NSTextAlignment
    let background: NSColor?
    let accessories: [ConversationRenderedAccessory]
    let footerAccessories: [ConversationRenderedAccessory]
    let showsFooterOnHover: Bool

    var hasAccessories: Bool {
        !accessories.isEmpty || !footerAccessories.isEmpty
    }
}

enum ConversationAccessoryKind {
    case disclosure, openChild, switchToTUI, revert, copy, fork
}

struct ConversationRenderedAccessory {
    let title: String
    let kind: ConversationAccessoryKind
}

@MainActor
enum ConversationRowRenderer {
    private static let bodyFont = NSFont.systemFont(ofSize: 13)
    private static let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let foreground = NightSlate.foreground
    private static let muted = NSColor(white: 0.62, alpha: 1)
    private static let warning = NSColor.systemOrange
    private static let error = NSColor.systemRed
    private static let info = NSColor.systemBlue
    private static let raised = NightSlate.raised

    static func render(
        _ row: ConversationRow,
        state: OpenCodeConversationState?,
        expandedGroups: Set<String>,
        expandedTools: Set<String>,
        now: Date,
        detail: ((ConversationToolDetailRequest) -> OpenCodeToolDetail?)?
    ) -> ConversationRenderedRow {
        let result = NSMutableAttributedString()
        var alignment: NSTextAlignment = .left
        var background: NSColor?
        var accessories: [ConversationRenderedAccessory] = []
        var footerAccessories: [ConversationRenderedAccessory] = []
        var showsFooterOnHover = false

        switch row {
        case .entry(let entry):
            switch entry.kind {
            case .user(let text, let canRevert):
                alignment = .right
                result.append(markdown(text))
                if canRevert {
                    accessories.append(.init(title: Strings.openCodeRevertToHere, kind: .revert))
                }
            case .text(let text):
                result.append(markdown(text))
            case .reasoning(let text):
                result.append(NSAttributedString(
                    string: Strings.openCodeThought + "\n",
                    attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                                 .foregroundColor: warning]
                ))
                result.append(NSAttributedString(
                    string: text,
                    attributes: [.font: NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask),
                                 .foregroundColor: muted]
                ))
            case .tool(let tool):
                let layout = ConversationToolLayout.forTool(tool)
                let expanded = expandedTools.contains(entry.id)
                let toolDetail = detail?(ConversationToolDetailRequest(
                    rowID: entry.id, messageID: entry.messageID, toolID: tool.toolID
                ))
                let permissionBlocked = state?.bottom.permission?.toolID == tool.toolID
                switch layout {
                case .singleLine:
                    let style = ConversationToolText.style(tool)
                    let color: NSColor
                    switch style {
                    case .failed: color = error
                    case .denied, .running: color = muted
                    case .normal: color = permissionBlocked ? warning : foreground
                    }
                    let value = NSMutableAttributedString(
                        string: "\(icon(tool)) \(ConversationToolText.row(tool, detail: toolDetail))",
                        attributes: [.font: bodyFont, .foregroundColor: color]
                    )
                    if style == .denied {
                        value.addAttribute(
                            .strikethroughStyle,
                            value: NSUnderlineStyle.single.rawValue,
                            range: NSRange(location: 0, length: value.length)
                        )
                    }
                    if style == .failed, let message = toolDetail?.error, !message.isEmpty {
                        value.append(NSAttributedString(
                            string: "\n\(message)",
                            attributes: [.font: codeFont, .foregroundColor: error]
                        ))
                    }
                    result.append(value)
                case .block, .generic:
                    background = raised
                    let header = "\(icon(tool)) \(ConversationToolText.row(tool, detail: toolDetail))"
                    result.append(NSAttributedString(
                        string: header + "\n",
                        attributes: [.font: bodyFont,
                                     .foregroundColor: permissionBlocked ? warning : foreground]
                    ))
                    if let toolDetail {
                        let lines = detailLines(
                            tool: tool, detail: toolDetail, expanded: expanded
                        )
                        result.append(NSAttributedString(
                            string: lines.joined(separator: "\n"),
                            attributes: [.font: codeFont, .foregroundColor: muted]
                        ))
                    } else {
                        result.append(NSAttributedString(
                            string: Strings.openCodeLoading,
                            attributes: [.font: bodyFont, .foregroundColor: muted]
                        ))
                    }
                    accessories.append(.init(title: expanded ? "▾" : "▸", kind: .disclosure))
                }
            case .subagent(let child):
                result.append(NSAttributedString(
                    string: ConversationSubagentText.row(child),
                    attributes: [
                        .font: bodyFont,
                        .foregroundColor: child.state == .failed ? error
                            : (child.state == .denied ? muted : foreground)
                    ]
                ))
                if let badge = ConversationSubagentText.badge(child) {
                    result.append(NSAttributedString(
                        string: "  \(badge)",
                        attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                                     .foregroundColor: muted]
                    ))
                }
                if ConversationSubagentText.opensChild(child) {
                    accessories.append(.init(title: Strings.openCodeOpenConversation, kind: .openChild))
                }
            case .completion(let completion):
                let color: NSColor
                switch completion.state {
                case .failed: color = error
                case .cancelled: color = warning
                default: color = info
                }
                result.append(NSAttributedString(
                    string: ConversationCompletionText.row(completion),
                    attributes: [.font: bodyFont, .foregroundColor: color]
                ))
                if ConversationCompletionText.opensChild(completion) {
                    accessories.append(.init(title: Strings.openCodeOpenConversation, kind: .openChild))
                }
            case .notice(let notice):
                if notice.kind == .compaction {
                    let presentation = ConversationCompactionText.presentation(
                        entry: entry, messages: state?.messages ?? []
                    )
                    result.append(divider(presentation))
                    if let text = presentation?.text, !text.isEmpty {
                        result.append(NSAttributedString(
                            string: "\n" + text,
                            attributes: [
                                .font: bodyFont,
                                .foregroundColor: presentation?.failed == true ? error : muted
                            ]
                        ))
                    }
                } else {
                    let presentation = ConversationNoticeText.presentation(notice, now: now)
                    result.append(NSAttributedString(
                        string: presentation.text,
                        attributes: [
                            .font: bodyFont,
                            .foregroundColor: toneColor(presentation.tone)
                        ]
                    ))
                }
            case .unknown:
                result.append(NSAttributedString(
                    string: ConversationRowText.unknown,
                    attributes: [.font: bodyFont, .foregroundColor: muted]
                ))
                accessories.append(.init(title: Strings.openCodeSwitchToTUI, kind: .switchToTUI))
            }
        case .group(let group):
            let expanded = expandedGroups.contains(group.id)
            let label: String
            let color: NSColor
            switch group.kind {
            case .exploration:
                label = ConversationGroupText.exploration(group, completed: group.completed)
                color = group.completed ? foreground : warning
            case .thoughts:
                label = ConversationGroupText.thoughts(group)
                color = group.completed ? warning : foreground
            case .instructions:
                label = ConversationGroupText.instructions(group)
                color = muted
            }
            result.append(NSAttributedString(
                string: "\(expanded ? "▾" : "▸") \(label)",
                attributes: [.font: bodyFont, .foregroundColor: color]
            ))
            if expanded {
                for member in group.members {
                    result.append(NSAttributedString(
                        string: "\n",
                        attributes: [.font: bodyFont, .foregroundColor: foreground]
                    ))
                    result.append(memberText(
                        member, state: state, expandedTools: expandedTools,
                        now: now, detail: detail
                    ))
                }
            }
            accessories.append(.init(title: expanded ? "▾" : "▸", kind: .disclosure))
        case .compactionQueued:
            result.append(divider(nil))
        case .runningTurn(let turn):
            let text = ConversationTurnText.running(
                turn, options: state?.options ?? .init(), now: now
            )
            result.append(NSAttributedString(
                string: "✱ \(text)",
                attributes: [.font: bodyFont, .foregroundColor: foreground]
            ))
        case .replyFooter(let footer, let isLast):
            var text = ConversationTurnText.footer(
                footer, options: state?.options ?? .init()
            )
            let time = DateFormatter.localizedString(
                from: footer.finished, dateStyle: .none, timeStyle: .short
            )
            text += text.isEmpty ? time : " · \(time)"
            result.append(NSAttributedString(
                string: text,
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: muted]
            ))
            footerAccessories = [
                .init(title: "⧉ \(Strings.openCodeCopyReply)", kind: .copy),
                .init(title: "⑂ \(Strings.openCodeForkConversation)", kind: .fork)
            ]
            showsFooterOnHover = !isLast
        }

        if result.length == 0 {
            result.append(NSAttributedString(
                string: "", attributes: [.font: bodyFont, .foregroundColor: foreground]
            ))
        }
        return ConversationRenderedRow(
            text: result, alignment: alignment, background: background,
            accessories: accessories, footerAccessories: footerAccessories,
            showsFooterOnHover: showsFooterOnHover
        )
    }

    static func textHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return 18 }
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(
            size: NSSize(width: max(20, width), height: .greatestFiniteMagnitude)
        )
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        return ceil(manager.usedRect(for: container).height)
    }

    private static func memberText(
        _ entry: OpenCodeConversationEntry,
        state: OpenCodeConversationState?,
        expandedTools: Set<String>,
        now: Date,
        detail: ((ConversationToolDetailRequest) -> OpenCodeToolDetail?)?
    ) -> NSAttributedString {
        let value = NSMutableAttributedString()
        switch entry.kind {
        case .reasoning(let text):
            value.append(NSAttributedString(
                string: text,
                attributes: [.font: NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask),
                             .foregroundColor: muted]
            ))
        case .tool(let tool):
            let toolDetail = detail?(ConversationToolDetailRequest(
                rowID: entry.id, messageID: entry.messageID, toolID: tool.toolID
            ))
            value.append(NSAttributedString(
                string: "\(icon(tool)) \(ConversationToolText.row(tool, detail: toolDetail))",
                attributes: [.font: bodyFont, .foregroundColor: foreground]
            ))
        case .notice(let notice):
            if notice.kind == .compaction {
                value.append(divider(ConversationCompactionText.presentation(
                    entry: entry, messages: state?.messages ?? []
                )))
            } else {
                let presentation = ConversationNoticeText.presentation(notice, now: now)
                value.append(NSAttributedString(
                    string: presentation.text,
                    attributes: [.font: bodyFont,
                                 .foregroundColor: toneColor(presentation.tone)]
                ))
            }
        default:
            value.append(NSAttributedString(
                string: ConversationRowText.unknown,
                attributes: [.font: bodyFont, .foregroundColor: muted]
            ))
        }
        return value
    }

    private static func detailLines(
        tool: OpenCodeToolSummary,
        detail: OpenCodeToolDetail,
        expanded: Bool
    ) -> [String] {
        switch tool.display {
        case .todowrite:
            if let block = ConversationTodoText.block(input: detail.input) { return block }
        case .question:
            if let block = ConversationQuestionText.block(input: detail.input) { return block }
        case .shell:
            let content = detail.content.compactMap { content -> String? in
                guard case .text(let text) = content else { return nil }
                return text
            }.joined(separator: "\n")
            let display = ConversationShellDisplay.collapse(
                command: tool.summary, output: content, maxLines: expanded ? .max : 10
            )
            return [display.command, display.output].filter { !$0.isEmpty }
        default:
            break
        }
        return ConversationToolDetailText.lines(detail, display: tool.display, clicked: expanded)
    }

    private static func markdown(_ source: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for block in ConversationMarkdown.blocks(source) {
            if result.length > 0 {
                result.append(NSAttributedString(
                    string: "\n", attributes: [.font: bodyFont, .foregroundColor: foreground]
                ))
            }
            switch block {
            case .paragraph(let value):
                result.append(attributed(value, font: bodyFont))
            case .heading(let level, let value):
                let size: CGFloat = level == 1 ? 18 : (level == 2 ? 16 : 14)
                result.append(attributed(
                    value, font: NSFont.systemFont(ofSize: size, weight: .semibold)
                ))
            case .list(let items, let ordered):
                for (index, item) in items.enumerated() {
                    if index > 0 {
                        result.append(NSAttributedString(
                            string: "\n",
                            attributes: [.font: bodyFont, .foregroundColor: foreground]
                        ))
                    }
                    result.append(NSAttributedString(
                        string: ordered ? "\(index + 1). " : "• ",
                        attributes: [.font: bodyFont, .foregroundColor: muted]
                    ))
                    result.append(attributed(item, font: bodyFont))
                }
            case .table(let header, let rows):
                result.append(NSAttributedString(
                    string: header.joined(separator: " │ "),
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
                                 .foregroundColor: foreground]
                ))
                result.append(NSAttributedString(
                    string: "\n" + String(repeating: "─", count: 24),
                    attributes: [.font: codeFont, .foregroundColor: muted]
                ))
                for row in rows {
                    result.append(NSAttributedString(
                        string: "\n" + row.joined(separator: " │ "),
                        attributes: [.font: codeFont, .foregroundColor: foreground]
                    ))
                }
            case .code(_, let text):
                result.append(NSAttributedString(
                    string: text,
                    attributes: [
                        .font: codeFont, .foregroundColor: foreground,
                        .backgroundColor: NSColor(white: 0.12, alpha: 1)
                    ]
                ))
            case .rule:
                result.append(NSAttributedString(
                    string: String(repeating: "─", count: 32),
                    attributes: [.font: codeFont, .foregroundColor: muted]
                ))
            }
        }
        if result.length == 0 {
            result.append(NSAttributedString(
                string: source, attributes: [.font: bodyFont, .foregroundColor: foreground]
            ))
        }
        return result
    }

    private static func attributed(
        _ value: AttributedString, font: NSFont
    ) -> NSAttributedString {
        let bridged = NSMutableAttributedString(attributedString: NSAttributedString(value))
        bridged.addAttributes(
            [.font: font, .foregroundColor: foreground],
            range: NSRange(location: 0, length: bridged.length)
        )
        return bridged
    }

    private static func divider(
        _ presentation: ConversationCompactionPresentation?
    ) -> NSAttributedString {
        let title: String
        let color: NSColor
        if let presentation {
            var values = [presentation.failed ? "✗" : (presentation.cancelled ? "◇" : "◇"),
                          presentation.title]
            if let usage = presentation.usage { values.append(usage) }
            if presentation.cancelled { values.append(Strings.openCodeCompactionCancelled) }
            title = values.joined(separator: " · ")
            color = presentation.failed ? error
                : (presentation.cancelled ? warning : muted)
        } else {
            title = "◇ \(Strings.openCodeCompactionQueued)"
            color = muted
        }
        return NSAttributedString(
            string: "─── \(title) ───",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: color]
        )
    }

    private static func toneColor(_ tone: ConversationNoticeTone) -> NSColor {
        switch tone {
        case .error: error
        case .warning: warning
        case .muted: muted
        case .info: info
        }
    }

    private static func icon(_ tool: OpenCodeToolSummary) -> String {
        switch tool.state {
        case .failed: "✗"
        case .denied: "✓"
        case .streaming, .running: "✱"
        case .completed: "→"
        }
    }
}
#endif
