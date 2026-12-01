import Foundation
import MuxHavenIngress
import Testing

/// Exact allow shape for a Claude `AskUserQuestion` PermissionRequest. The
/// provider rejects an answers-only rewrite, so every produced frame must carry
/// the complete validated questions array alongside the answers map.
struct ClaudeQuestionAnswerTests {
    private func question(_ text: String = "Which color?", multiSelect: Bool = false,
                          preview: String? = nil) -> ClaudePermissionIngress.Question {
        ClaudePermissionIngress.Question(
            question: text,
            header: "Color",
            options: [
                .init(label: "Red", description: "Warm", preview: preview),
                .init(label: "Blue", description: "Cool", preview: preview),
            ],
            multiSelect: multiSelect)
    }

    @Test func allowCarriesTheCompleteQuestionsAndAnswersByQuestionText() throws {
        let first = question()
        let second = question("Pick sizes", multiSelect: true)
        let answer = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [first, second], answers: ["Blue", "Red, Blue"]))
        #expect(answer.isValid)

        let data = try #require(answer.hookOutput)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(root.keys) == ["hookSpecificOutput"])
        let hook = try #require(root["hookSpecificOutput"] as? [String: Any])
        #expect(Set(hook.keys) == ["hookEventName", "decision"])
        #expect(hook["hookEventName"] as? String == "PermissionRequest")
        let decision = try #require(hook["decision"] as? [String: Any])
        #expect(Set(decision.keys) == ["behavior", "updatedInput"])
        #expect(decision["behavior"] as? String == "allow")
        let updated = try #require(decision["updatedInput"] as? [String: Any])
        #expect(Set(updated.keys) == ["questions", "answers"],
                "No response field or stripped tool_input is emitted")
        #expect(!data.contains(Data(#""response""#.utf8)))
        #expect(!data.contains(Data(#""tool_use_id""#.utf8)))

        let questions = try #require(updated["questions"] as? [[String: Any]])
        #expect(questions.count == 2)
        #expect(questions.allSatisfy { Set($0.keys) == ["question", "header", "options", "multiSelect"] })
        #expect(questions[0]["question"] as? String == "Which color?")
        #expect(questions[1]["multiSelect"] as? Bool == true)
        let options = try #require(questions[0]["options"] as? [[String: Any]])
        #expect(options.count == 2)
        #expect(options.allSatisfy { Set($0.keys) == ["label", "description"] })

        let answers = try #require(updated["answers"] as? [String: String])
        #expect(answers == ["Which color?": "Blue", "Pick sizes": "Red, Blue"])
    }

    @Test func previewIsPreservedInTheEchoedQuestion() throws {
        let preview = "struct Example {\n    let color: String\n}"
        let answer = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [question(preview: preview)], answers: ["Red"]))
        let data = try #require(answer.hookOutput)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hook = try #require(root["hookSpecificOutput"] as? [String: Any])
        let decision = try #require(hook["decision"] as? [String: Any])
        let updated = try #require(decision["updatedInput"] as? [String: Any])
        let questions = try #require(updated["questions"] as? [[String: Any]])
        let options = try #require(questions[0]["options"] as? [[String: Any]])
        #expect(options[0]["preview"] as? String == preview)
        #expect(options[1]["preview"] as? String == preview)
    }

    @Test func customFreeTextAndCommaMultiSelectPassThroughExactly() throws {
        let answer = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [question("Which color?"), question("Pick sizes", multiSelect: true)],
            answers: ["Use a teal gradient", "Red, Blue"]))
        let data = try #require(answer.hookOutput)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let hook = object?["hookSpecificOutput"] as? [String: Any]
        let decision = hook?["decision"] as? [String: Any]
        let updated = decision?["updatedInput"] as? [String: Any]
        #expect((updated?["answers"] as? [String: String]) == [
            "Which color?": "Use a teal gradient", "Pick sizes": "Red, Blue",
        ])
    }

    @Test func answersOnlyAndStrippedQuestionsAreRejected() {
        let valid = question()
        #expect(ClaudePermissionIngress.QuestionAnswers(questions: [], answers: ["Blue"]) == nil)
        #expect(ClaudePermissionIngress.QuestionAnswers(questions: [valid], answers: []) == nil)
        #expect(ClaudePermissionIngress.QuestionAnswers(
            questions: [valid], answers: ["Blue", "Red"]) == nil)
        #expect(ClaudePermissionIngress.QuestionAnswers(
            questions: [valid, valid], answers: ["Blue", "Red"]) == nil,
                "Duplicate question text cannot be mapped unambiguously")
        #expect(ClaudePermissionIngress.QuestionAnswers(
            questions: [question("")], answers: ["Blue"]) == nil)
        #expect(ClaudePermissionIngress.QuestionAnswers(
            questions: [ClaudePermissionIngress.Question(
                question: "Q", header: "H", options: [
                    .init(label: "Only", description: "one", preview: nil),
                ], multiSelect: false)], answers: ["Only"]) == nil)
        #expect(ClaudePermissionIngress.QuestionAnswers(
            questions: [ClaudePermissionIngress.Question(
                question: "Q", header: "H",
                options: (0..<5).map {
                    .init(label: "Option \($0)", description: "d", preview: nil)
                }, multiSelect: false)], answers: ["Option 0"]) == nil)
    }

    @Test func answersAreBoundedAndRejectNulAndInvisibleControls() throws {
        let valid = question()
        for value in ["", "   ", "bad\u{0}text", "line\u{1}break", "bidi\u{202E}spoof",
                      String(repeating: "a", count: 4_097)] {
            #expect(ClaudePermissionIngress.QuestionAnswers(
                questions: [valid], answers: [value]) == nil)
        }
        #expect(ClaudePermissionIngress.QuestionAnswers(
            questions: [valid], answers: ["line\nbreak"]) != nil)
        #expect(ClaudePermissionIngress.QuestionAnswers(
            questions: [valid], answers: [String(repeating: "a", count: 4_096)]) != nil)
    }

    @Test func questionFieldsAreBoundedAndPrintable() {
        #expect(!ClaudePermissionIngress.Question(
            question: "line\nbreak", header: "H",
            options: [.init(label: "A", description: "a", preview: nil),
                      .init(label: "B", description: "b", preview: nil)],
            multiSelect: false).isValid)
        #expect(!ClaudePermissionIngress.Question(
            question: "Q", header: String(repeating: "h", count: 257),
            options: [.init(label: "A", description: "a", preview: nil),
                      .init(label: "B", description: "b", preview: nil)],
            multiSelect: false).isValid)
        #expect(!ClaudePermissionIngress.Question(
            question: "Q", header: "H",
            options: [.init(label: "A", description: "a", preview: nil),
                      .init(label: "B", description: String(repeating: "b", count: 4_097), preview: nil)],
            multiSelect: false).isValid)
    }

    @Test func replyValidatesKindAndPayloadTogether() throws {
        let payload = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [question()], answers: ["Blue"]))
        #expect(ClaudePermissionIngress.Reply(requestID: UUID(), kind: .allow).isValid)
        #expect(!ClaudePermissionIngress.Reply(
            requestID: UUID(), kind: .allow, questionAnswers: payload).isValid,
                "A question payload is only valid on the typed version")
        #expect(ClaudePermissionIngress.Reply(
            version: ClaudePermissionIngress.QuestionAnswers.replyVersion,
            requestID: UUID(), kind: .allow, questionAnswers: payload).isValid)
        #expect(!ClaudePermissionIngress.Reply(
            version: ClaudePermissionIngress.QuestionAnswers.replyVersion,
            requestID: UUID(), kind: .allow).isValid,
                "A version-2 plain allow is invalid without its question payload")
        #expect(!ClaudePermissionIngress.Reply(
            requestID: UUID(), kind: .deny,
            questionAnswers: payload).isValid)
        #expect(ClaudePermissionIngress.Reply(requestID: UUID(), kind: .deny).isValid)
        #expect(!ClaudePermissionIngress.Reply(requestID: UUID(), kind: .stop).isValid)
        #expect(ClaudePermissionIngress.Reply(
            requestID: UUID(), kind: .stop, continuation: .init(reason: "x")).isValid)
    }

    @Test func answerDecodingRejectsStrippedQuestionsAndMismatchedAnswers() throws {
        let decoder = JSONDecoder()
        let answersOnly = Data(#"{"questions":[],"answers":["Blue"]}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try decoder.decode(ClaudePermissionIngress.QuestionAnswers.self, from: answersOnly)
        }
        let mismatched = try JSONEncoder().encode(CodableQuestion(
            questions: [question()], answers: ["Blue", "Red"]))
        #expect(throws: (any Error).self) {
            _ = try decoder.decode(ClaudePermissionIngress.QuestionAnswers.self, from: mismatched)
        }
    }
}

/// Mirrors the wire shape without going through the validating initializer, so
/// the decoder itself must reject the mismatch.
private struct CodableQuestion: Encodable {
    let questions: [ClaudePermissionIngress.Question]
    let answers: [String]
}
