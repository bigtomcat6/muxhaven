/// Verified identity and runtime changes are proposals until explicitly confirmed.
public struct OpenCodeRecoveryProposal: Equatable, Sendable {
    public let original: OpenCodeResumeContext
    public let resolved: OpenCodeResumeContext
    public let requiresRuntimeConfirmation: Bool
    /// Only `proposal` changes the directory, and only after canonical comparison, so raw inequality is sufficient.
    public var changesDirectory: Bool { original.launch.workingDirectory != resolved.launch.workingDirectory }
    public var requiresConfirmation: Bool {
        original.sessionID != resolved.sessionID || requiresRuntimeConfirmation || changesDirectory
    }

    public init(original: OpenCodeResumeContext, resolved: OpenCodeResumeContext, requiresRuntimeConfirmation: Bool) {
        self.original = original; self.resolved = resolved; self.requiresRuntimeConfirmation = requiresRuntimeConfirmation
    }
}
