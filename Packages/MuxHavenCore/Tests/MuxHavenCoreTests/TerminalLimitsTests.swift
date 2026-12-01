import Testing
@testable import MuxHavenCore

@Suite("Terminal limits")
struct TerminalLimitsTests {
    @Test("Sizes outside the approved grid are rejected without clamping")
    func limitsRejectOutOfRange() throws {
        for (columns, rows) in [
            (0, 24), (1, 24), (80, 0), (80, 1), (513, 24), (80, 257), (-1, 2),
            (Int.max, Int.min)
        ] {
            #expect(throws: TerminalLimitError.invalidSize(columns: columns, rows: rows)) {
                try TerminalLimits.validate(columns: columns, rows: rows)
            }
        }
        try TerminalLimits.validate(columns: 512, rows: 256)
        try TerminalLimits.validate(columns: 2, rows: 2)
        try TerminalLimits.validate(
            columns: TerminalLimits.defaultColumns, rows: TerminalLimits.defaultRows
        )
    }
}
