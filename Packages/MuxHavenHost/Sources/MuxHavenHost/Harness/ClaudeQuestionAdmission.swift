import Foundation
import CoreFoundation
import MuxHavenCore
import MuxHavenIngress

/// Exact provider data admitted for a Claude `AskUserQuestion` PermissionRequest.
///
/// This is deliberately separate from the #111 Bash/Read admission: a question
/// has no single command/path summary and must never populate the GUI permission
/// banner. The complete validated questions array is kept for the provider allow
/// and the peer-facing projection.
struct ClaudeQuestionDetail: Equatable, Sendable {
    let questions: [ClaudePermissionIngress.Question]
    let session: HarnessSessionID
    let promptID: String?
}

enum ClaudeQuestionPayload {
    static let maximumPayloadBytes = 65_536

    static func parse(_ payload: Data) -> ClaudeQuestionDetail? {
        guard payload.count <= maximumPayloadBytes,
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              object["hook_event_name"] as? String == "PermissionRequest",
              object["tool_name"] as? String == "AskUserQuestion",
              let session = ClaudeManagedEventParser.validIdentifier(object["session_id"] as? String),
              let input = object["tool_input"] as? [String: Any],
              Set(input.keys) == ["questions"] else { return nil }
        // Unknown top-level fields are ignored for the same reason as the #111
        // parser. `tool_input` itself stays exact because it becomes provider
        // input on an allow.
        guard object["permission_mode"] == nil || object["permission_mode"] is String,
              object["scratchpad_dir"] == nil || object["scratchpad_dir"] is String else { return nil }
        if let prompt = object["prompt_id"] {
            guard let prompt = prompt as? String,
                  ClaudeManagedEventParser.validStringIdentifier(prompt) != nil else { return nil }
        }
        guard let rawQuestions = input["questions"] as? [[String: Any]],
              (1...ClaudePermissionIngress.Question.maximumQuestions).contains(rawQuestions.count) else {
            return nil
        }
        var questions: [ClaudePermissionIngress.Question] = []
        questions.reserveCapacity(rawQuestions.count)
        for raw in rawQuestions {
            guard let question = parseQuestion(raw) else { return nil }
            questions.append(question)
        }
        guard Set(questions.map(\.question)).count == questions.count else { return nil }
        return ClaudeQuestionDetail(
            questions: questions,
            session: session,
            promptID: ClaudeManagedEventParser.validStringIdentifier(object["prompt_id"] as? String))
    }

    private static func parseQuestion(_ raw: [String: Any]) -> ClaudePermissionIngress.Question? {
        guard Set(raw.keys) == ["question", "header", "options", "multiSelect"],
              let questionText = raw["question"] as? String,
              let header = raw["header"] as? String,
              let validQuestion = ClaudePermissionPayload.printable(
                questionText, maximumBytes: ClaudePermissionIngress.Question.maximumQuestionBytes),
              let validHeader = ClaudePermissionPayload.printable(
                header, maximumBytes: ClaudePermissionIngress.Question.maximumHeaderBytes),
              let active = raw["multiSelect"] as? NSNumber,
              CFGetTypeID(active) == CFBooleanGetTypeID(),
              let rawOptions = raw["options"] as? [[String: Any]],
              (ClaudePermissionIngress.Question.minimumOptions...ClaudePermissionIngress.Question.maximumOptions)
                .contains(rawOptions.count) else {
            return nil
        }
        var options: [ClaudePermissionIngress.Question.Option] = []
        options.reserveCapacity(rawOptions.count)
        for value in rawOptions {
            guard let option = parseOption(value) else { return nil }
            options.append(option)
        }
        let question = ClaudePermissionIngress.Question(
            question: validQuestion, header: validHeader,
            options: options, multiSelect: active.boolValue)
        return question.isValid ? question : nil
    }

    private static func parseOption(_ raw: [String: Any]) -> ClaudePermissionIngress.Question.Option? {
        guard Set(raw.keys).isSubset(of: ["label", "description", "preview"]),
              let label = raw["label"] as? String,
              let description = raw["description"] as? String,
              let validLabel = ClaudePermissionPayload.printable(
                label, maximumBytes: ClaudePermissionIngress.Question.maximumOptionLabelBytes),
              let validDescription = ClaudePermissionPayload.printable(
                description,
                maximumBytes: ClaudePermissionIngress.Question.maximumOptionDescriptionBytes) else {
            return nil
        }
        var preview: String?
        if let rawPreview = raw["preview"] {
            guard let value = rawPreview as? String,
                  value.utf8.count <= ClaudePermissionIngress.Question.maximumOptionPreviewBytes,
                  !value.utf8.contains(0) else { return nil }
            preview = value
        }
        let option = ClaudePermissionIngress.Question.Option(
            label: validLabel, description: validDescription, preview: preview)
        return option.isValid ? option : nil
    }
}

extension ClaudeQuestionDetail {
    /// Peer-facing projection. It deliberately omits the raw provider `preview`
    /// body; previews may contain arbitrary file or command content.
    var peerQuestions: [AgentMessagingQuestion] {
        questions.map { question in
            AgentMessagingQuestion(
                header: question.header,
                question: question.question,
                options: question.options.map {
                    .init(label: $0.label, description: $0.description)
                },
                multiSelect: question.multiSelect,
                custom: true)
        }
    }

    /// The bounded pending projection for the exact socket-attempt request ID.
    func pending(requestID: UUID) -> AgentMessagingPending {
        .question(requestID: requestID.uuidString, questions: peerQuestions)
    }

    /// Converts stable zero-based peer answer fields into the provider answer
    /// strings. A multiselect answer list becomes the observed comma-separated
    /// string; every answer is still validated by the exact question set.
    func questionAnswers(from fields: [String: AgentMessagingQuestionAnswer])
        -> ClaudePermissionIngress.QuestionAnswers? {
        guard fields.count == questions.count else { return nil }
        var answers: [String] = []
        answers.reserveCapacity(questions.count)
        for index in questions.indices {
            guard let answer = fields[String(index)] else { return nil }
            switch answer {
            case .text(let value):
                answers.append(value)
            case .choices(let values):
                guard questions[index].multiSelect || values.count == 1 else { return nil }
                answers.append(values.joined(separator: ", "))
            }
        }
        return ClaudePermissionIngress.QuestionAnswers(questions: questions, answers: answers)
    }
}
