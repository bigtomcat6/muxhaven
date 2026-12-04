#if os(macOS)
import AppKit
import MuxHavenCore
import MuxHavenHost
import SwiftTerm
import SwiftUI
#if DEBUG
import OSLog
#endif

/// Shows one terminal through a display-only SwiftTerm view.
///
/// The view consumes only Host-generated presentation bytes. Keyboard, paste and mouse bytes it
/// encodes, its grid size and its focus go back to the Host in order; it never owns or starts a
/// process.
struct TerminalAttachmentView: NSViewRepresentable {
    let host: any TerminalHost
    let terminalID: TerminalSessionID
    let profile: TerminalProfile
    var allowsInput = true
    /// Remote windows refuse link activation so a Host-provided URL or filesystem path cannot
    /// open a local browser or file. The default preserves the existing local behavior.
    var allowsLinkActivation = true
    var openLink: (@MainActor (String) -> Void)? = { TerminalView.openDefaultLink($0) }
    /// The exact attachment/grant pair observed by this view when it produces an event.
    var inputAuthorization: @MainActor () -> TerminalInputAuthorization? = { nil }
    /// Remote authorization is mandatory; a missing pair drops the event instead of falling back
    /// to the unqualified Host methods.
    var requiresInputAuthorization = false
    var onDetach: @MainActor () -> Void = {}
    var onUnavailable: @MainActor @Sendable () -> Void = {}
    /// The catalogue's process state at the last view update. It is diagnostic context
    /// only; it never replaces attachment evidence.
    var process: TerminalProcessState = .running
    var onAttachmentEvent: @MainActor @Sendable (OpenCodeTabsAttachmentEvent) -> Void = { _ in }
    /// Reports connection progress for UI feedback. The attempt identifies this view's
    /// connection so a late event from an old attachment cannot replace a newer state.
    var attempt = UUID()
    var onPresentationStatusChange: @MainActor @Sendable (UUID, TerminalPresentationStatus) -> Void = { _, _ in }
    var permissionModel: ClaudePermissionModel? = nil
    var permissionDisplayVisible = true

    func makeCoordinator() -> Coordinator {
        Coordinator(host: host, terminalID: terminalID, attempt: attempt, process: process,
                    allowsInput: allowsInput,
                    allowsLinkActivation: allowsLinkActivation, openLink: openLink,
                    inputAuthorization: inputAuthorization,
                    requiresInputAuthorization: requiresInputAuthorization,
                    onDetach: onDetach,
                    onUnavailable: onUnavailable,
                    onAttachmentEvent: onAttachmentEvent,
                    onPresentationStatusChange: onPresentationStatusChange,
                    permissionModel: permissionModel,
                    permissionDisplayVisible: permissionDisplayVisible)
    }

    func makeNSView(context: Context) -> TerminalContainerView {
        // The Host sends every palette entry; never derive one locally when default colors
        // change, or an opacity change would overwrite colors a program set.
        let options = TerminalOptions(scrollback: TerminalLimits.scrollbackLines, ansi256PaletteStrategy: .xterm)
        let terminal = requiresInputAuthorization
            ? RemoteFocusTrackingTerminalView(frame: .zero, font: profile.font, options: options)
            : FocusTrackingTerminalView(frame: .zero, font: profile.font, options: options)
        let container = TerminalContainerView(terminal: terminal)
        container.configure(profile)
        let coordinator = context.coordinator
        if !coordinator.allowsLinkActivation { terminal.linkReporting = .none }
        // Connect before the view can report anything, so nothing it sends is lost.
        coordinator.attach(to: container)
        terminal.terminalDelegate = coordinator
        terminal.onFocusChange = { [weak coordinator] focused in coordinator?.focusChanged(focused) }
        terminal.onBecameVisible = { [weak coordinator, weak terminal] in
            if let terminal { coordinator?.sendGridIfVisible(terminal) }
        }
        return container
    }

    func updateNSView(_ view: TerminalContainerView, context: Context) {
        context.coordinator.setAllowsInput(allowsInput)
        context.coordinator.updateProcess(process)
        context.coordinator.setPermissionModel(permissionModel)
        context.coordinator.setPermissionDisplayVisible(permissionDisplayVisible)
        view.updateSelection(profile)
    }

    /// What recreates the view when it changes: font, opacity and session background policy.
    /// Switching the policy must recreate even when both profiles are opaque. Changing these on
    /// an attached view would write the display's default background from SwiftTerm's cached
    /// color, which can lag behind a color the Host's stream just set.
    struct ProfileKey: Hashable {
        let fontName: String
        let fontSize: CGFloat
        let backgroundOpacity: CGFloat
        let usesOpenCodeBackground: Bool

