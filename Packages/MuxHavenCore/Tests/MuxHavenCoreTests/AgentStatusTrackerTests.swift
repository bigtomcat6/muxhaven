import Testing
@testable import MuxHavenCore

@Suite("Agent status tracking")
struct AgentStatusTrackerTests {
    @Test("A never-started session is idle, not completed")
    func newSessionIsIdle() {
        #expect(AgentStatusTracker().status == .idle)
    }

    @Test("An execution becomes completed only after a success event")
    func completion() {
        var tracker = AgentStatusTracker()
        tracker.apply(.executionStarted)
        #expect(tracker.status == .working)
        tracker.apply(.executionSucceeded)
        #expect(tracker.status == .completed)
    }

    @Test("A completed session can start new work and fail")
    func restartThenFail() {
        var tracker = AgentStatusTracker()
        tracker.apply(.executionStarted)
        tracker.apply(.executionSucceeded)
        tracker.apply(.executionStarted)
        #expect(tracker.status == .working)
        tracker.apply(.executionFailed)
        #expect(tracker.status == .failed)
    }

    @Test("A permission request remains visible until the user responds")
    func inputRequired() {
        var tracker = AgentStatusTracker()
        tracker.apply(.executionStarted)
        tracker.apply(.inputRequested)
        #expect(tracker.status == .waitingForInput)
        tracker.apply(.inputProvided)
        #expect(tracker.status == .working)
    }

    @Test("Retries and cancellations are not misreported as success")
    func retriesAndCancellation() {
        var tracker = AgentStatusTracker()
        tracker.apply(.executionStarted)
        tracker.apply(.retryScheduled)
        #expect(tracker.status == .retrying)
        tracker.apply(.executionCancelled)
        #expect(tracker.status == .cancelled)
    }

    @Test("Network loss is not treated as a completed task")
    func connectionLossAndRecovery() {
        var tracker = AgentStatusTracker()
        tracker.apply(.executionStarted)
        tracker.apply(.connectionLost)
        #expect(tracker.status == .disconnected)
        tracker.apply(.resynchronized(.working))
        #expect(tracker.status == .working)
    }
}
