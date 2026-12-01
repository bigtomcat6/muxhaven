import Foundation
import MuxHavenCore

public enum CodexAdapter: HarnessAdapter {
    public static let kind: HarnessKind = .codexCLI
    public static let capabilities: AdapterCapabilities = [.succeeded, .sessionBinding]
    /// The existing launch-scoped integration is notify; verified hooks remain a separate adapter.
    public static let transport = "notify"

    public static func launch(terminalID: TerminalSessionID, context: HarnessLaunchContext) throws -> HarnessLaunch {
        try context.launch(for: kind, terminalID: terminalID)
    }

    public static func parse(_ payload: Data) -> [ParsedSignal] {
        parse(payload, at: Date())
    }

    public static func parse(_ payload: Data, at date: Date) -> [ParsedSignal] {
        guard payload.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              Set(object.keys) == ["type", "thread-id", "turn-id", "cwd", "client", "input-messages", "last-assistant-message"],
              object["type"] as? String == "agent-turn-complete",
              ["cwd", "client", "last-assistant-message"].allSatisfy({ object[$0] is String }),
              object["input-messages"] is [String],
              let session = object["thread-id"] as? String, validHarnessID(session),
              let turn = object["turn-id"] as? String, validHarnessID(turn) else { return [] }
        let id = HarnessSessionID(session)
        return [
            ParsedSignal(.status(.executionSucceeded), session: id, outcome: "turn:\(turn)"),
            ParsedSignal(.evidence(StatusEvidence(
                source: .codexNotify, event: "turn.completed", observedAt: date,
                selectedSession: id, rootSession: id, transport: transport
            )), session: id)
        ]
    }
}

func validHarnessID(_ id: String) -> Bool {
    !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
    id.rangeOfCharacter(from: .controlCharacters) == nil && id.utf8.count <= 1024
}
