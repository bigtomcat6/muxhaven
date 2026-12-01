import Dispatch
import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

/// Claude `AskUserQuestion` PermissionRequest payloads. The exact provider
/// question shape is preserved for the eventual allow, never reduced to a
/// display summary.
struct ClaudeQuestionPayloadTests {
    private let session = "00000000-0000-4000-8000-000000000001"

    private func payload(_ questions: [[String: Any]],
                         toolInputExtra: [String: Any] = [:],
                         extra: [String: Any] = [:]) -> Data {
        var input: [String: Any] = ["questions": questions]
        for (key, value) in toolInputExtra { input[key] = value }
        var object: [String: Any] = [
            "session_id": session,
            "transcript_path": "/tmp/\(session).jsonl",
            "cwd": "/tmp",
            "hook_event_name": "PermissionRequest",
            "prompt_id": "prompt-1",
            "permission_mode": "default",
            "tool_name": "AskUserQuestion",
            "tool_input": input,
            "effort": ["level": "low"],
        ]
        for (key, value) in extra { object[key] = value }
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func option(_ label: String, _ description: String = "description",
                        preview: String? = nil) -> [String: Any] {
        var value: [String: Any] = ["label": label, "description": description]
        if let preview { value["preview"] = preview }
        return value
    }

    private func question(_ text: String = "Which color?", header: String = "Color",
                          options: [[String: Any]]? = nil,
                          multiSelect: Bool = false) -> [String: Any] {
        [
            "question": text, "header": header,
            "options": options ?? [option("Red"), option("Blue")],
            "multiSelect": multiSelect,
        ]
    }

    @Test func observedSingleMultiPreviewAndSeveralShapesAreAccepted() throws {
        let single = try #require(ClaudeQuestionPayload.parse(payload([question()])))
        #expect(single.session == HarnessSessionID(session))
        #expect(single.promptID == "prompt-1")
        #expect(single.questions.count == 1)
        #expect(single.questions[0].question == "Which color?")
        #expect(single.questions[0].header == "Color")
        #expect(single.questions[0].multiSelect == false)
        #expect(single.questions[0].options.map(\.label) == ["Red", "Blue"])
        #expect(single.questions[0].options.allSatisfy { $0.preview == nil })

        let multi = try #require(ClaudeQuestionPayload.parse(payload([
            question(multiSelect: true),
        ])))
        #expect(multi.questions[0].multiSelect)

        let preview = try #require(ClaudeQuestionPayload.parse(payload([
            question(options: [option("Red", preview: "# Red"), option("Blue", preview: "# Blue")]),
        ])))
        #expect(preview.questions[0].options.compactMap(\.preview) == ["# Red", "# Blue"])

        let several = try #require(ClaudeQuestionPayload.parse(payload([
            question("Which color?"),
            question("Which sizes?", header: "Sizes", multiSelect: true),
        ])))
        #expect(several.questions.count == 2)
        #expect(several.questions[1].header == "Sizes")
        #expect(several.questions[1].multiSelect)
    }

    @Test func unknownTopLevelFieldsKeepTheQuestionPath() throws {
        let parsed = try #require(ClaudeQuestionPayload.parse(payload(
            [question()],
            extra: ["future_field": ["nested": true], "agent_id": "agent-1"])))
        #expect(parsed.questions.count == 1)
        #expect(ClaudeQuestionPayload.parse(payload(
            [question()], extra: ["permission_mode": 1])) == nil)
    }

    @Test func strippedOrExtendedQuestionShapesFallBackToTheTUI() {
        let base = question()
        // Every question field is required and only the observed schema is admitted.
        for key in ["question", "header", "options", "multiSelect"] {
            var missing = base
            missing.removeValue(forKey: key)
            #expect(ClaudeQuestionPayload.parse(payload([missing])) == nil, "missing \(key)")
        }
        var extraQuestion = base
        extraQuestion["kind"] = "choice"
        #expect(ClaudeQuestionPayload.parse(payload([extraQuestion])) == nil)
        var extraOption = base
        var options = extraOption["options"] as! [[String: Any]]
        options[0]["metadata"] = ["source": "x"]
        extraOption["options"] = options
        #expect(ClaudeQuestionPayload.parse(payload([extraOption])) == nil)
        var missingOptionField = base
        var missingOptions = missingOptionField["options"] as! [[String: Any]]
        missingOptions[0].removeValue(forKey: "description")
        missingOptionField["options"] = missingOptions
        #expect(ClaudeQuestionPayload.parse(payload([missingOptionField])) == nil)
        #expect(ClaudeQuestionPayload.parse(payload([], toolInputExtra: ["title": "x"])) == nil)
        #expect(ClaudeQuestionPayload.parse(payload([])) == nil)
        #expect(ClaudeQuestionPayload.parse(payload(Array(repeating: question(), count: 5))) == nil)
        #expect(ClaudeQuestionPayload.parse(payload([
            question(options: [option("Only")]),
        ])) == nil)
        #expect(ClaudeQuestionPayload.parse(payload([
            question(options: (0..<5).map { option("Option \($0)") }),
        ])) == nil)
        // The answer map is keyed by question text, so duplicates are ambiguous.
        #expect(ClaudeQuestionPayload.parse(payload([question(), question()])) == nil)
    }

    @Test func wrongTypesAndNonQuestionToolsAreRejected() {
        var wrongMultiSelect = question()
        wrongMultiSelect["multiSelect"] = 1
        #expect(ClaudeQuestionPayload.parse(payload([wrongMultiSelect])) == nil)
        var stringMultiSelect = question()
        stringMultiSelect["multiSelect"] = "false"
        #expect(ClaudeQuestionPayload.parse(payload([stringMultiSelect])) == nil)

        for text in ["line\nbreak", "bidi\u{202E}spoof", "zero\u{200B}width"] {
            #expect(ClaudeQuestionPayload.parse(payload([question(text)])) == nil)
        }
        #expect(ClaudeQuestionPayload.parse(payload([
            question(options: [option("Red", "line\nbreak"), option("Blue")]),
        ])) == nil)

        var object = try! JSONSerialization.jsonObject(with: payload([question()])) as! [String: Any]
        object["tool_name"] = "Bash"
        #expect(ClaudeQuestionPayload.parse(try! JSONSerialization.data(withJSONObject: object)) == nil)
        object["tool_name"] = "AskUserQuestion"
        object["session_id"] = "bad/id"
        #expect(ClaudeQuestionPayload.parse(try! JSONSerialization.data(withJSONObject: object)) == nil)
    }

    @Test func peerProjectionOmitsRawPreviewAndUsesStableIndices() throws {
        let parsed = try #require(ClaudeQuestionPayload.parse(payload([
            question(options: [option("Red", preview: "# Red"), option("Blue", preview: "# Blue")]),
            question("Which sizes?", header: "Sizes", multiSelect: true),
        ])))
        let peer = parsed.peerQuestions
        #expect(peer.count == 2)
        #expect(peer[0].header == "Color")
        #expect(peer[0].question == "Which color?")
        #expect(peer[0].options.map(\.label) == ["Red", "Blue"])
        #expect(peer[0].options.allSatisfy { $0.description != nil })
        #expect(peer[0].multiSelect == false)
        #expect(peer[0].custom)
        #expect(peer[1].multiSelect)
        // The peer catalogue carries no provider preview body.
        let encoded = String(decoding: try JSONEncoder().encode(peer[0]), as: UTF8.self)
        #expect(!encoded.contains("# Red"))
        #expect(!encoded.contains("preview"))

        let pending = parsed.pending(requestID: UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!)
        #expect(pending.kind == .question)
        #expect(pending.requestID == "00000000-0000-4000-8000-0000000000AA")
        #expect(pending.questions == peer)
        #expect(pending.isValid)
    }

    @Test func indexedPeerAnswersConvertToTheProviderAnswerStrings() throws {
        let parsed = try #require(ClaudeQuestionPayload.parse(payload([
            question(options: [option("Red"), option("Blue")]),
            question("Which sizes?", header: "Sizes",
                     options: [option("Small"), option("Large")], multiSelect: true),
        ])))
        let answers = try #require(parsed.questionAnswers(from: [
            "0": .text("Use a teal gradient"),
            "1": .choices(["Small", "Large"]),
        ]))
        #expect(answers.answers == ["Use a teal gradient", "Small, Large"])
        #expect(answers.providerAnswers == [
            "Which color?": "Use a teal gradient", "Which sizes?": "Small, Large",
        ])
        #expect(answers.questions == parsed.questions)

        #expect(parsed.questionAnswers(from: ["0": .text("Red")]) == nil,
                "A missing question index is not an answer")
        #expect(parsed.questionAnswers(from: [
            "0": .text("Red"), "1": .text("Small"), "2": .text("extra"),
        ]) == nil)
        #expect(parsed.questionAnswers(from: [
            "0": .choices(["Red", "Blue"]), "1": .text("Small"),
        ]) == nil, "A single-select question cannot carry multiple choices")
        #expect(parsed.questionAnswers(from: [
            "0": .text("Red"), "1": .choices(["Small"]),
        ])?.answers == ["Red", "Small"])
    }

    @Test func existingBashReadAdmissionAndLegacyAdapterRemainUnchanged() throws {
        let questionPayload = payload([question()])
        #expect(ClaudePermissionPayload.parse(questionPayload) == nil,
                "#111 Bash/Read admission must not admit a question summary")
        #expect(ClaudeCodeAdapter.parse(questionPayload).isEmpty,
                "The legacy adapter never turns a question into status evidence")

        let bash = try! JSONSerialization.data(withJSONObject: [
            "session_id": session, "transcript_path": "/tmp/\(session).jsonl",
            "cwd": "/tmp", "hook_event_name": "PermissionRequest", "prompt_id": "prompt-1",
            "permission_mode": "default", "tool_name": "Bash",
            "tool_input": ["command": "git status --short", "description": "status"],
        ] as [String: Any])
        #expect(ClaudePermissionPayload.parse(bash)?.summary == "git status --short")
    }
}

