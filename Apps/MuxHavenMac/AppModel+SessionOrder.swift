#if os(macOS)
import Foundation
import MuxHavenCore

struct SessionOrderDrag: Equatable {
    let id: UUID
    let source: TerminalSessionID
    var group: GroupKey
    var order: [UUID]
    var committing = false
}

extension AppModel {
    var sessionSections: [GroupSection] {
        guard let sessionDrag, session(sessionDrag.source) != nil else { return sections }
        return SessionGrouping.keepingOrder(groupedSections(preview: sessionDrag), previousKeys: preferences.projectOrder)
    }

    func sessionOrderIdentity(_ session: TerminalSession) -> UUID {
        session.recordID?.rawValue ?? session.id.rawValue
    }

    func beginSessionDrag(_ source: TerminalSessionID) -> UUID? {
        guard sessionDrag?.committing != true, let group = store.entries[source]?.group,
              session(source) != nil else { return nil }
        projectDrag = nil
        let id = UUID()
        sessionDrag = SessionOrderDrag(id: id, source: source, group: group, order: completeSessionOrder(preferences.sessionOrder))
        return id
    }

    @discardableResult
    func previewSessionMove(to group: GroupKey, relativeTo target: TerminalSessionID?, after: Bool) -> Bool {
        guard canDropSession(to: group, relativeTo: target),
              var drag = sessionDrag, let source = session(drag.source) else { return false }
        if target == drag.source { return false }
        var order = completeSessionOrder(drag.order)
        let sourceKey = sessionOrderIdentity(source)
        order.removeAll { $0 == sourceKey }
        if let target {
            guard let targetSession = session(target), store.entries[target]?.group == group,
                  source.process.isLive == targetSession.process.isLive,
                  let index = order.firstIndex(of: sessionOrderIdentity(targetSession)) else { return false }
            order.insert(sourceKey, at: index + (after ? 1 : 0))
        } else {
            // A group header or empty group appends; hovering the same group keeps the slot.
            guard drag.group != group else { return false }
            let last = sections.first { $0.key == group }.map { source.process.isLive ? $0.sessions.last : $0.ended.last } ?? nil
            if let last, let member = session(last), let index = order.firstIndex(of: sessionOrderIdentity(member)) {
                order.insert(sourceKey, at: index + 1)
            } else { order.append(sourceKey) }
        }
        guard order != drag.order || group != drag.group else { return false }
        drag.order = order; drag.group = group
        sessionDrag = drag
        return true
    }

    func canDropSession(to group: GroupKey, relativeTo target: TerminalSessionID?) -> Bool {
        guard let drag = sessionDrag, !drag.committing, let source = session(drag.source),
              sections.contains(where: { $0.key == group }) else { return false }
        guard let target else { return true }
        if target == drag.source { return drag.group == group }
        guard let member = session(target) else { return false }
        return store.entries[target]?.group == group && source.process.isLive == member.process.isLive
    }

    func cancelSessionDrag(_ id: UUID) {
        if sessionDrag?.id == id, sessionDrag?.committing == false { sessionDrag = nil }
    }

    func commitSessionDrag(_ id: UUID) async -> Bool {
        guard let drag = sessionDrag, drag.id == id else { return false }
        sessionDrag?.committing = true
        defer { if sessionDrag?.id == id { sessionDrag = nil } }
        guard session(drag.source) != nil, sections.contains(where: { $0.key == drag.group }) else { return false }
        let previous = preferences.sessionOrder
        do {
            // Refuse an unsavable position before asking the Host to move membership.
            try commitSessionOrder(completeSessionOrder(drag.order))
            if store.entries[drag.source]?.group != drag.group {
                do { try await host.mutateMetadata(drag.source, mutation: .group(drag.group)) }
                catch {
                    try commitSessionOrder(previous)
                    throw error
                }
                if isDemo { store.move(drag.source, to: drag.group) }
                else { await refreshSessionCatalogue() }
            }
            sessionOrderError = nil
            return true
        } catch {
            sessionOrderError = Strings.sessionOrderSaveFailed
            return false
        }
    }

    private func completeSessionOrder(_ saved: [UUID]) -> [UUID] {
        var known = Set(saved)
        var order = saved
        for id in sections.flatMap({ $0.sessions + $0.ended }) {
            if let member = session(id) {
                let key = sessionOrderIdentity(member)
                if known.insert(key).inserted { order.append(key) }
            }
        }
        return order
    }
}
#endif
