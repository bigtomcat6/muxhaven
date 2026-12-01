#if canImport(Darwin)
import Foundation
import Darwin

/// Captures the login shell's environment without retaining its terminal output.
/// The worker owns the child, PTY and pipe; the calling task only observes cancellation.
enum OpenCodeLoginEnvironment {
    enum Failure: Error, Equatable, Sendable {
        case invalidShell, invalidEnvironment, invalidResponse, outputLimit
        case spawnFailed, processFailure, shellExited, timedOut, cancelled
    }

    private static let maximumEnvironmentBytes = 1 << 20

    static func capture(shell: String, directory: String, deadline duration: Duration) async throws -> [String: String] {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + duration
        let cancellation = CaptureCancellation()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let worker = Thread {
                    continuation.resume(returning: captureOnThread(shell: shell, directory: directory,
                                                                   deadline: deadline, cancellation: cancellation))
                }
                worker.name = "muxhaven.opencode-login-environment"
                worker.start()
            }
        } onCancel: {
            cancellation.cancel()
        }
        switch result {
        case .success(let environment):
            try Task.checkCancellation()
            return environment
        case .failure(.cancelled):
            throw CancellationError()
        case .failure(let failure):
            throw failure
        }
    }

    /// The bridge performs this filter before PUT /environment. It intentionally keeps
    /// ordinary shell state such as PWD and TERM.
    static func sessionVariables(_ environment: [String: String]) -> [String: String]? {
        guard let home = environment["HOME"], !home.isEmpty,
              let path = environment["PATH"], !path.isEmpty else { return nil }
        let privateNames: Set<String> = [
            "OPENCODE_PASSWORD", "OPENCODE_SERVER_PASSWORD", "OPENCODE_CLI_CONFIG_CONTENT",
            "OPENCODE_TUI_CONFIG", "OPENCODE_PTY_HANDOFF"
        ]
        return environment.filter { !$0.key.hasPrefix("MUXHAVEN_") && !privateNames.contains($0.key) }
    }

    /// The lock owns the cancellation flag. The worker reads it while owning the child.
    private final class CaptureCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    private static func captureOnThread(shell: String, directory: String, deadline: ContinuousClock.Instant,
                                        cancellation: CaptureCancellation) -> Result<[String: String], Failure> {
        guard let executable = HarnessLocator.executableURL(shell) else { return .failure(.invalidShell) }
        guard !directory.isEmpty, !directory.utf8.contains(0) else { return .failure(.spawnFailed) }
        let environment = AgentMessagingOperatorPolicy.removingPeerAnswers(
            from: ProcessInfo.processInfo.environment)
        guard environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") &&
            !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }) else { return .failure(.invalidEnvironment) }
        guard !cancellation.isCancelled else { return .failure(.cancelled) }
        guard ContinuousClock.now < deadline else { return .failure(.timedOut) }

        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { return .failure(.spawnFailed) }
        var pipeFD: [Int32] = [-1, -1]
        guard pipe(&pipeFD) == 0 else { close(master); close(slave); return .failure(.spawnFailed) }
        _ = fcntl(master, F_SETFL, O_NONBLOCK)
        _ = fcntl(pipeFD[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(pipeFD[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeFD[1], F_SETFD, FD_CLOEXEC)
        guard let slaveName = ptsname(master).map({ String(cString: $0) }) else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }

        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        defer { posix_spawnattr_destroy(&attributes) }
        // The child is a session leader, so opening the slave makes it the controlling
        // terminal. Startup output goes to the PTY; only FD 3 carries the environment.
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, slaveName, O_RDWR, 0) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        guard posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, slaveName, O_RDWR, 0) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        guard posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, slaveName, O_RDWR, 0) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        guard posix_spawn_file_actions_adddup2(&actions, pipeFD[1], 3) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        guard posix_spawn_file_actions_addchdir(&actions, directory) == 0 else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }
        let arguments = [executable.path, "-lic", "exec /usr/bin/env -0 >&3"]
        let args = arguments.map { strdup($0) }
        let values = environment.map { strdup($0.key + "=" + $0.value) }
        defer { for value in args + values { free(value) } }
        guard (args + values).allSatisfy({ $0 != nil }) else {
            close(master); close(slave); close(pipeFD[0]); close(pipeFD[1]); return .failure(.spawnFailed)
        }

        var pid: pid_t = 0
        var argv = args + [nil], envp = values + [nil]
        let spawned = posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp)
        close(pipeFD[1]); pipeFD[1] = -1
        close(slave); slave = -1
        guard spawned == 0 else { close(master); close(pipeFD[0]); return .failure(.spawnFailed) }

        var reaped = false, status: Int32 = 0
        defer {
            close(master); close(pipeFD[0])
            if pid > 0, !reaped {
                // This child is still ours and unreaped, so its process-group ID cannot be reused.
                _ = kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
        }

        var environmentBytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        var masterOpen = true, outputOpen = true
        func discardTerminalOutput() -> Failure? {
            guard masterOpen else { return nil }
            for _ in 0..<16 {
                let count = Darwin.read(master, &buffer, buffer.count)
                if count > 0 { continue }
                if count == 0 { masterOpen = false; return nil }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return nil }
                if errno == EIO { masterOpen = false; return nil }
                return .processFailure
            }
            return nil
        }
        func readEnvironment() -> Failure? {
            guard outputOpen else { return nil }
            for _ in 0..<16 {
                let count = Darwin.read(pipeFD[0], &buffer, buffer.count)
                if count > 0 {
                    guard environmentBytes.count + count <= maximumEnvironmentBytes else { return .outputLimit }
                    environmentBytes.append(contentsOf: buffer.prefix(count))
                    continue
                }
                if count == 0 { outputOpen = false; return nil }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return nil }
                return .processFailure
            }
            return nil
        }

        while true {
            if cancellation.isCancelled { return .failure(.cancelled) }
            guard ContinuousClock.now < deadline else { return .failure(.timedOut) }
            if let failure = discardTerminalOutput() ?? readEnvironment() { return .failure(failure) }
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { reaped = true; break }
            if result < 0 && errno != EINTR { return .failure(.processFailure) }
            usleep(5_000)
        }
        var previousCount = -1
        while environmentBytes.count != previousCount {
            previousCount = environmentBytes.count
            if let failure = readEnvironment() { return .failure(failure) }
        }
        guard status == 0 else { return .failure(.shellExited) }
        return parse(environmentBytes)
    }

    private static func parse(_ bytes: Data) -> Result<[String: String], Failure> {
        guard !bytes.isEmpty else { return .failure(.invalidResponse) }
        var environment: [String: String] = [:]
        var start = bytes.startIndex
        while start < bytes.endIndex {
            guard let end = bytes[start...].firstIndex(of: 0) else { return .failure(.invalidResponse) }
            let record = bytes[start..<end]
            if !record.isEmpty {
                guard let separator = record.firstIndex(of: 0x3D),
                      let key = String(data: Data(record[..<separator]), encoding: .utf8),
                      let value = String(data: Data(record[record.index(after: separator)...]), encoding: .utf8),
                      !key.isEmpty, !key.contains("=") else { return .failure(.invalidResponse) }
                environment[key] = value
            }
            start = bytes.index(after: end)
        }
        guard !environment.isEmpty else { return .failure(.invalidResponse) }
        return .success(environment)
    }
}
#endif