struct ClaudeQuestionRouterTests {
    private let now = Date(timeIntervalSince1970: 600)
    private let session = HarnessSessionID("00000000-0000-4000-8000-000000000001")

    private func withRouter(_ body: (TerminalStatusRouter) -> Void) {
        let queue = DispatchQueue(label: "claude-question-router")
        queue.sync {
            let router = TerminalStatusRouter(queue: queue, session: .shared, onChange: {})
            router.configureManagedClaude(transcriptRoot: nil, seed: nil)
            router.receive(.start(.claudeCode, port: nil), at: now)
            router.receive(Data("""
            {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
             "cwd":"/tmp","hook_event_name":"SessionStart","source":"startup"}
            """.utf8), from: .claudeCode, at: now)
            router.receive(Data("""
            {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
             "cwd":"/tmp","hook_event_name":"UserPromptSubmit","prompt":"Work","prompt_id":"prompt-1"}
            """.utf8), from: .claudeCode, at: now.addingTimeInterval(1))
            body(router)
            router.terminalEnded()
        }
    }

    private func detail(prompt: String = "prompt-1") -> ClaudeQuestionDetail {
        ClaudeQuestionDetail(
            questions: [
                ClaudePermissionIngress.Question(
                    question: "Which color?", header: "Color",
                    options: [
                        .init(label: "Red", description: "Warm", preview: nil),
                        .init(label: "Blue", description: "Cool", preview: "# Blue"),
                    ], multiSelect: false),
                ClaudePermissionIngress.Question(
                    question: "Which sizes?", header: "Sizes",
                    options: [
                        .init(label: "Small", description: "S", preview: nil),
                        .init(label: "Large", description: "L", preview: nil),
                    ], multiSelect: true),
            ],
            session: session, promptID: prompt)
    }