        init(_ profile: TerminalProfile) {
            fontName = profile.font.fontName
            fontSize = profile.font.pointSize
            backgroundOpacity = profile.backgroundOpacity
            usesOpenCodeBackground = profile.usesOpenCodeBackground
        }
    }

    static func dismantleNSView(_ view: TerminalContainerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    /// Ordering lives in `TerminalConnection`: input, size and focus reach the Host in the order
    /// they happened, after the attachment exists and before it is detached.
    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        private let host: any TerminalHost
        private let terminalID: TerminalSessionID
        private let attempt: UUID
        private var connection: TerminalConnection?
        private weak var container: TerminalContainerView?
        private struct Grid: Equatable { let columns: Int, rows: Int }
        /// The display's grid, which can change while the view cannot resize the PTY.
        private var displayGrid: Grid?
        private var sentGrid: Grid?
        private var gridUpdateScheduled = false
        private var allowsInput: Bool
let allowsLinkActivation: Bool
        private let openLink: (@MainActor (String) -> Void)?
        private let inputAuthorization: @MainActor () -> TerminalInputAuthorization?
        private let requiresInputAuthorization: Bool
        private let onDetach: @MainActor () -> Void
        private let onUnavailable: @MainActor @Sendable () -> Void
        private var controlling = false
        /// Feed-only: the process-wide frame hook has no terminal identity.
        private let trace = TerminalPerformanceTrace()
        private let onAttachmentEvent: @MainActor @Sendable (OpenCodeTabsAttachmentEvent) -> Void
        private let onPresentationStatusChange: @MainActor @Sendable (UUID, TerminalPresentationStatus) -> Void
        private let attachmentOwner = UUID()
        private var synchronizedAttachment: UUID?
        private var active = false
        private var presentationState: TerminalPresentationState
        private var publishedPresentationStatus: TerminalPresentationStatus?
        /// Permission watching is enabled only while this exact display is selected, visible,
        /// synchronized and writable. The connection and model are both view-owned.
        private var permissionModel: ClaudePermissionModel?
        private var permissionDisplayVisible: Bool

        init(host: any TerminalHost, terminalID: TerminalSessionID, attempt: UUID,
             process: TerminalProcessState, allowsInput: Bool,
             allowsLinkActivation: Bool = true,
             openLink: (@MainActor (String) -> Void)? = { TerminalView.openDefaultLink($0) },
             inputAuthorization: @escaping @MainActor () -> TerminalInputAuthorization? = { nil },
             requiresInputAuthorization: Bool = false,
             onDetach: @escaping @MainActor () -> Void = {},
             onUnavailable: @escaping @MainActor @Sendable () -> Void,
             onAttachmentEvent: @escaping @MainActor @Sendable (OpenCodeTabsAttachmentEvent) -> Void = { _ in },
             onPresentationStatusChange: @escaping @MainActor @Sendable (UUID, TerminalPresentationStatus) -> Void = { _, _ in },
             permissionModel: ClaudePermissionModel? = nil, permissionDisplayVisible: Bool = true) {
            self.allowsInput = allowsInput; self.onUnavailable = onUnavailable
            self.allowsLinkActivation = allowsLinkActivation
            self.openLink = openLink
            self.inputAuthorization = inputAuthorization
            self.requiresInputAuthorization = requiresInputAuthorization
            self.onDetach = onDetach
            self.onAttachmentEvent = onAttachmentEvent
            self.onPresentationStatusChange = onPresentationStatusChange
            self.permissionModel = permissionModel
            self.permissionDisplayVisible = permissionDisplayVisible
            self.host = host
            self.terminalID = terminalID
            self.attempt = attempt
            self.presentationState = TerminalPresentationState(attempt: attempt, process: process)
            super.init()
        }

        func attach(to container: TerminalContainerView) {
            self.container = container
            if requiresInputAuthorization {
                // Pending: the renderer does not have the exact canonical Host grid/continuity.
                // Leave SwiftTerm's selection and scrollback routing local even in mouse mode.
                container.terminal.allowMouseReporting = false
                if let terminal = container.terminal as? RemoteFocusTrackingTerminalView {
                    terminal.takesFocusOnWindowEntry = false
                    terminal.authorize = { [weak self] in self?.remoteAuthorization() }
                    terminal.onPasteBytes = { [weak self] bytes, authorization in
                        self?.connection?.send(.input(bytes), authorization: authorization)
                    }
                }
            }
            let trace = trace
            let inputSink: (@Sendable (Int) -> Void)?
            if trace.isEnabled {
                inputSink = { @Sendable count in trace.inputSent(byteCount: count) }
            } else {
                inputSink = nil
            }
            container.terminalID = terminalID; container.attachmentOwner = attachmentOwner
            container.onWindowPresenceChange = { [weak self] in self?.refreshPermissionEligibility() }
            active = true
            onAttachmentEvent(.began(attachmentOwner))
            presentationState.attaching()
            publishPresentationStatus()
            TerminalAttachmentDiagnostics.record(event: .attachStarted, terminalID: terminalID,
                                                 attempt: attempt, process: presentationState.process)
            if TerminalPresentationState.isEnded(presentationState.process) {
                TerminalAttachmentDiagnostics.record(event: .processAlreadyEnded, terminalID: terminalID,
                                                     attempt: attempt, process: presentationState.process)
            }
            let connection = TerminalConnection(host: host, terminalID: terminalID, openCodeNativeTabsRevision: 1,
                onUnavailable: { [weak self] in
                    guard let self, active else { return }
                    presentationState.failed()
                    publishPresentationStatus()
                    TerminalAttachmentDiagnostics.record(event: .attachFailed, terminalID: terminalID,
                                                         attempt: attempt, process: presentationState.process)
                    // Remote windows surface an attach failure as a selection failure; the local
                    // default is a no-op.
                    onUnavailable()
                },
                onAttached: { [weak self, weak container] enabled in
                    guard let self, active else { return }
                    controlling = enabled
                    presentationState.attached()
                    publishPresentationStatus()
                    TerminalAttachmentDiagnostics.record(event: .attachSucceeded, terminalID: terminalID,
                                                         attempt: attempt, process: presentationState.process)
                    refreshPermissionEligibility()
                    if let container, enabled { sendGridIfVisible(container.terminal) }
                }, onInputSent: inputSink, onAttachment: { [weak self] attachment in
                    guard let self, active else { return }
                    synchronizedAttachment = attachment
                    refreshPermissionEligibility()
                    if let attachment {
                        onAttachmentEvent(.synchronized(owner: attachmentOwner, attachment: attachment, controlling: controlling))
                    } else {
                        presentationState.attachmentLost()
                        publishPresentationStatus()
                        onAttachmentEvent(.lost(attachmentOwner))
                    }
                }, onStreamClosed: { [weak self] in
                    // A closed stream is not a quiet connection: the retained screen
                    // stays visible, but the status must stop implying a live attach.
                    guard let self, active else { return }
                    presentationState.connectionClosed()
                    publishPresentationStatus()
                    TerminalAttachmentDiagnostics.record(event: .streamClosed, terminalID: terminalID,
                                                         attempt: attempt, process: presentationState.process)
                }) { [weak self, weak container] update in
                    guard let self, let container, active else { return }
                    switch update {
                    case .bytes(let bytes):
                        let wasSynchronized = presentationState.status == .synchronized
                        if presentationState.receivedFirstBytes(count: bytes.count) {
                            TerminalAttachmentDiagnostics.record(event: .firstBytes, terminalID: terminalID,
                                                                 attempt: attempt, process: presentationState.process,
                                                                 byteCount: bytes.count)
                        }
                        if !wasSynchronized { publishPresentationStatus() }
                        container.terminal.feed(byteArray: bytes[...])
                        trace.presentationApplied(byteCount: bytes.count, rowCount: displayGrid?.rows ?? 0)
                        container.backgroundMayHaveChanged()
                    case .process(let process):
                        presentationState.updateProcess(process)
                        TerminalAttachmentDiagnostics.record(event: .processChanged, terminalID: terminalID,
                                                             attempt: attempt, process: process)
                    case .control(let enabled):
                        controlling = enabled; sentGrid = nil
                        refreshPermissionEligibility()
                        if let synchronizedAttachment { onAttachmentEvent(.control(owner: attachmentOwner, attachment: synchronizedAttachment, controlling: enabled)) }
                        if enabled { sendGridIfVisible(container.terminal) }
                    default: break
                    }
                }
            self.connection = connection
            permissionModel?.attach(connection, owner: attachmentOwner)
            refreshPermissionEligibility()
        }

        /// Updates diagnostic process context. Process state alone never changes the
        /// presentation status; only attach, stream and byte evidence do.
        func updateProcess(_ process: TerminalProcessState) {
            guard active, process != presentationState.process else { return }
            presentationState.updateProcess(process)
            TerminalAttachmentDiagnostics.record(event: .processChanged, terminalID: terminalID,
                                                 attempt: attempt, process: process)
        }

        private func publishPresentationStatus() {
            let status = presentationState.status
            guard status != publishedPresentationStatus else { return }
            publishedPresentationStatus = status
            // makeNSView/updateNSView run inside a SwiftUI update; changing @State from
            // their callbacks there is not allowed. Deliver after the update and drop
            // the event if this attachment has since detached.
            let attempt = attempt
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, self.attempt == attempt else { return }
                self.onPresentationStatusChange(attempt, status)
            }
        }

