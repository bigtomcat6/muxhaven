#if canImport(Darwin)
import Darwin
import Dispatch
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost

@Suite(.serialized)
struct PTYReadEOFTerminationTests {
    @Test(arguments: [false, true])
    func readEOFDoesNotPreventSafeTERMOrOwnerRelease(releaseOwner: Bool) async throws {
        let fixture = try Child(ignoringTERM: false)
        try await fixture.run {
            try await fixture.reachReadEOF()
            let start = ContinuousClock.now
            try fixture.queue.sync {
                if releaseOwner {
                    fixture.state!.finish()
                    fixture.state = nil
                } else {
                    try fixture.state!.terminate()
                    try fixture.state!.terminate()
                }
            }
            await fixture.wait(timeout: TestDeadline.progress) {
                fixture.queue.sync {
                    releaseOwner ? fixture.owner == nil : fixture.state?.session.process.isLive == false
                }
            }
            fixture.queue.sync {
                if releaseOwner { #expect(fixture.owner == nil) }
                else {
                    #expect(fixture.state?.session.process.isLive == false)
                    #expect(fixture.state?.terminationMaster == -1)
                }
            }
            print("pty-read-EOF: TERM releaseOwner=\(releaseOwner) elapsed=\(ContinuousClock.now - start)")
        }
    }

    @Test(arguments: [false, true])
    func readEOFStillRequiresPTYKILLForTERMAndHUPIgnoringChild(releaseOwner: Bool) async throws {
        let fixture = try Child(ignoringTERM: true)
        try await fixture.run {
            try await fixture.reachReadEOF()
            weak let process = fixture.queue.sync { fixture.state!.process }
            let attachment = fixture.queue.sync { fixture.state!.attach() }
            let start = ContinuousClock.now
            try fixture.queue.sync {
                if releaseOwner {
                    fixture.state!.finish()
                    fixture.state = nil
                } else {
                    try fixture.state!.terminate()
                }
            }
            try await Task.sleep(for: .milliseconds(2750))
            fixture.queue.sync {
                #expect(fixture.owner != nil)
                if !releaseOwner { #expect(fixture.state?.session.process == .terminating) }
                #expect(fixture.owner?.process.running == true)
            }
            try fixture.expectChildHoldsLock()
            await fixture.wait(timeout: .milliseconds(1350)) {
                fixture.queue.sync {
                    releaseOwner ? fixture.owner == nil : fixture.state?.process == nil
                }
            }
            let ended = ContinuousClock.now
            let elapsed = ended - start
            fixture.queue.sync {
                print("pty-read-EOF: ignored-HUP-TERM releaseOwner=\(releaseOwner) elapsed=\(elapsed) " +
                      "process-released=\(process == nil)")
                #expect(process == nil)
                if releaseOwner { #expect(fixture.owner == nil) }
                else {
                    // The dependency's final-stage deinitializer reaps asynchronously
                    // and reports no completion. Releasing the process object is not
                    // an observed child end, so the terminal stays charged.
                    #expect(fixture.state?.session.process == .terminating)
                    #expect(fixture.state?.session.process.isLive == true)
                    #expect(fixture.state?.process == nil)
                    #expect(fixture.state?.terminationMaster == -1)
                    #expect(fixture.state!.attachments.keys.contains(attachment.id) == false)
                }
            }
            #expect(elapsed >= .seconds(3.5))
            #expect(elapsed < .seconds(4.1))
            // The forced handoff above releases the process object; the actual
            // child end then belongs to SwiftTerm's deinitializer, which signals
            // on a global queue and reports no completion. Its scheduling can
            // outlast one second under suite load, so wait for the real lock
            // release under the suite's eventual-readiness bound. The fixture's
            // last-resort alarm is armed only after this child reads "go", so a
            // release observed before that alarm can only be the forced ending.
            try await fixture.acquireChildLock(timeout: TestDeadline.progress)
            let unlocked = ContinuousClock.now
            #expect(unlocked < fixture.childAlarmDeadline,
                    "The fixture's last-resort alarm ended the child, not the forced handoff")
            print("pty-read-EOF: child-lock-released releaseOwner=\(releaseOwner) after-end=\(unlocked - ended) total=\(unlocked - start)")
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in attachment.updates {} }
                group.addTask {
                    try await Task.sleep(for: .seconds(1))
                    throw Child.Failure.deadline
                }
                defer { group.cancelAll() }
                try await group.next()
            }
            if !releaseOwner {
                try fixture.queue.sync {
                    try fixture.state!.terminate()
                    try fixture.state!.resize(columns: 81, rows: 25)
                }
            }
        }
    }

