#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI
import UniformTypeIdentifiers

enum ProjectDragTransfer {
    static let contentType = UTType(exportedAs: "org.muxhaven.project-order", conformingTo: .data)

    static func provider(for key: GroupKey, onEnd: (@MainActor @Sendable () -> Void)? = nil) -> NSItemProvider {
        let provider = ProjectItemProvider(onEnd: onEnd)
        if let data = try? JSONEncoder().encode(key) {
            provider.registerDataRepresentation(forTypeIdentifier: contentType.identifier, visibility: .ownProcess) { complete in
                complete(data, nil)
                return nil
            }
        }
        return provider
    }
}

/// AppKit releases the provider when the drag ends, including cancelled drags.
private final class ProjectItemProvider: NSItemProvider, @unchecked Sendable {
    private let onEnd: (@MainActor @Sendable () -> Void)?

    init(onEnd: (@MainActor @Sendable () -> Void)?) {
        self.onEnd = onEnd
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let onEnd { Task { @MainActor in onEnd() } }
    }
}

struct SidebarProjectHeader: View {
    let model: AppModel
    let key: GroupKey
    let iconColumnWidth: CGFloat
    let iconSpacing: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var size = CGSize(width: 180, height: 20)
    @State private var dragToken: UUID?

    var body: some View {
        let isCollapsed = model.collapsedGroups.contains(key)
        HStack(spacing: 4) {
            Button {
                if isCollapsed { model.collapsedGroups.remove(key) }
                else { model.collapsedGroups.insert(key) }
            } label: {
                HStack(spacing: iconSpacing) {
                    ProjectFolderIcon(open: !isCollapsed)
                        .foregroundStyle(.secondary)
                        .frame(width: iconColumnWidth)
                    // The chevron follows the title (sidebar frame design §3).
                    HStack(spacing: 4) {
                        Text(model.groupTitle(key)).fontWeight(.semibold).lineLimit(1)
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if model.isMuted(key) { MutedMark() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.groupTitle(key))
            .accessibilityHint(isCollapsed ? Strings.expand : Strings.collapse)
            .help(Strings.reorderProjectsHelp)
            Button {
                model.showLaunchPanel(group: key)
            } label: {
                // As wide as a session row's status symbol, so both share the trailing column.
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Strings.newSessionHereMenu)
            .accessibilityLabel(Strings.newSessionHereMenu)
        }
        .treeGuide(isCollapsed ? nil : .belowFolder, iconColumnWidth: iconColumnWidth)
        .contextMenu { GroupActions(model: model, key: key) }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .onDrag {
            guard let id = model.beginProjectDrag(key) else { return NSItemProvider() }
            dragToken = id
            return ProjectDragTransfer.provider(for: key) { [weak model] in
                model?.cancelProjectDrag(id)
            }
        } preview: {
            ItemDragPreview(title: model.groupTitle(key), symbol: key.symbolName, width: size.width)
        }
        .onDragSessionUpdated { session in
            if case .ended = session.phase, let id = dragToken {
                model.cancelProjectDrag(id)
                dragToken = nil
            }
        }
        .opacity(model.projectDrag?.source == key ? 0.3 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.projectDrag?.source == key)
        .onDrop(of: [ProjectDragTransfer.contentType, SessionDragTransfer.contentType], delegate: ProjectOrderDrop(
            model: model, target: key, height: size.height
        ))
    }
}

extension View {
    /// Draws the dashed tree line joining an expanded project's folder to its rows (sidebar frame
    /// design §3). The trunk runs under the folder's center; a branch reaches toward a row's icon
    /// at `indent`. The row is stretched to the list's row height so consecutive segments meet.
    func treeGuide(_ segment: TreeGuide.Segment?, iconColumnWidth: CGFloat, indent: CGFloat = 0) -> some View {
        frame(maxHeight: .infinity)
            .background(alignment: .leading) {
                if let segment {
                    TreeGuide(segment: segment, trunkX: (iconColumnWidth / 2).rounded(.down) + 0.5,
                              branchEnd: indent - 2)
                        .frame(width: max(iconColumnWidth, indent))
                }
            }
    }
}

struct TreeGuide: View {
    enum Segment {
        /// From below the header's folder to the bottom of the header row.
        case belowFolder
        /// Through a row that has more rows after it, branching to it (├).
        case branch
        /// From the top of the last row, turning into it (└).
        case lastBranch
    }

    let segment: Segment
    /// The trunk's center, on a pixel center so the 1 pt line stays sharp.
    let trunkX: CGFloat
    let branchEnd: CGFloat
    /// One dash and one gap. Sidebar rows are whole multiples of it, so a row that starts a
    /// period ends one and the trunk looks even across rows.
    private static let period: CGFloat = 4

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            let middle = (height / 2).rounded()
            let (top, bottom): (CGFloat, CGFloat) = switch segment {
            case .belowFolder: (middle + 9, height)
            case .branch: (0, height)
            // One past the middle, so a dash meets the branch at the corner.
            case .lastBranch: (0, middle + 1)
            }
            // The header's segment starts mid-pattern so that it ends on a period boundary.
            let length = bottom - top
            let phase = segment == .belowFolder
                ? (Self.period - length.truncatingRemainder(dividingBy: Self.period))
                    .truncatingRemainder(dividingBy: Self.period)
                : 0
            let style = { (phase: CGFloat) in
                StrokeStyle(lineWidth: 1, dash: [Self.period / 2, Self.period / 2], dashPhase: phase)
            }
            Path { path in
                path.move(to: CGPoint(x: trunkX, y: top))
                path.addLine(to: CGPoint(x: trunkX, y: bottom))
            }
            .stroke(.tertiary, style: style(phase))
            if segment != .belowFolder, branchEnd > trunkX {
                // Starts on the trunk's own pixel column, so its first dash forms the corner.
                Path { path in
                    path.move(to: CGPoint(x: trunkX - 0.5, y: middle + 0.5))
                    path.addLine(to: CGPoint(x: branchEnd, y: middle + 0.5))
                }
                .stroke(.tertiary, style: style(0))
            }
        }
        .accessibilityHidden(true)
    }
}

/// A folder drawn closed or open. SF Symbols has no open folder, so both states are drawn here
/// with the same stroke to keep the switch from jumping.
private struct ProjectFolderIcon: View {
    let open: Bool

