import Foundation
import CoreFoundation
import MuxHavenCore

public enum OpenCodeAdapter: HarnessAdapter {
    public static let kind: HarnessKind = .opencode
    public static let eventPath = "/event"
    // Prompt binding is not evidence of TUI selection without a prompt.
    public static let capabilities: AdapterCapabilities = [.started, .inputRequested, .inputProvided,
        .succeeded, .failed, .cancelled, .retry, .liveMonitoring]

    public static func launch(terminalID: TerminalSessionID, context: HarnessLaunchContext) throws -> HarnessLaunch {
        try context.launch(for: kind, terminalID: terminalID)
    }

    /// Unverified mappings for adapter inspection. Only OpenCodeMonitor may publish live status.
    public static func parse(_ payload: Data) -> [ParsedSignal] {
        guard let observation = observation(payload) else { return [] }
        switch observation {
        case let .prompt(session, _, _):
            return [ParsedSignal(.bindSession(session), session: session),
                    ParsedSignal(.status(.executionStarted), session: session)]
        case let .assistant(session, message, _, _, completed, finish):
            guard completed != nil, finish == "stop" else { return [] }
            return [ParsedSignal(.status(.executionSucceeded), session: session, outcome: "message:\(message)")]
        case .signal(let signal): return [signal]
        case let .inputRequest(session, _, pending):
            return [ParsedSignal(.status(pending ? .inputRequested : .inputProvided), session: session)]
        case .userUpdate, .unsupportedEvent: return []
        }
    }

