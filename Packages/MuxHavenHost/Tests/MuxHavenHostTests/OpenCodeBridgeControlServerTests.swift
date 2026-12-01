#if canImport(Darwin)
import Darwin
import Foundation
import MuxHavenCore
import MuxHavenIngress
import Testing
@testable import MuxHavenHost

@Suite(.serialized)
struct OpenCodeBridgeControlServerTests {
    // The test clock/inbox use their lock across the worker and test executor.
    private final class Inbox: @unchecked Sendable {
        let lock = NSLock()
        var messages: [(UUID, OpenCodeBridgeControlMessage)] = [], closed: [UUID] = []
        var instant = ContinuousClock.now
        func append(_ id: UUID, _ message: OpenCodeBridgeControlMessage) { lock.withLock { messages.append((id, message)) } }
        func close(_ id: UUID) { lock.withLock { closed.append(id) } }
        var count: Int { lock.withLock { messages.count } }
        var closeCount: Int { lock.withLock { closed.count } }
        var first: UUID? { lock.withLock { messages.first?.0 } }
        func now() -> ContinuousClock.Instant { lock.withLock { instant } }
        func advance(_ duration: Duration) { lock.withLock { instant += duration } }
    }
    private func directory() throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: URL(fileURLWithPath: "/private/tmp/mh-tab-" + UUID().uuidString.prefix(8)))
    }
    private func connect(_ path: URL) throws -> Int32 {
        let fd = try IngressSocket.make(); var address = try IngressSocket.address(path)
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard result == 0 || errno == EINPROGRESS else { close(fd); throw POSIXError(.ECONNREFUSED) }; return fd
    }
    private func write(_ bytes: Data, to fd: Int32) throws {
        let n = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        guard n == bytes.count else { throw POSIXError(.EIO) }
    }
    private func hello(pid: Int32 = getpid()) throws -> Data {
        try OpenCodeBridgeControlWire.encode(.hello(terminalID: .init(), bridgeID: UUID(), providerVersion: "2.2.5", ownerPID: pid))
    }
    // The worker shares the machine with the parallel suite; this bounds only a
    // failing wait, so it is generous enough to absorb scheduler stalls.
    private func eventually(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }
    @Test func version225ControlHelloDecodesAtBoundary() async throws {
        let dir = try directory(), inbox = Inbox()
        let socket = dir.appendingPathComponent("b")
        let server = OpenCodeBridgeControlServer(socketURL: socket, onMessage: inbox.append, onClose: inbox.close, now: inbox.now)
        try server.start(); defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let valid = try connect(socket), wrong = try connect(socket)
        defer { close(valid); close(wrong) }
        try write(try OpenCodeBridgeControlWire.encode(.hello(
            terminalID: .init(), bridgeID: UUID(), providerVersion: "2.2.5", ownerPID: getpid())), to: valid)
        // The private transport validates shape/owner PID; the launch-context/version match
        // that rejects a foreign OpenCode lifetime belongs to HostedTerminal admission.
        try write(try OpenCodeBridgeControlWire.encode(.hello(
            terminalID: .init(), bridgeID: UUID(), providerVersion: "2.2.5", ownerPID: getpid() + 1000)), to: wrong)
        try await eventually { inbox.count == 1 }
        #expect(inbox.first != nil)
    }

    @Test func launchEndpointIsFixedAndSharedWithManagedAdapters() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let runtime = try HostRuntime(configuration: .init(runtimeBase: dir))
        defer { runtime.removeAll() }
        #expect(runtime.controlSocket == runtime.root.appendingPathComponent("b"))
        var context = HarnessLaunchContext(runtimeDirectory: try runtime.terminalDirectory(.init()),
            statusSocket: runtime.socket, hookExecutable: URL(fileURLWithPath: "/usr/bin/true"), harnessExecutable: "/usr/bin/true")
        context.environment = ["HOME": dir.path]; context.openCodeProfile = .v2_1_4
        let launch = try context.launch(for: .opencode, terminalID: .init())
        #expect(launch.environment[MuxHavenEnvironment.openCodeControlSocket] == runtime.controlSocket.path)
    }
    @Test func privateEndpointRejectsUnsafeParentAndPreservesReplacement() async throws {
        let dir = try directory(), inbox = Inbox()
        let socket = dir.appendingPathComponent("b")
        let server = OpenCodeBridgeControlServer(socketURL: socket, onMessage: inbox.append, onClose: inbox.close)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        try server.start()
        let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(unlink(socket.path) == 0)
        try Data("replacement".utf8).write(to: socket)
        server.stop()
        #expect(try String(contentsOf: socket, encoding: .utf8) == "replacement")
        #expect(chmod(dir.path, 0o755) == 0)
        let unsafe = OpenCodeBridgeControlServer(socketURL: dir.appendingPathComponent("c"), onMessage: inbox.append, onClose: inbox.close)
        #expect(throws: (any Error).self) { try unsafe.start() }
        #expect(chmod(dir.path, 0o700) == 0)
    }
    @Test func fragmentedFramesDoNotBlockHealthyPeerAndWrongPIDIsRejected() async throws {
        let dir = try directory(), inbox = Inbox()
        let socket = dir.appendingPathComponent("b")
        let server = OpenCodeBridgeControlServer(socketURL: socket, onMessage: inbox.append, onClose: inbox.close, now: inbox.now)
        try server.start(); defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let slow = try connect(socket), valid = try connect(socket), wrong = try connect(socket)
        defer { close(slow); close(valid); close(wrong) }
        try write(Data([0, 0]), to: slow)
        let frame = try hello()
        try write(Data(frame.prefix(3)), to: valid); try write(Data(frame.dropFirst(3)), to: valid)
        try write(try hello(pid: getpid() + 1000), to: wrong)
        try await eventually { inbox.count == 1 }
        let peer = try #require(inbox.first)
        server.renewLease(peer)
        try server.send(.welcome(bridgeID: UUID(), reportRevision: 3, openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1), to: peer)
        inbox.advance(.milliseconds(251))
        try await eventually { inbox.closeCount >= 2 }
        #expect(inbox.count == 1)
    }
    @Test func authenticatedIdleLeaseAndStartedFrameDeadlineAreBounded() async throws {
        let dir = try directory(), inbox = Inbox(), socketName = "b"
        let socket = dir.appendingPathComponent(socketName)
        let server = OpenCodeBridgeControlServer(socketURL: socket, onMessage: inbox.append, onClose: inbox.close, now: inbox.now)
        try server.start(); defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let fd = try connect(socket); defer { close(fd) }
        try write(try hello(), to: fd); try await eventually { inbox.count == 1 }
        let peer = try #require(inbox.first); server.renewLease(peer)
        try await Task.sleep(for: .milliseconds(40))
        inbox.advance(.seconds(14)); try await Task.sleep(for: .milliseconds(40))
        #expect(inbox.closeCount == 0)
        inbox.advance(.seconds(1)); try await eventually { inbox.closeCount == 1 }
        let partial = try connect(socket); defer { close(partial) }
        try write(try hello(), to: partial); try await eventually { inbox.count == 2 }
        // A claimed body exceeding the bound is refused before allocating it.
        try write(Data([0, 0, 16, 1]), to: partial)
        try await eventually { inbox.closeCount == 2 }
    }
    @Test func admissionIsLimitedToThirtyTwoPeers() async throws {
        let dir = try directory(), inbox = Inbox()
        let socket = dir.appendingPathComponent("b")
        let server = OpenCodeBridgeControlServer(socketURL: socket, onMessage: inbox.append, onClose: inbox.close, now: inbox.now)
        try server.start(); var clients: [Int32] = []
        defer { for fd in clients { close(fd) }; server.stop(); try? FileManager.default.removeItem(at: dir) }
        for index in 1...32 {
            let fd = try connect(socket); clients.append(fd); try write(try hello(), to: fd)
            try await eventually { inbox.count == index }
        }
        let overflow = try connect(socket); clients.append(overflow)
        try await eventually { var byte: UInt8 = 0; return recv(overflow, &byte, 1, 0) == 0 }
        try await Task.sleep(for: .milliseconds(50)); #expect(inbox.count == 32)
        inbox.advance(.milliseconds(251)); try await eventually { inbox.closeCount == 32 }
    }
}
#endif