        func detach() {
            guard active else { return }
            active = false; controlling = false; synchronizedAttachment = nil
            onDetach()
            container?.onWindowPresenceChange = nil
            permissionModel?.detach(owner: attachmentOwner)
            permissionModel = nil
            onAttachmentEvent(.lost(attachmentOwner))
            connection?.close(); connection = nil
        }

        func setAllowsInput(_ value: Bool) {
            guard allowsInput != value else { return }
            allowsInput = value
            refreshPermissionEligibility()
            if value, let container { sendGridIfVisible(container.terminal) }
        }

        func setPermissionModel(_ model: ClaudePermissionModel?) {
            guard permissionModel !== model else { return }
            permissionModel?.detach(owner: attachmentOwner)
            permissionModel = model
            if active, let connection, let model { model.attach(connection, owner: attachmentOwner) }
            refreshPermissionEligibility()
        }

        func setPermissionDisplayVisible(_ value: Bool) {
            guard permissionDisplayVisible != value else { return }
            permissionDisplayVisible = value
            refreshPermissionEligibility()
        }

        private func refreshPermissionEligibility() {
            guard active, permissionDisplayVisible, allowsInput, controlling,
                  synchronizedAttachment != nil, let container,
                  container.window != nil, !container.isHiddenOrHasHiddenAncestor else {
                permissionModel?.setEligible(false, owner: attachmentOwner)
                return
            }
            permissionModel?.setEligible(true, owner: attachmentOwner)
        }

