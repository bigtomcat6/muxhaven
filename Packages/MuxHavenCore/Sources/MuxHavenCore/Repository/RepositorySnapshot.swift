import Foundation

public struct GitFileChange: Codable, Equatable, Sendable, Identifiable {
    public var id: String { path }
    public let path: String
    public let originalPath: String?
    public let indexStatus: String
    public let worktreeStatus: String
    public let staged: Bool
    public let unstaged: Bool
    public let untracked: Bool
    public let conflicted: Bool
    public init(path: String, originalPath: String? = nil, indexStatus: String, worktreeStatus: String,
                staged: Bool, unstaged: Bool, untracked: Bool, conflicted: Bool) {
        self.path = path; self.originalPath = originalPath; self.indexStatus = indexStatus; self.worktreeStatus = worktreeStatus
        self.staged = staged; self.unstaged = unstaged; self.untracked = untracked; self.conflicted = conflicted
    }
}

public struct RepositorySnapshot: Codable, Equatable, Sendable {
    public let worktreeRoot: String
    public let commonDirectory: String
    public let gitDirectory: String
    public let head: HeadState?
    public let observedAt: Date
    public let changes: [GitFileChange]
    public var changedCount: Int { changes.count }
    public var stagedCount: Int { changes.filter(\.staged).count }
    public var unstagedCount: Int { changes.filter(\.unstaged).count }
    public var untrackedCount: Int { changes.filter(\.untracked).count }
    public var conflictedCount: Int { changes.filter(\.conflicted).count }
    public init(worktreeRoot: String, commonDirectory: String, gitDirectory: String, head: HeadState?,
                observedAt: Date, changes: [GitFileChange]) {
        self.worktreeRoot = worktreeRoot; self.commonDirectory = commonDirectory; self.gitDirectory = gitDirectory
        self.head = head; self.observedAt = observedAt; self.changes = changes
    }
}

public enum GitDiffSide: String, Codable, Equatable, Sendable { case staged, unstaged }
public struct GitDiffPreview: Codable, Equatable, Sendable {
    public let text: String
    public let isBinary: Bool
    public let isTruncated: Bool
    public init(text: String, isBinary: Bool, isTruncated: Bool) {
        self.text = text; self.isBinary = isBinary; self.isTruncated = isTruncated
    }
}
