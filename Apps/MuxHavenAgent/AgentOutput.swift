import Foundation
import MuxHavenCore

enum AgentOutput {
    static func writeLine(_ value: String) throws {
        var data = Data(value.utf8)
        data.append(0x0a)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func writeJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try writeLine(String(decoding: encoder.encode(value), as: UTF8.self))
    }

    static func childList(_ children: [AgentChildStatus], json: Bool) throws {
        if json {
            try writeJSON(children)
            return
        }
        guard !children.isEmpty else {
            try writeLine("No children.")
            return
        }
        for child in children {
            var flags: [String] = []
            if child.isActive { flags.append("active") }
            if child.isUserControlled { flags.append("user-controlled") }
            if let pending = child.pendingApprovalID { flags.append("pending:\(pending)") }
            let suffix = flags.isEmpty ? "" : "  [\(flags.joined(separator: ", "))]"
            try writeLine(
                "\(child.childID.rawValue.uuidString)  "
                + "\(child.activity?.rawValue ?? "unknown")  "
                + "\(singleLine(child.title))\(suffix)")
        }
    }

    static func childStatus(_ child: AgentChildStatus, json: Bool) throws {
        if json {
            try writeJSON(child)
            return
        }
        var lines = [
            "child: \(child.childID.rawValue.uuidString)",
            "parent: \(child.parentID.rawValue.uuidString)",
            "title: \(singleLine(child.title))",
            "state: \(child.activity?.rawValue ?? "unknown")",
            "active: \(child.isActive ? "yes" : "no")",
            "user-controlled: \(child.isUserControlled ? "yes" : "no")",
        ]
        if let terminalID = child.terminalID {
            lines.append("terminal: \(terminalID.rawValue.uuidString)")
        }
        if let pending = child.pendingApprovalID {
            lines.append("pending-approval: \(singleLine(pending))")
        }
        if let latest = child.latestUpdate {
            lines.append("latest: \(singleLine(latest))")
        }
        if let result = child.lastTurnResult {
            let outcome = result.outcome.map { " \(singleLine($0))" } ?? ""
            lines.append("last-result: \(result.status.rawValue)\(outcome)")
        }
        appendList("requests", child.pendingRequestDescriptions, to: &lines)
        appendList("recent", child.recentMessages, to: &lines)
        appendList("changed-files", child.changedFiles, to: &lines)
        for line in lines { try writeLine(line) }
    }

    private static func appendList(_ name: String, _ values: [String], to lines: inout [String]) {
        guard !values.isEmpty else { return }
        lines.append("\(name):")
        for value in values { lines.append("  - \(singleLine(value))") }
    }

    /// Human output is one line per fact. JSON remains the lossless form.
    private static func singleLine(_ value: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x00...0x1f, 0x7f:
                result.append(UnicodeScalar(0x20)!)
            default:
                result.append(scalar)
            }
        }
        return String(result)
    }
}
