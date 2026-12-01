import Foundation
import Testing
@testable import MuxHavenCore

struct HarnessActivityTests {
    @Test func activityRoundTrips() throws {
        let status = TerminalStatus(
            agent: .waitingForInput,
            monitoring: .pushOnly,
            boundSession: HarnessSessionID("ses-fixture-1"),
            isStale: true,
            attention: "Wants to run: npm test",
            since: Date(timeIntervalSince1970: 1_800_000_000),
            lastTurnDuration: .seconds(12)
        )
        let activity = HarnessActivity(
            harness: .claudeCode,
            capabilities: [.started, .inputRequested, .succeeded, .sessionBinding],
            status: status,
            ended: false
        )
        let original = TerminalSession(
            title: "claude", workingDirectory: "/tmp/project", harness: .shell,
            harnessSessionID: HarnessSessionID("ses-fixture-1"), activity: activity, process: .running,
            createdAt: Date(timeIntervalSince1970: 1_799_999_000)
        )
        let decoded = try JSONDecoder().decode(TerminalSession.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
        #expect(decoded.activity?.status.lastTurnDuration == .seconds(12))
        #expect(decoded.activity?.capabilities.contains(.inputRequested) == true)
    }

    @Test func sessionWithoutActivityDecodes() throws {
        let original = TerminalSession(title: "zsh", workingDirectory: "/tmp", harness: .shell)
        let decoded = try JSONDecoder().decode(TerminalSession.self, from: JSONEncoder().encode(original))
        #expect(decoded.activity == nil)
        #expect(decoded == original)
    }

    @Test func startupRoundTrips() throws {
        let startup = HarnessStartup(harness: .opencode, firstPrompt: "fix the failing test")
        let decoded = try JSONDecoder().decode(HarnessStartup.self, from: JSONEncoder().encode(startup))
        #expect(decoded == startup)
    }
}
