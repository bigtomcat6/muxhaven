#if os(macOS)
import Foundation
import Darwin
import MuxHavenCore

protocol SSHObservationTransport: Sendable {
    func exchange(_ request: SSHObservationRequest) async throws -> SSHObservationResponse
    func close()
}

enum SSHObservationClientError: Error, Equatable {
    case invalidConfiguration, disconnected, timedOut, incompatibleHost
    case remote(SSHObservationFailure.Code)
}

/// Only the serial I/O queue touches pipes. The lock protects cancellation and the
/// owned child process; close never closes a descriptor underneath an in-flight poll.
final class SSHObservationClient: SSHObservationTransport, @unchecked Sendable {
    private let queue = DispatchQueue(label: "MuxHaven.SSHObservation", qos: .utility)
    private let lock = NSLock()
    private var closed = false
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private let arguments: [String]
    private let executable: URL
    private let timeout: TimeInterval

    static func arguments(alias: String, helper: String) throws -> [String] {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !alias.isEmpty, alias.utf8.count <= 255,
              alias.first != "-", alias.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              helper.hasPrefix("/"), helper.utf8.count <= 4096,
              !helper.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SSHObservationClientError.invalidConfiguration
        }
        // SSH joins the remote command through the remote login shell.
        let quoted = "'" + helper.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return ["-T", "-o", "BatchMode=yes", "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes",
                "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ForkAfterAuthentication=no", "-o", "PermitLocalCommand=no",
                "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=8", "--", alias, "exec " + quoted]
    }

    init(alias: String, helper: String) throws {
        arguments = try Self.arguments(alias: alias, helper: helper)
        executable = URL(fileURLWithPath: "/usr/bin/ssh")
        timeout = 8
    }

    /// Controlled process boundary for tests; the window always uses system SSH.
    init(executable: URL, arguments: [String], timeout: TimeInterval = 8) {
        self.executable = executable; self.arguments = arguments; self.timeout = timeout
    }

    func close() {
        stopChild()
        queue.async { self.cleanup() }
    }

    private func stopChild() {
        lock.withLock {
            closed = true
            // Kill only this window's SSH transport, never the remote Host.
            if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    deinit { stopChild() }

    private func checkOpen() throws {
        if lock.withLock({ closed }) { throw CancellationError() }
    }

    func exchange(_ request: SSHObservationRequest) async throws -> SSHObservationResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do { continuation.resume(returning: try self.perform(request)) }
                    catch { self.close(); self.cleanup(); continuation.resume(throwing: error) }
                }
            }
        } onCancel: { self.close() }
    }

    private func cleanup() {
        input = nil; output = nil
        let child = lock.withLock { let child = process; process = nil; return child }
        child?.waitUntilExit()
    }

    private func start() throws {
        try checkOpen()
        guard input == nil else { return }
        let child = Process(), stdin = Pipe(), stdout = Pipe()
        child.executableURL = executable
        child.arguments = arguments
        child.standardInput = stdin; child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        try lock.withLock {
            guard !closed else { throw CancellationError() }
            try child.run(); process = child
        }
        try stdin.fileHandleForReading.close(); try stdout.fileHandleForWriting.close()
        input = stdin; output = stdout
        for fd in [stdin.fileHandleForWriting.fileDescriptor, stdout.fileHandleForReading.fileDescriptor] {
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
                throw SSHObservationClientError.disconnected
            }
        }
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw SSHObservationClientError.disconnected
        }
    }

    private func wait(_ fd: Int32, events: Int16, deadline: ContinuousClock.Instant) throws {
        while true {
            try checkOpen()
            guard ContinuousClock.now < deadline else { throw SSHObservationClientError.timedOut }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&descriptor, 1, 100)
            if result < 0, errno == EINTR { continue }
            guard result >= 0 else { throw SSHObservationClientError.disconnected }
            if result > 0 {
                guard descriptor.revents & (events | Int16(POLLHUP)) != 0 else {
                    throw SSHObservationClientError.disconnected
                }
                return
            }
        }
    }

    private func readExactly(_ count: Int, fd: Int32, deadline: ContinuousClock.Instant) throws -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: min(count, 65_536))
        while data.count < count {
            try wait(fd, events: Int16(POLLIN), deadline: deadline)
            let n = Darwin.read(fd, &buffer, min(buffer.count, count - data.count))
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            guard n > 0 else { throw SSHObservationClientError.disconnected }
            data.append(contentsOf: buffer.prefix(n))
        }
        return data
    }

    private func perform(_ request: SSHObservationRequest) throws -> SSHObservationResponse {
        try request.validate(); try start()
        guard let input, let output else { throw SSHObservationClientError.disconnected }
        let deadline = ContinuousClock.now + .seconds(timeout)
        let frame = try SSHObservationFraming.encode(request)
        let fd = input.fileHandleForWriting.fileDescriptor
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(fd, events: Int16(POLLOUT), deadline: deadline)
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0, errno == EINTR || errno == EAGAIN { continue }
                guard n > 0 else { throw SSHObservationClientError.disconnected }
                offset += n
            }
        }
        let readFD = output.fileHandleForReading.fileDescriptor
        let header = try readExactly(4, fd: readFD, deadline: deadline)
        let size = try SSHObservationFraming.bodyLength(fromHeader: header)
        let body = try readExactly(size, fd: readFD, deadline: deadline)
        let response = try SSHObservationFraming.decode(SSHObservationResponse.self, from: header + body)
        try response.correlates(with: request)
        return response
    }
}
#endif
