import Foundation

public struct StatusIngressMessage: Codable, Equatable, Sendable {
    public let terminalID: TerminalSessionID
    public let source: StatusSource
    public let payload: Data

    public init(terminalID: TerminalSessionID, source: StatusSource, payload: Data) {
        self.terminalID = terminalID
        self.source = source
        self.payload = payload
    }
}

public enum MuxHavenEnvironment {
    public static let openCodeServiceSocket = "MUXHAVEN_OPENCODE_SERVICE_SOCKET"
    public static let terminalID = "MUXHAVEN_TERMINAL_ID"
    public static let openCodeControlSocket = "MUXHAVEN_OPENCODE_CONTROL_SOCKET"
    public static let statusSocket = "MUXHAVEN_STATUS_SOCKET"
    /// The `muxhaven-hook` executable that shell integration calls.
    public static let hook = "MUXHAVEN_HOOK"
    /// The Host's dedicated peer-messaging Unix socket. Absence means an older
    /// Host or launch; never contact a different Host as a fallback.
    public static let agentMessagingSocket = "MUXHAVEN_AGENT_MESSAGE_SOCKET"
    /// Launch-scoped credential bound to the terminal or OpenCode service.
    public static let agentMessagingToken = "MUXHAVEN_AGENT_MESSAGE_TOKEN"
    /// The user's own `ZDOTDIR` (or home directory), restored after MuxHaven's startup files run.
    public static let userZDOTDIR = "MUXHAVEN_USER_ZDOTDIR"
    /// The terminal's private runtime subdirectory, where per-launch files are written.
    public static let terminalRuntime = "MUXHAVEN_RUNTIME"
    /// A harness the integration runs once at startup (launch panel); base64 of a JSON string array.
    public static let startup = "MUXHAVEN_STARTUP"
    /// The `muxhaven-agent` helper that a Claude Code orchestration main calls.
    /// Optional: when absent, the prompt resolves `muxhaven-agent` from `PATH`.
    public static let agent = "MUXHAVEN_AGENT"
    /// Ephemeral credential for one orchestration main process. Never persisted.
    public static let agentCredential = "MUXHAVEN_AGENT_CREDENTIAL"
    /// Absolute filesystem path of the Host listener for one orchestration main.
    public static let agentSocket = "MUXHAVEN_AGENT_SOCKET"
}