    @Test func finalHandoffResynchronizesCanonicalOutputBeforeFinishingAttachments() async throws {
        let fixture = try Child(ignoringTERM: true)
        try await fixture.run {
            try await fixture.reachReadEOF()
            let start = ContinuousClock.now
            let attachment = try fixture.queue.sync {
                try fixture.state!.terminate()
                return fixture.state!.attach()
            }
            let replica = ReplicaTerminal(columns: 80, rows: 24)
            var initial = attachment.updates.makeAsyncIterator()
            if case .bytes(let bytes) = await initial.next() { replica.feed(bytes) }
            else { Issue.record("Missing initial presentation") }
            // Feed already-received canonical data shortly before handoff, before the 1 s watchdog.
            try await Task.sleep(until: start + .milliseconds(3250), clock: .continuous)
            fixture.queue.sync {
                #expect(fixture.state!.attachments[attachment.id]?.needsResync == false)
                fixture.state!.dataReceived(slice: Array("\u{1B}[?2026h\r\u{1B}[2K\u{1B}[31mfinal canonical\u{1B}[?2004h".utf8)[...])
                #expect(fixture.state!.screen.terminal.makeRenderSnapshot(scope: .full).synchronizedOutputActive)
            }
            let finalUpdates = try await withThrowingTaskGroup(of: [PresentationUpdate].self) { group in
                group.addTask {
                    var updates: [PresentationUpdate] = []
                    for await update in attachment.updates { updates.append(update) }
                    return updates
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(1))
                    throw Child.Failure.deadline
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            for update in finalUpdates {
                if case .bytes(let bytes) = update { replica.feed(bytes) }
            }
            fixture.queue.sync {
                // Final presentation is released, but no reap was observed.
                #expect(fixture.state!.session.process == .terminating)
                #expect(fixture.state!.screen.terminal.makeRenderSnapshot(scope: .full).synchronizedOutputActive)
                #expect(fixture.state!.attachments.isEmpty)
                expectConverged(fixture.state!.screen, replica, historyLines: 0)
            }
            // The lock is released by SwiftTerm's asynchronous final-stage
            // reaper, which reports no completion; wait for the actual end
            // instead of a fixed dependency-latency bound.
            try await fixture.acquireChildLock(timeout: TestDeadline.progress)
            #expect(ContinuousClock.now < fixture.childAlarmDeadline,
                    "The fixture's last-resort alarm ended the child, not the forced handoff")
        }
    }

    private final class Child: @unchecked Sendable {
        let queue = DispatchQueue(label: "MuxHaven.test.read-EOF")
        var state: HostedTerminal.State?
        weak var owner: HostedTerminal.State?
        let launched = ContinuousClock.now
        /// The fixture's last-resort child exit. It must stay later than the
        /// `TestDeadline.progress` wait that starts after the product's 3.5 s
        /// forced handoff; otherwise the alarm could release the child's lock
        /// and masquerade as the forced ending. The alarm for the lock-holding
        /// phase is armed after "go", so it never fires before `goSentAt` plus this.
        static let alarmSeconds = Int(TestDeadline.progress.components.seconds) + 15
        private var goSentAt: ContinuousClock.Instant?
        let directory: URL
        let lockFD: Int32
        var verificationMaster: Int32 = -1
        var ptyName: String?

        var childAlarmDeadline: ContinuousClock.Instant {
            (goSentAt ?? launched) + .seconds(Self.alarmSeconds)
        }

        enum Failure: Error, Equatable, Sendable { case deadline, readEOFDeadline, cleanupDeadline, descriptor, lockNotHeld, childStillHoldsLock }

        /// All cleanup facts are observed inside the detached, uncancelled
        /// cleanup task and evaluated only in the original test task.
        struct FDIdentity: Sendable, CustomStringConvertible {
            let fd: Int32
            let device: Int32
            let inode: UInt64
            let mode: UInt16

            var description: String {
                "fd=\(fd) dev=\(device) ino=\(inode) mode=\(String(mode, radix: 8))"
            }
        }

        enum CleanupStage: String, Equatable, Sendable {
            case waitOwnerRelease = "wait-owner-release"
            case finishState = "finish-state"
            case acquireChildLock = "acquire-child-lock"
            case waitPtyAliases = "wait-pty-aliases"
            case inspectPtyAliases = "inspect-pty-aliases"
            case inspectLockAliases = "inspect-lock-aliases"
            case completed
        }

