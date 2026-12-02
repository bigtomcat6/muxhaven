import MuxHavenCore
import SwiftTerm

/// One disposable replica's state, confined to the canonical screen's serial executor.
struct PresentationEncoder {
    private var cachedRows: [[TerminalCellSnapshot]] = []
    private var primaryRows: [[TerminalCellSnapshot]] = []
    private var deliveredLiveTop: Int?
    private var historyRows: [CanonicalScreen.HistoryRow] = []
    private var clientInAlternate = false
    private var clientHasPrimary = false
    private var lastRender: TerminalRenderSnapshot?
    private var lastInput: TerminalInputStateSnapshot?
    private var lastPointer: UInt32?
    private var invalidated = true

    init() {}

    mutating func invalidate() { invalidated = true }

    /// A complete presentation frame emitted by the encoder.
    enum Frame: Equatable {
        /// No frame (e.g. synchronized output still active or empty).
        case none
        /// A partial delta relative to the previous frame.
        case delta([UInt8])
        /// A complete reset with the grid captured from the same render snapshot.
        case reset(grid: TerminalGrid, bytes: [UInt8])

        var bytes: [UInt8] {
            switch self {
            case .none: []
            case .delta(let b): b
            case .reset(_, let b): b
            }
        }
        var isReset: Bool {
            if case .reset = self { return true }
            return false
        }
    }

    mutating func fullResync(
        from screen: CanonicalScreen,
        trace: PresentationPerformanceTrace? = nil
    ) -> [UInt8] {
        let frame = fullResyncFrame(from: screen, trace: trace)
        return frame.bytes
    }

    mutating func fullResyncFrame(
        from screen: CanonicalScreen,
        trace: PresentationPerformanceTrace? = nil
    ) -> Frame {
        let render = screen.terminal.makeRenderSnapshot(scope: .full)
        guard let grid = try? TerminalGrid(columns: render.cols, rows: render.rows) else { return .none }
        let bytes = makeFullResync(from: screen, render: render)
        trace?.record(phase: .fullResync, byteCount: bytes.count, rowCount: render.rows)
        return .reset(grid: grid, bytes: bytes)
    }

    mutating func update(
        from screen: CanonicalScreen,
        trace: PresentationPerformanceTrace? = nil
    ) -> [UInt8] {
        updateFrame(from: screen, trace: trace).bytes
    }

    mutating func updateFrame(
        from screen: CanonicalScreen,
        trace: PresentationPerformanceTrace? = nil
    ) -> Frame {
        let render = screen.terminal.makeRenderSnapshot(scope: .full)
        guard !render.synchronizedOutputActive else { return .none }
        guard !invalidated, let lastRender,
              lastRender.cols == render.cols, lastRender.rows == render.rows else {
            return resetFrame(from: screen, render: render, trace: trace)
        }
        let liveTop = screen.presentationLiveTop()
        if !render.isAlternateScreen {
            guard let deliveredLiveTop, liveTop >= deliveredLiveTop,
                  liveTop - deliveredLiveTop <= TerminalLimits.scrollbackLines else {
                return resetFrame(from: screen, render: render, trace: trace)
            }
            // Generations also catch ED 3 + refill with identical cells and row numbers.
            if !screen.presentationHistoryMatches(historyRows) {
                return resetFrame(from: screen, render: render, trace: trace)
            }
        }
        let replayCount = render.isAlternateScreen ? 0 : liveTop - (deliveredLiveTop ?? liveTop)
        let content = screen.terminal.contentSnapshot(region: .history(maximumScrollbackRows: replayCount))
        let rows = Array(content.rows.suffix(render.rows)).map(\.cells)
        var writer = VTWriter()
        if render.isAlternateScreen != clientInAlternate {
            if render.isAlternateScreen {
                primaryRows = cachedRows
                cachedRows = []
                writer.mode(1049, true)
            } else {
                guard clientHasPrimary else { return resetFrame(from: screen, render: render, trace: trace) }
                writer.mode(1049, false)
                cachedRows = primaryRows
                primaryRows = []
            }
            clientInAlternate = render.isAlternateScreen
        }
        if !clientInAlternate, let deliveredLiveTop, content.liveTopRow > deliveredLiveTop {
            let replay = content.rows.filter { $0.absoluteRow >= deliveredLiveTop }
            for (index, row) in replay.enumerated() {
                if index < render.rows {
                    writer.cup(row: index + 1)
                } else {
                    writer.cup(row: render.rows)
                    writer.append("\n\r")
                }
                writer.row(row.cells)
            }
        } else {
            for (index, row) in rows.enumerated() where index >= cachedRows.count || cachedRows[index] != row {
                writer.cup(row: index + 1)
                writer.row(row)
            }
        }
        cachedRows = rows
        if !clientInAlternate {
            if deliveredLiveTop != content.liveTopRow {
                let first = max(screen.terminal.buffer.totalLinesTrimmed, content.liveTopRow - TerminalLimits.scrollbackLines)
                historyRows = screen.presentationHistory(in: first..<content.liveTopRow)
            }
            deliveredLiveTop = content.liveTopRow
        }
        finish(&writer, render: render, input: content.inputState, pointer: screen.terminal.hostPointerModes, all: false)
        trace?.record(phase: .encode, byteCount: writer.bytes.count, rowCount: render.rows)
        return writer.bytes.isEmpty ? .none : .delta(writer.bytes)
    }

