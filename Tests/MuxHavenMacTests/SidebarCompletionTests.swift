#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

@MainActor struct SidebarCompletionTests {
    private let finishedAt = Date(timeIntervalSince1970: 1_000)

    @Test func sidebarCompletionDismissesAfterSelection() throws {
        _ = NSApplication.shared
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let result = AgentTurnResult(status: .completed, session: nil, outcome: "synthetic-outcome",
                                     finishedAt: finishedAt, duration: nil)
        let activity = HarnessActivity(
            harness: .claudeCode, capabilities: [.started, .succeeded],
            status: TerminalStatus(agent: .completed, monitoring: .live, since: finishedAt,
                                   lastTurnResult: result))
        let session = TerminalSession(title: "Completed", workingDirectory: "/tmp/synthetic", harness: .claudeCode,
                                      activity: activity, process: .running)
        model.apply([session])

        let unread = model.store.entries[session.id]?.read
        let before = try #require(unread.flatMap { StatusIndicatorSpec.sidebar(session, read: $0) })
        #expect(before.kind == .completed)
        #expect(before.tint == .green)

        model.windowIsKey = true
        model.open(session.id)

        let shown = try #require(model.session(session.id))
        let read = try #require(model.store.entries[session.id]?.read)
        #expect(StatusIndicatorSpec.sidebar(shown, read: read) == nil)
        // The row keeps its prior turn result; only the badge stops occupying the sidebar.
        #expect(shown.activity?.status.lastTurnResult == result)

        model.goHome()
        let later = finishedAt.addingTimeInterval(120)
        var next = shown
        next.activity?.status.since = later
        next.activity?.status.lastTurnResult = AgentTurnResult(
            status: .completed, session: nil, outcome: "synthetic-next-outcome",
            finishedAt: later, duration: nil)
        model.apply([next])

        let refreshed = try #require(model.session(next.id))
        let nextRead = try #require(model.store.entries[next.id]?.read)
        let nextIndicator = try #require(StatusIndicatorSpec.sidebar(refreshed, read: nextRead))
        #expect(nextIndicator.kind == .completed)
        #expect(nextIndicator.tint == .green)
    }
}
#endif
