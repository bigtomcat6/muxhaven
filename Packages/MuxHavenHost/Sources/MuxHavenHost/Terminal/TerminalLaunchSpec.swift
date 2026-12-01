import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What the Host should launch for a new terminal.
public struct TerminalLaunchSpec: Codable, Equatable, Sendable {
    public var executable: String
    public var arguments: [String]
    /// Added to the environment the Host builds; never replaces it wholesale.
    public var environment: [String: String]
    public var workingDirectory: String
    /// `argv[0]`; a leading "-" asks a shell to start as a login shell.
    public var argv0: String?
    public var title: String
    public var harness: HarnessKind
    public var columns: Int
    public var rows: Int
    /// A harness to start in this terminal (launch panel), run through shell integration when possible.
    public var startup: HarnessStartup?
    public var directHarnessStartup: Bool?
    public var shellIntegrationEnabled: Bool?
    public var openCodeConfiguration: OpenCodeConfigurationReference?
    /// A verified Claude conversation carried into a replacement PTY. Internal
    /// recovery metadata; fresh launches leave it nil.
    public var claudeCodeSession: ClaudeCodeSession?

    public init(
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: String,
        argv0: String? = nil,
        title: String,
        harness: HarnessKind,
        columns: Int = TerminalLimits.defaultColumns,
        rows: Int = TerminalLimits.defaultRows,
        startup: HarnessStartup? = nil,
        openCodeConfiguration: OpenCodeConfigurationReference? = nil,
        claudeCodeSession: ClaudeCodeSession? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.argv0 = argv0
        self.title = title
        self.harness = harness
        self.columns = columns
        self.rows = rows
        self.startup = startup
        self.openCodeConfiguration = openCodeConfiguration
        self.claudeCodeSession = claudeCodeSession
    }

    /// The account's login shell, started as a login shell in `workingDirectory`.
    public static func loginShell(workingDirectory: String) -> TerminalLaunchSpec {
        let shell = accountShell()
        let name = URL(fileURLWithPath: shell).lastPathComponent
        return TerminalLaunchSpec(
            executable: shell,
            workingDirectory: workingDirectory,
            argv0: "-" + name,
            title: name,
            harness: .shell
        )
    }

    private static func accountShell() -> String {
        if let entry = getpwuid(getuid()), let raw = entry.pointee.pw_shell {
            let shell = String(cString: raw)
            if shell.hasPrefix("/") { return shell }
        }
        if let shell = ProcessInfo.processInfo.environment["SHELL"], shell.hasPrefix("/") {
            return shell
        }
        return "/bin/sh"
    }
}
