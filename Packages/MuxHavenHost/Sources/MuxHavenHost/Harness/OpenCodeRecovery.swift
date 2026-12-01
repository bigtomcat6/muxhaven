import Foundation
import MuxHavenCore
import MuxHavenIngress

public enum OpenCodeRecovery {
    /// The Host validates the explicitly confirmed root before starting a replacement terminal.
    public static func validate(_ target: OpenCodeResumeContext, executable: URL,
                                configuration: OpenCodeConfigurationReference?) async throws {
        let proposal = try await proposal(target, executable: executable, configuration: configuration)
        guard !proposal.changesDirectory else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.directoryMismatch.rawValue)
        }
        guard proposal.original.sessionID == proposal.resolved.sessionID else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.childConversation.rawValue)
        }
        guard !proposal.requiresRuntimeConfirmation else { throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.runtimeTransition.rawValue) }
    }

    public static func proposal(_ target: OpenCodeResumeContext, executable: URL,
                                configuration: OpenCodeConfigurationReference?) async throws -> OpenCodeRecoveryProposal {
        try Task.checkCancellation()
        guard target.isValid, HarnessLocator.executableURL(executable.path) != nil else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.invalidTarget.rawValue)
        }
        if let configuration { try OpenCodeConfigurationFile.validate(path: configuration.path) }
        var environment = AgentMessagingOperatorPolicy.removingPeerAnswers(
            from: ProcessInfo.processInfo.environment)
        for key in ["HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "OPENCODE_DB", "OPENCODE_CONFIG", "OPENCODE_CONFIG_CONTENT", "OPENCODE_CLI_CONFIG_CONTENT", "OPENCODE_TUI_CONFIG"] { environment.removeValue(forKey: key) }
        environment.merge(target.launch.environment) { _, new in new }
        environment["OPENCODE_CONFIG"] = configuration?.path
        let work = Task.detached { [environment] in
            let runtime = try OpenCodeVersionProbe.read(executable: executable, environment: environment,
                workingDirectory: target.launch.workingDirectory, until: .now + .seconds(2))
            guard let profile = runtime.profile else { throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue) }
            if target.launch.profile?.isV2 == true && profile == .v1 {
                throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.runtimeDowngrade.rawValue)
            }
            let recorded: OpenCodeRecoveryMetadata.Root
            if profile == .v1 {
                recorded = try legacyMetadata(target, environment: environment)
            } else {
                recorded = try v2Metadata(target.sessionID, runtime: runtime, environment: environment,
                    directory: target.launch.workingDirectory)
            }
            var resolved = target
            resolved.sessionID = recorded.sessionID
            try applyRecordedDirectory(recorded.directory, to: &resolved)
            resolved.configuration = configuration
            resolved.launch.bridgeID = nil
            resolved.launch.profile = profile; resolved.launch.reportedVersion = runtime.version
            return OpenCodeRecoveryProposal(original: target, resolved: resolved,
                requiresRuntimeConfirmation: profile.isV2 &&
                    (target.launch.profile != profile || target.launch.reportedVersion != runtime.version))
        }
        return try await withTaskCancellationHandler {
            let result = try await work.value; try Task.checkCancellation(); return result
        } onCancel: { work.cancel() }
    }

    static func validateManagedResume(_ sessionID: HarnessSessionID, runtime: OpenCodeRuntime,
                                      environment: [String: String], workingDirectory: String) throws {
        let recorded = try v2Metadata(sessionID, runtime: runtime, environment: environment, directory: workingDirectory)
        guard OpenCodeRecoveryMetadata.sameDirectory(recorded.directory, workingDirectory) else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.directoryMismatch.rawValue)
        }
        guard recorded.sessionID == sessionID else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.childConversation.rawValue)
        }
    }

    private static func v2Metadata(_ sessionID: HarnessSessionID, runtime: OpenCodeRuntime,
                                   environment: [String: String], directory: String) throws -> OpenCodeRecoveryMetadata.Root {
        guard let profile = runtime.profile, profile.isV2 else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
        }
        try runtime.validateExecutable()
        let output = try OpenCodeVersionProbe.output(executable: runtime.executable, arguments: ["debug", "paths", "db"],
            environment: environment, workingDirectory: directory, until: .now + .seconds(2))
        try runtime.validateExecutable()
        let database = output.hasSuffix("\n") ? String(output.dropLast()) : output
        guard database.hasPrefix("/"), !database.contains("\n"), !database.contains("\r"),
              !database.utf8.contains(0), database.utf8.count <= 8192 else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.historyUnavailable.rawValue)
        }
        return try OpenCodeRecoveryMetadata.root(for: sessionID, databasePath: database, profile: profile)
    }

    /// A changed identity is a proposal for explicit confirmation, never authorization to launch.
    /// Legacy v1 identity-only API. Version-aware callers use proposal with the actual executable.
    public static func resolve(_ target: OpenCodeResumeContext,
                               configuration: OpenCodeConfigurationReference?) async throws -> OpenCodeResumeContext {
        try await resolve(target, configuration: configuration,
                          environment: AgentMessagingOperatorPolicy.removingPeerAnswers(
                            from: ProcessInfo.processInfo.environment))
    }

    static func resolve(_ target: OpenCodeResumeContext, configuration: OpenCodeConfigurationReference?,
                        environment: [String: String]) async throws -> OpenCodeResumeContext {
        try Task.checkCancellation()
        guard target.launch.profile?.isV2 != true else { throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.invalidMetadata.rawValue) }
        guard target.isValid, isRestorableDirectory(target.launch.workingDirectory) else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.invalidTarget.rawValue)
        }
        if let configuration { try OpenCodeConfigurationFile.validate(path: configuration.path) }
        let task = Task.detached { try legacyResolution(target, environment: environment) }
        return try await withTaskCancellationHandler {
            let proposal = try await task.value
            try Task.checkCancellation()
            return proposal
        } onCancel: { task.cancel() }
    }
    private static func applyRecordedDirectory(_ directory: String, to target: inout OpenCodeResumeContext) throws {
        guard !OpenCodeRecoveryMetadata.sameDirectory(directory, target.launch.workingDirectory) else { return }
        guard isRestorableDirectory(directory) else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.originalDirectoryUnavailable.rawValue)
        }
        target.launch.workingDirectory = directory
    }

    private static func isRestorableDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue && FileManager.default.isReadableFile(atPath: path)
    }

    private static func legacyResolution(_ target: OpenCodeResumeContext, environment: [String: String]) throws -> OpenCodeResumeContext {
        let recorded = try legacyMetadata(target, environment: environment)
        guard OpenCodeRecoveryMetadata.sameDirectory(recorded.directory, target.launch.workingDirectory) else {
            throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.directoryMismatch.rawValue)
        }
        var resolved = target
        resolved.sessionID = recorded.sessionID
        return resolved
    }

    private static func legacyMetadata(_ target: OpenCodeResumeContext,
                                       environment: [String: String]) throws -> OpenCodeRecoveryMetadata.Root {
        // Matches the verified OpenCode 1.19.x release storage contract. Never search other
        // HOME/XDG locations or channel databases when this location is absent.
        let data = URL(fileURLWithPath: target.launch.dataHome ?? target.launch.home + "/.local/share")
            .appendingPathComponent("opencode")
        let databasePath: String
        if let override = target.launch.databaseOverride ?? environment["OPENCODE_DB"], !override.isEmpty {
            guard override != ":memory:" else { throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.historyUnavailable.rawValue) }
            databasePath = override.hasPrefix("/") ? override : data.appendingPathComponent(override).path
        } else { databasePath = data.appendingPathComponent("opencode.db").path }
        return try OpenCodeRecoveryMetadata.root(for: target.sessionID, databasePath: databasePath)
    }

}
