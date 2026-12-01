#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct OpenCodeServiceCleanupTests {
    private func reserve(_ registry: OpenCodeServiceRegistry, _ snapshot: OpenCodeServiceSnapshot, _ host: UUID) async throws -> OpenCodeServiceTicket {
        let request = OpenCodeServiceAcquire(hostGeneration: host, launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID()), authorization: UUID(),
            executablePath: snapshot.runtime.executable.path, reportedVersion: "2.2.0", workingDirectory: snapshot.workingDirectory, environment: snapshot.serverEnvironment)
        let t = try await registry.reserve(requestID: UUID(), acquire: request, snapshot: snapshot, at: .now)
        _ = try await registry.bind(t, process: .init(pid: 123, startedSeconds: 1, startedMicroseconds: 1)); return t
    }
    private func publish(_ t: OpenCodeServiceTicket, root: String, to registry: OpenCodeServiceRegistry) async {
        var r = OpenCodeBridgeSnapshot(bridgeID: t.launch.bridgeID, sequence: 1, selectionGeneration: 1, selectedSessionID: root, rootSessionID: root,
            activity: .working, complete: true, sessions: [.init(id: root)], activeSessionIDs: [root], sdk: "v2", revision: 3)
        r.providerVersion = "2.2.0"
        r.nativeTabs = .init(layoutGeneration: 1, enabled: true, route: .session(.init(root)),
            tabs: [.init(sessionID: .init(root), title: "fixture", active: true, busy: true, attention: false)],
            canCreate: true, canReopen: false, complete: true)
        r.tabAttention = .init(scopeGeneration: 1, rootSessionIDs: [root], sessions: [.init(id: root)], requests: [], complete: true)
        await registry.observe(ticket: t, report: r, at: .now)
    }
    private func run(_ body: (OpenCodeServiceRegistry, UUID) async throws -> Void) async throws {
        let registry = OpenCodeServiceRegistry(hostGeneration: UUID())
        do { try await body(registry, registry.hostGeneration) } catch { await registry.shutdown(); throw error }
        await registry.shutdown()
    }
    @Test func exclusiveWorkIsInterruptedOnceAndAnotherClientSurvives() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot()
        try await run { registry, host in
            let a = try await reserve(registry, snapshot, host), b = try await reserve(registry, snapshot, host)
            await publish(a, root: "first", to: registry); await publish(b, root: "second", to: registry)
            async let one: Void = registry.end([a]); async let duplicate: Void = registry.end([a])
            _ = try await (one, duplicate)
            #expect(try f.events().filter { $0 == "interrupt:/api/session/first/interrupt" }.count == 1)
            #expect(try !f.events().contains("eof"))
            try await registry.end([b]); #expect(try f.events().contains("eof"))
        }
    }
    @Test func sharedConversationIsNotInterrupted() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot()
        try await run { registry, host in
            let a = try await reserve(registry, snapshot, host), b = try await reserve(registry, snapshot, host)
            await publish(a, root: "shared", to: registry); await publish(b, root: "shared", to: registry)
            try await registry.end([a])
            #expect(try !f.events().contains(where: { $0.hasPrefix("interrupt:") }))
            try await registry.end([b])
        }
    }
    @Test func unknownOwnershipReportsFailureAndDoesNotGuess() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot()
        try await run { registry, host in
            let a = try await reserve(registry, snapshot, host), b = try await reserve(registry, snapshot, host)
            await publish(a, root: "first", to: registry)
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) { try await registry.end([a]) }
            #expect(try !f.events().contains(where: { $0.hasPrefix("interrupt:") }))
            #expect(try !f.events().contains("eof"))
            try await registry.end([b]); #expect(try f.events().contains("eof"))
        }
    }
    @Test func endAllClosesOnlyOwnedGroup() async throws {
        let f = try OpenCodeServiceFixture.make(), other = try OpenCodeServiceFixture.make()
        let snapshot = try f.snapshot(), different = try other.snapshot()
        try await run { registry, host in
            let a = try await reserve(registry, snapshot, host), b = try await reserve(registry, snapshot, host)
            let c = try await reserve(registry, different, host)
            try await registry.end([a,b])
            #expect(try f.events().contains("eof")); #expect(try !other.events().contains("eof"))
            try await registry.end([c]); #expect(try other.events().contains("eof"))
        }
    }
    @Test func independentSlowGroupsEndConcurrentlyWithinRPCBudget() async throws {
        let first = try OpenCodeServiceFixture.make(mode: "ignore-eof"), second = try OpenCodeServiceFixture.make(mode: "ignore-eof")
        try await run { registry, host in
            let a = try await reserve(registry, first.snapshot(), host), b = try await reserve(registry, second.snapshot(), host)
            let started = ContinuousClock.now
            try await registry.end([a,b])
            #expect(started.duration(to: .now) < .seconds(7))
            #expect(try first.events().contains("eof") && second.events().contains("eof"))
        }
    }
    @Test func overlappingEndCallersBothReceiveCleanupFailure() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "slow-interrupt-failure"), snapshot = try fixture.snapshot()
        try await run { registry, host in
            let a = try await reserve(registry, snapshot, host), b = try await reserve(registry, snapshot, host)
            await publish(a, root: "first", to: registry); await publish(b, root: "second", to: registry)
            let first = Task { try await registry.end([a]) }
            let deadline = ContinuousClock.now + .seconds(3)
            while try !fixture.events().contains(where: { $0.hasPrefix("interrupt:") }), .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(fixture.events().contains(where: { $0.hasPrefix("interrupt:") }))
            let second = Task { try await registry.end([a]) }
            for result in [await first.result, await second.result] {
                if case .failure(let error) = result { #expect(error as? OpenCodeServiceError == .cleanupUnconfirmed) }
                else { Issue.record("An overlapping End lost its cleanup failure") }
            }
            #expect(try fixture.events().filter { $0.hasPrefix("interrupt:") }.count == 1)
            #expect(try !fixture.events().contains("eof"))
            try await registry.end([b])
        }
    }
    @Test func failedCleanupRemainsUnconfirmedAfterItsLeaseDisappears() async throws {
        let fixture = try OpenCodeServiceFixture.make(mode: "slow-interrupt-failure"), snapshot = try fixture.snapshot()
        try await run { registry, host in
            let a = try await reserve(registry, snapshot, host), b = try await reserve(registry, snapshot, host)
            await publish(a, root: "first", to: registry); await publish(b, root: "second", to: registry)
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) { try await registry.end([a]) }
            // The failed cleanup released its TUI lease. Repeating the same end
            // must not turn an unconfirmed server cleanup into a receipt.
            await #expect(throws: OpenCodeServiceError.cleanupUnconfirmed) { try await registry.end([a]) }
            #expect(await registry.hasUnconfirmedCleanup())
            #expect(await registry.hasPendingCleanup())
            #expect(try !fixture.events().contains(where: { $0.hasPrefix("interrupt:") && $0.hasSuffix("/second") }))
            try await registry.end([b])
        }
    }

    @Test func interruptIDIsOneEncodedPathComponent() async throws {
        let trace = TestStageTrace("OpenCodeServiceCleanupTests.interruptIDIsOneEncodedPathComponent")
        trace.mark("fixture:make:begin")
        let f = try OpenCodeServiceFixture.make()
        trace.mark("fixture:make:completed")
        trace.mark("service:start:begin")
        let p: OpenCodeServiceProcess
        do {
            p = try await OpenCodeServiceProcess.start(snapshot: f.snapshot(), until: .now + .seconds(5))
            trace.mark("service:start:completed")
        } catch {
            trace.failure("service:start", error, observations: f.observedStages())
            throw error
        }
        do {
            trace.mark("interrupt:begin")
            let interrupted = try await p.interrupt(HarnessSessionID("unsafe/root"), until: .now + .seconds(2))
            trace.mark("interrupt:completed", "result=\(interrupted)")
            #expect(interrupted)
        } catch {
            trace.failure("interrupt", error, observations: f.observedStages())
            try await p.stop()
            throw error
        }
        trace.mark("service:stop:begin")
        try await p.stop()
        trace.mark("service:stop:completed")
        #expect(try f.events().contains("interrupt:/api/session/unsafe%2Froot/interrupt"))
        trace.mark("test:completed")
    }
}
#endif
