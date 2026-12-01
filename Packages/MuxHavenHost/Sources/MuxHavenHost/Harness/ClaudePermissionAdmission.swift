import Foundation
import CoreFoundation
import MuxHavenCore

/// Exact provider data admitted by the GUI permission path. Anything that can
/// change what the tool would do outside the displayed summary is refused; the
/// TUI remains the only path for those prompts.
struct ClaudePermissionDetail: Equatable, Sendable {
    let toolName: String
    let summary: String
    let session: HarnessSessionID
    let promptID: String?
}

enum ClaudePermissionPayload {
    static let maximumSummaryBytes = 1_024
    private static let bashFields: Set<String> = ["command", "description"]
    private static let readFields: Set<String> = ["file_path", "offset", "limit"]

    static func parse(_ payload: Data) -> ClaudePermissionDetail? {
        guard payload.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              object["hook_event_name"] as? String == "PermissionRequest",
              let session = ClaudeManagedEventParser.validIdentifier(object["session_id"] as? String),
              let tool = object["tool_name"] as? String,
              let input = object["tool_input"] as? [String: Any] else { return nil }
        // Unknown top-level fields are ignored: Claude Code adds hook fields in ordinary
        // releases, and rejecting them would silently remove the GUI path. What the tool
        // runs is fixed by `tool_input`, which stays an exact allowlist below.
        guard object["permission_mode"] == nil || object["permission_mode"] is String,
              object["scratchpad_dir"] == nil || object["scratchpad_dir"] is String else { return nil }
        if let prompt = object["prompt_id"] {
            guard let prompt = prompt as? String,
                  ClaudeManagedEventParser.validStringIdentifier(prompt) != nil else { return nil }
        }
        let summary: String
        switch tool {
        case "Bash":
            guard Set(input.keys).isSubset(of: bashFields),
                  let command = input["command"] as? String,
                  let valid = printable(command) else { return nil }
            if let description = input["description"] {
                guard let description = description as? String, printable(description) != nil else { return nil }
            }
            summary = valid
        case "Read":
            guard Set(input.keys).isSubset(of: readFields),
                  let path = input["file_path"] as? String,
                  let valid = printable(path), valid.hasPrefix("/"),
                  !valid.utf8.contains(0),
                  !valid.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            for key in ["offset", "limit"] {
                guard let raw = input[key] else { continue }
                guard let number = raw as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
                let value = number.intValue
                guard key == "offset" ? value >= 0 : value > 0 else { return nil }
            }
            summary = valid
        default:
            return nil
        }
        return ClaudePermissionDetail(
            toolName: tool,
            summary: summary,
            session: session,
            promptID: ClaudeManagedEventParser.validStringIdentifier(object["prompt_id"] as? String)
        )
    }

    /// The summary is shown verbatim. Non-printable/control, bidi, zero-width,
    /// line/paragraph separators and other invisible spoof characters are
    /// refused instead of sanitized so the rendered text always equals the
    /// admitted command or path. Empty and over-budget text is never truncated.
    static func printable(_ text: String) -> String? {
        printable(text, maximumBytes: maximumSummaryBytes)
    }

    static func printable(_ text: String, maximumBytes: Int) -> String? {
        guard !text.isEmpty, text.utf8.count <= maximumBytes else { return nil }
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if scalar == " " { continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator,
                 .surrogate, .privateUse, .unassigned:
                return nil
            default:
                break
            }
            if value == 0x061C || value == 0x2028 || value == 0x2029 {
                return nil
            }
            if (0x200B...0x200F).contains(value)
                || (0x202A...0x202E).contains(value)
                || (0x2066...0x2069).contains(value)
                || (0xFE00...0xFE0F).contains(value)
                || (0xFDD0...0xFDEF).contains(value)
                || value & 0xFFFF == 0xFFFE || value & 0xFFFF == 0xFFFF {
                return nil
            }
        }
        return text
    }
}
