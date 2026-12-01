import Foundation

/// Stable recovery failure reasons carried by the existing launchFailed wire message.
/// Clients resolve these categories through their own localized resources.
public enum OpenCodeRecoveryIssue: String, CaseIterable, Sendable {
    case invalidTarget = "The saved OpenCode project or session is unavailable"
    case conversationMissing = "The saved OpenCode conversation was not found in this storage location"
    case directoryMismatch = "The saved OpenCode conversation belongs to a different directory"
    case originalDirectoryUnavailable = "This OpenCode conversation's original directory no longer exists or cannot be read, for example a removed worktree. Recreate it or start a new conversation."
    case childConversation = "The saved OpenCode ID belongs to a child conversation; confirm its main conversation before restoring"
    case parentMissing = "The saved OpenCode child conversation has a missing main conversation"
    case invalidAncestry = "The saved OpenCode conversation ancestry could not be verified"
    case invalidMetadata = "OpenCode returned invalid history metadata"
    case historyUnavailable = "OpenCode could not read its saved sessions"
    case historyTimedOut = "OpenCode history check timed out"
    case historyTooLarge = "OpenCode history metadata is too large"
    case openCodeUnavailable = "OpenCode is unavailable"
    case runtimeTransition = "Confirm the verified conversation before restoring with OpenCode 2.1.4"
    case runtimeDowngrade = "A saved OpenCode v2 conversation cannot be restored through a v1 runtime"
    case discoveryUnavailable = "The login shell could not locate OpenCode for recovery"
    // Older Hosts combine missing identity and directory mismatch into one failure.
    case legacyTargetUnavailable = "The saved OpenCode conversation was not found in this project and storage location"
}

/// Only nonsecret paths needed to reopen OpenCode's native storage and project context.
public struct OpenCodeLaunchContext: Codable, Equatable, Sendable {
    public var workingDirectory: String
    public var home: String
    public var dataHome: String?
    public var configHome: String?
    public var stateHome: String?
    /// Ephemeral attribution for the currently launched TUI, never reused by recovery.
    public var bridgeID: UUID?
    public var profile: OpenCodeLaunchProfile?
    public var reportedVersion: String?
    public var databaseOverride: String?

    public init(workingDirectory: String, home: String, dataHome: String? = nil,
                configHome: String? = nil, stateHome: String? = nil) {
        self.workingDirectory = workingDirectory; self.home = home
        self.dataHome = dataHome; self.configHome = configHome; self.stateHome = stateHome
    }

    public static func capture(directory: String, environment: [String: String]) -> Self {
        func path(_ key: String) -> String? { environment[key].flatMap { $0.isEmpty ? nil : $0 } }
        var context = Self(workingDirectory: directory, home: path("HOME") ?? FileManager.default.homeDirectoryForCurrentUser.path,
                    dataHome: path("XDG_DATA_HOME"), configHome: path("XDG_CONFIG_HOME"), stateHome: path("XDG_STATE_HOME"))
        context.profile = path("MUXHAVEN_OPENCODE_PROFILE").flatMap(OpenCodeLaunchProfile.init(rawValue:))
        context.reportedVersion = path("MUXHAVEN_OPENCODE_VERSION")
        context.databaseOverride = path("OPENCODE_DB")
        context.bridgeID = path("MUXHAVEN_OPENCODE_BRIDGE_ID").flatMap(UUID.init(uuidString:))
        return context
    }

    public var isValid: Bool {
        guard databaseOverride.map({ !$0.utf8.contains(0) && $0.utf8.count <= 8_192 && !$0.isEmpty }) ?? true,
              reportedVersion.map({ $0.utf8.count <= 128 && $0.rangeOfCharacter(from: .controlCharacters) == nil }) ?? true else { return false }
        return [workingDirectory, home, dataHome, configHome, stateHome].compactMap { $0 }.allSatisfy {
            $0.hasPrefix("/") && !$0.utf8.contains(0) && $0.utf8.count <= 8_192
        }
    }

    public var environment: [String: String] {
        var values = ["HOME": home]
        values["XDG_DATA_HOME"] = dataHome
        values["XDG_CONFIG_HOME"] = configHome
        values["XDG_STATE_HOME"] = stateHome
        values["OPENCODE_DB"] = databaseOverride
        return values
    }
}

public struct OpenCodeResumeContext: Codable, Equatable, Sendable {
    public enum Evidence: String, Codable, Sendable { case lastPrompt, managedResume, explicitSelection }
    public var sessionID: HarnessSessionID
    public var launch: OpenCodeLaunchContext
    public var configuration: OpenCodeConfigurationReference?
    public var observedAt: Date
    public var evidence: Evidence

    public init(sessionID: HarnessSessionID, launch: OpenCodeLaunchContext,
                configuration: OpenCodeConfigurationReference? = nil,
                observedAt: Date = Date(), evidence: Evidence = .lastPrompt) {
        self.sessionID = sessionID; self.launch = launch; self.configuration = configuration
        self.observedAt = observedAt; self.evidence = evidence
    }

    public var isValid: Bool {
        let value = sessionID.rawValue
        return launch.isValid && value.hasPrefix("ses") && value.utf8.count <= 256
            && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }
    }
}
