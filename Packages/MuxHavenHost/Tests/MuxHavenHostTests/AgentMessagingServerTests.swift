#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost
import Testing

@Suite(.serialized)
struct AgentMessagingServerTests {
    private func runtime() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ams-" + UUID().uuidString.prefix(8)))
    }

    private func request(_ operation: AgentMessagingOperation = .list) -> AgentMessagingRequest {
        AgentMessagingRequest(identity: .terminal(id: UUID().uuidString, credential: "token"),
                              operation: operation)
    }

    @Test func roundTripsListAndSendThroughThePrivateSocket() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let seen = LockedBox<[AgentMessagingRequest]>([])
        let session = AgentMessagingSession(
            shortID: "12345678", name: "Build API", harness: .claudeCode,
            directory: "/tmp/repo", branch: "main", status: .idle,
            availability: .receivesNow)
        let server = AgentMessagingServer(socketURL: socket) { request in
            seen.mutate { $0.append(request) }
            switch request.operation {
            case .list:
                return .listed([session])
            case .send:
                return .receipt(.init(outcome: .queued, explanation: "Queued — not delivered."))
            case .answer:
                return .receipt(.init(outcome: .submitted, explanation: "Submitted."))
            }
        }
        try server.start()
        defer { server.stop() }

        let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        let list = try AgentMessagingClient.send(request(), to: socket, timeout: .seconds(2))
        #expect(list.sessions == [session])
        let sent = try AgentMessagingClient.send(
            request(.send(target: "12345678", message: "hello")), to: socket, timeout: .seconds(2))
        #expect(sent.receipt?.outcome == .queued)
        #expect(seen.value.count == 2)
        #expect(seen.value.last?.operation == .send(target: "12345678", message: "hello"))
    }

    @Test func malformedOrOversizedFramesNeverReachTheHandler() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let seen = LockedBox<Int>(0)
        let server = AgentMessagingServer(socketURL: socket) { _ in
            seen.mutate { $0 += 1 }
            return .listed([])
        }
        try server.start(); defer { server.stop() }

        try sendAndExpectClose(Data("not-json\n".utf8), to: socket)
        var oversized = Data(repeating: 65, count: AgentMessagingProtocol.maximumRequestBytes + 1)
        oversized.append(0x0A)
        try sendAndExpectClose(oversized, to: socket)
        // A current-version frame with a malformed identity also closes before
        // the handler; only the whole-request decode boundary sees it.
        try sendAndExpectClose(Data(
            #"{"version":\#(AgentMessagingProtocol.version),"identity":{"type":"terminal"},"operation":{"type":"list"}}"#
                .utf8), to: socket)
        #expect(seen.value == 0)
    }

    @Test func stopRemovesOnlyItsOwnSocket() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let server = AgentMessagingServer(socketURL: socket) { _ in .listed([]) }
        try server.start()
        #expect(FileManager.default.fileExists(atPath: socket.path))
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socket.path))
    }

    @Test func mismatchedOrMissingVersionNeverReachesTheHandler() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let seen = LockedBox<Int>(0)
        let server = AgentMessagingServer(socketURL: socket) { _ in
            seen.mutate { $0 += 1 }
            return .listed([])
        }
        try server.start(); defer { server.stop() }

        let current = request()
        // A decodable request from another revision gets a current-version
        // refusal that the client reports as an upgrade, and never runs the
        // handler.
        let mismatched = AgentMessagingRequest(version: AgentMessagingProtocol.version + 1,
                                               identity: current.identity, operation: .list)
        let mismatchFrames = try exchange(try JSONEncoder().encode(mismatched), to: socket)
        #expect(mismatchFrames.count == 1)
        let mismatch = try JSONDecoder().decode(AgentMessagingResponse.self, from: mismatchFrames[0])
        #expect(mismatch.version == AgentMessagingProtocol.version)
        #expect(mismatch.receipt?.outcome == .refused)
        #expect(seen.value == 0)

        // A legacy 1.x frame has no discriminator at all. It is rejected before
        // any handler side effect with the same upgrade-detectable response.
        var legacy = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(current)) as? [String: Any])
        legacy.removeValue(forKey: "version")
        let legacyFrames = try exchange(try JSONSerialization.data(withJSONObject: legacy),
                                        to: socket)
        #expect(legacyFrames.count == 1)
        let legacyResponse = try JSONDecoder().decode(AgentMessagingResponse.self, from: legacyFrames[0])
        #expect(legacyResponse.version == AgentMessagingProtocol.version)
        #expect(legacyResponse.receipt?.outcome == .refused)
        #expect(seen.value == 0)
    }

    @Test func handlerTimeoutReturnsUnknownWithoutASecondLateWrite() async throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let completed = LockedBox<Int>(0)
        let server = AgentMessagingServer(socketURL: socket, handlerTimeout: .milliseconds(80)) { _ in
            // Non-cancellable: this models a handler that has already dispatched
            // and can only report after the Host stopped waiting.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                    completed.mutate { $0 += 1 }
                    continuation.resume(returning: .receipt(
                        .init(outcome: .submitted, explanation: "late provider acceptance")))
                }
            }
        }
        try server.start(); defer { server.stop() }

        let frames = try exchange(try JSONEncoder().encode(request(.send(target: "12345678",
                                                                        message: "hello"))),
                                  to: socket)
        #expect(frames.count == 1)
        let response = try JSONDecoder().decode(AgentMessagingResponse.self, from: frames[0])
        #expect(response.receipt?.outcome == .unknown)
        #expect(response.receipt?.explanation == AgentMessagingReceiptText.unknownHostTimeout)

        // The handler finishes late. The one-shot claim must discard its result
        // rather than writing a second response on a closed or reused descriptor.
        try await Task.sleep(for: .milliseconds(400))
        #expect(completed.value == 1)
    }

    @Test func lateHandlerCannotWinBeforeTheTimeoutTaskClaims() throws {
        let directory = try runtime(); defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("a")
        let timer = AsyncStream<Void>.makeStream()
        defer { timer.continuation.finish() }
        let server = AgentMessagingServer(socketURL: socket, handlerTimeout: .milliseconds(10),
                                          beforeTimeoutClaim: {
            for await _ in timer.stream {}
        }) { _ in
            // The handler starts after admission. Its completion is past the
            // deadline, but the timer cannot claim until after the socket reply.
            try? await Task.sleep(for: .milliseconds(30))
            return .receipt(.init(outcome: .submitted, explanation: "late acceptance"))
        }
        try server.start(); defer { server.stop() }
        let frames = try exchange(try JSONEncoder().encode(request(.send(target: "12345678", message: "hi"))),
                                  to: socket)
        try #require(frames.count == 1)
        let response = try JSONDecoder().decode(AgentMessagingResponse.self, from: frames[0])
        #expect(response.receipt?.outcome == .unknown)
        #expect(response.receipt?.explanation == AgentMessagingReceiptText.unknownHostTimeout)
    }

    /// Sends one newline-terminated frame and reads every newline-delimited
    /// response until EOF.
    private func exchange(_ frame: Data, to socketPath: URL) throws -> [Data] {
        var data = frame
        data.append(0x0A)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else { throw POSIXError(.EIO) }
        }
        guard shutdown(fd, SHUT_WR) == 0 else { throw POSIXError(.EIO) }
        var frames: [Data] = [], buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            while let newline = buffer.firstIndex(of: 0x0A) {
                frames.append(Data(buffer[..<newline]))
                buffer.removeSubrange(...newline)
            }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 50)
            if ready > 0 {
                let count = recv(fd, &chunk, chunk.count, 0)
                if count > 0 { buffer.append(contentsOf: chunk.prefix(count)) }
                else if count == 0 { break }
                else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { break }
            } else if ready < 0 && errno != EINTR { break }
        }
        while let newline = buffer.firstIndex(of: 0x0A) {
            frames.append(Data(buffer[..<newline]))
            buffer.removeSubrange(...newline)
        }
        return frames
    }

    private func sendAndExpectClose(_ data: Data, to socketPath: URL) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
        _ = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        var byte: UInt8 = 0
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, 20)
            if ready > 0 {
                if recv(fd, &byte, 1, 0) == 0 { return }
            } else if ready < 0 && errno != EINTR {
                throw POSIXError(.EIO)
            }
        }
        throw POSIXError(.ETIMEDOUT)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
#endif
