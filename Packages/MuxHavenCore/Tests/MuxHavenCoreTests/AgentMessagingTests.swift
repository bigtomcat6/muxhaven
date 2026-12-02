import Foundation
import MuxHavenCore
import Testing

struct AgentMessagingTests {
    private let terminal = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!.uuidString

    @Test func requestUsesTheStableCrossTaskWireShape() throws {
        let request = AgentMessagingRequest(
            identity: .terminal(id: terminal, credential: "terminal-token"),
            operation: .send(target: "Build API", message: "hello\nworld"))
        let decoded = try JSONDecoder().decode(AgentMessagingRequest.self,
                                                from: JSONEncoder().encode(request))
        #expect(decoded == request)
        #expect(decoded.isWellFormed)
        let object = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(request)) as? [String: Any])
        let identity = try #require(object["identity"] as? [String: Any])
        let operation = try #require(object["operation"] as? [String: Any])
        #expect(object["version"] as? Int == AgentMessagingProtocol.version)
        #expect(identity["type"] as? String == "terminal")
        #expect(identity["id"] as? String == terminal)
        #expect(identity["credential"] as? String == "terminal-token")
        #expect(operation["type"] as? String == "send")
        #expect(operation["target"] as? String == "Build API")
        #expect(operation["message"] as? String == "hello\nworld")

        let openCode = AgentMessagingRequest(
            identity: .openCode(sessionID: "ses_test", credential: "service-token"), operation: .list)
        let openCodeObject = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(openCode)) as? [String: Any])
        let openCodeIdentity = try #require(openCodeObject["identity"] as? [String: Any])
        let list = try #require(openCodeObject["operation"] as? [String: Any])
        #expect(openCodeIdentity["type"] as? String == "openCode")
        #expect(openCodeIdentity["sessionID"] as? String == "ses_test")
        #expect(list["type"] as? String == "list")
    }

    @Test func invalidRequestsAreRejectedAtTheTransportBoundary() {
        #expect(AgentMessagingIdentity.terminal(id: "not-a-uuid", credential: "token").isValid == false)
        #expect(AgentMessagingIdentity.terminal(id: terminal.lowercased(),
                                                credential: "token").isValid)
        #expect(AgentMessagingIdentity.terminal(id: terminal, credential: "").isValid == false)
        #expect(AgentMessagingIdentity.openCode(sessionID: "", credential: "token").isValid == false)
        #expect(AgentMessagingIdentity.openCode(sessionID: "ses\u{0}bad", credential: "token").isValid == false)

        let tooLong = String(repeating: "x", count: AgentMessagingProtocol.maximumMessageBytes + 1)
        #expect(AgentMessagingOperation.send(target: "Build API", message: tooLong).isValid == false)
        #expect(AgentMessagingOperation.send(target: "", message: "hello").isValid == false)
        #expect(AgentMessagingOperation.send(
            target: String(repeating: "x", count: AgentMessagingProtocol.maximumTargetBytes + 1),
            message: "hello").isValid == false)
        #expect(AgentMessagingOperation.send(target: "Build API", message: " \n\t ").isValid == false)
    }

    @Test func responseRequiresExactlyOneTypedPayload() {
        let target = session("Build API")
        let listed = AgentMessagingResponse.listed([target])
        #expect(listed.isValid)
        #expect(listed.sessions == [target])

        let receipt = AgentMessagingReceipt(outcome: .queued, explanation: "Queued — not delivered.")
        let sent = AgentMessagingResponse.receipt(receipt)
        #expect(sent.isValid)
        #expect(sent.receipt == receipt)

        let refused = AgentMessagingResponse.receipt(
            .refused("Not sent — ambiguous target.",
                     candidates: [target, session("Build API")]))
        #expect(refused.isValid)
        #expect(refused.receipt?.candidates.count == 2)

        #expect(!AgentMessagingResponse(sessions: [], receipt: receipt).isValid)
        #expect(!AgentMessagingResponse().isValid)
    }

    @Test func targetLookupIsExactAndReportsAmbiguity() {
        let first = session("Build API", id: "11111111-2222-4333-8444-555555555555")
        let second = session("Build API", id: "22222222-3333-4444-8555-666666666666")
        let unique = session("Docs", id: "33333333-4444-4555-8666-777777777777")
        let all = [first, second, unique]

        #expect(AgentMessagingTarget.candidates(for: "docs", in: all).map(\.terminalID) == [unique.terminalID])
        #expect(AgentMessagingTarget.candidates(for: unique.shortID, in: all).map(\.terminalID) == [unique.terminalID])
        #expect(AgentMessagingTarget.candidates(for: unique.terminalID, in: all).map(\.terminalID) == [unique.terminalID])
        #expect(AgentMessagingTarget.candidates(for: "Build API", in: all).count == 2)
        #expect(AgentMessagingTarget.candidates(for: "missing", in: all).isEmpty)
    }

    @Test func shortIdentifierIsStableForUUIDStrings() {
        #expect(AgentMessagingTarget.shortID(for: "11111111-2222-4333-8444-555555555555") == "11111111")
        #expect(AgentMessagingTarget.shortID(for: "ABC").count == 3)
        #expect(AgentMessagingTarget.shortID(for: "") == "")
    }

    @Test func capabilityRevisionIsExactAndOlderHostsRemainUnsupported() throws {
        let legacy = try JSONDecoder().decode(HostRuntimeInfo.self, from: Data("{\"buildIdentity\":null}".utf8))
        #expect(!legacy.supportsAgentMessaging)
        let current = HostRuntimeInfo(buildIdentity: nil,
                                      agentMessagingRevision: HostRuntimeInfo.currentAgentMessagingRevision)
        #expect(current.supportsAgentMessaging)
        #expect(!HostRuntimeInfo(buildIdentity: nil,
                                 agentMessagingRevision: AgentMessagingProtocol.version - 1)
            .supportsAgentMessaging)
        #expect(!HostRuntimeInfo(buildIdentity: nil,
                                 agentMessagingRevision: AgentMessagingProtocol.version + 1)
            .supportsAgentMessaging)
        #expect(HostRuntimeInfo.currentAgentMessagingRevision == AgentMessagingProtocol.version)
    }

    @Test func requestCarriesItsProtocolVersionAndRejectsMismatch() throws {
        let request = AgentMessagingRequest(
            identity: .terminal(id: terminal, credential: "terminal-token"), operation: .list)
        #expect(AgentMessagingProtocol.version == 3)
        #expect(request.version == AgentMessagingProtocol.version)
        #expect(request.isWellFormed)
        let object = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(request)) as? [String: Any])
        #expect(object["version"] as? Int == AgentMessagingProtocol.version)

        // A request from a different build is never well formed, and a legacy
        // frame without the discriminator does not decode at all.
        #expect(!AgentMessagingRequest(version: 2,
                                       identity: request.identity, operation: .list).isWellFormed)
        #expect(!AgentMessagingRequest(version: AgentMessagingProtocol.version + 1,
                                       identity: request.identity, operation: .list).isWellFormed)
        let legacy = Data(#"{"identity":{"type":"terminal","id":"\#(terminal)","credential":"terminal-token"},"operation":{"type":"list"}}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(AgentMessagingRequest.self, from: legacy)
        }
    }

    @Test func unknownReceiptIsValidButNotDelivery() {
        let unknown = AgentMessagingReceipt(
            outcome: .unknown,
            explanation: "Delivery is unknown — do not retry automatically.")
        let response = AgentMessagingResponse.receipt(unknown)
        #expect(response.isValid)
        #expect(response.receipt?.outcome == .unknown)
        #expect(response.receipt?.outcome != .refused)
        #expect(response.receipt?.outcome != .submitted)
    }

    @Test func answerRequestCarriesStableQuestionIndexesOrOneShotPermission() throws {
        let answers = try #require(AgentMessagingQuestionAnswers(fields: [
            "0": .text("Blue"),
            "1": .choices(["Red", "Blue"]),
        ]))
        let question = AgentMessagingRequest(
            identity: .terminal(id: terminal, credential: "terminal-token"),
            operation: .answer(target: "Build API", requestID: "request-1",
                               answer: .question(answers)))
        #expect(question.isWellFormed)
        let decoded = try JSONDecoder().decode(AgentMessagingRequest.self,
                                                from: JSONEncoder().encode(question))
        #expect(decoded == question)
        let object = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(question)) as? [String: Any])
        #expect(object["version"] as? Int == AgentMessagingProtocol.version)
        let operation = try #require(object["operation"] as? [String: Any])
        #expect(operation["type"] as? String == "answer")
        #expect(operation["target"] as? String == "Build API")
        #expect(operation["requestID"] as? String == "request-1")
        let answer = try #require(operation["answer"] as? [String: Any])
        #expect(answer["type"] as? String == "question")
        let fields = try #require(answer["fields"] as? [String: Any])
        #expect(fields["0"] as? String == "Blue")
        #expect(fields["1"] as? [String] == ["Red", "Blue"])

        for answer in [AgentMessagingAnswer.allowOnce, .deny] {
            let permission = AgentMessagingRequest(
                identity: .terminal(id: terminal, credential: "terminal-token"),
                operation: .answer(target: "Build API", requestID: "permission-1", answer: answer))
            #expect(permission.isWellFormed)
            let permissionObject = try #require(JSONSerialization.jsonObject(
                with: try JSONEncoder().encode(permission)) as? [String: Any])
            let permissionOperation = try #require(permissionObject["operation"] as? [String: Any])
            let permissionAnswer = try #require(permissionOperation["answer"] as? [String: Any])
            switch answer {
            case .allowOnce: #expect(permissionAnswer["type"] as? String == "allowOnce")
            case .deny: #expect(permissionAnswer["type"] as? String == "deny")
            case .question: Issue.record("Expected a permission answer")
            }
            #expect(permissionAnswer.count == 1, "No scope, remember or saved-policy field exists")
        }
    }

    @Test func answerValidationRejectsUnknownIndexesNestedValuesAndSavedPolicy() throws {
        #expect(AgentMessagingQuestionAnswers(fields: [:]) == nil)
        for key in ["00", "01", "-1", "16", "a", "+1", " 0", "1.0"] {
            #expect(AgentMessagingQuestionAnswers(fields: [key: .text("x")]) == nil, "key \(key)")
        }
        for value in [AgentMessagingQuestionAnswer.text(""), .text(" \n\t "),
                      .text("bad\u{0}text"), .text("line\u{1}break"),
                      .text(String(repeating: "x",
                                   count: AgentMessagingProtocol.maximumAnswerTextBytes + 1)),
                      .choices([]), .choices(["Blue", "Blue"]),
                      .choices(["bad\u{0}text"])] {
            #expect(AgentMessagingQuestionAnswers(fields: ["0": value]) == nil)
        }
        let oversized = Dictionary(uniqueKeysWithValues: (0..<5).map {
            (String($0), AgentMessagingQuestionAnswer.text(
                String(repeating: "x", count: AgentMessagingProtocol.maximumAnswerTextBytes)))
        })
        #expect(AgentMessagingQuestionAnswers(fields: oversized) == nil,
                "The complete answer set stays within its total bound")

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AgentMessagingQuestionAnswers.self,
            from: Data(#"{"0":"Blue","1":["Red"],"2":"line\nbreak"}"#.utf8))
        #expect(decoded.fields.count == 3)
        for invalid in [#"{"0":1}"#, #"{"0":{"text":"Blue"}}"#, #"{"0":""}"#,
                        #"{"00":"Blue"}"#, #"[]"#] {
            #expect(throws: (any Error).self) {
                _ = try decoder.decode(AgentMessagingQuestionAnswers.self, from: Data(invalid.utf8))
            }
        }

        for invalid in [#"{"type":"allowAlways"}"#,
                        #"{"type":"allowOnce","scope":"always"}"#,
                        #"{"type":"deny","remember":true}"#,
                        #"{"type":"question","fields":{"0":"Blue"},"scope":"always"}"#] {
            // Unknown kinds and any saved-policy member are never guessed.
            #expect(throws: (any Error).self) {
                _ = try decoder.decode(AgentMessagingAnswer.self, from: Data(invalid.utf8))
            }
        }
    }

    @Test func pendingQuestionAndHumanOnlyPermissionHaveDistinctAnswerability() throws {
        let question = AgentMessagingQuestion(
            header: "Color", question: "Which color?",
            options: [.init(label: "Red", description: "Warm"), .init(label: "Blue")],
            multiSelect: false, custom: true)
        let pending = AgentMessagingPending.question(requestID: "request-7", questions: [question])
        #expect(pending.isValid)
        #expect(pending.isAnswerable)
        #expect(AgentMessagingPending.humanOnlyPermission.isValid)
        #expect(!AgentMessagingPending.humanOnlyPermission.isAnswerable)
        #expect(AgentMessagingPending.humanOnlyPermission.requestID == nil)
        let permission = AgentMessagingPending.answerablePermission(requestID: "permission-1")
        #expect(permission.isValid)
        #expect(permission.isAnswerable)
        let described = AgentMessagingPending.answerablePermission(
            requestID: "permission-2", tool: "Bash", summary: "ls -la")
        #expect(described.isValid)
        #expect(described.tool == "Bash")
        #expect(described.summary == "ls -la")
        let describedObject = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(described)) as? [String: Any])
        #expect(Set(describedObject.keys) == [
            "kind", "requestID", "humanOnly", "tool", "summary", "questions",
        ], "An answerable permission exposes only the #111 tool and summary")
        #expect(!AgentMessagingPending.answerablePermission(
            requestID: "permission-3", tool: "Bash", summary: "line\nbreak").isValid)
        #expect(!AgentMessagingPending(
            kind: .permission, requestID: "permission-4", tool: "Bash").isValid)
        #expect(!AgentMessagingPending(
            kind: .permission, requestID: "permission-5", humanOnly: true,
            tool: "Bash", summary: "pwd").isValid)

        let humanOnlyObject = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(AgentMessagingPending.humanOnlyPermission))
            as? [String: Any])
        #expect(Set(humanOnlyObject.keys) == ["kind", "humanOnly", "questions"],
                "A human-only permission has no request ID or provider field")
        #expect(humanOnlyObject["requestID"] == nil)
        #expect((humanOnlyObject["questions"] as? [Any])?.isEmpty == true)
        let withoutPending = try JSONDecoder().decode(AgentMessagingSession.self, from: Data("""
        {"terminalID":"\(terminal)","shortID":"11111111","name":"Build API",
         "harness":"claudeCode","directory":"/tmp/repo","status":"idle",
         "availability":"receivesNow"}
        """.utf8))
        #expect(withoutPending.pending == nil)

        let target = session("Build API", pending: pending)
        let response = AgentMessagingResponse.listed([target])
        #expect(response.isValid)
        let decoded = try JSONDecoder().decode(AgentMessagingResponse.self,
                                                from: JSONEncoder().encode(response))
        #expect(decoded.sessions?.first?.pending == pending)
        #expect(!session("Build API", pending: AgentMessagingPending(
            kind: .question, requestID: nil, questions: [question])).isValid)
        #expect(!session("Build API", pending: AgentMessagingPending(
            kind: .permission, requestID: "bad id", humanOnly: true)).isValid)
    }

    @Test func pendingMetadataIsBoundedAndValidated() {
        let option = AgentMessagingQuestion.Option(label: "Red")
        let valid = AgentMessagingQuestion(header: "Color", question: "Which color?",
                                           options: [option, .init(label: "Blue")],
                                           multiSelect: false, custom: true)
        #expect(valid.isValid)
        #expect(!AgentMessagingQuestion(question: "Q", options: [], custom: false).isValid)
        #expect(!AgentMessagingQuestion(question: "Q", options: [], multiSelect: true,
                                        custom: true).isValid)
        #expect(!AgentMessagingQuestion(question: "Q", options: [option, option],
                                        custom: true).isValid)
        #expect(!AgentMessagingQuestion(question: "", options: [option, .init(label: "Blue")],
                                        custom: true).isValid)
        #expect(!AgentMessagingQuestion(header: "", question: "Q",
                                        options: [option, .init(label: "Blue")],
                                        custom: true).isValid)
        #expect(!AgentMessagingQuestion(question: "line\nbreak",
                                        options: [option, .init(label: "Blue")],
                                        custom: true).isValid)
        #expect(!AgentMessagingQuestion(question: "Q",
                                        options: [.init(label: "Red", description: "line\nbreak"),
                                                  .init(label: "Blue")], custom: true).isValid)
        #expect(!AgentMessagingQuestion(question: "Q",
                                        options: (0..<(AgentMessagingProtocol.maximumQuestionOptions + 1))
                                            .map { .init(label: "Option \($0)") },
                                        custom: true).isValid)

        let questions = [valid]
        #expect(!AgentMessagingPending(kind: .question, requestID: nil,
                                       questions: questions).isValid)
        #expect(!AgentMessagingPending(kind: .question, requestID: "request-1",
                                       humanOnly: true, questions: questions).isValid)
        #expect(!AgentMessagingPending(kind: .question, requestID: "request-1").isValid)
        #expect(!AgentMessagingPending(kind: .permission, requestID: nil,
                                       humanOnly: false).isValid)
        #expect(!AgentMessagingPending(kind: .permission, requestID: "permission-1",
                                       humanOnly: true).isValid)
        #expect(!AgentMessagingPending(kind: .permission, requestID: nil,
                                       humanOnly: true, questions: questions).isValid)
        #expect(!AgentMessagingPending(kind: .permission, requestID: String(repeating: "x", count: 257),
                                       humanOnly: false).isValid)
        #expect(AgentMessagingPending(kind: .question,
            requestID: String(repeating: "x", count: 257), questions: questions).isValid == false)
        #expect(AgentMessagingPending(kind: .question, requestID: "request 1",
                                       questions: questions).isValid == false)
    }

    @Test func unknownPendingShapeIsRejectedRatherThanGuessed() throws {
        let decoder = JSONDecoder()
        #expect(throws: (any Error).self) {
            _ = try decoder.decode(AgentMessagingPending.self,
                from: Data(#"{"kind":"approval","humanOnly":true,"questions":[]}"#.utf8))
        }
        for invalid in [#"{"kind":"question","humanOnly":false,"requestID":null,"questions":[]}"#,
                        #"{"kind":"permission","humanOnly":true,"requestID":"x","questions":[]}"#] {
            let pending = try decoder.decode(AgentMessagingPending.self, from: Data(invalid.utf8))
            #expect(!pending.isValid, "An inconsistent pending shape never becomes answerable")
        }
    }

    private func session(_ name: String,
                         id: String = "11111111-2222-4333-8444-555555555555",
                         pending: AgentMessagingPending? = nil) -> AgentMessagingSession {
        AgentMessagingSession(terminalID: id, shortID: AgentMessagingTarget.shortID(for: id),
                              name: name, harness: .claudeCode, directory: "/tmp/repo",
                              branch: "main", status: .idle, availability: .receivesNow,
                              pending: pending)
    }
}