    var body: some View {
        FolderOutline(open: open)
            .stroke(.foreground, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
            .frame(width: 16, height: 13)
            .accessibilityHidden(true)
    }
}

private struct FolderOutline: Shape {
    let open: Bool

    /// Points on a 16 × 13 grid, scaled to the frame.
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 16, sy = rect.height / 13
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
        var path = Path()
        // Back panel with its tab.
        path.move(to: p(1, open ? 12 : 10.6))
        path.addLine(to: p(1, 2.4))
        path.addQuadCurve(to: p(2.4, 1), control: p(1, 1))
        path.addLine(to: p(5.4, 1))
        path.addLine(to: p(6.9, 2.5))
        if open {
            path.addLine(to: p(12.4, 2.5))
            path.addQuadCurve(to: p(13.8, 3.9), control: p(13.8, 2.5))
            path.addLine(to: p(13.8, 5.4))
            // Front flap, tipped forward.
            path.move(to: p(1, 12))
            path.addLine(to: p(13.2, 12))
            path.addLine(to: p(15.4, 5.4))
            path.addLine(to: p(3.6, 5.4))
            path.closeSubpath()
        } else {
            path.addLine(to: p(13.6, 2.5))
            path.addQuadCurve(to: p(15, 3.9), control: p(15, 2.5))
            path.addLine(to: p(15, 10.6))
            path.addQuadCurve(to: p(13.6, 12), control: p(15, 12))
            path.addLine(to: p(2.4, 12))
            path.addQuadCurve(to: p(1, 10.6), control: p(1, 12))
            // Front panel's top edge.
            path.move(to: p(1, 4.6))
            path.addLine(to: p(15, 4.6))
        }
        return path
    }
}
#endif
