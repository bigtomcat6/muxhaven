import MuxHavenCore
import SwiftTerm

enum ScreenEvent: Equatable {
    case title(String)
    case bell
    case attention(String)
}

/// All access, including access to `terminal`, is confined to one serial executor.
final class CanonicalScreen {
    let terminal: Terminal
    private let delegate: ScreenDelegate
    private var appearance: TerminalAppearance?
    private var appearanceForeground: Color
    private var appearanceBackground: Color
    private var appearanceCursor: Color?

    struct HistoryRow {
        let absoluteRow: Int
        // Retain the public line identity so an allocator cannot reuse its address.
        let line: BufferLine
        let generation: UInt64
    }

    func presentationLiveTop() -> Int {
        let viewport = terminal.viewportState()
        return terminal.terminalLock.withLock {
            terminal.buffer.totalLinesTrimmed + viewport.maximumTopRow
        }
    }

    func presentationHistory(in range: Range<Int>) -> [HistoryRow] {
        terminal.terminalLock.withLock {
            range.compactMap { row in
                terminal.getScrollInvariantLine(row: row).map {
                    HistoryRow(absoluteRow: row, line: $0, generation: $0.generation)
                }
            }
        }
    }

    func presentationHistoryMatches(_ history: [HistoryRow]) -> Bool {
        terminal.terminalLock.withLock {
            let firstRetained = terminal.buffer.totalLinesTrimmed
            return history.allSatisfy { row in
                if row.absoluteRow < firstRetained { return true }
                guard let line = terminal.getScrollInvariantLine(row: row.absoluteRow) else { return false }
                return line === row.line && line.generation == row.generation
            }
        }
    }

    init(columns: Int, rows: Int, appearance: TerminalAppearance? = nil) throws(TerminalLimitError) {
        try TerminalLimits.validate(columns: columns, rows: rows)
        let delegate = ScreenDelegate()
        self.delegate = delegate
        let terminal = Terminal(
            delegate: delegate,
            options: TerminalOptions(
                cols: columns,
                rows: rows,
                scrollback: TerminalLimits.scrollbackLines,
                enableSixelReported: false,
                kittyGraphics: KittyGraphicsConfiguration(storageLimitBytesPerScreen: 0),
                maximumOscBytes: TerminalLimits.maximumOscBytes
            )
        )
        self.terminal = terminal
        appearanceForeground = terminal.foregroundColor
        appearanceBackground = terminal.backgroundColor
        terminal.terminalLock.withLock {
            terminal.registerOscHandler(code: 9) { [weak delegate] data in
                // OSC 9;4 is progress reporting, not the OSC 9 notification form.
                guard !data.starts(with: [52, 59]), let text = String(bytes: data, encoding: .utf8) else { return }
                delegate?.events.append(.attention(AttentionText.sanitize(text)))
            }
            terminal.registerOscHandler(code: 112) { [weak self] _ in
                guard let self else { return }
                self.terminal.cursorColor = self.appearanceCursor
            }
        }
        if let appearance { setAppearance(appearance) }
        setFocus(false)
    }

    func setFocus(_ focused: Bool) {
        terminal.terminalLock.withLock {
            terminal.setTerminalFocus(focused)
        }
    }

    func setAppearance(_ appearance: TerminalAppearance, resetPalette: Bool = true) {
        terminal.terminalLock.withLock {
            guard self.appearance != appearance else { return }
            let foreground = Self.color(appearance.foreground)
            let background = Self.color(appearance.background)
            let cursor = appearance.cursor.map(Self.color)
            // Unlike LAB strategies, xterm default-color setters leave OSC 4 overrides alone.
            terminal.ansi256PaletteStrategy = .xterm
            if terminal.foregroundColor == appearanceForeground { terminal.foregroundColor = foreground }
            if terminal.backgroundColor == appearanceBackground { terminal.backgroundColor = background }
            if terminal.cursorColor == appearanceCursor { terminal.cursorColor = cursor }
            // A real profile change replaces the palette; a background-only harness handoff
            // must preserve program OSC 4 overrides and their existing indexed-color cells.
            if resetPalette { terminal.installPalette(colors: appearance.ansi.map(Self.color)) }
            appearanceForeground = foreground
            appearanceBackground = background
            appearanceCursor = cursor
            self.appearance = appearance
        }
    }

    private static func color(_ rgb: TerminalAppearance.RGB) -> Color {
        Color(red: UInt16(rgb.red) * 257, green: UInt16(rgb.green) * 257, blue: UInt16(rgb.blue) * 257)
    }

    func feed(_ bytes: [UInt8]) {
        terminal.terminalLock.withLock {
            terminal.feed(byteArray: bytes)
        }
    }

    func resize(columns: Int, rows: Int) throws(TerminalLimitError) {
        try TerminalLimits.validate(columns: columns, rows: rows)
        terminal.terminalLock.withLock {
            terminal.resize(cols: columns, rows: rows)
        }
    }

    func drainReplies() -> [[UInt8]] {
        defer { delegate.replies.removeAll() }
        return delegate.replies
    }

    func drainEvents() -> [ScreenEvent] {
        defer { delegate.events.removeAll() }
        return delegate.events
    }

    func onSynchronizedOutputEnded(_ handler: @escaping @Sendable () -> Void) {
        terminal.terminalLock.withLock { delegate.synchronizedOutputEnded = handler }
    }
}

private final class ScreenDelegate: TerminalDelegate {
    var replies: [[UInt8]] = []
    var events: [ScreenEvent] = []
    var synchronizedOutputEnded: (@Sendable () -> Void)?

    func synchronizedOutputChanged(source: Terminal, active: Bool) {
        if !active { synchronizedOutputEnded?() }
    }

    func send(source: Terminal, data: ArraySlice<UInt8>) {
        replies.append(Array(data))
    }

    func setTerminalTitle(source: Terminal, title: String) {
        events.append(.title(title))
    }

    func bell(source: Terminal) {
        events.append(.bell)
    }

    func notify(source: Terminal, title: String, body: String) {
        events.append(.attention(AttentionText.sanitize("\(title): \(body)")))
    }
}
