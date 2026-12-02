#if os(macOS)
import SwiftUI

/// Floating, nonmodal feedback for the informational terminal upgrade action.
/// It is drawn over the current page instead of inserted into its layout, so a
/// live terminal keeps its exact viewport and PTY dimensions. Feedback for one
/// terminal is never shown over a different terminal; Home and Settings may
/// show it because they own no PTY.
struct HostUpgradeNoticeOverlay: View {
    @Bindable var model: AppModel

    private var notice: HostUpgradeNotice? {
        guard let notice = model.hostUpgradeNotice else { return nil }
        if case .session(let id) = model.route, id != notice.terminalID { return nil }
        return notice
    }

    var body: some View {
        if let notice {
            NoticeBar(.info, symbol: "info.circle", text: notice.text,
                      actionTitle: Strings.dismiss) {
                if model.hostUpgradeNotice?.id == notice.id {
                    model.hostUpgradeNotice = nil
                }
            }
            .id(notice.id)
            .padding(.top, 2)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("host-upgrade-notice")
            // VoiceOver hears each new result without a focus move. Reusing the
            // same notice identity does not repeat the announcement.
            .task(id: notice.id) {
                guard !Task.isCancelled, self.notice?.id == notice.id else { return }
                AccessibilityNotification.Announcement(notice.text).post()
            }
        }
    }
}
#endif
