#if os(macOS)
import AppKit
import SwiftUI
import MuxHavenCore

enum QuickSwitchKey { case up, down, commit, cancel }

@MainActor final class QuickSwitchInputCoordinator: NSObject, NSSearchFieldDelegate {
    var text: Binding<String>
    var command: (QuickSwitchKey) -> Void
    init(text: Binding<String>, command: @escaping (QuickSwitchKey) -> Void) {
        self.text = text; self.command = command
    }
    @objc func changed(_ sender: NSTextField) {
        if text.wrappedValue != sender.stringValue { text.wrappedValue = sender.stringValue }
    }
    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField { changed(field) }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // The native editor/IME owns Return, Escape and arrows until composition has ended.
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): command(.commit)
        case #selector(NSResponder.cancelOperation(_:)): command(.cancel)
        case #selector(NSResponder.moveUp(_:)): command(.up)
        case #selector(NSResponder.moveDown(_:)): command(.down)
        default: return false
        }
        return true
    }
}

@MainActor enum QuickSwitchFocusRestoration {
    static func capture(model: AppModel) -> () -> Void {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        return restoration(window: window, responder: window?.firstResponder, model: model)
    }
    static func restoration(window: NSWindow?, responder: NSResponder?, model: AppModel) -> () -> Void {
        let route = model.route
        // A shared field editor detaches when editing ends. Restore its owning control so
        // AppKit starts editing again instead of trying to focus the detached editor.
        var target = responder
        if let editor = responder as? NSTextView, editor.isFieldEditor,
           let owner = editor.delegate as? NSView, owner.window === window { target = owner }
        return { [weak window, weak target, weak model] in
            guard let window, let target, model?.route == route else { return }
            if let view = target as? NSView, view.window !== window { return }
            window.makeFirstResponder(target)
        }
    }
}

