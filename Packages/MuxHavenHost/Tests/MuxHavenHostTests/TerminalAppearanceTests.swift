import Dispatch
import Foundation
import MuxHavenCore
import MuxHavenIngress
import SwiftTerm
import Testing
@testable import MuxHavenHost

@Suite("Canonical appearance")
struct TerminalAppearanceTests {
    private let first = AppearanceFixture.first
    private let second = AppearanceFixture.second

    private func osc(_ body: String) -> String { "\u{1B}]\(body)\u{1B}\\" }

    private func replies(_ screen: CanonicalScreen, _ input: String) -> [String] {
        screen.feed(Array(input.utf8))
        return screen.drainReplies().map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func openCodeDefaultsCoverClearedCellsAndSurviveProfileChanges() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.opencode-background")
        try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream()
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp",
                title: "OpenCode", harness: .opencode), queue: queue, changes: changes, appearance: first)
            defer { state.finish() }
            let screen = state.screen
            #expect(replies(screen, osc("11;?")) == [osc("11;rgb:0a0a/0a0a/0a0a")])
            screen.feed(Array("\u{1B}[?1049h\u{1B}[0m\u{1B}[2J\u{1B}[H\u{1B}[48;2;20;20;20m panel".utf8))
            let replica = ReplicaTerminal(columns: 80, rows: 24)
            var encoder = PresentationEncoder()
            replica.feed(encoder.fullResync(from: screen))
            expectConverged(screen, replica, historyLines: 0)
            #expect(replica.terminal.backgroundColor == Color(red: 2570, green: 2570, blue: 2570))
            #expect(replica.terminal.contentSnapshot(region: .viewport).rows[0].cells[0].attribute.bg
                == .trueColor(red: 20, green: 20, blue: 20))
            state.setAppearance(second)
            #expect(replies(screen, osc("10;?;?")) == [
                osc("10;rgb:abab/cdcd/efef"), osc("11;rgb:0a0a/0a0a/0a0a")
            ])
            screen.feed(Array(osc("11;#123456").utf8))
            state.setAppearance(first)
            #expect(replies(screen, osc("11;?")) == [osc("11;rgb:1212/3434/5656")])
        }
    }

    @Test func shellOpenCodeHandoffRestoresTheLatestShellProfile() throws {
        let queue = DispatchQueue(label: "MuxHaven.test.background-handoff")
        let routes = TerminalIngressRoutes()
        let id = TerminalSessionID()
        let state = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream()
            return try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["30"], workingDirectory: "/tmp",
                title: "Shell", harness: .shell), queue: queue, changes: changes,
                appearance: first, id: id, routes: routes, monitorSession: RouterEventProtocol.session)
        }
        defer { queue.sync { state.finish() }; routes.removeAll() }
        func send(_ event: ShellIntegrationEvent) throws {
            routes.receive(StatusIngressMessage(terminalID: id, source: .shellIntegration,
                payload: try JSONEncoder().encode(event)))
            queue.sync {}
        }
        queue.sync { state.screen.feed(Array(osc("4;1;#010203;200;#040506").utf8)) }
        try send(.start(.opencode, port: 12188))
        queue.sync {
            #expect(replies(state.screen, osc("11;?")) == [osc("11;rgb:0a0a/0a0a/0a0a")])
            #expect(replies(state.screen, osc("4;1;?;200;?")) == [
                osc("4;1;rgb:0101/0202/0303"), osc("4;200;rgb:0404/0505/0606")
            ])
            state.setAppearance(second)
            #expect(replies(state.screen, osc("11;?")) == [osc("11;rgb:0a0a/0a0a/0a0a")])
            #expect(replies(state.screen, osc("4;1;?;200;?")) == [
                osc("4;1;rgb:ffff/4040/0101"), osc("4;200;rgb:ffff/0000/d7d7")
            ])
            state.screen.feed(Array(osc("4;1;#010203;200;#040506").utf8))
        }
        try send(.end(.opencode, exitStatus: 0))
        queue.sync {
            #expect(replies(state.screen, osc("11;?")) == [osc("11;rgb:9898/7676/5454")])
            #expect(replies(state.screen, osc("4;1;?;200;?")) == [
                osc("4;1;rgb:0101/0202/0303"), osc("4;200;rgb:0404/0505/0606")
            ])
        }
        try send(.start(.claudeCode, port: nil))
        queue.sync {
            #expect(replies(state.screen, osc("11;?")) == [osc("11;rgb:9898/7676/5454")])
        }
    }

    @Test func creationAnswersBaseAndDynamicQueries() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        #expect(screen.drainReplies().isEmpty)
        #expect(replies(screen, osc("4;0;?;15;?") + osc("10;?") + osc("11;?") + osc("12;?")) == [
            osc("4;0;rgb:0000/8080/ffff"), osc("4;15;rgb:0f0f/8080/ffff"),
            osc("10;rgb:1212/3434/5656"), osc("11;rgb:2323/4545/6767"),
            osc("12;rgb:3434/5656/7878")
        ])
    }

    @Test func selectiveAndAllPaletteResetsAnswerWithinSameFeed() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        let set = osc("4;1;rgb:1234/5678/9abc;2;#abcdef;200;#010203")
        #expect(replies(screen, set + osc("104;1") + osc("4;1;?;2;?;200;?")) == [
            osc("4;1;rgb:0101/8080/ffff"), osc("4;2;rgb:abab/cdcd/efef"),
            osc("4;200;rgb:0101/0202/0303")
        ])
        #expect(replies(screen, osc("104") + osc("4;2;?;200;?")) == [
            osc("4;2;rgb:0202/8080/ffff"), osc("4;200;rgb:ffff/0000/d7d7")
        ])
        screen.setAppearance(second)
        #expect(replies(screen, set + osc("104;1;2;200") + osc("4;1;?;2;?;200;?")) == [
            osc("4;1;rgb:ffff/4040/0101"), osc("4;2;rgb:ffff/4040/0202"),
            osc("4;200;rgb:ffff/0000/d7d7")
        ])
    }

    @Test(arguments: [0, 1, 2])
    func liveChangePreservesOnlyDifferingProgramDefaults(_ component: Int) throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.feed(Array(osc("\(10 + component);rgb:1234/5678/9abc").utf8))
        screen.setAppearance(second)
        var expected = [osc("10;rgb:abab/cdcd/efef"), osc("11;rgb:9898/7676/5454"),
                        osc("12;rgb:8787/6565/4343")]
        expected[component] = osc("\(10 + component);rgb:1234/5678/9abc")
        #expect(replies(screen, osc("10;?;?;?")) == expected)
        #expect(replies(screen, osc("112") + osc("12;?")) == [osc("12;rgb:8787/6565/4343")])
    }

    @Test func equalProgramDefaultsFollowNewAppearance() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.feed(Array(osc("10;#123456;#234567;#345678").utf8))
        screen.setAppearance(second)
        #expect(replies(screen, osc("10;?;?;?")) == [
            osc("10;rgb:abab/cdcd/efef"), osc("11;rgb:9898/7676/5454"), osc("12;rgb:8787/6565/4343")
        ])
    }

    @Test(arguments: [1, 2, 7, 1000], [false, true])
    func cursorResetIsSynchronousForWholeAndSplitOSC(_ chunkSize: Int, _ followsForeground: Bool) throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        var latest = second
        if followsForeground { latest.cursor = nil }
        screen.setAppearance(latest)
        let bytes = Array((osc("12;#010203") + osc("112") + osc("12;?")).utf8)
        for start in stride(from: 0, to: bytes.count, by: chunkSize) {
            screen.feed(Array(bytes[start..<min(start + chunkSize, bytes.count)]))
        }
        let expected = followsForeground ? "12;rgb:abab/cdcd/efef" : "12;rgb:8787/6565/4343"
        #expect(screen.drainReplies() == [Array(osc(expected).utf8)])
    }

    @Test func nilCursorResetFollowsCurrentForegroundAndLatestAppearance() throws {
        var following = second
        following.cursor = nil
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.setAppearance(following)
        #expect(screen.terminal.cursorColor == nil)
        #expect(replies(screen, osc("10;#010203") + osc("12;#ffffff") + osc("112") + osc("12;?")) == [
            osc("12;rgb:0101/0202/0303")
        ])
        screen.setAppearance(first)
        #expect(replies(screen, osc("112") + osc("12;?")) == [osc("12;rgb:3434/5656/7878")])
    }

    @Test func identicalAppearanceDoesNotClearProgramPaletteOrDefaults() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.feed(Array((osc("10;#abcdef;#fedcba;#010203") + osc("4;1;#010203;200;#040506")).utf8))
        let before = screen.terminal.makeRenderSnapshot(scope: .full)
        screen.setAppearance(first)
        let after = screen.terminal.makeRenderSnapshot(scope: .full)
        #expect(after.foregroundColor == before.foregroundColor)
        #expect(after.backgroundColor == before.backgroundColor)
        #expect(after.cursorColor == before.cursorColor)
        #expect(after.palette == before.palette)
        #expect(replies(screen, osc("4;1;?;200;?")) == [
            osc("4;1;rgb:0101/0202/0303"), osc("4;200;rgb:0404/0505/0606")
        ])
    }

    @Test func changedAppearanceIntentionallyClearsAllProgramPaletteEntries() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.feed(Array(osc("4;1;#010203;200;#040506").utf8))
        screen.setAppearance(second)
        #expect(replies(screen, osc("4;1;?;16;?;200;?;255;?")) == [
            osc("4;1;rgb:ffff/4040/0101"), osc("4;16;rgb:0000/0000/0000"),
            osc("4;200;rgb:ffff/0000/d7d7"), osc("4;255;rgb:eeee/eeee/eeee")
        ])
        // Dynamic default setters must not rebuild away a later OSC 4 override.
        #expect(replies(screen, osc("4;1;#010203;200;#040506") + osc("10;#abcdef;#fedcba") + osc("4;1;?;200;?")) == [
            osc("4;1;rgb:0101/0202/0303"), osc("4;200;rgb:0404/0505/0606")
        ])
    }

    @Test func unsupportedForegroundBackgroundResetsRemainUnimplemented() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        #expect(replies(screen, osc("10;#abcdef;#fedcba") + osc("110") + osc("111") + osc("10;?;?")) == [
            osc("10;rgb:abab/cdcd/efef"), osc("11;rgb:fefe/dcdc/baba")
        ])
    }

    @Test func appearanceBetweenOSCChunksPreservesPartialTitle() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.feed(Array("\u{1B}]2;part".utf8))
        screen.setAppearance(second)
        #expect(screen.drainEvents().isEmpty)
        #expect(screen.drainReplies().isEmpty)
        screen.feed(Array("ial\u{07}OK".utf8))
        #expect(screen.drainEvents() == [.title("partial")])
        #expect(screen.terminal.contentSnapshot(region: .viewport).rows[0].text == "OK")
        #expect(screen.terminal.getCursorLocation().x == 2)
    }

    @Test func appearanceBetweenUTF8ChunksPreservesPendingScalar() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.feed([0x41, 0xe7])
        screen.setAppearance(second)
        screen.feed([0x95, 0x8c, 0x65, 0xcc, 0x81])
        let row = screen.terminal.contentSnapshot(region: .viewport).rows[0]
        #expect(row.text.precomposedStringWithCanonicalMapping == "A界é")
        #expect(screen.terminal.getCursorLocation().x == 4)
        #expect(screen.drainEvents().isEmpty)
        #expect(screen.drainReplies().isEmpty)
    }

    @Test func firstLiveAppearancePreservesDifferingDefaultsWithoutPriorProfile() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4)
        screen.feed(Array(osc("10;rgb:1234/5678/9abc;#fedcba;#010203").utf8))
        screen.setAppearance(first)
        #expect(replies(screen, osc("10;?;?;?")) == [
            osc("10;rgb:1234/5678/9abc"), osc("11;rgb:fefe/dcdc/baba"), osc("12;rgb:0101/0202/0303")
        ])
    }

    @Test func fullAndIncrementalPresentationConvergeWithoutReplies() throws {
        let screen = try CanonicalScreen(columns: 20, rows: 4, appearance: first)
        screen.feed(Array("\u{1B}[31mANSI\u{1B}[0m default界\r\nnext".utf8))
        let replica = ReplicaTerminal(columns: 20, rows: 4)
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        expectConverged(screen, replica, historyLines: 0)
        screen.feed(Array(osc("11;rgb:1234/5678/9abc").utf8))
        screen.setAppearance(second)
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: 0)
        let fresh = ReplicaTerminal(columns: 20, rows: 4)
        fresh.feed(encoder.fullResync(from: screen))
        expectConverged(screen, fresh, historyLines: 0)
        #expect(encoder.update(from: screen).isEmpty)
    }
}
