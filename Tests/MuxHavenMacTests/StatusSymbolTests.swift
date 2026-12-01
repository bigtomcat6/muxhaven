#if os(macOS)
import AppKit
import QuartzCore
import MuxHavenCore
import Testing
@testable import MuxHavenMac

/// Exercises the animation boundary: cached content and layer effects, without a display timer
/// updating SwiftUI state. Native window occlusion still needs an interactive check.
@MainActor struct StatusSymbolTests {
    private func spec(_ label: StatusLabel) throws -> StatusIndicatorSpec {
        try #require(StatusIndicatorSpec.make(label: label, process: .running))
    }

    private func update(_ renderer: StatusSymbolRenderer, _ label: StatusLabel,
                        visible: Bool = true, reduceMotion: Bool = false) throws {
        renderer.update(spec: try spec(label), size: CGSize(width: 14, height: 14),
                        color: .systemBlue, scale: 2, visible: visible, reduceMotion: reduceMotion)
    }

    private func glyph(_ renderer: StatusSymbolRenderer) throws -> CALayer {
        try #require(renderer.layer.sublayers?.first)
    }

    private func phaseDistance(_ a: CAAnimation, _ b: CAAnimation) -> Double {
        let sample = CACurrentMediaTime() + 0.1
        let period = a.duration * (a.autoreverses ? 2 : 1)
        let first = (sample - a.beginTime + a.timeOffset).truncatingRemainder(dividingBy: period) / period
        let second = (sample - b.beginTime + b.timeOffset).truncatingRemainder(dividingBy: period) / period
        let distance = abs(first - second)
        return min(distance, 1 - distance)
    }

    @Test func workingRotatesACachedRetinaRingWithoutAnimatingItsContainer() throws {
        let renderer = StatusSymbolRenderer()
        try update(renderer, .working(since: nil))
        let glyph = try glyph(renderer)
        let animation = try #require(glyph.animation(forKey: "status-motion") as? CABasicAnimation)
        #expect(animation.keyPath == "transform.rotation.z")
        #expect(animation.repeatCount == .infinity)
        let content = try #require(glyph.contents)
        let image = content as! CGImage
        #expect(image.width == 28 && image.height == 28)
        #expect(renderer.layer.animationKeys() == nil)
    }

    @Test func identicalGlyphsShareTheSameRasterWhileScaleAndColorRemainDistinct() throws {
        let first = StatusSymbolRenderer(), second = StatusSymbolRenderer(), other = StatusSymbolRenderer()
        try update(first, .working(since: nil))
        try update(second, .working(since: nil))
        let a = try #require(try glyph(first).contents) as! CGImage
        let b = try #require(try glyph(second).contents) as! CGImage
        #expect(a === b)
        other.update(spec: try spec(.working(since: nil)), size: CGSize(width: 14, height: 14),
                     color: .systemOrange, scale: 2, visible: true, reduceMotion: false)
        let c = try #require(try glyph(other).contents) as! CGImage
        #expect(a !== c)
        other.update(spec: try spec(.working(since: nil)), size: CGSize(width: 14, height: 14),
                     color: .systemBlue, scale: 1, visible: true, reduceMotion: false)
        let d = try #require(try glyph(other).contents) as! CGImage
        #expect(a !== d)
        #expect(d.width == 14 && d.height == 14)
    }

    @Test func lateArrivalsAndResumedIconsJoinTheirPeersAnimationPhase() throws {
        for label: StatusLabel in [.working(since: nil), .retrying(since: nil), .waiting(since: nil, stale: false)] {
            let first = StatusSymbolRenderer(), second = StatusSymbolRenderer()
            // Native views own both renderers while their layers are being compared.
            defer { withExtendedLifetime((first, second)) {} }
            try update(first, label)
            let original = try #require(try glyph(first).animation(forKey: "status-motion"))
            // Keep unhosted test layers in one run-loop turn; native playback is verified
            // separately in an actual window. An idle commit can discard unhosted animations.
            Thread.sleep(forTimeInterval: 0.02)
            try update(second, label)
            let joined = try #require(try glyph(second).animation(forKey: "status-motion"))
            #expect(phaseDistance(joined, original) < 0.0001)
            try update(first, label, visible: false)
            try update(first, label)
            let resumed = try #require(try glyph(first).animation(forKey: "status-motion"))
            #expect(phaseDistance(resumed, original) < 0.0001)
        }
    }

