import Foundation
import Testing
@testable import MuxHavenCore

struct LaunchRequestTests {
    private let everything: Set<HarnessKind> = [.shell, .claudeCode, .codexCLI, .opencode]

    @Test func legacyLaunchDefaultsToCurrentDirectoryAndLocationsPassWithoutFilesystemClaims() throws {
        let legacy = try LaunchRequest(harness: .shell, directory: "/tmp").validated(available: everything, firstPromptSupported: false)
        #expect(legacy.location == .currentDirectory)
        let request = WorktreeCreation(sourceDirectory: "/repo", destination: "/repo-new", newBranch: "feature", baseCommit: "HEAD")
        for location in [LaunchLocation.existingWorktree(path: "/missing"), .newWorktree(request)] {
            let result = try LaunchRequest(harness: .opencode, directory: "/repo", firstPrompt: "must not send", location: location).validated(available: everything, firstPromptSupported: false)
            #expect(result.location == location)
            #expect(result.startup?.firstPrompt == nil)
        }
    }

    @Test func emptyDirectoryRejected() {
        let request = LaunchRequest(harness: .shell, directory: "   ")
        #expect(throws: LaunchProblem.noDirectory) {
            try request.validated(available: everything, firstPromptSupported: true)
        }
    }

    @Test func relativeDirectoryRejected() {
        let request = LaunchRequest(harness: .shell, directory: "projects/app")
        #expect(throws: LaunchProblem.relativeDirectory) {
            try request.validated(available: everything, firstPromptSupported: true)
        }
    }

    @Test func missingHarnessCannotBeChosen() {
        let request = LaunchRequest(harness: .claudeCode, directory: "/tmp")
        #expect(throws: LaunchProblem.harnessNotFound) {
            try request.validated(available: [.shell], firstPromptSupported: true)
        }
    }

    @Test func shellNeverCarriesStartupOrPrompt() throws {
        let launch = try LaunchRequest(harness: .shell, directory: " /tmp/app ", firstPrompt: "hello")
            .validated(available: everything, firstPromptSupported: true)
        #expect(launch.directory == "/tmp/app")
        #expect(launch.startup == nil)
    }

    @Test func promptDroppedWhenUnsupported() throws {
        let launch = try LaunchRequest(harness: .claudeCode, directory: "/tmp", firstPrompt: "fix the tests")
            .validated(available: everything, firstPromptSupported: false)
        #expect(launch.startup == HarnessStartup(harness: .claudeCode, firstPrompt: nil))
    }

    @Test func promptTrimmedWhenSupported() throws {
        let workspace = UUID()
        let launch = try LaunchRequest(harness: .opencode, directory: "/tmp", firstPrompt: "  fix it \n",
                                       workspace: workspace)
            .validated(available: everything, firstPromptSupported: true)
        #expect(launch.startup == HarnessStartup(harness: .opencode, firstPrompt: "fix it"))
        #expect(launch.workspace == workspace)
        let blank = try LaunchRequest(harness: .opencode, directory: "/tmp", firstPrompt: "   ")
            .validated(available: everything, firstPromptSupported: true)
        #expect(blank.startup == HarnessStartup(harness: .opencode, firstPrompt: nil))
    }
}
