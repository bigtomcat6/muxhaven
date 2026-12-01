import Foundation
import MuxHavenCore

/// Marker for the local production Host that actually implements agent
/// orchestration. Advertising revision 1 is opt-in: a Host that inherits the
/// `TerminalHost` defaults must never claim it merely because the app build
/// knows about the protocol.
///
/// A conforming Host implements `createAgentMain`, `agentCommand` and `agentUI`
/// and stores children/notices durably. The RPC server only forwards these
/// operations when the conformer reports exactly revision 1.
public protocol AgentOrchestratingHost: TerminalHost {
    /// Exactly `HostRuntimeInfo.currentAgentOrchestrationRevision` when supported.
    var agentOrchestrationRevision: Int? { get }
    func createAgentMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession
    func agentCommand(_ command: AgentCommand, credential: String, operationID: UUID) async throws -> AgentCommandReply
    func agentUI(_ request: AgentUIRequest) async throws -> AgentFamilySnapshot
}

public extension AgentOrchestratingHost {
    var agentOrchestrationRevision: Int? { HostRuntimeInfo.currentAgentOrchestrationRevision }
}
