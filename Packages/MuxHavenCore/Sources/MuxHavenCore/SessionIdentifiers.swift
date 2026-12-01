import Foundation

/// Identity of one Host-created terminal lifetime; never reused and never a UI view.
public struct TerminalSessionID: Hashable, Codable, Sendable {
    public let rawValue: UUID

    public init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// Session identifier supplied by a harness (e.g., OpenCode's `ses_*`).
public struct HarnessSessionID: Hashable, Codable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}