        struct CleanupEvidence: Sendable {
            var stage = CleanupStage.waitOwnerRelease
            var ptyName: String?
            var verificationMaster: Int32
            var lockFD: Int32
            var verificationIdentity: FDIdentity?
            var lockIdentity: FDIdentity?
            var hostResourcesReleased = false
            var ownerReleased = false
            var ownerWaitElapsed = Duration.zero
            var hostReleasedElapsed = Duration.zero
            var childLockAcquired = false
            var childSettlementFailure: (any Error)?
            var ptyAliasesChecked = false
            var ptyAliases: [Int32] = []
            var ptyAliasIdentities: [FDIdentity?] = []
            var ptyAliasesError: (any Error)?
            var ptyWaitElapsed = Duration.zero
            var lockAliasesChecked = false
            var lockAliases: [Int32] = []
            var lockAliasIdentities: [FDIdentity?] = []
            var lockAliasesError: (any Error)?
            var verificationMasterCloseStatus = Int32.min
            var lockFDCloseStatus = Int32.min
            var directoryRemovalError: (any Error)?
            var totalElapsed = Duration.zero
            var failure: Failure?
            var unexpectedFailure: (any Error)?

            var isClean: Bool {
                failure == nil && unexpectedFailure == nil
                    && verificationIdentity != nil && lockIdentity != nil
                    && hostResourcesReleased && ownerReleased && childLockAcquired
                    && ptyAliasesChecked && ptyAliasesError == nil
                    && ptyAliases == [verificationMaster]
                    && lockAliasesChecked && lockAliasesError == nil
                    && lockAliases == [lockFD]
                    && verificationMasterCloseStatus == 0
                    && lockFDCloseStatus == 0
                    && directoryRemovalError == nil
                    && stage == .completed
            }
        }

        private static func describe(_ aliases: [Int32], _ identities: [FDIdentity?]) -> String {
            aliases.indices.map { index in
                identities.indices.contains(index)
                    ? identities[index]?.description ?? "fd=\(aliases[index]) identity=unavailable"
                    : "fd=\(aliases[index])"
            }.joined(separator: ", ")
        }

        init(ignoringTERM: Bool) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let lockPath = directory.appendingPathComponent("child.lock").path
            lockFD = open(lockPath, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
            guard lockFD >= 0 else {
                try FileManager.default.removeItem(at: directory)
                throw Failure.descriptor
            }
            let queue = queue
            do {
                state = try queue.sync {
                    let (_, changes) = AsyncStream<Void>.makeStream()
                    // The alarm survives exec and is the fixture's last-resort
                    // exit if the product never forces this owned sleep to end.
                    // It is deliberately later than TestDeadline.progress after
                    // the handoff so a lock release observed inside that bound
                    // proves the product ended the child, not the fixture. The
                    // child arms it before taking the lock, even on early failure.
                    let script = """
                    use Fcntl qw(:flock F_SETFD);
                    $SIG{HUP} = 'IGNORE';
                    \(ignoringTERM ? "$SIG{TERM} = 'IGNORE';" : "")
                    alarm \(Self.alarmSeconds);
                    my $go = <STDIN>;
                    exit unless defined($go) && $go eq "go\\n";
                    alarm \(Self.alarmSeconds);
                    open(my $lock, '+<', $ARGV[0]) or die;
                    flock($lock, LOCK_EX | LOCK_NB) or die;
                    exit unless -e $ARGV[0];
                    fcntl($lock, F_SETFD, 0) or die;
                    open(STDIN, '<', '/dev/null') or die;
                    open(STDOUT, '>', '/dev/null') or die;
                    open(STDERR, '>', '/dev/null') or die;
                    exec '/bin/sleep', '100';
                    die;
                    """
                    return try HostedTerminal.State(spec: TerminalLaunchSpec(
                        executable: "/usr/bin/perl", arguments: ["-e", script, lockPath], workingDirectory: directory.path,
                        title: "Read EOF child", harness: .shell), queue: queue, changes: changes)
                }
                // Reserve this PTY's identity so concurrent tests cannot reuse its name during leak checks.
                verificationMaster = queue.sync { fcntl(state!.terminationMaster, F_DUPFD_CLOEXEC, 0) }
                guard verificationMaster >= 0 else { throw Failure.descriptor }
            } catch {
                queue.sync { state?.finish(); state = nil }
                _ = close(lockFD)
                try FileManager.default.removeItem(at: directory)
                throw error
            }
            owner = state
            ptyName = Self.ptyName(verificationMaster)
            #expect(ptyName != nil)
        }

