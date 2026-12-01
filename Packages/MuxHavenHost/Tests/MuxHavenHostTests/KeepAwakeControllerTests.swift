import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.serialized)
struct KeepAwakeControllerTests {
    /// The only replaced external boundary: the process-wide IOKit power assertion.
    private final class AssertionSpy: IdleSleepAsserting, @unchecked Sendable {
        private let lock = NSLock()
        private var acquireCount = 0
        private var releaseCount = 0
        private var reasons: [String] = []

        var acquisitions: Int { lock.withLock { acquireCount } }
        var releases: Int { lock.withLock { releaseCount } }
        var acquiredReasons: [String] { lock.withLock { reasons } }

        func acquire(reason: String) -> Bool {
            lock.withLock {
                acquireCount += 1
                reasons.append(reason)
                return true
            }
        }

        func release() {
            lock.withLock { releaseCount += 1 }
        }
    }

    /// The Host state a coalesced stream may not have delivered yet.
    private final class SessionsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [TerminalSession]

        init(_ sessions: [TerminalSession]) { stored = sessions }

        var sessions: [TerminalSession] {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// Holds a grace-expiry snapshot open so shutdown can race it deterministically.
    private final class SnapshotGate: @unchecked Sendable {
        private let lock = NSLock()
        private let result = AsyncStream<[TerminalSession]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private var requested = false

        var didRequest: Bool { lock.withLock { requested } }

        func snapshot() async -> [TerminalSession] {
            lock.withLock { requested = true }
            var iterator = result.stream.makeAsyncIterator()
            return await iterator.next() ?? []
        }

        func resume(returning sessions: [TerminalSession]) {
            result.continuation.yield(sessions)
            result.continuation.finish()
        }
    }

    private final class PreferenceFixture {
        let root: URL
        let store: PreferencesStore

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("keep-awake-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            store = PreferencesStore(directory: root)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func save(_ preventIdleSleep: Bool) throws {
            var preferences = Preferences()
            preferences.preventIdleSleep = preventIdleSleep
            try store.save(preferences)
        }

        /// A readable file that cannot be validated, as a corrupt or malformed write would be.
        func corruptFile() throws {
            let file = root.appendingPathComponent("preferences.json")
            try Data("not-json".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    private func session(_ agent: AgentStatus, monitoring: MonitoringState = .pushOnly,
                         ended: Bool = false, process: TerminalProcessState = .running) -> TerminalSession {
        TerminalSession(
            title: "keep-awake-\(agent.rawValue)",
            workingDirectory: "/tmp",
            harness: .claudeCode,
            activity: HarnessActivity(harness: .claudeCode, capabilities: [.started],
                                      status: TerminalStatus(agent: agent, monitoring: monitoring),
                                      ended: ended),
            process: process)
    }

    private func waitUntil(timeout: Duration = .seconds(2),
                           _ condition: @escaping () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    @Test func missingPreferenceKeepsDefaultOnAndStartsAssertion() throws {
        let fixture = try PreferenceFixture()
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy, preferences: fixture.store, sessions: { [] },
                                             reason: "synthetic-test")
        defer { controller.shutdown() }

        controller.update(sessions: [session(.working)], at: ContinuousClock.now)
        #expect(spy.acquisitions == 1)
        #expect(spy.acquiredReasons == ["synthetic-test"])
        #expect(spy.releases == 0)
    }

    @Test func nonWorkingActivityDoesNotAcquireAndWorkingActivityDoes() throws {
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { [] }, reason: "synthetic-test")
        defer { controller.shutdown() }
        let now = ContinuousClock.now
        let inactive = [
            session(.idle),
            session(.waitingForInput),
            session(.completed),
            session(.failed),
            session(.cancelled),
            session(.disconnected),
            session(.working, monitoring: .lost),
            session(.retrying, ended: true),
            session(.working, ended: true),
            session(.working, process: .exited(code: 0)),
        ]
        controller.update(sessions: inactive, at: now)
        #expect(spy.acquisitions == 0)

        controller.update(sessions: [session(.working)], at: now)
        #expect(spy.acquisitions == 1)
        #expect(spy.releases == 0)
    }

    @Test func retryingAgentKeepsTheSameAssertion() throws {
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { [] }, reason: "synthetic-test")
        defer { controller.shutdown() }
        let now = ContinuousClock.now
        controller.update(sessions: [session(.working)], at: now)
        controller.update(sessions: [session(.retrying)], at: now + .seconds(5))
        #expect(spy.acquisitions == 1)
        #expect(spy.releases == 0)
    }

    @Test func releasesOnlyAfterSixtySecondsWithoutWork() async throws {
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { [] }, reason: "synthetic-test")
        defer { controller.shutdown() }
        let start = ContinuousClock.now

        controller.update(sessions: [session(.working)], at: start)
        #expect(spy.acquisitions == 1)

        controller.update(sessions: [session(.completed)], at: start)
        await controller.tick(at: start + .milliseconds(59_999))
        #expect(spy.releases == 0)
        await controller.tick(at: start + .seconds(60))
        #expect(spy.releases == 1)
        #expect(spy.acquisitions == 1)
    }

    @Test func workResumingWithinGraceKeepsTheSameAssertion() async throws {
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { [] }, reason: "synthetic-test")
        defer { controller.shutdown() }
        let start = ContinuousClock.now

        controller.update(sessions: [session(.working)], at: start)
        controller.update(sessions: [session(.waitingForInput)], at: start)
        controller.update(sessions: [session(.working)], at: start + .seconds(30))
        #expect(spy.releases == 0)
        #expect(spy.acquisitions == 1)

        controller.update(sessions: [session(.waitingForInput)], at: start + .seconds(30))
        await controller.tick(at: start + .seconds(89))
        #expect(spy.releases == 0)
        await controller.tick(at: start + .seconds(90))
        #expect(spy.releases == 1)
        #expect(spy.acquisitions == 1)
    }

