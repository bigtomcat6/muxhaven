import Foundation

/// Launch-scoped operator policy for peer answers to pending provider prompts.
///
/// The dangerous part of this feature is allowing one terminal's agent to
/// answer another terminal's permission/question wait. It stays off unless the
/// Host process is started with the exact opt-in below. There is deliberately
/// no agent-socket setter and no preference file write: changing it requires a
/// new Host process (and therefore a Host restart), so a compromised peer can
/// never widen its own authority while the Host is running.
public enum AgentMessagingOperatorPolicy {
    public static let peerAnswersEnvironmentKey = "MUXHAVEN_AGENT_MESSAGING_PEER_ANSWERS"

    /// Only the exact value `1` enables the policy. Unset, `0`, any other value
    /// and a malformed environment leave the safe default off.
    public static func peerAnswersEnabled(environment: [String: String]) -> Bool {
        environment[peerAnswersEnvironmentKey] == "1"
    }

    /// Consumes the opt-in at the deliberate Host launch boundary. The key is
    /// removed even when it is disabled so the policy value cannot spill into a
    /// PTY, a saved launch environment or a child Host.
    public static func consumePeerAnswers(environment: inout [String: String]) -> Bool {
        environment.removeValue(forKey: peerAnswersEnvironmentKey) == "1"
    }

    /// Copying form for internal login/probe environments. The policy value is
    /// never inherited by a child process; only the deliberate Host boundary
    /// consumes it for the policy itself.
    public static func removingPeerAnswers(from environment: [String: String]) -> [String: String] {
        var copy = environment
        copy.removeValue(forKey: peerAnswersEnvironmentKey)
        return copy
    }
}
