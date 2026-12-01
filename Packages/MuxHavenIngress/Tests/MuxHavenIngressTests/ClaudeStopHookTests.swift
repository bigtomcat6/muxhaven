#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing

/// Exercises the `claude-stop` helper against the existing validated permission
/// transport. The Host identity is this test process, matching the client's
/// audit-token/CDHash check.
@Suite(.serialized)
struct ClaudeStopHookTests {
    private static var executable: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent(".build/debug/muxhaven-hook")
    }

    @Test func continuationEncodesTheExactStopHookSchema() throws {
        let continuation = ClaudePermissionIngress.StopContinuation(reason: "hello")
        let output = try #require(continuation.hookOutput)
        #expect(String(decoding: output, as: UTF8.self)
            == #"{"decision":"block","reason":"hello"}"#)
        #expect(!ClaudePermissionIngress.StopContinuation(reason: "").isValid)
        #expect(!ClaudePermissionIngress.StopContinuation(
            reason: String(repeating: "x", count: ClaudePermissionIngress.StopContinuation.maximumReasonBytes + 1)).isValid)
    }

    @Test func inactiveStopWritesOneContinuationAfterStatusForwarding() throws {
        let runtime = try makeRuntime()
        defer { try? FileManager.default.removeItem(at: runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try StopSocketSandbox.listen(at: statusSocket)
        let permissionListener = try StopSocketSandbox.listen(at: permissionSocket)
        defer { close(statusListener); close(permissionListener) }
        let payload = Data(#"{"hook_event_name":"Stop","stop_hook_active":false,"session_id":"synthetic"}"#.utf8)
        let id = TerminalSessionID()
        let child = try startHook(input: payload, environment: try environment(id: id, statusSocket: statusSocket))
        defer { if child.isRunning { child.terminate() } }

        let statusPeer = try StopSocketSandbox.accept(statusListener, until: .now + .seconds(5))
        let statusBytes = try StopSocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)
        let forwarded = try JSONDecoder().decode(StatusIngressMessage.self, from: statusBytes)
        #expect(forwarded == StatusIngressMessage(terminalID: id, source: .claudeCode, payload: payload))

        let permissionPeer = try StopSocketSandbox.accept(permissionListener, until: .now + .seconds(5))
        defer { close(permissionPeer) }
        let frame = try StopSocketSandbox.readFrame(permissionPeer, until: .now + .seconds(5))
        let request = try JSONDecoder().decode(ClaudePermissionIngress.Request.self,
                                                from: Data(frame.dropLast()))
        #expect(request.envelope.payload == payload)
        #expect(request.launchCredential == "test-launch-credential")
        try StopSocketSandbox.writeFrame(
            ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .accepted),
            to: permissionPeer)
        let continuation = ClaudePermissionIngress.StopContinuation(reason: "queued peer message")
        try StopSocketSandbox.writeFrame(
            ClaudePermissionIngress.Reply(requestID: request.requestID, kind: .stop,
                                          continuation: continuation),
            to: permissionPeer)

        let result = try finishHook(child)
        #expect(result.status == 0)
        #expect(result.error.isEmpty)
        #expect(String(decoding: result.output, as: UTF8.self)
            == #"{"decision":"block","reason":"queued peer message"}"#)
    }

    @Test func activeStopForwardsStatusButNeverAsksForAContinuation() throws {
        let runtime = try makeRuntime()
        defer { try? FileManager.default.removeItem(at: runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try StopSocketSandbox.listen(at: statusSocket)
        let permissionListener = try StopSocketSandbox.listen(at: permissionSocket)
        defer { close(statusListener); close(permissionListener) }
        let payload = Data(#"{"hook_event_name":"Stop","stop_hook_active":true,"session_id":"synthetic"}"#.utf8)
        let id = TerminalSessionID()
        let child = try startHook(input: payload, environment: try environment(id: id, statusSocket: statusSocket))
        defer { if child.isRunning { child.terminate() } }

        let statusPeer = try StopSocketSandbox.accept(statusListener, until: .now + .seconds(5))
        _ = try StopSocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)
        let result = try finishHook(child)
        #expect(result.status == 0)
        #expect(result.output.isEmpty)
        #expect(result.error.isEmpty)
        #expect(!StopSocketSandbox.hasPendingConnection(permissionListener),
                "An active Stop hook must not be admitted to the permission transport")
    }

    @Test func missingLaunchCredentialForwardsStatusButNeverAsksForAContinuation() throws {
        let runtime = try makeRuntime()
        defer { try? FileManager.default.removeItem(at: runtime) }
        let statusSocket = runtime.appendingPathComponent("status.sock")
        let permissionSocket = ClaudePermissionIngress.socketURL(statusSocketURL: statusSocket)
        let statusListener = try StopSocketSandbox.listen(at: statusSocket)
        let permissionListener = try StopSocketSandbox.listen(at: permissionSocket)
        defer { close(statusListener); close(permissionListener) }
        let payload = Data(#"{"hook_event_name":"Stop","stop_hook_active":false,"session_id":"synthetic"}"#.utf8)
        let id = TerminalSessionID()
        var childEnvironment = try environment(id: id, statusSocket: statusSocket)
        childEnvironment.removeValue(forKey: MuxHavenEnvironment.agentMessagingToken)
        let child = try startHook(input: payload, environment: childEnvironment)
        defer { if child.isRunning { child.terminate() } }

        let statusPeer = try StopSocketSandbox.accept(statusListener, until: .now + .seconds(5))
        let statusBytes = try StopSocketSandbox.readAll(statusPeer, until: .now + .seconds(5))
        close(statusPeer)
        let forwarded = try JSONDecoder().decode(StatusIngressMessage.self, from: statusBytes)
        #expect(forwarded == StatusIngressMessage(terminalID: id, source: .claudeCode, payload: payload))

        // Without the launch-scoped credential the helper emits no permission
        // frame at all, so a forged Stop cannot reach the Host's queue.
        #expect(throws: StopSocketSandbox.Failure.self) {
            _ = try StopSocketSandbox.accept(permissionListener, until: .now + .milliseconds(300))
        }
        let result = try finishHook(child)
        #expect(result.status == 0)
        #expect(result.output.isEmpty)
    }

    private func makeRuntime() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cs-" + UUID().uuidString.prefix(8)))
    }

    private func environment(id: TerminalSessionID, statusSocket: URL) throws -> [String: String] {
        let identity = try #require(ClaudePermissionIngress.localHostIdentity())
        return [MuxHavenEnvironment.terminalID: id.rawValue.uuidString,
                MuxHavenEnvironment.statusSocket: statusSocket.path,
                MuxHavenEnvironment.agentMessagingToken: "test-launch-credential",
                ClaudePermissionIngress.hostIdentityEnvironmentKey: identity]
    }

    private struct HookProcess {
        let pid: pid_t
        let output: Int32
        let error: Int32
        var isRunning: Bool { kill(pid, 0) == 0 }
        func terminate() {
            _ = kill(pid, SIGTERM)
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
        }
    }

    private struct HookResult {
        let status: Int32
        let output: Data
        let error: Data
    }

    private func startHook(input: Data, environment: [String: String]) throws -> HookProcess {
        try #require(FileManager.default.isExecutableFile(atPath: Self.executable.path),
                     "Build muxhaven-hook before executable tests")
        var inputPair: [Int32] = [-1, -1], outputPipe: [Int32] = [-1, -1], errorPipe: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &inputPair) == 0 else { throw StopSocketSandbox.Failure.socket(errno) }
        guard pipe(&outputPipe) == 0 else {
            let code = errno
            for fd in inputPair { close(fd) }
            throw StopSocketSandbox.Failure.socket(code)
        }
        guard pipe(&errorPipe) == 0 else {
            let code = errno
            for fd in inputPair + outputPipe { close(fd) }
            throw StopSocketSandbox.Failure.socket(code)
        }
        var childSpawned = false
        defer {
            if !childSpawned {
                for fd in inputPair + outputPipe + errorPipe where fd >= 0 { close(fd) }
            }
        }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw StopSocketSandbox.Failure.socket(EINVAL) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw StopSocketSandbox.Failure.socket(EINVAL) }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, inputPair[1], STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, outputPipe[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, errorPipe[1], STDERR_FILENO) == 0 else {
            throw StopSocketSandbox.Failure.socket(EINVAL)
        }
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(Self.executable.path), strdup("claude-stop"), nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { for value in argv + envp { free(value) } }
        guard argv.dropLast().allSatisfy({ $0 != nil }), envp.dropLast().allSatisfy({ $0 != nil }) else {
            throw StopSocketSandbox.Failure.socket(ENOMEM)
        }
        var pid: pid_t = 0
        let spawnResult = posix_spawn(&pid, Self.executable.path, &actions, &attributes, &argv, &envp)
        guard spawnResult == 0 else { throw StopSocketSandbox.Failure.socket(spawnResult) }
        childSpawned = true
        close(inputPair[1]); close(outputPipe[1]); close(errorPipe[1])
        var one: Int32 = 1
        _ = setsockopt(inputPair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        do {
            try StopSocketSandbox.writeAll(input, to: inputPair[0])
            close(inputPair[0])
        } catch {
            close(inputPair[0])
            _ = kill(pid, SIGTERM)
            var status: Int32 = 0
            _ = waitpid(pid, &status, 0)
            close(outputPipe[0]); close(errorPipe[0])
            throw error
        }
        return HookProcess(pid: pid, output: outputPipe[0], error: errorPipe[0])
    }

    private func finishHook(_ hook: HookProcess) throws -> HookResult {
        defer { close(hook.output); close(hook.error) }
        let out = try StopSocketSandbox.readPipe(hook.output, until: .now + .seconds(10))
        let err = try StopSocketSandbox.readPipe(hook.error, until: .now + .seconds(10))
        let status = try StopSocketSandbox.wait(pid: hook.pid, until: .now + .seconds(10))
        return HookResult(status: status, output: out, error: err)
    }
}

