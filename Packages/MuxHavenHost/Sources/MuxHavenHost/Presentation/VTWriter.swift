import SwiftTerm

/// Generates only presentation commands; never accepts PTY fragments or query strings.
struct VTWriter {
    private(set) var bytes: [UInt8] = []

    mutating func append(_ text: String) { bytes.append(contentsOf: text.utf8) }
    mutating func cup(row: Int, column: Int = 1) { append("\u{1B}[\(row);\(column)H") }
    mutating func mode(_ number: Int, _ enabled: Bool) { append("\u{1B}[?\(number)\(enabled ? "h" : "l")") }
    mutating func shiftCapture(_ enabled: Bool) { append(enabled ? "\u{1B}[>1s" : "\u{1B}[>0s") }

    static func isDefault(_ attribute: Attribute) -> Bool {
        attribute.fg == .defaultColor && attribute.bg == .defaultColor
            && attribute.style.isEmpty && attribute.underlineStyle == .none && attribute.underlineColor == nil
    }

    mutating func attribute(_ value: Attribute, from previous: Attribute?) {
        guard value != previous else { return }
        // Reset-and-set is a bounded SGR difference, including removed decorations.
        var parameters = ["0"]
        for (style, code): (CharacterStyle, Int) in [
            (.bold, 1), (.dim, 2), (.italic, 3), (.blink, 5),
            (.inverse, 7), (.invisible, 8), (.crossedOut, 9)
        ] where value.style.contains(style) {
            parameters.append(String(code))
        }
        if value.style.contains(.underline) {
            parameters.append("4:\(value.underlineStyle.rawValue)")
        }
        parameters += colorParameters(value.fg, channel: 38)
        parameters += colorParameters(value.bg, channel: 48)
        if let color = value.underlineColor { parameters += colorParameters(color, channel: 58) }
        append("\u{1B}[\(parameters.joined(separator: ";"))m")
    }

    private func colorParameters(_ color: Attribute.Color, channel: Int) -> [String] {
        switch color {
        case .ansi256(let code): ["\(channel);5;\(code)"]
        case .trueColor(let r, let g, let b): ["\(channel);2;\(r);\(g);\(b)"]
        case .defaultColor, .defaultInvertedColor: []
        }
    }

    mutating func text(_ text: String) {
        // Cells are parsed values, but filter controls defensively at the wire boundary.
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x20 && !(0x7F...0x9F).contains(scalar.value) {
                append(String(scalar))
            } else {
                append(" ")
            }
        }
    }

    mutating func row(_ cells: [TerminalCellSnapshot]) {
        append("\u{1B}[0m")
        let end = cells.lastIndex { cell in
            cell.width > 0 && (cell.text != " " && cell.text != "\0" && !cell.text.isEmpty || !Self.isDefault(cell.attribute))
        }
        var pen: Attribute?
        if let end {
            if cells[...end].contains(where: { !$0.text.utf8.allSatisfy({ $0 < 0x80 }) }) {
                // Paint Unicode cells onto blank predecessors so independent graphemes cannot join.
                append("\u{1B}[2K")
                for index in (0...end).reversed() where cells[index].width > 0 {
                    let cell = cells[index]
                    append("\u{1B}[\(index + 1)G")
                    attribute(cell.attribute, from: pen)
                    pen = cell.attribute
                    text(cell.text.isEmpty ? " " : cell.text)
                }
                append("\u{1B}[0m")
                return
            }
            for cell in cells[...end] where cell.width > 0 {
                attribute(cell.attribute, from: pen)
                pen = cell.attribute
                text(cell.text.isEmpty ? " " : cell.text)
            }
        }
        append("\u{1B}[0m\u{1B}[K")
    }

    mutating func color(_ number: Int, _ color: Color, index: Int? = nil) {
        func hex(_ value: UInt16) -> String {
            let raw = String(value, radix: 16)
            return String(repeating: "0", count: 4 - raw.count) + raw
        }
        let entry = index.map { "\($0);" } ?? ""
        append("\u{1B}]\(number);\(entry)rgb:\(hex(color.red))/\(hex(color.green))/\(hex(color.blue))\u{1B}\\")
    }

    mutating func cursorStyle(_ cursor: RenderSnapshotCursor) {
        let code: Int
        switch cursor.style {
        case .blinkBlock: code = 1
        case .steadyBlock: code = 2
        case .blinkUnderline: code = 3
        case .steadyUnderline: code = 4
        case .blinkBar: code = 5
        case .steadyBar: code = 6
        }
        append("\u{1B}[\(code) q")
        mode(12, cursor.blink)
    }
}
