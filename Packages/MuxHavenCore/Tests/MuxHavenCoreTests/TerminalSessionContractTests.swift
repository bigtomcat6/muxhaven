import Foundation
import Testing
@testable import MuxHavenCore

@Suite("Terminal session record")
struct TerminalSessionContractTests {
    @Test func openCodeBackgroundTracksTheRunningHarnessAndShellReturn() {
        var session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        #expect(!session.usesOpenCodeBackground)
        session.activity = HarnessActivity(harness: .opencode, capabilities: [],
            status: TerminalStatus(agent: .idle, monitoring: .unavailable))
        #expect(session.usesOpenCodeBackground)
        session.activity?.ended = true
        #expect(!session.usesOpenCodeBackground)
        session.process = .exited(code: 0)
        #expect(session.usesOpenCodeBackground)
        session.recoveryHarness = .shell
        session.activity = nil
        session.harness = .opencode
        #expect(!session.usesOpenCodeBackground)
        session.recoveryHarness = .codexCLI
        #expect(!session.usesOpenCodeBackground)
    }

    @Test("A new record is starting, and its last activity equals its creation time")
    func defaults() {
        let created = Date(timeIntervalSince1970: 1_000)
        let session = TerminalSession(
            title: "Shell", workingDirectory: "/tmp", harness: .shell, createdAt: created
        )
        #expect(session.process == .starting)
        #expect(session.createdAt == created)
        #expect(session.lastActivityAt == created)
    }

    @Test("Process state and timestamps round-trip through Codable")
    func codableRoundTrip() throws {
        let original = TerminalSession(
            title: "Shell", workingDirectory: "/tmp", harness: .shell,
            process: .exited(code: 3),
            createdAt: Date(timeIntervalSince1970: 1_000),
            lastActivityAt: Date(timeIntervalSince1970: 1_060)
        )
        let decoded = try JSONDecoder().decode(
            TerminalSession.self, from: JSONEncoder().encode(original)
        )
        #expect(decoded == original)
    }

    @Test("Only starting, running and terminating count as live")
    func liveness() {
        #expect(TerminalProcessState.starting.isLive)
        #expect(TerminalProcessState.running.isLive)
        #expect(TerminalProcessState.terminating.isLive)
        #expect(!TerminalProcessState.exited(code: 0).isLive)
        #expect(!TerminalProcessState.failedToStart(reason: "x").isLive)
    }
}