    @Test func distributedResourcesIncludeLucideGlyphAndLicense() throws {
        let svg = try #require(Strings.resources.url(forResource: "lucide-loader-circle", withExtension: "svg"))
        #expect(NSImage(contentsOf: svg) != nil)
        let license = try #require(Strings.resources.url(forResource: "Lucide-LICENSE", withExtension: "txt"))
        #expect(try Data(contentsOf: license).count > 500)
    }

    @Test func catalogueAndElapsedUpdatesDoNotRestartContinuousMotion() throws {
        let renderer = StatusSymbolRenderer()
        try update(renderer, .working(since: nil))
        let glyph = try glyph(renderer)
        let first = try #require(glyph.animation(forKey: "status-motion"))
        try update(renderer, .working(since: Date(timeIntervalSince1970: 120)))
        let second = try #require(glyph.animation(forKey: "status-motion"))
        #expect(first.beginTime > 0)
        #expect(second.beginTime == first.beginTime)
    }

    @Test func visibilityAndReduceMotionStopAndResumeTheEffect() throws {
        let renderer = StatusSymbolRenderer()
        try update(renderer, .working(since: nil))
        let glyph = try glyph(renderer)
        #expect(glyph.animation(forKey: "status-motion") != nil)
        try update(renderer, .working(since: nil), visible: false)
        #expect(glyph.animationKeys() == nil)
        #expect(glyph.contents != nil)
        try update(renderer, .working(since: nil))
        #expect(glyph.animation(forKey: "status-motion") != nil)
        try update(renderer, .working(since: nil), reduceMotion: true)
        #expect(glyph.animationKeys() == nil)
        try update(renderer, .working(since: nil))
        #expect(glyph.animation(forKey: "status-motion") != nil)
    }

    @Test func staleWaitingKeepsItsGlyphAndStopsBreathing() throws {
        let renderer = StatusSymbolRenderer()
        try update(renderer, .waiting(since: nil, stale: false))
        let glyph = try glyph(renderer)
        #expect(glyph.animation(forKey: "status-motion") != nil)
        try update(renderer, .waiting(since: nil, stale: true))
        #expect(glyph.animationKeys() == nil)
        #expect(glyph.contents != nil)
    }

    @Test func changingStatusReplacesTheEffectAndEndedStatusStopsIt() throws {
        let renderer = StatusSymbolRenderer()
        try update(renderer, .working(since: nil))
        let glyph = try glyph(renderer)
        try update(renderer, .retrying(since: nil))
        let rotation = try #require(glyph.animation(forKey: "status-motion") as? CABasicAnimation)
        #expect(rotation.keyPath == "transform.rotation.z")
        try update(renderer, .waiting(since: nil, stale: false))
        let breathing = try #require(glyph.animation(forKey: "status-motion") as? CAAnimationGroup)
        #expect(breathing.animations?.contains { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" } == true)
        try update(renderer, .cancelled(stale: false))
        #expect(glyph.animationKeys() == nil)
    }

    @Test func breathingPropertiesAnimateForTheWholeCycle() throws {
        let renderer = StatusSymbolRenderer()
        try update(renderer, .waiting(since: nil, stale: false))
        let animation = try #require(try glyph(renderer).animation(forKey: "status-motion") as? CAAnimationGroup)
        let properties = try #require(animation.animations)
        #expect(properties.allSatisfy { $0.duration == animation.duration && $0.duration > 0 })
    }

