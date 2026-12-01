import Foundation
import CoreFoundation
import MuxHavenCore

/// Conservative mapping of captured hook structures and documented completion events,
/// never arbitrary tool outcomes.
public enum ClaudeCodeAdapter: HarnessAdapter {
    public static let kind: HarnessKind = .claudeCode
    public static let capabilities: AdapterCapabilities = [.started, .inputRequested, .succeeded, .failed, .sessionBinding]

    public static func launch(terminalID: TerminalSessionID, context: HarnessLaunchContext) throws -> HarnessLaunch {
        try context.launch(for: kind, terminalID: terminalID)
    }

    public static func parse(_ payload: Data) -> [ParsedSignal] {
        parse(payload, at: Date())
    }

    /// The caller supplies the observation time so evidence is deterministic and attributed to receipt.
    public static func parse(_ payload: Data, at date: Date) -> [ParsedSignal] {
        guard payload.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let event = object["hook_event_name"] as? String,
              let rawID = object["session_id"] as? String,
              !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              rawID.rangeOfCharacter(from: .controlCharacters) == nil else { return [] }
        let session = HarnessSessionID(rawID)
        let round4 = object.keys.contains("scratchpad_dir")
        let common: Set<String> = Set(["session_id", "transcript_path", "cwd", "hook_event_name"])
            .union(round4 ? ["scratchpad_dir"] : [])
        let fields: Set<String>
        var nonTextFields: Set<String> = []
        var optionalTextFields: Set<String> = []
        var permissionTool: String?
        let signal: HarnessSignal
        switch event {
        case "SessionStart":
            fields = common.union(["source"]).union(round4 && object["source"] as? String == "startup" ? ["model"] : [])
            guard object["source"] as? String == "startup" ||
                    (round4 && object["source"] as? String == "clear" && object["model"] == nil) else { return [] }
            signal = .bindSession(session)
        case "UserPromptSubmit":
            fields = common.union(["prompt_id", "permission_mode", "prompt"])
            signal = .status(.executionStarted)
        case "Stop":
            nonTextFields = ["effort", "stop_hook_active", "background_tasks", "session_crons"]
            fields = common.union(["prompt_id", "permission_mode", "last_assistant_message"])
            guard let active = object["stop_hook_active"] as? NSNumber,
                  CFGetTypeID(active) == CFBooleanGetTypeID(), !active.boolValue,
                  let effort = object["effort"] as? [String: Any], Set(effort.keys) == ["level"],
                  effort["level"] is String,
                  let tasks = object["background_tasks"] as? [Any], tasks.isEmpty,
                  let crons = object["session_crons"] as? [Any], crons.isEmpty else { return [] }
            signal = .status(.executionSucceeded)
        case "StopFailure":
            fields = common.union(["error"])
            // StopFailure replaces Stop when an API error ends the turn. Its optional
            // detail fields are not completion evidence.
            optionalTextFields = ["error_details", "last_assistant_message", "prompt_id", "permission_mode"]
            guard let error = object["error"] as? String, validHarnessID(error) else { return [] }
            signal = .status(.executionFailed)
        case "PermissionRequest":
            fields = common.union(["prompt_id", "permission_mode", "tool_name"])
            nonTextFields = ["effort", "tool_input", "permission_suggestions"]
            guard round4, let tool = object["tool_name"] as? String else { return [] }
            switch tool {
            case "Bash":
                guard let effort = object["effort"] as? [String: String], Set(effort.keys) == ["level"],
                      let input = object["tool_input"] as? [String: String], Set(input.keys) == ["command", "description"],
                      let suggestions = object["permission_suggestions"] as? [[String: Any]], suggestions.count == 1,
                      let suggestion = suggestions.first, Set(suggestion.keys) == ["type", "rules", "behavior", "destination"],
                      ["type", "behavior", "destination"].allSatisfy({ suggestion[$0] is String }),
                      let rules = suggestion["rules"] as? [[String: String]], rules.count == 1,
                      Set(rules[0].keys) == ["toolName", "ruleContent"] else { return [] }
            case "Write", "Edit":
                guard let effort = object["effort"] as? [String: String], Set(effort.keys) == ["level"],
                      let suggestions = object["permission_suggestions"] as? [[String: Any]], suggestions.count == 1,
                      let suggestion = suggestions.first, Set(suggestion.keys) == ["type", "mode", "destination"],
                      suggestion["type"] as? String == "setMode",
                      suggestion["mode"] as? String == "acceptEdits",
                      suggestion["destination"] as? String == "session" else { return [] }
                if tool == "Write" {
                    guard let input = object["tool_input"] as? [String: String],
                          Set(input.keys) == ["file_path", "content"] else { return [] }
                } else {
                    guard let input = object["tool_input"] as? [String: Any],
                          Set(input.keys) == ["file_path", "old_string", "new_string", "replace_all"],
                          input["file_path"] is String,
                          input["old_string"] is String,
                          input["new_string"] is String,
                          let replaceAll = input["replace_all"] as? NSNumber,
                          CFGetTypeID(replaceAll) == CFBooleanGetTypeID() else { return [] }
                }
            default:
                return []
            }
            permissionTool = tool
            signal = .status(.inputRequested)
        case "SessionEnd":
            fields = common.union(["reason"]).union(object.keys.contains("prompt_id") ? ["prompt_id"] : [])
            guard let reason = object["reason"] as? String,
                  round4 ? ["clear", "prompt_input_exit"].contains(reason) : reason == "other",
                  !round4 || object.keys.contains("prompt_id") == (reason == "clear") else { return [] }
            signal = .monitoring(.unavailable)
        default:
            return []
        }
        // Unknown fields/collection shapes are not evidence that a newer payload has the same semantics.
        let allowed = fields.union(nonTextFields).union(optionalTextFields)
        let keys = Set(object.keys)
        guard keys.isSubset(of: allowed),
              fields.isSubset(of: keys),
              fields.allSatisfy({ object[$0] is String }),
              optionalTextFields.allSatisfy({ object[$0] == nil || object[$0] is String }) else { return [] }
        let outcome: String?
        if event == "Stop" || event == "StopFailure",
           let prompt = object["prompt_id"] as? String, validHarnessID(prompt) {
            outcome = "prompt:\(prompt)"
        } else {
            outcome = nil
        }
        var signals = [ParsedSignal(signal, session: session, outcome: outcome)]
        if let permissionTool {
            signals.append(ParsedSignal(.evidence(StatusEvidence(
                source: .claudeHook, event: "permission.request", observedAt: date,
                selectedSession: session, rootSession: session, permissionTool: permissionTool
            )), session: session))
        }
        return signals
    }
}
