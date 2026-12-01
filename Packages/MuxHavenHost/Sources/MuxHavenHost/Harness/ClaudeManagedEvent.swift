import Foundation
import CoreFoundation
import MuxHavenCore

/// A verified Claude Code hook observation from the dedicated managed launch.
///
/// This is deliberately separate from `ClaudeCodeAdapter`: only a launch the
/// Host itself created with the private `claude-settings.json` may publish
/// these events. Arbitrary `claude` typed in a normal shell keeps the legacy
/// adapter path and never creates a recoverable session.
struct ClaudeManagedEvent: Equatable, Sendable {
    enum Payload: Equatable, Sendable {
        case sessionStart(source: String, sessionTitle: String?)
        case userPromptSubmit(prompt: String, promptID: String?)
        case postToolUse(promptID: String?)
        case permissionRequest(promptID: String?)
        /// An `AskUserQuestion` PermissionRequest. It shares the permission
        /// waiting state with `permissionRequest` but never installs the #111
        /// Bash/Read GUI banner; its typed questions feed the peer answer path.
        case questionRequest(promptID: String?)
        case notification(type: String)
        case stop(promptID: String?, hasBackgroundWork: Bool)
        case sessionEnd(reason: String)
    }

    let session: HarnessSessionID
    let transcriptPath: String?
    let payload: Payload
    /// Present only for `Stop`. The parser keeps this nil unless the hook
    /// explicitly reported an inactive stop, so a constructed or legacy event
    /// can never satisfy the agent-messaging continuation guard by accident.
    let stopHookActive: Bool?

    init(session: HarnessSessionID, transcriptPath: String?, payload: Payload,
         stopHookActive: Bool? = nil) {
        self.session = session
        self.transcriptPath = transcriptPath
        self.payload = payload
        self.stopHookActive = stopHookActive
    }
}

/// Parser for the managed Claude hook wire. Unknown events, missing fields or
/// malformed values produce no observation rather than a guess. Fields the
/// parser does not read are ignored: Claude Code adds hook fields in ordinary
/// releases, and rejecting them would silently stop every status update. No
/// signal here records a turn result, so an extra field cannot invent one.
enum ClaudeManagedEventParser {
    static let maximumPayloadBytes = 65_536
    private static let commonFields: Set<String> = ["session_id", "transcript_path", "cwd", "hook_event_name"]
    private static let maximumTranscriptPathLength = 4_096
    private static let maximumPromptLength = AttentionText.maximumLength
    private static let sourceValues = ["startup", "resume", "clear", "compact"]
    private static let sessionEndReasons = ["clear", "resume", "logout", "prompt_input_exit", "other"]

