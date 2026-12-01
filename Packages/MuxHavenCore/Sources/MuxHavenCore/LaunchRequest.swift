import Foundation

/// What the launch panel asks for (UI spec §8).
public struct LaunchRequest: Equatable, Sendable {
    public var harness: HarnessKind
    public var directory: String
    public var firstPrompt: String
    public var openCodeConfiguration: OpenCodeConfigurationReference?
    public var workspace: UUID?
    public var location: LaunchLocation

    public init(harness: HarnessKind, directory: String, firstPrompt: String = "", workspace: UUID? = nil, openCodeConfiguration: OpenCodeConfigurationReference? = nil, location: LaunchLocation = .currentDirectory) {
        self.location = location
        self.harness = harness
        self.directory = directory
        self.firstPrompt = firstPrompt
        self.workspace = workspace
        self.openCodeConfiguration = openCodeConfiguration
    }

    /// Checks the request against what is installed and what the Host can deliver.
    ///
    /// A shell never carries a startup or a prompt; an agent harness carries its startup, and its
    /// first prompt only when the Host supports first prompts.
    public func validated(available: Set<HarnessKind>, firstPromptSupported: Bool) throws(LaunchProblem) -> ValidatedLaunch {
        let path = location == .currentDirectory ? directory.trimmingCharacters(in: .whitespacesAndNewlines) : directory
        guard !path.isEmpty else { throw .noDirectory }
        guard path.hasPrefix("/") else { throw .relativeDirectory }
        guard available.contains(harness) else { throw .harnessNotFound }
        guard harness != .shell else { return ValidatedLaunch(directory: path, startup: nil, workspace: workspace, location: location) }
        let prompt = firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let startup = HarnessStartup(harness: harness, firstPrompt: firstPromptSupported && !prompt.isEmpty ? prompt : nil)
        return ValidatedLaunch(directory: path, startup: startup, workspace: workspace, openCodeConfiguration: harness == .opencode ? openCodeConfiguration : nil, location: location)
    }
}

public enum LaunchProblem: Error, Equatable, Sendable {
    case noDirectory
    case relativeDirectory
    case harnessNotFound
}

public struct ValidatedLaunch: Equatable, Sendable {
    public let directory: String
    public let startup: HarnessStartup?
    public let workspace: UUID?
    public var openCodeConfiguration: OpenCodeConfigurationReference? = nil
    public var location: LaunchLocation = .currentDirectory
}