        func focusChanged(_ focused: Bool) {
            if requiresInputAuthorization {
                guard let authorization = remoteAuthorization() else { return }
                connection?.send(.focus(focused), authorization: authorization)
            } else { connection?.send(.focus(focused)) }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // SwiftTerm's shared sink has no proof of which native event produced the bytes.
            guard !requiresInputAuthorization, controlling, allowsInput else { return }
            flushGridIfVisible(source)
            connection?.send(.input(Array(data)))
        }

        /// Explicit remote refusal: a Host-provided link or local path must never open a local
        /// application. The default local path still uses SwiftTerm's own default handler.
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard allowsLinkActivation else { return }
            openLink?(link)
        }

        /// The display never grows past the Host's grid limits, and hidden, detached or tiny views
        /// never resize the PTY.
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            if newCols > TerminalLimits.maxColumns || newRows > TerminalLimits.maxRows {
                // Shrinking the display reports the fitted size through this method again.
                container?.fitGrid(columns: newCols, rows: newRows)
                return
            }
            displayGrid = Grid(columns: newCols, rows: newRows)
            sendGridIfVisible(source)
        }

        /// Coalesces local layout changes before publishing the viewport. A remote renderer's
        /// cached viewer dimensions are never sent, including when a control grant arrives.
        func sendGridIfVisible(_ view: TerminalView) {
            guard !requiresInputAuthorization, !gridUpdateScheduled else { return }
            gridUpdateScheduled = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                container?.window?.contentView?.layoutSubtreeIfNeeded()
                gridUpdateScheduled = false
                flushGridIfVisible(view)
            }
        }

        private func flushGridIfVisible(_ view: TerminalView) {
            guard controlling, allowsInput, let grid = displayGrid, grid != sentGrid, view.window != nil,
                  !view.isHiddenOrHasHiddenAncestor,
                  grid.columns >= TerminalLimits.minColumns, grid.rows >= TerminalLimits.minRows else { return }
            sentGrid = grid
            connection?.send(.resize(columns: grid.columns, rows: grid.rows))
        }

        private func remoteAuthorization() -> TerminalInputAuthorization? {
            guard active, controlling, allowsInput, let authorization = inputAuthorization(),
                  authorization.attachmentID == synchronizedAttachment else { return nil }
            return authorization
        }

        // Titles and directories come from the Host, not from the display emulator.
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// Hosts the terminal view with a small padding and keeps its grid within the Host's limits.
/// Space beyond the largest accepted grid is left as margin at the right and bottom.
///
/// The padding and margins are painted here, outside the terminal's frame only, in the
/// terminal's own default background, so a translucent background is painted exactly once.
final class TerminalContainerView: NSView {
    let terminal: TerminalView
    var terminalID: TerminalSessionID?
    var attachmentOwner: UUID?
    /// The attachment's permission subscription follows actual window presence, not just
    /// SwiftUI's view lifetime.
    var onWindowPresenceChange: (() -> Void)?
    /// Largest terminal frame known to fit the limits; learned when the display first exceeds them.
    private var maximumTerminalSize: CGSize?
    private var paintedBackground: NSColor?
    private static let padding = NSSize(width: 8, height: 4)

