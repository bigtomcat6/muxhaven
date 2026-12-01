import Foundation
import Testing
@testable import MuxHavenCore

struct RepositoryContractTests {
    @Test func wireRoundTripKeepsOverlappingCountsUniqueAndPathsLiteral() throws {
        let both = GitFileChange(path: "quote ' 雪\nfile", originalPath: "old", indexStatus: "M", worktreeStatus: "M",
                                 staged: true, unstaged: true, untracked: false, conflicted: false)
        let untracked = GitFileChange(path: ":(glob)*", indexStatus: "?", worktreeStatus: "?",
                                     staged: false, unstaged: false, untracked: true, conflicted: false)
        let value = RepositorySnapshot(worktreeRoot: "/synthetic/worktree", commonDirectory: "/synthetic/common",
            gitDirectory: "/synthetic/git", head: .branch("feature"), observedAt: Date(timeIntervalSince1970: 123), changes: [both, untracked])
        let decoded = try JSONDecoder().decode(RepositorySnapshot.self, from: JSONEncoder().encode(value))
        #expect(decoded == value)
        #expect(decoded.changedCount == 2 && decoded.stagedCount == 1 && decoded.unstagedCount == 1 && decoded.untrackedCount == 1)
        #expect(decoded.changes.first?.path == "quote ' 雪\nfile")
    }
    @Test func repositoryFailuresAndDetachedPreviewHaveTypedWireBodies() throws {
        let failures: [RepositoryProblem] = [.unsupported, .notRepository, .unsupportedPath, .changed, .cancelled, .busy,
            .timedOut, .tooLarge, .invalidRequest, .gitFailed(exitCode: 128), .partialCreation(destination: "/synthetic/new", reason: "identityChanged")]
        #expect(try JSONDecoder().decode([RepositoryProblem].self, from: JSONEncoder().encode(failures)) == failures)
        #expect(try JSONDecoder().decode(HeadState.self, from: JSONEncoder().encode(HeadState.detached("abcdef0"))) == .detached("abcdef0"))
        let preview = GitDiffPreview(text: "+text\n", isBinary: false, isTruncated: true)
        #expect(try JSONDecoder().decode(GitDiffPreview.self, from: JSONEncoder().encode(preview)) == preview)
    }
}
