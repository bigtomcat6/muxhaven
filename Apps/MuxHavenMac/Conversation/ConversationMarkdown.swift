#if os(macOS)
import Foundation

/// The block structure the native timeline renders itself. Inline emphasis, code spans
/// and links use the system AttributedString Markdown parser; there is no dependency.
enum ConversationMarkdownBlock: Equatable {
    case paragraph(AttributedString)
    case heading(Int, AttributedString)
    case list([AttributedString], ordered: Bool)
    case table(header: [String], rows: [[String]])
    case code(language: String?, text: String)
    case rule
}

enum ConversationMarkdown {
    static func blocks(_ source: String) -> [ConversationMarkdownBlock] {
        let lines = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var blocks: [ConversationMarkdownBlock] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                index += 1
                continue
            }
            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.hasPrefix("```") {
                        index += 1
                        break
                    }
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(language: language.isEmpty ? nil : language,
                                    text: code.joined(separator: "\n")))
                continue
            }
            if let heading = heading(trimmed) {
                blocks.append(.heading(heading.level, inline(heading.text)))
                index += 1
                continue
            }
            if isRule(trimmed) {
                blocks.append(.rule)
                index += 1
                continue
            }
            if isTableStart(lines, at: index) {
                let header = cells(lines[index])
                var rows: [[String]] = []
                var rowIndex = index + 2
                while rowIndex < lines.count {
                    let candidate = lines[rowIndex]
                    let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                    guard !candidateTrimmed.isEmpty, candidate.contains("|") else { break }
                    var values = Array(cells(candidate).prefix(header.count))
                    if values.count < header.count {
                        values.append(contentsOf: repeatElement(
                            "", count: header.count - values.count
                        ))
                    }
                    rows.append(values)
                    rowIndex += 1
                }
                blocks.append(.table(header: header, rows: rows))
                index = rowIndex
                continue
            }
            if let list = listMarker(trimmed) {
                var items: [AttributedString] = []
                let ordered = list.ordered
                var itemIndex = index
                while itemIndex < lines.count {
                    let candidate = lines[itemIndex].trimmingCharacters(in: .whitespaces)
                    guard !candidate.isEmpty, let marker = listMarker(candidate),
                          marker.ordered == ordered else { break }
                    items.append(inline(marker.content))
                    itemIndex += 1
                }
                blocks.append(.list(items, ordered: ordered))
                index = itemIndex
                continue
            }
            var paragraph: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if !paragraph.isEmpty, startsBlock(lines, at: index) { break }
                paragraph.append(candidate)
                index += 1
            }
            blocks.append(.paragraph(inline(paragraph.joined(separator: " "))))
        }
        return blocks
    }

    static func inline(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let value = try? AttributedString(markdown: source, options: options) {
            return value
        }
        return AttributedString(source)
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes),
              line.dropFirst(hashes).first == " " else { return nil }
        let text = String(line.dropFirst(hashes + 1))
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (hashes, text)
    }

    private static func isRule(_ line: String) -> Bool {
        guard line.count >= 3, let first = line.first, "-*_".contains(first) else {
            return false
        }
        return line.allSatisfy { $0 == first }
    }

    private static func listMarker(_ line: String) -> (ordered: Bool, content: String)? {
        guard let match = line.range(
            of: #"^(?:[-*+]|\d+[.)])\s+"#, options: .regularExpression
        ) else { return nil }
        let marker = line[match]
        let ordered = marker.first?.isNumber == true
        return (ordered, String(line[match.upperBound...]))
    }

    private static func cells(_ line: String) -> [String] {
        var value = line.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("|") { value.removeFirst() }
        if value.hasSuffix("|") { value.removeLast() }
        return value.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func isSeparator(_ line: String) -> Bool {
        let values = cells(line)
        guard !values.isEmpty, line.contains("|") || values.count > 1 else {
            return false
        }
        return values.allSatisfy {
            $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil
        }
    }

    private static func isTableStart(_ lines: [String], at index: Int) -> Bool {
        guard lines[index].contains("|"), index + 1 < lines.count else { return false }
        return isSeparator(lines[index + 1])
    }

    private static func startsBlock(_ lines: [String], at index: Int) -> Bool {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") || heading(trimmed) != nil || isRule(trimmed) {
            return true
        }
        if listMarker(trimmed) != nil { return true }
        return isTableStart(lines, at: index)
    }
}
#endif
