#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing

@Suite(.serialized)
struct AgentMessagingClientTests {
    private func runtime() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("am-" + UUID().uuidString.prefix(8)))
    }

    private func request(_ operation: AgentMessagingOperation = .list) -> AgentMessagingRequest {
        AgentMessagingRequest(identity: .terminal(id: UUID().uuidString, credential: "token"),
                              operation: operation)
    }

    @Test func roundTripsOneTypedRequestAndResponse() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let session = AgentMessagingSession(
            terminalID: UUID().uuidString, shortID: "12345678", name: "Build API",
            harness: .claudeCode, directory: "/tmp/repo", branch: "main",
            status: .working, availability: .receivesNow)
        let response = AgentMessagingResponse.listed([session])
        let server = try AgentMessagingTestServer(socketURL: socket, responses: [.success(response)])
        defer { server.stop() }
        let incoming = request()
        let received = try AgentMessagingClient.send(incoming, to: socket, timeout: .seconds(2))
        #expect(received == response)
        let captured = try #require(server.requests.first)
        #expect(captured.operation == .list)
        #expect(captured.identity == incoming.identity)
    }

    @Test func missingEndpointIsUnavailableWithoutRetry() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: AgentMessagingClientError.unavailable) {
            try AgentMessagingClient.send(request(), to: directory.appendingPathComponent("missing"),
                                          timeout: .milliseconds(250))
        }
    }

    @Test func wrongSocketPermissionsAreUnavailable() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let listener = try AgentMessagingTestServer.listen(at: socket, mode: 0o666)
        defer { close(listener) }
        #expect(throws: AgentMessagingClientError.unavailable) {
            try AgentMessagingClient.send(request(), to: socket, timeout: .milliseconds(250))
        }
    }

    @Test func unsupportedHostVersionIsReportedAsAnUpgradeNotAnUnknownOutcome() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let response = AgentMessagingResponse(version: AgentMessagingProtocol.version + 1, sessions: [])
        let server = try AgentMessagingTestServer(socketURL: socket, responses: [.success(response)])
        defer { server.stop() }
        let received = AgentMessagingProtocol.version + 1
        #expect(throws: AgentMessagingClientError.unsupportedVersion(received: received)) {
            try AgentMessagingClient.send(request(), to: socket, timeout: .seconds(2))
        }
    }

    @Test func eofAfterTheCompleteRequestIsAnUnknownOutcome() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let server = try AgentMessagingTestServer(socketURL: socket, responses: [.closeWithoutReply])
        defer { server.stop() }
        #expect(throws: AgentMessagingClientError.outcomeUnknown) {
            try AgentMessagingClient.send(request(), to: socket, timeout: .seconds(2))
        }
        #expect(server.requests.count == 1)
    }

    @Test func malformedOrAmbiguousRepliesAreUnknownOutcomes() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let session = AgentMessagingSession(
            shortID: "12345678", name: "Build API", harness: .claudeCode,
            directory: "/tmp/repo", status: .idle, availability: .receivesNow)
        let ambiguous = AgentMessagingResponse(sessions: [session],
                                               receipt: .refused("two"))
        let server = try AgentMessagingTestServer(
            socketURL: socket,
            responses: [.raw(Data("not-json\n".utf8)), .success(ambiguous)])
        defer { server.stop() }
        #expect(throws: AgentMessagingClientError.outcomeUnknown) {
            try AgentMessagingClient.send(request(), to: socket, timeout: .seconds(2))
        }
        #expect(throws: AgentMessagingClientError.outcomeUnknown) {
            try AgentMessagingClient.send(request(), to: socket, timeout: .seconds(2))
        }
    }

    @Test func invalidOrOversizedRequestsNeverConnect() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let server = try AgentMessagingTestServer(socketURL: socket, responses: [])
        defer { server.stop() }
        let tooLong = AgentMessagingOperation.send(
            target: "Build API",
            message: String(repeating: "x", count: AgentMessagingProtocol.maximumMessageBytes + 1))
        #expect(throws: AgentMessagingClientError.invalidRequest) {
            try AgentMessagingClient.send(
                AgentMessagingRequest(identity: .terminal(id: UUID().uuidString, credential: "token"),
                                      operation: tooLong),
                to: socket, timeout: .milliseconds(250))
        }
        #expect(server.requests.isEmpty)
    }

    @Test func replyFixtureCompletesInterruptedAndShortWrites() {
        let frame = Data("reply frame\n".utf8)
        var written = Data(), attempts = 0
        let complete = AgentMessagingTestServer.writeAll(frame, to: -1) { _, base, count in
            attempts += 1
            switch attempts {
            case 1:
                errno = EINTR
                return -1
            case 2:
                let partial = min(2, count)
                written.append(Data(bytes: base!, count: partial))
                return partial
            case 3:
                errno = EINTR
                return -1
            default:
                written.append(Data(bytes: base!, count: count))
                return count
            }
        }
        #expect(complete)
        #expect(attempts == 4)
        #expect(written == frame)
    }

    @Test func replyFixtureStopsOnAFatalSendErrorInsteadOfRetrying() {
        var attempts = 0
        let complete = AgentMessagingTestServer.writeAll(Data("reply\n".utf8), to: -1) { _, _, _ in
            attempts += 1
            errno = EPIPE
            return -1
        }
        #expect(!complete)
        #expect(attempts == 1)
    }
}

