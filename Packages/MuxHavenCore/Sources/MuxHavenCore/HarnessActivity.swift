import Foundation

/// The scenarios a harness adapter can observe; status the harness cannot report is never shown.
public struct AdapterCapabilities: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let started = Self(rawValue: 1 << 0)
    public static let inputRequested = Self(rawValue: 1 << 1)
    public static let inputProvided = Self(rawValue: 1 << 2)
    public static let succeeded = Self(rawValue: 1 << 3)
    public static let failed = Self(rawValue: 1 << 4)
    public static let cancelled = Self(rawValue: 1 << 5)
    public static let retry = Self(rawValue: 1 << 6)
    public static let sessionBinding = Self(rawValue: 1 << 7)
    public static let liveMonitoring = Self(rawValue: 1 << 8)
}

/// What the Host knows about the harness running in a terminal, published in the catalogue.
public struct HarnessActivity: Codable, Equatable, Sendable {
    /// The harness running now; it can differ from the kind the terminal was launched as.
    public var harness: HarnessKind
    public var capabilities: AdapterCapabilities
    public var status: TerminalStatus
    /// Set when the harness exits; the last status stays visible as history.
    public var ended: Bool

    public init(harness: HarnessKind, capabilities: AdapterCapabilities, status: TerminalStatus, ended: Bool = false) {
        self.harness = harness
        self.capabilities = capabilities
        self.status = status
        self.ended = ended
    }
}

/// A harness the launch panel starts in a new terminal, with an optional first prompt.
public struct HarnessStartup: Codable, Equatable, Sendable {
    public var harness: HarnessKind
    public var firstPrompt: String?
    public var resumeSessionID: HarnessSessionID?

    public init(harness: HarnessKind, firstPrompt: String? = nil, resumeSessionID: HarnessSessionID? = nil) {
        self.harness = harness
        self.firstPrompt = firstPrompt
        self.resumeSessionID = resumeSessionID
    }
}
