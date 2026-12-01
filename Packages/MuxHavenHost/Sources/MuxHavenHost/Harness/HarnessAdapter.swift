import Foundation
import MuxHavenCore
import MuxHavenIngress

public struct HarnessLaunchContext: Sendable {
    public var runtimeDirectory: URL
    public var statusSocket: URL
    public var hookExecutable: URL
    public var harnessExecutable: String
    /// Explicit read-only launch snapshot supplied by the caller; never discover global configuration here.
    public var codexNotifyConfiguration: CodexNotifyConfiguration = .unreadable
    public var environment: [String: String] = [:]
    public var openCodeProfile: OpenCodeLaunchProfile = .v1
    /// The caller supplied an existing Claude conversation selector
    /// (`--resume <uuid>`) with startup arguments, so the generated launch must
    /// not add a fresh `--session-id`.
    public var claudeResumesSession: Bool = false
    /// Fresh ephemeral orchestration data for this exact process start or
    /// restore. The Host creates it immediately before launch; it is never a
    /// launch-spec or catalogue field and must not be persisted.
    public var claudeOrchestration: ClaudeAgentOrchestrationLaunch?
    /// User options appended after the generated Claude arguments. They are
    /// checked for ambiguity with the generated settings and prompt.
    public var claudeUserArguments: [String] = []
    /// Only a local-controlled managed Claude launch with a bound messaging
    /// listener enables the private skill and its one narrow Bash rule.
    public var claudeAgentMessaging: Bool = false

    public init(runtimeDirectory: URL, statusSocket: URL, hookExecutable: URL,
                harnessExecutable: String) {
        self.runtimeDirectory = runtimeDirectory
        self.statusSocket = statusSocket
        self.hookExecutable = hookExecutable
        self.harnessExecutable = harnessExecutable
    }

    func launch(for kind: HarnessKind, terminalID: TerminalSessionID) throws -> HarnessLaunch {
        guard HarnessLaunchArguments.isLocalFileURL(statusSocket) else { throw StatusIngressError.unsafeDirectory }
        let result = try HarnessLaunchArguments.make(for: kind, terminalID: terminalID,
            terminalDirectory: runtimeDirectory, hookExecutable: hookExecutable, codexNotify: codexNotifyConfiguration,
            openCodeBridge: kind == .opencode, environment: environment, openCodeProfile: openCodeProfile,
            claudeResumesSession: kind == .claudeCode && claudeResumesSession,
            claudeOrchestration: claudeOrchestration,
            claudeUserArguments: claudeUserArguments,
            claudeAgentMessaging: kind == .claudeCode && claudeAgentMessaging)
        if kind == .opencode, result.environment["MUXHAVEN_OPENCODE_BRIDGE_UNAVAILABLE"] != nil {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.preparationFailed.rawValue)
        }
        var environment = result.environment
        environment[MuxHavenEnvironment.terminalID] = terminalID.rawValue.uuidString
        environment[MuxHavenEnvironment.statusSocket] = statusSocket.path
        if kind == .opencode, openCodeProfile.isV2 {
            environment[MuxHavenEnvironment.openCodeControlSocket] = statusSocket.deletingLastPathComponent().appendingPathComponent("b").path
        }
        return HarnessLaunch(executable: harnessExecutable, arguments: result.arguments,
            environment: environment, generatedFiles: result.generatedFiles, pluginDirectory: result.pluginDirectory,
            claudePluginDirectory: result.claudePluginDirectory)
    }
}

public struct HarnessLaunch: Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    public var generatedFiles: [GeneratedFile]
    public var pluginDirectory: OpenCodePluginDirectory?
    public var claudePluginDirectory: ClaudePluginDirectory?

    public init(executable: String, arguments: [String], environment: [String: String], generatedFiles: [GeneratedFile],
                pluginDirectory: OpenCodePluginDirectory? = nil,
                claudePluginDirectory: ClaudePluginDirectory? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.generatedFiles = generatedFiles
        self.pluginDirectory = pluginDirectory
        self.claudePluginDirectory = claudePluginDirectory
    }
}

public protocol HarnessAdapter {
    static var kind: HarnessKind { get }
    static var capabilities: AdapterCapabilities { get }
    static func launch(terminalID: TerminalSessionID, context: HarnessLaunchContext) throws -> HarnessLaunch
    static func parse(_ payload: Data) -> [ParsedSignal]
}

