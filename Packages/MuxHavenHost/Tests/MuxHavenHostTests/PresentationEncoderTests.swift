import Foundation
import SwiftTerm
import Testing
@testable import MuxHavenHost

@Suite("VT presentation convergence", HeavyTestScope())
struct PresentationEncoderTests {
    private func fixture(columns: Int = 80, rows: Int = 24) throws -> (CanonicalScreen, ReplicaTerminal) {
        (try CanonicalScreen(columns: columns, rows: rows), ReplicaTerminal(columns: columns, rows: rows))
    }

    private func lines(_ start: Int, count: Int) -> [UInt8] {
        Array((start..<(start + count)).map { "\u{1B}[\(31 + $0 % 7)mLine \($0)\u{1B}[0m\r\n" }.joined().utf8)
    }

    private func contains(_ bytes: [UInt8], _ text: String) -> Bool {
        String(decoding: bytes, as: UTF8.self).contains(text)
    }

    @Test func fullResyncConvergesForShellOutput() throws {
        let (screen, replica) = try fixture()
        screen.feed(lines(0, count: 40))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        expectConverged(screen, replica, historyLines: 16)
        #expect(encoder.update(from: screen).isEmpty)
    }

    @Test func scrollingDeliversHistory() throws {
        let (screen, replica) = try fixture()
        screen.feed(lines(0, count: 40))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        var start = 40
        for count in [1, 17, 500, 999, 3, 800, 680] {
            screen.feed(lines(start, count: count))
            let output = encoder.update(from: screen)
            #expect(!contains(output, "\u{1B}[3J"))
            replica.feed(output)
            expectConverged(screen, replica, historyLines: 2_000)
            start += count
        }
    }

