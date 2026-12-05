#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

/// Narrow boundary the Mac GUI uses for local agent orchestration. Production
/// forwards to the active `TerminalHost`; tests provide a fake that never
/// touches PTYs or RPC. The three operations map 1:1 to the Host contract so
/// revision gating stays at the Host boundary, not in this adapter.
protocol AgentOrchestrationClient: Sendable {
    func runtimeInfo() async -> HostRuntimeInfo?
    func createMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession
    func snapshot() async throws -> AgentFamilySnapshot
    func returnControl(child: SessionRecordID) async throws
    func acknowledgeNotice(id: UUID) async throws
}

/// Default client that delegates to whichever `TerminalHost` the app is
/// currently bound to. Revision checks and unsupported errors come from the
/// Host itself; this wrapper only preserves the narrow surface the GUI needs.
struct HostAgentOrchestrationClient: AgentOrchestrationClient {
    private let host: any TerminalHost

    init(host: any TerminalHost) {
        self.host = host
    }

    func runtimeInfo() async -> HostRuntimeInfo? {
        await host.runtimeInfo()
    }

    func createMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession {
        try await host.createAgentMain(request, operationID: operationID)
    }

    func snapshot() async throws -> AgentFamilySnapshot {
        try await host.agentUI(.snapshot)
    }

    func returnControl(child: SessionRecordID) async throws {
        _ = try await host.agentUI(.returnControl(child: child))
    }

    func acknowledgeNotice(id: UUID) async throws {
        _ = try await host.agentUI(.acknowledgeNotice(id: id))
    }
}
#endif