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
                         canReceive: Bool = true,
                         pending: AgentMessagingPending? = nil) -> AgentMessagingSession {
        AgentMessagingSession(shortID: shortID, name: name, harness: .claudeCode,
                              directory: "/tmp/repo", branch: "main", status: .idle,
                              availability: canReceive ? .receivesNow : .unsupported,
                              pending: pending)
    }

    private func questionPending(_ requestID: String = "request-9") -> AgentMessagingPending {
        .question(requestID: requestID, questions: [
            AgentMessagingQuestion(
                header: "Color", question: "Which color?",
                options: [.init(label: "Red", description: "Warm"), .init(label: "Blue")],
                multiSelect: false, custom: true),
        ])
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

    @Test func answerCarriesStableQuestionIndexesAndPrintsTheReceipt() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let receipt = AgentMessagingReceipt(
            outcome: .submitted,
            explanation: "Answer submitted — provider acceptance is not proof of a reply or a completed turn.")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.receipt(receipt))])
        defer { server.stop() }
        let result = try run(["agents", "answer", "Build API", "request-9",
                              #"{"0":"Blue","1":["Red","Blue"]}"#],
                             environment: environment(socket: socket))

        #expect(result.status == 0)
        #expect(result.error.isEmpty)
        #expect(String(decoding: result.output, as: UTF8.self) == receipt.explanation + "\n")
        let request = try #require(server.requests.first)
        let answers = try #require(AgentMessagingQuestionAnswers(fields: [
            "0": .text("Blue"),
            "1": .choices(["Red", "Blue"]),
        ]))
        #expect(request.operation == .answer(target: "Build API", requestID: "request-9",
                                              answer: .question(answers)))
    }

    @Test func answerReadsTheSameBoundedJSONFromStdin() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let receipt = AgentMessagingReceipt(outcome: .queued,
            explanation: "Queued — not delivered. The matching wait may redeem it once.")
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.receipt(receipt))])
        defer { server.stop() }
        let result = try run(["agents", "answer", "Build API", "request-9", "-"],
                             environment: environment(socket: socket),
                             input: Data(#"{"0":"Custom teal"}"#.utf8))

        #expect(result.status == 0)
        #expect(String(decoding: result.output, as: UTF8.self) == receipt.explanation + "\n")
        let answers = try #require(AgentMessagingQuestionAnswers(fields: ["0": .text("Custom teal")]))
        #expect(server.requests.first?.operation == .answer(
            target: "Build API", requestID: "request-9", answer: .question(answers)))
    }

    @Test func answerSendsOnlyExactOneShotPermissionDecisions() throws {
        for (flag, answer) in [("--allow-once", AgentMessagingAnswer.allowOnce),
                               ("--deny", .deny)] {
            let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
            let socket = directory.appendingPathComponent("a")
            let receipt = AgentMessagingReceipt(outcome: .submitted,
                                                explanation: "Answer submitted — one shot only.")
            let server = try AgentMessagingTestServer(
                socketURL: socket, responses: [.success(.receipt(receipt))])
            defer { server.stop() }
            let result = try run(["agents", "answer", "Build API", "permission-1", flag],
                                 environment: environment(socket: socket))

            #expect(result.status == 0,
                    "\(flag): \(String(decoding: result.error, as: UTF8.self))")
            #expect(server.requests.first?.operation == .answer(
                target: "Build API", requestID: "permission-1", answer: answer))
        }
    }

    @Test func answerRejectsSavedPolicySpellingsAndMalformedJSONWithoutSending() throws {
        let invalidPayloads = ["--allow-always", "--remember", "--scope=always", "--always",
                               "[]", #"{"0":1}"#, #"{"00":"Blue"}"#, #"{"0":""}"#,
                               #"{"0":["Red","Red"]}"#, #"{"0":{"text":"Blue"}}"#,
                               String(repeating: "x",
                                      count: AgentMessagingProtocol.maximumAnswerJSONBytes + 1)]
        for payload in invalidPayloads {
            let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
            let socket = directory.appendingPathComponent("a")
            let server = try AgentMessagingTestServer(socketURL: socket, responses: [])
            defer { server.stop() }
            let result = try run(["agents", "answer", "Build API", "request-9", payload],
                                 environment: environment(socket: socket))

            #expect(result.status != 0, "\(payload.prefix(24))")
            #expect(result.output.isEmpty)
            #expect(server.requests.isEmpty)
            #expect(!String(decoding: result.error, as: UTF8.self).contains(payload.prefix(24)),
                    "Untrusted answer input is never echoed")
        }
    }

    @Test func humanListShowsHowToTargetPendingWorkWithoutUntrustedDetail() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let question = session("Build API", "11111111", pending: questionPending())
        let permission = session("Human decision", "22222222",
                                 pending: .humanOnlyPermission)
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.listed([question, permission]))])
        defer { server.stop() }
        let result = try run(["agents", "list"], environment: environment(socket: socket))

        #expect(result.status == 0)
        let text = String(decoding: result.output, as: UTF8.self)
        #expect(text.contains("question request-9"))
        #expect(text.contains("permission human-only"))
        #expect(!text.contains("Which color?"), "Free provider text stays in JSON")
        #expect(!text.contains("Red"), "Option text stays in JSON")
    }

    @Test func listJSONCarriesTypedPendingMetadata() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let question = session("Build API", "11111111", pending: questionPending())
        let permission = session("Human decision", "22222222",
                                 pending: .answerablePermission(requestID: "permission-1"))
        let server = try AgentMessagingTestServer(
            socketURL: socket, responses: [.success(.listed([question, permission]))])
        defer { server.stop() }
        let result = try run(["agents", "list", "--json"],
                             environment: environment(socket: socket))

        #expect(result.status == 0)
        let decoded = try JSONDecoder().decode([AgentMessagingSession].self, from: result.output)
        #expect(decoded == [question, permission])
        #expect(decoded[0].pending?.requestID == "request-9")
        #expect(decoded[0].pending?.questions.first?.question == "Which color?")
        #expect(decoded[1].pending?.humanOnly == false)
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
