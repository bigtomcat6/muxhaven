import Foundation

/// A launch intent, not proof that a directory or repository passed filesystem validation.
public enum LaunchLocation: Equatable, Sendable {
    case currentDirectory
    case existingWorktree(path: String)
    case newWorktree(WorktreeCreation)
}
