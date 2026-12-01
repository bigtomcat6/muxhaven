#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct WorktreeLaunchPanelTests {
    init() { _ = NSApplication.shared }
    @Test func markedTextKeepsReturnAndEscapeInsideTheNativeEditor() throws {
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 400,height: 200),styleMask: [.titled],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        var starts = 0, cancels = 0
        let view = NSHostingView(rootView: HStack {
            SheetCancelButton(isEnabled: true) { cancels += 1 }
            LaunchStartButton(isEnabled: true) { starts += 1 }
        })
        window.contentView = view; view.layoutSubtreeIfNeeded()
        let field = NSTextField(string: "")
        view.addSubview(field); #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.setMarkedText("ni",selectedRange: NSRange(location: 2,length: 0),replacementRange: NSRange(location: NSNotFound,length: 0))
        for (text, code) in [("\r",UInt16(36)),("\u{1b}",UInt16(53))] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown,location: .zero,modifierFlags: [],timestamp: 0,windowNumber: window.windowNumber,context: nil,characters: text,charactersIgnoringModifiers: text,isARepeat: false,keyCode: code))
            _ = window.performKeyEquivalent(with: event)
        }
        #expect(starts == 0 && cancels == 0 && editor.hasMarkedText())
    }
    @Test func disabledCancelCannotDismissAnOwnedCheckout() throws {
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 400,height: 200),styleMask: [.titled],backing: .buffered,defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        var cancelled = false
        let view = NSHostingView(rootView: SheetCancelButton(isEnabled: false) { cancelled = true })
        window.contentView = view; view.layoutSubtreeIfNeeded()
        let event = try #require(NSEvent.keyEvent(with: .keyDown,location: .zero,modifierFlags: [],timestamp: 0,windowNumber: window.windowNumber,context: nil,characters: "\u{1b}",charactersIgnoringModifiers: "\u{1b}",isARepeat: false,keyCode: 53))
        _ = window.performKeyEquivalent(with: event)
        #expect(!cancelled)
    }
}
#endif
