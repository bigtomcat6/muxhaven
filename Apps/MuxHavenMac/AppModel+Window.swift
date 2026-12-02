#if os(macOS)
import AppKit
import MuxHavenCore

/// Positive focus evidence for app commands that create, launch, navigate or
/// mutate local sessions. A remote device window is a different `NSWindow`, so
/// it never satisfies the identity check; an absent, closed or auxiliary key
/// window is rejected too. Menu enablement is only a hint: actions revalidate
/// this at execution because AppKit can deliver a shortcut after focus moves.
@MainActor
struct LocalWorkspaceFocus {
    var appIsActive: Bool
    var appIsHidden: Bool
    var keyWindowID: ObjectIdentifier?
    var localWindowID: ObjectIdentifier?
    var hasAttachedSheet: Bool
    var hasApplicationModal: Bool

    var isFocused: Bool {
        guard appIsActive, !appIsHidden,
              let localWindowID, keyWindowID == localWindowID,
              !hasAttachedSheet, !hasApplicationModal else { return false }
        return true
    }

    static func current(for model: AppModel) -> LocalWorkspaceFocus {
        let localWindow = model.localWorkspaceWindow
        return LocalWorkspaceFocus(
            appIsActive: NSApp.isActive,
            appIsHidden: NSApp.isHidden,
            keyWindowID: NSApp.keyWindow.map(ObjectIdentifier.init),
            localWindowID: localWindow.map(ObjectIdentifier.init),
            hasAttachedSheet: localWindow?.attachedSheet != nil,
            hasApplicationModal: NSApp.modalWindow != nil)
    }
}

extension AppModel {
    /// Menu enablement for local session/mutation commands. A remote device
    /// window or any other key window is never treated as the local workspace.
    var localWorkspaceCommandsFocused: Bool {
        // Subscribe menu validation to the local window's observed key changes;
        // the live key-window identity remains the authority.
        _ = windowIsKey
        return LocalWorkspaceFocus.current(for: self).isFocused
    }

    /// Runs a local session/mutation command only after rechecking positive
    /// local-window focus at execution. Returns false when it refused to run.
    @discardableResult
    func performLocalWorkspaceCommand(_ focus: LocalWorkspaceFocus? = nil,
                                      _ action: @MainActor () -> Void) -> Bool {
        guard (focus ?? LocalWorkspaceFocus.current(for: self)).isFocused else { return false }
        action()
        return true
    }

    /// Async counterpart for commands that launch local work. The focus check is
    /// repeated when the task actually begins, not only when the menu was built.
    @discardableResult
    func performLocalWorkspaceCommand(_ focus: LocalWorkspaceFocus? = nil,
                                      _ action: @escaping @MainActor () async -> Void) -> Bool {
        guard (focus ?? LocalWorkspaceFocus.current(for: self)).isFocused else { return false }
        Task { @MainActor in
            guard (focus ?? LocalWorkspaceFocus.current(for: self)).isFocused else { return }
            await action()
        }
        return true
    }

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
