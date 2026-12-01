import Foundation

public enum TerminalLimitError: Error, Equatable {
    case invalidSize(columns: Int, rows: Int)
}

public enum TerminalLimits {
    public static let minColumns = 2
    public static let minRows = 2
    public static let maxColumns = 512
    public static let maxRows = 256
    public static let defaultColumns = 80
    public static let defaultRows = 24
    public static let scrollbackLines = 2_000
    public static let maximumOscBytes = 4_194_304
    public static let maxLiveTerminals = 32
    public static let retainedEndedRecords = 100
    public static let finalDrainTimeout: TimeInterval = 2
    public static let budgetBytesPerTerminal = 67_108_864

    public static func validate(columns: Int, rows: Int) throws(TerminalLimitError) {
        guard (minColumns...maxColumns).contains(columns), (minRows...maxRows).contains(rows) else {
            throw .invalidSize(columns: columns, rows: rows)
        }
    }
}
