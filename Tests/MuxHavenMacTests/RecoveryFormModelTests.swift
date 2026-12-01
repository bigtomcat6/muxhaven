#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

@MainActor
struct RecoveryFormModelTests {
    private func target(_ id: String = "ses-child") -> OpenCodeResumeContext {
        OpenCodeResumeContext(sessionID: HarnessSessionID(id), launch: .init(
            workingDirectory: "/synthetic/project", home: "/synthetic/home", dataHome: "/synthetic/data"),
            configuration: .init(name: "Saved", path: "/synthetic/selected.json"))
    }

    @Test func runtimeTransitionRequiresConfirmationAndRevalidation() async {
        var submissions = 0
        let flow = RecoveryFormModel(propose: { target, _ in
            var resolved = target; resolved.launch.profile = .v2_1_4; resolved.launch.reportedVersion = "2.1.4"
            return OpenCodeRecoveryProposal(original: target, resolved: resolved,
                requiresRuntimeConfirmation: target.launch.profile != .v2_1_4)
        }, recover: { target, _, _ in
            #expect(target?.launch.profile == .v2_1_4); submissions += 1
        })
        await flow.restore(target: target("ses-root"), configuration: nil)
        #expect(submissions == 0 && flow.proposal?.requiresRuntimeConfirmation == true)
        flow.cancelProposal(); #expect(submissions == 0)
        await flow.restore(target: target("ses-root"), configuration: nil)
        await flow.confirmProposal()
        #expect(submissions == 1 && flow.proposal == nil)
    }

    @Test func childRequiresConfirmationAndCancelDoesNotSubmit() async throws {
        var submissions = 0
        let flow = RecoveryFormModel(resolve: { target, _ in
            var root = target; root.sessionID = HarnessSessionID("ses-root"); return root
        }, recover: { _, _, _ in submissions += 1 })
        let original = target()
        await flow.restore(target: original, configuration: original.configuration)
        #expect(submissions == 0)
        #expect(flow.proposal?.originalID == original.sessionID)
        #expect(flow.proposal?.target.sessionID == HarnessSessionID("ses-root"))
        #expect(flow.proposal?.target.launch == original.launch)
        flow.cancelProposal()
        #expect(flow.proposal == nil)
        #expect(submissions == 0)
    }

    @Test func confirmationRechecksRootAndPreservesChosenContext() async throws {
        var submitted: OpenCodeResumeContext?
        let flow = RecoveryFormModel(resolve: { target, _ in
            var root = target; root.sessionID = HarnessSessionID("ses-root"); return root
        }, recover: { target, configuration, new in
            #expect(!new); #expect(target?.configuration == configuration); submitted = target
        })
        let original = target()
        await flow.restore(target: original, configuration: original.configuration)
        #expect(submitted == nil)
        await flow.confirmProposal()
        #expect(submitted?.sessionID == HarnessSessionID("ses-root"))
        #expect(submitted?.launch == original.launch)
        #expect(submitted?.configuration == original.configuration)
        #expect(flow.proposal == nil)
        #expect(!flow.busy)
    }

    @Test func directoryChangingProposalRequiresConfirmationAndSubmitsTheProposedDirectory() async {
        var submitted: OpenCodeResumeContext?
        let original = target("ses-root")
        let proposedDirectory = "/synthetic/worktree"
        let flow = RecoveryFormModel(propose: { target, _ in
            var resolved = target
            resolved.launch.workingDirectory = proposedDirectory
            return OpenCodeRecoveryProposal(original: target, resolved: resolved,
                requiresRuntimeConfirmation: false)
        }, recover: { target, _, _ in submitted = target })
        await flow.restore(target: original, configuration: nil)
        #expect(submitted == nil)
        #expect(flow.proposal?.originalID == original.sessionID)
        #expect(flow.proposal?.enteredDirectory == original.launch.workingDirectory)
        #expect(flow.proposal?.target.launch.workingDirectory == proposedDirectory)
        flow.cancelProposal()
        #expect(flow.proposal == nil)
        #expect(submitted == nil)
        await flow.restore(target: original, configuration: nil)
        await flow.confirmProposal()
        #expect(submitted?.launch.workingDirectory == proposedDirectory)
        #expect(flow.proposal == nil)
    }