        /// Read the observed descriptor identity without changing its state.
        private static func identity(of fd: Int32) -> FDIdentity? {
            var value = stat()
            guard fstat(fd, &value) == 0 else { return nil }
            return FDIdentity(fd: fd, device: value.st_dev,
                              inode: UInt64(value.st_ino), mode: value.st_mode)
        }

        func reachReadEOF() async throws {
            goSentAt = ContinuousClock.now
            queue.sync {
                #expect(state!.terminationMaster >= 0)
                #expect(fcntl(state!.terminationMaster, F_GETFD) & FD_CLOEXEC != 0)
                state!.process.send(data: Array("go\n".utf8)[...])
            }
            await wait(timeout: TestDeadline.progress) { self.queue.sync { self.state!.process.childfd == -1 } }
            try queue.sync {
                guard state!.process.childfd == -1 else { throw Failure.readEOFDeadline }
                #expect(state!.process.running)
                #expect(state!.session.process == .running)
                #expect(fcntl(state!.terminationMaster, F_GETFD) >= 0)
                print("pty-read-EOF: pre-termination childfd=-1 running=\(state!.process.running) " +
                       "owned-master-open=true elapsed=\(ContinuousClock.now - launched)")
            }
            try expectChildHoldsLock()
        }

        func expectChildHoldsLock() throws {
            let result = flock(lockFD, LOCK_EX | LOCK_NB)
            let failure = errno
            if result == 0 { _ = flock(lockFD, LOCK_UN) }
            #expect(result == -1 && failure == EWOULDBLOCK, "Live EOF child must exclusively hold the test's lock")
            guard result == -1 && failure == EWOULDBLOCK else { throw Failure.lockNotHeld }
            print("pty-read-EOF: child-lock-held=true")
        }

