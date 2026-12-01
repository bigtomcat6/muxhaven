#if os(macOS)
import AppKit
import QuartzCore
import SwiftUI

/// Caches the small glyphs once per appearance/size and animates only their presentation layer.
/// No animation frame changes observable model state or asks SwiftUI to lay out its parent.
@MainActor final class StatusSymbolRenderer {
    let layer = CALayer()
    private let glyph = CALayer()
    private struct Drawing: Hashable {
        let symbol: String
        let size: CGSize
        let color: CGColor
        let scale: CGFloat

        func hash(into hasher: inout Hasher) {
            hasher.combine(symbol)
            hasher.combine(size.width); hasher.combine(size.height)
            hasher.combine(CFHash(color)); hasher.combine(scale)
        }
    }
    /// Immutable rasters can be shared by separate layers. Bound retention across appearance,
    /// scale and glyph variants; active layers retain their own image after a cache eviction.
    private static var images: [Drawing: CGImage] = [:]
    private static var imageOrder: [Drawing] = []
    private static let animationEpoch = CACurrentMediaTime()
    private var drawing: Drawing?
    private var previousKind: StatusIndicatorSpec.Kind?
    private var motion = StatusIndicatorSpec.Motion.none

    init() { layer.addSublayer(glyph) }

    func update(spec: StatusIndicatorSpec, size: CGSize, color: NSColor, scale: CGFloat,
                visible: Bool, reduceMotion: Bool) {
        let bounce = StatusIndicatorSpec.bouncesOnEntry(previous: previousKind, current: spec)
        if previousKind != spec.kind { glyph.removeAnimation(forKey: "status-bounce") }
        previousKind = spec.kind
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard size.width > 0, size.height > 0 else {
            glyph.removeAllAnimations(); motion = .none
            return
        }
        let next = Drawing(symbol: spec.symbol, size: size, color: color.cgColor, scale: max(1, scale))
        if drawing != next {
            drawing = next
            glyph.removeAllAnimations(); motion = .none
            layer.bounds = CGRect(origin: .zero, size: size)
            glyph.frame = layer.bounds
            glyph.contentsScale = next.scale
            glyph.contents = cachedImage(next)
        }
        guard visible, !reduceMotion, !spec.isStale else {
            glyph.removeAllAnimations(); motion = .none
            return
        }
        let requested = spec.animates(windowVisible: true, reduceMotion: false) ? spec.motion : .none
        if motion != requested {
            glyph.removeAnimation(forKey: "status-motion")
            motion = requested
            if let animation = animation(for: requested) {
                start(animation, key: "status-motion", repeating: true)
            }
        }
        if bounce {
            let animation = CAKeyframeAnimation(keyPath: "transform.scale")
            animation.values = [1, 1.2, 0.92, 1.04, 1]
            animation.keyTimes = [0, 0.3, 0.6, 0.8, 1]
            animation.duration = 0.45
            start(animation, key: "status-bounce", repeating: false)
        }
    }

