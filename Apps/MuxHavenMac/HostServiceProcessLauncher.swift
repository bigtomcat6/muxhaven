#if os(macOS)
import Darwin
import Foundation
import MuxHavenHost

/// Launches exactly one published support executable in a suspended state,
/// authenticates the code the child actually loaded, and only then resumes it.
/// This process boundary owns the child's pipes, signals, deadline, cancellation
/// and wait status; no Foundation process object or second reaper participates.
enum HostServiceProcessLauncher {
    struct Hooks: Sendable {
        var afterTreeCheckBeforeSpawn: (@Sendable () async throws -> Void)?
        var afterSpawnBeforeValidation: (@Sendable (pid_t) async throws -> Void)?
        /// Permanent test seam at the final cancellation/resume boundary. The
        /// operation must consult the single child-owner state after this hook;
        /// cancelling here must never send SIGCONT.
        var afterValidationBeforeResumeDecision: (@Sendable () async throws -> Void)?
        var afterResume: (@Sendable (pid_t) async throws -> Void)?

        init(afterTreeCheckBeforeSpawn: (@Sendable () async throws -> Void)? = nil,
             afterSpawnBeforeValidation: (@Sendable (pid_t) async throws -> Void)? = nil,
             afterValidationBeforeResumeDecision: (@Sendable () async throws -> Void)? = nil,
             afterResume: (@Sendable (pid_t) async throws -> Void)? = nil) {
            self.afterTreeCheckBeforeSpawn = afterTreeCheckBeforeSpawn
            self.afterSpawnBeforeValidation = afterSpawnBeforeValidation
            self.afterValidationBeforeResumeDecision = afterValidationBeforeResumeDecision
            self.afterResume = afterResume
        }
    }

    static let retainedOutputLimit = 1_048_576

    static func run(executable: URL,
                    arguments: [String],
                    identity: HostRuntimeTreeIdentity,
                    expectedHostExecutable: HostCodeSignatureTrust,
                    expectedHostIdentity: HostExecutableCodeIdentity,
                    timeout: Duration,
                    hooks: Hooks = Hooks()) async throws -> HostServiceProcessResult {
        try Task.checkCancellation()
        guard executable.isFileURL, executable.path.hasPrefix("/"),
              !arguments.contains(where: { $0.contains("\0") }) else {
            throw HostRuntimeDeploymentError.invalidBundle
        }
        guard expectedHostIdentity.isWellFormed else {
            throw HostRuntimeDeploymentError.invalidSignature
        }

        let app = executable
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        guard try HostRuntimeTreeIdentity.capture(app) == identity else {
            throw HostRuntimeDeploymentError.changedDuringStaging
        }
        if let hook = hooks.afterTreeCheckBeforeSpawn { try await hook() }

        let deadline = ContinuousClock.now + timeout
        var outRead: Int32 = -1
        var outWrite: Int32 = -1
        var errRead: Int32 = -1
        var errWrite: Int32 = -1
        defer {
            if outRead >= 0 { _ = Darwin.close(outRead) }
            if outWrite >= 0 { _ = Darwin.close(outWrite) }
            if errRead >= 0 { _ = Darwin.close(errRead) }
            if errWrite >= 0 { _ = Darwin.close(errWrite) }
        }
        guard makePipe(readEnd: &outRead, writeEnd: &outWrite),
              makePipe(readEnd: &errRead, writeEnd: &errWrite) else {
            throw HostRuntimeDeploymentError.serviceFailed
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw HostRuntimeDeploymentError.serviceFailed
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw HostRuntimeDeploymentError.serviceFailed
        }
        defer { posix_spawnattr_destroy(&attributes) }

        func addAction(_ status: Int32) throws {
            guard status == 0 else { throw HostRuntimeDeploymentError.serviceFailed }
        }
        try addAction(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null",
                                                       O_RDONLY, 0))
        try addAction(posix_spawn_file_actions_adddup2(&actions, outWrite, STDOUT_FILENO))
        try addAction(posix_spawn_file_actions_adddup2(&actions, errWrite, STDERR_FILENO))
        try addAction(posix_spawn_file_actions_addclose(&actions, outRead))
        try addAction(posix_spawn_file_actions_addclose(&actions, errRead))
        if outWrite != STDOUT_FILENO {
            try addAction(posix_spawn_file_actions_addclose(&actions, outWrite))
        }
        if errWrite != STDERR_FILENO {
            try addAction(posix_spawn_file_actions_addclose(&actions, errWrite))
        }