/// Recovery must preserve a saved absence as well as saved values. In particular,
/// re-inheriting a Host OPENCODE_DB after identity validation targets another database.
enum HarnessLaunchEnvironment {
    /// A Host may itself have been launched from a MuxHaven terminal. Inherited
    /// launch-scoped values would point that child at another terminal's runtime,
    /// so only this launch's explicit spec values may populate them.
    private static let inheritedLaunchKeys: Set<String> = [
        MuxHavenEnvironment.terminalID, MuxHavenEnvironment.statusSocket,
        MuxHavenEnvironment.hook, MuxHavenEnvironment.userZDOTDIR,
        MuxHavenEnvironment.terminalRuntime, MuxHavenEnvironment.startup,
        MuxHavenEnvironment.agentMessagingSocket, MuxHavenEnvironment.agentMessagingToken,
        "MUXHAVEN_USER_ZDOTDIR_UNSET", "MUXHAVEN_OPENCODE_CONFIG",
        "MUXHAVEN_OPENCODE_BRIDGE_ID", "MUXHAVEN_OPENCODE_BRIDGE_UNAVAILABLE",
        "MUXHAVEN_OPENCODE_PROFILE", "MUXHAVEN_OPENCODE_VERSION",
        "MUXHAVEN_OPENCODE_TUI_PID", "MUXHAVEN_OPENCODE_STARTUP_EXECUTABLE",
        "MUXHAVEN_OPENCODE_RECOVERY_PROFILE",
        // A Host identity is launch-owned and never inherited by a child Host,
        // a shell, a saved environment or any OpenCode surface.
        ClaudePermissionIngress.hostIdentityEnvironmentKey,
        // A Host launch opt-in is consumed by that Host. It must never reach a
        // child process, a saved launch environment or a nested Host.
        AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey,
        // Orchestration values belong to one Claude main process. A Host that
        // was itself started from such a terminal must not leak them into
        // ordinary terminals, other harnesses or child shells.
        MuxHavenEnvironment.agent, MuxHavenEnvironment.agentCredential,
        MuxHavenEnvironment.agentSocket,
    ]

    /// Ephemeral orchestration values are owned by this launch's
    /// `HarnessLaunchContext`. A saved spec or recovery record containing one
    /// is a leak, not an override.
    private static let orchestrationKeys: Set<String> = [
        MuxHavenEnvironment.agent, MuxHavenEnvironment.agentCredential,
        MuxHavenEnvironment.agentSocket,
    ]

    static func make(_ spec: TerminalLaunchSpec, base: [String: String]) -> [String: String] {
        var environment = base
        for key in inheritedLaunchKeys { environment.removeValue(forKey: key) }
        if spec.environment["MUXHAVEN_OPENCODE_RECOVERY_PROFILE"] != nil {
            for key in ["OPENCODE_DB", "OPENCODE_CONFIG", "OPENCODE_CONFIG_CONTENT", "OPENCODE_CLI_CONFIG_CONTENT", "OPENCODE_TUI_CONFIG"] {
                environment.removeValue(forKey: key)
            }
        }
        environment.merge(spec.environment) { _, new in new }
        // A saved launch environment from an older Host may contain this key.
        // The policy is Host-launch scoped, so a saved value never re-enables it.
        environment.removeValue(forKey: AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey)
        if let configuration = spec.openCodeConfiguration { environment["OPENCODE_CONFIG"] = configuration.path }
        for key in orchestrationKeys { environment.removeValue(forKey: key) }
        return environment
    }

    /// Storage selectors whose absence in a saved recovery environment must stay
    /// absent. Re-inheriting a Host value would retarget storage that recovery already
    /// validated, so the conversation path clears them before merging the saved values.
    private static let conversationAbsentKeys: Set<String> = [
        "OPENCODE_DB", "OPENCODE_CONFIG", "OPENCODE_CONFIG_CONTENT",
        "OPENCODE_CLI_CONFIG_CONTENT", "OPENCODE_TUI_CONFIG",
        "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
    ]

    /// Effective environment for one conversation surface. It applies the PTY launch
    /// rules: inherited launch scope is dropped, a saved environment's absences stay
    /// absent, and the selected configuration is applied as `OPENCODE_CONFIG`. The same
    /// value drives location, version probing, snapshot capture, session variables and
    /// the saved resume context.
    static func conversation(base: [String: String], saved: [String: String]?,
                             configuration: OpenCodeConfigurationReference?) -> [String: String] {
        var environment = base
        for key in inheritedLaunchKeys { environment.removeValue(forKey: key) }
        if saved != nil {
            for key in conversationAbsentKeys { environment.removeValue(forKey: key) }
        }
        if let saved { environment.merge(saved) { _, new in new } }
        if let configuration { environment["OPENCODE_CONFIG"] = configuration.path }
        environment.removeValue(forKey: ClaudePermissionIngress.hostIdentityEnvironmentKey)
        environment.removeValue(forKey: AgentMessagingOperatorPolicy.peerAnswersEnvironmentKey)
        for key in orchestrationKeys { environment.removeValue(forKey: key) }
        return environment
    }
}
