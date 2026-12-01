#if os(macOS)
import AppKit
import SwiftUI
import Testing
import SwiftTerm
import MuxHavenCore
import MuxHavenHost
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct TerminalAttachmentLayoutTests {
    @Test func openCodeProfilePaintsOpaqueNearBlackMarginsAndRecreatesTheDisplay() throws {
        _ = NSApplication.shared
        let base = TerminalProfile(font: .monospacedSystemFont(ofSize: 11, weight: .regular),
            foreground: .white, background: .gray, backgroundOpacity: 1, cursor: nil,
            selection: nil, ansi: Array(repeating: .black, count: 16))
        var session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        #expect(base.forSession(session) == base)
        session.activity = HarnessActivity(harness: .opencode, capabilities: [],
            status: TerminalStatus(agent: .idle, monitoring: .unavailable))
        let profile = base.forSession(session)
        #expect(profile.backgroundOpacity == 1)
        #expect(profile.font == base.font)
        #expect(profile.foreground == base.foreground)
        #expect(profile.ansi == base.ansi)
        #expect(TerminalAttachmentView.ProfileKey(profile) != TerminalAttachmentView.ProfileKey(base))
        let terminal = TerminalView(frame: .zero)
        let container = TerminalContainerView(terminal: terminal)
        container.configure(profile)
        container.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        container.layoutSubtreeIfNeeded()
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        container.draw(container.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let pixel = try #require(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        #expect(abs(pixel.redComponent - 10.0 / 255) < 0.015)
        #expect(abs(pixel.greenComponent - 10.0 / 255) < 0.015)
        #expect(abs(pixel.blueComponent - 10.0 / 255) < 0.015)
        #expect(pixel.alphaComponent == 1)
        var translucent = base
        translucent.backgroundOpacity = 0.5
        #expect(translucent.forSession(session).backgroundOpacity == 1)
        session.activity?.ended = true
        session.recoveryHarness = .shell
        #expect(translucent.forSession(session) == translucent)
    }

    @Test func takingControlPublishesFinalLayoutWithoutTransientReadOnlySize() async throws {
        _ = NSApplication.shared
        let session = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .running)
        let host = LayoutHost(session: session)
        let model = AppModel(host: host, isDemo: true)
        model.apply([session])
        let page = NSHostingView(rootView: ContentView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        defer { window.close() }
        page.layoutSubtreeIfNeeded()
        model.open(session.id)
        for _ in 0..<100 {
            page.layoutSubtreeIfNeeded()
            if await host.waitingForAttachment { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await host.waitingForAttachment)
        let container = try #require(descendant(TerminalContainerView.self, in: page))
        let before = container.bounds.height
        let windowSize = window.frame.size
        await host.grantControl()
        for _ in 0..<100 {
            page.layoutSubtreeIfNeeded()
            if await host.lastGrid != nil {
                try await Task.sleep(for: .milliseconds(30))
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        page.layoutSubtreeIfNeeded()
        let geometry = container.terminal.terminalStateSnapshot().dimensions
        let sent = await host.lastGrid
        let sizes = await host.resizes
        #expect(window.frame.size == windowSize)
        // Read-only state lives in the toolbar, so gaining control never resizes the terminal.
        #expect(container.bounds.height == before)
        #expect(container.terminal.frame.maxY == container.bounds.maxY - 4)
        let background = try #require(container.terminal.nativeBackgroundColor.usingColorSpace(.sRGB))
        #expect(abs(background.redComponent - 10.0 / 255) < 0.001)
        #expect(background.alphaComponent == 1)
        #expect(sent?.columns == geometry.cols)
        #expect(sent?.rows == geometry.rows)
        // A repeated control grant may refresh the same size, but must never publish the banner's height.
        #expect(sizes.allSatisfy { $0 == LayoutHost.Grid(columns: geometry.cols, rows: geometry.rows) })
    }

    @Test func shortMarkedTextLeavesTheUnusedRowUnpainted() throws {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 1000, height: 300),
            font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        terminal.nativeBackgroundColor = NSColor(srgbRed: 0.32, green: 0.32, blue: 0.32, alpha: 1)
        terminal.setMarkedText("sa'd", selectedRange: NSRange(location: 4, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        let overlay = try #require(terminal.subviews.compactMap { $0 as? NSTextView }.first)
        let bitmap = try renderMarkedText(overlay)
        let unusedPixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide - 12,
            y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        // The sentinel behind the overlay must remain visible past the short preedit.
        #expect(unusedPixel.redComponent > 0.9)
        #expect(unusedPixel.greenComponent < 0.1)
        #expect(unusedPixel.blueComponent > 0.9)
        #expect(terminal.hasMarkedText())
        #expect(overlay.string == "sa'd")
    }

    @Test(arguments: ["sa'd", "你好 e\u{301}", String(repeating: "中文组字预览 ", count: 6)], [80.0, 180.0])
    func markedTextKeepsGlyphLayoutAndBoundsEachPaintedRow(text: String, cursorOffset: CGFloat) throws {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 260, height: 300),
            font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        let reference = TerminalView(frame: terminal.frame, font: terminal.font)
        terminal.nativeBackgroundColor = NSColor(srgbRed: 0.32, green: 0.32, blue: 0.32, alpha: 1)
        reference.nativeBackgroundColor = terminal.nativeBackgroundColor
        let marked = NSAttributedString(string: text, attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue])
        let range = NSRange(location: text.utf16.count, length: 0)
        let replacement = NSRange(location: NSNotFound, length: 0)
        terminal.setMarkedText(marked, selectedRange: range, replacementRange: replacement)
        reference.setMarkedText(marked, selectedRange: range, replacementRange: replacement)
        let overlay = try #require(terminal.subviews.compactMap { $0 as? NSTextView }.first)
        let original = try #require(reference.subviews.compactMap { $0 as? NSTextView }.first)
        // Exercise the actual overlay with a cursor near the right edge, including wrapping.
        let fragments = try placeMarkedText(overlay, after: cursorOffset)
        let originalFragments = try placeMarkedText(original, after: cursorOffset)
        #expect(fragments == originalFragments)
        #expect(fragments.first?.minX == cursorOffset)
        if text.count > 20 { #expect(fragments.count > 2) }
        #expect(overlay.string == text)
        #expect(overlay.textStorage?.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int
            == NSUnderlineStyle.single.rawValue)
        let bitmap = try renderMarkedText(overlay)
        let referenceBitmap = try renderMarkedText(original)
        let actualPixels = try #require(bitmap.bitmapData)
        let referencePixels = try #require(referenceBitmap.bitmapData)
        for fragment in fragments {
            // Both sides of each occupied fragment retain the underlying content.
            if fragment.maxX + 5 < CGFloat(bitmap.pixelsWide) {
                let pixel = try #require(bitmap.colorAt(x: Int(ceil(fragment.maxX + 5)),
                    y: Int(fragment.midY))?.usingColorSpace(.sRGB))
                #expect(pixel.redComponent > 0.9 && pixel.greenComponent < 0.1 && pixel.blueComponent > 0.9)
            }
            // Background remains beneath the actual preedit, including wrapped lines.
            let background = try #require(bitmap.colorAt(x: Int(fragment.minX),
                y: Int(fragment.minY + 1))?.usingColorSpace(.sRGB))
            #expect(abs(background.greenComponent - 0.32) < 0.02)
            // Restricting the background must preserve every pixel of the text and underline.
            var changedPixels = 0
            for y in Int(ceil(fragment.minY))..<Int(floor(fragment.maxY)) {
                for x in Int(ceil(fragment.minX))..<Int(floor(fragment.maxX)) {
                    let actual = y * bitmap.bytesPerRow + x * 4
                    let expected = y * referenceBitmap.bytesPerRow + x * 4
                    if (0..<4).contains(where: { actualPixels[actual + $0] != referencePixels[expected + $0] }) {
                        changedPixels += 1
                    }
                }
            }
            #expect(changedPixels == 0)
        }
        let prompt = try #require(bitmap.colorAt(x: Int(cursorOffset / 2), y: Int(fragments[0].midY))?.usingColorSpace(.sRGB))
        #expect(prompt.redComponent > 0.9 && prompt.greenComponent < 0.1 && prompt.blueComponent > 0.9)
    }

    @Test func markedTextUpdatesAndEndsWithoutSendingUncommittedText() throws {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 260, height: 200))
        let delegate = MarkedTextInputCapture()
        terminal.terminalDelegate = delegate
        let replacement = NSRange(location: NSNotFound, length: 0)
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: replacement)
        let first = try #require(terminal.subviews.compactMap { $0 as? NSTextView }.first)
        terminal.setMarkedText("你好", selectedRange: NSRange(location: 2, length: 0), replacementRange: replacement)
        #expect(terminal.subviews.contains { $0 === first })
        #expect(first.string == "你好")
        #expect(delegate.bytes.isEmpty)
        terminal.insertText("你好", replacementRange: replacement)
        #expect(delegate.bytes == Array("你好".utf8))
        #expect(!terminal.hasMarkedText())
        #expect(!terminal.subviews.contains { $0 === first })
        for end in ["unmark", "empty"] {
            terminal.setMarkedText("zai", selectedRange: NSRange(location: 3, length: 0), replacementRange: replacement)
            let next = try #require(terminal.subviews.compactMap { $0 as? NSTextView }.first)
            #expect(next !== first)
            if end == "unmark" { terminal.unmarkText() }
            else { terminal.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: replacement) }
            #expect(!terminal.hasMarkedText())
            #expect(!terminal.subviews.contains { $0 === next })
            #expect(delegate.bytes == Array("你好".utf8))
        }
    }

    @Test func reusedMarkedTextOverlayKeepsTheLastRowClearAcrossLengthChanges() throws {
        _ = NSApplication.shared
        let terminal = FocusTrackingTerminalView(frame: NSRect(x: 0, y: 0, width: 260, height: 200))
        let replacement = NSRange(location: NSNotFound, length: 0)
        var reusedOverlay: NSTextView?
        for text in [String(repeating: "ni hao ", count: 8), "ni", String(repeating: "中文组字 ", count: 8)] {
            terminal.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0),
                                   replacementRange: replacement)
            let overlay = try #require(terminal.subviews.compactMap { $0 as? NSTextView }.first)
            if let reusedOverlay { #expect(overlay === reusedOverlay) }
            reusedOverlay = overlay
            let layout = try #require(overlay.layoutManager)
            let container = try #require(overlay.textContainer)
            let glyphs = layout.glyphRange(for: container)
            let last = layout.lineFragmentUsedRect(forGlyphAt: glyphs.upperBound - 1, effectiveRange: nil)
            let bitmap = try renderMarkedText(overlay)
            let x = Int(ceil(last.maxX + 3))
            #expect(x < bitmap.pixelsWide)
            let pixel = try #require(bitmap.colorAt(x: x, y: Int(last.midY))?.usingColorSpace(.sRGB))
            #expect(pixel.redComponent > 0.9 && pixel.greenComponent < 0.1 && pixel.blueComponent > 0.9)
        }
    }

    private func placeMarkedText(_ overlay: NSTextView, after offset: CGFloat) throws -> [NSRect] {
        let layout = try #require(overlay.layoutManager)
        let container = try #require(overlay.textContainer)
        let lineHeight = layout.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: nil).height
        container.exclusionPaths = [NSBezierPath(rect: NSRect(x: 0, y: 0, width: offset, height: lineHeight))]
        layout.ensureLayout(for: container)
        overlay.setFrameSize(NSSize(width: overlay.frame.width, height: layout.usedRect(for: container).height))
        var fragments: [NSRect] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, used, _, _, _ in
            fragments.append(used)
        }
        return fragments
    }

    private func renderMarkedText(_ overlay: NSTextView) throws -> NSBitmapImageRep {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(overlay.bounds.width)), pixelsHigh: Int(ceil(overlay.bounds.height)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        context.cgContext.translateBy(x: 0, y: CGFloat(bitmap.pixelsHigh))
        context.cgContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        NSColor.magenta.setFill()
        overlay.bounds.fill()
        overlay.draw(overlay.bounds)
        return bitmap
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let result = view as? T { return result }
        return view.subviews.lazy.compactMap { descendant(type, in: $0) }.first
    }
}

