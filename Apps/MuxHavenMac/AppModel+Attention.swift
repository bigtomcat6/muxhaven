#if os(macOS)
import Foundation
import MuxHavenCore

extension AppModel {
    /// One baseline for a record whose terminal lifetime changed. Comparing only by
    /// `TerminalSessionID` makes a carried attention counter and result look new. The
    /// baseline requires the same non-nil root and the same result identity (including
    /// the original `finishedAt`) so a genuinely new outcome is never suppressed.
    func attentionPredecessor(for session: TerminalSession,
                              in previous: [TerminalSessionID: TerminalSession]) -> TerminalSession? {
        if let exact = previous[session.id] { return exact }
        guard let recordID = session.recordID,
              let root = session.activity?.status.boundSession else { return nil }
        return previous.values.first { candidate in
            candidate.id != session.id
                && candidate.recordID == recordID
                && candidate.activity?.status.boundSession == root
                && candidate.activity?.status.lastTurnResult?.outcome
                    == session.activity?.status.lastTurnResult?.outcome
                && candidate.activity?.status.lastTurnResult?.finishedAt
                    == session.activity?.status.lastTurnResult?.finishedAt
        }
    }

    /// Notifies about new transitions of sessions the user cannot see (UI spec §9): the window is
    /// not key (MuxHaven is not frontmost or the window is minimized) or another page is shown.
    func announce(_ snapshot: [TerminalSession], previous: [TerminalSessionID: TerminalSession]) {
        for session in snapshot {
            guard !isHiddenRetiredSession(session) else { continue }
            if session.currentHarness != .shell { notifier.requestPermissionIfNeeded() }
            let transitions = AttentionTransition.between(previous[session.id], session)
            guard !transitions.isEmpty, let group = store.entries[session.id]?.group else { continue }
            let subject = NotificationSubject(
                title: "\(groupTitle(group)) · \(session.currentHarness.displayName)",
                name: displayName(session),
                body: session.attentionText ?? AttentionText.sanitize(session.title)
            )
            let muted = isMuted(group)
            // Every ordinary transition of an agent-owned child is projected by
            // the orchestration UI; none may fall through to a generic notice.
            if agentChild(for: session) != nil
                || agentKnownChildTerminals.contains(session.id) {
                continue
            }
            // Until one successful family snapshot classifies this session, a
            // transition can belong to a just-created Host-owned child. Only an
            // unproven session waits: a terminal this window launched as an
            // ordinary session is already known not to be a child.
            if readsAgentFamily, !agentClassifiedSessionIDs.contains(session.id) {
                agentDeferredAnnouncements[session.id, default: []].append(contentsOf: transitions.map {
                    DeferredAgentAnnouncement(transition: $0, subject: subject, muted: muted)
                })
                scheduleAgentFamilyRefresh()
                continue
            }
            // A main yields only its waiting notice while a child is active;
            // its other outcomes keep the existing notification behavior.
            if let main = agentMainRecordID(for: session),
               agentHasActiveChild(forMainRecordID: main) {
                for transition in transitions where transition.kind != .waitingForInput {
                    announce(transition, session: session, subject: subject, muted: muted)
                }
                continue
            }
            for transition in transitions {
                announce(transition, session: session, subject: subject, muted: muted)
            }
        }
    }

    private func announce(_ transition: AttentionTransition, session: TerminalSession,
                          subject: NotificationSubject, muted: Bool) {
        let visible = windowIsKey && route == .session(session.id)
        let synchronizedVisible = visible && (transition.openCodeTarget == nil || openCodeTabsAttachments[session.id] != nil)
        let body = transition.openCodeTarget.map { $0.key.kind == .permission ? Strings.openCodePendingPermission : Strings.openCodePendingForm } ?? subject.body
        notifier.notify(transition, about: NotificationSubject(title: subject.title, name: subject.name, body: body),
            visible: transition.visible(in: session, terminalIsVisible: synchronizedVisible), muted: muted)
    }

    func announceDeferred(_ entry: DeferredAgentAnnouncement, session: TerminalSession) {
        announce(entry.transition, session: session, subject: entry.subject, muted: entry.muted)
    }

    func openFromNotification(_ transitions: [AttentionTransition]) {
        showWindow?()
        let visible = visibleSessions
        let needing = Dictionary(uniqueKeysWithValues: visible.compactMap { value in needsYouSince(value).map { (value.id, $0) } })
        guard let id = NotificationTarget.choose(from: transitions.map(\.session), needsYouSince: needing, existing: Set(visible.map(\.id))) else {
            route = .home; return
        }
        if let original = transitions.first(where: { $0.session == id })?.openCodeTarget { openAttention(id, preferred: original) }
        else { route = .session(id) }
    }

    /// A clicked notification opens its session; a combined one opens, of its own sessions, the
    /// one that has needed the user longest. When none is left, Home.
    func openFromNotification(_ ids: [TerminalSessionID]) {
        showWindow?()
        let visible = visibleSessions
        let needing = Dictionary(uniqueKeysWithValues: visible.compactMap { session in
            needsYouSince(session).map { (session.id, $0) }
        })
        let target = NotificationTarget.choose(from: ids, needsYouSince: needing, existing: Set(visible.map(\.id)))
        if let target { open(target) } else { goHome() }
    }

    /// Saved now; the Host reads it when MuxHaven starts.
    func setShellIntegration(_ enabled: Bool) {
        updatePreferences { $0.shellIntegration = enabled }
    }

    /// Saved now; the running background Host reads the shared preference while it works.
    /// A failed write rolls back so the toggle keeps showing the saved choice.
    func setPreventIdleSleep(_ enabled: Bool) {
        do {
            try commitPreferences { $0.preventIdleSleep = enabled }
            preventIdleSleepError = nil
        } catch {
            preventIdleSleepError = Strings.preventIdleSleepSaveFailed
        }
    }
}
#endif