    private func start(_ animation: CAAnimation, key: String, repeating: Bool) {
        // Joining or resuming a continuous effect catches up to peers without a frame timer.
        // One-shot feedback belongs to the individual observed transition.
        animation.beginTime = glyph.convertTime(repeating ? Self.animationEpoch : CACurrentMediaTime(), from: nil)
        animation.repeatCount = repeating ? .infinity : 0
        // A compositor preference, not a guarantee of the actual display cadence.
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 30, preferred: 30)
        glyph.add(animation, forKey: key)
    }

    private func animation(for motion: StatusIndicatorSpec.Motion) -> CAAnimation? {
        switch motion {
        case .rotate:
            let animation = CABasicAnimation(keyPath: "transform.rotation.z")
            animation.fromValue = 0
            animation.toValue = -2 * Double.pi
            animation.duration = 1.2
            return animation
        case .breathe:
            let opacity = CABasicAnimation(keyPath: "opacity")
            opacity.fromValue = 0.45; opacity.toValue = 1
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.94; scale.toValue = 1.06
            let animation = CAAnimationGroup()
            animation.animations = [opacity, scale]
            animation.duration = 1.2
            animation.autoreverses = true
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            return animation
        case .none, .bounceOnEntry: return nil
        }
    }

    private func cachedImage(_ drawing: Drawing) -> CGImage? {
        if let image = Self.images[drawing] { return image }
        guard let image = symbolImage(drawing) else { return nil }
        if Self.imageOrder.count == 64 {
            Self.images.removeValue(forKey: Self.imageOrder.removeFirst())
        }
        Self.images[drawing] = image
        Self.imageOrder.append(drawing)
        return image
    }

    private func image(_ drawing: Drawing, draw: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(ceil(drawing.size.width * drawing.scale)),
                                      height: Int(ceil(drawing.size.height * drawing.scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: drawing.scale, y: drawing.scale)
        draw(context)
        return context.makeImage()
    }

    private func symbolImage(_ drawing: Drawing) -> CGImage? {
        let source: NSImage?
        if let asset = Strings.resources.url(forResource: drawing.symbol, withExtension: "svg") {
            source = NSImage(contentsOf: asset)
        } else {
            source = NSImage(systemSymbolName: drawing.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: drawing.size.height, weight: .regular))
        }
        guard let symbol = source else { return nil }
        return image(drawing) { context in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            defer { NSGraphicsContext.restoreGraphicsState() }
            let fit = min(drawing.size.width / symbol.size.width, drawing.size.height / symbol.size.height)
            let size = CGSize(width: symbol.size.width * fit, height: symbol.size.height * fit)
            symbol.draw(in: CGRect(x: (drawing.size.width - size.width) / 2,
                                   y: (drawing.size.height - size.height) / 2, width: size.width, height: size.height))
            context.setBlendMode(.sourceIn)
            context.setFillColor(drawing.color)
            context.fill(CGRect(origin: .zero, size: drawing.size))
        }
    }

}

/// Keeps animation eligibility local to the actual native view, including toolbar hosting views.
/// The SwiftUI visibility environment alone need not describe a toolbar's separate view tree.
final class StatusSymbolView: NSView {
    private let renderer = StatusSymbolRenderer()
    private var spec: StatusIndicatorSpec?
    private var reduceMotion = false
    private var allowsAnimation = true
    private var observers: [NSObjectProtocol] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = renderer.layer
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit { stopObserving() }

    func configure(spec: StatusIndicatorSpec, reduceMotion: Bool, allowsAnimation: Bool = true) {
        self.spec = spec; self.reduceMotion = reduceMotion; self.allowsAnimation = allowsAnimation
        refresh()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var contentIsVisible: Bool { !isHiddenOrHasHiddenAncestor && bounds.intersects(visibleRect) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeVisibility()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        observeVisibility()
    }

    override func layout() { super.layout(); refresh() }
    override func viewDidHide() { super.viewDidHide(); refresh() }
    override func viewDidUnhide() { super.viewDidUnhide(); refresh() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); refresh() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    func stopObserving() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    private func observeVisibility() {
        stopObserving()
        if let window {
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification] {
                observe(name, object: window)
            }
            // A list can reposition a row or its group without laying out the unchanged
            // symbol. Observe the whole clipping chain so a newly visible glyph resumes.
            var ancestor: NSView? = self
            while let view = ancestor {
                view.postsFrameChangedNotifications = true
                view.postsBoundsChangedNotifications = true
                observe(NSView.frameDidChangeNotification, object: view)
                observe(NSView.boundsDidChangeNotification, object: view)
                ancestor = view.superview
            }
        }
        refresh()
    }

    private func observe(_ name: Notification.Name, object: AnyObject) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        })
    }

    private func refresh() {
        guard let spec else { return }
        let visible = allowsAnimation && window?.isVisible == true && window?.isMiniaturized == false &&
            window?.occlusionState.contains(.visible) == true && contentIsVisible
        let color: NSColor = switch spec.tint {
        case .blue: .systemBlue
        case .orange: .systemOrange
        case .green: .systemGreen
        case .red: .systemRed
        case .secondary: .secondaryLabelColor
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            renderer.update(spec: spec, size: bounds.size, color: color,
                            scale: window?.backingScaleFactor ?? 2, visible: visible, reduceMotion: reduceMotion)
        }
    }
}

struct StatusSymbol: NSViewRepresentable {
    let spec: StatusIndicatorSpec
    let reduceMotion: Bool
    let windowIsVisible: Bool

    func makeNSView(context: Context) -> StatusSymbolView { StatusSymbolView(frame: .zero) }

    func updateNSView(_ view: StatusSymbolView, context: Context) {
        view.configure(spec: spec, reduceMotion: reduceMotion, allowsAnimation: windowIsVisible)
    }
}
#endif
