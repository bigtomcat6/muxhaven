import MuxHavenCore
import SwiftTerm
import Testing
@testable import MuxHavenHost

final class ReplicaTerminal: TerminalDelegate {
    let terminal: Terminal
    private(set) var emitted: [[UInt8]] = []
    private let delegate = ReplyDelegate()

    init(columns: Int, rows: Int) {
        terminal = Terminal(delegate: delegate, options: TerminalOptions(
            cols: columns, rows: rows, scrollback: TerminalLimits.scrollbackLines
        ))
        delegate.owner = self
    }

    func feed(_ bytes: [UInt8]) {
        terminal.terminalLock.withLock { terminal.feed(byteArray: bytes) }
    }

    func resize(columns: Int, rows: Int) {
        terminal.terminalLock.withLock { terminal.resize(cols: columns, rows: rows) }
    }

    func send(source: Terminal, data: ArraySlice<UInt8>) {
        emitted.append(Array(data))
    }

    private final class ReplyDelegate: TerminalDelegate {
        weak var owner: ReplicaTerminal?
        func send(source: Terminal, data: ArraySlice<UInt8>) {
            owner?.send(source: source, data: data)
        }
    }
}

func expectConverged(
    _ canonical: CanonicalScreen, _ replica: ReplicaTerminal, historyLines: Int,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let expected = canonical.terminal.contentSnapshot(region: .history(maximumScrollbackRows: historyLines))
    let actual = replica.terminal.contentSnapshot(region: .history(maximumScrollbackRows: historyLines))
    // A generated space and an unallocated NUL cell have the same display text.
    func cells(_ row: TerminalContentRowSnapshot) -> [TerminalCellSnapshot] {
        row.cells.map {
            TerminalCellSnapshot(text: $0.text == "\0" ? " " : $0.text, width: $0.width, attribute: $0.attribute)
        }
    }
    #expect(expected.rows.count == actual.rows.count, sourceLocation: sourceLocation)
    for (index, pair) in zip(expected.rows, actual.rows).enumerated() {
        #expect(cells(pair.0) == cells(pair.1), "Row \(index): expected \(pair.0.text), got \(pair.1.text)", sourceLocation: sourceLocation)
    }
    let input = expected.inputState
    let copy = actual.inputState
    #expect(input.dimensions == copy.dimensions, sourceLocation: sourceLocation)
    #expect(input.isAlternateBuffer == copy.isAlternateBuffer, sourceLocation: sourceLocation)
    #expect(input.applicationCursor == copy.applicationCursor, sourceLocation: sourceLocation)
    #expect(input.applicationKeypad == copy.applicationKeypad, sourceLocation: sourceLocation)
    #expect(input.bracketedPasteMode == copy.bracketedPasteMode, sourceLocation: sourceLocation)
    #expect(input.mouseMode == copy.mouseMode, sourceLocation: sourceLocation)
    #expect(input.keyboardEnhancementFlags == copy.keyboardEnhancementFlags, sourceLocation: sourceLocation)
    // Focus is Host-owned, never mirrored into a reply-capable display emulator.
    #expect(!copy.focusReportingEnabled, "Replica focus reporting must stay off", sourceLocation: sourceLocation)
    #expect(canonical.terminal.hostPointerModes == replica.terminal.hostPointerModes, sourceLocation: sourceLocation)
    let a = canonical.terminal.makeRenderSnapshot(scope: .full)
    let b = replica.terminal.makeRenderSnapshot(scope: .full)
    #expect(a.cursor == b.cursor, sourceLocation: sourceLocation)
    #expect(a.isAlternateScreen == b.isAlternateScreen, sourceLocation: sourceLocation)
    #expect(a.foregroundColor == b.foregroundColor, sourceLocation: sourceLocation)
    #expect(a.backgroundColor == b.backgroundColor, sourceLocation: sourceLocation)
    #expect((a.cursorColor ?? a.foregroundColor) == (b.cursorColor ?? b.foregroundColor), sourceLocation: sourceLocation)
    #expect(a.palette == b.palette, sourceLocation: sourceLocation)
    #expect(a.reverseVideo == b.reverseVideo, sourceLocation: sourceLocation)
    #expect(replica.emitted.isEmpty, sourceLocation: sourceLocation)
}
