#if os(macOS)
import AppKit
import SwiftUI

/// Plain, bounded review text; AppKit owns selection and scrolling, never editing or PTY input.
struct ReadOnlyDiffView: NSViewRepresentable {
    let text: String
    static func makeScrollView(text: String) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let view = NSTextView(frame: .zero)
        view.isEditable = false; view.isSelectable = true; view.isRichText = false
        view.isAutomaticLinkDetectionEnabled = false; view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false; view.isAutomaticTextReplacementEnabled = false
        view.isContinuousSpellCheckingEnabled = false; view.isGrammarCheckingEnabled = false
        view.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel(Strings.diffPreview)
        view.setAccessibilityIdentifier("repository-diff-preview")
        view.string = bounded(text); scroll.documentView = view
        return scroll
    }
    static func bounded(_ text: String) -> String {
        var bytes = Data(text.utf8.prefix(262_144))
        while let _ = bytes.last {
            if let value = String(data: bytes, encoding: .utf8) { return value }
            bytes.removeLast()
        }
        return ""
    }
    func makeNSView(context: Context) -> NSScrollView { Self.makeScrollView(text: text) }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let next = Self.bounded(text)
        if view.string != next { view.string = next; view.scrollToBeginningOfDocument(nil) }
    }
}
#endif