@MainActor
private final class MarkedTextInputCapture: NSObject, TerminalViewDelegate {
    var bytes: [UInt8] = []
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes.append(contentsOf: data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

private actor LayoutHost: TerminalHost {
    struct Grid: Equatable, Sendable { let columns: Int, rows: Int }
    let session: TerminalSession
    private var pending: CheckedContinuation<TerminalAttachment, Never>?
    private let stream: AsyncStream<PresentationUpdate>
    private let updates: AsyncStream<PresentationUpdate>.Continuation
    var waitingForAttachment: Bool { pending != nil }
    private(set) var lastGrid: Grid?
    private(set) var resizes: [Grid] = []
    init(session: TerminalSession) {
        self.session = session
        (stream, updates) = AsyncStream.makeStream()
    }
    func grantControl() {
        guard let pending else { return }
        pending.resume(returning: TerminalAttachment(terminalID: session.id, updates: stream))
        updates.yield(.control(true))
        self.pending = nil
    }
    func attach(_ id: TerminalSessionID) async -> TerminalAttachment {
        await withCheckedContinuation { pending = $0 }
    }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] { [session] }
    func detach(_ id: UUID) { updates.finish() }
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {
        let grid = Grid(columns: columns, rows: rows)
        resizes.append(grid)
        lastGrid = grid
    }
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.yield([session]) } }
}
#endif
