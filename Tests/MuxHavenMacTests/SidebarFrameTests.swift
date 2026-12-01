#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI
import Testing
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct SidebarFrameTests {
    @Test func sidebarListHidesTheNativeSelectionHighlight() async throws {
        _ = NSApplication.shared
        let list = List(selection: .constant(Optional(1))) {
            Text("Selected").tag(1).sidebarSelection(true)
            Text("Other").tag(2).sidebarSelection(false)
        }
        .listStyle(.sidebar)
        let host = NSHostingView(rootView: list)
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        var table: NSTableView?
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            table = findTable(in: host)
            if table?.selectionHighlightStyle == NSTableView.SelectionHighlightStyle.none { break }
        }
        let found = try #require(table, "SwiftUI no longer backs the sidebar List with a table")
        #expect(found.selectionHighlightStyle == NSTableView.SelectionHighlightStyle.none)
        // Selection itself still belongs to the table.
        #expect(found.selectedRow == 0)
    }

    @Test func homeColumnKeepsItsWidthUntilContentNeedsMore() {
        _ = NSApplication.shared
        func width(content: CGFloat, available: CGFloat) -> CGFloat {
            let column = HomeColumn(preferredWidth: 300) { Color.clear.frame(width: content, height: 10) }
            return NSHostingController(rootView: column).sizeThatFits(in: CGSize(width: available, height: 1000)).width
        }
        #expect(width(content: 100, available: 800) == 300)
        #expect(width(content: 500, available: 800) == 500)
        // Never wider than the page.
        #expect(width(content: 500, available: 400) == 400)
        #expect(width(content: 100, available: 250) == 250)
    }

    private func findTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for subview in view.subviews {
            if let table = findTable(in: subview) { return table }
        }
        return nil
    }
}
#endif
