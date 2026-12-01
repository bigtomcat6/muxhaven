#if os(macOS)
import AppKit
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor @Suite(.serialized)
struct SidebarRevealTests {
    private let originX: CGFloat = 96

    @Test func controlsEndAtTheSidebarEdgeWhileThereIsRoom() {
        let layout = SidebarTitlebarLayout(originX: originX, sidebarEdge: 240)
        #expect(layout.width == 144)
        #expect(layout.trailingInset == 8)
        #expect(layout.showsDivider)
    }

    @Test func controlsArrangeNormallyOnceTheEdgeIsTooFarLeft() {
        for edge: CGFloat in [0, 100, originX + SidebarTitlebarLayout.compactWidth] {
            let layout = SidebarTitlebarLayout(originX: originX, sidebarEdge: edge)
            #expect(layout.width == SidebarTitlebarLayout.compactWidth)
            #expect(layout.trailingInset == 0)
            #expect(!layout.showsDivider)
        }
    }

    /// The toggle's trailing edge must not jump when alignment gives way to the normal arrangement.
    @Test func toggleMovesContinuouslyAsTheEdgeSweepsLeft() {
        var previous: CGFloat?
        for edge in stride(from: CGFloat(320), through: 0, by: -1) {
            let layout = SidebarTitlebarLayout(originX: originX, sidebarEdge: edge)
            let toggleEnd = originX + layout.width - layout.trailingInset
            if let previous { #expect(previous - toggleEnd <= 1 && previous >= toggleEnd) }
            previous = toggleEnd
        }
        #expect(previous == originX + SidebarTitlebarLayout.compactWidth)
    }

    @Test func controlsStayCompactUntilTheirOriginIsKnown() {
        let layout = SidebarTitlebarLayout(originX: nil, sidebarEdge: 240)
        #expect(layout.width == SidebarTitlebarLayout.compactWidth)
        #expect(!layout.showsDivider)
    }

    @Test func curveRunsFromStartToTargetWithoutOvershoot() {
        let duration = SidebarRevealCurve.duration
        #expect(SidebarRevealCurve.value(from: 1, to: 0, elapsed: 0) == 1)
        #expect(SidebarRevealCurve.value(from: 1, to: 0, elapsed: duration) == 0)
        #expect(SidebarRevealCurve.value(from: 1, to: 0, elapsed: duration * 2) == 0)
        var previous: CGFloat = 0
        for step in 0...20 {
            let value = SidebarRevealCurve.value(from: 0, to: 1, elapsed: duration * Double(step) / 20)
            #expect(value >= previous && value <= 1)
            previous = value
        }
        // An interrupted toggle continues from where the sidebar is.
        #expect(SidebarRevealCurve.value(from: 0.4, to: 1, elapsed: 0) == 0.4)
    }

    @Test func sidebarEdgeFollowsTheRevealedShareOfItsWidth() {
        let model = AppModel(host: DemoTerminalHost(seedDirectory: FileManager.default.temporaryDirectory), isDemo: true)
        model.sidebarWidth = 260
        #expect(model.sidebarEdge == 260)
        model.sidebarReveal = 0.5
        #expect(model.sidebarEdge == 130)
        model.sidebarReveal = 0
        #expect(model.sidebarEdge == 0)
    }

    /// While the toolbar lags, it centers the wider content over the item. Reporting that shifted
    /// position would widen the item further, which is what made the controls twitch.
    @Test func originIgnoresContentOverflowingALaggingToolbarItem() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let item = NSView(frame: NSRect(x: 96, y: 0, width: 80, height: 28))
        window.contentView?.addSubview(item)
        // SwiftUI's platform view host holds the reader, and both overflow the item evenly.
        let platformHost = NSView(frame: NSRect(x: -10, y: 0, width: 100, height: 28))
        item.addSubview(platformHost)
        let reader = WindowOriginReader.Reader(frame: platformHost.bounds)
        var reports: [CGFloat] = []
        reader.onChange = { reports.append($0) }
        platformHost.addSubview(reader)
        reader.report()
        try await Task.sleep(for: .milliseconds(20))
        #expect(reports.last == 96)
    }

    /// Without a window nothing can be animated, and Reduce Motion asks for no animation at all.
    @Test func driverAppliesTheTargetDirectlyWhenItCannotAnimate() {
        var reveal: CGFloat = 1
        var applied: [CGFloat] = []
        let view = SidebarRevealDriver.DriverView()
        view.current = { reveal }
        view.apply = { reveal = $0; applied.append($0) }
        view.move(to: 0, animated: true)
        #expect(applied == [0])
        view.move(to: 1, animated: false)
        #expect(applied == [0, 1])
        view.move(to: 1, animated: false)
        #expect(applied == [0, 1])
    }
}
#endif
