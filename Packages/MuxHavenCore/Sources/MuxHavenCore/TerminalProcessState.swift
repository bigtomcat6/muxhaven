/// Lifecycle of the process the Host launched for one terminal.
///
/// Independent of `AgentStatus`: a harness can finish while its shell keeps running,
/// and an exit code says nothing about whether an agent's work succeeded.
public enum TerminalProcessState: Codable, Equatable, Sendable {
    case starting
    case running
    case interrupted
    case terminating
    case exited(code: Int32?)
    case failedToStart(reason: String)
    /// The directory names a current attempt, but its owning Host has not
    /// published that attempt's catalogue row. This is an explicit absence of
    /// evidence, never an ended or interrupted result.
    case unavailable

    /// Whether the terminal still occupies a live slot in the Host.
    public var isLive: Bool {
        switch self {
        case .starting, .running, .terminating: true
        case .exited, .failedToStart, .interrupted, .unavailable: false
        }
    }
}
