import Foundation
import Testing
@testable import MuxHavenCore

struct StatusPresentationTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func activity(_ harness: HarnessKind, _ capabilities: AdapterCapabilities, _ agent: AgentStatus,
                          stale: Bool = false, monitoring: MonitoringState = .pushOnly,
                          ended: Bool = false) -> HarnessActivity {
        HarnessActivity(harness: harness, capabilities: capabilities, status: TerminalStatus(
            agent: agent, monitoring: monitoring, isStale: stale, since: t0
        ), ended: ended)
    }

    private let claude: AdapterCapabilities = [.started, .inputRequested, .succeeded, .sessionBinding]
    private let codex: AdapterCapabilities = [.succeeded, .sessionBinding]

    @Test func noActivityIsNotMonitored() {
        #expect(StatusLabel.label(for: nil) == .notMonitored)
    }

    @Test func codexBeforeCompletionIsCompletionOnly() {
        #expect(StatusLabel.label(for: activity(.codexCLI, codex, .idle)) == .completionOnly)
        #expect(StatusLabel.label(for: activity(.codexCLI, codex, .completed)) == .completed(stale: false))
    }

    @Test func claudeWaitingStaysUntilTurnEnds() {
        #expect(StatusLabel.label(for: activity(.claudeCode, claude, .waitingForInput))
                == .waiting(since: t0, stale: false))
        #expect(StatusLabel.label(for: activity(.claudeCode, claude, .waitingForInput, stale: true))
                == .waiting(since: t0, stale: true))
        #expect(StatusLabel.label(for: activity(.claudeCode, claude, .idle)) == .idle)
    }

    @Test func endedKeepsOnlyAnOutcome() {
        #expect(StatusLabel.label(for: activity(.claudeCode, claude, .completed, ended: true))
                == .completed(stale: false))
        let all: AdapterCapabilities = [.started, .inputRequested, .succeeded, .failed, .cancelled, .liveMonitoring]
        #expect(StatusLabel.label(for: activity(.opencode, all, .failed, ended: true)) == .failed(stale: false))
        #expect(StatusLabel.label(for: activity(.opencode, all, .cancelled, ended: true)) == .cancelled(stale: false))
        // A turn interrupted by Esc never reports an outcome: it must not keep "Working" with a timer.
        #expect(StatusLabel.label(for: activity(.claudeCode, claude, .working, ended: true)) == .exited)
        #expect(StatusLabel.label(for: activity(.claudeCode, claude, .waitingForInput, ended: true)) == .exited)
        #expect(StatusLabel.label(for: activity(.claudeCode, claude, .idle, ended: true)) == .exited)
        #expect(StatusLabel.label(for: activity(.codexCLI, codex, .idle, ended: true)) == .exited)
        #expect(StatusLabel.label(for: activity(.opencode, all, .retrying, monitoring: .lost, ended: true)) == .exited)
    }

    @Test func lostMonitoringWins() {
        #expect(StatusLabel.label(for: activity(.opencode, [.started, .liveMonitoring], .working, monitoring: .lost))
                == .monitoringLost)
        #expect(StatusLabel.label(for: activity(.opencode, [.started, .liveMonitoring], .disconnected))
                == .monitoringLost)
    }

    @Test func incompleteEvidenceDiffersFromDisconnectedMonitoring() {
        var incomplete = activity(.opencode, [.started, .liveMonitoring], .disconnected, monitoring: .lost)
        var disconnected = incomplete
        disconnected.status.evidence = .init(source: .openCodeTUI, event: "snapshot", ignoredReason: .monitoringGap)
        for reason: StatusEvidence.Reason in [.snapshotIncomplete, .invalidSnapshot, .unsupportedSchema] {
            incomplete.status.evidence = .init(source: .openCodeTUI, event: "snapshot", ignoredReason: reason)
            #expect(StatusLabel.label(for: incomplete) != StatusLabel.label(for: disconnected))
        }
        #expect(StatusLabel.label(for: activity(.opencode, [.started], .disconnected, monitoring: .lost)) == .monitoringLost)
    }

    @Test func eachAgentStatusHasItsLabel() {
        let all: AdapterCapabilities = [.started, .inputRequested, .inputProvided, .succeeded, .failed, .cancelled, .retry]
        #expect(StatusLabel.label(for: activity(.opencode, all, .working)) == .working(since: t0))
        #expect(StatusLabel.label(for: activity(.opencode, all, .retrying)) == .retrying(since: t0))
        #expect(StatusLabel.label(for: activity(.opencode, all, .failed, stale: true)) == .failed(stale: true))
        #expect(StatusLabel.label(for: activity(.opencode, all, .cancelled)) == .cancelled(stale: false))
    }
}
