import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenAgent

struct AgentEnvironmentTests {
    private let socket = "/tmp/muxhaven agent.sock/c"

    @Test func loadsTheLaunchScopedValues() throws {
        let environment = try AgentEnvironment.load([
            MuxHavenEnvironment.agentSocket: socket,
            MuxHavenEnvironment.agentCredential: "synthetic-credential-1",
        ])
        #expect(environment.socket.path == socket)
        #expect(environment.credential == "synthetic-credential-1")
    }

    @Test func missingValuesHaveClearMessages() {
        #expect(throws: AgentEnvironmentError.missingSocket) {
            try AgentEnvironment.load([:])
        }
        #expect(throws: AgentEnvironmentError.missingCredential) {
            try AgentEnvironment.load([MuxHavenEnvironment.agentSocket: socket])
        }
        #expect(AgentEnvironmentError.missingSocket.errorDescription?
            .contains("MUXHAVEN_AGENT_SOCKET") == true)
        #expect(AgentEnvironmentError.missingCredential.errorDescription?
            .contains("MUXHAVEN_AGENT_CREDENTIAL") == true)
    }

    @Test func rejectsNonLaunchSocketPaths() {
        for value in ["", "relative/c", "file:///tmp/agent/c", "/tmp/../agent/c"] {
            #expect(throws: AgentEnvironmentError.self) {
                try AgentEnvironment.load([
                    MuxHavenEnvironment.agentSocket: value,
                    MuxHavenEnvironment.agentCredential: "credential",
                ])
            }
        }
    }

    @Test func rejectsMalformedCredentialsWithoutEchoingThem() {
        #expect(throws: AgentEnvironmentError.missingCredential) {
            try AgentEnvironment.load([
                MuxHavenEnvironment.agentSocket: socket,
                MuxHavenEnvironment.agentCredential: "",
            ])
        }
        for value in ["has space", "line\nbreak", String(repeating: "x", count: 4_097)] {
            #expect(throws: AgentEnvironmentError.invalidCredential) {
                try AgentEnvironment.load([
                    MuxHavenEnvironment.agentSocket: socket,
                    MuxHavenEnvironment.agentCredential: value,
                ])
            }
        }
        let description = AgentEnvironmentError.invalidCredential.errorDescription ?? ""
        #expect(description.contains("MUXHAVEN_AGENT_CREDENTIAL"))
        #expect(!description.contains("line"))
    }
}