    static func observation(_ payload: Data) -> OpenCodeObservation? {
        guard payload.count <= 1_048_576,
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let event = object["type"] as? String,
              let properties = object["properties"] as? [String: Any],
              let rawID = properties["sessionID"] as? String, validHarnessID(rawID) else { return nil }
        let unsupported: OpenCodeObservation? = ["message.updated", "session.status", "session.error", "permission.asked", "permission.replied",
            "question.asked", "question.replied", "question.rejected"].contains(event)
            ? .unsupportedEvent(session: HarnessSessionID(rawID)) : nil
        guard Set(object.keys) == ["id", "type", "properties"],
              let eventID = object["id"] as? String, validHarnessID(eventID) else { return unsupported }
        let signal: AgentEvent
        let schema: CaptureShape
        var outcome: String?
        var request: (key: String, pending: Bool)?
        switch event {
        case "session.status":
            guard let status = properties["status"] as? [String: Any] else { return unsupported }
            switch status["type"] as? String {
            case "busy":
                schema = .object(["sessionID": .id, "status": .object(["type": .literal("busy")])])
                signal = .executionStarted
            case "idle":
                schema = .object(["sessionID": .id, "status": .object(["type": .literal("idle")])])
                signal = .resynchronized(.idle) // Authoritative inactivity, without a success outcome.
            case "retry":
                schema = .object(["sessionID": .id, "status": .object([
                    "type": .literal("retry"), "attempt": .number, "message": .text, "next": .number])])
                signal = .retryScheduled
            default: return unsupported
            }
        case "permission.asked":
            schema = .object(["sessionID": .id, "id": .id, "permission": .text,
                "patterns": .texts, "always": .texts, "metadata": .object(["command": .text]),
                "tool": .object(["messageID": .id, "callID": .id])])
            signal = .inputRequested
            request = ("permission:\(properties["id"] as? String ?? "")", true)
        case "permission.replied":
            guard let reply = properties["reply"] as? String, ["once", "always", "reject"].contains(reply) else { return unsupported }
            schema = .object(["sessionID": .id, "requestID": .id, "reply": .text])
            // Reject is an answer too, not evidence of turn cancellation or failure.
            signal = .inputProvided
            request = ("permission:\(properties["requestID"] as? String ?? "")", false)
        case "question.asked":
            schema = .object(["sessionID": .id, "id": .id, "questions": .array(.object([
                "question": .text, "header": .text,
                "options": .array(.object(["label": .text, "description": .text])),
                "multiple": .optional(.boolean), "custom": .optional(.boolean)])),
                "tool": .optional(.object(["messageID": .id, "callID": .id]))])
            signal = .inputRequested
            request = ("question:\(properties["id"] as? String ?? "")", true)
        case "question.replied", "question.rejected":
            var fields: [String: CaptureShape] = ["sessionID": .id, "requestID": .id]
            if event == "question.replied" { fields["answers"] = .array(.texts) }
            schema = .object(fields)
            // Dismissing the question releases its blocker, not the whole turn.
            signal = .inputProvided
            request = ("question:\(properties["requestID"] as? String ?? "")", false)
        case "session.error":
            outcome = "event:\(eventID)"
            guard let error = properties["error"] as? [String: Any], let name = error["name"] as? String else { return unsupported }
            let data: CaptureShape
            switch name {
            case "MessageAbortedError": data = .object(["message": .text]); signal = .executionCancelled
            case "APIError":
                data = .object(["message": .text, "statusCode": .number, "isRetryable": .falseValue,
                                "responseBody": .text, "responseHeaders": .textMap, "metadata": .textMap])
                signal = .executionFailed
            default: return unsupported
            }
            schema = .object(["sessionID": .id, "error": .object(["name": .text, "data": data])])
        case "message.updated":
            guard let info = properties["info"] as? [String: Any], info["sessionID"] as? String == rawID,
                  let time = info["time"] as? [String: Any] else { return unsupported }
            if info["role"] as? String == "user" {
                if info["summary"] != nil {
                    guard let message = info["id"] as? String, validHarnessID(message),
                          let created = time["created"] as? NSNumber,
                          CFGetTypeID(created) != CFBooleanGetTypeID(), created.doubleValue.isFinite,
                          created.doubleValue >= 0 else { return unsupported }
                    return .userUpdate(session: HarnessSessionID(rawID), message: message, created: created.doubleValue)
                }
                // Complete six-occurrence user-message shape from the existing structural report.
                let prompt: CaptureShape = .object(["sessionID": .id, "info": .object([
                    "id": .id, "sessionID": .id, "role": .literal("user"),
                    "time": .object(["created": .number]), "agent": .text,
                    "model": .object(["modelID": .text, "providerID": .text, "variant": .optional(.text)])])])
                guard prompt.accepts(properties), let message = info["id"] as? String,
                      let created = time["created"] as? NSNumber else { return unsupported }
                let session = HarnessSessionID(rawID)
                return .prompt(session: session, message: message, created: created.doubleValue)
            }
            schema = .object(["sessionID": .id, "info": .object([
                "id": .id, "sessionID": .id, "role": .literal("assistant"),
                "time": .object(["created": .number, "completed": .optional(.number)]), "parentID": .id,
                "modelID": .text, "providerID": .text, "mode": .text, "agent": .text,
                "path": .object(["cwd": .text, "root": .text]), "cost": .number,
                "tokens": .object(["total": .optional(.number), "input": .number, "output": .number, "reasoning": .number,
                                   "cache": .object(["read": .number, "write": .number])]),
                "variant": .optional(.text), "finish": .optional(.text)])])
            guard schema.accepts(properties), let created = time["created"] as? NSNumber,
                  let message = info["id"] as? String, let parent = info["parentID"] as? String else { return unsupported }
            let completed = (time["completed"] as? NSNumber)?.doubleValue
            guard completed.map({ $0 >= created.doubleValue }) ?? true else { return unsupported }
            return .assistant(session: HarnessSessionID(rawID), message: message, parent: parent,
                              created: created.doubleValue, completed: completed, finish: info["finish"] as? String)
        default: return nil
        }
        guard schema.accepts(properties) else { return unsupported }
        if let request {
            return .inputRequest(session: HarnessSessionID(rawID), key: request.key, pending: request.pending)
        }
        return .signal(ParsedSignal(.status(signal), session: HarnessSessionID(rawID), outcome: outcome))
    }
}

/// Captured structures with OpenCode's optional model/usage fields. Unknown outcomes fail closed.
private indirect enum CaptureShape {
    case text, id, number, boolean, falseValue, texts, textMap, array(CaptureShape), literal(String), optional(CaptureShape), object([String: CaptureShape])

    func accepts(_ value: Any) -> Bool {
        switch self {
        case .text: return value is String
        case .id: return (value as? String).map(validHarnessID) ?? false
        case .number:
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
            return number.doubleValue.isFinite && number.doubleValue >= 0
        case .falseValue:
            guard let number = value as? NSNumber else { return false }
            return CFGetTypeID(number) == CFBooleanGetTypeID() && !number.boolValue
        case .boolean:
            guard let number = value as? NSNumber else { return false }
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        case .texts: return value is [String]
        case .textMap: return value is [String: String]
        case let .array(shape): return (value as? [Any])?.allSatisfy(shape.accepts) ?? false
        case let .literal(text): return value as? String == text
        case let .optional(shape): return shape.accepts(value)
        case let .object(fields):
            guard let dictionary = value as? [String: Any], Set(dictionary.keys).isSubset(of: Set(fields.keys)) else { return false }
            return fields.allSatisfy { key, shape in
                if let value = dictionary[key] { return shape.accepts(value) }
                if case .optional = shape { return true }
                return false
            }
        }
    }
}
