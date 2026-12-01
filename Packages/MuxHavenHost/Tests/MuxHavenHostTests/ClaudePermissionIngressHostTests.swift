#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

@Suite(.serialized)
struct ClaudePermissionIngressHostTests {
    /// The fixture orders admission, ACK and the first verdict; it must not race
    /// the helper's end-to-end 250 ms budget while the full suite loads the
    /// cooperative pool. `ClaudePermissionHookTests` owns the production
    /// admission deadline and fail-open checks.
    private static let fixtureAdmissionTimeout: Duration = .seconds(10)

    private func runtime() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("cpi-" + UUID().uuidString.prefix(8)))
    }

    private func request(_ id: UUID = UUID()) -> ClaudePermissionIngress.Request {
        ClaudePermissionIngress.Request(requestID: id, envelope: StatusIngressMessage(
            terminalID: TerminalSessionID(), source: .claudeCode,
            payload: Data(#"{"hook_event_name":"PermissionRequest","session_id":"x"}"#.utf8)))
    }

    @Test func acknowledgedRequestHoldsThenDeliversTheFirstVerdict() async throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: directory.appendingPathComponent("status.sock"))
        let seen = Locked<UUID?>(nil)
        let admitted = AsyncStream<Void>.makeStream()
        let proceed = AsyncStream<Void>.makeStream()
        let server = ClaudePermissionServer(socketURL: socket,
                                            admissionTimeout: Self.fixtureAdmissionTimeout)
        server.admit = { value, _, ack in
            seen.set(value.requestID)
            admitted.continuation.yield(())
            for await _ in proceed.stream { break }
            _ = ack()
        }
        try server.start(); defer { proceed.continuation.finish(); server.stop() }

        let pair = try connect(socket)
        defer { close(pair) }
        let incoming = request()
        try writeFrame(incoming, to: pair)
        try await nextValue(admitted.stream)
        #expect(seen.value == incoming.requestID)
        #expect(!frameIsReady(pair), "The server must not acknowledge before admission")
        proceed.continuation.yield(())
        let ack = try readFrame(pair, until: .now + .seconds(5))
        #expect(ack.kind == .accepted)
        #expect(ack.requestID == incoming.requestID)
        #expect(server.commitDecision(incoming.requestID, .allow))
        let verdict = try readFrame(pair, until: .now + .seconds(1))
        #expect(verdict.kind == .allow)
        #expect(verdict.requestID == incoming.requestID)
        #expect(!server.commitDecision(incoming.requestID, .deny),
                "A repeated first-click cannot redeem twice")
    }

    @Test func revokeAndPeerDisconnectReleaseThePendingQuestion() async throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: directory.appendingPathComponent("status.sock"))
        let closed = Locked<[UUID]>([])
        let server = ClaudePermissionServer(socketURL: socket,
                                            humanTimeout: .milliseconds(100),
                                            admissionTimeout: Self.fixtureAdmissionTimeout)
        server.admit = { _, _, ack in _ = ack() }
        server.onClose = { request, _ in closed.mutate { $0.append(request.requestID) } }
        try server.start(); defer { server.stop() }

        let first = try connect(socket)
        let firstRequest = request()
        try writeFrame(firstRequest, to: first)
        #expect(try readFrame(first, until: .now + .seconds(1)).kind == .accepted)
        server.revoke(firstRequest.requestID)
        #expect(try readFrame(first, until: .now + .seconds(1)).kind == .unavailable)
        close(first)

        let second = try connect(socket)
        let secondRequest = request()
        try writeFrame(secondRequest, to: second)
        #expect(try readFrame(second, until: .now + .seconds(1)).kind == .accepted)
        close(second)
        let deadline = ContinuousClock.now + .seconds(1)
        while !closed.value.contains(secondRequest.requestID), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(closed.value.contains(secondRequest.requestID),
                "The human deadline releases the pending question even when the peer disappeared")
    }

    @Test func questionAnswerIsDeliveredOnceWithoutAnExpiryNotification() async throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: directory.appendingPathComponent("status.sock"))
        let closed = Locked<[UUID]>([])
        let server = ClaudePermissionServer(socketURL: socket,
                                            admissionTimeout: Self.fixtureAdmissionTimeout)
        server.admit = { _, _, ack in _ = ack() }
        server.onClose = { request, _ in closed.mutate { $0.append(request.requestID) } }
        try server.start(); defer { server.stop() }

        let pair = try connect(socket)
        defer { close(pair) }
        let incoming = request()
        try writeFrame(incoming, to: pair)
        #expect(try readFrame(pair, until: .now + .seconds(1)).kind == .accepted)

        let answer = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [.init(
                question: "Which color?", header: "Color",
                options: [.init(label: "Red", description: "Warm", preview: nil),
                          .init(label: "Blue", description: "Cool", preview: "# Blue")],
                multiSelect: false)],
            answers: ["Blue"]))
        #expect(server.commitQuestionAnswers(incoming.requestID, answer))
        let verdict = try readFrame(pair, until: .now + .seconds(1))
        #expect(verdict.kind == .allow)
        #expect(verdict.isQuestionAnswer)
        #expect(verdict.requestID == incoming.requestID)
        #expect(verdict.questionAnswers == answer)
        #expect(!server.commitQuestionAnswers(incoming.requestID, answer),
                "A repeated answer cannot redeem the one-shot waiter")
        #expect(!server.commitDecision(incoming.requestID, .allow),
                "A plain allow cannot overwrite the first answer")
        try await Task.sleep(for: .milliseconds(50))
        #expect(!closed.value.contains(incoming.requestID),
                "A committed answer is not a disconnected or expired question")
    }

    @Test func questionAnswerBeforeAckOrWrongAttemptIsNotWritten() async throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: directory.appendingPathComponent("status.sock"))
        let entered = AsyncStream<Void>.makeStream()
        let proceed = AsyncStream<Void>.makeStream()
        let answer = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [.init(
                question: "Which color?", header: "Color",
                options: [.init(label: "Red", description: "Warm", preview: nil),
                          .init(label: "Blue", description: "Cool", preview: nil)],
                multiSelect: false)],
            answers: ["Red"]))
        let server = ClaudePermissionServer(socketURL: socket,
                                            admissionTimeout: Self.fixtureAdmissionTimeout)
        server.admit = { _, _, ack in
            entered.continuation.yield(())
            for await _ in proceed.stream { break }
            _ = ack()
        }
        try server.start(); defer { proceed.continuation.finish(); server.stop() }

        let pair = try connect(socket)
        defer { close(pair) }
        let incoming = request()
        try writeFrame(incoming, to: pair)
        try await nextValue(entered.stream)
        #expect(!server.commitQuestionAnswers(incoming.requestID, answer),
                "No answer is written before the ACK")
        proceed.continuation.yield(())
        #expect(try readFrame(pair, until: .now + .seconds(1)).kind == .accepted)
        #expect(!server.commitQuestionAnswers(incoming.requestID, answer, attempt: UUID()),
                "A different socket attempt cannot claim the waiter")
        #expect(server.commitQuestionAnswers(incoming.requestID, answer))
        let answerFrame = try readFrame(pair, until: .now + .seconds(1))
        #expect(answerFrame.kind == .allow)
        #expect(answerFrame.isQuestionAnswer)
    }

    @Test func expiredQuestionAnswerIsNotWritten() async throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: directory.appendingPathComponent("status.sock"))
        let closed = Locked<[UUID]>([])
        let server = ClaudePermissionServer(socketURL: socket, humanTimeout: .milliseconds(80),
                                            admissionTimeout: Self.fixtureAdmissionTimeout)
        server.admit = { _, _, ack in _ = ack() }
        server.onClose = { request, _ in closed.mutate { $0.append(request.requestID) } }
        try server.start(); defer { server.stop() }

        let pair = try connect(socket)
        defer { close(pair) }
        let incoming = request()
        try writeFrame(incoming, to: pair)
        #expect(try readFrame(pair, until: .now + .seconds(1)).kind == .accepted)
        #expect(try readFrame(pair, until: .now + .seconds(1)).kind == .unavailable)
        let answer = try #require(ClaudePermissionIngress.QuestionAnswers(
            questions: [.init(
                question: "Which color?", header: "Color",
                options: [.init(label: "Red", description: "Warm", preview: nil),
                          .init(label: "Blue", description: "Cool", preview: nil)],
                multiSelect: false)],
            answers: ["Red"]))
        #expect(!server.commitQuestionAnswers(incoming.requestID, answer))
        let deadline = ContinuousClock.now + .seconds(1)
        while !closed.value.contains(incoming.requestID), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(closed.value.contains(incoming.requestID))
    }

    @Test func malformedRequestGetsNoAcceptedFrame() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: directory.appendingPathComponent("status.sock"))
        let server = ClaudePermissionServer(socketURL: socket)
        server.admit = { _, _, ack in _ = ack() }
        try server.start(); defer { server.stop() }
        let fd = try connect(socket)
        defer { close(fd) }
        var malformed = Data("not-json".utf8); malformed.append(0x0A)
        _ = malformed.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, 0)
        #expect(count == 0, "Malformed frames close without inventing a decision")
    }

    @Test func helperGoneBeforeAckCannotAdmit() async throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = ClaudePermissionIngress.socketURL(
            statusSocketURL: directory.appendingPathComponent("status.sock"))
        let entered = AsyncStream<Void>.makeStream()
        let proceed = AsyncStream<Void>.makeStream()
        let result = AsyncStream<Bool>.makeStream()
        let server = ClaudePermissionServer(socketURL: socket,
                                            admissionTimeout: Self.fixtureAdmissionTimeout)
        server.admit = { _, _, ack in
            entered.continuation.yield(())
            for await _ in proceed.stream { break }
            result.continuation.yield(ack())
        }
        try server.start()
        defer { proceed.continuation.finish(); server.stop() }
        let fd = try connect(socket)
        defer { close(fd) }
        let incoming = request()
        try writeFrame(incoming, to: fd)
        try await nextValue(entered.stream)
        #expect(shutdown(fd, SHUT_RDWR) == 0)
        proceed.continuation.yield(())
        #expect(try await nextValue(result.stream) == false)
        #expect(!server.commitDecision(incoming.requestID, .allow))
    }

    @Test func unsignedLocalPeerIsRejectedByTheDefaultTrustBoundary() throws {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[0]); close(pair[1]) }
        #expect(!HostClaudePermissionPeerTrust.authenticate(descriptor: pair[0]),
                "A test process is not the exact installed desktop App")
    }

    // MARK: - Framing

    private func connect(_ url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd); throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { let code = errno; close(fd); throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return fd
    }

    private func writeFrame(_ request: ClaudePermissionIngress.Request, to fd: Int32) throws {
        var bytes = try JSONEncoder().encode(request)
        bytes.append(0x0A)
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                guard sent > 0 else { throw POSIXError(.EIO) }
                offset += sent
            }
        }
        // The helper keeps its write side open until the decision; EOF means the
        // helper disappeared. No shutdown here.
    }

    private func frameIsReady(_ fd: Int32) -> Bool {
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&item, 1, 0) > 0 && (item.revents & Int16(POLLIN)) != 0
    }

    private func readFrame(_ fd: Int32, until deadline: ContinuousClock.Instant) throws
        -> ClaudePermissionIngress.Reply {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 512)
        while ContinuousClock.now < deadline {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let frame = Data(buffer[..<newline])
                return try JSONDecoder().decode(ClaudePermissionIngress.Reply.self, from: frame)
            }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = Int32(max(1, remaining.seconds * 1_000 + remaining.attoseconds / 1_000_000_000_000_000))
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, milliseconds)
            if ready <= 0 { break }
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 { break }
            buffer.append(contentsOf: chunk.prefix(count))
        }
        throw POSIXError(.ETIMEDOUT)
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
#endif
