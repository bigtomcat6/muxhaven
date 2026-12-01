import Foundation
import MuxHavenCore

/// Launch-scoped values supplied by the Host that started the orchestration
/// main. Missing or malformed values fail before any connection attempt so the
/// helper never falls back to another Host, socket or credential source.
struct AgentEnvironment: Equatable, Sendable {
    let socket: URL
    let credential: String

    static func load(
        _ values: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> AgentEnvironment {
        guard let rawSocket = values[MuxHavenEnvironment.agentSocket], !rawSocket.isEmpty else {
            throw AgentEnvironmentError.missingSocket
        }
        guard rawSocket.hasPrefix("/"), !rawSocket.utf8.contains(0),
              rawSocket.utf8.count < 104, !rawSocket.hasPrefix("file://"),
              URL(fileURLWithPath: rawSocket).standardizedFileURL.path == rawSocket else {
            throw AgentEnvironmentError.invalidSocket
        }
        guard let credential = values[MuxHavenEnvironment.agentCredential],
              !credential.isEmpty else {
            throw AgentEnvironmentError.missingCredential
        }
        guard credential.utf8.count <= 4_096,
              credential.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }) else {
            throw AgentEnvironmentError.invalidCredential
        }
        return AgentEnvironment(
            socket: URL(fileURLWithPath: rawSocket),
            credential: credential)
    }
}

enum AgentEnvironmentError: Error, Equatable, LocalizedError {
    case missingSocket
    case invalidSocket
    case missingCredential
    case invalidCredential

    var errorDescription: String? {
        switch self {
        case .missingSocket:
            "MUXHAVEN_AGENT_SOCKET is not set. Start this terminal from the current MuxHaven Host."
        case .invalidSocket:
            "MUXHAVEN_AGENT_SOCKET is not a valid Host socket path. Start this terminal from the current MuxHaven Host."
        case .missingCredential:
            "MUXHAVEN_AGENT_CREDENTIAL is not set. Start this terminal from the current MuxHaven Host."
        case .invalidCredential:
            "MUXHAVEN_AGENT_CREDENTIAL is not valid. Start this terminal from the current MuxHaven Host."
        }
    }
}
