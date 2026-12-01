#if canImport(Darwin)
import Darwin
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(1)))
struct HostReadOnlyBridgeTests {
    @Test func legacyHostOnlyReceivesWhitelistAndFreshHostIDs() async throws {
        let fixture = try ObservationHostFixture()
        defer { fixture.stop() }
        let bridge = HostReadOnlyBridge(paths: fixture.paths)
        let helloRequest = SSHObservationRequest.hello()
        let hello = await bridge.respond(to: helloRequest)
        try hello.correlates(with: helloRequest)
        guard case .hello(let provenance) = hello.body else { Issue.record("Expected hello"); return }
        #expect(provenance.hostWireVersion == 1)
        let generation = try #require(hello.generation)
        let listRequest = SSHObservationRequest.list(generation: generation)
        let list = await bridge.respond(to: listRequest)
        try list.correlates(with: listRequest)
        guard case .sessions(let sessions) = list.body else { Issue.record("Expected sessions"); return }
        #expect(sessions.map(\.id) == [fixture.session.id])
        let preview = await bridge.respond(to: .preview(fixture.session.id, generation: generation))
        guard case .preview(let text) = preview.body else { Issue.record("Expected preview"); return }
        #expect(text.lines == ["synthetic viewport"])
        let unknown = await bridge.respond(to: .preview(TerminalSessionID(), generation: generation))
        #expect(unknown.body == .failure(.init(code: .unknownSession)))
        let stale = await bridge.respond(to: .list(generation: UUID()))
        #expect(stale.body == .failure(.init(code: .generationChanged)))
        let expired = await bridge.respond(to: .list(generation: generation, issuedAt: .distantPast))
        #expect(expired.body == .failure(.init(code: .requestExpired)))
        await bridge.close()
        #expect(fixture.operations == ["hello", "list", "preview"])
        #expect(!fixture.requestIDs.contains(helloRequest.id))
        #expect(!fixture.requestIDs.contains(listRequest.id))
    }

    @Test func generationChangeAndUnlistedPreviewAreRejected() async throws {
        let fixture = try ObservationHostFixture(mode: .changedGeneration)
        defer { fixture.stop() }
        let bridge = HostReadOnlyBridge(paths: fixture.paths)
        _ = try await bridge.handshake()
        await #expect(throws: HostReadOnlyBridgeError.unknownSession) {
            _ = try await bridge.preview(fixture.session.id, lines: 10)
        }
        await #expect(throws: HostReadOnlyBridgeError.generationChanged) { _ = try await bridge.list() }
        await bridge.close()
        #expect(fixture.operations == ["hello", "list"])
    }

    @Test func incompatibleHostIsRejected() async throws {
        let fixture = try ObservationHostFixture(mode: .unsupportedVersion)
        defer { fixture.stop() }
        let bridge = HostReadOnlyBridge(paths: fixture.paths)
        await #expect(throws: HostReadOnlyBridgeError.unsupportedHostWireVersion(2)) {
            _ = try await bridge.handshake()
        }
        await bridge.close()
    }

    @Test(arguments: [ObservationHostFixture.Mode.silent, .wrongID])
    func deadlineClosesUnansweredOrUncorrelatedRequest(mode: ObservationHostFixture.Mode) async throws {
        let fixture = try ObservationHostFixture(mode: mode)
        defer { fixture.stop() }
        let bridge = HostReadOnlyBridge(paths: fixture.paths, requestDeadline: .milliseconds(100))
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) { _ = try await bridge.handshake() }
        // Leave scheduler headroom in the full PTY suite, while catching the old 30s RPC drain.
        #expect(start.duration(to: .now) < .seconds(10))
        await bridge.close()
        #expect(fixture.operations == ["hello"])
    }

    @Test func cancellationClosesOnlyObservationSocket() async throws {
        let fixture = try ObservationHostFixture(mode: .silent)
        defer { fixture.stop() }
        let bridge = HostReadOnlyBridge(paths: fixture.paths)
        let request = Task { try await bridge.handshake() }
        while fixture.operations.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        request.cancel()
        await #expect(throws: (any Error).self) { _ = try await request.value }
        await bridge.close()
        #expect(fixture.operations == ["hello"])
    }

    @Test func maliciousOperationsNeverDecodeAtBoundary() throws {
        for operation in ["attach", "subscribe", "input", "resize", "focus", "create", "terminate", "stopIfIdle", "cancel", "unknown"] {
            let request = SSHObservationRequest.hello()
            var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            object["operation"] = [operation: [:]]
            let body = try JSONSerialization.data(withJSONObject: object)
            let frame = try SSHObservationFraming.header(forBodyCount: body.count) + body
            #expect(throws: (any Error).self) { try SSHObservationFraming.decode(SSHObservationRequest.self, from: frame) }
        }
    }
}

/// Lock owns callback state; accept worker is joined and socket closed before cleanup.
final class ObservationHostFixture: @unchecked Sendable {
    enum Mode: Sendable { case normal, changedGeneration, unsupportedVersion, helloRefused, silent, wrongID }
    let paths: HostServicePaths
    let session = TerminalSession(title: "fixture", workingDirectory: "/synthetic", harness: .shell)
    private let listener: Int32
    private let generation = UUID()
    private let mode: Mode
    private let lock = NSLock(), group = DispatchGroup()
    private var connection: HostSocketConnection?
    private var calls: [String] = [], ids: [UUID] = []
    var operations: [String] { lock.withLock { calls } }
    var requestIDs: [UUID] { lock.withLock { ids } }

    init(mode: Mode = .normal) throws {
        self.mode = mode
        paths = try HostServicePaths(namespace: "test.observe." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        var address = try hostSocketAddress(paths.socket)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener); throw POSIXError(.EIO)
        }
        group.enter()
        Thread.detachNewThread { [self] in
            defer { group.leave() }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            let peer = HostSocketConnection(descriptor: fd, maxReceived: SSHObservationWire.maximumBodyBytes)
            lock.withLock { connection = peer }
            peer.start(onFrame: { [weak self, weak peer] data in
                guard let self, let peer else { return }
                do {
                    let request = try JSONDecoder().decode(HostRequest.self, from: data)
                    let body: HostResponse.Body
                    let tag: String
                    var responseGeneration = generation
                    switch request.operation {
                    case .hello:
                        tag = "hello"
                        if mode == .helloRefused {
                            body = .failure(.launchFailed("The app and background Host use incompatible protocols"))
                        } else {
                            body = .hello(HostHello(version: mode == .unsupportedVersion ? 2 : 1, hostID: UUID(), generation: generation))
                        }
                    case .list:
                        tag = "list"; body = .sessions([session], false)
                        if mode == .changedGeneration { responseGeneration = UUID() }
                    case .preview:
                        tag = "preview"; body = .preview(["synthetic viewport"])
                    default: tag = "forbidden"; body = .ok
                    }
                    lock.withLock { calls.append(tag); ids.append(request.id) }
                    guard mode != .silent else { return }
                    try peer.send(HostResponse(id: mode == .wrongID ? UUID() : request.id, generation: responseGeneration, body: body))
                } catch { peer.close() }
            }, onClose: {})
        }
    }

    func stop() {
        _ = shutdown(listener, SHUT_RDWR)
        group.wait()
        Darwin.close(listener)
        lock.withLock { connection }?.close()
        // Test-owned synthetic runtime only; no user namespace or Host is touched.
        try? FileManager.default.removeItem(at: paths.directory)
    }
}
#endif