    private mutating func resetFrame(
        from screen: CanonicalScreen,
        render: TerminalRenderSnapshot,
        trace: PresentationPerformanceTrace? = nil
    ) -> Frame {
        let bytes = makeFullResync(from: screen, render: render)
        guard let grid = try? TerminalGrid(columns: render.cols, rows: render.rows) else { return .none }
        trace?.record(phase: .fullResync, byteCount: bytes.count, rowCount: render.rows)
        return .reset(grid: grid, bytes: bytes)
    }

    private mutating func makeFullResync(
        from screen: CanonicalScreen,
        render: TerminalRenderSnapshot
    ) -> [UInt8] {
        let content = screen.terminal.contentSnapshot(region: .history(maximumScrollbackRows: TerminalLimits.scrollbackLines))
        var writer = VTWriter()
        // A dropped update can leave the replica in either buffer, regardless of our cache.
        writer.mode(1049, false)
        writer.append("\u{1B}[0m\u{1B}[H\u{1B}[2J\u{1B}[3J")
        cachedRows = Array(content.rows.suffix(render.rows)).map(\.cells)
        primaryRows = []
        clientInAlternate = render.isAlternateScreen
        clientHasPrimary = !clientInAlternate
        if clientInAlternate {
            writer.mode(1049, true)
            for (index, row) in cachedRows.enumerated() {
                writer.cup(row: index + 1)
                writer.row(row)
            }
            deliveredLiveTop = nil
            historyRows = []
        } else {
            for (index, row) in content.rows.enumerated() {
                if index > 0 { writer.append("\r\n") }
                writer.row(row.cells)
            }
            deliveredLiveTop = content.liveTopRow
            historyRows = screen.presentationHistory(in: content.capturedRange.lowerBound..<content.liveTopRow)
        }
        finish(&writer, render: render, input: content.inputState, pointer: screen.terminal.hostPointerModes, all: true)
        invalidated = false
        return writer.bytes
    }

    private mutating func finish(
        _ writer: inout VTWriter, render: TerminalRenderSnapshot,
        input: TerminalInputStateSnapshot, pointer: UInt32, all: Bool
    ) {
        func changed<T: Equatable>(_ old: T?, _ new: T) -> Bool { all || old != new }
        if changed(lastInput?.applicationCursor, input.applicationCursor) { writer.mode(1, input.applicationCursor) }
        if changed(lastInput?.applicationKeypad, input.applicationKeypad) { writer.append(input.applicationKeypad ? "\u{1B}=" : "\u{1B}>") }
        if changed(lastInput?.bracketedPasteMode, input.bracketedPasteMode) { writer.mode(2004, input.bracketedPasteMode) }
        if all || lastPointer != pointer {
            let tracking = Int(pointer & 7)
            let encoding = Int((pointer >> 3) & 7)
            for number in [9, 1000, 1002, 1003] { writer.mode(number, false) }
            if tracking > 0 { writer.mode([0, 9, 1000, 1002, 1003][tracking], true) }
            for number in [1005, 1006, 1015, 1016] { writer.mode(number, false) }
            if encoding > 0 { writer.mode([0, 1005, 1006, 1015, 1016][encoding], true) }
            writer.mode(1007, pointer & 128 != 0)
            writer.shiftCapture(pointer & 64 != 0)
        }
        // Pinned SwiftTerm sends an unsolicited focus packet on DECSET 1004.
        // Leave focus reporting disabled rather than violate the no-client-bytes invariant.
        if all { writer.mode(1004, false) }
        // Kitty flags belong to each buffer, not to the terminal as a whole.
        if changed(lastInput?.keyboardEnhancementFlags, input.keyboardEnhancementFlags)
            || lastRender?.isAlternateScreen != render.isAlternateScreen {
            writer.append("\u{1B}[=\(input.keyboardEnhancementFlags.rawValue);1u")
        }
        if changed(lastRender?.reverseVideo, render.reverseVideo) { writer.mode(5, render.reverseVideo) }
        let foregroundChanged = changed(lastRender?.foregroundColor, render.foregroundColor)
        let backgroundChanged = changed(lastRender?.backgroundColor, render.backgroundColor)
        if foregroundChanged { writer.color(10, render.foregroundColor) }
        if backgroundChanged { writer.color(11, render.backgroundColor) }
        let cursorColor = render.cursorColor ?? render.foregroundColor
        let oldCursorColor = lastRender.map { $0.cursorColor ?? $0.foregroundColor }
        if changed(oldCursorColor, cursorColor) { writer.color(12, cursorColor) }
        // A replica's LAB strategy rebuilds every palette entry on OSC 10/11, even unchanged ones.
        for (index, color) in render.palette.enumerated() where foregroundChanged || backgroundChanged || lastRender?.palette[index] != color {
            writer.color(4, color, index: index)
        }
        if all || lastRender?.cursor.style != render.cursor.style || lastRender?.cursor.blink != render.cursor.blink {
            writer.cursorStyle(render.cursor)
        }
        if all || !writer.bytes.isEmpty || lastRender?.cursor != render.cursor {
            let cursor = render.cursor
            if cursor.x == render.cols, let row = cachedRows.indices.contains(cursor.y) ? cachedRows[cursor.y] : nil,
               let column = row.lastIndex(where: { $0.width > 0 }) {
                // CUP clamps at cols-1; redraw the last glyph to reproduce pending wrap.
                writer.cup(row: cursor.y + 1, column: column + 1)
                writer.attribute(row[column].attribute, from: nil)
                writer.text(row[column].text)
                writer.append("\u{1B}[0m")
            } else {
                writer.cup(row: cursor.y + 1, column: cursor.x + 1)
            }
            writer.mode(25, !cursor.hidden)
        }
        self.lastRender = render
        lastInput = input
        lastPointer = pointer
    }
}