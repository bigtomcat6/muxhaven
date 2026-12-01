#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing

@Suite(.serialized)
struct AgentMessagingHookTests {
    private static var executable: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent(".build/debug/muxhaven-hook")
    }

    private func runtime() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("amh-" + UUID().uuidString.prefix(8)))
    }

    private func session(_ name: String, _ shortID: String = "11111111",
                         canReceive: Bool = true) -> AgentMessagingSession {
        AgentMessagingSession(shortID: shortID, name: name, harness: .claudeCode,
                              directory: "/tmp/repo", branch: "main", status: .idle,
                              availability: canReceive ? .receivesNow : .unsupported)
    }

    private func environment(socket: URL, token: String = "token",
                             terminal: String? = UUID().uuidString,
                             openCodeSession: String? = nil) -> [String: String] {
        var environment = [MuxHavenEnvironment.agentMessagingSocket: socket.path,
                           MuxHavenEnvironment.agentMessagingToken: token]
        if let terminal { environment[MuxHavenEnvironment.terminalID] = terminal }
        if let openCodeSession { environment["OPENCODE_SESSION_ID"] = openCodeSession }
        return environment
    }

    @Test func listJSONUsesTheTerminalIdentityAndPrintsOnlySessions() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let entry = session("Build API")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.listed([entry]))])
        defer { server.stop() }
        let result = try run(["agents", "list", "--json"],
                             environment: environment(socket: socket))

        #expect(result.status == 0)
        #expect(result.error.isEmpty)
        let decoded = try JSONDecoder().decode([AgentMessagingSession].self, from: result.output)
        #expect(decoded == [entry])
        let request = try #require(server.requests.first)
        #expect(request.operation == .list)
        guard case let .terminal(id, credential) = request.identity else {
            Issue.record("Expected a terminal identity")
            return
        }
        #expect(UUID(uuidString: id) != nil)
        #expect(credential == "token")
    }

    @Test func listHumanOutputIncludesTheReceiverFields() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let entry = session("Build API")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.listed([entry]))])
        defer { server.stop() }
        let result = try run(["agents", "list"], environment: environment(socket: socket))

        #expect(result.status == 0)
        let text = String(decoding: result.output, as: UTF8.self)
        #expect(text.contains("Build API"))
        #expect(text.contains("11111111"))
        #expect(text.contains("claudeCode"))
        #expect(text.contains("/tmp/repo"))
        #expect(text.contains("main"))
        #expect(text.contains("idle"))
        #expect(text.contains("receive"))
    }

    @Test func sendAcceptsBoundedStdinAndPrintsTheHostReceipt() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let receipt = AgentMessagingReceipt(
            outcome: .queued,
            explanation: "Queued — not delivered. The matching Claude Stop hook may deliver it once.")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.receipt(receipt))])
        defer { server.stop() }
        let result = try run(["agents", "send", "Build API", "-"],
                             environment: environment(socket: socket),
                             input: Data("hello\nworld\n".utf8))

        #expect(result.status == 0)
        #expect(result.error.isEmpty)
        #expect(String(decoding: result.output, as: UTF8.self) == receipt.explanation + "\n")
        let request = try #require(server.requests.first)
        #expect(request.operation == .send(target: "Build API", message: "hello\nworld\n"))
    }

    @Test func sendArgumentPrintsSubmittedReceipt() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let receipt = AgentMessagingReceipt(
            outcome: .submitted,
            explanation: "Submitted to OpenCode — acknowledgement is not proof of a reply or a completed turn.")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.receipt(receipt))])
        defer { server.stop() }
        let result = try run(["agents", "send", "Build API", "hello"],
                             environment: environment(socket: socket))

        #expect(result.status == 0)
        #expect(String(decoding: result.output, as: UTF8.self) == receipt.explanation + "\n")
        #expect(server.requests.first?.operation == .send(target: "Build API", message: "hello"))
    }

    @Test func openCodeSessionIsAFallbackIdentityOnlyWithoutATerminalID() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let entry = session("Build API")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.listed([entry]))])
        defer { server.stop() }
        let result = try run(["agents", "list", "--json"],
                             environment: environment(socket: socket, terminal: nil,
                                                      openCodeSession: "ses_test"))

        #expect(result.status == 0)
        let request = try #require(server.requests.first)
        #expect(request.identity == .openCode(sessionID: "ses_test", credential: "token"))
    }

    @Test func invalidTerminalIdentityDoesNotFallBackToAnotherSender() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.listed([]))])
        defer { server.stop() }
        let result = try run(["agents", "list"],
                             environment: environment(socket: socket, terminal: "not-a-uuid",
                                                      openCodeSession: "ses_test"))

        #expect(result.status != 0)
        #expect(String(decoding: result.error, as: UTF8.self).contains("identity"))
        #expect(server.requests.isEmpty)
    }

    @Test func missingEnvironmentReportsAnOlderHostAndNeedsAnUpgrade() throws {
        let result = try run(["agents", "list"], environment: [:])
        #expect(result.status != 0)
        #expect(result.output.isEmpty)
        let text = String(decoding: result.error, as: UTF8.self)
        #expect(text.contains("older Host"))
        #expect(text.contains("relaunch"))
    }

    @Test func refusedReceiptPrintsCandidatesWithoutInventingADelivery() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let first = session("Build API", "11111111")
        let second = session("Build API", "22222222")
        let receipt = AgentMessagingReceipt(
            outcome: .refused,
            explanation: "Not sent — ambiguous target. Candidates: Build API (11111111), Build API (22222222).",
            candidates: [first, second])
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.receipt(receipt))])
        defer { server.stop() }
        let result = try run(["agents", "send", "Build API", "hello"],
                             environment: environment(socket: socket))

        #expect(result.status != 0)
        #expect(result.output.isEmpty)
        let text = String(decoding: result.error, as: UTF8.self)
        #expect(text.contains("ambiguous"))
        #expect(text.contains("Build API (11111111)"))
        #expect(text.contains("Build API (22222222)"))
    }

    @Test func differentHostVersionIsAnUpgradeDiagnostic() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.init(version: AgentMessagingProtocol.version + 1,
                                                          sessions: []))])
        defer { server.stop() }
        let result = try run(["agents", "list"], environment: environment(socket: socket))

        #expect(result.status != 0)
        #expect(String(decoding: result.error, as: UTF8.self).contains("Update the Host"))
    }

    @Test func eofAfterTheRequestReportsAnUnknownOutcomeWithoutRetrying() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let server = try AgentMessagingTestServer(socketURL: socket, responses: [.closeWithoutReply])
        defer { server.stop() }
        let result = try run(["agents", "list"], environment: environment(socket: socket))

        #expect(result.status != 0)
        #expect(String(decoding: result.error, as: UTF8.self).contains("Do not retry automatically"))
        #expect(server.requests.count == 1)
    }

    private func run(_ arguments: [String], environment: [String: String],
                     input: Data? = nil) throws -> (status: Int32, output: Data, error: Data) {
        try #require(FileManager.default.isExecutableFile(atPath: Self.executable.path),
                     "Build muxhaven-hook before executable tests")
        let child = Process(), output = Pipe(), error = Pipe(), stdin = Pipe()
        child.executableURL = Self.executable
        child.arguments = arguments
        child.environment = environment
        child.standardInput = stdin
        child.standardOutput = output
        child.standardError = error
        try child.run()
        if let input { try stdin.fileHandleForWriting.write(contentsOf: input) }
        try stdin.fileHandleForWriting.close()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = error.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return (child.terminationStatus, outputData, errorData)
    }
}
#endif
