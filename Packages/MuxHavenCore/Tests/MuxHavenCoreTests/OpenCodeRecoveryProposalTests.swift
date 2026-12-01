import Foundation
import Testing
@testable import MuxHavenCore

struct OpenCodeRecoveryProposalTests {
    @Test func directoryOnlyChangeRequiresConfirmation() {
        let launch = OpenCodeLaunchContext(workingDirectory: "/synthetic/project", home: "/synthetic/home")
        let original = OpenCodeResumeContext(sessionID: HarnessSessionID("ses-root"), launch: launch)
        var resolved = original
        resolved.launch.workingDirectory = "/synthetic/worktree"
        let proposal = OpenCodeRecoveryProposal(original: original, resolved: resolved,
            requiresRuntimeConfirmation: false)
        #expect(proposal.changesDirectory)
        #expect(proposal.requiresConfirmation)
        #expect(!proposal.requiresRuntimeConfirmation)
        let unchanged = OpenCodeRecoveryProposal(original: original, resolved: original,
            requiresRuntimeConfirmation: false)
        #expect(!unchanged.changesDirectory)
        #expect(!unchanged.requiresConfirmation)
    }
}
