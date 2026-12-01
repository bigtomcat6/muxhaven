#if os(macOS)
import AppKit
import QuartzCore
import SwiftUI

/// The sidebar column's show and hide motion.
enum SidebarRevealCurve {
    static let duration: TimeInterval = 0.22

    /// Ease-out without overshoot: a spring's overshoot would push the column past the window edge.
    static func value(from start: CGFloat, to target: CGFloat, elapsed: TimeInterval) -> CGFloat {
        let progress = min(max(elapsed / duration, 0), 1)
        return start + (target - start) * (1 - pow(1 - progress, 3))
    }
}

/// Moves `AppModel.sidebarReveal` on every display frame after `sidebarVisible` changes.
///
/// A SwiftUI animation cannot do this: `NSToolbar` applies a toolbar item's new width and moves
/// the window title at once, while the sidebar is still sliding. Advancing one plain value per
/// frame gives the column, the toolbar item and the title the same position on every frame, the
/// same way dragging the resize handle does (sidebar frame design §4).
struct SidebarRevealDriver: NSViewRepresentable {
    let model: AppModel
    let visible: Bool
    let reduceMotion: Bool

    func makeNSView(context: Context) -> DriverView {
        let view = DriverView()
        view.current = { [model] in model.sidebarReveal }
        view.apply = { [model] in model.sidebarReveal = $0 }
        return view
    }

    func updateNSView(_ view: DriverView, context: Context) {
        view.move(to: visible ? 1 : 0, animated: !reduceMotion)
    }

    final class DriverView: NSView {
        var current: () -> CGFloat = { 0 }
        var apply: (CGFloat) -> Void = { _ in }
        /// Retains this view until invalidated, so every path that ends the motion invalidates it.
        private var link: CADisplayLink?
        private var start: CGFloat = 0
        private var target: CGFloat = 0
        private var startTime: CFTimeInterval = 0

        func move(to newTarget: CGFloat, animated: Bool) {
            if link == nil ? current() == newTarget : target == newTarget { return }
            stop()
            guard animated, window?.isVisible == true else { return apply(newTarget) }
            start = current()
            target = newTarget
            startTime = CACurrentMediaTime()
            let link = displayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window == nil, link != nil else { return }
            stop()
            apply(target)
        }

        @objc private func tick() {
            let elapsed = CACurrentMediaTime() - startTime
            apply(SidebarRevealCurve.value(from: start, to: target, elapsed: elapsed))
            if elapsed >= SidebarRevealCurve.duration { stop() }
        }

        private func stop() {
            link?.invalidate()
            link = nil
        }
    }
}
#endif