    static func parse(_ payload: Data) -> ClaudeManagedEvent? {
        guard payload.count <= maximumPayloadBytes,
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let event = object["hook_event_name"] as? String,
              let rawSession = object["session_id"] as? String,
              let session = validIdentifier(rawSession) else { return nil }
        let signal: ClaudeManagedEvent.Payload
        var stopHookActive: Bool?
        switch event {
        case "SessionStart":
            guard let source = object["source"] as? String, sourceValues.contains(source) else { return nil }
            guard optionalString(object["model"]), optionalString(object["agent_type"]),
                  optionalString(object["session_title"]) else { return nil }
            signal = .sessionStart(source: source,
                                   sessionTitle: object["session_title"] as? String ?? nil)
        case "UserPromptSubmit":
            guard let prompt = object["prompt"] as? String, !prompt.isEmpty,
                  optionalString(object["prompt_id"]), optionalString(object["permission_mode"]),
                  optionalString(object["session_title"]) else { return nil }
            signal = .userPromptSubmit(prompt: prompt, promptID: validStringIdentifier(object["prompt_id"] as? String))
        case "PostToolUse":
            guard let promptID = object["prompt_id"] as? String, validIdentifier(promptID) != nil,
                  let tool = object["tool_name"] as? String, !tool.isEmpty,
                  object["tool_input"] is [String: Any], object["tool_response"] != nil,
                  let toolUseID = object["tool_use_id"] as? String, validIdentifier(toolUseID) != nil,
                  optionalString(object["permission_mode"]), optionalNumber(object["duration_ms"]),
                  optionalEffort(object["effort"]) else { return nil }
            signal = .postToolUse(promptID: promptID)
        case "PermissionRequest":
            guard let tool = object["tool_name"] as? String, !tool.isEmpty,
                  optionalString(object["prompt_id"]), optionalString(object["permission_mode"]) else { return nil }
            let promptID = validStringIdentifier(object["prompt_id"] as? String)
            signal = tool == "AskUserQuestion"
                ? .questionRequest(promptID: promptID)
                : .permissionRequest(promptID: promptID)
        case "Notification":
            guard let type = object["notification_type"] as? String,
                  let message = object["message"] as? String, !message.isEmpty,
                  optionalString(object["title"]) else { return nil }
            signal = .notification(type: type)
        case "Stop":
            guard let active = object["stop_hook_active"] as? NSNumber,
                  CFGetTypeID(active) == CFBooleanGetTypeID(), !active.boolValue,
                  let tasks = object["background_tasks"] as? [Any],
                  let crons = object["session_crons"] as? [Any],
                  optionalString(object["prompt_id"]), optionalString(object["permission_mode"]),
                  optionalString(object["last_assistant_message"]),
                  optionalEffort(object["effort"]) else { return nil }
            signal = .stop(promptID: validStringIdentifier(object["prompt_id"] as? String),
                           hasBackgroundWork: !tasks.isEmpty || !crons.isEmpty)
            stopHookActive = false
        case "SessionEnd":
            guard optionalString(object["prompt_id"]),
                  let reason = object["reason"] as? String, sessionEndReasons.contains(reason) else { return nil }
            signal = .sessionEnd(reason: reason)
        default:
            return nil
        }
        for key in commonFields {
            guard object[key] is String else { return nil }
        }
        guard let transcript = canonicalTranscriptPath(object["transcript_path"] as? String,
                                                      session: session) else { return nil }
        return ClaudeManagedEvent(session: session, transcriptPath: transcript,
                                  payload: signal, stopHookActive: stopHookActive)
    }

    /// Normalizes a submitted prompt into the bounded first-prompt title.
    /// Control/format characters and line breaks collapse to one space; empty
    /// or all-whitespace prompts produce an empty title instead of inventing one.
    static func normalizedTitle(_ prompt: String) -> String {
        var text = ""
        for scalar in prompt.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .format: continue
            case .control: text.append(" ")
            default: text.unicodeScalars.append(scalar)
            }
        }
        let normalized = text.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return String(normalized.prefix(maximumPromptLength))
    }

    /// A transcript path is accepted only when it is an absolute, bounded path
    /// whose final component is `<session_id>.jsonl`. Filesystem validation
    /// (regular file, no symlinks, under the configured projects directory)
    /// happens later, off the terminal queue, before any read.
    static func canonicalTranscriptPath(_ raw: String?, session: HarnessSessionID) -> String? {
        guard let raw, raw.utf8.count <= maximumTranscriptPathLength else { return nil }
        // Do not use AttentionText.sanitize here: it truncates to the display
        // title budget. Transcript paths are bounded separately and may be
        // legitimately longer than a title.
        let sanitized = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            let category = $0.properties.generalCategory
            return category != .control && category != .format
        }))
        guard sanitized == raw, sanitized.hasPrefix("/"), !sanitized.utf8.contains(0),
              !sanitized.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              URL(fileURLWithPath: sanitized).lastPathComponent == session.rawValue + ".jsonl" else { return nil }
        return sanitized
    }

    static func validIdentifier(_ raw: String?) -> HarnessSessionID? {
        validStringIdentifier(raw).map(HarnessSessionID.init)
    }

    static func validStringIdentifier(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 256,
              raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\")) == nil else { return nil }
        return raw
    }

    private static func optionalString(_ value: Any?) -> Bool {
        value == nil || value is String
    }

    private static func optionalNumber(_ value: Any?) -> Bool {
        guard let value else { return true }
        return value is NSNumber && CFGetTypeID(value as AnyObject) != CFBooleanGetTypeID()
    }

    private static func optionalEffort(_ value: Any?) -> Bool {
        guard let value else { return true }
        guard let effort = value as? [String: Any], Set(effort.keys) == ["level"] else { return false }
        return effort["level"] is String
    }
}