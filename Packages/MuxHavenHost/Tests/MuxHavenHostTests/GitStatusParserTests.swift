import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct GitStatusParserTests {
    @Test func opaqueUntrackedDirectoryMarkersRemainLiteralAndSafe() throws {
        let changes = try GitStatusParser.parse(Data(" M file\0?? nested/\0".utf8))
        #expect(changes.map(\.path) == ["file", "nested/"])
        #expect(changes[1].untracked && !changes[1].staged && !changes[1].unstaged)
        for path in ["/", "../", "dir/../", "dir//", "/absolute/"] {
            #expect(throws: RepositoryProblem.unsupportedPath) { _ = try GitStatusParser.parse(Data(("?? " + path + "\0").utf8)) }
        }
        #expect(throws: RepositoryProblem.unsupportedPath) { _ = try GitStatusParser.parse(Data(" M tracked/\0".utf8)) }
    }

    @Test func nulRecordsKeepIndependentStatusAndRenameDestinationFirst() throws {
        let bytes = Data(" M worktree\0M  index\0MM both\0?? new\0UU conflict\0R  dest\n'\0source 雪\0 D removed\0 M submodule\0".utf8)
        let changes = try GitStatusParser.parse(bytes)
        #expect(changes.map(\.path) == ["worktree", "index", "both", "new", "conflict", "dest\n'", "removed", "submodule"])
        #expect(changes[2].staged && changes[2].unstaged)
        #expect(changes[3].untracked && !changes[3].staged && !changes[3].unstaged)
        #expect(changes[4].conflicted)
        #expect(changes[5].originalPath == "source 雪")
        #expect(changes[6].worktreeStatus == "D" && changes[7].unstaged)
    }
    @Test(arguments: ["M x\0", " M \0", " M x", "  x\0", "R  dst\0", "ZZ x\0", "?? x\0?? x\0", " M x\0\0", "!! ignored\0"])
    func malformedDataNeverPretendsToBeClean(_ input: String) {
        #expect(throws: (any Error).self) { _ = try GitStatusParser.parse(Data(input.utf8)) }
    }
    @Test func unsupportedEncodingIsExplicit() {
        #expect(throws: RepositoryProblem.unsupportedPath) { _ = try GitStatusParser.parse(Data([32, 77, 32, 255, 0])) }
    }
    @Test func entryBudgetCannotReturnAPartialCleanCount() throws {
        let maximum = Data((0..<10_000).map { "?? path\($0)\0" }.joined().utf8)
        #expect(try GitStatusParser.parse(maximum).count == 10_000)
        #expect(throws: RepositoryProblem.tooLarge) { _ = try GitStatusParser.parse(maximum + Data("?? extra\0".utf8)) }
        #expect(try GitStatusParser.parse(Data()).isEmpty)
    }
}
