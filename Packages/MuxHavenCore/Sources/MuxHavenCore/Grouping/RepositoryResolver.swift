import Foundation

/// The Git repository a launch directory belongs to.
public struct RepositoryInfo: Equatable, Sendable {
    /// Per-worktree Git directory (holds `HEAD`).
    public let gitDirectory: URL
    /// Directory shared by all worktrees of the repository; the grouping identity.
    public let commonDirectory: URL
    public let worktreeRoot: URL
    /// Directory name of the repository's main worktree.
    public let displayName: String

    public init(gitDirectory: URL, commonDirectory: URL, worktreeRoot: URL, displayName: String) {
        self.gitDirectory = gitDirectory
        self.commonDirectory = commonDirectory
        self.worktreeRoot = worktreeRoot
        self.displayName = displayName
    }
}

public enum HeadState: Codable, Equatable, Sendable {
    case branch(String)
    /// Detached HEAD, shown as an abbreviated commit hash.
    case detached(String)
}

/// Finds repositories by reading `.git`, `commondir` and `HEAD`; never runs `git`.
public enum RepositoryResolver {
    static let maximumFileBytes = 4_096

    public static func resolve(launchDirectory: URL) -> RepositoryInfo? {
        let fileManager = FileManager.default
        var directory = launchDirectory.resolvingSymlinksInPath().standardizedFileURL
        while true {
            let dotGit = directory.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                return isDirectory.boolValue
                    ? repository(gitDirectory: dotGit, worktreeRoot: directory)
                    : linkedWorktree(dotGitFile: dotGit, worktreeRoot: directory)
            }
            let parent = directory.deletingLastPathComponent().standardizedFileURL
            if parent.path == directory.path { return nil }
            directory = parent
        }
    }

    public static func readHead(gitDirectory: URL) -> HeadState? {
        guard let contents = readSmallFile(gitDirectory.appendingPathComponent("HEAD")) else { return nil }
        let head = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        let refPrefix = "ref: refs/heads/"
        if head.hasPrefix(refPrefix) {
            let name = String(head.dropFirst(refPrefix.count))
            return name.isEmpty || name.contains(where: \.isNewline) ? nil : .branch(name)
        }
        let isHash = (head.count == 40 || head.count == 64) && head.allSatisfy(\.isHexDigit)
        return isHash ? .detached(String(head.prefix(7))) : nil
    }

    private static func linkedWorktree(dotGitFile: URL, worktreeRoot: URL) -> RepositoryInfo? {
        guard let contents = readSmallFile(dotGitFile) else { return nil }
        let prefix = "gitdir: "
        guard contents.hasPrefix(prefix),
              let target = pointerPath(String(contents.dropFirst(prefix.count))) else { return nil }
        return repository(gitDirectory: resolve(target, against: worktreeRoot), worktreeRoot: worktreeRoot)
    }

    private static func repository(gitDirectory: URL, worktreeRoot: URL) -> RepositoryInfo? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let gitDirectory = gitDirectory.resolvingSymlinksInPath().standardizedFileURL
        var common = gitDirectory
        if let contents = readSmallFile(gitDirectory.appendingPathComponent("commondir")),
           let pointer = pointerPath(contents) {
            common = resolve(pointer, against: gitDirectory).resolvingSymlinksInPath().standardizedFileURL
        }
        return RepositoryInfo(
            gitDirectory: gitDirectory,
            commonDirectory: common,
            worktreeRoot: worktreeRoot,
            displayName: displayName(commonDirectory: common)
        )
    }

    /// Git removes terminal CR/LF bytes from pointer files, not spaces or embedded newlines.
    private static func pointerPath(_ contents: String) -> String? {
        var scalars = contents.unicodeScalars
        while let last = scalars.last, last.value == 10 || last.value == 13 { scalars.removeLast() }
        let path = String(scalars)
        return path.isEmpty || path.utf8.contains(0) ? nil : path
    }

    /// Resolves a path read from a Git pointer file; relative paths are relative to `directory`.
    private static func resolve(_ path: String, against directory: URL) -> URL {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)
        return url.standardizedFileURL
    }

    private static func displayName(commonDirectory: URL) -> String {
        let last = commonDirectory.lastPathComponent
        if last == ".git" { return commonDirectory.deletingLastPathComponent().lastPathComponent }
        return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
    }

    /// Reads a UTF-8 file of at most `maximumFileBytes`; larger or unreadable files yield nil.
    private static func readSmallFile(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumFileBytes + 1),
              data.count <= maximumFileBytes else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