        func acquireChildLock(timeout: Duration) async throws {
            var deadline: ContinuousClock.Instant?
            while flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK else { throw Failure.descriptor }
                let now = ContinuousClock.now
                let bound = deadline ?? now + timeout
                deadline = bound
                guard now < bound else { throw Failure.childStillHoldsLock }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func wait(timeout: Duration, _ condition: () -> Bool) async {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        func run(_ body: () async throws -> Void) async throws {
            let bodyFailure: (any Error)?
            do {
                try await body()
                bodyFailure = nil
            } catch {
                bodyFailure = error
            }
            // Cleanup must survive test cancellation, so it stays detached and
            // uncancelled. It only observes and returns structured evidence;
            // every assertion is evaluated in the original test context below.
            let evidence = await Task.detached { await self.cleanup() }.value
            do {
                try Self.verify(evidence, directory: directory)
            } catch {
                guard let bodyFailure else { throw error }
                Issue.record("Fixture cleanup failed after \(bodyFailure): \(error)")
            }
            if let bodyFailure { throw bodyFailure }
        }

        /// Records the observed cleanup facts in the original test task. A
        /// cleanup stage that previously threw still throws; condition
        /// failures stay recorded issues with the actual aliases and stage.
        static func verify(_ evidence: CleanupEvidence, directory: URL) throws {
            let elapsed = "elapsed=\(evidence.totalElapsed)"
            // The defer-time conditions were recorded on every original path,
            // including a cleanup error, so they are checked before any throw.
            if evidence.verificationMasterCloseStatus != 0 {
                let message = "Owned PTY reservation close failed: status=\(evidence.verificationMasterCloseStatus) "
                    + "reservation=\(evidence.verificationIdentity?.description ?? "missing") \(elapsed)"
                Issue.record(Comment(rawValue: message))
            }
            if evidence.lockFDCloseStatus != 0 {
                let message = "Owned lock descriptor close failed: status=\(evidence.lockFDCloseStatus) "
                    + "lock=\(evidence.lockIdentity?.description ?? "missing") \(elapsed)"
                Issue.record(Comment(rawValue: message))
            }
            if let error = evidence.directoryRemovalError {
                Issue.record(Comment(rawValue: "Owned fixture directory removal failed at \(directory.path): \(error)"))
            }
            if evidence.hostResourcesReleased {
                print("pty-read-EOF: host-resources-released=true elapsed=\(evidence.hostReleasedElapsed)")
                let message = "The fixture still owns the HostedTerminal state; stage=\(evidence.stage.rawValue) "
                    + "owner-wait=\(evidence.ownerWaitElapsed) \(elapsed)"
                #expect(evidence.ownerReleased, Comment(rawValue: message))
            }
            if let error = evidence.ptyAliasesError {
                let message = "PTY alias inspection failed at stage \(evidence.stage.rawValue): \(error); "
                    + "reservation=\(evidence.verificationIdentity?.description ?? "missing") "
                    + "lock=\(evidence.lockIdentity?.description ?? "missing") \(elapsed)"
                Issue.record(Comment(rawValue: message))
            } else if evidence.ptyAliasesChecked {
                let expected = evidence.verificationIdentity?.description ?? "fd=\(evidence.verificationMaster)"
                let observed = Self.describe(evidence.ptyAliases, evidence.ptyAliasIdentities)
                let message = "Only the test's PTY identity reservation may remain; stage=\(evidence.stage.rawValue) "
                    + "observed=[\(observed)] expected=[\(expected)] pty=\(evidence.ptyName ?? "unknown") "
                    + "wait=\(evidence.ptyWaitElapsed) \(elapsed)"
                #expect(evidence.ptyAliases == [evidence.verificationMaster], Comment(rawValue: message))
            }
            if evidence.lockAliasesChecked {
                let expected = evidence.lockIdentity?.description ?? "fd=\(evidence.lockFD)"
                let observed = Self.describe(evidence.lockAliases, evidence.lockAliasIdentities)
                let message = "Only the test's close-on-exec lock descriptor may remain; " +
                    "stage=\(evidence.stage.rawValue) observed=[\(observed)] expected=[\(expected)] \(elapsed)"
                #expect(evidence.lockAliases == [evidence.lockFD], Comment(rawValue: message))
            }
            if evidence.isClean {
                let reservation = evidence.verificationIdentity?.description ?? "fd=\(evidence.verificationMaster)"
                let lock = evidence.lockIdentity?.description ?? "fd=\(evidence.lockFD)"
                print("pty-read-EOF: no-leaked-PTY-or-lock-descriptors=true " +
                      "reservation=\(reservation) lock=\(lock) elapsed=\(evidence.totalElapsed)")
            }
            if let error = evidence.childSettlementFailure {
                let message = "Child lock was not acquired during fixture settlement: \(error); " +
                    "stage=\(evidence.stage.rawValue) \(elapsed)"
                Issue.record(Comment(rawValue: message))
            }
            if let failure = evidence.failure {
                print("pty-read-EOF: cleanup-failed stage=\(evidence.stage.rawValue) error=\(failure) " +
                      "owner-wait=\(evidence.ownerWaitElapsed) pty-wait=\(evidence.ptyWaitElapsed) " +
                      "reservation=\(evidence.verificationIdentity?.description ?? "missing") " +
                      "lock=\(evidence.lockIdentity?.description ?? "missing") \(elapsed)")
                throw failure
            }
            if let error = evidence.unexpectedFailure {
                print("pty-read-EOF: cleanup-failed stage=\(evidence.stage.rawValue) error=\(error) " +
                      "owner-wait=\(evidence.ownerWaitElapsed) pty-wait=\(evidence.ptyWaitElapsed) " +
                      "reservation=\(evidence.verificationIdentity?.description ?? "missing") " +
                      "lock=\(evidence.lockIdentity?.description ?? "missing") \(elapsed)")
                throw error
            }
            // The original descriptor-enumeration call was unguarded; a failure
            // there threw instead of recording a condition issue.
            if let error = evidence.lockAliasesError {
                print("pty-read-EOF: cleanup-failed stage=\(evidence.stage.rawValue) error=\(error) " +
                      "owner-wait=\(evidence.ownerWaitElapsed) pty-wait=\(evidence.ptyWaitElapsed) " +
                      "reservation=\(evidence.verificationIdentity?.description ?? "missing") " +
                      "lock=\(evidence.lockIdentity?.description ?? "missing") \(elapsed)")
                throw error
            }
        }

        /// Observes without asserting; owned descriptors are closed exactly
        /// once here, after all identity evidence and aliases were captured.
        func cleanup() async -> CleanupEvidence {
            let started = ContinuousClock.now
            var evidence = CleanupEvidence(verificationMaster: verificationMaster, lockFD: lockFD)
            evidence.ptyName = ptyName
            evidence.verificationIdentity = Self.identity(of: verificationMaster)
            evidence.lockIdentity = Self.identity(of: lockFD)
            // Wait for callback cleanup or final-stage handoff to the dependency reaper.
            await wait(timeout: .seconds(10)) {
                self.queue.sync { self.owner == nil || self.owner?.terminationMaster == -1 }
            }
            evidence.ownerWaitElapsed = ContinuousClock.now - started
            evidence.stage = .finishState
            let observed = queue.sync {
                let resourcesReleased = owner == nil || owner?.terminationMaster == -1
                state?.finish()
                state = nil
                return (resourcesReleased, owner == nil)
            }
            evidence.hostResourcesReleased = observed.0
            evidence.ownerReleased = observed.1
            guard evidence.hostResourcesReleased else {
                evidence.failure = .cleanupDeadline
                return await finalize(evidence)
            }
            evidence.hostReleasedElapsed = ContinuousClock.now - launched
            // The first post-end lock check is evidence, not cleanup settlement.
            evidence.stage = .acquireChildLock
            do {
                try await acquireChildLock(timeout: .seconds(10))
                evidence.childLockAcquired = true
            } catch let failure as Failure {
                evidence.failure = failure
                return await finalize(evidence)
            } catch {
                evidence.unexpectedFailure = error
                return await finalize(evidence)
            }
            evidence.stage = .waitPtyAliases
            let ptyWaitStart = ContinuousClock.now
            // SwiftTerm closes its write-side DispatchIO on the writer queue after
            // child exit; its duplicated master can outlive the reap callback by
            // more than a second under load. Wait for that actual close, and only a
            // leaked alias ever reaches the progress bound.
            await wait(timeout: TestDeadline.progress) { (try? self.ptyAliases()) == [self.verificationMaster] }
            evidence.ptyWaitElapsed = ContinuousClock.now - ptyWaitStart
            evidence.stage = .inspectPtyAliases
            do {
                evidence.ptyAliases = try ptyAliases()
                evidence.ptyAliasIdentities = evidence.ptyAliases.map(Self.identity(of:))
                evidence.ptyAliasesChecked = true
            } catch {
                evidence.ptyAliasesError = error
            }
            // The original expectation recorded an alias-inspection error and
            // continued into the lock descriptor check.
            evidence.stage = .inspectLockAliases
            guard let lockIdentity = evidence.lockIdentity else {
                evidence.failure = .descriptor
                return await finalize(evidence)
            }
            do {
                let descriptors = try descriptors()
                evidence.lockAliases = descriptors.filter { fd in
                    guard let identity = Self.identity(of: fd) else { return false }
                    return identity.device == lockIdentity.device && identity.inode == lockIdentity.inode
                }
                evidence.lockAliasIdentities = evidence.lockAliases.map(Self.identity(of:))
                evidence.lockAliasesChecked = true
            } catch {
                evidence.lockAliasesError = error
                return await finalize(evidence)
            }
            evidence.stage = .completed
            return await finalize(evidence)
        }

        /// Every cleanup path settles the child lock before releasing the fixture.
        private func finalize(_ observed: CleanupEvidence) async -> CleanupEvidence {
            var evidence = observed
            if !evidence.childLockAcquired {
                // Read EOF can remove the Darwin foreground group; a successful
                // TIOCSIG would not prove delivery. A busy lock proves the alarm
                // was already armed, so allow its full duration plus exit grace.
                do {
                    try await acquireChildLock(timeout: .seconds(Self.alarmSeconds + 5))
                    evidence.childLockAcquired = true
                } catch {
                    evidence.childSettlementFailure = error
                }
            }
            // Unlink while holding the lock so a late starter cannot take it over.
            evidence.verificationMasterCloseStatus = close(verificationMaster)
            do { try FileManager.default.removeItem(at: directory) }
            catch { evidence.directoryRemovalError = error }
            evidence.lockFDCloseStatus = close(lockFD)
            evidence.totalElapsed = ContinuousClock.now - launched
            return evidence
        }

        private func descriptors() throws -> [Int32] {
            try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").compactMap(Int32.init)
        }

        private func ptyAliases() throws -> [Int32] {
            guard let ptyName else { return [] }
            return try descriptors().filter { Self.ptyName($0) == ptyName }
        }

        private static func ptyName(_ fd: Int32) -> String? {
            var name = [CChar](repeating: 0, count: 128)
            guard ioctl(fd, TIOCPTYGNAME, &name) == 0 else { return nil }
            return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }
}
#endif