        let flags = Int16(POSIX_SPAWN_START_SUSPENDED) | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0 else {
            throw HostRuntimeDeploymentError.serviceFailed
        }

        let argumentPointers: [UnsafeMutablePointer<CChar>?] =
            ([executable.path] + arguments).map { strdup($0) } + [nil]
        defer { for pointer in argumentPointers { free(pointer) } }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        let environmentPointers: [UnsafeMutablePointer<CChar>?] =
            environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in environmentPointers { free(pointer) } }
        guard argumentPointers.dropLast().allSatisfy({ $0 != nil }),
              environmentPointers.dropLast().allSatisfy({ $0 != nil }) else {
            throw HostRuntimeDeploymentError.serviceFailed
        }

        var pid: pid_t = 0
        let spawnStatus = executable.path.withCString { path in
            argumentPointers.withUnsafeBufferPointer { argv in
                environmentPointers.withUnsafeBufferPointer { envp in
                    posix_spawn(&pid, path, &actions, &attributes,
                                UnsafeMutablePointer(mutating: argv.baseAddress),
                                UnsafeMutablePointer(mutating: envp.baseAddress))
                }
            }
        }
        closeDescriptor(&outWrite)
        closeDescriptor(&errWrite)
        guard spawnStatus == 0, pid > 0 else {
            throw HostRuntimeDeploymentError.serviceFailed
        }

        let child = OwnedChild(pid: pid)
        var stdoutTask: Task<Data, Never>?
        var stderrTask: Task<Data, Never>?
        do {
            if let hook = hooks.afterSpawnBeforeValidation { try await hook(pid) }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw HostRuntimeDeploymentError.timedOut
            }
            do {
                try HostCodeSignatureVerifier.validateDynamicExecutable(
                    pid: pid,
                    expected: expectedHostExecutable,
                    identity: expectedHostIdentity)
            } catch {
                throw HostRuntimeDeploymentError.invalidSignature
            }
            try Task.checkCancellation()
            if let hook = hooks.afterValidationBeforeResumeDecision { try await hook() }

            // Cancellation and the final resume decision share the child owner's
            // lock. A cancellation handler that gets the lock first makes the
            // decision refuse SIGCONT; one that arrives after a successful resume
            // is observed by the bounded supervision below and terminates the
            // already-resumed child. There is no unlock/check/resume gap.
            let resumed = try await withTaskCancellationHandler {
                try child.resumeIfAllowed(deadline: deadline, isCancelled: Task.isCancelled)
            } onCancel: {
                child.requestCancellation()
            }
            guard resumed else { throw CancellationError() }

            let readingOut = outRead
            let readingErr = errRead
            outRead = -1
            errRead = -1
            stdoutTask = Task.detached(priority: .utility) { await drain(readingOut) }
            stderrTask = Task.detached(priority: .utility) { await drain(readingErr) }

            if let hook = hooks.afterResume { try await hook(pid) }

            while true {
                switch child.poll() {
                case .exited(let status):
                    let standardOutput = await stdoutTask?.value ?? Data()
                    let standardError = await stderrTask?.value ?? Data()
                    return HostServiceProcessResult(
                        status: exitStatus(status),
                        standardOutput: String(decoding: standardOutput, as: UTF8.self),
                        standardError: String(decoding: standardError, as: UTF8.self))
                case .running:
                    break
                case .failed:
                    throw HostRuntimeDeploymentError.serviceFailed
                }
                if Task.isCancelled { throw CancellationError() }
                if ContinuousClock.now >= deadline {
                    throw HostRuntimeDeploymentError.timedOut
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        } catch {
            child.terminateAfterFailure()
            if let stdoutTask { _ = await stdoutTask.value }
            if let stderrTask { _ = await stderrTask.value }
            throw error
        }
    }

    private enum PollResult {
        case exited(Int32)
        case running
        case failed
    }

    /// The single owner of this child's PID, signals, resume/cancel decision and
    /// wait status. All mutable state is protected by `lock`; `waitpid` is only
    /// called while holding it. The class is `@unchecked Sendable` solely so the
    /// task cancellation handler can request cancellation; the lock is the
    /// synchronization invariant and there is no second reaper.
    private final class OwnedChild: @unchecked Sendable {
        let pid: pid_t
        private let lock = NSLock()
        private var reaped = false
        private var resumed = false
        private var cancellationRequested = false

        init(pid: pid_t) {
            self.pid = pid
        }

        func requestCancellation() {
            lock.lock()
            defer { lock.unlock() }
            cancellationRequested = true
        }

        /// Returns false only when cancellation won the serialized decision.
        /// Returns a thrown timeout or spawn failure without resuming.
        func resumeIfAllowed(deadline: ContinuousClock.Instant, isCancelled: Bool) throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !reaped else { throw HostRuntimeDeploymentError.serviceFailed }
            guard !cancellationRequested, !isCancelled else { return false }
            guard ContinuousClock.now < deadline else {
                throw HostRuntimeDeploymentError.timedOut
            }
            guard Darwin.kill(pid, SIGCONT) == 0 else {
                throw HostRuntimeDeploymentError.serviceFailed
            }
            resumed = true
            return true
        }

        func poll() -> PollResult {
            lock.lock()
            defer { lock.unlock() }
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                reaped = true
                return .exited(status)
            }
            if result == 0 || errno == EINTR { return .running }
            if errno == ECHILD { reaped = true }
            return .failed
        }

        /// Kills without SIGCONT when cancellation/validation/deadline wins
        /// before resume; after a successful resume it uses bounded SIGTERM
        /// escalation. Either path reaps through this owner.
        func terminateAfterFailure() {
            lock.lock()
            defer { lock.unlock() }
            guard !reaped else { return }
            if resumed {
                terminateAfterResumeLocked()
            } else {
                killAndReapLocked()
            }
        }

        private func killAndReapLocked() {
            _ = Darwin.kill(pid, SIGKILL)
            reapBlockingLocked()
        }

        private func terminateAfterResumeLocked() {
            _ = Darwin.kill(pid, SIGTERM)
            let graceDeadline = ContinuousClock.now + .seconds(2)
            while !reaped, ContinuousClock.now < graceDeadline {
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid {
                    reaped = true
                    return
                }
                if result == -1, errno == ECHILD {
                    reaped = true
                    return
                }
                if result == 0 || errno == EINTR {
                    usleep(25_000)
                    continue
                }
                break
            }
            if !reaped { _ = Darwin.kill(pid, SIGKILL) }
            reapBlockingLocked()
        }

        private func reapBlockingLocked() {
            guard !reaped else { return }
            var status: Int32 = 0
            while true {
                let result = waitpid(pid, &status, 0)
                if result == pid { break }
                if result == -1, errno == EINTR { continue }
                break
            }
            reaped = true
        }
    }

    private static func makePipe(readEnd: inout Int32, writeEnd: inout Int32) -> Bool {
        var descriptors: [Int32] = [0, 0]
        guard descriptors.withUnsafeMutableBufferPointer({ pipe($0.baseAddress) }) == 0 else {
            return false
        }
        readEnd = descriptors[0]
        writeEnd = descriptors[1]
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)
        return true
    }

    private static func closeDescriptor(_ descriptor: inout Int32) {
        guard descriptor >= 0 else { return }
        _ = Darwin.close(descriptor)
        descriptor = -1
    }

    private static func drain(_ descriptor: Int32) async -> Data {
        await Task.detached(priority: .utility) {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            defer { _ = Darwin.close(descriptor) }
            while true {
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(descriptor, $0.baseAddress, $0.count)
                }
                if count > 0 {
                    let remaining = retainedOutputLimit - data.count
                    if remaining > 0 {
                        data.append(contentsOf: buffer[0..<min(count, remaining)])
                    }
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            return data
        }.value
    }

    private static func exitStatus(_ waitStatus: Int32) -> Int32 {
        if waitStatus & 0x7f == 0 { return (waitStatus >> 8) & 0xff }
        return 128 + (waitStatus & 0x7f)
    }
}
#endif
