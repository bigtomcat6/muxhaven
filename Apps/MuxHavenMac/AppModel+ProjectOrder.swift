#if os(macOS)
import Foundation
import MuxHavenCore

struct ProjectOrderDrag: Equatable {
    let id: UUID
    let source: GroupKey
    var order: [GroupKey]
}

extension AppModel {
    var sidebarSections: [GroupSection] {
        guard let projectDrag else { return sessionSections }
        return SessionGrouping.keepingOrder(sessionSections, previousKeys: projectDrag.order)
    }

    func beginProjectDrag(_ source: GroupKey) -> UUID? {
        guard sessionDrag?.committing != true, sections.contains(where: { $0.key == source }) else { return nil }
        sessionDrag = nil
        var order = preferences.projectOrder
        for section in sections where !order.contains(section.key) { order.append(section.key) }
        let id = UUID()
        projectDrag = ProjectOrderDrag(id: id, source: source, order: order)
        return id
    }

    @discardableResult
    func previewProjectMove(over target: GroupKey, after: Bool) -> Bool {
        guard var drag = projectDrag, drag.source != target,
              sections.contains(where: { $0.key == drag.source }),
              sections.contains(where: { $0.key == target }) else { return false }
        for key in preferences.projectOrder where !drag.order.contains(key) { drag.order.append(key) }
        guard let order = projectOrder(moving: drag.source, relativeTo: target, after: after, in: drag.order),
              order != drag.order else { return false }
        drag.order = order
        projectDrag = drag
        return true
    }

    @discardableResult
    func commitProjectDrag(_ id: UUID) -> Bool {
        guard let drag = projectDrag, drag.id == id else { return false }
        defer { cancelProjectDrag(id) }
        guard sections.contains(where: { $0.key == drag.source }) else { return false }
        var order = drag.order
        for key in preferences.projectOrder where !order.contains(key) { order.append(key) }
        guard order != preferences.projectOrder else { return true }
        return saveProjectOrder(order)
    }

    func cancelProjectDrag(_ id: UUID) {
        if projectDrag?.id == id { projectDrag = nil }
    }

    /// Changes only project positions; session membership, selection and processes stay intact.
    @discardableResult
    func moveProject(_ source: GroupKey, relativeTo target: GroupKey, after: Bool) -> Bool {
        let visible = sections.map(\.key)
        guard source != target, visible.contains(source), visible.contains(target) else { return false }
        var order = preferences.projectOrder
        for key in visible where !order.contains(key) { order.append(key) }
        guard let proposed = projectOrder(moving: source, relativeTo: target, after: after, in: order),
              proposed != preferences.projectOrder else { return false }
        return saveProjectOrder(proposed)
    }

    private func projectOrder(moving source: GroupKey, relativeTo target: GroupKey, after: Bool, in keys: [GroupKey]) -> [GroupKey]? {
        var order = keys.filter { $0 != source }
        guard let index = order.firstIndex(of: target) else { return nil }
        order.insert(source, at: after ? index + 1 : index)
        return order
    }

    private func saveProjectOrder(_ order: [GroupKey]) -> Bool {
        do {
            try commitProjectOrder(order)
            projectOrderError = nil
            return true
        } catch {
            projectOrderError = Strings.projectOrderSaveFailed
            return false
        }
    }
}
#endif
