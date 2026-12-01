import Foundation

public struct GitWorktree: Codable, Equatable, Sendable, Identifiable {
    public var id: String { path }
    public let path: String
    public let branch: String?
    public let commit: String?
    public let isBare: Bool
    public let isDetached: Bool
    public let isLocked: Bool
    public let isPrunable: Bool
    public init(path: String, branch: String? = nil, commit: String? = nil, isBare: Bool = false,
                isDetached: Bool = false, isLocked: Bool = false, isPrunable: Bool = false) {
        self.path = path; self.branch = branch; self.commit = commit; self.isBare = isBare
        self.isDetached = isDetached; self.isLocked = isLocked; self.isPrunable = isPrunable
    }
}

public struct WorktreeCreation: Codable, Equatable, Sendable {
    public let sourceDirectory: String
    public let destination: String
    public let newBranch: String
    public let baseCommit: String
    public init(sourceDirectory: String, destination: String, newBranch: String, baseCommit: String) {
        self.sourceDirectory = sourceDirectory; self.destination = destination
        self.newBranch = newBranch; self.baseCommit = baseCommit
    }
}
