#if canImport(Darwin)
import Foundation
import Darwin

/// Test-only kernel view of one controlled child. The executable and argv come
/// from `KERN_PROCARGS2`, not from the arguments a test intended to launch, so a
/// diagnostic line identifies the process that is actually running.
struct TestProcessIdentity: Sendable {
    let executable: String
    let arguments: [String]
    let parent: pid_t?

    var description: String {
        let encoded: String
        if let data = try? JSONEncoder().encode(arguments),
           let json = String(data: data, encoding: .utf8) {
            encoded = json
        } else {
            encoded = "unavailable"
        }
        let capped = encoded.count > 4096
            ? String(encoded.prefix(4096)) + "...(truncated; \(encoded.count) characters)"
            : encoded
        return "exec=\(executable) ppid=\(parent.map(String.init) ?? "unavailable") argv=\(capped)"
    }

    static func read(pid: pid_t) -> TestProcessIdentity? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        let query = mib.withUnsafeMutableBufferPointer {
            sysctl($0.baseAddress, u_int($0.count), nil, &size, nil, 0)
        }
        guard query == 0, size > MemoryLayout<Int32>.size, size <= 1 << 20 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        var actual = size
        let result = buffer.withUnsafeMutableBytes { raw in
            mib.withUnsafeMutableBufferPointer {
                sysctl($0.baseAddress, u_int($0.count), raw.baseAddress, &actual, nil, 0)
            }
        }
        guard result == 0 else { return nil }
        let count = min(actual, buffer.count)
        guard count > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(UInt32(buffer[0])
            | UInt32(buffer[1]) << 8
            | UInt32(buffer[2]) << 16
            | UInt32(buffer[3]) << 24)
        guard argc > 0, argc < 4096 else { return nil }

        var offset = MemoryLayout<Int32>.size
        let executableStart = offset
        while offset < count, buffer[offset] != 0 { offset += 1 }
        guard offset < count else { return nil }
        let executable = String(decoding: buffer[executableStart..<offset], as: UTF8.self)
        offset += 1
        // macOS leaves a run of NUL padding between the executable path and
        // argv[0]; the first non-NUL byte starts the first argument.
        while offset < count, buffer[offset] == 0 { offset += 1 }

        var arguments: [String] = []
        for _ in 0..<argc {
            guard offset < count else { break }
            let start = offset
            while offset < count, buffer[offset] != 0 { offset += 1 }
            arguments.append(String(decoding: buffer[start..<offset], as: UTF8.self))
            offset += 1
        }
        var bsd = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize)
        return .init(executable: executable, arguments: arguments,
                     parent: read == bsdSize ? pid_t(bsd.pbi_ppid) : nil)
    }
}

/// Failure-only last-resort deadline for one test. A synchronous
/// `waitUntilExit` or an await that ignores cancellation cannot be released by
/// Swift Testing, so expiry fails the shared helper immediately. That is
/// deliberate: a timed-out case fails the whole run and later cases in the same
/// helper do not start. A healthy run disarms the timer before returning, so
/// ordinary filtering, serial ordering, scope and assertions are unchanged.
///
/// The final path is independent of diagnostics. It takes no trace lock,
/// performs no stderr write and inspects or signals no child. A separate queue
/// gets a short finite head start to flush the last stage, then `_exit` runs
/// even if that best-effort write is blocked on a full pipe. Fixture processes
/// watch the helper's own lifetime lock, so the helper does not need to find,
/// identify or kill them here.
///
/// 540 s is a test-only observation window, not a CI timeout: the unchanged CI
/// sampler still reports every 150 s and its historical first usable sample at
/// ~468 s, so at least three samples remain available before the helper fails.
final class TestProcessDeadline: @unchecked Sendable {
    static let defaultSeconds = 540

    private let trace: TestStageTrace
    private let seconds: Int
    private let queue = DispatchQueue(label: "MuxHaven.tests.process-deadline")
    private static let diagnosticQueue = DispatchQueue(label: "MuxHaven.tests.process-deadline.diagnostics")
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var disarmed = false

    init(trace: TestStageTrace, seconds: Int? = nil) {
        self.trace = trace
        let requested = seconds ?? Self.configuredSeconds()
        self.seconds = min(max(requested, 1), Self.defaultSeconds)
    }

    func arm() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(seconds), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.expire() }
        let shouldArm = lock.withLock { () -> Bool in
            guard self.timer == nil, !disarmed else { return false }
            self.timer = timer
            return true
        }
        if shouldArm { timer.resume() } else { timer.cancel() }
    }

    func disarm() {
        let timer = lock.withLock { () -> DispatchSourceTimer? in
            disarmed = true
            let timer = self.timer
            self.timer = nil
            return timer
        }
        timer?.setEventHandler {}
        timer?.cancel()
    }

    deinit {
        timer?.setEventHandler {}
        timer?.cancel()
    }

    private func expire() {
        guard lock.withLock({ !disarmed }) else { return }
        let trace = self.trace
        let seconds = self.seconds
        let flushed = DispatchSemaphore(value: 0)
        Self.diagnosticQueue.async {
            trace.mark("deadline:expired", "limit=\(seconds)s last-stage=\(trace.lastStage)")
            trace.mark("deadline:exit", "status=\(EXIT_FAILURE) helper=\(getpid())")
            flushed.signal()
        }
        // A brief bounded diagnostic grace is not synchronization for the test:
        // a healthy run disarms the timer and never reaches this path. Expiry
        // must not wait on trace state, a full stderr pipe or child inspection.
        _ = flushed.wait(timeout: .now() + .milliseconds(250))
        _exit(EXIT_FAILURE)
    }

    private static func configuredSeconds() -> Int {
        guard let raw = ProcessInfo.processInfo.environment["MUXHAVEN_TEST_PROCESS_DEADLINE_SECONDS"],
              let seconds = Int(raw), seconds > 0 else { return defaultSeconds }
        return seconds
    }
}
#endif
