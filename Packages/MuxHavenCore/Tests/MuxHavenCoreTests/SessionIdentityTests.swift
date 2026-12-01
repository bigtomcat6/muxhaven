import Foundation
import Testing
@testable import MuxHavenCore

@Suite("Terminal and harness session identity")
struct SessionIdentityTests {
    @Test("Different terminal tabs can show the same harness session")
    func distinctTerminalIdentity() {
        let sharedHarnessSession = HarnessSessionID("ses_shared")
        let one = TerminalSession(
            title: "First tab", workingDirectory: "/tmp/project",
            harness: .opencode, harnessSessionID: sharedHarnessSession
        )
        let two = TerminalSession(
            title: "Second tab", workingDirectory: "/tmp/project",
            harness: .opencode, harnessSessionID: sharedHarnessSession
        )
        #expect(one.id != two.id)
        #expect(one.harnessSessionID == two.harnessSessionID)
        #expect(one.activity == nil)
    }

    @Test("A terminal session round-trips through Codable")
    func codableRoundTrip() throws {
        let original = TerminalSession(
            title: "Shell", workingDirectory: "/tmp",
            harness: .shell, process: .exited(code: 3)
        )
        let decoded = try JSONDecoder().decode(
            TerminalSession.self, from: JSONEncoder().encode(original)
        )
        #expect(decoded == original)
    }
}
