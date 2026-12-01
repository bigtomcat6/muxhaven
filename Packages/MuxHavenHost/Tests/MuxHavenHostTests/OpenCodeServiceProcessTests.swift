#if canImport(Darwin)
import Foundation
import Testing
import Darwin
import Dispatch
import MuxHavenCore
@testable import MuxHavenHost

/// A serial executor that can start holding resumptions at a test-controlled
/// point. Nothing is held until `hold()`; the test calls it only after the
/// fixture has spawned its child, so a starved detached task cannot consume the
/// product's startup budget before the measured window begins. Holding from the
/// first enqueue instead would assume the task's first admitted job is its
/// body, which the full suite's scheduling does not guarantee.
private final class HeldResumptionExecutor: TaskExecutor, @unchecked Sendable {
    private let queue = DispatchQueue(label: "MuxHaven.tests.held-resumption-executor")
    private let lock = NSLock()
    private var holding = false
    private var released = false
    private var held: [UnownedJob] = []

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let admit: Bool = lock.withLock {
            guard holding, !released else { return true }
            held.append(job)
            return false
        }
        if admit { queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) } }
    }

    /// From here on, every resumption is held until `release()`. Call after the
    /// fixture has spawned so the caller is suspended before it can observe or
    /// initiate readiness-dependent work.
    func hold() {
        lock.withLock { holding = true }
    }

    func release() {
        let pending: [UnownedJob] = lock.withLock {
            guard !released else { return [] }
            released = true
            holding = false
            let pending = held
            held.removeAll()
            return pending
        }
        for job in pending { queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) } }
    }
}

private final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() { lock.lock(); fired = true; lock.unlock() }
    var isFired: Bool { lock.withLock { fired } }
}

