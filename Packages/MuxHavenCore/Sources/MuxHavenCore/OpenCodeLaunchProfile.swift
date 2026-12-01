/// Supported OpenCode transports, independent of the MuxHaven release version.
public enum OpenCodeLaunchProfile: String, Codable, Sendable {
    // Keep this historical wire value: older clients must still decode v2 records.
    // reportedVersion carries the exact installed release independently.
    case v1, v2_1_4

    public var isV2: Bool {
        switch self {
        case .v1: false
        case .v2_1_4: true
        }
    }

    /// Stable 2.2.x, 2.3.x and 2.4.x patch releases share the versioned TUI and
    /// native-tab contract; 2.3.x remains a trial admission and 2.4.x is stable.
    /// Whole-string numeric matching rejects prerelease/build suffixes and future
    /// 2.5+ minors.
    public static func supportsNativeTabs(in version: String?) -> Bool {
        version?.wholeMatch(of: /2\.[234]\.[0-9]+/) != nil
    }

    public func accepts(_ version: String?) -> Bool {
        switch self {
        case .v1: version?.hasPrefix("1.") == true
        case .v2_1_4: version == "2.1.4" || Self.supportsNativeTabs(in: version)
        }
    }
}

/// Raw error identities stay compatible with older Hosts; clients resolve current display copy.
public enum OpenCodeLaunchIssue: String, Error, CaseIterable, Sendable {
    case unsupportedRuntime = "This OpenCode runtime is not verified; use a normal shell or install a supported version"
    case cliInitializationRequired = "OpenCode 2.1.4 must initialize its CLI configuration in a normal shell before integration can preserve existing TUI plugins"
    case preparationFailed = "OpenCode integration preparation failed; check its CLI configuration and private runtime access"
    case olderHost = "The running Host cannot launch version-aware OpenCode; finish your tasks and choose Update Background Host in Settings"
    case sharedServiceUnavailable = "OpenCode shared service is unavailable; retry or update the background Host"
    case serviceStartupTimedOut = "Starting the shared OpenCode service timed out; retry without ending other sessions"
    case sharedCleanupUnconfirmed = "Some OpenCode work could not be safely ended; other sessions were preserved"
}
