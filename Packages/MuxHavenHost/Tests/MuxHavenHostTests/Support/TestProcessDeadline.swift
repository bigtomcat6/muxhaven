#if canImport(Darwin)
import Foundation
import Darwin

/// Test-only kernel view of one controlled child. The executable and argv come
/// from `KERN_PROCARGS2`, not from the arguments a test intended to launch, so a
/// diagnostic line identifies the process that is actually running.
struct TestProcessIdentity: Sendable {
    let executable: String
    let arguments: [String]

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
        return "exec=\(executable) argv=\(capped)"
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
        return .init(executable: executable, arguments: arguments)
    }

    static func isAlive(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}

/// Failure-only last-resort deadline for one test. Swift task cancellation
/// cannot release a synchronous `waitUntilExit` or an await that ignores
/// cancellation, so expiry instead writes the last named stage, kills only
/// still-identifiable children this test registered, and exits the helper.
///
/// This is not a synchronization primitive: a healthy test disarms it before
/// returning, and it is armed only to bound a hang that would otherwise consume
/// the whole CI job. The environment override can only shorten the default so a
/// forced-stall self-check stays bounded; it cannot extend it.
final class TestProcessDeadline: @unchecked Sendable {
    static let defaultSeconds = 120

    private struct Owned {
        let pid: pid_t
        let expectedArgument: String
    }

    private let trace: TestStageTrace
    private let seconds: Int
    private let queue = DispatchQueue(label: "MuxHaven.tests.process-deadline")
    private let lock = NSLock()
    private var owned: [Owned] = []
    private var timer: DispatchSourceTimer?
    private var disarmed = false

    init(trace: TestStageTrace, seconds: Int? = nil) {
        self.trace = trace
        let requested = seconds ?? Self.configuredSeconds()
        self.seconds = min(max(requested, 1), Self.defaultSeconds)
    }

    /// Records a child whose actual argv contains `expectedArgument`. The
    /// identity is checked again at expiry so a recycled PID is never signalled.
    func own(pid: pid_t, expectedArgument: String) {
        guard pid > 0, !expectedArgument.isEmpty, pid != getpid() else { return }
        lock.withLock {
            guard !owned.contains(where: { $0.pid == pid }) else { return }
            owned.append(Owned(pid: pid, expectedArgument: expectedArgument))
        }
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
        trace.mark("deadline:expired", "limit=\(seconds)s last-stage=\(trace.lastStage)")
        let children = lock.withLock { owned }
        for child in children { terminate(child) }
        trace.mark("deadline:exit", "status=\(EXIT_FAILURE) helper=\(getpid())")
        _exit(EXIT_FAILURE)
    }

    private func terminate(_ child: Owned) {
        let pid = child.pid
        guard pid != getpid() else { return }
        guard let identity = TestProcessIdentity.read(pid: pid) else {
            trace.mark("deadline:child", "pid=\(pid) identity=unavailable alive=\(TestProcessIdentity.isAlive(pid: pid)) action=skip")
            return
        }
        let matches = identity.arguments.contains {
            $0 == child.expectedArgument || $0.hasPrefix(child.expectedArgument + "/")
        }
        guard matches else {
            trace.mark("deadline:child", "pid=\(pid) action=skip reason=identity-mismatch expected=\(child.expectedArgument) \(identity.description)")
            return
        }
        let result = kill(pid, SIGKILL)
        let savedErrno = errno
        trace.mark("deadline:child", "pid=\(pid) action=kill signal=SIGKILL result=\(result == 0 ? "sent" : "errno=\(savedErrno)") \(identity.description)")
    }

    private static func configuredSeconds() -> Int {
        guard let raw = ProcessInfo.processInfo.environment["MUXHAVEN_TEST_PROCESS_DEADLINE_SECONDS"],
              let seconds = Int(raw), seconds > 0 else { return defaultSeconds }
        return seconds
    }
}
#endif
