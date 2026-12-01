#if os(macOS)
import Foundation
import MuxHavenCore

// Kept apart from ClaudeCodePresentation.swift: scripts/app/test-build-app.sh compiles that
// file without AppModel when it checks the sidebar status strings.
extension AppModel {
    /// Reuse Restore Session only for a retained Claude record whose verified snapshot still
    /// carries a usable identity. Live terminals and unverified snapshots keep the existing
    /// paths, including Start Fresh.
    func canRestoreClaudeCodeSession(_ session: TerminalSession) -> Bool {
        guard !session.process.isLive,
              session.recordID != nil,
              session.retentionWarning == nil,
              session.hasResumableClaudeConversation else { return false }
        return true
    }
}
#endif
