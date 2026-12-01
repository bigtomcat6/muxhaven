import Foundation
import Testing
@testable import MuxHavenCore

extension NeedsYouTests {
    @Test func nativeRequestsOutliveReadTypingAndSelectedActivity() {
        let bridge = UUID(), first = Date(timeIntervalSince1970: 100)
        var state = OpenCodeAttentionState(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true, targets: [
            .init(key: .init(bridgeID: bridge, kind: .permission, requestID: "p", sessionID: .init("ses-b")), rootSessionID: .init("ses-b"), firstObservedAt: first, admissionOrder: 1),
            .init(key: .init(bridgeID: bridge, kind: .form, requestID: "f", sessionID: .init("ses-child")), rootSessionID: .init("ses-c"), firstObservedAt: first.addingTimeInterval(5), admissionOrder: 2)])
        let selected = HarnessActivity(harness: .opencode, capabilities: [.started], status: .init(agent: .working, monitoring: .live, isStale: true))
        var read = ReadState(); read.markRead(selected)
        #expect(NeedsYou.since(activity: selected, read: read, openCodeAttention: state) == first)
        state.complete = false; state.navigationAvailable = false
        #expect(NeedsYou.since(activity: selected, read: read, openCodeAttention: state) == first)
        state.targets.removeFirst()
        #expect(NeedsYou.since(activity: selected, read: read, openCodeAttention: state) == first.addingTimeInterval(5))
        state.targets.removeAll()
        #expect(NeedsYou.since(activity: selected, read: read, openCodeAttention: state) == nil)
    }
}
extension StatusPresentationTests {
    @Test func pendingPrecedenceDoesNotRewriteSelectedResultOrRecoveryIdentity() {
        let bridge = UUID(), first = Date(timeIntervalSince1970: 100)
        var session = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .running)
        session.activity = .init(harness: .opencode, capabilities: [.started], status: .init(agent: .working, monitoring: .live, boundSession: .init("ses-a")))
        let original = session.activity
        session.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true,
            targets: [.init(key: .init(bridgeID: bridge, kind: .permission, requestID: "p", sessionID: .init("ses-b")), rootSessionID: .init("ses-b"), firstObservedAt: first, admissionOrder: 1)])
        #expect(StatusLabel.label(for: session) == .waiting(since: first, stale: false))
        session.openCodeAttention?.complete = false; session.openCodeAttention?.navigationAvailable = false
        #expect(StatusLabel.label(for: session) == .waitingUnconfirmed(since: first))
        #expect(session.activity == original)
        session.openCodeAttention?.targets = []
        #expect(StatusLabel.label(for: session) == .working(since: nil))
    }
}
