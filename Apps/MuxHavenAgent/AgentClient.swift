#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenHost
#if canImport(Darwin)
import Darwin
#endif

/// Connects only to the launch-supplied endpoint. There is deliberately no
/// namespace, socket-path, credential or service-start fallback: an absent Host
/// fails instead of spawning or finding another one.
struct AgentClient: Sendable {
    let environment: AgentEnvironment
    let host: RemoteTerminalHost

    init(environment: AgentEnvironment) throws {
        let paths: HostServicePaths
        do {
            paths = try HostServicePaths(agentSocket: environment.socket)
        } catch {
            throw AgentCLIError.hostUnavailable
        }
        host = RemoteTerminalHost(
            paths: paths,
            ensureService: { throw AgentCLIError.hostUnavailable })
        self.environment = environment
    }

    func run(_ invocation: AgentInvocation) async throws {
        switch invocation {
        case .spawn(let directory, let task):
            let reply = try await command(.spawn(directory: directory, task: task))
            guard case .spawned(let child) = reply else {
                throw AgentCLIError.protocolViolation("spawn returned \(reply)")
            }
            try AgentOutput.writeLine(child.rawValue.uuidString)
        case .send(let child, let text):
            try await accepted(.send(child: child, text: text))
        case .answer(let child, let requestID, let values):
            try await accepted(.answer(child: child, requestID: requestID, values: values))
        case .permit(let child, let requestID, let decision):
            try await accepted(.permit(child: child, requestID: requestID, decision: decision))
        case .stop(let child):
            try await accepted(.stop(child: child))
        case .notifyUser(let message):
            try await accepted(.notifyUser(message: message))
        case .list(let json):
            let reply = try await command(.list)
            guard case .children(let children) = reply else {
                throw AgentCLIError.protocolViolation("list returned \(reply)")
            }
            try AgentOutput.childList(children, json: json)
        case .status(let child, let json):
            let reply = try await command(.status(child: child))
            guard case .status(let status) = reply else {
                throw AgentCLIError.protocolViolation("status returned \(reply)")
            }
            try AgentOutput.childStatus(status, json: json)
        case .wait:
            try await waitForEvent()
        }
    }

    private func command(_ command: AgentCommand, operationID: UUID = UUID()) async throws -> AgentCommandReply {
        try await host.agentCommand(
            command, credential: environment.credential, operationID: operationID)
    }

    private func accepted(_ command: AgentCommand) async throws {
        let reply = try await self.command(command)
        guard case .accepted = reply else {
            throw AgentCLIError.protocolViolation("the command was not accepted")
        }
    }

    private func waitForEvent() async throws {
        let driver = AgentWaitDriver(
            perform: { [environment, host] command, operationID in
                try await host.agentCommand(
                    command, credential: environment.credential, operationID: operationID)
            },
            emit: { event in
                try AgentOutput.writeJSON(event)
            })
        try await driver.run()
    }
}
#endif