    @Test func largeBatchBeyondScrollbackResyncs() throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        screen.feed(lines(0, count: 5_000))
        let output = encoder.update(from: screen)
        #expect(contains(output, "\u{1B}[3J"))
        replica.feed(output)
        expectConverged(screen, replica, historyLines: 2_000)
    }

    @Test func firstAttachDuringAlternateScreen() throws {
        let (screen, replica) = try fixture()
        screen.feed(Array("\u{1B}[31mMAIN界\u{1B}[0m\u{1B}[?1049h\u{1B}[HALT".utf8))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        #expect(replica.terminal.contentSnapshot(region: .viewport).rows[0].text.hasPrefix("ALT"))
        expectConverged(screen, replica, historyLines: 0)
        screen.feed(Array("\u{1B}[?1049l".utf8))
        replica.feed(encoder.update(from: screen))
        let row = replica.terminal.contentSnapshot(region: .viewport).rows[0]
        #expect(row.text == "MAIN界")
        #expect(row.cells[0].attribute.fg == .ansi256(code: 1))
        #expect(row.cells[4].width == 2)
        expectConverged(screen, replica, historyLines: 0)
    }

    @Test func alternateRoundTripAfterPrimaryAttach() throws {
        let (screen, replica) = try fixture()
        screen.feed(lines(0, count: 40))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        for input in ["\u{1B}[?1049h\u{1B}[HALT", "\u{1B}[?1049l", " primary"] {
            screen.feed(Array(input.utf8))
            let output = encoder.update(from: screen)
            #expect(!contains(output, "\u{1B}[3J"))
            replica.feed(output)
            expectConverged(screen, replica, historyLines: 2_000)
        }
    }

    @Test func wideAndCombiningAtRightMargin() throws {
        let (screen, replica) = try fixture(columns: 10)
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        for input in ["123456789", "界", "e\u{0301}", "1234567"] {
            screen.feed(Array(input.utf8))
            replica.feed(encoder.update(from: screen))
            expectConverged(screen, replica, historyLines: 0)
        }
    }

    @Test func independentlyPositionedRegionalIndicatorsConverge() throws {
        let (screen, replica) = try fixture(columns: 10, rows: 3)
        screen.feed(Array("\u{1B}[1;3H\u{1F1F8}\u{1B}[1;1H\u{1F1FA}".utf8))
        let cells = screen.terminal.contentSnapshot(region: .viewport).rows[0].cells
        #expect(cells[0].text == "\u{1F1FA}" && cells[0].width == 2)
        #expect(cells[2].text == "\u{1F1F8}" && cells[2].width == 2)
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        expectConverged(screen, replica, historyLines: 0)
        for input in [
            "\u{1B}[1;5H界e\u{0301}",
            "\u{1B}[1;3H\u{1F1E6}\u{1B}[1;1H\u{1F1E8}",
            "\r\n\r\n\r\n"
        ] {
            screen.feed(Array(input.utf8))
            replica.feed(encoder.update(from: screen))
            expectConverged(screen, replica, historyLines: 2_000)
        }
        encoder.invalidate()
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: 2_000)
    }

    @Test func ordinaryFlagsWideAndCombiningAtMarginConverge() throws {
        let (screen, replica) = try fixture(columns: 10, rows: 3)
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        for input in ["12345678\u{1F1FA}\u{1F1F8}", "界e\u{0301}", "1234567"] {
            screen.feed(Array(input.utf8))
            replica.feed(encoder.update(from: screen))
            expectConverged(screen, replica, historyLines: 0)
        }
        #expect(screen.terminal.contentSnapshot(region: .viewport).rows[0].cells[8].text == "\u{1F1FA}\u{1F1F8}")
        encoder.invalidate()
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: 0)
    }

    @Test func resizeTriggersFullResync() throws {
        let (screen, replica) = try fixture()
        screen.feed(lines(0, count: 80))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        try screen.resize(columns: 100, rows: 30)
        replica.resize(columns: 100, rows: 30)
        let output = encoder.update(from: screen)
        #expect(contains(output, "\u{1B}[2J"))
        replica.feed(output)
        expectConverged(screen, replica, historyLines: 2_000)
    }

    @Test func modesMirrored() throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        for (enabled, input) in [
            (true, "\u{1B}[?1h\u{1B}=\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[?1004h\u{1B}[>1u"),
            (false, "\u{1B}[?1l\u{1B}>\u{1B}[?2004l\u{1B}[?1000l\u{1B}[?1006l\u{1B}[?1004l\u{1B}[<u")
        ] {
            screen.feed(Array(input.utf8))
            #expect(screen.terminal.inputStateSnapshot().focusReportingEnabled == enabled)
            let incremental = encoder.update(from: screen)
            let full = encoder.fullResync(from: screen)
            #expect(contains(full, "\u{1B}[?1004l"))
            for bytes in [incremental, full] {
                #expect(!contains(bytes, "\u{1B}[?1004h"))
                replica.feed(bytes)
                expectConverged(screen, replica, historyLines: 0)
            }
        }
    }

    @Test func synchronizedOutputDefersUpdate() throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        screen.feed(Array("\u{1B}[?2026hX".utf8))
        #expect(encoder.update(from: screen).isEmpty)
        screen.feed(Array("\u{1B}[?2026l".utf8))
        let output = encoder.update(from: screen)
        #expect(!output.isEmpty)
        replica.feed(output)
        expectConverged(screen, replica, historyLines: 0)
    }

    @Test func scrollbackClearResyncs() throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        screen.feed(lines(0, count: 100))
        replica.feed(encoder.update(from: screen))
        screen.feed(Array("\u{1B}[3J\u{1B}[2J\u{1B}[H".utf8))
        let output = encoder.update(from: screen)
        #expect(contains(output, "\u{1B}[3J"))
        replica.feed(output)
        expectConverged(screen, replica, historyLines: 2_000)
        let snapshot = replica.terminal.contentSnapshot(region: .history(maximumScrollbackRows: 2_000))
        #expect(snapshot.rows.count == 24)
    }

    @Test func floodIsCoalesced() async throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        let chunk = Array(String(repeating: "y\n", count: 32_768).utf8)
        for index in 0..<320 {
            screen.feed(chunk)
            await Task.yield()
            if (index + 1) % 16 == 0 {
                let output = encoder.update(from: screen)
                #expect(output.count <= 1_048_576)
                replica.feed(output)
            }
        }
        expectConverged(screen, replica, historyLines: 2_000)
    }

    @Test func invalidationReplaysDroppedUpdate() throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        replica.feed(encoder.update(from: screen))
        screen.feed(Array("LOST".utf8))
        _ = encoder.update(from: screen)
        encoder.invalidate()
        let output = encoder.update(from: screen)
        #expect(contains(output, "\u{1B}[3J"))
        replica.feed(output)
        expectConverged(screen, replica, historyLines: 0)
    }

    @Test(arguments: [true, false])
    func invalidationRecoversDroppedBufferSwitch(droppedEntry: Bool) throws {
        let (screen, replica) = try fixture()
        screen.feed(lines(0, count: 40))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        screen.feed(Array("\u{1B}[?1049h\u{1B}[HALT".utf8))
        let entry = encoder.update(from: screen)
        if !droppedEntry {
            replica.feed(entry)
            expectConverged(screen, replica, historyLines: 0)
            screen.feed(Array("\u{1B}[?1049l".utf8))
            _ = encoder.update(from: screen)
        }
        encoder.invalidate()
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: droppedEntry ? 0 : 2_000)
        screen.feed(Array((droppedEntry ? "\u{1B}[?1049l" : "\u{1B}[?1049h\u{1B}[HNEW ALT").utf8))
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: droppedEntry ? 2_000 : 0)
    }

    @Test func equalKittyFlagsAcrossBuffersConverge() throws {
        let (screen, replica) = try fixture()
        screen.feed(Array("\u{1B}[=1;1uPRIMARY".utf8))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        expectConverged(screen, replica, historyLines: 0)
        for input in [
            "\u{1B}[?1049h\u{1B}[H\u{1B}[=1;1uALT",
            "\u{1B}[=2;1u",
            "\u{1B}[?1049l\u{1B}[=2;1u"
        ] {
            screen.feed(Array(input.utf8))
            replica.feed(encoder.update(from: screen))
            expectConverged(screen, replica, historyLines: 0)
        }
    }

    @Test func stylesColorsCursorAndPointerVariants() throws {
        let (screen, replica) = try fixture(columns: 10)
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        for input in [
            "\u{1B}[1;2;3;4:3;5;7;8;9;38;2;1;2;3;48;5;200;58:2::4:5:6mX \u{1B}[0m12345678",
            "\u{1B}]10;rgb:1234/5678/9abc\u{1B}\\\u{1B}]11;rgb:4321/8765/cba9\u{1B}\\\u{1B}]12;rgb:1111/2222/3333\u{1B}\\\u{1B}]4;1;rgb:4444/5555/6666\u{1B}\\\u{1B}[?5h\u{1B}[6 q\u{1B}[?25l",
            "\u{1B}[?9h\u{1B}[?1005h", "\u{1B}[?1002h\u{1B}[?1015h",
            "\u{1B}[?1003h\u{1B}[?1016h\u{1B}[?1007h", "\u{1B}[?1003l\u{1B}[?1016l\u{1B}[?1007l\u{1B}[?25h\u{1B}[?5l"
        ] {
            screen.feed(Array(input.utf8))
            replica.feed(encoder.update(from: screen))
            expectConverged(screen, replica, historyLines: 0)
        }
    }

    @Test func noQueriesInStream() throws {
        let (screen, replica) = try fixture()
        screen.feed(Array("\u{1B}[6n\u{1B}[c\u{1B}]10;?\u{07}SAFE".utf8))
        #expect(screen.drainReplies().count == 3)
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        expectConverged(screen, replica, historyLines: 0)
        #expect(replica.emitted.isEmpty)
    }

    @Test func cursorColorResetUsesEffectiveForeground() throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        for input in ["\u{1B}]12;rgb:1111/2222/3333\u{07}", "\u{1B}]112\u{07}", "\u{1B}]10;rgb:4444/5555/6666\u{07}"] {
            screen.feed(Array(input.utf8))
            replica.feed(encoder.update(from: screen))
            let a = screen.terminal.makeRenderSnapshot(scope: .full)
            let b = replica.terminal.makeRenderSnapshot(scope: .full)
            #expect((a.cursorColor ?? a.foregroundColor) == (b.cursorColor ?? b.foregroundColor))
            #expect(replica.emitted.isEmpty)
        }
    }

    @Test func writerRejectsControlCharactersInCellText() {
        var writer = VTWriter()
        writer.text("A\u{1B}[6n\u{07}\u{009B}B\n")
        #expect(writer.bytes == Array("A [6n  B ".utf8))
    }

    @Test func clearAndRefillBetweenUpdatesResyncs() throws {
        let (screen, replica) = try fixture()
        screen.feed(lines(0, count: 100))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        screen.feed(Array("\u{1B}[3J\u{1B}[2J\u{1B}[H".utf8))
        screen.feed(lines(1_000, count: 110))
        let output = encoder.update(from: screen)
        #expect(contains(output, "\u{1B}[3J"))
        replica.feed(output)
        expectConverged(screen, replica, historyLines: 2_000)
    }

    @Test func writerEmitsOnlyShiftCaptureSetters() {
        var writer = VTWriter()
        writer.shiftCapture(true)
        writer.shiftCapture(false)
        #expect(writer.bytes == Array("\u{1B}[>1s\u{1B}[>0s".utf8))
    }

    @Test func pointerShiftCaptureConvergesAfterSetResetAndResync() throws {
        let (screen, replica) = try fixture()
        var encoder = PresentationEncoder()
        let initial = encoder.fullResync(from: screen)
        #expect(contains(initial, "\u{1B}[>0s"))
        replica.feed(initial)
        expectConverged(screen, replica, historyLines: 0)
        screen.feed(Array("\u{1B}[?1003h\u{1B}[?1006h".utf8))
        for (enabled, setter, opposite) in [
            (true, "\u{1B}[>1s", "\u{1B}[>0s"),
            (false, "\u{1B}[>0s", "\u{1B}[>1s")
        ] {
            screen.feed(Array(setter.utf8))
            #expect(screen.terminal.mouseShiftCapture == enabled)
            #expect((screen.terminal.hostPointerModes & 64 != 0) == enabled)
            let incremental = encoder.update(from: screen)
            #expect(contains(incremental, setter))
            #expect(!contains(incremental, opposite))
            replica.feed(incremental)
            expectConverged(screen, replica, historyLines: 0)
            #expect(encoder.update(from: screen).isEmpty)
            // Every resync must restore even a stale replica despite an unchanged cache.
            for _ in 0..<2 {
                replica.feed(Array(opposite.utf8))
                let full = encoder.fullResync(from: screen)
                #expect(contains(full, setter))
                #expect(!contains(full, opposite))
                replica.feed(full)
                #expect((replica.terminal.hostPointerModes & 64 != 0) == enabled)
                expectConverged(screen, replica, historyLines: 0)
            }
        }
        #expect(replica.emitted.isEmpty)
    }

    @Test func minimumGridResyncPreservesWideHistoryAndPendingWrap() throws {
        let (screen, replica) = try fixture(columns: 2, rows: 2)
        screen.feed(Array("\u{1B}[31m界\u{1B}[0m\r\nxy\r\n界".utf8))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        expectConverged(screen, replica, historyLines: 2_000)
        screen.feed(Array("\u{1B}[?1049h\u{1B}[H界".utf8))
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: 0)
        encoder.invalidate()
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: 0)
        screen.feed(Array("\u{1B}[?1049l".utf8))
        replica.feed(encoder.update(from: screen))
        expectConverged(screen, replica, historyLines: 2_000)
    }

    @Test func identicalClearAndRefillInvalidatesHistoryIdentity() throws {
        let (screen, replica) = try fixture()
        screen.feed(lines(0, count: 100))
        var encoder = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        screen.feed(Array("\u{1B}[3J\u{1B}[2J\u{1B}[H".utf8))
        screen.feed(lines(0, count: 100))
        // A reset must invalidate retained row identities even if all text is equal.
        let output = encoder.update(from: screen)
        #expect(contains(output, "\u{1B}[3J"))
        replica.feed(output)
        expectConverged(screen, replica, historyLines: 2_000)
    }

    @Test func independentAttachmentsAcrossChunksModesSyncAndResize() throws {
        let (screen, replica) = try fixture()
        let laggingReplica = ReplicaTerminal(columns: 80, rows: 24)
        screen.feed(lines(0, count: 2_100))
        var encoder = PresentationEncoder()
        var lagging = PresentationEncoder()
        replica.feed(encoder.fullResync(from: screen))
        laggingReplica.feed(lagging.fullResync(from: screen))
        for input in [
            "\u{1B}[?2026h", "\r\u{1B}[2Kprompt $ ", "界e\u{0301}",
            "\u{1B}]2;Title\u{07}\u{1B}[?1h\u{1B}[?2004h", "\u{1B}[?2026l",
            "\u{1B}[?1049h\u{1B}[HALT", "\u{1B}[?1049l"
        ] {
            for byte in input.utf8 {
                screen.feed([byte])
                replica.feed(encoder.update(from: screen))
            }
        }
        screen.feed(lines(2_100, count: 100))
        replica.feed(encoder.update(from: screen))
        laggingReplica.feed(lagging.update(from: screen))
        expectConverged(screen, replica, historyLines: 2_000)
        expectConverged(screen, laggingReplica, historyLines: 2_000)
        #expect(screen.drainEvents().contains(.title("Title")))
        try screen.resize(columns: 96, rows: 30)
        replica.resize(columns: 96, rows: 30)
        laggingReplica.resize(columns: 96, rows: 30)
        replica.feed(encoder.update(from: screen))
        laggingReplica.feed(lagging.update(from: screen))
        expectConverged(screen, replica, historyLines: 2_000)
        expectConverged(screen, laggingReplica, historyLines: 2_000)
        screen.feed(Array("\u{1B}cRESET".utf8))
        replica.feed(encoder.update(from: screen))
        lagging.invalidate()
        laggingReplica.feed(lagging.update(from: screen))
        expectConverged(screen, replica, historyLines: 2_000)
        expectConverged(screen, laggingReplica, historyLines: 2_000)
    }
}
