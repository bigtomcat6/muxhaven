#if os(macOS)
import AppKit
import MuxHavenCore
import OSLog
import UserNotifications

/// How a notification names one session.
struct NotificationSubject: Equatable {
    /// "<group> · <harness>"
    let title: String
    /// The session's name, for combined notifications.
    let name: String
    /// The session description (UI spec §6).
    let body: String
}

/// Posts notifications for sessions the user cannot see and shows the Needs you count on the
/// Dock (UI spec §9). Notifications need a bundle identifier, so a development executable only
/// updates the badge.
@MainActor
final class AttentionNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// Opens what a clicked notification is about: one session, or several.
    var open: ([AttentionTransition]) -> Void = { _ in }
    private var policy = NotificationPolicy()
    private var subjects: [TerminalSessionID: NotificationSubject] = [:]
    private var askedForPermission = false
    private var unposted: [UUID: PendingNotification] = [:]
    private var flushScheduled = false
    private let center: UNUserNotificationCenter?
    private let send: ((UNNotificationRequest) -> Void)?
    private let logger = Logger(subsystem: "com.muxhaven.app", category: "notifications")

    override convenience init() { self.init(send: nil) }
    init(send: ((UNNotificationRequest) -> Void)?) {
        self.send = send
        center = send == nil && Bundle.main.bundleIdentifier != nil ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
    }

    /// Asks once, when the first agent session appears rather than at launch. Badges are asked
    /// for too: without them macOS offers no badge setting and hides the Dock badge.
    func requestPermissionIfNeeded() {
        guard !askedForPermission, let center else { return }
        askedForPermission = true
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func notify(_ transition: AttentionTransition, about subject: NotificationSubject, visible: Bool, muted: Bool) {
        subjects[transition.session] = subject
        for pending in policy.observe(transition, visible: visible, muted: muted, at: Date()) {
            unposted[pending.id] = pending
        }
        // Transitions from one catalogue update go out as one request: replacing a request the
        // same instant leaves only its sound.
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor in
            flushScheduled = false
            let batch = unposted.values
            unposted = [:]
            for pending in batch { post(pending) }
        }
    }

    /// Hidden at zero.
    func setBadge(_ count: Int) {
        guard send == nil, let tile = NSApp?.dockTile else { return }
        let label = count > 0 ? String(count) : nil
        if tile.badgeLabel != label { tile.badgeLabel = label }
    }

    private func post(_ pending: PendingNotification) {
        guard center != nil || send != nil else { return }
        let content = UNMutableNotificationContent()
        if pending.transitions.count == 1, let transition = pending.transitions.first,
           let subject = subjects[transition.session] {
            content.title = subject.title
            content.subtitle = Self.label(transition.kind)
            content.body = subject.body
        } else {
            content.title = Strings.sessionsNeedYou(pending.transitions.count)
            content.body = pending.transitions.compactMap { subjects[$0.session]?.name }
                .joined(separator: Strings.listSeparator)
        }
        content.sound = .default
        do {
            content.userInfo = ["sessions": pending.transitions.map(\.session.rawValue.uuidString),
                "attentionTransitions": try JSONEncoder().encode(pending.transitions)]
        } catch {
            logger.error("Could not encode structural notification targets")
            return
        }
        let request = UNNotificationRequest(identifier: pending.id.uuidString, content: content, trigger: nil)
        // The same identifier replaces the earlier notification of a burst.
        if let send { send(request) } else { center?.add(request) }
    }

    private static func label(_ kind: AttentionTransition.Kind) -> String {
        switch kind {
        case .waitingForInput: Strings.waitingForYou
        case .failed: Strings.failed
        case .completed: Strings.completed
        case .attention: Strings.needsAttention
        }
    }

    nonisolated static func decodeTargets(_ info: [AnyHashable: Any]) -> [AttentionTransition] {
        if let bytes = info["attentionTransitions"] as? Data, bytes.count <= 65_536,
           let transitions = try? JSONDecoder().decode([AttentionTransition].self, from: bytes), transitions.count <= 128 {
            return transitions
        }
        // Older notifications have no request identity and retain plain terminal navigation.
        return (info["sessions"] as? [String] ?? []).prefix(128).compactMap(UUID.init(uuidString:)).map {
            AttentionTransition(session: TerminalSessionID($0), kind: .attention)
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let targets = Self.decodeTargets(response.notification.request.content.userInfo)
        await opened(targets)
    }

    /// Posted only for sessions the user cannot see, so show them even while MuxHaven is active.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    private func opened(_ ids: [AttentionTransition]) {
        NSApp.activate()
        open(ids)
    }
}
#endif
