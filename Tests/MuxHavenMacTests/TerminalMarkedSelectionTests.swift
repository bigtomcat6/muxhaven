#if os(macOS)
import AppKit
import Testing
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct TerminalMarkedSelectionTests {
    @Test func preeditSelectionUsesInputMethodOffsetsInsteadOfTerminalGrid() {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        terminal.feed(text: "\u{1b}[8;12H")
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 1, length: 1),
                               replacementRange: NSRange(location: NSNotFound, length: 0))

        #expect(terminal.markedRange() == NSRange(location: 0, length: 2))
        #expect(terminal.selectedRange() == NSRange(location: 1, length: 1))
        #expect(NSMaxRange(terminal.selectedRange()) <= NSMaxRange(terminal.markedRange()))
    }

    @Test func preeditSelectionFollowsUpdatesAndIgnoresTerminalCursorMovement() {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        terminal.feed(text: "\u{1b}[12;30H")
        #expect(terminal.selectedRange() == NSRange(location: 2, length: 0))

        terminal.setMarkedText(NSAttributedString(string: "你😀"),
                               selectedRange: NSRange(location: 1, length: 2),
                               replacementRange: NSRange(location: 0, length: 2))
        #expect(terminal.markedRange() == NSRange(location: 0, length: 3))
        #expect(terminal.selectedRange() == NSRange(location: 1, length: 2))
    }

    @Test(arguments: ["cancel", "commit", "empty"])
    func endedCompositionReturnsToTerminalSelection(_ ending: String) {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        terminal.feed(text: "\u{1b}[8;12H")
        let terminalSelection = terminal.selectedRange()
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        switch ending {
        case "cancel": terminal.unmarkText()
        case "commit": terminal.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        default: terminal.setMarkedText("", selectedRange: NSRange(location: 0, length: 0),
                                        replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        #expect(!terminal.hasMarkedText())
        #expect(terminal.selectedRange() == terminalSelection)
    }
}
#endif