    @Test func completionBouncesOnlyOnceAfterAnObservedTransition() throws {
        let renderer = StatusSymbolRenderer()
        try update(renderer, .completed(stale: false))
        let glyph = try glyph(renderer)
        #expect(glyph.animationKeys() == nil)
        try update(renderer, .working(since: nil))
        try update(renderer, .completed(stale: false))
        let bounce = try #require(glyph.animation(forKey: "status-bounce"))
        #expect(bounce.repeatCount == 0)
        try update(renderer, .completed(stale: false))
        #expect(glyph.animation(forKey: "status-bounce")?.beginTime == bounce.beginTime)
        try update(renderer, .completed(stale: false), visible: false)
        #expect(glyph.animationKeys() == nil)
        try update(renderer, .completed(stale: false))
        #expect(glyph.animationKeys() == nil)
    }

    @Test func hiddenOrReducedMotionTransitionsNeverReplayABounce() throws {
        for reduced in [false, true] {
            let renderer = StatusSymbolRenderer()
            try update(renderer, .working(since: nil))
            try update(renderer, .failed(stale: false), visible: reduced, reduceMotion: reduced)
            #expect(try glyph(renderer).animationKeys() == nil)
            try update(renderer, .failed(stale: false))
            #expect(try glyph(renderer).animationKeys() == nil)
        }
    }

    @Test func detachedSymbolDoesNotAnimateOrConsumeItsButtonsMouseEvents() throws {
        let view = StatusSymbolView(frame: NSRect(x: 0, y: 0, width: 14, height: 14))
        view.configure(spec: try spec(.working(since: nil)), reduceMotion: false)
        #expect(view.layer?.sublayers?.first?.animationKeys() == nil)
        #expect(view.hitTest(NSPoint(x: 7, y: 7)) == nil)
    }

    @Test func scrollingTheGlyphOutOfTheClipViewMakesItIneligible() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 1000))
        scroll.documentView = document
        let view = StatusSymbolView(frame: NSRect(x: 0, y: 0, width: 14, height: 14))
        document.addSubview(view)
        #expect(view.contentIsVisible)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        #expect(!view.contentIsVisible)
        scroll.contentView.scroll(to: .zero)
        #expect(view.contentIsVisible)
    }

    @Test func movingAnAncestorBackIntoViewResumesBothGroupedRings() throws {
        _ = NSApplication.shared
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 250))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 1000))
        scroll.documentView = document
        let window = VisibleStatusTestWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }
        let first = StatusSymbolView(frame: NSRect(x: 10, y: 400, width: 14, height: 14))
        document.addSubview(first)
        let group = NSView(frame: NSRect(x: 0, y: 40, width: 100, height: 100))
        document.addSubview(group)
        let grouped = [10.0, 45.0].map { y in
            let view = StatusSymbolView(frame: NSRect(x: 10, y: y, width: 14, height: 14))
            group.addSubview(view)
            return view
        }
        for view in [first] + grouped {
            view.configure(spec: try spec(.working(since: nil)), reduceMotion: false)
        }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 350))
        let independentGlyph = try #require(first.layer?.sublayers?.first)
        let original = try #require(independentGlyph.animation(forKey: "status-motion"))
        for view in grouped {
            #expect(!view.contentIsVisible)
            #expect(view.layer?.sublayers?.first?.animation(forKey: "status-motion") == nil)
        }

        // A native ancestor can move without relaying layout to its unchanged descendants.
        group.setFrameOrigin(NSPoint(x: 0, y: 430))
        for view in grouped {
            #expect(view.contentIsVisible)
            #expect(view.layer?.sublayers?.first?.animation(forKey: "status-motion") != nil)
        }
        #expect(independentGlyph.animation(forKey: "status-motion")?.beginTime == original.beginTime)
    }
}

/// Supplies only WindowServer visibility, which command-line test runners cannot establish.
/// The scroll view, ancestor geometry, clipping and status layers remain native objects.
@MainActor private final class VisibleStatusTestWindow: NSWindow {
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}
#endif