    /// Containers on screen, so the window backdrop can leave their area unpainted.
    static let live = NSHashTable<TerminalContainerView>.weakObjects()
    static func focus(_ id: TerminalSessionID, owner: UUID?) {
        guard let owner, let container = live.allObjects.first(where: {
            $0.terminalID == id && $0.attachmentOwner == owner && !$0.isHiddenOrHasHiddenAncestor && $0.window?.isKeyWindow == true
        }), let window = container.window else { return }
        // Keep the existing text input client and its marked text. An already focused
        // renderer needs no responder change; background completions never activate a window.
        if window.firstResponder !== container.terminal { window.makeFirstResponder(container.terminal) }
    }

    /// Posted when a container joins or leaves a window or changes size.
    static let geometryDidChange = Notification.Name("MuxHavenTerminalContainerGeometryDidChange")

    init(terminal: TerminalView) {
        self.terminal = terminal
        super.init(frame: .zero)
        addSubview(terminal)
        Self.live.add(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowPresenceChange?()
        NotificationCenter.default.post(name: Self.geometryDidChange, object: self)
    }

    override func viewDidHide() {
        super.viewDidHide()
        onWindowPresenceChange?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onWindowPresenceChange?()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        NotificationCenter.default.post(name: Self.geometryDidChange, object: self)
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        NotificationCenter.default.post(name: Self.geometryDidChange, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// Applies the profile once, before the first frame. After that the Host's stream owns the
    /// default colors, including colors a program chose. A font or opacity change recreates the
    /// view instead (see `TerminalAttachmentView.ProfileKey`); only the selection color, which
    /// affects drawing alone, changes on an attached view.
    func configure(_ profile: TerminalProfile) {
        terminal.font = profile.font
        terminal.nativeForegroundColor = profile.foreground
        terminal.nativeBackgroundColor = profile.background.withAlphaComponent(profile.backgroundOpacity)
        updateSelection(profile)
        backgroundMayHaveChanged()
    }

    func updateSelection(_ profile: TerminalProfile) {
        if let selection = profile.selection, selection != terminal.selectedTextBackgroundColor {
            terminal.selectedTextBackgroundColor = selection
        }
    }

    /// Repaints the padding when the terminal's default background changed, for example after the
    /// Host's stream set it.
    func backgroundMayHaveChanged() {
        if terminal.nativeBackgroundColor != paintedBackground { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = terminal.nativeBackgroundColor
        paintedBackground = background
        let outside = NSBezierPath(rect: bounds)
        outside.appendRect(terminal.frame)
        outside.windingRule = .evenOdd
        background.setFill()
        outside.fill()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        layoutTerminal()
    }

    override func layout() {
        super.layout()
        layoutTerminal()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // Cells are re-snapped to the new pixel density; learn the limit again if needed.
        maximumTerminalSize = nil
        layoutTerminal()
    }

    /// Shrinks the terminal so its grid fits the limits.
    ///
    /// `getOptimalFrameSize()` is exact for the current grid, cells plus any reserved scroller.
    /// Scaling it by the allowed share can only fall short of the limit, never exceed it.
    func fitGrid(columns: Int, rows: Int) {
        let optimal = terminal.getOptimalFrameSize().size
        var maximum = maximumTerminalSize
            ?? CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        if columns > TerminalLimits.maxColumns {
            maximum.width = min(maximum.width, optimal.width * CGFloat(TerminalLimits.maxColumns) / CGFloat(columns))
        }
        if rows > TerminalLimits.maxRows {
            maximum.height = min(maximum.height, optimal.height * CGFloat(TerminalLimits.maxRows) / CGFloat(rows))
        }
        maximumTerminalSize = maximum
        // Called from inside the terminal's own size change; resize it again afterwards.
        DispatchQueue.main.async { [weak self] in self?.layoutTerminal() }
    }

    private func layoutTerminal() {
        let padding = Self.padding
        var size = NSSize(width: max(0, bounds.width - 2 * padding.width),
                          height: max(0, bounds.height - 2 * padding.height))
        if let maximum = maximumTerminalSize {
            size.width = min(size.width, maximum.width)
            size.height = min(size.height, maximum.height)
        }
        let frame = CGRect(origin: CGPoint(x: padding.width, y: padding.height), size: size)
        if terminal.frame != frame {
            terminal.frame = frame
            needsDisplay = true
        }
    }
}

/// Takes keyboard focus when it first enters a window and reports effective focus: first
/// responder of the key window.
class FocusTrackingTerminalView: TerminalView {
    @MainActor struct InputContexts {
        var context: @MainActor (NSView) -> NSTextInputContext? = { $0.inputContext }
        var current: @MainActor () -> NSTextInputContext? = { NSTextInputContext.current }
    }
    var inputContexts = InputContexts()
    var onFocusChange: ((Bool) -> Void)?
    /// Called when the view joins a window or is shown again.
    var onBecameVisible: (() -> Void)?
    var takesFocusOnWindowEntry = true
    private var reportedFocus: Bool?
    private var responderHasFocus = false
    private var keyObservers: [NSObjectProtocol] = []
    private let markedTextLayout = TerminalMarkedTextLayout()
    private var markedTextSelection = NSRange(location: NSNotFound, length: 0)
    private var inputContextRefreshScheduled = false
    private var inputContextRefreshGeneration: UInt64 = 0
    private var refreshingInputContext = false
#if DEBUG
    private static let tracesInputContext = ProcessInfo.processInfo.environment["MUXHAVEN_IME_LIFECYCLE_TRACE"] == "1"
    private static let inputContextLogger = Logger(subsystem: "org.muxhaven.local.app", category: "IMELifecycle")
    private var modifierTraceMonitor: Any?
    private var tracedUnmarkedInsertion = false
#endif

    /// Temporary opt-in metadata only. In particular, do not query the current
    /// context from a diagnostic: AppKit may synchronize responders when queried.
    private func traceInputContext(_ event: StaticString, context: NSTextInputContext? = nil) {
#if DEBUG
        guard Self.tracesInputContext else { return }
        let first = window?.firstResponder
        let fields = "event=\(event) view=\(ObjectIdentifier(self)) window=\(window?.windowNumber ?? -1)"
            + " active=\(NSApplication.shared.isActive) key=\(window?.isKeyWindow == true)"
            + " first=\(first.map { String(describing: ObjectIdentifier($0)) } ?? "nil") matches=\(first === self)"
            + " hidden=\(isHiddenOrHasHiddenAncestor) marked=\(hasMarkedText()) rawFocus=\(responderHasFocus)"
            + " generation=\(inputContextRefreshGeneration) pending=\(inputContextRefreshScheduled) refreshing=\(refreshingInputContext)"
            + " context=\(context.map { String(describing: ObjectIdentifier($0)) } ?? "unqueried")"
        Self.inputContextLogger.notice("\(fields, privacy: .public)")
#endif
    }

#if DEBUG
    /// Event provenance and modifier state only: never characters or printable key codes.
    /// Reading these fields does not synchronize or activate an input context.
    private func traceKeyEvent(_ event: NSEvent) {
        guard Self.tracesInputContext else { return }
        let cgEvent = event.cgEvent
        let modifier: String
        if event.type == .flagsChanged {
            switch event.keyCode {
            case 56, 60: modifier = "shift"
            case 57: modifier = "capsLock"
            case 59, 62: modifier = "control"
            case 58, 61: modifier = "option"
            case 54, 55: modifier = "command"
            case 63: modifier = "function"
            default: modifier = "other"
            }
        } else {
            modifier = "none"
        }
        let fields = "event=key.metadata view=\(ObjectIdentifier(self)) type=\(event.type.rawValue)"
            + " time=\(event.timestamp) modifier=\(modifier) flags=\(event.modifierFlags.rawValue)"
            + " cg=\(cgEvent != nil) sourcePID=\(cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1)"
            + " sourceState=\(cgEvent?.getIntegerValueField(.eventSourceStateID) ?? -1)"
            + " keyboardType=\(cgEvent?.getIntegerValueField(.keyboardEventKeyboardType) ?? -1)"
        Self.inputContextLogger.notice("\(fields, privacy: .public)")
    }

    private func updateModifierTraceMonitor() {
        if let modifierTraceMonitor { NSEvent.removeMonitor(modifierTraceMonitor) }
        modifierTraceMonitor = nil
        guard Self.tracesInputContext, window != nil else { return }
        modifierTraceMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let window = self.window,
                      event.window === window, window.firstResponder === self else { return }
                self.traceKeyEvent(event)
            }
            return event
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        traceInputContext("insert.before")
        if Self.tracesInputContext, !tracedUnmarkedInsertion, !hasMarkedText() {
            tracedUnmarkedInsertion = true
            // Capture only after input processing has already chosen insertion.
            // This distinguishes IMK commits from AppKit's direct key-binding
            // fallback without stopping the process or inspecting input text.
            let stack = Thread.callStackSymbols.prefix(28).joined(separator: " | ")
            Self.inputContextLogger.notice("event=insert.origin view=\(String(describing: ObjectIdentifier(self)), privacy: .public) stack=\(stack, privacy: .public)")
        }
        super.insertText(string, replacementRange: replacementRange)
        traceInputContext("insert.after")
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = super.firstRect(forCharacterRange: range, actualRange: actualRange)
        if Self.tracesInputContext {
            // Log actual framework queries, rather than issuing diagnostic queries
            // that could synchronize the current client or change IME timing.
            let fields = "event=client.rect view=\(ObjectIdentifier(self)) range=\(range) rect=\(rect) bounds=\(bounds)"
            Self.inputContextLogger.notice("\(fields, privacy: .public)")
        }
        return rect
    }
#endif

    override func interpretKeyEvents(_ eventArray: [NSEvent]) {
#if DEBUG
        for event in eventArray { traceKeyEvent(event) }
        traceInputContext("interpret.before")
#endif
        super.interpretKeyEvents(eventArray)
        traceInputContext("interpret.after")
    }

    isolated deinit {
        for observer in keyObservers { NotificationCenter.default.removeObserver(observer) }
#if DEBUG
        if let modifierTraceMonitor { NSEvent.removeMonitor(modifierTraceMonitor) }
#endif
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        traceInputContext("marked.before")
        // SwiftTerm's preedit storage starts at zero, but its selectedRange()
        // reports terminal-grid offsets even during composition. Keep the IME's
        // UTF-16 selection in that preedit storage, independent of PTY output.
        markedTextSelection = selectedRange
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        traceInputContext("marked.after")
        // The pinned SwiftTerm draws its preedit background over each entire line fragment.
        // Its direct NSTextView child is the preedit overlay. Keep its text/input ownership,
        // but constrain those fragments to the occupied width after line breaking.
        guard hasMarkedText(),
              let overlay = subviews.compactMap({ $0 as? NSTextView }).first,
              let layout = overlay.layoutManager, layout.delegate == nil else { return }
        layout.delegate = markedTextLayout
        layout.invalidateLayout(forCharacterRange: NSRange(location: 0, length: overlay.string.utf16.count),
                                actualCharacterRange: nil)
        overlay.needsDisplay = true
    }

    override func selectedRange() -> NSRange {
        let range = hasMarkedText() ? markedTextSelection : super.selectedRange()
#if DEBUG
        if Self.tracesInputContext {
            Self.inputContextLogger.notice("event=client.selection view=\(String(describing: ObjectIdentifier(self)), privacy: .public) range=\(String(describing: range), privacy: .public)")
        }
#endif
        return range
    }

    override var hasFocus: Bool {
        get { super.hasFocus }
        set {
            let previouslyFocused = responderHasFocus
            responderHasFocus = newValue
            super.hasFocus = newValue
            traceInputContext(newValue ? "focus.gained" : "focus.lost")
            reportFocus()
            // SwiftTerm's non-open responder overrides set this only after
            // AppKit accepts the transition. Keep that success gate intact.
            if newValue { scheduleInputContextRefresh() }
            else if previouslyFocused { finishInputContext() }
            else { cancelInputContextRefresh() }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        traceInputContext("window.willMove")
        if let window, window !== newWindow {
            cancelInputContextRefresh()
            if window.firstResponder === self { finishInputContext() }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
#if DEBUG
        updateModifierTraceMonitor()
#endif
        traceInputContext("window.didMove")
        for observer in keyObservers { NotificationCenter.default.removeObserver(observer) }
        keyObservers = []
        if let window {
            observeFocus(NSWindow.didBecomeKeyNotification, object: window, refresh: true)
            observeFocus(NSWindow.didResignKeyNotification, object: window, refresh: false)
            observeFocus(NSApplication.didBecomeActiveNotification, object: NSApplication.shared, refresh: true)
        }
        reportFocus()
        if window != nil { onBecameVisible?() }
        if let window, takesFocusOnWindowEntry {
            takesFocusOnWindowEntry = false
            // After SwiftUI finishes placing the page, so its own focus handling does not undo it.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        traceInputContext("view.unhidden")
        onBecameVisible?()
    }

    private func observeFocus(_ name: Notification.Name, object: AnyObject, refresh: Bool) {
        keyObservers.append(NotificationCenter.default.addObserver(
            forName: name, object: object, queue: self is RemoteFocusTrackingTerminalView ? nil : .main
        ) { [weak self] _ in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.traceInputContext(refresh ? "notification.refresh" : "notification.cancel")
                self.reportFocus()
                if refresh { self.scheduleInputContextRefresh() }
                else { self.cancelInputContextRefresh() }
            }
        })
    }

    private func scheduleInputContextRefresh() {
        traceInputContext("refresh.requested")
        guard !inputContextRefreshScheduled, !refreshingInputContext, let window else { return }
        inputContextRefreshScheduled = true
        let generation = inputContextRefreshGeneration
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self else { return }
            guard inputContextRefreshGeneration == generation else {
                traceInputContext("refresh.stale")
                return
            }
            inputContextRefreshScheduled = false
            guard let window, canRefreshInputContext(in: window) else {
                traceInputContext("refresh.ineligible")
                return
            }
            // A view-owned context is not necessarily AppKit's current context.
            // Resolve the system-owned current context after focus has settled,
            // leaving activation/deactivation to AppKit. The lookup can reenter
            // focus handling, so guard it as well as coordinate invalidation.
            refreshingInputContext = true
            defer { refreshingInputContext = false }
            guard let context = inputContexts.current(),
                  inputContextRefreshGeneration == generation,
                  canRefreshInputContext(in: window),
                  context.client as AnyObject === self else {
                traceInputContext("refresh.noCurrentClient")
                return
            }
            context.invalidateCharacterCoordinates()
            traceInputContext("context.coordinatesInvalidated", context: context)
        }
    }

    private func canRefreshInputContext(in window: NSWindow) -> Bool {
        self.window === window && window.isKeyWindow && window.firstResponder === self
            && !isHiddenOrHasHiddenAncestor && !hasMarkedText()
    }

    private func cancelInputContextRefresh() {
        inputContextRefreshGeneration &+= 1
        inputContextRefreshScheduled = false
        traceInputContext("refresh.cancelled")
    }

    private func finishInputContext() {
        traceInputContext("cleanup.begin")
        cancelInputContextRefresh()
        if hasMarkedText() {
            inputContexts.context(self)?.discardMarkedText()
            // AppKit requires the client to clear its marked range on discard.
            unmarkText()
        }
    }

    private func reportFocus() {
        let focused = window?.isKeyWindow == true && super.hasFocus
        guard focused != reportedFocus else { return }
        reportedFocus = focused
        onFocusChange?(focused)
    }
}

/// Remote keyboard/IME is read-only: pinned SwiftTerm's key handlers are not open, and the
/// input-method callbacks do not identify an event or a composition. Leave responder and menu
/// dispatch alone, but only an explicit text paste has a proven encoding boundary here.
final class RemoteFocusTrackingTerminalView: FocusTrackingTerminalView {
    var authorize: (() -> TerminalInputAuthorization?)?
    var onPasteBytes: (([UInt8], TerminalInputAuthorization) -> Void)?
    private var pasteBytes: [UInt8]?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {}
    override func insertText(_ string: Any, replacementRange: NSRange) {}

    override func paste(_ sender: Any) {
        pasteAuthorizedText { NSPasteboard.general.string(forType: .string) }
    }

    func pasteAuthorizedText(_ readText: () -> String?) {
        // Clipboard retrieval may reenter AppKit. Do not collect output across that boundary
        // or let a different grant authorize the paste that initiated the read.
        guard pasteBytes == nil, let authorization = authorize?(), let text = readText(),
              authorization == authorize?() else { return }
        pasteBytes = []
        pasteText(text)
        let bytes = pasteBytes
        pasteBytes = nil
        if let bytes, !bytes.isEmpty { onPasteBytes?(bytes, authorization) }
    }

    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        // The pinned text paste emits directly under the parser lock. Capture those bytes only;
        // do not hand off output under that lock or forward unqualified parser output on main.
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            if pasteBytes != nil { pasteBytes = Array(data) }
        }
    }
}

/// Changes only the width of the cached line fragment, preserving glyph placement, wrapping
/// and terminal row metrics. SwiftTerm's overlay then fills only the occupied part of each row.
private final class TerminalMarkedTextLayout: NSObject, NSLayoutManagerDelegate {
    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        lineFragmentRect.pointee.size.width = max(0, lineFragmentUsedRect.pointee.maxX - lineFragmentRect.pointee.minX)
        return true
    }
}
#endif
