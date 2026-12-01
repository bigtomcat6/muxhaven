import Foundation
#if canImport(IOKit)
import IOKit.pwr_mgt
#endif
import MuxHavenCore

/// The process-wide idle-sleep assertion. Tests replace this external boundary only.
protocol IdleSleepAsserting: Sendable {
    /// Returns false when the system rejects the request; nothing is held then.
    func acquire(reason: String) -> Bool
    func release()
}

#if canImport(IOKit)
/// Owns at most one IOPM assertion for this Host process.
final class SystemIdleSleepAssertion: IdleSleepAsserting, @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: IOPMAssertionID?

    func acquire(reason: String) -> Bool {
        lock.withLock {
            guard identifier == nil else { return true }
            var created: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &created)
            guard result == kIOReturnSuccess else { return false }
            identifier = created
            return true
        }
    }

    func release() {
        lock.withLock {
            guard let identifier else { return }
            IOPMAssertionRelease(identifier)
            self.identifier = nil
        }
    }
}
#else
final class SystemIdleSleepAssertion: IdleSleepAsserting, @unchecked Sendable {
    func acquire(reason: String) -> Bool { false }
    func release() {}
}
#endif

/// Keeps the Host's single prevent-idle-sleep assertion in step with the
/// catalogue's current activity. The Host owns it so work continues to keep the
/// Mac awake after the GUI quits. All mutable state is guarded by `lock`; the
/// assertion boundary and the shared-preference read never call back into this
/// object. The owner snapshot runs outside the lock.
public final class KeepAwakeController: @unchecked Sendable {
    static let graceInterval: Duration = .seconds(60)
    private static let pollInterval: TimeInterval = 1

    private let lock = NSLock()
    private let assertions: any IdleSleepAsserting
    private let preferences: PreferencesStore?
    private let currentSessions: @Sendable () async -> [TerminalSession]
    private let reason: String
    private let queue = DispatchQueue(label: "MuxHaven.keep-awake")
    private var timer: DispatchSourceTimer?
    private var working = false
    private var holding = false
    private var releaseAt: ContinuousClock.Instant?
    private var stopped = false
    private var lastKnownEnabled = Preferences().preventIdleSleep
    private enum GraceCheck { case idle, pending, superseded }
    private var graceCheck = GraceCheck.idle

    public convenience init(preferences: PreferencesStore,
                            sessions: @escaping @Sendable () async -> [TerminalSession],
                            reason: String) {
        self.init(assertions: SystemIdleSleepAssertion(), preferences: preferences,
                  sessions: sessions, reason: reason)
    }

    init(assertions: any IdleSleepAsserting, preferences: PreferencesStore? = nil,
         sessions: @escaping @Sendable () async -> [TerminalSession], reason: String) {
        self.assertions = assertions
        self.preferences = preferences
        self.currentSessions = sessions
        self.reason = reason
    }

    deinit { shutdown() }

    /// Feeds the Host's latest catalogue. The production Host calls this for every
    /// `sessionUpdates` snapshot.
    public func update(sessions: [TerminalSession]) {
        update(sessions: sessions, at: ContinuousClock.now)
    }

    /// Consumes the Host catalogue for this Host's lifetime and releases the
    /// assertion when the stream ends, including an ordinary Host shutdown.
    public func run(_ sessions: AsyncStream<[TerminalSession]>) async {
        for await snapshot in sessions {
            update(sessions: snapshot)
        }
        shutdown()
    }

    /// Releases the assertion and stops polling. Safe to call repeatedly.
    public func shutdown() {
        lock.withLock {
            stopped = true
            working = false
            releaseAt = nil
            graceCheck = .idle
            releaseAssertion()
            stopTimer()
        }
    }

    func update(sessions: [TerminalSession], at now: ContinuousClock.Instant) {
        let anyWorking = sessions.contains(where: Self.keepsSystemAwake)
        lock.withLock {
            guard !stopped else { return }
            if graceCheck == .pending { graceCheck = .superseded }
            apply(working: anyWorking, enabled: currentEnabled(), at: now)
        }
    }

    /// The production timer re-reads the shared preference while the Host still
    /// has work to protect, so turning the setting off does not wait for grace.
    /// At grace expiry it reads the Host's current catalogue rather than trusting
    /// the last coalesced stream snapshot, which may not include resumed work yet.
    func tick(at now: ContinuousClock.Instant) async {
        let expired: ContinuousClock.Instant? = lock.withLock {
            guard !stopped, working || holding else { return nil }
            apply(working: working, enabled: currentEnabled(), at: now)
            guard let deadline = releaseAt, now >= deadline, graceCheck == .idle else { return nil }
            graceCheck = .pending
            return deadline
        }
        guard let expired else { return }

        let anyWorking = await currentSessions().contains(where: Self.keepsSystemAwake)
        lock.withLock {
            defer { graceCheck = .idle }
            // Even an idle catalogue update can supersede the read without changing the deadline.
            guard graceCheck == .pending, releaseAt == expired else { return }
            if !anyWorking {
                releaseAt = nil
                releaseAssertion()
            }
            apply(working: anyWorking, enabled: currentEnabled(), at: now)
        }
    }

    /// Missing preferences keep the default-on legacy result. A failed read retains
    /// the last known value so an atomic write racing this poll cannot briefly turn
    /// the assertion back on after the user turned it off.
    private func currentEnabled() -> Bool {
        if let preferences {
            switch preferences.loadResult() {
            case .loaded(let loaded): lastKnownEnabled = loaded.preventIdleSleep
            case .missing: lastKnownEnabled = Preferences().preventIdleSleep
            case .failed: break
            }
        }
        return lastKnownEnabled
    }

    private func apply(working nextWorking: Bool, enabled: Bool, at now: ContinuousClock.Instant) {
        working = nextWorking
        guard enabled else {
            releaseAt = nil
            releaseAssertion()
            updateTimer()
            return
        }
        if nextWorking {
            releaseAt = nil
            if !holding { holding = assertions.acquire(reason: reason) }
        } else if holding, releaseAt == nil {
            releaseAt = now + Self.graceInterval
        }
        updateTimer()
    }

    /// Working or retrying keeps the agent's turn active. Waiting for the user,
    /// a finished or ended harness, and lost monitoring never do.
    private static func keepsSystemAwake(_ session: TerminalSession) -> Bool {
        guard session.process.isLive else { return false }
        switch StatusLabel.label(for: session) {
        case .working, .retrying: return true
        default: return false
        }
    }

    private func releaseAssertion() {
        guard holding else { return }
        assertions.release()
        holding = false
    }

    private func updateTimer() {
        guard working || holding else {
            stopTimer()
            return
        }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval,
                       leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            Task { [weak self] in await self?.tick(at: ContinuousClock.now) }
        }
        self.timer = timer
        timer.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }
}