/// A bounded same-process peer for client tests. It accepts exactly one
/// connection per scripted response, decodes the newline-delimited request and
/// closes after writing the reply.
final class AgentMessagingTestServer: @unchecked Sendable {
    enum Script: Sendable {
        case success(AgentMessagingResponse)
        case raw(Data)
        case closeWithoutReply
    }

    private let listener: Int32
    private let scripts: [Script]
    private let lock = NSLock()
    private var storedRequests: [AgentMessagingRequest] = []
    private var stopped = false
    private var thread: Thread?
    private let done = DispatchSemaphore(value: 0)

    var requests: [AgentMessagingRequest] { lock.withLock { storedRequests } }

    init(socketURL: URL, responses: [Script]) throws {
        self.scripts = responses
        listener = try Self.listen(at: socketURL)
        thread = Thread { [weak self] in self?.run() }
        thread?.start()
    }

    func stop() {
        lock.withLock { stopped = true }
        _ = done.wait(timeout: .now() + .seconds(2))
        close(listener)
    }

    static func listen(at url: URL, mode: mode_t = 0o600) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd); throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(url.path, mode) == 0, Darwin.listen(fd, 16) == 0 else {
            let code = errno; close(fd); throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    private func run() {
        defer { done.signal() }
        var index = 0
        while index < scripts.count, !lock.withLock({ stopped }) {
            var item = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 50)
            if ready < 0 && errno != EINTR { return }
            guard ready > 0 else { continue }
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else { continue }
            let script = scripts[index]
            index += 1
            do {
                defer { close(peer) }
                if case .closeWithoutReply = script {
                    if let request = try? readRequest(peer) {
                        lock.withLock { storedRequests.append(request) }
                    }
                    continue
                }
                guard let request = try? readRequest(peer) else { return }
                lock.withLock { storedRequests.append(request) }
                switch script {
                case let .success(response):
                    write(response: response, to: peer)
                case let .raw(data):
                    _ = Self.writeAll(data, to: peer)
                case .closeWithoutReply:
                    break
                }
            }
        }
    }

    private func readRequest(_ fd: Int32) throws -> AgentMessagingRequest {
        var bytes = Data(), chunk = [UInt8](repeating: 0, count: 4_096)
        while bytes.count <= AgentMessagingProtocol.maximumRequestBytes {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count > 0 {
                bytes.append(contentsOf: chunk.prefix(count))
                if let newline = bytes.firstIndex(of: 0x0A) {
                    return try JSONDecoder().decode(AgentMessagingRequest.self,
                                                    from: Data(bytes[..<newline]))
                }
            } else if count == 0 {
                throw POSIXError(.EPIPE)
            } else if errno != EINTR {
                throw POSIXError(.EIO)
            }
        }
        throw POSIXError(.EMSGSIZE)
    }

    private func write(response: AgentMessagingResponse, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        _ = Self.writeAll(data, to: fd)
    }

    /// Writes every byte of `data` before returning. One POSIX `send` may be
    /// interrupted by a signal or complete only partially; the client treats a
    /// truncated reply as an unknown outcome, so this bounded peer must frame
    /// the whole reply exactly like the Host does. `call` is injected so the
    /// interrupted/short-write paths are covered deterministically.
    @discardableResult
    static func writeAll(_ data: Data, to fd: Int32,
                         call: (Int32, UnsafeRawPointer?, Int) -> Int = { Darwin.send($0, $1, $2, 0) }) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { raw in
            while offset < raw.count {
                let sent = call(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if sent > 0 {
                    offset += sent
                } else if sent < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}
#endif