    @Test func ancestryChangingAfterProposalRequiresAnotherConfirmation() async {
        var submitted = false
        let flow = RecoveryFormModel(resolve: { target, _ in
            var root = target
            root.sessionID = HarnessSessionID(target.sessionID.rawValue == "ses-child" ? "ses-root" : "ses-new-root")
            return root
        }, recover: { _, _, _ in submitted = true })
        await flow.restore(target: target(), configuration: nil)
        await flow.confirmProposal()
        #expect(!submitted)
        #expect(flow.proposal?.target.sessionID == HarnessSessionID("ses-new-root"))
    }

    @Test func missingParentAtConfirmationDoesNotSubmit() async {
        var submitted = false
        let flow = RecoveryFormModel(resolve: { target, _ in
            guard target.sessionID.rawValue == "ses-child" else {
                throw TerminalHostError.launchFailed(OpenCodeRecoveryIssue.conversationMissing.rawValue)
            }
            var root = target; root.sessionID = HarnessSessionID("ses-root"); return root
        }, recover: { _, _, _ in submitted = true })
        await flow.restore(target: target(), configuration: nil)
        await flow.confirmProposal()
        #expect(!submitted)
        #expect(flow.proposal == nil)
        #expect(flow.problem == Strings.openCodeRecoveryIssue(.conversationMissing))
    }

    @Test func verifiedRootSubmitsOnceWithoutParentPrompt() async {
        var submissions = 0
        let flow = RecoveryFormModel(resolve: { target, _ in target }, recover: { _, _, _ in submissions += 1 })
        await flow.restore(target: target("ses-root"), configuration: nil)
        #expect(submissions == 1)
        #expect(flow.proposal == nil)
    }

    @Test func newConversationAndShellBypassHistoryResolution() async {
        var newFlags: [Bool] = []
        let flow = RecoveryFormModel(resolve: { _, _ in
            Issue.record("New/shell recovery must not query OpenCode history")
            throw CancellationError()
        }, recover: { _, _, new in newFlags.append(new) })
        await flow.restore(target: target(), configuration: nil, newConversation: true)
        await flow.restore(target: nil, configuration: nil)
        #expect(newFlags == [true, false])
    }

    @Test(arguments: OpenCodeRecoveryIssue.allCases)
    func typedAndOldHostErrorsUseTheSameLocalizedResolver(issue: OpenCodeRecoveryIssue) {
        #expect(RecoveryFormModel.message(for: TerminalHostError.launchFailed(issue.rawValue)) == Strings.openCodeRecoveryIssue(issue))
    }

    @Test func unknownHostFailureDoesNotExposeAnUntranslatedError() {
        #expect(RecoveryFormModel.message(for: TerminalHostError.launchFailed("unknown internal error")) == Strings.recoveryFailed)
        #expect(RecoveryFormModel.message(for: TerminalHostError.openCodeConfigurationUnavailable) == Strings.configurationUnavailable)
    }

    @Test func olderHostFailurePreservesLocalizedUpdateGuidance() async {
        let hello = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(), discoveryRevision: 0)
        let flow = RecoveryFormModel(recover: { _, _, _ in
            try hello.validateDiscovery(.recover(TerminalSessionID(), nil, nil, false))
        })
        await flow.restore(target: nil, configuration: nil)
        #expect(flow.problem == Strings.recoveryRequiresHostUpdate)
        #expect(flow.problem != Strings.recoveryFailed)
        #expect(!flow.busy)
    }

    @Test func cancellationAfterResolutionCannotStartATerminal() async {
        var submitted = false
        let flow = RecoveryFormModel(resolve: { target, _ in
            // Even a resolver returning normally after cancellation cannot authorize launch.
            try? await Task.sleep(for: .seconds(1))
            return target
        }, recover: { _, _, _ in submitted = true })
        let target = target("ses-root")
        let task = Task { await flow.restore(target: target, configuration: nil) }
        await Task.yield()
        task.cancel()
        await task.value
        #expect(!submitted)
        #expect(flow.proposal == nil)
        #expect(!flow.busy)
    }
}
#endif