    @Test func freshHostStateAtGraceKeepsAssertionForResumedWork() async throws {
        let spy = AssertionSpy()
        let host = SessionsBox([])
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { host.sessions }, reason: "synthetic-test")
        defer { controller.shutdown() }
        let start = ContinuousClock.now

        controller.update(sessions: [session(.working)], at: start)
        controller.update(sessions: [session(.completed)], at: start)
        // The coalesced stream has not delivered this resumed work yet.
        host.sessions = [session(.working)]

        controller.update(sessions: [session(.idle)], at: start + .seconds(60))
        #expect(spy.releases == 0, "an idle stream update must not bypass the owner check")
        await controller.tick(at: start + .seconds(60))
        #expect(spy.releases == 0, "fresh Host state must keep the existing assertion")
        #expect(spy.acquisitions == 1)

        host.sessions = [session(.completed)]
        controller.update(sessions: host.sessions, at: start + .seconds(60))
        await controller.tick(at: start + .seconds(120))
        #expect(spy.releases == 1)
        #expect(spy.acquisitions == 1)
    }

    @Test func newerIdleCatalogueSupersedesInFlightWorkingSnapshot() async throws {
        let spy = AssertionSpy()
        let gate = SnapshotGate()
        let staleWorking = [session(.working)]
        let latestIdle = [session(.idle)]
        let controller = KeepAwakeController(assertions: spy, sessions: {
            if gate.didRequest { return latestIdle }
            return await gate.snapshot()
        }, reason: "synthetic-test")
        defer {
            controller.shutdown()
            gate.resume(returning: [])
        }
        let start = ContinuousClock.now
        controller.update(sessions: staleWorking, at: start)
        controller.update(sessions: [session(.completed)], at: start)

        let ticking = Task { await controller.tick(at: start + .seconds(60)) }
        try #require(await waitUntil { gate.didRequest })
        controller.update(sessions: latestIdle, at: start + .seconds(60))
        gate.resume(returning: staleWorking)
        await ticking.value
        #expect(spy.releases == 0, "discarding the stale result must leave expiry to a fresh check")

        await controller.tick(at: start + .seconds(61))
        #expect(spy.releases == 1, "the next idle poll must release without starting a new grace period")
        #expect(spy.acquisitions == 1)
    }

    @Test func sharedSettingOffReleasesImmediatelyAndOnReacquiresWhileWorking() async throws {
        let fixture = try PreferenceFixture()
        try fixture.save(true)
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy, preferences: fixture.store, sessions: { [] },
                                             reason: "synthetic-test")
        defer { controller.shutdown() }
        let now = ContinuousClock.now

        controller.update(sessions: [session(.working)], at: now)
        #expect(spy.acquisitions == 1)

        try fixture.save(false)
        await controller.tick(at: now + .seconds(1))
        #expect(spy.releases == 1, "disabling the shared setting must not wait for the grace deadline")
        #expect(spy.acquisitions == 1)

        try fixture.save(true)
        await controller.tick(at: now + .seconds(2))
        #expect(spy.acquisitions == 2)
        #expect(spy.releases == 1)
    }

    @Test func failedPreferenceReadKeepsLastKnownOff() throws {
        let fixture = try PreferenceFixture()
        try fixture.save(false)
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy, preferences: fixture.store, sessions: { [] },
                                             reason: "synthetic-test")
        defer { controller.shutdown() }
        let start = ContinuousClock.now

        controller.update(sessions: [session(.working)], at: start)
        #expect(spy.acquisitions == 0)

        try fixture.corruptFile()
        controller.update(sessions: [session(.working)], at: start + .seconds(1))
        #expect(spy.acquisitions == 0, "a failed read must keep the last known Off value")

        controller.update(sessions: [session(.working)], at: start + .seconds(2))
        #expect(spy.acquisitions == 0, "repeated failed reads must not turn the setting on")

        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("preferences.json"))
        controller.update(sessions: [session(.working)], at: start + .seconds(3))
        #expect(spy.acquisitions == 1)
    }

    @Test func disablingWhileGraceSnapshotIsPendingDoesNotWaitForOwner() async throws {
        let fixture = try PreferenceFixture()
        let spy = AssertionSpy()
        let gate = SnapshotGate()
        let controller = KeepAwakeController(assertions: spy, preferences: fixture.store,
                                             sessions: { await gate.snapshot() }, reason: "synthetic-test")
        defer {
            controller.shutdown()
            gate.resume(returning: [])
        }
        let start = ContinuousClock.now
        controller.update(sessions: [session(.working)], at: start)
        controller.update(sessions: [session(.completed)], at: start)
        let ticking = Task { await controller.tick(at: start + .seconds(60)) }
        #expect(await waitUntil { gate.didRequest })

        try fixture.save(false)
        await controller.tick(at: start + .seconds(61))
        #expect(spy.releases == 1, "Off must not wait for the in-flight owner snapshot")
        gate.resume(returning: [session(.working)])
        await ticking.value
        #expect(spy.acquisitions == 1)
    }

    @Test func hostShutdownReleasesTheAssertion() throws {
        let spy = AssertionSpy()
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { [] }, reason: "synthetic-test")
        controller.update(sessions: [session(.working)], at: ContinuousClock.now)
        #expect(spy.acquisitions == 1)

        controller.shutdown()
        #expect(spy.releases == 1)
        controller.shutdown()
        #expect(spy.releases == 1)
    }

    @Test func hostSessionStreamEndReleasesTheAssertion() async throws {
        let spy = AssertionSpy()
        let (stream, continuation) = AsyncStream<[TerminalSession]>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { [] }, reason: "synthetic-test")
        let running = Task { await controller.run(stream) }

        continuation.yield([session(.working)])
        #expect(await waitUntil { spy.acquisitions == 1 })

        continuation.finish()
        await running.value
        #expect(spy.releases == 1)
    }

    @Test func shutdownDuringGraceSnapshotReleasesOnceAndIgnoresResume() async throws {
        let spy = AssertionSpy()
        let gate = SnapshotGate()
        let controller = KeepAwakeController(assertions: spy,
                                             sessions: { await gate.snapshot() },
                                             reason: "synthetic-test")
        let start = ContinuousClock.now
        controller.update(sessions: [session(.working)], at: start)
        controller.update(sessions: [session(.completed)], at: start)

        let ticking = Task { await controller.tick(at: start + .seconds(60)) }
        #expect(await waitUntil { gate.didRequest })

        controller.shutdown()
        #expect(spy.releases == 1)
        gate.resume(returning: [session(.working)])
        await ticking.value

        #expect(spy.acquisitions == 1)
        #expect(spy.releases == 1)
    }
}
