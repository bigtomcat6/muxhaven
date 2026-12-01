import Foundation
import MuxHavenCore
import SwiftTerm
import Testing
@testable import MuxHavenHost

@Suite("Canonical terminal screen", HeavyTestScope())
struct CanonicalScreenTests {
    @Test func focusReportingStartsUnfocused() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        #expect(screen.drainReplies().isEmpty)
        screen.feed(Array("\u{1B}[?1004h".utf8))
        #expect(screen.drainReplies() == [Array("\u{1B}[O".utf8)])
        #expect(screen.drainReplies().isEmpty)
    }

    @Test func focusChangesReportOnlyWhileEnabled() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.setFocus(true)
        #expect(screen.drainReplies().isEmpty)
        screen.feed(Array("\u{1B}[?1004h".utf8))
        #expect(screen.drainReplies() == [Array("\u{1B}[I".utf8)])
        screen.setFocus(false)
        #expect(screen.drainReplies() == [Array("\u{1B}[O".utf8)])
        screen.feed(Array("\u{1B}[?1004l".utf8))
        screen.setFocus(true)
        screen.setFocus(false)
        #expect(screen.drainReplies().isEmpty)
        screen.feed(Array("\u{1B}[?1004h".utf8))
        #expect(screen.drainReplies() == [Array("\u{1B}[O".utf8)])
    }

    @Test("The minimum grid is preserved on creation and resize")
    func minimumGridIsPreserved() throws {
        let minimum = try CanonicalScreen(columns: 2, rows: 2)
        #expect(minimum.terminal.cols == 2)
        #expect(minimum.terminal.rows == 2)

        let screen = try CanonicalScreen(columns: 80, rows: 24)
        try screen.resize(columns: 2, rows: 2)
        #expect(screen.terminal.cols == 2)
        #expect(screen.terminal.rows == 2)
    }

    @Test("Invalid sizes are rejected before creating or mutating the emulator")
    func invalidSizesDoNotMutateScreen() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed(Array("KEEP".utf8))
        let before = screen.terminal.contentSnapshot(region: .viewport)
        for (columns, rows) in [(0, 24), (1, 24), (80, 1), (513, 24), (80, 257)] {
            #expect(throws: TerminalLimitError.invalidSize(columns: columns, rows: rows)) {
                _ = try CanonicalScreen(columns: columns, rows: rows)
            }
            #expect(throws: TerminalLimitError.invalidSize(columns: columns, rows: rows)) {
                try screen.resize(columns: columns, rows: rows)
            }
            #expect(screen.terminal.contentSnapshot(region: .viewport) == before)
        }
        try screen.resize(columns: 512, rows: 256)
        #expect(screen.terminal.cols == 512)
        #expect(screen.terminal.rows == 256)
    }

    @Test("Split UTF-8 and combining marks preserve cells, widths and cursor")
    func splitUTF8ChunksProduceExpectedCells() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed([0x41, 0xE7])
        screen.feed([0x95, 0x8C, 0x65])
        screen.feed([0xCC])
        screen.feed([0x81])

        let row = try #require(screen.terminal.contentSnapshot(region: .viewport).rows.first)
        try #require(row.cells.count >= 4)
        #expect(row.cells[0].text == "A")
        #expect(row.cells[0].width == 1)
        #expect(row.cells[1].text == "界")
        #expect(row.cells[1].width == 2)
        #expect(row.cells[2].width == 0)
        #expect(row.cells[3].text.precomposedStringWithCanonicalMapping == "é")
        #expect(row.cells[3].width == 1)
        #expect(screen.terminal.getCursorLocation().x == 4)
    }

    @Test("Leaving the alternate screen restores primary content")
    func alternateScreenRoundTrip() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed(Array("\u{1B}[2J\u{1B}[HMAIN".utf8))
        // SwiftTerm carries the primary cursor into ALT; position the fixture explicitly.
        screen.feed(Array("\u{1B}[?1049h\u{1B}[HALT".utf8))
        #expect(screen.terminal.isCurrentBufferAlternate)
        let alternate = try #require(screen.terminal.contentSnapshot(region: .viewport).rows.first)
        #expect(alternate.text.hasPrefix("ALT"))

        screen.feed(Array("\u{1B}[?1049l".utf8))
        #expect(!screen.terminal.isCurrentBufferAlternate)
        let primary = try #require(screen.terminal.contentSnapshot(region: .viewport).rows.first)
        #expect(primary.text.hasPrefix("MAIN"))
        #expect(screen.terminal.getCursorLocation().x == 4)
    }

    @Test("Input modes are retained and a DSR query produces exactly one reply")
    func modesAndSingleReply() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed(Array("\u{1B}[?1h\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[H\u{1B}[6n".utf8))
        let input = screen.terminal.inputStateSnapshot()
        #expect(input.applicationCursor)
        #expect(input.bracketedPasteMode)
        #expect(input.mouseMode != .off)
        // The pinned public API stores encoding in bits 3...5; SGR is 2.
        #expect((screen.terminal.hostPointerModes >> 3) & 7 == 2)
        #expect(screen.drainReplies() == [Array("\u{1B}[1;1R".utf8)])
        #expect(screen.drainReplies().isEmpty)
    }

    @Test("Resize preserves style support and history is capped at 2,000 rows")
    func resizeStyleAndScrollback() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        try screen.resize(columns: 100, rows: 30)
        #expect(screen.terminal.cols == 100 && screen.terminal.rows == 30)
        try screen.resize(columns: 40, rows: 12)
        #expect(screen.terminal.cols == 40 && screen.terminal.rows == 12)
        screen.feed(Array("\u{1B}[31mX\u{1B}[0m".utf8))
        let row = try #require(screen.terminal.contentSnapshot(region: .viewport).rows.first)
        let cell = try #require(row.cells.first)
        #expect(cell.text == "X")
        #expect(cell.attribute.fg == .ansi256(code: 1))

        for line in 1...2_050 {
            screen.feed(Array(String(format: "L%04d\r\n", line).utf8))
        }
        let history = screen.terminal.contentSnapshot(region: .history(maximumScrollbackRows: 5_000))
        #expect(history.rows.filter { $0.absoluteRow < history.liveTopRow }.count == 2_000)
        let liveRows = history.rows.filter { $0.absoluteRow >= history.liveTopRow }
        #expect(liveRows.contains { $0.text.contains("L2050") })
    }

    @Test("Title and bell events are ordered and drained once")
    func titleAndBellAreEvents() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed(Array("\u{1B}]2;Build\u{07}\u{07}".utf8))
        #expect(screen.drainEvents() == [.title("Build"), .bell])
        #expect(screen.drainEvents().isEmpty)
        #expect(screen.drainReplies().isEmpty)
    }

    @Test("OSC 777 notifications are attention events, not replies")
    func notificationsAreAttentionEvents() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed(Array("\u{1B}]777;notify;Build;Ready\u{07}".utf8))
        #expect(screen.drainEvents() == [.attention("Build: Ready")])
        #expect(screen.drainEvents().isEmpty)
        #expect(screen.drainReplies().isEmpty)
    }

    @Test("Oversized OSC is dropped and ordinary output resumes")
    func oversizedOscIsDroppedAndParserRecovers() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        screen.feed(Array("\u{1B}]2;".utf8))
        screen.feed([UInt8](repeating: 0x61, count: 5 * 1_024 * 1_024))
        screen.feed(Array("\u{07}OK".utf8))
        #expect(screen.drainEvents().isEmpty)
        let row = try #require(screen.terminal.contentSnapshot(region: .viewport).rows.first)
        #expect(row.text == "OK")
    }

    @Test("Primary device attribute replies do not advertise Sixel")
    func deviceAttributesDoNotAdvertiseSixel() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        for query in ["\u{1B}[c", "\u{1B}[0c"] {
            screen.feed(Array(query.utf8))
            // DA capability 4 is Sixel; reporting it off does not disable decoding.
            #expect(screen.drainReplies() == [Array("\u{1B}[?65;1;2;6;21;22;17;28c".utf8)])
            #expect(screen.drainReplies().isEmpty)
        }
    }

    @Test("Kitty is disabled and parser limits use the Host policy")
    func kittyAndParserLimitsAreConfigured() throws {
        let screen = try CanonicalScreen(columns: 80, rows: 24)
        let options = screen.terminal.options
        #expect(options.scrollback == 2_000)
        #expect(options.maximumOscBytes == 4_194_304)
        #expect(options.kittyGraphics.storageLimitBytesPerScreen == 0)
        #expect(options.kittyGraphics.localMediaPolicy.isEmpty)
    }
}