private enum StopSocketSandbox {
    enum Failure: Error { case timeout, socket(Int32) }

    static func listen(at url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd); throw Failure.socket(ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(url.path, 0o600) == 0, Darwin.listen(fd, 16) == 0 else {
            let code = errno; close(fd); throw Failure.socket(code)
        }
        return fd
    }

    static func accept(_ listener: Int32, until deadline: ContinuousClock.Instant) throws -> Int32 {
        while true {
            try check(deadline)
            var item = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let result = poll(&item, 1, milliseconds(until: deadline))
            if result > 0 {
                let fd = Darwin.accept(listener, nil, nil)
                if fd >= 0 {
                    var one: Int32 = 1
                    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
                    return fd
                }
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            if result < 0 && errno != EINTR { throw Failure.socket(errno) }
        }
    }

    static func readFrame(_ fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            try check(deadline)
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds(until: deadline))
            if ready == 0 { throw Failure.timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                bytes.append(contentsOf: buffer.prefix(count))
                if let newline = bytes.firstIndex(of: 0x0A) { return Data(bytes[...newline]) }
            } else if count == 0 {
                throw Failure.socket(EPIPE)
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw Failure.socket(errno)
            }
        }
    }

    static func readAll(_ fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            try check(deadline)
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds(until: deadline))
            if ready == 0 { throw Failure.timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                return bytes
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw Failure.socket(errno)
            }
        }
    }

    static func hasPendingConnection(_ listener: Int32) -> Bool {
        var item = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        return poll(&item, 1, 0) > 0
    }

    static func writeFrame(_ reply: ClaudePermissionIngress.Reply, to fd: Int32) throws {
        var data = try JSONEncoder().encode(reply)
        data.append(0x0A)
        try writeAll(data, to: fd)
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else { throw Failure.socket(sent == 0 ? EPIPE : errno) }
        }
    }

    static func readPipe(_ fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            try check(deadline)
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds(until: deadline))
            if ready == 0 { throw Failure.timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.socket(errno)
            }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard bytes.count + count <= 1_048_576 else { throw Failure.socket(EMSGSIZE) }
                bytes.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                return bytes
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                throw Failure.socket(errno)
            }
        }
    }

    static func wait(pid: pid_t, until deadline: ContinuousClock.Instant) throws -> Int32 {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { break }
            if result < 0 && errno != EINTR { throw Failure.socket(errno) }
            try check(deadline)
            usleep(5_000)
        }
        guard status & 0x7F == 0 else { throw Failure.socket(EINVAL) }
        return (status >> 8) & 0xFF
    }

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        guard ContinuousClock.now < deadline else { throw Failure.timeout }
    }

    private static func milliseconds(until deadline: ContinuousClock.Instant) -> Int32 {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        return Int32(max(1, remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000))
    }
}
#endif
