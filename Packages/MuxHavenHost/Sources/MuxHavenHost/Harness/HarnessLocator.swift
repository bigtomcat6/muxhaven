import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public actor HarnessLocator {
    public enum Failure: Equatable, Sendable {
        case timedOut, cancelled, invalidShell, invalidEnvironment, processFailure, shellExited, invalidResponse, outputLimit
    }
    public enum Resolution: Equatable, Sendable {
        case found(URL), missing, failed(Failure)
        public var url: URL? { if case .found(let url) = self { url } else { nil } }
        public func problem(for kind: HarnessKind) -> String? {
            let command = kind.launchCommand ?? "shell"
            switch self {
            case .found: return nil
            case .missing: return "\(command) not found in the login shell"
            case .failed(let failure):
                let reason: String
                switch failure {
                case .timedOut: reason = "Login shell initialization timed out while looking for \(command). Retry or check your shell startup configuration."
                case .cancelled: reason = "Tool discovery was cancelled"
                case .invalidShell: reason = "The configured login shell is not executable"
                case .invalidEnvironment: reason = "The login shell environment is invalid"
                case .processFailure: reason = "The login shell probe could not run"
                case .shellExited: reason = "The login shell exited before tool discovery completed"
                case .invalidResponse: reason = "The login shell returned an invalid tool discovery response"
                case .outputLimit: reason = "The login shell produced too much output during tool discovery"
                }
                return reason
            }
        }
    }
    private struct Entry { let result: Resolution; let expires: ContinuousClock.Instant }
    private struct Flight { let id: UUID; let task: Task<Resolution, Never> }
    private let shell: String
    private let lifetime: Duration
    private let environment: [String: String]
    private let timeout: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var cache: [HarnessKind: Entry] = [:]
    private var flights: [HarnessKind: Flight] = [:]
    private var stopped = false

    public init(shell: String, cacheLifetime: Duration = .seconds(60)) {
        self.init(shell: shell, cacheLifetime: cacheLifetime,
                  environment: AgentMessagingOperatorPolicy.removingPeerAnswers(
                    from: ProcessInfo.processInfo.environment))
    }

    init(shell: String, cacheLifetime: Duration = .seconds(60), environment: [String: String], timeout: Duration = .seconds(15),
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.shell = shell
        lifetime = cacheLifetime
        self.environment = environment
        self.timeout = timeout
        self.now = now
    }

    public func locate(_ kind: HarnessKind) async -> URL? {
        await resolution(for: kind).url
    }

    public func executable(for kind: HarnessKind) async throws -> URL {
        let result = await resolution(for: kind)
        guard let url = result.url else { throw TerminalHostError.launchFailed(result.problem(for: kind)!) }
        return url
    }

    public func resolution(for kind: HarnessKind) async -> Resolution {
        guard !stopped, !Task.isCancelled else { return .failed(.cancelled) }
        if kind == .shell { return Self.executableURL(shell).map(Resolution.found) ?? .failed(.invalidShell) }
        if let entry = cache[kind], now() < entry.expires { return entry.result }
        let flight: Flight
        if let existing = flights[kind] { flight = existing }
        else {
            let shell = shell, environment = environment, timeout = timeout
            flight = Flight(id: UUID(), task: Task { await Self.resolve(kind, shell: shell, environment: environment, timeout: timeout) })
            flights[kind] = flight
        }
        let result = await withTaskCancellationHandler { await flight.task.value } onCancel: { flight.task.cancel() }
        if flights[kind]?.id == flight.id {
            if case .failed = result { cache[kind] = nil }
            else { cache[kind] = Entry(result: result, expires: now() + lifetime) }
            flights[kind] = nil
        }
        return stopped || Task.isCancelled ? .failed(.cancelled) : result
    }

    /// Join the resolver, including its owned-child kill/reap and descriptor cleanup.
    func shutdown() async {
        stopped = true
        let owned = Array(flights.values)
        for flight in owned { flight.task.cancel() }
        for flight in owned { _ = await flight.task.value }
    }

    static func executableURL(_ path: String) -> URL? {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(path, X_OK) == 0 else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// The lock bridges Task cancellation to the dedicated blocking worker. The
    /// continuation resumes only after that worker has killed/reaped its child.
    private final class LookupCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    private static func resolve(_ kind: HarnessKind, shell: String, environment: [String: String], timeout: Duration) async -> Resolution {
        let cancellation = LookupCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Task.detached also uses Swift's cooperative pool. Pipe polling
                // and waitpid must leave that pool available for cancellation,
                // monitor delivery and unrelated terminal work.
                let worker = Thread {
                    continuation.resume(returning: resolveOnThread(kind, shell: shell, environment: environment,
                                                                  timeout: timeout, cancellation: cancellation))
                }
                worker.name = "muxhaven-harness-lookup"
                worker.start()
            }
        } onCancel: { cancellation.cancel() }
    }

    private static func resolveOnThread(_ kind: HarnessKind, shell: String, environment: [String: String], timeout: Duration,
                                        cancellation: LookupCancellation) -> Resolution {
        guard !cancellation.isCancelled else { return .failed(.cancelled) }
        guard let name = kind.launchCommand, executableURL(shell) != nil else { return .failed(.invalidShell) }
        guard environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }) else { return .failed(.invalidEnvironment) }
        let deadline = ContinuousClock.now + timeout
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { return .failed(.processFailure) }
        let reader = descriptors[0], writer = descriptors[1]
        defer { close(reader) }
        guard fcntl(reader, F_SETFD, FD_CLOEXEC) == 0, fcntl(writer, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { close(writer); return .failed(.processFailure) }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { close(writer); return .failed(.processFailure) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_adddup2(&actions, writer, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, reader) == 0,
              posix_spawn_file_actions_addclose(&actions, writer) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { close(writer); return .failed(.processFailure) }
        // Only these fixed names enter command source; all paths remain argv/environment data.
        let command = "if _muxhaven_path=$(command -v " + name + "); then printf '\\n__MUXHAVEN_PATH__%s\\n' \"$_muxhaven_path\"; else _muxhaven_status=$?; if [ \"$_muxhaven_status\" -eq 1 ]; then printf '\\n__MUXHAVEN_MISSING__\\n'; else exit \"$_muxhaven_status\"; fi; fi"
        let arguments: [String] = [shell, "-l", "-i", "-c", command]
        let strings = arguments.map { strdup($0) }
        let env = environment.filter { $0.key != MuxHavenEnvironment.startup }.map { strdup("\($0.key)=\($0.value)") }
        defer { for value in strings + env { free(value) } }
        guard (strings + env).allSatisfy({ $0 != nil }) else { close(writer); return .failed(.processFailure) }
        var argv = strings + [nil], envp = env + [nil]
        var pid: pid_t = 0
        guard !cancellation.isCancelled else { close(writer); return .failed(.cancelled) }
        let spawned = posix_spawn(&pid, shell, &actions, nil, &argv, &envp)
        close(writer)
        guard spawned == 0 else { return .failed(.processFailure) }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        var status: Int32 = 0
        var reaped = false, eof = false
        defer {
            if !reaped {
                // This child is still ours and unreaped, so its PID cannot have been reused.
                _ = kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
        }
        while !cancellation.isCancelled, ContinuousClock.now < deadline {
            let count = read(reader, &buffer, buffer.count)
            if count > 0 {
                guard bytes.count + count <= 16_384 else { return .failed(.outputLimit) }
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0 { eof = true }
            else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { return .failed(.processFailure) }
            if !reaped {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid { reaped = true }
                else if result < 0 && errno != EINTR { return .failed(.processFailure) }
            }
            if reaped && eof {
                guard status == 0 else { return .failed(.shellExited) }
                let marker = Data("__MUXHAVEN_PATH__".utf8)
                let missing = Data("__MUXHAVEN_MISSING__".utf8)
                // Only complete marker lines are answers; startup/logout output is untrusted noise.
                let answers = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast().filter { $0.starts(with: marker) || $0.starts(with: missing) }
                guard answers.count == 1 else { return .failed(.invalidResponse) }
                if answers[0].elementsEqual(missing) { return .missing }
                guard answers[0].starts(with: marker),
                      let path = String(data: answers[0].dropFirst(marker.count), encoding: .utf8),
                      let executable = executableURL(path) else { return .failed(.invalidResponse) }
                return .found(executable)
            }
            if count <= 0 { usleep(10_000) }
        }
        return .failed(cancellation.isCancelled ? .cancelled : .timedOut)
    }
}

extension HarnessKind {
    var launchCommand: String? {
        switch self {
        case .shell: nil
        case .claudeCode: "claude"
        case .codexCLI: "codex"
        case .opencode: "opencode"
        }
    }
}
