import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct OpenCodeResumeArgumentsTests {
    @Test func exactSessionIsOneArgument() throws {
        let result = try HarnessStartupArguments(HarnessStartup(harness: .opencode, resumeSessionID: HarnessSessionID("ses_fixture")))
        #expect(result.argv == ["opencode", "-s", "ses_fixture"])
    }
    @Test func ambiguousOrOtherHarnessResumeIsRejected() {
        for value in ["", "--auto", "ses bad", "ses_\n", "ses_$(touch x)"] {
            #expect(throws: (any Error).self) { try HarnessStartupArguments(HarnessStartup(harness: .opencode, resumeSessionID: HarnessSessionID(value))) }
        }
        #expect(throws: (any Error).self) { try HarnessStartupArguments(HarnessStartup(harness: .codexCLI, resumeSessionID: HarnessSessionID("ses_fixture"))) }
        #expect(throws: (any Error).self) { try HarnessStartupArguments(HarnessStartup(harness: .opencode, firstPrompt: "again", resumeSessionID: HarnessSessionID("ses_fixture"))) }
    }
}
