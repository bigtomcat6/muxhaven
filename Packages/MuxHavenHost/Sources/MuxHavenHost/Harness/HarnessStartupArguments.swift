import Foundation
import MuxHavenCore

/// Validated before lookup or allocation; both launch paths use the hook's existing byte budget.
struct HarnessStartupArguments {
    let argv: [String]
    let encoded: String

    init(_ startup: HarnessStartup) throws {
        guard let name = startup.harness.launchCommand else {
            throw TerminalHostError.launchFailed("Startup requires an agent harness")
        }
        var argv = [name]
        if let target = startup.resumeSessionID {
            switch startup.harness {
            case .claudeCode:
                guard startup.firstPrompt?.isEmpty != false,
                      let id = UUID(uuidString: target.rawValue) else {
                    throw TerminalHostError.launchFailed("Invalid Claude recovery target")
                }
                argv += ["--resume", id.uuidString.lowercased()]
            case .opencode:
                let probe = OpenCodeResumeContext(sessionID: target,
                    launch: OpenCodeLaunchContext(workingDirectory: "/", home: "/"))
                guard startup.firstPrompt?.isEmpty != false, probe.isValid else {
                    throw TerminalHostError.launchFailed("Invalid or ambiguous OpenCode recovery target")
                }
                argv += ["-s", target.rawValue]
            default:
                throw TerminalHostError.launchFailed("Conversation recovery is unavailable for this harness")
            }
        }
        if let prompt = startup.firstPrompt, !prompt.isEmpty {
            guard !prompt.utf8.contains(0) else {
                throw TerminalHostError.launchFailed("First prompt contains NUL")
            }
            let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            // Installed help documents no end-of-options escape or positional command precedence.
            // A combining mark must not hide the leading ASCII hyphen inside a grapheme.
            guard trimmed.unicodeScalars.first != "-", !Self.commands(for: startup.harness).contains(trimmed) else {
                throw TerminalHostError.launchFailed("First prompt is ambiguous with a harness option or subcommand; rephrase it")
            }
            argv += startup.harness == .opencode ? ["--prompt", prompt] : [prompt]
        }
        let limit = StatusIngressMessage.maximumEncodedBytes
        var bytes = 0
        for field in argv {
            guard field.utf8.count < limit - bytes else {
                throw TerminalHostError.launchFailed("First prompt exceeds the startup byte limit")
            }
            bytes += field.utf8.count + 1
        }
        let json = try JSONEncoder().encode(argv)
        let encoded = json.base64EncodedString()
        guard json.count <= limit, encoded.utf8.count <= limit else {
            throw TerminalHostError.launchFailed("First prompt exceeds the startup byte limit")
        }
        self.argv = argv
        self.encoded = encoded
    }

    private static func commands(for kind: HarnessKind) -> Set<String> {
        switch kind {
        case .claudeCode:
            Set("agents attach auth auto-mode doctor gateway import install logs mcp plugin plugins purge respawn rm setup-token stop kill ultrareview update upgrade help".split(separator: " ").map(String.init))
        case .codexCLI:
            Set("agents exec e review login logout mcp plugin app-server remote-control app completion update doctor sandbox debug apply a resume queue archive delete migrate-rollouts unarchive fork cloud exec-server features help".split(separator: " ").map(String.init))
        default: []
        }
    }
}
