#if os(macOS)
import MuxHavenCore
import SwiftUI

struct ProjectOrderDrop: DropDelegate {
    let model: AppModel
    var target: GroupKey? = nil
    var height: CGFloat = 1

    func validateDrop(info: DropInfo) -> Bool {
        SessionOrderDrop(model: model).validateDrop(info: info) ||
        (model.projectDrag != nil && info.hasItemsConforming(to: [ProjectDragTransfer.contentType]))
    }

    func dropEntered(info: DropInfo) { updatePreview(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updatePreview(info)
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        if model.sessionDrag != nil { return SessionOrderDrop(model: model, group: target).performDrop(info: info) }
        guard validateDrop(info: info), let id = model.projectDrag?.id else { return false }
        updatePreview(info)
        // The active own-process drag already owns the source. Commit before AppKit releases
        // its provider, so end-of-drag cleanup cannot race an asynchronous payload read.
        return model.commitProjectDrag(id)
    }

    private func updatePreview(_ info: DropInfo) {
        if model.sessionDrag != nil {
            SessionOrderDrop(model: model, group: target).dropEntered(info: info)
            return
        }
        guard validateDrop(info: info), let target else { return }
        model.previewProjectMove(over: target, after: info.location.y >= height / 2)
    }
}
#endif
