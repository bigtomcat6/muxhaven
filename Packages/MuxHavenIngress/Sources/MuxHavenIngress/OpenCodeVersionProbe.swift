import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The only child owned here is the bounded --version probe, in its own process group.
public enum OpenCodeVersionProbe {
    public enum Failure: Error { case invalidExecutable, spawnFailed, timedOut, tooLarge, unsuccessful, unsupportedPlatform }

    public static func read(executable: URL, environment: [String: String], workingDirectory: String,
                            until requestedDeadline: ContinuousClock.Instant) throws -> OpenCodeRuntime {
        let identity = try OpenCodeExecutableIdentity.capture(executable)
        var runtime = OpenCodeRuntime.classify(executable: executable, versionOutput: try output(executable: executable,
            arguments: ["--version"], environment: environment, workingDirectory: workingDirectory, until: requestedDeadline))
        runtime.identity = identity
        try runtime.validateExecutable()
        return runtime
    }

    /// Shared bounded metadata subprocess boundary; never runs a shell or reads inherited stdin.
    package static func output(executable: URL, arguments: [String], environment: [String: String], workingDirectory: String,
                               until requestedDeadline: ContinuousClock.Instant) throws -> String {
        #if canImport(Darwin)
        let deadline = min(requestedDeadline, .now + .seconds(2))
        let path = executable.path
        var identity = stat()
        guard executable.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0),
              stat(path, &identity) == 0, identity.st_mode & S_IFMT == S_IFREG,
              access(path, X_OK) == 0, !workingDirectory.utf8.contains(0), arguments.allSatisfy({ !$0.utf8.contains(0) }),
              environment.allSatisfy({ !$0.key.contains("=") && !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }) else {
            throw Failure.invalidExecutable
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Failure.timedOut }
        var pipes: [Int32] = [0, 0]
        guard pipe(&pipes) == 0 else { throw Failure.spawnFailed }
        defer { close(pipes[0]); close(pipes[1]) }
        _ = fcntl(pipes[0], F_SETFL, O_NONBLOCK)
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.spawnFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.spawnFailed }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipes[1], STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, workingDirectory) == 0 else { throw Failure.spawnFailed }
        let args = ([path] + arguments).map { strdup($0) }
        let env = environment.map { strdup($0.key + "=" + $0.value) }
        defer { for value in args + env { free(value) } }
        var argv = args + [nil], envp = env + [nil], pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, &argv, &envp) == 0 else { throw Failure.spawnFailed }
        var reaped = false
        defer {
            // A descendant holding stdout must not outlive this owned probe group.
            _ = kill(-pid, SIGKILL)
            if !reaped { var status: Int32 = 0; while waitpid(pid, &status, 0) < 0 && errno == EINTR {} }
        }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096), status: Int32 = 0
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            while true {
                let count = Darwin.read(pipes[0], &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { break }
                guard bytes.count + count <= 16_384 else { throw Failure.tooLarge }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { reaped = true; break }
            guard result == 0 || errno == EINTR else { throw Failure.unsuccessful }
            var item = pollfd(fd: pipes[0], events: Int16(POLLIN), revents: 0)
            _ = poll(&item, 1, 5)
        }
        // Drain the last bytes after exit; bounded even if a descendant keeps the pipe open.
        while true {
            let count = Darwin.read(pipes[0], &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { break }
            guard bytes.count + count <= 16_384 else { throw Failure.tooLarge }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        var current = stat()
        guard status == 0 else { throw Failure.unsuccessful }
        guard stat(path, &current) == 0, current.st_dev == identity.st_dev, current.st_ino == identity.st_ino,
              current.st_size == identity.st_size, current.st_mtimespec.tv_sec == identity.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == identity.st_mtimespec.tv_nsec else { throw Failure.invalidExecutable }
        guard let output = String(data: bytes, encoding: .utf8) else { throw Failure.unsuccessful }
        return output
        #else
        throw Failure.unsupportedPlatform
        #endif
    }
}
