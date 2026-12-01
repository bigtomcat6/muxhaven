import Foundation
import MuxHavenCore
import MuxHavenIngress
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Ephemeral launch outcome for one Host-owned agent terminal. `nil`
/// orchestration is a child launch: children never receive a credential.
public typealias AgentClaudeLaunchAdapter = @Sendable (
    TerminalLaunchSpec, TerminalSessionID, ClaudeAgentOrchestrationLaunch?
) async throws -> TerminalSession

/// Distinguishes the two Host-owned agent launch kinds at the local seam. The
/// main alone carries an ephemeral credential; a child never inherits one.
enum HostAgentLaunch: Sendable {
    case main(ClaudeAgentOrchestrationLaunch)
    case child

    var orchestration: ClaudeAgentOrchestrationLaunch? {
        if case .main(let value) = self { return value }
        return nil
    }
}

/// One credential-scoped control of an existing child, resolved by the Host.
/// The performer revalidates the exact live provider request at its own write
/// boundary; the Host never supplies a provider or terminal identity.
public enum AgentControlAction: Codable, Equatable, Sendable {
    case send(text: String)
    case answer(requestID: String, values: [String: OpenCodeFormValue])
    case permit(requestID: String, decision: AgentPermissionDecision)
    case stop
}

/// Action-lane seam. Production wiring supplies the LocalTerminalHost call;
/// tests inject a fake. `operationID` is the caller's stable operation identity.
public typealias AgentControlPerformer = @Sendable (
    TerminalSessionID, SessionRecordID, AgentControlAction, UUID
) async throws -> Void

/// Credential and intent helpers shared by the Host actor and the store.
public enum AgentOrchestrationRuntime {
    static let credentialBytes = 32
    static let maximumTextBytes = 65_536

    public static func generateCredential() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<credentialBytes).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString()
    }

    static func credentialHash(_ credential: String) throws -> String {
        guard !credential.isEmpty, credential.utf8.count <= 4_096,
              credential.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }) else {
            throw AgentOrchestrationError.invalidCredential
        }
        #if canImport(CryptoKit)
        return SHA256.hash(data: Data(credential.utf8))
            .map { String(format: "%02x", $0) }.joined()
        #else
        throw AgentOrchestrationError.unsupported
        #endif
    }

    static func intent<T: Encodable>(_ value: T) throws -> String {
        #if canImport(CryptoKit)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        guard data.count <= 1_048_576 else { throw AgentOrchestrationError.invalidRequest }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        throw AgentOrchestrationError.unsupported
        #endif
    }

    static func mainIntent(_ request: AgentMainLaunchRequest) throws -> String {
        struct Input: Encodable {
            let workingDirectory: String
            let firstPrompt: String?
        }
        return try intent(Input(workingDirectory: request.workingDirectory,
                                firstPrompt: request.firstPrompt))
    }

    static func spawnIntent(mainID: SessionRecordID, directory: String, task: String) throws -> String {
        struct Input: Encodable {
            let mainID: SessionRecordID
            let directory: String
            let task: String
        }
        return try intent(Input(mainID: mainID, directory: directory, task: task))
    }

    static func controlIntent(childID: SessionRecordID, action: AgentControlAction) throws -> String {
        struct Input: Encodable {
            let childID: SessionRecordID
            let action: AgentControlAction
        }
        return try intent(Input(childID: childID, action: action))
    }

    static func mainSpec(_ request: AgentMainLaunchRequest) -> TerminalLaunchSpec {
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: request.workingDirectory)
        spec.harness = .claudeCode
        spec.directHarnessStartup = true
        spec.startup = HarnessStartup(harness: .claudeCode, firstPrompt: request.firstPrompt)
        let name = URL(fileURLWithPath: request.workingDirectory).lastPathComponent
        spec.title = name.isEmpty ? "Agent" : "Agent · \(name)"
        return spec
    }

    static func childSpec(directory: String, task: String) -> TerminalLaunchSpec {
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
        spec.harness = .opencode
        spec.title = "Agent child"
        return spec
    }
}