struct QuickSwitchPanel: View {
    let model: AppModel
    @Bindable var presentation: QuickSwitchModel
    @State private var historyTask: Task<Void, Never>?
    var body: some View {
        let rows = model.quickSwitchRows
        VStack(alignment: .leading, spacing: 12) {
            Text(Strings.quickSwitchTitle).font(.title2).accessibilityAddTraits(.isHeader)
            QuickSwitchSearchField(text: $presentation.query,
                canFocus: { model.quickSwitch?.id == presentation.id },
                command: { model.handleQuickSwitchKey($0, generation: presentation.id) })
                .frame(height: 30)
            Picker(Strings.quickSwitchTitle, selection: $presentation.filter) {
                ForEach(QuickSwitchFilter.allCases, id: \.self) { filter in
                    Text(filter.quickSwitchTitle).tag(filter)
                }
            }.pickerStyle(.segmented)
            if rows.isEmpty {
                ContentUnavailableView(Strings.quickSwitchEmpty, systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(selection: $presentation.highlighted) {
                        ForEach(rows) { row in
                            Button { commit(row) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: row.sessionID == nil ? "command" : "terminal").accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.title).lineLimit(1)
                                        if !row.subtitle.isEmpty {
                                            Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .tag(row.id).id(row.id)
                            .accessibilityLabel(row.accessibilityLabel)
                        }
                    }
                    .onChange(of: presentation.highlighted) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            if presentation.resultsChanged {
                Text(Strings.quickSwitchChanged).font(.callout).foregroundStyle(.secondary)
            }
            Text(Strings.quickSwitchScope).font(.caption).foregroundStyle(.secondary)
            HStack {
                if model.moreHistory {
                    Button(Strings.loadMoreHistory) {
                        guard isCurrentPresentation else { return }
                        historyTask = Task { @MainActor in
                            guard isCurrentPresentation else { return }
                            await model.loadMoreQuickSwitchHistory()
                            historyTask = nil
                        }
                    }
                        .disabled(presentation.loadingHistory)
                }
                Spacer()
                SheetCancelButton { model.handleQuickSwitchKey(.cancel, generation: presentation.id) }
                    .fixedSize()
            }
            Text(Strings.quickSwitchKeys).font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(width: 620, height: 500)
        .onChange(of: presentation.query) { _, _ in if isCurrentPresentation { model.quickSwitchQueryChanged() } }
        .onChange(of: presentation.filter) { _, _ in if isCurrentPresentation { model.quickSwitchQueryChanged() } }
        .onChange(of: rows.map(\.id)) { _, _ in if isCurrentPresentation { model.reconcileQuickSwitchHighlight() } }
        .onDisappear { historyTask?.cancel() }
    }

    private var isCurrentPresentation: Bool { model.quickSwitch?.id == presentation.id }

    private func commit(_ row: QuickSwitchRow) {
        switch row.id {
        case .session(let id, let record):
            model.commitQuickSwitchSelection(id, generation: presentation.id, recordID: record)
        case .action(let action): model.commitQuickSwitchAction(action, generation: presentation.id)
        }
    }
}

private extension QuickSwitchFilter {
    var quickSwitchTitle: String {
        switch self {
        case .all: Strings.quickSwitchAll
        case .needsYou: Strings.quickSwitchNeedsYou
        case .working: Strings.working
        case .ended: Strings.ended
        }
    }
}

/// A sheet-local key equivalent also works from filters/list/footer. A SwiftUI cancel
/// shortcut preempts marked-text Escape, so the owning window's editor gets first refusal.
struct SheetCancelButton: NSViewRepresentable {
    var isEnabled = true
    let cancel: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(cancel: cancel) }
    func makeNSView(context: Context) -> CancelButton {
        let button = CancelButton(title: Strings.cancel, target: context.coordinator, action: #selector(Coordinator.clicked))
        button.bezelStyle = .rounded
        button.keyEquivalent = "\u{1b}"
        button.keyEquivalentModifierMask = []
        button.isEnabled = isEnabled
        return button
    }
    func updateNSView(_ button: CancelButton, context: Context) { context.coordinator.cancel = cancel; button.isEnabled = isEnabled }
    static func dismantleNSView(_ button: CancelButton, coordinator: Coordinator) { button.target = nil }
    @MainActor final class Coordinator: NSObject {
        var cancel: () -> Void
        init(cancel: @escaping () -> Void) { self.cancel = cancel }
        @objc func clicked() { cancel() }
    }
    final class CancelButton: NSButton {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            return super.performKeyEquivalent(with: event)
        }
    }
}

/// Only the native text system crosses the SwiftUI boundary; no event is forwarded to a terminal.
private struct QuickSwitchSearchField: NSViewRepresentable {
    @Binding var text: String
    let canFocus: () -> Bool
    let command: (QuickSwitchKey) -> Void
    func makeCoordinator() -> QuickSwitchInputCoordinator { QuickSwitchInputCoordinator(text: $text, command: command) }
    func makeNSView(context: Context) -> SearchField {
        let field = SearchField()
        field.delegate = context.coordinator
        field.target = context.coordinator; field.action = #selector(QuickSwitchInputCoordinator.changed(_:))
        field.sendsSearchStringImmediately = true; field.sendsWholeSearchString = false
        field.placeholderString = Strings.quickSwitchSearch
        field.setAccessibilityLabel(Strings.quickSwitchSearch)
        field.setAccessibilityIdentifier("quick-switch-search")
        field.canFocus = canFocus
        return field
    }
    func updateNSView(_ field: SearchField, context: Context) {
        context.coordinator.text = $text; context.coordinator.command = command
        field.canFocus = canFocus
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
    }
    static func dismantleNSView(_ field: SearchField, coordinator: QuickSwitchInputCoordinator) {
        field.delegate = nil; field.target = nil; field.canFocus = { false }
    }
    final class SearchField: NSSearchField {
        var canFocus: () -> Bool = { false }
        private var requestedFocus = false
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { requestedFocus = false; return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, !self.requestedFocus, self.canFocus() else { return }
                self.requestedFocus = window.makeFirstResponder(self)
            }
        }
    }
}
#endif
