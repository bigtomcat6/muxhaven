import Foundation

/// A moment a session may deserve a notification (UI spec §9, Phase 2 spec §6).
public struct AttentionTransition: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case waitingForInput
        case failed
        case completed
        case attention
    }

    public let session: TerminalSessionID
    public let kind: Kind
    public let openCodeTarget: OpenCodeAttentionNavigation?

    public init(session: TerminalSessionID, kind: Kind, openCodeTarget: OpenCodeAttentionNavigation? = nil) {
        self.session = session
        self.kind = kind
        self.openCodeTarget = openCodeTarget
    }

    public static func between(_ previous: TerminalSession?, _ current: TerminalSession) -> [AttentionTransition] {
        var transitions = between(previous?.activity, current.activity, session: current.id)
        guard let attention = current.openCodeAttention, !attention.targets.isEmpty else { return transitions }
        // Selected-root waiting and the attributed request describe the same wait.
        transitions.removeAll { $0.kind == .waitingForInput }
        guard attention.complete, attention.navigationAvailable else { return transitions }
        let old = Set(previous?.openCodeAttention?.targets.map(\.key) ?? [])
        transitions += attention.targets.filter { !old.contains($0.key) }.map {
            AttentionTransition(session: current.id, kind: .waitingForInput,
                openCodeTarget: .init(bridgeID: attention.bridgeID, scopeGeneration: attention.scopeGeneration, key: $0.key))
        }
        return transitions
    }

    /// Request visibility means its exact owner is on screen, including child routes.
    public func visible(in current: TerminalSession, terminalIsVisible: Bool) -> Bool {
        guard terminalIsVisible, current.id == session else { return false }
        guard let target = openCodeTarget else { return true }
        guard let tabs = current.openCodeNativeTabs, tabs.bridgeID == target.bridgeID, tabs.snapshot.complete else { return false }
        return tabs.snapshot.route == .session(target.key.sessionID)
    }

    /// What changed between two observations of one session: each new attention hint, then
    /// entering waiting, failed or completed. A status counts again when it starts anew (a new
    /// `since`); it does not count once the user has typed (stale), and waiting does not count
    /// after the harness has ended.
    public static func between(
        _ previous: HarnessActivity?, _ current: HarnessActivity?, session: TerminalSessionID
    ) -> [AttentionTransition] {
        guard let current else { return [] }
        let status = current.status
        var kinds: [Kind] = []
        if status.attentionSequence > previous?.status.attentionSequence ?? 0 {
            kinds.append(.attention)
        }
        let isNew = previous?.status.agent != status.agent || previous?.status.since != status.since
        if isNew, !status.isStale {
            switch status.agent {
            case .waitingForInput where !current.ended: kinds.append(.waitingForInput)
            case .failed: kinds.append(.failed)
            case .completed: kinds.append(.completed)
            default: break
            }
        }
        return kinds.map { AttentionTransition(session: session, kind: $0) }
    }
}

/// One notification to post. A later notification with the same `id` replaces it.
public struct PendingNotification: Equatable, Sendable {
    public let id: UUID
    /// One transition per session, the most recent last.
    public let transitions: [AttentionTransition]
}

/// Decides which transitions become notifications: none for a session the user can see or a
/// muted group, and transitions within three seconds of the first one combined into one.
public struct NotificationPolicy: Sendable {
    public static let combineInterval: TimeInterval = 3

    private var burst: (id: UUID, start: Date, transitions: [AttentionTransition])?

    public init() {}

    public mutating func observe(_ transition: AttentionTransition, visible: Bool, muted: Bool, at now: Date) -> [PendingNotification] {
        guard !visible, !muted else { return [] }
        if var current = burst, now.timeIntervalSince(current.start) < Self.combineInterval {
            current.transitions.removeAll { $0.session == transition.session }
            current.transitions.append(transition)
            burst = current
        } else {
            burst = (UUID(), now, [transition])
        }
        guard let burst else { return [] }
        return [PendingNotification(id: burst.id, transitions: burst.transitions)]
    }
}

/// What a clicked notification opens: only a session it was about.
public enum NotificationTarget {
    /// The session among `ids` that has needed the user longest; if none still does, the first
    /// that still exists; nil when all are gone.
    public static func choose(
        from ids: [TerminalSessionID], needsYouSince: [TerminalSessionID: Date], existing: Set<TerminalSessionID>
    ) -> TerminalSessionID? {
        let surviving = ids.filter(existing.contains)
        let waiting = surviving.compactMap { id in needsYouSince[id].map { (id, $0) } }
        return waiting.min { $0.1 < $1.1 }?.0 ?? surviving.first
    }
}
