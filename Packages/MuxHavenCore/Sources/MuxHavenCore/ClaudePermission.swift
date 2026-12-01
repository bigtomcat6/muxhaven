import Foundation

/// One managed Claude permission question presented to a local GUI attachment.
///
/// The summary is exact provider text validated by the Host: either the full
/// Bash command or the absolute Read path. It is never truncated and must be
/// rendered as-is while the answer controls are reachable.
public struct ClaudePermissionRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let toolName: String
    public let summary: String

    public init(id: UUID, toolName: String, summary: String) {
        self.id = id
        self.toolName = toolName
        self.summary = summary
    }
}

/// The only GUI verdicts a managed Claude permission prompt accepts.
public enum ClaudePermissionDecision: String, Codable, Equatable, Sendable {
    case allow
    case deny
}
