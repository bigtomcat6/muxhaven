import Foundation

/// Conservative pinned root-command grammar. Ambiguous/native utility modes pass through unchanged.
public enum OpenCodeInvocation {
    public static func isManagedTUI(_ arguments: [String]) -> Bool {
        let commands: Set<String> = ["upgrade", "update", "uninstall", "acp", "api", "debug", "auth", "mcp", "session", "run", "serve", "service", "web", "models", "stats", "attach", "completion", "github", "pr", "agent", "export", "import", "help", "mini"]
        var index = 0, directory = false
        while index < arguments.count {
            let argument = arguments[index]
            guard !argument.utf8.contains(0) else { return false }
            if ["--session", "-s", "--prompt"].contains(argument) {
                index += 1
                guard index < arguments.count, !arguments[index].isEmpty else { return false }
            } else if argument.hasPrefix("--session=") || argument.hasPrefix("--prompt=") {
                guard argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).last?.isEmpty == false else { return false }
            } else if ["--continue", "-c"].contains(argument) {
                // Deliberately exclude auto-approval and other unverified modes.
            } else if argument.hasPrefix("-") || argument.isEmpty || commands.contains(argument) || directory {
                return false
            } else { directory = true }
            index += 1
        }
        return true
    }
}
