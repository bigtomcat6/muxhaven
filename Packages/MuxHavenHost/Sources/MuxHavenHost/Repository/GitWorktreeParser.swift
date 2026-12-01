import Foundation
import MuxHavenCore

/// With -z every field (including a reason/path containing LF) is one literal NUL record.
/// An empty field terminates the worktree; no line/whitespace fallback is valid.
enum GitWorktreeParser {
    static func parse(_ data: Data) throws -> [GitWorktree] {
        guard data.count <= 2_097_152 else { throw RepositoryProblem.tooLarge }
        guard data.last == 0 else { throw RepositoryProblem.invalidRequest }
        let fields = data.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        var records: [GitWorktree] = [], values: [String: String] = [:], paths: Set<String> = []
        for bytes in fields {
            guard let field = String(data: bytes, encoding: .utf8) else { throw RepositoryProblem.unsupportedPath }
            if field.isEmpty {
                guard let path = values["worktree"], path.hasPrefix("/"), paths.insert(path).inserted else { throw RepositoryProblem.invalidRequest }
                let bare = values["bare"] != nil, detached = values["detached"] != nil
                let hash = values["HEAD"], ref = values["branch"]
                if bare {
                    guard hash == nil, ref == nil, !detached else { throw RepositoryProblem.invalidRequest }
                } else {
                    guard let hash, [40,64].contains(hash.utf8.count), hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                          detached != (ref != nil) else { throw RepositoryProblem.invalidRequest }
                    if let ref { guard ref.hasPrefix("refs/heads/"), ref.count > 11 else { throw RepositoryProblem.invalidRequest } }
                }
                records.append(GitWorktree(path: path, branch: ref.map { String($0.dropFirst(11)) }, commit: hash,
                    isBare: bare, isDetached: detached, isLocked: values["locked"] != nil, isPrunable: values["prunable"] != nil))
                guard records.count <= 1_000 else { throw RepositoryProblem.tooLarge }
                values.removeAll(keepingCapacity: true)
            } else {
                let parts = field.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(parts[0]), value = parts.count == 2 ? String(parts[1]) : ""
                guard ["worktree","HEAD","branch","bare","detached","locked","prunable"].contains(key), values[key] == nil,
                      !["bare","detached"].contains(key) || parts.count == 1 else { throw RepositoryProblem.invalidRequest }
                guard !values.isEmpty || key == "worktree" else { throw RepositoryProblem.invalidRequest }
                values[key] = value
            }
        }
        guard values.isEmpty, !records.isEmpty else { throw RepositoryProblem.invalidRequest }
        return records
    }
}
