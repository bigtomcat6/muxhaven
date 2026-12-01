#if os(macOS)
import AppKit
import MuxHavenCore
import SwiftUI
import UniformTypeIdentifiers

enum SessionDragTransfer {
    static let contentType = UTType(exportedAs: "org.muxhaven.session-order", conformingTo: .data)

    static func provider(for id: TerminalSessionID, onEnd: @escaping @MainActor @Sendable () -> Void) -> NSItemProvider {
        let provider = SessionItemProvider(onEnd: onEnd)
        provider.registerDataRepresentation(forTypeIdentifier: contentType.identifier, visibility: .ownProcess) { complete in
            complete(Data(id.rawValue.uuidString.utf8), nil)
            return nil
        }
        return provider
    }
}

private final class SessionItemProvider: NSItemProvider, @unchecked Sendable {
    let onEnd: @MainActor @Sendable () -> Void
    init(onEnd: @escaping @MainActor @Sendable () -> Void) { self.onEnd = onEnd; super.init() }
    required init?(coder: NSCoder) { nil }
    deinit { let end = onEnd; Task { @MainActor in end() } }
}

struct SessionOrderDrop: DropDelegate {
    let model: AppModel
    var group: GroupKey? = nil
    var target: TerminalSessionID? = nil
    var height: CGFloat = 1

    func validateDrop(info: DropInfo) -> Bool {
        model.sessionDrag != nil && info.hasItemsConforming(to: [SessionDragTransfer.contentType])
    }
    func dropEntered(info: DropInfo) { updatePreview(info) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validDestination else { return DropProposal(operation: .forbidden) }
        updatePreview(info)
        return DropProposal(operation: .move)
    }
    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info), validDestination, let id = model.sessionDrag?.id else { return false }
        updatePreview(info)
        return model.acceptSessionDrop(id)
    }
    private func updatePreview(_ info: DropInfo) {
        guard validateDrop(info: info), let group else { return }
        model.previewSessionMove(to: group, relativeTo: target, after: info.location.y >= height / 2)
    }
    private var validDestination: Bool {
        guard let group else { return true }
        return model.canDropSession(to: group, relativeTo: target)
    }
}

private struct SessionDragSource: ViewModifier {
    let model: AppModel
    let session: TerminalSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var token: UUID?

    func body(content: Content) -> some View {
        content
            .onDrag {
                guard let id = model.beginSessionDrag(session.id) else { return NSItemProvider() }
                token = id
                return SessionDragTransfer.provider(for: session.id) { [weak model] in model?.cancelSessionDrag(id) }
            } preview: {
                ItemDragPreview(title: model.displayName(session), width: 220, harness: session.currentHarness)
            }
            .onDragSessionUpdated { session in
                if case .ended = session.phase, let id = token {
                    model.cancelSessionDrag(id)
                    token = nil
                }
            }
            .opacity(model.sessionDrag?.source == session.id ? 0.3 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.sessionDrag?.source == session.id)
    }
}

private struct SessionDropTarget: ViewModifier {
    let model: AppModel
    let group: GroupKey
    let target: TerminalSessionID?
    @State private var height: CGFloat = 32
    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .onDrop(of: [SessionDragTransfer.contentType], delegate: SessionOrderDrop(model: model, group: group, target: target, height: height))
    }
}

extension View {
    func sessionDragSource(model: AppModel, session: TerminalSession) -> some View {
        modifier(SessionDragSource(model: model, session: session))
    }
    func sessionDropTarget(model: AppModel, group: GroupKey, target: TerminalSessionID? = nil) -> some View {
        modifier(SessionDropTarget(model: model, group: group, target: target))
    }
}
#endif
