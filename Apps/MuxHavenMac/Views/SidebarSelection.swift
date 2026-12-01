#if os(macOS)
import AppKit
import SwiftUI

extension View {
    /// The sidebar's neutral selection (sidebar frame design §2): a quiet fill instead of the
    /// accent highlight. Selection, arrow keys and VoiceOver stay with the list.
    func sidebarSelection(_ selected: Bool) -> some View {
        listRowBackground(SidebarSelectionFill(selected: selected))
    }
}

private struct SidebarSelectionFill: View {
    let selected: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(selected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            .padding(.horizontal, 10)
            .background(NativeHighlightRemover())
    }
}

/// Turns off the highlight of the table SwiftUI uses for a macOS `List`, found from inside a
/// row. Only drawing changes. If a list is ever not table-backed, the native highlight remains.
private struct NativeHighlightRemover: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            var ancestor = superview
            while let view = ancestor, !(view is NSTableView) { ancestor = view.superview }
            guard let table = ancestor as? NSTableView, table.selectionHighlightStyle != .none else { return }
            table.selectionHighlightStyle = .none
        }
    }
}
#endif
