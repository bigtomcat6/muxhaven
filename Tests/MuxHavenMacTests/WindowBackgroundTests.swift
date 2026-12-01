#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftTerm
import SwiftUI
import Testing
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct WindowBackgroundTests {
    @Test func transparencyFollowsTheDisplayedTerminal() async throws {
        _ = NSApplication.shared
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let backdrop = NSHostingView(rootView: WindowTranslucency(enabled: true))
        backdrop.frame = content.bounds
        content.addSubview(backdrop)
        let window = makeWindow(content)
        defer { window.close() }
        try await settle(content)

        // A translucent terminal profile must not make Home or Settings transparent.
        #expect(window.isOpaque)
        #expect(window.backgroundColor.alphaComponent == 1)

        let terminal = TerminalContainerView(terminal: TerminalView(frame: .zero))
        terminal.frame = NSRect(x: 200, y: 0, width: 500, height: 500)
        content.addSubview(terminal)
        try await settle(content)
        #expect(!window.isOpaque)
        #expect(window.backgroundColor.alphaComponent == 0)

        terminal.removeFromSuperview()
        try await settle(content)
        #expect(window.isOpaque)
        #expect(window.backgroundColor.alphaComponent == 1)

        // Reopening a terminal restores transparency without recreating the window.
        content.addSubview(terminal)
        try await settle(content)
        #expect(!window.isOpaque)
        backdrop.rootView = WindowTranslucency(enabled: false)
        try await settle(content)
        #expect(window.isOpaque)
    }

    @Test func backdropCoversTheTitleBar() async throws {
        _ = NSApplication.shared
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let page = NSHostingView(rootView: ContentView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        defer { window.close() }
        try await settle(page)

        // The title bar hides its own background, so a transparent window shows only this backdrop there.
        #expect(page.safeAreaInsets.top > 0)
        let backdrop = try #require(windowBackdrop(in: page))
        // Window coordinates grow upward; the hosting view's are flipped.
        #expect(backdrop.convert(backdrop.bounds, to: nil).maxY == page.bounds.height)

        // The Terminal profile decides this in the app; force it so the test ignores user settings.
        backdrop.enabled = true
        let bitmap = try #require(page.bitmapImageRepForCachingDisplay(in: page.bounds))
        page.cacheDisplay(in: page.bounds, to: bitmap)
        let titleBarPixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: 10))
        #expect(titleBarPixel.alphaComponent > 0.99)

        // Dragging the window keeps working: the title bar stays above the backdrop for mouse events.
        let frameView = try #require(page.superview)
        let titleBarPoint = NSPoint(x: frameView.bounds.midX, y: frameView.bounds.maxY - 10)
        let hit = try #require(frameView.hitTest(titleBarPoint))
        #expect(!hit.isDescendant(of: page))
    }

    @Test func nightSlatePaintsTheChrome() async throws {
        _ = NSApplication.shared
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let backdrop = NSHostingView(rootView: WindowTranslucency(enabled: false, theme: .nightSlate))
        backdrop.frame = content.bounds
        content.addSubview(backdrop)
        let window = makeWindow(content)
        defer { window.close() }
        try await settle(content)
        #expect(window.isOpaque)
        #expect(window.backgroundColor == NightSlate.chrome)

        backdrop.rootView = WindowTranslucency(enabled: false, theme: .terminalApp)
        try await settle(content)
        #expect(window.backgroundColor == .windowBackgroundColor)
    }

    @Test(arguments: [TerminalProcessState.running, .interrupted], [ColorScheme.light, .dark])
    func unavailableScreenPaintsAnOpaqueBackground(process: TerminalProcessState, scheme: ColorScheme) async throws {
        _ = NSApplication.shared
        // This synthetic session is absent from the demo Host, so attachment fails.
        let session = TerminalSession(title: "Unavailable", workingDirectory: "/tmp", harness: .shell, process: process)
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        model.apply([session])
        let page = NSHostingView(rootView: SessionPageView(model: model, terminalID: session.id)
            .environment(\.colorScheme, scheme))
        page.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        let window = makeWindow(page)
        window.isOpaque = false
        window.backgroundColor = .clear
        defer { window.close() }
        for _ in 0..<50 {
            try await settle(page)
            if !containsTerminal(page) { break }
        }

        // An invisible attachment must not leave a hole in the window backdrop.
        #expect(!containsTerminal(page))
        let bitmap = try #require(page.bitmapImageRepForCachingDisplay(in: page.bounds))
        page.cacheDisplay(in: page.bounds, to: bitmap)
        let pixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide - 20, y: 20)?.usingColorSpace(.sRGB))
        #expect(pixel.alphaComponent > 0.99)
        // Check the appearance without depending on the display's color conversion.
        let brightness = (pixel.redComponent + pixel.greenComponent + pixel.blueComponent) / 3
        #expect(scheme == .light ? brightness > 0.5 : brightness < 0.5)
    }

    private func makeWindow(_ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        return window
    }

    private func settle(_ content: NSView) async throws {
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
        content.layoutSubtreeIfNeeded()
    }

    private func windowBackdrop(in view: NSView) -> WindowTranslucency.WindowBackdrop? {
        if let backdrop = view as? WindowTranslucency.WindowBackdrop { return backdrop }
        return view.subviews.lazy.compactMap(windowBackdrop).first
    }

    private func containsTerminal(_ view: NSView) -> Bool {
        view is TerminalContainerView || view.subviews.contains(where: containsTerminal)
    }
}
#endif
