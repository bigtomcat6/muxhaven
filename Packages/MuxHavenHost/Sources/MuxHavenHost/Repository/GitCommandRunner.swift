import Foundation
import Dispatch
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

struct GitCommandResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
}

/// One instance belongs to the Host's repository service. Admission and continuations
/// stay on this actor; blocking spawn/poll/reap work runs on its dedicated queue.
actor GitCommandRunner {
    private struct Read: Sendable {
        let id: UUID
        let directory: URL
        let arguments: [String]
        let maximumOutputBytes: Int
        let deadline: ContinuousClock.Instant
        let control: GitCommandControl
        let continuation: CheckedContinuation<GitCommandResult, any Error>
        var expiry: Task<Void, Never>?
    }
    private let executable: URL
    private let inheritedEnvironment: [String: String]
    private let workers = DispatchQueue(label: "MuxHaven.repository.children", qos: .userInitiated, attributes: .concurrent)
    private var active: [UUID: Read] = [:]
    private var queued: [Read] = []
    private var accepting = true
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []

    init(executable: URL = URL(fileURLWithPath: "/usr/bin/git"), environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.executable = executable; inheritedEnvironment = environment
    }

    func run(directory: URL, arguments: [String], timeout: Duration, maximumOutputBytes: Int) async throws -> GitCommandResult {
        guard accepting else { throw RepositoryProblem.cancelled }
        guard timeout > .zero, timeout <= .seconds(60), maximumOutputBytes > 0,
              directory.isFileURL, !directory.path.utf8.contains(0),
              arguments.allSatisfy({ !$0.utf8.contains(0) }) else { throw RepositoryProblem.invalidRequest }
        let id = UUID(), control = GitCommandControl(), deadline = ContinuousClock.now + timeout
        return try await withTaskCancellationHandler {
            if Task.isCancelled { control.stop(.cancelled) }
            return try await withCheckedThrowingContinuation { continuation in
                if let problem = control.problem { continuation.resume(throwing: problem); return }
                guard active.count < 2 || queued.count < 16 else { continuation.resume(throwing: RepositoryProblem.busy); return }
                var read = Read(id: id, directory: directory, arguments: arguments,
                    maximumOutputBytes: min(maximumOutputBytes, 2_097_152), deadline: deadline,
                    control: control, continuation: continuation)
                read.expiry = Task { [weak self] in
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    await self?.expire(id)
                }
                if active.count < 2 { start(read) } else { queued.append(read) }
            }
        } onCancel: {
            control.stop(.cancelled)
            Task { await self.cancelQueued(id) }
        }
    }

    /// Host shutdown waits for all owned children to be reaped before it can exit.
    func shutdown() async {
        accepting = false
        for read in active.values { read.control.stop(.cancelled) }
        let waiting = queued; queued.removeAll()
        for read in waiting {
            read.expiry?.cancel(); read.control.stop(.cancelled)
            read.continuation.resume(throwing: read.control.problem ?? .cancelled)
        }
        guard !active.isEmpty else { return }
        await withCheckedContinuation { shutdownWaiters.append($0) }
    }

    private func cancelQueued(_ id: UUID) {
        guard let index = queued.firstIndex(where: { $0.id == id }) else { return }
        let read = queued.remove(at: index)
        read.expiry?.cancel(); read.continuation.resume(throwing: read.control.problem ?? .cancelled)
    }
    private func expire(_ id: UUID) {
        if let read = active[id] { read.control.stop(.timedOut) }
        if let read = queued.first(where: { $0.id == id }) {
            read.control.stop(.timedOut); cancelQueued(id)
        }
    }
    private func start(_ read: Read) {
        active[read.id] = read
        let executable = executable, environment = Self.childEnvironment(inheritedEnvironment)
        workers.async {
            let result = Result { try Self.execute(read, executable: executable, environment: environment) }
            Task { await self.finished(read.id, result: result) }
        }
    }
    private func finished(_ id: UUID, result: Result<GitCommandResult, any Error>) {
        guard let read = active.removeValue(forKey: id) else { return }
        read.expiry?.cancel(); read.continuation.resume(with: result)
        while active.count < 2 && !queued.isEmpty {
            let next = queued.removeFirst()
            if let problem = next.control.problem {
                next.expiry?.cancel(); next.continuation.resume(throwing: problem)
            } else { start(next) }
        }
        if active.isEmpty {
            let waiting = shutdownWaiters; shutdownWaiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
    }

    private static func childEnvironment(_ inherited: [String: String]) -> [String: String] {
        let removed: Set<String> = ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
            "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_CONFIG",
            "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_PREFIX", "GIT_IMPLICIT_WORK_TREE",
            "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS", "GIT_LITERAL_PATHSPECS"]
        var result = inherited.filter { !removed.contains($0.key) && !$0.key.hasPrefix("GIT_CONFIG_KEY_") && !$0.key.hasPrefix("GIT_CONFIG_VALUE_") }
        result["GIT_TERMINAL_PROMPT"] = "0"; result["GIT_PAGER"] = "cat"
        result["PAGER"] = "cat"; result["GIT_OPTIONAL_LOCKS"] = "0"; result["LC_ALL"] = "C"
        return result
    }

    private nonisolated static func execute(_ request: Read, executable: URL, environment: [String: String]) throws -> GitCommandResult {
        #if canImport(Darwin)
        if let problem = request.control.problem { throw problem }
        guard ContinuousClock.now < request.deadline else { throw RepositoryProblem.timedOut }
        guard executable.isFileURL, !executable.path.utf8.contains(0),
              environment.allSatisfy({ !$0.key.contains("=") && !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }) else {
            throw RepositoryProblem.invalidRequest
        }
        var descriptors = [Int32](repeating: -1, count: 4)
        var cleanupFailure: Int32?
        func closeDescriptor(_ index: Int) {
            let fd = descriptors[index]
            guard fd >= 0 else { return }
            descriptors[index] = -1
            if Darwin.close(fd) != 0 { cleanupFailure = errno }
        }
        defer { for index in descriptors.indices { closeDescriptor(index) } }
        var output = [Int32](repeating: -1, count: 2), errors = output
        guard pipe(&output) == 0 else { throw RepositoryProblem.gitFailed(exitCode: -errno) }
        descriptors[0] = output[0]; descriptors[1] = output[1]
        guard pipe(&errors) == 0 else { throw RepositoryProblem.gitFailed(exitCode: -errno) }
        descriptors[2] = errors[0]; descriptors[3] = errors[1]
        for fd in descriptors {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw RepositoryProblem.gitFailed(exitCode: -errno) }
        }
        for fd in [output[0], errors[0]] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw RepositoryProblem.gitFailed(exitCode: -errno) }
        }
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        var code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { throw RepositoryProblem.gitFailed(exitCode: -code) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        code = posix_spawnattr_init(&attributes)
        guard code == 0 else { throw RepositoryProblem.gitFailed(exitCode: -code) }
        defer { posix_spawnattr_destroy(&attributes) }
        let setup = [
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)),
            posix_spawnattr_setpgroup(&attributes, 0),
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_adddup2(&actions, output[1], STDOUT_FILENO),
            posix_spawn_file_actions_adddup2(&actions, errors[1], STDERR_FILENO),
            posix_spawn_file_actions_addchdir(&actions, request.directory.path)
        ]
        if let failure = setup.first(where: { $0 != 0 }) { throw RepositoryProblem.gitFailed(exitCode: -failure) }
        let args = ([executable.path] + request.arguments).map { strdup($0) }
        let env = environment.map { strdup($0.key + "=" + $0.value) }
        defer { for value in args + env { free(value) } }
        guard (args + env).allSatisfy({ $0 != nil }) else { throw RepositoryProblem.gitFailed(exitCode: -ENOMEM) }
        if let problem = request.control.problem { throw problem }
        var argv = args + [nil], envp = env + [nil], pid: pid_t = 0
        code = posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp)
        guard code == 0 else { throw RepositoryProblem.gitFailed(exitCode: -code) }
        closeDescriptor(1); closeDescriptor(3)
        if let cleanupFailure { request.control.stop(.gitFailed(exitCode: -cleanupFailure)) }
        // PID/group identity stays reserved until reap. Never signal a historical PID or
        // reap early while a descendant might still hold a pipe in this owned group.
        var reaped = false, status: Int32 = 0
        defer {
            if !reaped {
                _ = kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
        }
        var stdout = Data(), stderr = Data(), outputEOF = false, errorEOF = false
        var buffer = [UInt8](repeating: 0, count: 16_384)
        func drain(_ fd: Int32, into bytes: inout Data, maximum: Int, eof: inout Bool) {
            guard !eof else { return }
            while request.control.problem == nil {
                if ContinuousClock.now >= request.deadline { request.control.stop(.timedOut); return }
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count == 0 { eof = true; return }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno != EAGAIN { request.control.stop(.gitFailed(exitCode: -errno)) }
                    return
                }
                guard bytes.count + count <= maximum else { request.control.stop(.tooLarge); return }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        while true {
            if ContinuousClock.now >= request.deadline { request.control.stop(.timedOut) }
            if let problem = request.control.problem {
                var signalFailure: Int32?
                if kill(-pid, SIGTERM) != 0 && errno != ESRCH { signalFailure = errno }
                Thread.sleep(forTimeInterval: 0.1)
                if kill(-pid, SIGKILL) != 0 && errno != ESRCH { signalFailure = errno }
                var waited: pid_t
                repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
                reaped = waited == pid
                if !reaped { throw RepositoryProblem.gitFailed(exitCode: -errno) }
                // Darwin can return EPERM for a group containing only the exited child.
                // Reap first, then accept that error only if the group is now absent.
                // This is an existence probe; never signal a PID/group after its reap.
                if signalFailure == EPERM, kill(-pid, 0) != 0, errno == ESRCH { signalFailure = nil }
                for index in descriptors.indices { closeDescriptor(index) }
                if let failure = signalFailure ?? cleanupFailure { throw RepositoryProblem.gitFailed(exitCode: -failure) }
                throw problem
            }
            drain(output[0], into: &stdout, maximum: request.maximumOutputBytes, eof: &outputEOF)
            drain(errors[0], into: &stderr, maximum: 16_384, eof: &errorEOF)
            if outputEOF && errorEOF && request.control.problem == nil {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid { reaped = true; break }
                if waited < 0 && errno != EINTR { throw RepositoryProblem.gitFailed(exitCode: -errno) }
            }
            var items = [pollfd(fd: outputEOF ? -1 : output[0], events: Int16(POLLIN), revents: 0),
                         pollfd(fd: errorEOF ? -1 : errors[0], events: Int16(POLLIN), revents: 0)]
            if poll(&items, 2, 10) < 0 && errno != EINTR { request.control.stop(.gitFailed(exitCode: -errno)) }
        }
        for index in descriptors.indices { closeDescriptor(index) }
        if let cleanupFailure { throw RepositoryProblem.gitFailed(exitCode: -cleanupFailure) }
        let exitCode = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return GitCommandResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
        #else
        throw RepositoryProblem.unsupported
        #endif
    }
}

/// Cancellation/deadline crosses from the actor into a blocking worker. The lock
/// protects every access to the first terminal problem; no mutable state escapes it.
private final class GitCommandControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped: RepositoryProblem?
    var problem: RepositoryProblem? { lock.withLock { stopped } }
    func stop(_ problem: RepositoryProblem) { lock.withLock { if stopped == nil { stopped = problem } } }
}
