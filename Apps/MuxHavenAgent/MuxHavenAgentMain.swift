import Foundation
#if canImport(Darwin)
import MuxHavenCore
import MuxHavenHost
#if canImport(Darwin)
import Darwin
#endif

/// Scoped helper for one Host-owned agent main. The whitelist is parsed before
/// any environment or socket is consulted; there is no arbitrary RPC, socket,
/// credential, Host-start or terminal-input path.
@main
enum MuxHavenAgentMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        do {
            let invocation = try AgentCommandLine.parse(Array(CommandLine.arguments.dropFirst()))
            let environment = try AgentEnvironment.load()
            let client = try AgentClient(environment: environment)
            do {
                try await client.run(invocation)
                await client.host.disconnect()
            } catch {
                await client.host.disconnect()
                throw error
            }
        } catch let error as AgentCommandLineError {
            fail(error.errorDescription ?? AgentCommandLine.usage, status: 2)
        } catch let error as AgentEnvironmentError {
            fail(error.errorDescription ?? "The agent launch environment is invalid.")
        } catch {
            fail(describe(error))
        }
    }

    private static func fail(_ message: String, status: Int32 = 1) -> Never {
        FileHandle.standardError.write(Data("muxhaven-agent: \(message)\n".utf8))
        exit(status)
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? AgentCLIError, let description = error.errorDescription {
            return description
        }
        if let error = error as? AgentOrchestrationError, let description = error.errorDescription {
            return description
        }
        if case TerminalHostError.launchFailed(let reason) = error {
            return reason
        }
        return error.localizedDescription
    }
}
#else
@main
enum MuxHavenAgentMain {
    static func main() {
        FileHandle.standardError.write(Data("muxhaven-agent: macOS required\n".utf8))
    }
}
#endif
