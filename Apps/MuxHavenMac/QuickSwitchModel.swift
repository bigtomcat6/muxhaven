#if os(macOS)
import Foundation
import MuxHavenCore
import Observation

enum QuickSwitchAction: String, CaseIterable, Hashable {
    case newSession, newShell, settings, nextNeedsYou, showChanges, newWorktree
    var title: String {
        switch self {
        case .newSession: Strings.newSession
        case .newShell: Strings.newShell
        case .settings: Strings.settings
        case .nextNeedsYou: Strings.openNextNeedingYou
        case .showChanges: Strings.changes
        case .newWorktree: Strings.newWorktree
        }
    }
}

struct QuickSwitchRow: Identifiable, Equatable {
    enum ID: Hashable {
        case session(TerminalSessionID, UUID)
        case action(QuickSwitchAction)
    }
    let id: ID
    let title: String
    let subtitle: String
    var accessibilityLabel: String { [title, subtitle].filter { !$0.isEmpty }.joined(separator: ", ") }
    var sessionID: TerminalSessionID? { if case .session(let id, _) = self.id { id } else { nil } }
}

@MainActor @Observable
final class QuickSwitchModel: Identifiable {
    let id = UUID()
    var query = ""
    var filter = QuickSwitchFilter.all
    var highlighted: QuickSwitchRow.ID?
    var resultsChanged = false
    var loadingHistory = false
}
#endif
