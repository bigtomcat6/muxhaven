import Foundation
import MuxHavenCore

/// Porcelain v1 -z is byte-delimited: renames carry destination then source.
/// Paths remain raw validated UTF-8; display escaping belongs to the Mac client.
enum GitStatusParser {
    static func parse(_ data: Data) throws -> [GitFileChange] {
        guard !data.isEmpty else { return [] }
        guard data.count <= 2_097_152 else { throw RepositoryProblem.tooLarge }
        guard data.last == 0 else { throw RepositoryProblem.invalidRequest }
        var records = data.split(separator: 0, omittingEmptySubsequences: false)
        records.removeLast()
        var changes: [GitFileChange] = [], seen: Set<String> = []
        var index = 0
        let ordinary: Set<UInt8> = Set(" MADRCT".utf8)
        let unmerged: Set<String> = ["DD", "AU", "UD", "UA", "DU", "AA", "UU"]
        while index < records.count {
            guard changes.count < 10_000 else { throw RepositoryProblem.tooLarge }
            let record = Array(records[index]); index += 1
            guard record.count >= 4, record[2] == 32 else { throw RepositoryProblem.invalidRequest }
            let x = record[0], y = record[1], code = String(decoding: [x, y], as: UTF8.self)
            let untracked = code == "??", conflicted = unmerged.contains(code)
            guard untracked || conflicted || (ordinary.contains(x) && ordinary.contains(y) && code != "  ") else {
                throw RepositoryProblem.invalidRequest
            }
            let path = try decodePath(Data(record.dropFirst(3)), allowsDirectoryMarker: untracked)
            guard seen.insert(path).inserted else { throw RepositoryProblem.invalidRequest }
            var original: String?
            if x == 82 || x == 67 || y == 82 || y == 67 {
                guard index < records.count else { throw RepositoryProblem.invalidRequest }
                original = try decodePath(Data(records[index])); index += 1
            }
            changes.append(GitFileChange(path: path, originalPath: original,
                indexStatus: String(decoding: [x], as: UTF8.self), worktreeStatus: String(decoding: [y], as: UTF8.self),
                staged: !untracked && !conflicted && x != 32,
                unstaged: !untracked && (conflicted || y != 32), untracked: untracked, conflicted: conflicted))
        }
        return changes
    }

    static func isRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.utf8.contains(0)
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    private static func decodePath(_ data: Data, allowsDirectoryMarker: Bool = false) throws -> String {
        guard let path = String(data: data, encoding: .utf8) else { throw RepositoryProblem.unsupportedPath }
        // Git keeps an untracked embedded repository opaque, even with -uall. Preserve
        // its one trailing directory marker, validating the actual relative components.
        let relative = allowsDirectoryMarker && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard isRelativePath(relative) else { throw RepositoryProblem.unsupportedPath }
        return path
    }
}
