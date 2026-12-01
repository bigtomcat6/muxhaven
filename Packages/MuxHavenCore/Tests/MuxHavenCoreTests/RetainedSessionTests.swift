import Foundation
import Testing
@testable import MuxHavenCore

struct RetainedSessionTests {
    @Test func recordIdentityDoesNotReuseTerminalIdentityOnRecovery() throws {
        var terminal = TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .opencode)
        let id = SessionRecordID()
        terminal.recordID = id
        terminal.metadata = SessionMetadata(customName: "Saved name", pinned: true)
        terminal.openCodeResume = OpenCodeResumeContext(sessionID: HarnessSessionID("ses_fixture"),
            launch: OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp/home"),
            configuration: OpenCodeConfigurationReference(name: "Fixture", path: "/tmp/custom.json"))
        let decoded = try JSONDecoder().decode(TerminalSession.self, from: JSONEncoder().encode(terminal))
        #expect(decoded == terminal)
        var replacement = terminal
        replacement = TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .opencode,
            recordID: id, metadata: decoded.metadata, openCodeResume: decoded.openCodeResume)
        #expect(replacement.id != terminal.id)
        #expect(replacement.recordID == decoded.recordID)
        #expect(replacement.openCodeResume?.configuration?.path == "/tmp/custom.json")
    }

    @Test func legacyModelsDecodeWithoutRetentionFields() throws {
        let current = TerminalSession(title: "fixture", workingDirectory: "/tmp", harness: .shell)
        let old = try JSONEncoder().encode(current)
        #expect(try JSONDecoder().decode(TerminalSession.self, from: old).recordID == nil)
        let startup = try JSONDecoder().decode(HarnessStartup.self, from: Data(#"{"harness":"opencode"}"#.utf8))
        #expect(startup.resumeSessionID == nil)
        #expect(!TerminalProcessState.interrupted.isLive)
    }

    @Test func storedRecoveryContextContainsOnlyAllowedPathValues() throws {
        let context = OpenCodeLaunchContext(workingDirectory: "/tmp/project", home: "/tmp/home", dataHome: "/tmp/data")
        #expect(context.environment["HOME"] == "/tmp/home")
        #expect(context.environment["XDG_DATA_HOME"] == "/tmp/data")
        #expect(context.environment["TOKEN"] == nil)
        #expect(context.isValid)
        #expect(!OpenCodeLaunchContext(workingDirectory: "relative", home: "/tmp/home").isValid)
    }
}
