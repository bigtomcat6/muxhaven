#if canImport(Darwin)
import Darwin
import Dispatch
import Foundation
import MuxHavenCore
import SwiftTerm
import Testing
@testable import MuxHavenHost

@Suite(.serialized)
struct PTYTerminationTests {
    @Test func idleInteractiveShellEndsOnFirstHangup() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.ready()
            let start = ContinuousClock.now
            try fixture.queue.sync { try fixture.state.terminate() }
            try await fixture.waitForExit(timeout: .milliseconds(200))
            print("pty-termination: idle \(ContinuousClock.now - start)")
        }
    }

    @Test func foregroundSleepEndsThenShellEndsOnNextHangup() async throws {
        let trace = TestStageTrace("PTYTerminationTests.foregroundSleepEndsThenShellEndsOnNextHangup")
        let fixture = try Shell(trace: trace)
        try await fixture.run {
            try await fixture.foregroundSleep(ignoringHangup: false)
            let start = ContinuousClock.now
            trace.mark("terminate:begin")
            try fixture.queue.sync { try fixture.state.terminate() }
            trace.mark("terminate:completed")
            try await fixture.waitForExit(timeout: .milliseconds(700))
            print("pty-termination: foreground \(ContinuousClock.now - start)")
        }
    }

    @Test func ignoredHangupEscalatesThroughPTYAfterThreeSeconds() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.foregroundSleep(ignoringHangup: true)
            let start = ContinuousClock.now
            try fixture.queue.sync { try fixture.state.terminate() }
            try await Task.sleep(for: .milliseconds(2750))
            #expect(fixture.queue.sync { fixture.state.session.process == .terminating })
            try await fixture.waitForExit(timeout: .seconds(2))
            let elapsed = ContinuousClock.now - start
            #expect(elapsed >= .seconds(3))
            #expect(elapsed < .seconds(4))
            print("pty-termination: ignored-HUP \(elapsed)")
        }
    }

    @Test func terminationAfterNaturalExitChangesNothing() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.ready()
            fixture.send("exit 23\n")
            try await fixture.waitForExit()
            let before = fixture.queue.sync { fixture.state.session }
            try fixture.queue.sync {
                try fixture.state.terminate()
                try fixture.state.terminate()
                #expect(fixture.state.session == before)
            }
        }
    }

    @Test func repeatedTerminationKeepsOriginalEscalationDeadlineAndClosesOnlyOwnedMaster() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.foregroundSleep(ignoringHangup: true)
            try fixture.queue.sync {
                let owned = fixture.state.terminationMaster
                #expect(owned >= 0)
                #expect(owned != fixture.state.process.childfd)
                #expect(owned != fixture.cleanupMaster)
                #expect(fcntl(owned, F_GETFD) & FD_CLOEXEC != 0)
                try fixture.state.terminate()
            }
            let start = ContinuousClock.now
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                try fixture.queue.sync { try fixture.state.terminate() }
            }
            try await fixture.waitForExit(timeout: .seconds(1))
            // The repeated calls start at t=0 and end around t=3 s. A mutation
            // that restarts the escalation clock on each call would finish after
            // another 3.5 s; 5 s still distinguishes that from hosted scheduling
            // delaying the timer tick.
            #expect(ContinuousClock.now - start < .seconds(5))
            fixture.queue.sync {
                #expect(fixture.state.terminationMaster == -1)
                #expect(fixture.state.terminationError == nil)
                fixture.state.finish()
                #expect(fcntl(fixture.cleanupMaster, F_GETFD) >= 0)
            }
        }
    }

    @Test func signalTerminatedReapedChildKeepsNilExitCode() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.ready()
            // The echoed command cannot contain the marker, so seeing it proves the
            // interactive shell has been replaced before any signal is sent.
            fixture.send("exec /bin/sh -c 'printf \"CHILD_%s\\n\" READY; exec /bin/sleep 100'\n")
            try await fixture.until {
                fixture.queue.sync { fixture.state.preview(lines: 10).contains("CHILD_READY") }
            }
            try fixture.queue.sync { try fixture.state.terminate() }
            try await fixture.waitForExit(timeout: .milliseconds(700))
            // A real reaped signal termination may legitimately have no exit
            // code. That observation remains a positive end; only an unobserved
            // forced handoff is unresolved.
            fixture.queue.sync {
                #expect(fixture.state.session.process == .exited(code: nil))
                #expect(fixture.state.terminationError == nil)
            }
        }
    }

    @Test func naturalExitBeforeNextTickCancelsTerminationAndKeepsExitCode() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.ready()
            // The ignored signals must be installed before terminate, not raced against it.
            // The marker is assembled at runtime so the echoed command cannot satisfy it.
            fixture.send("trap '' HUP TERM; print -r -- NAT_${:-READY}; read gate; exit 17\n")
            try await fixture.until {
                fixture.queue.sync { fixture.state.preview(lines: 10).contains("NAT_READY") }
            }
            // The child ignores HUP and TERM and is still blocked on its gate, so this
            // snapshot proves termination was committed before the natural exit. The
            // test's ordering evidence is this state, not how fast a loaded host
            // happens to schedule the reap and its delivery.
            try fixture.queue.sync {
                try fixture.state.terminate()
                #expect(fixture.state.session.process == .terminating)
            }
            fixture.send("done\n")
            // The exit itself is a progress condition, not a product deadline: only a
            // failing run waits this long. The escalation tick can neither end this
            // child early (it ignores HUP and TERM and SIGKILL waits three seconds) nor
            // invent a code, so exit 17 below still proves the natural exit won.
            try await fixture.waitForExit(timeout: TestDeadline.progress)
            let before = fixture.queue.sync { fixture.state.session }
            #expect(before.process == .exited(code: 17))
            try await Task.sleep(for: .milliseconds(350))
            try fixture.queue.sync {
                try fixture.state.terminate()
                #expect(fixture.state.session == before)
                #expect(fixture.state.terminationMaster == -1)
                #expect(fixture.state.terminationError == nil)
            }
        }
    }

    @Test func ownerReleaseKeepsPTYUntilRealExitThenStopsAllSignals() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.foregroundSleep(ignoringHangup: true)
            fixture.queue.sync { fixture.state.finish(); fixture.state.finish() }
            try await fixture.until(timeout: .seconds(5)) {
                fixture.queue.sync { fixture.state.terminationMaster == -1 }
            }
            fixture.queue.sync {
                #expect(fixture.state.process == nil)
                #expect(fixture.state.terminationError == nil)
            }
            try await Task.sleep(for: .milliseconds(300))
            fixture.queue.sync { #expect(fixture.state.terminationError == nil) }
        }
    }

    @Test func launchDuplicationFailureUsesOwnedProcessCleanup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let lockPath = directory.appendingPathComponent("child.lock").path
        let lockFD = open(lockPath, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        try #require(lockFD >= 0)
        defer {
            _ = close(lockFD)
            try? FileManager.default.removeItem(at: directory)
        }
        let queue = DispatchQueue(label: "MuxHaven.test.dup-failure")
        var lockReady = false
        let (stream, changes) = AsyncStream<Void>.makeStream()
        do {
            try queue.sync {
                _ = try HostedTerminal.State(spec: TerminalLaunchSpec(
                    executable: "/usr/bin/perl", arguments: ["-e", """
                    use Fcntl qw(:flock F_SETFD);
                    $SIG{HUP} = 'IGNORE';
                    $SIG{TERM} = 'IGNORE';
                    open(my $lock, '+<', $ARGV[0]) or die;
                    flock($lock, LOCK_EX) or die;
                    fcntl($lock, F_SETFD, 0) or die;
                    alarm 8;
                    sleep 100;
                    """, lockPath], workingDirectory: directory.path,
                    title: "Dup failure", harness: .shell), queue: queue, changes: changes,
                    acquireMaster: { _ in
                        // The child must actually own the lock before the fault, so cleanup
                        // releases it rather than merely dropping an unlaunched process.
                        let deadline = ContinuousClock.now + .seconds(2)
                        while !Self.lockIsHeld(lockFD), ContinuousClock.now < deadline {
                            Thread.sleep(forTimeInterval: 0.005)
                        }
                        lockReady = Self.lockIsHeld(lockFD)
                        return .failure(.descriptorDuplicationFailed(EMFILE))
                    })
            }
            Issue.record("Expected a typed launch failure")
        } catch let error as TerminalHostError {
            guard case .launchFailed(let message) = error else {
                Issue.record("Unexpected launch error: \(error)")
                return
            }
            #expect(message.contains("descriptorDuplicationFailed"))
            #expect(message.contains("\(EMFILE)"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        try #require(lockReady, "The child never acquired its readiness lock")
        let changesFinished = await Self.finishes(stream, timeout: .seconds(1))
        #expect(changesFinished, "A failed launch must finish its changes stream")
        // Owned-child cleanup must release the private lock; the 8 s alarm is only a backstop.
        let deadline = ContinuousClock.now + .seconds(3)
        var released = false
        while ContinuousClock.now < deadline {
            if flock(lockFD, LOCK_EX | LOCK_NB) == 0 {
                _ = flock(lockFD, LOCK_UN)
                released = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(released, "Owned process cleanup must reap the failed-launch child")
    }

    @Test func ioctlFailureIsRecordedWithoutInventingAnExit() async throws {
        // The fault descriptor is owned by this test but transferred to the Host as the
        // acquired master; the Host closes it exactly once through its normal release path.
        let owned = open("/dev/null", O_RDONLY | O_CLOEXEC)
        try #require(owned >= 0)
        let fixture: Shell
        do {
            fixture = try Shell(acquireMaster: { _ in .success(owned) })
        } catch {
            _ = close(owned)
            throw error
        }
        try await fixture.run {
            try await fixture.ready()
            fixture.send("trap '' HUP TERM; print -r -- FAILURE_READY; read gate; exit 19\n")
            try await fixture.until {
                fixture.queue.sync { fixture.state.preview(lines: 10).contains("FAILURE_READY") }
            }
            try fixture.queue.sync {
                try fixture.state.terminate()
                #expect(fixture.state.terminationError == ENODEV)
                #expect(fixture.state.session.process == .terminating)
            }
            fixture.send("done\n")
            try await fixture.waitForExit()
            fixture.queue.sync {
                #expect(fixture.state.session.process == .exited(code: 19))
                #expect(fixture.state.terminationMaster == -1)
                #expect(fixture.state.terminationError == ENODEV)
            }
        }
    }

    @Test func eofBeforeAcquisitionUsesNoMasterFallbackWithoutSignaling() async throws {
        let queue = DispatchQueue(label: "MuxHaven.test.fast-dup")
        var eofObserved = false
        var resultWasNil = false
        let state = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream()
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/usr/bin/true", workingDirectory: "/tmp", title: "Fast exit", harness: .shell),
                queue: queue, changes: changes, acquireMaster: { process in
                    // Wait for read EOF before asking SwiftTerm for a publication that has
                    // already been retired. The API must return nil, never duplicate the number.
                    let deadline = ContinuousClock.now + .seconds(2)
                    while process.childfd >= 0 && ContinuousClock.now < deadline {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    eofObserved = process.childfd == -1
                    let result = process.duplicatePrimaryDescriptor()
                    if case .success(nil) = result { resultWasNil = true }
                    return result
                })
            #expect(state.terminationMaster == -1)
            return state
        }
        defer { queue.sync { state.finish() } }
        #expect(eofObserved)
        #expect(resultWasNil)
        try queue.sync { try state.terminate() }
        #expect(queue.sync { state.terminationError == nil })
        let deadline = ContinuousClock.now + .seconds(2)
        while queue.sync(execute: { state.session.process.isLive }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.sync {
            #expect(state.session.process == .exited(code: 0))
            #expect(state.terminationMaster == -1)
            #expect(state.terminationError == nil)
        }
    }

    @Test func acquisitionBeforeEOFRemainsOwnedUntilReapCallback() async throws {
        let queue = DispatchQueue(label: "MuxHaven.test.dup-EOF")
        var acquired: Int32 = -1
        var eofObserved = false
        var ownedSurvivedEOF = false
        let state = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream()
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["0.05"], workingDirectory: "/tmp",
                title: "Acquisition EOF", harness: .shell), queue: queue, changes: changes,
                acquireMaster: { process in
                    // Winner of the serialized transaction: this duplicate stays caller-owned
                    // even though read EOF retires the published primary before the reap callback.
                    let result = process.duplicatePrimaryDescriptor()
                    guard case .success(let fd?) = result else { return result }
                    acquired = fd
                    let deadline = ContinuousClock.now + .seconds(2)
                    while process.childfd >= 0 && ContinuousClock.now < deadline {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    eofObserved = process.childfd == -1
                    ownedSurvivedEOF = fcntl(fd, F_GETFD) >= 0 && Self.ptyName(fd) != nil
                    return result
                })
            #expect(acquired >= 0)
            #expect(state.terminationMaster == acquired)
            #expect(state.process.childfd == -1)
            return state
        }
        defer { queue.sync { state.finish() } }
        #expect(eofObserved)
        #expect(ownedSurvivedEOF)
        try queue.sync { try state.terminate() }
        let deadline = ContinuousClock.now + .seconds(2)
        while queue.sync(execute: { state.session.process.isLive }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.sync {
            #expect(state.session.process == .exited(code: 0))
            #expect(state.terminationMaster == -1)
            #expect(state.terminationError == nil)
        }
    }

    /// A silent child can reach read EOF before the Host acquires its duplicate. SwiftTerm then
    /// closes the PTY on its pipeline worker, and any open can take the same number. On macOS a
    /// duplicate of a guarded descriptor (system SQLite guards its files) ends the whole Host.
    @Test func acquisitionNeverDuplicatesADescriptorReusingTheClosedPTYNumber() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = directory.appendingPathComponent("gate").path
        try #require(mkfifo(gate, 0o600) == 0)
        let unrelated = open(directory.appendingPathComponent("unrelated").path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        try #require(unrelated >= 0)
        defer { _ = close(unrelated) }
        let unrelatedFlags = fcntl(unrelated, F_GETFD)
        try #require(unrelatedFlags >= 0)
        let queue = DispatchQueue(label: "MuxHaven.test.reused-number")
        var reuse = ReusedNumber()
        let launch: (state: HostedTerminal.State, beforeReap: BeforeReap)
        do {
            launch = try queue.sync {
                let (_, changes) = AsyncStream<Void>.makeStream()
                // The child stays silent and exits only after the gate opens, so the Host reads a
                // published number. Output would instead keep the PTY open by blocking on this queue.
                let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                    executable: "/bin/sh", arguments: ["-c", ": < \"$0\"", gate], workingDirectory: directory.path,
                    title: "Reused number", harness: .shell), queue: queue, changes: changes,
                    acquireMaster: { process in
                        // Only this former published number is captured, as a diagnostic, while
                        // the gated child is still alive. Never duplicate it directly.
                        let number = process.childfd
                        reuse = Self.reserveFormerNumberAfterReadEOF(number, gate: gate, with: unrelated)
                        guard reuse.established else { return .failure(.descriptorDuplicationFailed(EBADF)) }
                        // Read EOF has retired the publication and the old number is reserved by
                        // this test's unrelated file before the locked API is invoked.
                        let result = process.duplicatePrimaryDescriptor()
                        switch result {
                        case .success(nil): reuse.apiResult = "nil"
                        case .success(let fd?): reuse.apiResult = "unexpected fd=\(fd)"
                        case .failure(let error): reuse.apiResult = "failure=\(error)"
                        }
                        return result
                    })
                // Snapshot while this block still owns the queue. A queued exit handler and reap
                // callback cannot release anything until this block returns; a later queue.sync
                // would run behind them and observe cleaned-up resources instead of the result.
                let snapshot = BeforeReap(
                    aliases: Self.aliases(of: unrelated),
                    terminationMaster: state.terminationMaster,
                    unrelatedFlags: fcntl(unrelated, F_GETFD))
                return (state: state, beforeReap: snapshot)
            }
        } catch {
            if reuse.descriptor >= 0 { _ = close(reuse.descriptor); reuse.descriptor = -1 }
            try #require(reuse.established, "Number reuse was not established: \(reuse) after \(error)")
            throw error
        }
        let state = launch.state
        defer {
            queue.sync { state.finish() }
            if reuse.descriptor >= 0 { _ = close(reuse.descriptor) }
        }
        try #require(reuse.established, "Number reuse was not established: \(reuse)")
        #expect(reuse.apiResult == "nil",
                "Read EOF must retire the primary without an alias: \(reuse.apiResult)")
        let expectedAliases = [unrelated, reuse.descriptor].sorted()
        #expect(launch.beforeReap.aliases == expectedAliases,
                "The Host must not hold a duplicate of a descriptor it does not own")
        #expect(launch.beforeReap.terminationMaster == -1)
        #expect(launch.beforeReap.unrelatedFlags == unrelatedFlags,
                "The Host must not mutate the unrelated descriptor's flags")
        let deadline = ContinuousClock.now + .seconds(3)
        while queue.sync(execute: { state.session.process.isLive }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        queue.sync {
            #expect(state.session.process == .exited(code: 0))
            #expect(state.terminationError == nil)
        }
        #expect(Self.aliases(of: unrelated) == expectedAliases)
        #expect(queue.sync { state.terminationMaster == -1 })
        #expect(fcntl(unrelated, F_GETFD) == unrelatedFlags,
                "The Host must not mutate the unrelated descriptor's flags")
    }

    private struct BeforeReap {
        let aliases: [Int32]
        let terminationMaster: Int32
        let unrelatedFlags: Int32
    }

    private struct ReusedNumber: CustomStringConvertible {
        var number: Int32 = -1
        var descriptor: Int32 = -1
        var apiResult = "not called"
        var stage = "not called"
        var established: Bool { number >= 0 && descriptor == number }
        var description: String {
            "number=\(number) descriptor=\(descriptor) api=\(apiResult) stage=\(stage)"
        }
    }

    /// Releases the gated child, waits for SwiftTerm to close the published PTY number after read
    /// EOF and occupies that number with a duplicate of `unrelated`. Only `fstat` touches the
    /// number while it may belong to another descriptor; `fstat` is not fd-guarded. Once the
    /// number is free, `F_DUPFD_CLOEXEC` from the test-owned unrelated file either returns it or
    /// an owned higher candidate that is closed before a bounded retry.
    private static func reserveFormerNumberAfterReadEOF(_ number: Int32, gate: String, with unrelated: Int32) -> ReusedNumber {
        var result = ReusedNumber(number: number)
        var pty = stat()
        guard fstat(number, &pty) == 0, pty.st_mode & S_IFMT == S_IFCHR else {
            result.stage = "not a PTY: errno=\(errno)"
            return result
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var writer: Int32 = -1
        while writer < 0 {
            writer = open(gate, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            guard writer >= 0 else {
                guard errno == ENXIO, ContinuousClock.now < deadline else {
                    result.stage = "gate errno=\(errno)"
                    return result
                }
                Thread.sleep(forTimeInterval: 0.001)
                continue
            }
        }
        // The child's blocking FIFO open now has its writer, so it runs and exits silently.
        // Keep the writer until the reservation attempt returns; closing it early is harmless
        // but needlessly races the child.
        defer { _ = close(writer) }
        while true {
            guard ContinuousClock.now < deadline else {
                result.stage = "number not reservable: \(result.stage)"
                return result
            }
            var current = stat()
            if fstat(number, &current) == 0 {
                guard current.st_dev == pty.st_dev, current.st_ino == pty.st_ino, current.st_rdev == pty.st_rdev else {
                    // Another descriptor owns the number. F_DUPFD skips it; do not touch it.
                    result.stage = "number owned by another descriptor"
                    Thread.sleep(forTimeInterval: 0.001)
                    continue
                }
                // The PTY is still open: read EOF and the pipeline's close have not happened.
                result.stage = "PTY still open"
                Thread.sleep(forTimeInterval: 0.001)
                continue
            }
            guard errno == EBADF else { result.stage = "fstat errno=\(errno)"; return result }
            // Darwin reports EBADF while close is still in progress but keeps the slot reserved
            // until it completes, so a lower placement attempt can land above the number.
            let placed = fcntl(unrelated, F_DUPFD_CLOEXEC, number)
            if placed == number {
                result.descriptor = placed
                result.stage = "reused"
                return result
            }
            guard placed >= 0 else { result.stage = "reservation errno=\(errno)"; return result }
            // Only the candidate this call returned is ours; close it and retry.
            _ = close(placed)
            Thread.sleep(forTimeInterval: 0.001)
        }
    }

    private static func aliases(of descriptor: Int32) -> [Int32] {
        var expected = stat()
        guard fstat(descriptor, &expected) == 0 else { return [] }
        let descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
        return descriptors.compactMap(Int32.init).filter { fd in
            var actual = stat()
            return fstat(fd, &actual) == 0 && actual.st_dev == expected.st_dev && actual.st_ino == expected.st_ino
        }.sorted()
    }

    @Test func pendingOwnerTeardownReleasesStateAfterActualReap() async throws {
        let queue = DispatchQueue(label: "MuxHaven.test.pending-teardown")
        weak var owner: HostedTerminal.State?
        let cleanup = try queue.sync {
            let (_, changes) = AsyncStream<Void>.makeStream()
            let state = try HostedTerminal.State(spec: TerminalLaunchSpec(
                executable: "/bin/sleep", arguments: ["100"], workingDirectory: "/tmp",
                title: "Owner release", harness: .shell), queue: queue, changes: changes)
            // Duplicate the Host-owned master on its terminal queue, never a borrowed raw number.
            let cleanup = fcntl(state.terminationMaster, F_DUPFD_CLOEXEC, 0)
            guard cleanup >= 0 else { throw Shell.Failure.descriptor }
            owner = state
            state.finish()
            return cleanup
        }
        defer { queue.sync { _ = close(cleanup) } }
        let deadline = ContinuousClock.now + .seconds(3)
        while queue.sync(execute: { owner != nil }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(queue.sync { owner == nil })
        // A retained PTY, never a PID search, bounds cleanup even if the assertion fails.
        if queue.sync(execute: { owner != nil }) {
            queue.sync { _ = ioctl(cleanup, UInt(0x20000000 | (UInt32(116) << 8) | 95), SIGKILL) }
            let cleanupDeadline = ContinuousClock.now + .seconds(3)
            while queue.sync(execute: { owner != nil }) && ContinuousClock.now < cleanupDeadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(queue.sync { owner == nil })
        }
    }

    @Test func repeatedNaturalExitsLeaveNoHostOwnedPTYDescriptors() async throws {
        for _ in 0..<10 {
            let fixture = try Shell()
            try await fixture.run {
                try await fixture.ready()
                let name = try #require(Self.ptyName(fixture.cleanupMaster))
                fixture.send("exit 0\n")
                try await fixture.waitForExit()
                try await fixture.until {
                    let descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
                    let aliases = descriptors.compactMap(Int32.init).filter { Self.ptyName($0) == name }
                    return aliases == [fixture.cleanupMaster]
                }
                fixture.queue.sync { #expect(fixture.state.terminationMaster == -1) }
            }
        }
    }

    @Test func naturalExitWithBoundedDescendantStopsAllRetries() async throws {
        let fixture = try Shell()
        try await fixture.run {
            try await fixture.ready()
            // Darwin may revoke the slave as the parent exits; the descendant is finite either way.
            fixture.send("exec /bin/sh -c 'trap \"\" HUP TERM; /bin/sleep 0.8 & printf DRAIN_READY; read gate; exit 29'\n")
            try await fixture.until {
                fixture.queue.sync { fixture.state.preview(lines: 10).contains("DRAIN_READY") }
            }
            try fixture.queue.sync { try fixture.state.terminate() }
            fixture.send("done\n")
            try await fixture.until {
                fixture.queue.sync { fixture.state.process.childfd == -1 }
            }
            try await Task.sleep(for: .milliseconds(350))
            fixture.queue.sync {
                #expect(fixture.state.session.process == .exited(code: 29))
                #expect(fixture.state.terminationMaster == -1)
                #expect(fixture.state.terminationError == nil)
            }
            try await fixture.waitForExit()
            fixture.queue.sync { #expect(fixture.state.session.process == .exited(code: 29)) }
        }
    }

    @Test(arguments: [false, true])
    func silentAttachedForegroundDescendantIsKilledWithoutPTYOutput(releaseOwner: Bool) async throws {
        let fixture = try SilentForeground()
        try await fixture.run {
            let info = try await fixture.waitForReadiness()
            let before = fixture.queue.sync { () -> (master: Int32, foreground: pid_t) in
                let state = fixture.state!
                let master = state.terminationMaster
                #expect(master >= 0)
                #expect(fcntl(master, F_GETFD) & FD_CLOEXEC != 0)
                let foreground = tcgetpgrp(master)
                #expect(foreground == info.parent.pgid)
                #expect(foreground == info.child.pgid)
                #expect(state.preview(lines: 10).isEmpty,
                        "Readiness and acquisition must not depend on PTY output")
                return (master, foreground)
            }
            #expect(before.master >= 0)
            #expect(before.foreground == info.parent.pgid)
            #expect(info.child.tty == Self.ptyName(fixture.cleanupMaster),
                    "The descendant must hold the PTY slave reported by the master")
            #expect(Self.processGroup(of: info.parent.pid) == info.parent.pgid)
            #expect(Self.processGroup(of: info.child.pid) == info.child.pgid)
            #expect(Self.isAlive(info.parent.pid))
            #expect(Self.isAlive(info.child.pid))
            let start = ContinuousClock.now
            let inFlight = try fixture.beginEnding(releaseOwner: releaseOwner)
            // The submission and these facts share one terminal-queue turn. Sampling them
            // after a wall-clock wait can land past the product's 3 s foreground SIGKILL
            // on a rescheduled runner, when the slave and the process state have both ended.
            #expect(inFlight.foreground == info.parent.pgid,
                    "The descendant must own the foreground group when termination starts")
            #expect(Self.lockIsHeld(fixture.parentLockFD),
                    "The silent parent must be alive when termination starts")
            #expect(Self.lockIsHeld(fixture.childLockFD),
                    "The attached descendant must be alive when termination starts")
            if releaseOwner { #expect(fixture.queue.sync { fixture.owner != nil }) }
            else { #expect(inFlight.process == .terminating) }
            // Keep submitting while HUP/TERM are ignored. Both processes share the
            // foreground group, so the child's lock, released no earlier than three
            // seconds, rules out an earlier group SIGKILL. Only the Host's 3 s foreground
            // KILL can end them; the fixture alarm is 15 s and the bound below is 4 s.
            let observation = start + .milliseconds(2750)
            while ContinuousClock.now < observation {
                try await Task.sleep(for: .milliseconds(250))
                if !releaseOwner { try fixture.repeatTerminate() }
            }
            let deadline = start + .seconds(4)
            var descendantReleased: ContinuousClock.Instant?
            while ContinuousClock.now < deadline {
                if fixture.tryAcquireChildLock() { descendantReleased = .now; break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let elapsed = (descendantReleased ?? .now) - start
            #expect(descendantReleased != nil,
                    "The attached descendant must actually die, not merely end a record or trip the fixture alarm")
            #expect(elapsed >= .seconds(3))
            #expect(elapsed < .seconds(4))
            let parentReleased = await fixture.waitForParentLock(timeout: .seconds(1))
            #expect(parentReleased, "Foreground KILL must also end the silent parent")
            if releaseOwner {
                try await fixture.waitForOwnerRelease(timeout: .seconds(2))
            } else {
                let ended = ContinuousClock.now + .seconds(1)
                while fixture.queue.sync(execute: { fixture.state?.session.process.isLive == true }),
                      ContinuousClock.now < ended {
                    try await Task.sleep(for: .milliseconds(5))
                }
                fixture.queue.sync {
                    #expect(fixture.state?.terminationMaster == -1)
                    #expect(fixture.state?.terminationError == nil)
                }
            }
        }
    }

    private static func ptyName(_ fd: Int32) -> String? {
        var name = [CChar](repeating: 0, count: 128)
        guard ioctl(fd, TIOCPTYGNAME, &name) == 0 else { return nil }
        return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func isAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func processGroup(of pid: pid_t) -> pid_t { getpgid(pid) }

    private static func lockIsHeld(_ fd: Int32) -> Bool {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    private static func finishes(_ stream: AsyncStream<Void>, timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                while await iterator.next() != nil {}
                return true
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let finished = await group.next() ?? false
            group.cancelAll()
            return finished
        }
    }

    private final class SilentForeground: @unchecked Sendable {
        struct Info {
            let pid: pid_t
            let pgid: pid_t
            let tty: String?
        }

        enum Failure: Error { case deadline, descriptor, setup }

        let queue = DispatchQueue(label: "MuxHaven.test.silent-foreground")
        var state: HostedTerminal.State?
        weak var owner: HostedTerminal.State?
        let directory: URL
        let parentInfo: URL
        let childInfo: URL
        let parentLockFD: Int32
        let childLockFD: Int32
        var cleanupMaster: Int32 = -1
        private static let foregroundKill = UInt(0x20000000 | (UInt32(116) << 8) | 95)

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            parentInfo = directory.appendingPathComponent("parent.info")
            childInfo = directory.appendingPathComponent("child.info")
            let parentLock = directory.appendingPathComponent("parent.lock").path
            let childLock = directory.appendingPathComponent("child.lock").path
            parentLockFD = open(parentLock, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
            childLockFD = open(childLock, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
            guard parentLockFD >= 0, childLockFD >= 0 else {
                if parentLockFD >= 0 { _ = close(parentLockFD) }
                if childLockFD >= 0 { _ = close(childLockFD) }
                try? FileManager.default.removeItem(at: directory)
                throw Failure.descriptor
            }
            let script = """
            use Fcntl qw(:flock F_SETFD);
            use POSIX qw(ttyname);
            $SIG{HUP} = 'IGNORE';
            $SIG{TERM} = 'IGNORE';
            open(my $parent_lock, '+<', $ARGV[0]) or die;
            flock($parent_lock, LOCK_EX) or die;
            fcntl($parent_lock, F_SETFD, 0) or die;
            my $group = getpgrp(0);
            open(my $parent_info, '>', $ARGV[2]) or die;
            print $parent_info "$$ $group\\n";
            close $parent_info;
            my $child = fork();
            defined $child or die;
            if ($child == 0) {
                $SIG{HUP} = 'IGNORE';
                $SIG{TERM} = 'IGNORE';
                open(my $child_lock, '+<', $ARGV[1]) or die;
                flock($child_lock, LOCK_EX) or die;
                fcntl($child_lock, F_SETFD, 0) or die;
                (-t STDIN) or die "stdin is not a PTY";
                my $child_group = getpgrp(0);
                my $tty = ttyname(0) or die "no tty name";
                open(my $child_info, '>', $ARGV[3]) or die;
                print $child_info "$$ $child_group $tty\\n";
                close $child_info;
                alarm 15;
                sleep 1000;
                exit 0;
            }
            alarm 15;
            sleep 1000;
            """
            do {
                let queue = queue
                let directory = directory
                state = try queue.sync {
                    let (_, changes) = AsyncStream<Void>.makeStream()
                    return try HostedTerminal.State(spec: TerminalLaunchSpec(
                        executable: "/usr/bin/perl",
                        arguments: ["-e", script, parentLock, childLock, parentInfo.path, childInfo.path],
                        workingDirectory: directory.path, title: "Silent foreground", harness: .shell),
                        queue: queue, changes: changes)
                }
                let launched = state!
                cleanupMaster = queue.sync {
                    guard launched.terminationMaster >= 0 else { return -1 }
                    return fcntl(launched.terminationMaster, F_DUPFD_CLOEXEC, 0)
                }
                guard cleanupMaster >= 0 else { throw Failure.descriptor }
            } catch {
                queue.sync { state?.finish(); state = nil }
                if cleanupMaster >= 0 { _ = close(cleanupMaster); cleanupMaster = -1 }
                _ = close(parentLockFD)
                _ = close(childLockFD)
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            owner = state
        }

        func waitForReadiness() async throws -> (parent: Info, child: Info) {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let parent = Self.readInfo(parentInfo, fields: 2),
                   let child = Self.readInfo(childInfo, fields: 3) {
                    return (parent, child)
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw Failure.deadline
        }

        func beginEnding(releaseOwner: Bool) throws
            -> (foreground: pid_t, process: TerminalProcessState) {
            try queue.sync {
                guard let state else { throw Failure.setup }
                if releaseOwner {
                    state.finish()
                    self.state = nil
                } else {
                    try state.terminate()
                }
                return (tcgetpgrp(cleanupMaster), state.session.process)
            }
        }

        func repeatTerminate() throws {
            try queue.sync {
                guard let state else { return }
                try state.terminate()
            }
        }

        func tryAcquireChildLock() -> Bool {
            if flock(childLockFD, LOCK_EX | LOCK_NB) == 0 {
                _ = flock(childLockFD, LOCK_UN)
                return true
            }
            return false
        }

        func waitForParentLock(timeout: Duration) async -> Bool {
            await waitForLock(parentLockFD, timeout: timeout)
        }

        func waitForOwnerRelease(timeout: Duration) async throws {
            let deadline = ContinuousClock.now + timeout
            while queue.sync(execute: { owner != nil }) {
                guard ContinuousClock.now < deadline else { throw Failure.deadline }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func run(_ body: () async throws -> Void) async throws {
            do { try await body() }
            catch {
                try await Task.detached { try await self.cleanup() }.value
                throw error
            }
            try await Task.detached { try await self.cleanup() }.value
        }

        private func waitForLock(_ fd: Int32, timeout: Duration) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    _ = flock(fd, LOCK_UN)
                    return true
                }
                guard errno == EWOULDBLOCK else { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        private static func readInfo(_ url: URL, fields: Int) -> Info? {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init)
            guard parts.count >= fields, let pid = Int32(parts[0]), let pgid = Int32(parts[1]) else { return nil }
            return Info(pid: pid, pgid: pgid, tty: fields > 2 ? parts[2] : nil)
        }

        func cleanup() async throws {
            defer {
                _ = close(parentLockFD)
                _ = close(childLockFD)
                if cleanupMaster >= 0 { _ = close(cleanupMaster); cleanupMaster = -1 }
                try? FileManager.default.removeItem(at: directory)
            }
            // Prefer the Host's real ending. Only after the body has finished, force the
            // foreground group through the test-owned master if resources are still held.
            let processDeadline = ContinuousClock.now + .seconds(5)
            while queue.sync(execute: { state?.process != nil && state?.session.process.isLive == true }),
                  ContinuousClock.now < processDeadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            if queue.sync(execute: { state?.process != nil }), cleanupMaster >= 0 {
                queue.sync { _ = ioctl(cleanupMaster, Self.foregroundKill, SIGKILL) }
            }
            queue.sync { state?.finish(); state = nil }
            let ownerDeadline = ContinuousClock.now + .seconds(5)
            while queue.sync(execute: { owner != nil }), ContinuousClock.now < ownerDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let childReleased = await waitForLock(childLockFD, timeout: .milliseconds(1))
            if !childReleased, cleanupMaster >= 0 {
                queue.sync { _ = ioctl(cleanupMaster, Self.foregroundKill, SIGKILL) }
            }
            guard await waitForLock(childLockFD, timeout: .seconds(5)),
                  await waitForLock(parentLockFD, timeout: .seconds(5)) else {
                throw Failure.deadline
            }
        }
    }

    private final class Shell: @unchecked Sendable {
        let queue = DispatchQueue(label: "MuxHaven.test.owned-pty")
        let state: HostedTerminal.State
        let cleanupMaster: Int32
        let directory: URL
        let trace: TestStageTrace?
        enum Failure: Error { case deadline, descriptor }

        init(acquireMaster: @escaping (LocalProcess) -> Result<Int32?, LocalProcessError> = { $0.duplicatePrimaryDescriptor() }, trace: TestStageTrace? = nil) throws {
            self.trace = trace
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let queue = queue
            let directory = directory
            state = try queue.sync {
                let (_, changes) = AsyncStream<Void>.makeStream()
                return try HostedTerminal.State(spec: TerminalLaunchSpec(
                    executable: "/usr/bin/env",
                    arguments: ["-i", "HOME=\(directory.path)", "ZDOTDIR=\(directory.path)",
                                "PATH=/usr/bin:/bin", "TERM=xterm-256color", "PS1=V1_READY> ",
                                "PS2=", "/bin/zsh", "-f", "-i"],
                    workingDirectory: directory.path, title: "Private zsh", harness: .shell),
                    queue: queue, changes: changes, acquireMaster: acquireMaster)
            }
            let state = state
            // Duplicate the already-owned master on its terminal queue for test cleanup only.
            cleanupMaster = queue.sync {
                guard state.terminationMaster >= 0 else { return -1 }
                return fcntl(state.terminationMaster, F_DUPFD_CLOEXEC, 0)
            }
            guard cleanupMaster >= 0 else {
                trace?.failure("fixture:descriptor", Failure.descriptor)
                queue.sync { state.finish() }
                throw Failure.descriptor
            }
            trace?.mark("fixture:created")
        }

        func send(_ command: String) {
            queue.sync { state.process.send(data: Array(command.utf8)[...]) }
        }

        func ready() async throws {
            try await until(stage: "shell-ready") { self.queue.sync { self.state.preview(lines: 10).contains { $0.contains("V1_READY>") } } }
        }

        func foregroundSleep(ignoringHangup: Bool) async throws {
            trace?.mark("foreground-sleep:begin", "ignoringHangup=\(ignoringHangup)")
            try await ready()
            let shellGroup = queue.sync { tcgetpgrp(cleanupMaster) }
            guard shellGroup > 0 else {
                trace?.failure("foreground-sleep:descriptor", Failure.descriptor)
                throw Failure.descriptor
            }
            // `/bin/sh` execs sleep in the job's own process group, so the kernel's
            // executable path proves the foreground job itself is ready.
            send("\(ignoringHangup ? "trap '' HUP; " : "")/bin/sh -c 'exec /bin/sleep 100'\n")
            // Readiness evidence only; it is never used as signal authority. A loaded
            // full suite has delayed this job start past the old three-second budget,
            // so wait for the kernel-visible child within the progress bound.
            try await until(stage: "foreground-process-group", timeout: TestDeadline.progress) {
                self.queue.sync {
                    let group = tcgetpgrp(self.cleanupMaster)
                    return group > 0 && group != shellGroup
                        && Self.executablePath(of: group)?.hasSuffix("/sleep") == true
                }
            }
            trace?.mark("foreground-sleep:completed")
        }

        /// The kernel's executable path for a live process, used as readiness
        /// evidence that does not depend on echoed input or the host preview queue.
        private static func executablePath(of pid: pid_t) -> String? {
            var buffer = [CChar](repeating: 0, count: 4096)
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { return nil }
            return String(cString: buffer)
        }

        func waitForExit(timeout: Duration = .seconds(3)) async throws {
            try await until(stage: "ending", timeout: timeout) { self.queue.sync { !self.state.session.process.isLive } }
        }

        func until(stage: String = "condition", timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + timeout
            let began = ContinuousClock.now
            trace?.mark("\(stage):begin", "budget=\(timeout)")
            do {
                while !condition() {
                    guard ContinuousClock.now < deadline else { throw Failure.deadline }
                    try await Task.sleep(for: .milliseconds(5))
                }
                trace?.mark("\(stage):completed", "budget=\(timeout)")
            } catch {
                trace?.failure(stage, error, observations: ["budget=\(timeout) observed-elapsed=\(began.duration(to: .now))"])
                throw error
            }
        }

        func run(_ body: () async throws -> Void) async throws {
            trace?.mark("test-body:begin")
            do {
                try await body()
                trace?.mark("test-body:completed")
            } catch {
                trace?.failure("test-body", error)
                // Test cancellation must not interrupt cleanup of a foreground sleep 100.
                try await Task.detached { try await self.cleanup() }.value
                throw error
            }
            try await Task.detached { try await self.cleanup() }.value
        }

        func cleanup() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            let began = ContinuousClock.now
            trace?.mark("cleanup:begin", "budget=.seconds(5)")
            var exited = false
            do {
                // Retain our own PTY until the actual callback; no stale PID or process search.
                while queue.sync(execute: { state.process != nil && state.session.process.isLive }) && ContinuousClock.now < deadline {
                    queue.sync { _ = ioctl(cleanupMaster, UInt(0x20000000 | (UInt32(116) << 8) | 95), SIGKILL) }
                    try await Task.sleep(for: .milliseconds(100))
                }
                exited = queue.sync { !state.session.process.isLive || state.process == nil }
                queue.sync { state.finish() }
                queue.sync { _ = close(cleanupMaster) }
                try FileManager.default.removeItem(at: directory)
                guard exited else { throw Failure.deadline }
                trace?.mark("cleanup:completed")
            } catch {
                trace?.failure("cleanup", error, observations: ["exited=\(exited) observed-elapsed=\(began.duration(to: .now))"])
                throw error
            }
        }
    }
}
#endif
