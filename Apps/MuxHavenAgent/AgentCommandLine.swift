import Foundation
import MuxHavenCore

/// The complete command surface exposed to an orchestration main. There is no
/// arbitrary RPC path, socket override or Host-spawn fallback.
enum AgentInvocation: Equatable {
    case spawn(directory: String, task: String)
    case send(child: SessionRecordID, text: String)
    case answer(child: SessionRecordID, requestID: String, values: [String: OpenCodeFormValue])
    case permit(child: SessionRecordID, requestID: String, decision: AgentPermissionDecision)
    case stop(child: SessionRecordID)
    case list(json: Bool)
    case status(child: SessionRecordID, json: Bool)
    case wait
    case notifyUser(message: String)
}

enum AgentCommandLineError: Error, Equatable, LocalizedError {
    case usage
    case unknownCommand(String)
    case unexpectedArguments(String)
    case missingValue(String)
    case invalidChildID
    case invalidDecision
    case invalidAnswersJSON
    case answersTooLarge
    case invalidMessage

    var errorDescription: String? {
        switch self {
        case .usage:
            AgentCommandLine.usage
        case .unknownCommand(let command):
            "Unknown command: \(command)"
        case .unexpectedArguments(let command):
            "Unexpected arguments for \(command).\n\n\(AgentCommandLine.usage)"
        case .missingValue(let value):
            "Missing \(value).\n\n\(AgentCommandLine.usage)"
        case .invalidChildID:
            "The child ID must be a session record UUID."
        case .invalidDecision:
            "The permission decision must be allow or reject."
        case .invalidAnswersJSON:
            "The answers argument must be a JSON object of form field values."
        case .answersTooLarge:
            "The answers argument is too large."
        case .invalidMessage:
            "The message is empty or too large."
        }
    }
}

enum AgentCommandLine {
    /// Keep command text bounded well below the Host wire limit. A main should
    /// send a task or message, not an entire transcript or file.
    static let maximumTextBytes = 65_536
    static let maximumAnswersBytes = 65_536
    static let maximumChildArgumentBytes = 256
    static let maximumRequestIDBytes = 256

    static let usage = """
    Usage:
      muxhaven-agent spawn <directory> <task>
      muxhaven-agent send <child-id> <text>
      muxhaven-agent answer <child-id> <request-id> <answers-json>
      muxhaven-agent permit <child-id> <request-id> allow|reject
      muxhaven-agent stop <child-id>
      muxhaven-agent list [--json]
      muxhaven-agent status <child-id> [--json]
      muxhaven-agent wait
      muxhaven-agent notify-user <message>

    The helper reads MUXHAVEN_AGENT_SOCKET and MUXHAVEN_AGENT_CREDENTIAL from
    its launch environment. It does not accept a socket path or credential
    argument.
    """

    static func parse(_ arguments: [String]) throws -> AgentInvocation {
        guard let command = arguments.first else { throw AgentCommandLineError.usage }
        let values = Array(arguments.dropFirst())
        switch command {
        case "spawn":
            try requireCount(values, command: command, 2)
            try validateText(values[1], argument: "task")
            return .spawn(directory: values[0], task: values[1])
        case "send":
            try requireCount(values, command: command, 2)
            let child = try parseChild(values[0])
            try validateText(values[1], argument: "text")
            return .send(child: child, text: values[1])
        case "answer":
            try requireCount(values, command: command, 3)
            let child = try parseChild(values[0])
            let requestID = try parseRequestID(values[1])
            return .answer(
                child: child, requestID: requestID,
                values: try parseAnswers(values[2]))
        case "permit":
            try requireCount(values, command: command, 3)
            let child = try parseChild(values[0])
            let requestID = try parseRequestID(values[1])
            guard let decision = AgentPermissionDecision(rawValue: values[2]) else {
                throw AgentCommandLineError.invalidDecision
            }
            return .permit(child: child, requestID: requestID, decision: decision)
        case "stop":
            try requireCount(values, command: command, 1)
            return .stop(child: try parseChild(values[0]))
        case "list":
            guard values.allSatisfy({ $0 == "--json" }), values.count <= 1 else {
                throw AgentCommandLineError.unexpectedArguments(command)
            }
            return .list(json: values.contains("--json"))
        case "status":
            guard values.count == 1 || (values.count == 2 && values[1] == "--json") else {
                throw AgentCommandLineError.unexpectedArguments(command)
            }
            return .status(child: try parseChild(values[0]), json: values.count == 2)
        case "wait":
            try requireCount(values, command: command, 0)
            return .wait
        case "notify-user":
            try requireCount(values, command: command, 1)
            try validateText(values[0], argument: "message")
            return .notifyUser(message: values[0])
        default:
            throw AgentCommandLineError.unknownCommand(command)
        }
    }

    private static func requireCount(_ values: [String], command: String, _ count: Int) throws {
        guard values.count == count else {
            throw AgentCommandLineError.unexpectedArguments(command)
        }
    }

    private static func parseChild(_ value: String) throws -> SessionRecordID {
        guard value.utf8.count <= maximumChildArgumentBytes,
              let uuid = UUID(uuidString: value) else {
            throw AgentCommandLineError.invalidChildID
        }
        return SessionRecordID(uuid)
    }

    private static func parseRequestID(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= maximumRequestIDBytes else {
            throw AgentCommandLineError.missingValue("request ID")
        }
        return value
    }

    private static func parseAnswers(_ value: String) throws -> [String: OpenCodeFormValue] {
        guard value.utf8.count <= maximumAnswersBytes else {
            throw AgentCommandLineError.answersTooLarge
        }
        guard let data = value.data(using: .utf8) else {
            throw AgentCommandLineError.invalidAnswersJSON
        }
        do {
            return try JSONDecoder().decode([String: OpenCodeFormValue].self, from: data)
        } catch {
            throw AgentCommandLineError.invalidAnswersJSON
        }
    }

    private static func validateText(_ value: String, argument: String) throws {
        guard !value.isEmpty, !value.utf8.contains(0),
              value.utf8.count <= maximumTextBytes else {
            throw AgentCommandLineError.invalidMessage
        }
    }
}
