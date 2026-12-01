#if os(macOS)
import Foundation
import Observation
import MuxHavenCore
import MuxHavenHost

/// Owns recovery review only. Resolving a child produces a proposal without calling the Host.
@MainActor @Observable
final class RecoveryFormModel {
    struct Proposal: Equatable {
        let originalID: HarnessSessionID
        let enteredDirectory: String
        let target: OpenCodeResumeContext
        var requiresRuntimeConfirmation = false
    }

    private(set) var busy = false
    var problem: String?
    private(set) var proposal: Proposal?
    private let review: @Sendable (OpenCodeResumeContext, OpenCodeConfigurationReference?) async throws -> OpenCodeRecoveryProposal
    private let recover: (OpenCodeResumeContext?, OpenCodeConfigurationReference?, Bool) async throws -> Void
    private let preflight: () async throws -> Void

    init(resolve: (@Sendable (OpenCodeResumeContext, OpenCodeConfigurationReference?) async throws -> OpenCodeResumeContext)? = nil,
         propose: @escaping @Sendable (OpenCodeResumeContext, OpenCodeConfigurationReference?) async throws -> OpenCodeRecoveryProposal = PersistentTerminalHost.proposeNativeRecovery,
         preflight: @escaping () async throws -> Void = {},
         recover: @escaping (OpenCodeResumeContext?, OpenCodeConfigurationReference?, Bool) async throws -> Void) {
        if let resolve {
            review = { target, configuration in
                OpenCodeRecoveryProposal(original: target, resolved: try await resolve(target, configuration), requiresRuntimeConfirmation: false)
            }
        } else { review = propose }
        self.recover = recover
        self.preflight = preflight
    }

    func cancelProposal() { proposal = nil }

    func confirmProposal() async {
        guard let proposal, !busy else { return }
        // restore rechecks the proposed root; another changed identity needs a new confirmation.
        await restore(target: proposal.target, configuration: proposal.target.configuration)
    }

    func restore(target: OpenCodeResumeContext?, configuration: OpenCodeConfigurationReference?, newConversation: Bool = false) async {
        guard !busy else { return }
        busy = true; problem = nil; proposal = nil
        defer { busy = false }
        do {
            try await preflight()
            try Task.checkCancellation()
            var checked = target
            if let target, !newConversation {
                let reviewed = try await review(target, configuration)
                var resolved = reviewed.resolved
                try Task.checkCancellation()
                resolved.configuration = configuration
                if reviewed.requiresConfirmation {
                    proposal = Proposal(originalID: target.sessionID,
                        enteredDirectory: target.launch.workingDirectory, target: resolved,
                        requiresRuntimeConfirmation: reviewed.requiresRuntimeConfirmation)
                    return
                }
                checked = resolved
            }
            try Task.checkCancellation()
            try await recover(checked, configuration, newConversation)
        } catch { problem = Self.message(for: error) }
    }

    static func message(for error: any Error) -> String {
        if let issue = error as? HostLifecycleIssue { return Strings.hostLifecycleIssue(issue) }
        return switch error {
        case TerminalHostError.openCodeConfigurationUnavailable: Strings.configurationUnavailable
        case TerminalHostError.stillRunning: Strings.recoveryStillRunning
        case TerminalHostError.notRunning: Strings.hostLifecycleIssue(.unavailable)
        case TerminalHostError.launchFailed(let reason):
            if let issue = OpenCodeLaunchIssue(rawValue: reason) { Strings.openCodeLaunchIssue(issue) }
            else if let issue = OpenCodeRecoveryIssue(rawValue: reason) { Strings.openCodeRecoveryIssue(issue) }
            else if let issue = HostLifecycleIssue(rawValue: reason) { Strings.hostLifecycleIssue(issue) }
            else if reason == "An older background Host is still running. Existing terminals are preserved. After finishing your tasks, choose Update Background Host in Settings before starting or restoring a harness." {
                Strings.recoveryRequiresHostUpdate
            } else if ["OpenCode history check failed", "OpenCode history check could not start"].contains(reason) {
                Strings.openCodeRecoveryIssue(.historyUnavailable)
            } else { Strings.recoveryFailed }
        default: Strings.recoveryFailed
        }
    }
}
#endif
