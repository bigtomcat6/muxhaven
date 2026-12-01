#if os(macOS)
import AppKit
import MuxHavenCore

extension AppModel {
    func windowTitle(for route: Route) -> String {
        switch route {
        case .home: return Strings.home
        case .settings: return Strings.settings
        case .session(let id): return session(id).map(displayName) ?? Strings.home
        }
    }

    /// Home carries a running and needs-you summary; a session carries its location, plus the
    /// process label once it has ended, because window titles cannot be recolored (UI icon spec §6.1).
    func windowSubtitle(for route: Route) -> String {
        switch route {
        case .home:
            return Strings.homeSummary(running: sections.map(\.runningCount).reduce(0, +),
                                       needingYou: sessionsNeedingYou.count)
        case .settings:
            return ""
        case .session(let id):
            guard let session = session(id) else { return "" }
            let group = sections.first { $0.sessions.contains(id) || $0.ended.contains(id) }.map { groupTitle($0.key) }
            var parts = [group, branch(id)].compactMap { $0 }
            if !session.process.isLive { parts.append(Strings.processLabel(session.process)) }
            return parts.joined(separator: " · ")
        }
    }

    /// Night Slate's card behind the detail column: a session's own terminal background, so its
    /// padding blends in, or the page color elsewhere. Nil keeps the default layout.
    func detailCardColor(for route: Route) -> NSColor? {
        guard preferences.appearance == .nightSlate else { return nil }
        if case .session(let id) = route, let session = session(id) {
            return terminalProfile.forSession(session).background
        }
        return NightSlate.page
    }
}
#endif
