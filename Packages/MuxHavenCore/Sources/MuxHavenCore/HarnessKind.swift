/// Identifies a command-line harness, independently of its installed version.
public enum HarnessKind: String, Codable, CaseIterable, Sendable {
    case shell
    case opencode
    case claudeCode
    case codexCLI
}
