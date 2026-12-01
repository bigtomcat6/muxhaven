import Foundation
import Testing
@testable import MuxHavenCore

@Suite("Repository resolution")
struct RepositoryResolverTests {
    /// A fresh directory tree under the system temporary directory, removed on deinit.
    final class Fixture {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("muxhaven-repo-\(UUID().uuidString)", isDirectory: true)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func directory(_ path: String) throws -> URL {
            let url = root.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func file(_ path: String, _ contents: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(contents.utf8).write(to: url)
        }

        func path(_ relative: String) -> String {
            root.appendingPathComponent(relative).standardizedFileURL.path
        }
    }

    private func normalized(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    @Test("A plain repository resolves from a subdirectory")
    func resolvesPlainRepositoryFromSubdirectory() throws {
        let fx = try Fixture()
        try fx.file("repo/.git/HEAD", "ref: refs/heads/main\n")
        let launch = try fx.directory("repo/src/app")

        let info = try #require(RepositoryResolver.resolve(launchDirectory: launch))
        #expect(normalized(info.commonDirectory) == fx.path("repo/.git"))
        #expect(normalized(info.worktreeRoot) == fx.path("repo"))
        #expect(info.displayName == "repo")
        #expect(RepositoryResolver.readHead(gitDirectory: info.gitDirectory) == .branch("main"))
    }

    @Test("A linked worktree resolves to the main repository's common directory")
    func resolvesLinkedWorktreeToCommonDirectory() throws {
        let fx = try Fixture()
        try fx.file("repo/.git/HEAD", "ref: refs/heads/main\n")
        try fx.file("repo/.git/worktrees/wt1/HEAD", "ref: refs/heads/feat/x\n")
        try fx.file("repo/.git/worktrees/wt1/commondir", "../..\n")
        try fx.file("wt1/.git", "gitdir: \(fx.path("repo/.git/worktrees/wt1"))\n")

        let info = try #require(RepositoryResolver.resolve(launchDirectory: fx.root.appendingPathComponent("wt1")))
        #expect(normalized(info.commonDirectory) == fx.path("repo/.git"))
        #expect(normalized(info.worktreeRoot) == fx.path("wt1"))
        #expect(info.displayName == "repo")
        #expect(RepositoryResolver.readHead(gitDirectory: info.gitDirectory) == .branch("feat/x"))
    }

    @Test("A relative gitdir is resolved against the .git file's directory")
    func resolvesRelativeGitdir() throws {
        let fx = try Fixture()
        try fx.file("repo/.git/HEAD", "ref: refs/heads/main\n")
        try fx.file("repo/.git/worktrees/wt1/HEAD", "ref: refs/heads/feat/x\n")
        try fx.file("repo/.git/worktrees/wt1/commondir", "../..\n")
        try fx.file("wt1/.git", "gitdir: ../repo/.git/worktrees/wt1\n")

        let info = try #require(RepositoryResolver.resolve(launchDirectory: fx.root.appendingPathComponent("wt1")))
        #expect(normalized(info.commonDirectory) == fx.path("repo/.git"))
        #expect(info.displayName == "repo")
    }

    @Test("A directory outside any repository resolves to nil")
    func nonRepositoryReturnsNil() throws {
        let fx = try Fixture()
        let plain = try fx.directory("plain")
        #expect(RepositoryResolver.resolve(launchDirectory: plain) == nil)
    }

    @Test("A detached HEAD shows its short hash")
    func detachedHeadShowsShortHash() throws {
        let fx = try Fixture()
        try fx.file("repo/.git/HEAD", "0123456789abcdef0123456789abcdef01234567\n")
        let gitDirectory = fx.root.appendingPathComponent("repo/.git")
        #expect(RepositoryResolver.readHead(gitDirectory: gitDirectory) == .detached("0123456"))
    }

    @Test("An oversized or malformed HEAD yields no branch")
    func oversizedOrMalformedHeadYieldsNil() throws {
        let fx = try Fixture()
        try fx.file("big/.git/HEAD", "ref: refs/heads/" + String(repeating: "a", count: 10_240))
        try fx.file("bad/.git/HEAD", "garbage\n")
        #expect(RepositoryResolver.readHead(gitDirectory: fx.root.appendingPathComponent("big/.git")) == nil)
        #expect(RepositoryResolver.readHead(gitDirectory: fx.root.appendingPathComponent("bad/.git")) == nil)
    }
    @Test(arguments: ["\n", "\r\n"])
    func linkedGitfilePreservesEmbeddedNewlinesAndTrailingSpacesInItsPath(_ ending: String) throws {
        let fx = try Fixture()
        let git = "repo/.git/worktrees/task\n雪 "
        try fx.file("repo/.git/HEAD", "ref: refs/heads/main\n")
        try fx.file(git + "/HEAD", "ref: refs/heads/task\n")
        try fx.file(git + "/commondir", "../..\n")
        try fx.file("linked/.git", "gitdir: \(fx.path(git))\(ending)")
        let info = try #require(RepositoryResolver.resolve(launchDirectory: fx.root.appendingPathComponent("linked")))
        #expect(normalized(info.gitDirectory) == fx.path(git))
        #expect(normalized(info.commonDirectory) == fx.path("repo/.git"))
        #expect(RepositoryResolver.readHead(gitDirectory: info.gitDirectory) == .branch("task"))
    }


}
