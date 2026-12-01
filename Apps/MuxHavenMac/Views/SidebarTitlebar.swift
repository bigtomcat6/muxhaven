#if os(macOS)
import AppKit
import SwiftUI

/// Home beside the window buttons and the sidebar toggle at the sidebar's trailing edge
/// (sidebar frame design §4). The item ends at the sidebar's edge, marked by a divider, so the title
/// starts past it; when the edge leaves too little room the controls sit side by side instead.
struct SidebarTitlebarItem: ToolbarContent {
    let model: AppModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            SidebarTitlebarControls(model: model)
        }
        .sharedBackgroundVisibility(.hidden)
    }
}

/// Places the title bar controls relative to the sidebar's trailing edge.
struct SidebarTitlebarLayout {
    /// Home and the toggle, 30 pt each, side by side.
    static let compactWidth: CGFloat = 68
    /// The toggle's distance inside the edge, matching the sidebar's content padding.
    private static let edgeInset: CGFloat = 8

    let width: CGFloat
    let trailingInset: CGFloat
    let showsDivider: Bool

    /// - Parameter originX: Where the toolbar placed the item, in window coordinates.
    init(originX: CGFloat?, sidebarEdge: CGFloat) {
        let available = originX.map { sidebarEdge - $0 } ?? 0
        width = max(Self.compactWidth, available)
        // Shrinks with the last few points, so the toggle stops moving without a jump.
        trailingInset = min(Self.edgeInset, width - Self.compactWidth)
        showsDivider = available >= Self.compactWidth + Self.edgeInset
    }
}

private struct SidebarTitlebarControls: View {
    let model: AppModel
    /// Where the toolbar placed this item, in window coordinates.
    @State private var originX: CGFloat?

    var body: some View {
        let layout = SidebarTitlebarLayout(originX: originX, sidebarEdge: model.sidebarEdge)
        HStack(spacing: 0) {
            Button {
                model.goHome()
            } label: {
                Image(systemName: "square.grid.2x2")
            }
            .buttonStyle(TitlebarIconStyle(selected: model.route == .home))
            .help(Strings.home)
            .accessibilityLabel(Strings.home)
            .accessibilityIdentifier("sidebar-home")
            Spacer(minLength: 8)
            Button {
                model.sidebarVisible.toggle()
            } label: {
                Image(systemName: "sidebar.left")
            }
            .buttonStyle(TitlebarIconStyle(selected: false))
            .help(model.sidebarVisible ? Strings.hideSidebar : Strings.showSidebar)
            .accessibilityLabel(model.sidebarVisible ? Strings.hideSidebar : Strings.showSidebar)
        }
        .padding(.trailing, layout.trailingInset)
        .frame(width: layout.width)
        .overlay(alignment: .trailing) {
            if layout.showsDivider {
                // Centered on the edge, continuing the line the resize handle draws below.
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 1, height: 16)
                    .offset(x: 0.5)
                    .accessibilityHidden(true)
            }
        }
        .background(WindowOriginReader { originX = $0 })
    }
}

private struct TitlebarIconStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14))
            .foregroundStyle(selected ? .primary : .secondary)
            .frame(width: 30, height: 28)
            .background(Capsule().fill(selected || configuration.isPressed ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.quinary)))
            .contentShape(Capsule())
    }
}

/// Reports a view's leading edge in window coordinates. The report is deferred because it is
/// read during layout, where changing SwiftUI state is not allowed.
///
/// It also keeps the toolbar current: left alone, `NSToolbar` applies an item's new width several
/// frames late and can miss the last change of a continuous resize, leaving the item out of place.
struct WindowOriginReader: NSViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> Reader { Reader() }

    func updateNSView(_ view: Reader, context: Context) {
        view.onChange = onChange
        view.report()
        view.scheduleToolbarLayout()
    }

    final class Reader: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var reported: CGFloat?
        private var layoutScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        func report() {
            guard window != nil else { return }
            // Measures the toolbar item, not this view: SwiftUI hosts this view in a platform view
            // inside the item, and centers content wider than an item the toolbar has not resized
            // yet. Reporting that shifted position would widen the item further, and the feedback
            // made the controls twitch while the sidebar showed.
            let item = superview?.superview ?? self
            let x = item.convert(item.bounds, to: nil).minX
            guard x != reported else { return }
            reported = x
            DispatchQueue.main.async { [onChange] in onChange?(x) }
        }

        /// Deferred because this runs inside SwiftUI's update, which must not lay out reentrantly.
        func scheduleToolbarLayout() {
            guard !layoutScheduled else { return }
            layoutScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.layoutScheduled = false
                self?.layOutToolbar()
            }
        }

        /// Marks every view up to the title bar container as stale, so the toolbar measures this
        /// item again; a plain `layoutIfNeeded()` still left about one toggle in fifty out of place.
        private func layOutToolbar() {
            guard let window, let themeFrame = window.contentView?.superview else { return }
            var view: NSView = self
            while let parent = view.superview, parent !== themeFrame {
                parent.invalidateIntrinsicContentSize()
                parent.needsLayout = true
                view = parent
            }
            view.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()
        }
    }
}

/// The draggable trailing edge of the sidebar. The line separates the sidebar from full-width
/// pages; Night Slate's card separates them already.
struct SidebarResizeHandle: View {
    @Binding var width: CGFloat
    let showsLine: Bool
    @State private var startWidth: CGFloat?

    var body: some View {
        Color.clear
            .frame(width: 8)
            .overlay {
                if showsLine { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1) }
            }
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = startWidth ?? width
                    startWidth = start
                    let range = AppModel.sidebarWidths
                    width = min(max(start + drag.translation.width, range.lowerBound), range.upperBound)
                }
                .onEnded { _ in startWidth = nil })
            .offset(x: 4)
            .accessibilityHidden(true)
    }
}
#endif
