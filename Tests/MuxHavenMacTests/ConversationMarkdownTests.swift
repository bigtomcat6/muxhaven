#if os(macOS)
import Foundation
import Testing
@testable import MuxHavenMac

/// Task 14 Markdown splitting: block structure is ours; inline styling is the system
/// AttributedString parser. No third-party Markdown dependency or URI fetch.
struct ConversationMarkdownTests {
    private func text(_ value: AttributedString) -> String { String(value.characters) }

    @Test func blocksParagraphHeadingListTableCode() throws {
        let blocks = ConversationMarkdown.blocks("""
        # Title

        A paragraph with **bold** text.

        - first
        - second

        1. one
        2. two

        | Name | Value |
        | --- | --- |
        | a | 1 |

        ```swift
        let x = 1
        ```

        ---
        """)
        #expect(blocks.count == 7)
        guard case .heading(1, let heading) = blocks[0] else {
            Issue.record("expected a level-one heading")
            return
        }
        #expect(text(heading) == "Title")
        guard case .paragraph(let paragraph) = blocks[1] else {
            Issue.record("expected a paragraph")
            return
        }
        #expect(text(paragraph).contains("A paragraph with"))
        #expect(text(paragraph).contains("bold"))
        let boldRuns = paragraph.runs.filter {
            $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }
        #expect(!boldRuns.isEmpty)

        guard case .list(let bullets, let ordered) = blocks[2] else {
            Issue.record("expected an unordered list")
            return
        }
        #expect(!ordered)
        #expect(bullets.map(text) == ["first", "second"])
        guard case .list(let numbers, let numbersOrdered) = blocks[3] else {
            Issue.record("expected an ordered list")
            return
        }
        #expect(numbersOrdered)
        #expect(numbers.map(text) == ["one", "two"])
        guard case .table(let header, let rows) = blocks[4] else {
            Issue.record("expected a table")
            return
        }
        #expect(header == ["Name", "Value"])
        #expect(rows == [["a", "1"]])
        guard case .code(let language, let code) = blocks[5] else {
            Issue.record("expected a fenced code block")
            return
        }
        #expect(language == "swift")
        #expect(code == "let x = 1")
        #expect(blocks[6] == .rule)
    }

    @Test func unterminatedFenceDuringStreamingIsCode() {
        let blocks = ConversationMarkdown.blocks("""
        Before

        ```swift
        let streaming = true
        """)
        #expect(blocks.count == 2)
        guard case .paragraph(let before) = blocks[0] else {
            Issue.record("expected the leading paragraph")
            return
        }
        #expect(String(before.characters) == "Before")
        guard case .code(let language, let code) = blocks[1] else {
            Issue.record("an unterminated fence must remain code while streaming")
            return
        }
        #expect(language == "swift")
        #expect(code == "let streaming = true")
    }

    @Test func chineseTextAndInlineCodeSurvive() {
        let blocks = ConversationMarkdown.blocks("你好，`世界`。")
        #expect(blocks.count == 1)
        guard case .paragraph(let paragraph) = blocks[0] else {
            Issue.record("expected a paragraph")
            return
        }
        #expect(text(paragraph) == "你好，世界。")
        let codeRuns = paragraph.runs.filter {
            $0.inlinePresentationIntent?.contains(.code) == true
        }
        #expect(codeRuns.map { String(paragraph[$0.range].characters) } == ["世界"])
    }

    @Test func malformedTableFallsBackToParagraph() {
        let blocks = ConversationMarkdown.blocks("""
        | Name | Value |
        | not a separator |
        | a | 1 |
        """)
        #expect(blocks.count == 1)
        guard case .paragraph(let paragraph) = blocks[0] else {
            Issue.record("a malformed table must fall back to a paragraph")
            return
        }
        let value = text(paragraph)
        #expect(value.contains("| Name | Value |"))
        #expect(value.contains("| a | 1 |"))
    }
}
#endif