    private func offer(_ router: TerminalStatusRouter, id: UUID = UUID(),
                       detail: ClaudeQuestionDetail? = nil,
                       acknowledge: () -> Bool = { true }) -> Bool {
        let detail = detail ?? self.detail()
        return router.offerClaudeQuestion(
            requestID: id,
            event: ClaudeManagedEvent(session: session, transcriptPath: nil,
                                      payload: .questionRequest(promptID: detail.promptID)),
            detail: detail, acknowledge: acknowledge)
    }

    @Test func questionIsNotAGUIPermissionAndFirstAnswerWins() {
        withRouter { router in
            let id = UUID()
            #expect(offer(router, id: id))
            #expect(router.managedClaudeQuestion?.requestID == id)
            #expect(router.managedClaudePermission == nil,
                    "A question must never install the #111 Bash/Read banner")
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(router.activity?.status.agent == .waitingForInput)

            let committed = LockedBox<ClaudePermissionIngress.QuestionAnswers?>(nil)
            #expect(router.answerClaudeQuestion(requestID: id, answers: ["Blue", "Small, Large"],
                                                commit: { committed.set($0); return true }))
            #expect(committed.value?.questions == detail().questions)
            #expect(committed.value?.answers == ["Blue", "Small, Large"])
            #expect(router.managedClaudeQuestion == nil)
            #expect(router.managedClaudeSession?.state == .running)
            #expect(!router.answerClaudeQuestion(requestID: id, answers: ["Red", "Small"],
                                                 commit: { _ in
                Issue.record("A duplicate answer reached the transport")
                return true
            }))
            #expect(!router.answerClaudePermission(requestID: id, decision: .allow, commit: {
                Issue.record("A question was redeemed as a plain permission")
                return true
            }))
        }
    }

    @Test func plainPermissionAndQuestionCannotRedeemEachOther() {
        withRouter { router in
            let permissionID = UUID()
            #expect(router.offerClaudePermission(
                requestID: permissionID,
                event: ClaudeManagedEvent(session: session, transcriptPath: nil,
                                          payload: .permissionRequest(promptID: "prompt-1")),
                detail: ClaudePermissionDetail(toolName: "Bash", summary: "ls",
                                               session: session, promptID: "prompt-1")))
            #expect(router.managedClaudeQuestion == nil)
            #expect(!router.answerClaudeQuestion(requestID: permissionID, answers: ["Blue", "Small"],
                                                 commit: { _ in
                Issue.record("A Bash permission was redeemed as a question")
                return true
            }))
            #expect(router.answerClaudePermission(requestID: permissionID, decision: .allow, commit: {
                true
            }))
            let questionID = UUID()
            #expect(offer(router, id: questionID))
            #expect(!router.answerClaudePermission(requestID: questionID, decision: .deny, commit: {
                Issue.record("A question was redeemed as a plain permission")
                return true
            }))
        }
    }

    @Test func failedCommitKeepsTheQuestionAnswerable() {
        withRouter { router in
            let id = UUID()
            #expect(offer(router, id: id))
            #expect(!router.answerClaudeQuestion(requestID: id, answers: ["Blue", "Small"],
                                                 commit: { _ in false }))
            #expect(router.managedClaudeQuestion?.requestID == id)
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(router.answerClaudeQuestion(requestID: id, answers: ["Blue", "Small"],
                                                commit: { _ in true }))
        }
    }

    @Test func invalidAnswersWrongRequestAndStalePromptAreRefused() {
        withRouter { router in
            let id = UUID()
            #expect(offer(router, id: id))
            for answers in [[], ["Blue"], ["Blue", "Small", "extra"]] {
                #expect(!router.answerClaudeQuestion(requestID: id, answers: answers,
                                                     commit: { _ in
                    Issue.record("An invalid answer count reached the transport")
                    return true
                }))
            }
            #expect(!router.answerClaudeQuestion(requestID: UUID(), answers: ["Blue", "Small"],
                                                 commit: { _ in
                Issue.record("A wrong request ID reached the transport")
                return true
            }))
            #expect(router.answerClaudeQuestion(requestID: id, answers: ["Blue", "Small"],
                                                commit: { _ in true }))
        }
    }

    @Test func newPromptStopPostToolUseAndTerminalEndInvalidateTheQuestion() {
        withRouter { router in
            let first = UUID()
            #expect(offer(router, id: first))
            router.receive(Data("""
            {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
             "cwd":"/tmp","hook_event_name":"UserPromptSubmit","prompt":"Next","prompt_id":"prompt-2"}
            """.utf8), from: .claudeCode, at: now.addingTimeInterval(2))
            #expect(router.managedClaudeQuestion == nil)

            let second = UUID()
            #expect(offer(router, id: second, detail: detail(prompt: "prompt-2")))
            router.receive(Data("""
            {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
             "cwd":"/tmp","hook_event_name":"PostToolUse","prompt_id":"prompt-2",
             "tool_name":"Read","tool_input":{"file_path":"/tmp/a"},"tool_use_id":"tool-1",
             "tool_response":{"content":"x"}}
            """.utf8), from: .claudeCode, at: now.addingTimeInterval(3))
            #expect(router.managedClaudeQuestion == nil)

            let third = UUID()
            #expect(offer(router, id: third, detail: detail(prompt: "prompt-2")))
            router.receive(Data("""
            {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
             "cwd":"/tmp","hook_event_name":"Stop","prompt_id":"prompt-2",
             "stop_hook_active":false,"background_tasks":[],"session_crons":[]}
            """.utf8), from: .claudeCode, at: now.addingTimeInterval(4))
            #expect(router.managedClaudeQuestion == nil)

            router.receive(Data("""
            {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
             "cwd":"/tmp","hook_event_name":"UserPromptSubmit","prompt":"Last","prompt_id":"prompt-3"}
            """.utf8), from: .claudeCode, at: now.addingTimeInterval(5))
            let fourth = UUID()
            #expect(offer(router, id: fourth, detail: detail(prompt: "prompt-3")))
            router.terminalEnded()
            #expect(router.managedClaudeQuestion == nil)
            #expect(!offer(router, id: UUID()))
        }
    }

    @Test func questionStatusEventSetsWaitingWithoutAGUIBanner() {
        withRouter { router in
            router.receive(Data("""
            {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
             "cwd":"/tmp","hook_event_name":"PermissionRequest","prompt_id":"prompt-1",
             "permission_mode":"default","tool_name":"AskUserQuestion",
             "tool_input":{"questions":[{"question":"Q","header":"H","options":[
               {"label":"A","description":"a"},{"label":"B","description":"b"}],"multiSelect":false}]}}
            """.utf8), from: .claudeCode, at: now.addingTimeInterval(2))
            #expect(router.managedClaudeSession?.state == .needsConfirmation)
            #expect(router.activity?.status.agent == .waitingForInput)
            #expect(router.managedClaudePermission == nil)
            #expect(router.managedClaudeQuestion == nil,
                    "Status alone never installs an answerable binding")
        }
    }

    @Test func questionStatusEventIsDistinctFromPlainPermission() throws {
        let event = try #require(ClaudeManagedEventParser.parse(Data("""
        {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
         "cwd":"/tmp","hook_event_name":"PermissionRequest","prompt_id":"prompt-1",
         "permission_mode":"default","tool_name":"AskUserQuestion",
         "tool_input":{"questions":[{"question":"Q","header":"H","options":[
           {"label":"A","description":"a"},{"label":"B","description":"b"}],"multiSelect":false}]}}
        """.utf8)))
        #expect(event.payload == .questionRequest(promptID: "prompt-1"))

        let plain = try #require(ClaudeManagedEventParser.parse(Data("""
        {"session_id":"\(session.rawValue)","transcript_path":"/tmp/\(session.rawValue).jsonl",
         "cwd":"/tmp","hook_event_name":"PermissionRequest","prompt_id":"prompt-1",
         "permission_mode":"default","tool_name":"Bash","tool_input":{"command":"ls"}}
        """.utf8)))
        #expect(plain.payload == .permissionRequest(promptID: "prompt-1"))
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