/// Polls on a dedicated user-initiated thread for a fixed monotonic window.
/// Awaiting the continuation does not make the poll itself depend on the
/// cooperative test task: if that task is descheduled, it can resume late with
/// the value the poll recorded inside the window instead of re-reading evidence
/// after the cutoff and reporting a false negative. A global-queue worker is
/// not sufficient either: under the full suite's load it can start after the
/// whole window and report a false negative for evidence the producer already
/// recorded.
private func boundedPoll<Value: Sendable>(
    until deadline: ContinuousClock.Instant,
    _ poll: @escaping @Sendable () -> Value?
) async -> Value? {
    await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
        let thread = Thread {
            while ContinuousClock.now < deadline {
                if let value = poll() {
                    continuation.resume(returning: value)
                    return
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            continuation.resume(returning: nil)
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}

private struct StageObservation: Sendable {
    let producerSeconds: Double
    let elapsed: Duration
}

/// The fixture writes `"<monotonic seconds> <stage>"` from the producer's own
/// `time.monotonic()` origin. This is evidence that the producer received or
/// performed the stage inside its own window, independent of when the test
/// task is scheduled.
private func fixtureStageSeconds(_ stage: String, in fixture: OpenCodeServiceFixture) -> Double? {
    fixture.observedStages().first { $0.hasSuffix(" " + stage) }
        .flatMap { Double($0.prefix { $0 != " " }) }
}

struct OpenCodeServiceProcessTests {
    @Test func readyRequiresAuthenticatedExactVersion() async throws {
        let trace = TestStageTrace("OpenCodeServiceProcessTests.readyRequiresAuthenticatedExactVersion")
        trace.mark("fixture:make:begin")
        let f = try OpenCodeServiceFixture.make()
        trace.mark("fixture:make:completed")
        let process = try await start(f, trace)
        #expect(process.endpoint.url.host == "127.0.0.1")
        #expect(!process.endpoint.password.isEmpty)
        try await stop(process, f, trace)
        #expect(try f.events().contains("argv:[\"serve\", \"--stdio\", \"--hostname\", \"127.0.0.1\", \"--port\", \"0\"]"))
        #expect(try !f.events().contains("marker-leak"))
        #expect(try !f.events().contains("overlay-leak"))
        trace.mark("test:completed")
    }

    /// The startup health request belongs to readiness validation, not to the
    /// caller. The fixture serves but withholds readiness until the caller is
    /// held, so the authenticated `/api/info` must still arrive without the
    /// caller being allowed to observe or initiate it.
    @Test func readinessStartsHealthBeforeCallerResumes() async throws {
        let trace = TestStageTrace("OpenCodeServiceProcessTests.readinessStartsHealthBeforeCallerResumes")
        trace.mark("fixture:make:begin")
        let f = try OpenCodeServiceFixture.make(startupGate: true)
        trace.mark("fixture:make:completed")
        let snapshot = try f.snapshot()
        let executor = HeldResumptionExecutor(), caller = CompletionFlag()
        defer { f.releaseStartupGate(); executor.release() }
        // The generous budget is fixture set-up, not product behaviour: the
        // controlled service pays a full Python interpreter and `http.server`
        // import, which under the full suite's CPU load can exceed the five
        // seconds this test used to allow. The ordering assertion below keeps
        // its original four-second window, measured from the fixture's own
        // readiness publication on the child's clock.
        let start = Task.detached { () -> OpenCodeServiceProcess in
            try await withTaskExecutorPreference(executor) {
                let process = try await OpenCodeServiceProcess.start(snapshot: snapshot, until: .now + .seconds(20))
                caller.fire()
                return process
            }
        }
        // Hold the caller and release readiness only once the fixture actually
        // serves. A starved detached task therefore cannot consume the measured
        // window before the product has a service to validate.
        let release = await boundedPoll(until: .now + .seconds(20)) { () -> ContinuousClock.Instant? in
            guard fixtureStageSeconds("server:serving", in: f) != nil else { return nil }
            executor.hold()
            f.releaseStartupGate()
            return .now
        }
        let began = release ?? .now
        // The producer's own stage clock records readiness and the GET, so a
        // descheduled test task cannot turn a request recorded in time into a
        // miss by re-reading the channel after the cutoff.
        let entry = await boundedPoll(until: began + .seconds(4)) { () -> StageObservation? in
            guard let seconds = fixtureStageSeconds("GET:entry", in: f) else { return nil }
            return StageObservation(producerSeconds: seconds, elapsed: began.duration(to: .now))
        }
        let ready = fixtureStageSeconds("ready:published", in: f)
        let readyText = ready.map { String($0) } ?? "none"
        let stageText = f.observedStages().suffix(4).joined(separator: ";")
        trace.mark("health:entry", "seen=\(entry != nil) callerFired=\(caller.isFired) ready=\(readyText) stages=\(stageText)")
        #expect(release != nil, "the fixture never reached readiness")
        #expect(entry != nil, "the authenticated GET must be observed before the four-second cutoff")
        if let entry {
            if let ready {
                #expect(entry.producerSeconds - ready < 4, "producer recorded GET at \(entry.producerSeconds)s after readiness at \(ready)s")
            }
            #expect(entry.elapsed < .seconds(4), "test observed GET after \(entry.elapsed)")
        }
        #expect(!caller.isFired, "the caller resumed before the startup health request")
        // A single GET plus this later successful version read proves the
        // request recorded above was the authenticated one, not a 401 attempt.
        #expect(!f.observedStages().contains { $0.hasSuffix("GET:response:401") })
        f.releaseStartupGate()
        executor.release()
        do {
            let process = try await start.value
            #expect(caller.isFired)
            try await stop(process, f, trace)
        } catch {
            trace.failure("service:start", error, observations: f.observedStages())
            throw error
        }
        #expect(f.observedStages().filter { $0.hasSuffix("GET:entry") }.count == 1)
        trace.mark("test:completed")
    }

    /// A failed health check stops the owned child on the owner queue; a caller
    /// held before it can settle is not required to initiate that cleanup.
    @Test func failedHealthStopsChildWhileCallerHeld() async throws {
        let f = try OpenCodeServiceFixture.make(mode: "wrong-version", startupGate: true)
        let snapshot = try f.snapshot()
        let executor = HeldResumptionExecutor()
        defer { f.releaseStartupGate(); executor.release() }
        // The generous budget is fixture set-up, not product behaviour: the
        // controlled service pays a full Python interpreter and `http.server`
        // import, which under the full suite's CPU load can exceed five
        // seconds. The reap cutoff below stays at the original four seconds,
        // measured from the fixture's readiness publication.
        let start = Task.detached { () -> OpenCodeServiceProcess in
            try await withTaskExecutorPreference(executor) {
                try await OpenCodeServiceProcess.start(snapshot: snapshot, until: .now + .seconds(20))
            }
        }
        // Hold the caller and release readiness only once the fixture actually
        // serves, so the reap is observed while the caller is genuinely held
        // rather than because fixture start-up consumed the product's budget.
        let release = await boundedPoll(until: .now + .seconds(20)) { () -> ContinuousClock.Instant? in
            guard fixtureStageSeconds("server:serving", in: f) != nil else { return nil }
            executor.hold()
            f.releaseStartupGate()
            return .now
        }
        let began = release ?? .now
        // `waitid(WNOWAIT)` observes the owner's actual reap without consuming
        // the exit it must still collect. Keep the original four-second cutoff
        // while the caller stays held; polling on a dedicated thread prevents a
        // descheduled test task from mistaking a completed reap for a timeout.
        let reapedAt = await boundedPoll(until: began + .seconds(4)) { () -> Duration? in
            guard (try? Self.ownedChildReaped(f)) == true else { return nil }
            return began.duration(to: .now)
        }
        #expect(release != nil, "the fixture never reached readiness")
        #expect(reapedAt != nil, "the owned child must actually be reaped before the caller is released")
        if let reapedAt { #expect(reapedAt < .seconds(4)) }
        f.releaseStartupGate()
        executor.release()
        do {
            _ = try await start.value
            Issue.record("wrong-version startup unexpectedly succeeded")
        } catch {
            #expect((error as? OpenCodeServiceError)?.rawValue == OpenCodeServiceError.unsupported.rawValue)
        }
    }

    /// Cancellation latched before the spawn block runs must not create a child.
    @Test func cancelledBeforeSpawnCreatesNoChild() async throws {
        let f = try OpenCodeServiceFixture.make()
        let snapshot = try f.snapshot()
        let start = Task { () -> OpenCodeServiceProcess in
            withUnsafeCurrentTask { task in
                if let task { task.cancel() }
            }
            return try await OpenCodeServiceProcess.start(snapshot: snapshot, until: .now + .seconds(5))
        }
        do {
            let process = try await start.value
            try await process.stop()
            Issue.record("cancelled startup returned a process")
        } catch {
            #expect((error as? OpenCodeServiceError)?.rawValue == OpenCodeServiceError.cancelled.rawValue)
        }
        #expect(try !f.events().contains("start"))
    }

    @Test func stdinEOFEndsOwnedService() async throws {
        let trace = TestStageTrace("OpenCodeServiceProcessTests.stdinEOFEndsOwnedService")
        trace.mark("fixture:make:begin")
        let f = try OpenCodeServiceFixture.make()
        trace.mark("fixture:make:completed")
        let process = try await start(f, trace)
        try await stop(process, f, trace)
        #expect(try f.events().contains("eof"))
        trace.mark("exited:await:begin")
        var iterator = process.exited.makeAsyncIterator()
        #expect(await iterator.next() == 0)
        trace.mark("exited:await:completed")
        try await stop(process, f, trace) // Idempotent after reaping.
        trace.mark("test:completed")
    }

    @Test(arguments: ["bad-ready", "wrong-version", "bad-auth", "exit-early", "nonloopback", "redirect"])
    func failedReadinessReapsChild(mode: String) async throws {
        let f = try OpenCodeServiceFixture.make(mode: mode)
        await #expect(throws: (any Error).self) { try await OpenCodeServiceProcess.start(snapshot: f.snapshot(), until: .now + .seconds(5)) }
        let pid = try #require(f.events().first(where: { $0.hasPrefix("pid:") }).flatMap { Int32($0.dropFirst(4)) })
        var status: Int32 = 0
        #expect(waitpid(pid, &status, WNOHANG) == -1)
        #expect(errno == ECHILD)
    }

    @Test func outputFloodDoesNotBlockOrGrowRetention() async throws {
        let trace = TestStageTrace("OpenCodeServiceProcessTests.outputFloodDoesNotBlockOrGrowRetention")
        trace.mark("fixture:make:begin")
        let f = try OpenCodeServiceFixture.make(mode: "flood")
        trace.mark("fixture:make:completed")
        let process = try await start(f, trace)
        try await stop(process, f, trace)
        #expect(process.retainedOutputBytes <= 32_768)
        #expect(try f.events().contains("eof"))
        trace.mark("test:completed")
    }

    @Test func unrelatedExecCannotInheritLeaseWriter() async throws {
        let trace = TestStageTrace("OpenCodeServiceProcessTests.unrelatedExecCannotInheritLeaseWriter")
        trace.mark("fixture:make:begin")
        let f = try OpenCodeServiceFixture.make()
        trace.mark("fixture:make:completed")
        let process = try await start(f, trace)
        let unrelated = Process(); unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep"); unrelated.arguments = ["30"]
        trace.mark("unrelated:run:begin")
        do { try unrelated.run() } catch {
            trace.failure("unrelated:run", error)
            try await stop(process, f, trace)
            throw error
        }
        trace.mark("unrelated:run:completed")
        try await stop(process, f, trace)
        #expect(unrelated.isRunning)
        #expect(try f.events().contains("eof"))
        unrelated.terminate(); unrelated.waitUntilExit()
        trace.mark("test:completed")
    }

    @Test func startupDeadlineAndEscalatedStopAreBounded() async throws {
        let slow = try OpenCodeServiceFixture.make(mode: "slow")
        await #expect(throws: (any Error).self) {
            try await OpenCodeServiceProcess.start(snapshot: slow.snapshot(), until: .now + .milliseconds(100))
        }
        let f = try OpenCodeServiceFixture.make(mode: "ignore-eof")
        let process = try await OpenCodeServiceProcess.start(snapshot: f.snapshot(), until: .now + .seconds(5))
        let began = ContinuousClock.now
        try await process.stop()
        #expect(began.duration(to: .now) < .seconds(6))
    }

    /// `waitid` with `WNOWAIT` inspects the fixture's spawned service without
    /// consuming its exit. `ECHILD` is then evidence that the owner already
    /// reaped it; `kill(pid, 0)` only proves PID absence, not reap.
    private static func ownedChildReaped(_ f: OpenCodeServiceFixture) throws -> Bool {
        guard let pid = try f.events().first(where: { $0.hasPrefix("pid:") }).flatMap({ pid_t($0.dropFirst(4)) }) else {
            return false
        }
        var info = siginfo_t()
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == -1 else { return false }
        return errno == ECHILD
    }

    /// Diagnostics wrap the existing five-second startup budget without moving
    /// its deadline or changing the thrown error.
    private func start(_ f: OpenCodeServiceFixture, _ trace: TestStageTrace) async throws -> OpenCodeServiceProcess {
        trace.mark("service:start:begin")
        do {
            let process = try await OpenCodeServiceProcess.start(snapshot: f.snapshot(), until: .now + .seconds(5))
            trace.mark("service:start:completed")
            return process
        } catch {
            trace.failure("service:start", error, observations: f.observedStages())
            throw error
        }
    }

    private func stop(_ process: OpenCodeServiceProcess, _ f: OpenCodeServiceFixture, _ trace: TestStageTrace) async throws {
        trace.mark("service:stop:begin")
        do {
            try await process.stop()
            trace.mark("service:stop:completed")
        } catch {
            trace.failure("service:stop", error, observations: f.observedStages())
            throw error
        }
    }
}
#endif
