#if canImport(Darwin)
import Foundation
import Testing
import Darwin
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

struct OpenCodeServiceServerTests {
    private final class CompletionFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func fire() { lock.lock(); fired = true; lock.unlock() }
        var isFired: Bool { lock.withLock { fired } }
    }

    private func query(_ operation: OpenCodeServiceRequest.Operation, _ url: URL) async throws -> OpenCodeServiceResponse {
        try await Task.detached { try OpenCodeServiceClient.request(.init(operation: operation), to: url, until: .now + TestDeadline.progress) }.value
    }
    private func run(firstFrameTimeout: Int = 3, _ body: (OpenCodeServiceFixture, OpenCodeServiceSnapshot, UUID, URL, OpenCodeServiceRegistry, OpenCodeServiceServer) async throws -> Void) async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot(), generation = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = f.root.appendingPathComponent("g")
        let server = OpenCodeServiceServer(socketURL: path, registry: registry, firstFrameTimeout: firstFrameTimeout) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            return snapshot
        }
        try server.start()
        do { try await body(f, snapshot, generation, path, registry, server) }
        catch { await server.stop(); await registry.shutdown(); throw error }
        await server.stop(); await registry.shutdown()
    }
    private func acquire(_ s: OpenCodeServiceSnapshot, _ generation: UUID, terminalID: TerminalSessionID = TerminalSessionID()) -> OpenCodeServiceAcquire {
        .init(hostGeneration: generation, launch: .init(terminalID: terminalID, bridgeID: UUID()), authorization: generation,
              executablePath: s.runtime.executable.path, reportedVersion: s.key.version, workingDirectory: s.workingDirectory, environment: s.serverEnvironment)
    }
    private func ticket(_ response: OpenCodeServiceResponse) throws -> OpenCodeServiceTicket {
        guard case .reserved(let ticket) = response.body else { throw OpenCodeServiceError.invalidRequest }; return ticket
    }
    private func startBoundClient(path: URL, root: URL, ownershipLock: URL, acquire: OpenCodeServiceAcquire,
                                  ticketFile: URL? = nil) throws -> (child: Process, input: Pipe, gate: URL) {
        let inputFile = root.appendingPathComponent("request-" + UUID().uuidString + ".json")
        let gate = root.appendingPathComponent("bound-" + UUID().uuidString)
        let request = OpenCodeServiceRequest(operation: .acquire(acquire))
        guard let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any],
              let body = object["body"] else { throw OpenCodeServiceError.invalidRequest }
        let directory = try IngressDirectory(root, create: false)
        try directory.writePrivateFile(.init(url: inputFile, contents: JSONSerialization.data(withJSONObject: body)), until: .now + .seconds(1))
        let program = #"""
        import socket,struct,json,uuid,sys,os,fcntl,threading
        ownership_lock=os.environ.get('FAKE_OWNERSHIP_LOCK')
        if ownership_lock:
            def watch_owner():
                try:
                    owner=os.open(ownership_lock, os.O_RDWR)
                    fcntl.flock(owner, fcntl.LOCK_EX)
                except Exception:
                    return
                os._exit(70)
            threading.Thread(target=watch_owner,daemon=True).start()
        def rpc(kind,body):
            s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
            data=json.dumps({'revision':1,'id':str(uuid.uuid4()),'type':kind,'body':body}).encode()
            s.sendall(struct.pack('>I',len(data))+data)
            def read(n):
                result=b''
                while len(result)<n:
                    chunk=s.recv(n-len(result))
                    if not chunk: raise RuntimeError('broker closed')
                    result+=chunk
                return result
            n=struct.unpack('>I',read(4))[0]; response=json.loads(read(n)); s.close()
            if response['type']=='failure': raise RuntimeError('broker rejected')
            return response['body']
        ticket=rpc('acquire',json.load(open(sys.argv[2])))
        rpc('awaitReady',ticket); rpc('bind',ticket)
        with open(sys.argv[3],'w') as f: f.write(ticket['serviceGeneration'])
        os.chmod(sys.argv[3],0o600)
        if len(sys.argv)>4:
            with open(sys.argv[4],'w') as f: f.write(json.dumps(ticket))
            os.chmod(sys.argv[4],0o600)
        sys.stdin.buffer.read()
        """#
        let child = Process(), input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", program, path.path, inputFile.path, gate.path] + (ticketFile.map { [$0.path] } ?? [])
        child.environment = ["PATH":"/usr/bin:/bin", "FAKE_OWNERSHIP_LOCK": ownershipLock.path]
        child.standardInput = input
        child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        try child.run()
        return (child, input, gate)
    }
    private func waitForGate(_ gate: URL, child: Process) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: gate.path) {
            guard child.isRunning, ContinuousClock.now < deadline else { throw OpenCodeServiceError.unavailable }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func waitForEvent(_ fixture: OpenCodeServiceFixture, _ prefix: String, timeout: Duration = .seconds(4)) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while true {
            if try fixture.events().contains(where: { $0.hasPrefix(prefix) }) { return true }
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func publish(_ ticket: OpenCodeServiceTicket, root: String, to registry: OpenCodeServiceRegistry) async {
        var report = OpenCodeBridgeSnapshot(bridgeID: ticket.launch.bridgeID, sequence: 1, selectionGeneration: 1,
            selectedSessionID: root, rootSessionID: root, activity: .working, complete: true,
            sessions: [.init(id: root)], activeSessionIDs: [root], sdk: "v2", revision: 3)
        report.providerVersion = "2.2.5"
        report.nativeTabs = .init(layoutGeneration: 1, enabled: true, route: .session(.init(root)),
            tabs: [.init(sessionID: .init(root), title: "fixture", active: true, busy: true, attention: false)],
            canCreate: true, canReopen: false, complete: true)
        report.tabAttention = .init(scopeGeneration: 1, rootSessionIDs: [root], sessions: [.init(id: root)], requests: [], complete: true)
        await registry.observe(ticket: ticket, report: report, at: .now)
    }
    private func readTicket(_ url: URL) throws -> OpenCodeServiceTicket {
        try JSONDecoder().decode(OpenCodeServiceTicket.self, from: Data(contentsOf: url))
    }
    /// Waits for one releasing service to log its EOF. In `ignore-eof` mode the process
    /// keeps running for the shutdown grace, leaving the other bridge watched meanwhile.
    private func waitForDrain(_ candidates: [(fixture: OpenCodeServiceFixture, ticket: OpenCodeServiceTicket)],
                              timeout: Duration = .seconds(5)) async throws
        -> (fixture: OpenCodeServiceFixture, ticket: OpenCodeServiceTicket) {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            for candidate in candidates where try candidate.fixture.events().contains("eof") { return candidate }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw OpenCodeServiceError.unavailable
    }

    private actor StopGate {
        private var entered = 0
        private var released = false

        func arriveAndWait() async {
            entered += 1
            let deadline = ContinuousClock.now + .seconds(10)
            while !released, ContinuousClock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
            }
        }

        func entryCount() -> Int { entered }
        func release() { released = true }
    }

    /// Cancellation-insensitive bounded hold. It never observes task
    /// cancellation, so it reproduces an owned authorization/capture that
    /// continues after the requesting peer or a stop caller is cancelled.
    private actor HoldGate {
        private var entered = 0
        private var released = false

        func arriveAndWait() async {
            entered += 1
            let deadline = ContinuousClock.now + .seconds(10)
            while !released, ContinuousClock.now < deadline {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                        continuation.resume()
                    }
                }
            }
        }

        func waitUntilEntered() async -> Bool {
            let deadline = ContinuousClock.now + .seconds(10)
            while entered == 0, ContinuousClock.now < deadline {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                        continuation.resume()
                    }
                }
            }
            return entered > 0
        }

        func entryCount() -> Int { entered }
        func release() { released = true }
    }

    private final class Signal: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func fire() { lock.lock(); fired = true; lock.unlock() }
        var isFired: Bool { lock.withLock { fired } }
    }

    private func connectSocket(_ path: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw OpenCodeServiceError.unavailable }
        var address = try IngressSocket.address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(fd); throw OpenCodeServiceError.unavailable }
        return fd
    }

    private func send(_ request: OpenCodeServiceRequest, on fd: Int32) throws {
        let bytes = try OpenCodeServiceWire.encodeRequest(request)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else { throw OpenCodeServiceError.unavailable }
        }
    }

    /// Non-cancellable peer EOF observation. Any response byte is drained first,
    /// so adoption-then-close and direct close both resolve to the same EOF.
    private func waitForEOF(_ fd: Int32, timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 0) > 0 {
                var byte: UInt8 = 0
                let count = recv(fd, &byte, 1, 0)
                if count == 0 { return true }
                if count < 0, errno != EINTR, errno != EAGAIN, errno != EWOULDBLOCK { return false }
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                    continuation.resume()
                }
            }
        }
        return false
    }

    private func waitUntil(_ timeout: Duration = .seconds(10),
                           _ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
        }
        return await condition()
    }

    @Test func concurrentStopCallersShareOnePublishedOperation() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot(), generation = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = f.root.appendingPathComponent("g")
        let server = OpenCodeServiceServer(socketURL: path, registry: registry) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            return snapshot
        }
        try server.start()
        let gate = StopGate()
        await server.setStopBarrierForTesting { await gate.arriveAndWait() }
        let firstDone = CompletionFlag(), secondDone = CompletionFlag(), thirdDone = CompletionFlag()
        let first = Task { await server.stop(); firstDone.fire() }
        let second = Task { await server.stop(); secondDone.fire() }
        let third = Task { await server.stop(); thirdDone.fire() }
        third.cancel()
        do {
            #expect(await waitUntil { server.stopAttemptCountForTesting() >= 3 })
            #expect(await gate.entryCount() == 1)
            #expect(!firstDone.isFired && !secondDone.isFired && !thirdDone.isFired)
            await gate.release()
            await first.value; await second.value; await third.value
            #expect(firstDone.isFired && secondDone.isFired && thirdDone.isFired)
            await server.stop()
            #expect(await gate.entryCount() == 1)
        } catch {
            await gate.release()
            await first.value; await second.value; await third.value
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func disconnectedAuthorizationRemainsJoinedByStop() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot(), generation = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = f.root.appendingPathComponent("g")
        let gate = HoldGate(), removed = Signal()
        let server = OpenCodeServiceServer(socketURL: path, registry: registry) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            await gate.arriveAndWait()
            return snapshot
        }
        let firstDone = CompletionFlag(), secondDone = CompletionFlag(), thirdDone = CompletionFlag()
        var fd: Int32 = -1
        var first: Task<Void, Never>?, second: Task<Void, Never>?, third: Task<Void, Never>?
        do {
            try server.start()
            await server.setPeerRemovalProbeForTesting { removed.fire() }
            fd = try connectSocket(path)
            try send(.init(operation: .acquire(acquire(snapshot, generation))), on: fd)
            try #require(await gate.waitUntilEntered())
            _ = shutdown(fd, SHUT_RDWR); close(fd); fd = -1
            try #require(await waitUntil { removed.isFired })
            let firstTask = Task { await server.stop(); firstDone.fire() }
            first = firstTask
            let secondTask = Task { await server.stop(); secondDone.fire() }
            second = secondTask
            let thirdTask = Task { await server.stop(); thirdDone.fire() }
            third = thirdTask
            thirdTask.cancel()
            try #require(await waitUntil { server.stopAttemptCountForTesting() >= 3 })
            let anyCompletedWhileHeld = await waitUntil(.seconds(1)) {
                firstDone.isFired || secondDone.isFired || thirdDone.isFired
            }
            #expect(!anyCompletedWhileHeld)
            await gate.release()
            await firstTask.value; await secondTask.value; await thirdTask.value
            #expect(firstDone.isFired && secondDone.isFired && thirdDone.isFired)
            #expect(server.acceptedHandoffCountForTesting() == 0)
            #expect(server.admittedCountForTesting() == 0)
        } catch {
            await gate.release()
            await first?.value; await second?.value; await third?.value
            if fd >= 0 { close(fd) }
            await server.stop()
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func acceptedHandoffRemainsJoinedByStop() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot(), generation = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = f.root.appendingPathComponent("g")
        let gate = HoldGate()
        let server = OpenCodeServiceServer(socketURL: path, registry: registry) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            return snapshot
        }
        server.setAcceptedHandoffBarrierForTesting { await gate.arriveAndWait() }
        let firstDone = CompletionFlag(), secondDone = CompletionFlag(), thirdDone = CompletionFlag()
        var fd: Int32 = -1
        var first: Task<Void, Never>?, second: Task<Void, Never>?, third: Task<Void, Never>?
        do {
            try server.start()
            fd = try connectSocket(path)
            try #require(await gate.waitUntilEntered())
            #expect(server.acceptedHandoffCountForTesting() == 1)
            let firstTask = Task { await server.stop(); firstDone.fire() }
            first = firstTask
            let secondTask = Task { await server.stop(); secondDone.fire() }
            second = secondTask
            let thirdTask = Task { await server.stop(); thirdDone.fire() }
            third = thirdTask
            thirdTask.cancel()
            try #require(await waitUntil { server.stopAttemptCountForTesting() >= 3 })
            let anyCompletedWhileHeld = await waitUntil(.seconds(1)) {
                firstDone.isFired || secondDone.isFired || thirdDone.isFired
            }
            #expect(!anyCompletedWhileHeld)
            await gate.release()
            await firstTask.value; await secondTask.value; await thirdTask.value
            #expect(firstDone.isFired && secondDone.isFired && thirdDone.isFired)
            #expect(await waitForEOF(fd))
            #expect(server.acceptedHandoffCountForTesting() == 0)
            #expect(server.admittedCountForTesting() == 0)
            close(fd); fd = -1
        } catch {
            await gate.release()
            await first?.value; await second?.value; await third?.value
            await server.stop()
            if fd >= 0 { close(fd) }
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    private struct DisconnectResult {
        let anyCompletedWhileHeld: Bool
        let completed: Bool
        let trackedRequests: Int
        let handoffs: Int
        let admitted: Int
        let pendingCleanup: Bool
    }

    private func runDisconnectedAuthorization(failure: Bool, disconnectBeforeStop: Bool) async throws -> DisconnectResult {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot(), generation = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = f.root.appendingPathComponent("g")
        let gate = HoldGate(), removed = Signal()
        let server = OpenCodeServiceServer(socketURL: path, registry: registry) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            await gate.arriveAndWait()
            if failure { throw OpenCodeServiceError.unavailable }
            return snapshot
        }
        let firstDone = CompletionFlag(), secondDone = CompletionFlag(), thirdDone = CompletionFlag()
        var fd: Int32 = -1
        var first: Task<Void, Never>?, second: Task<Void, Never>?, third: Task<Void, Never>?
        var result: DisconnectResult?
        do {
            try server.start()
            await server.setPeerRemovalProbeForTesting { removed.fire() }
            fd = try connectSocket(path)
            try send(.init(operation: .acquire(acquire(snapshot, generation))), on: fd)
            try #require(await gate.waitUntilEntered())
            if disconnectBeforeStop {
                _ = shutdown(fd, SHUT_RDWR); close(fd); fd = -1
                try #require(await waitUntil { removed.isFired })
            }
            let firstTask = Task { await server.stop(); firstDone.fire() }
            first = firstTask
            let secondTask = Task { await server.stop(); secondDone.fire() }
            second = secondTask
            let thirdTask = Task { await server.stop(); thirdDone.fire() }
            third = thirdTask
            thirdTask.cancel()
            try #require(await waitUntil { server.stopAttemptCountForTesting() >= 3 })
            if !disconnectBeforeStop {
                // Engine stop closes the peer itself; the admission count is the
                // processed-disconnect witness because `peers` was already cleared.
                _ = shutdown(fd, SHUT_RDWR); close(fd); fd = -1
                try #require(await waitUntil { server.admittedCountForTesting() == 0 })
            }
            let anyCompletedWhileHeld = await waitUntil(.seconds(1)) {
                firstDone.isFired || secondDone.isFired || thirdDone.isFired
            }
            await gate.release()
            await firstTask.value; await secondTask.value; await thirdTask.value
            result = DisconnectResult(
                anyCompletedWhileHeld: anyCompletedWhileHeld,
                completed: firstDone.isFired && secondDone.isFired && thirdDone.isFired,
                trackedRequests: await server.trackedRequestCountForTesting(),
                handoffs: server.acceptedHandoffCountForTesting(),
                admitted: server.admittedCountForTesting(),
                pendingCleanup: await registry.hasPendingCleanup())
        } catch {
            await gate.release()
            await first?.value; await second?.value; await third?.value
            if fd >= 0 { close(fd) }
            await server.stop()
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
        guard let result else { throw OpenCodeServiceError.unavailable }
        return result
    }

    @Test func disconnectedAuthorizationErrorStillJoinsBeforeStop() async throws {
        let successBeforeStop = try await runDisconnectedAuthorization(failure: false, disconnectBeforeStop: true)
        #expect(!successBeforeStop.anyCompletedWhileHeld)
        #expect(successBeforeStop.completed)
        #expect(successBeforeStop.trackedRequests == 0)
        #expect(successBeforeStop.handoffs == 0)
        #expect(successBeforeStop.admitted == 0)
        #expect(!successBeforeStop.pendingCleanup)

        let errorAfterStop = try await runDisconnectedAuthorization(failure: true, disconnectBeforeStop: false)
        #expect(!errorAfterStop.anyCompletedWhileHeld)
        #expect(errorAfterStop.completed)
        #expect(errorAfterStop.trackedRequests == 0)
        #expect(errorAfterStop.handoffs == 0)
        #expect(errorAfterStop.admitted == 0)
        #expect(!errorAfterStop.pendingCleanup)
    }

    @Test func acceptedHandoffAfterStopClosesExactlyOnce() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot(), generation = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = f.root.appendingPathComponent("g")
        let gate = HoldGate()
        let server = OpenCodeServiceServer(socketURL: path, registry: registry) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            return snapshot
        }
        server.setAcceptedHandoffBarrierForTesting { await gate.arriveAndWait() }
        let firstDone = CompletionFlag(), secondDone = CompletionFlag()
        var fd: Int32 = -1
        var first: Task<Void, Never>?, second: Task<Void, Never>?
        do {
            try server.start()
            fd = try connectSocket(path)
            try #require(await gate.waitUntilEntered())
            let firstTask = Task { await server.stop(); firstDone.fire() }
            first = firstTask
            let secondTask = Task { await server.stop(); secondDone.fire() }
            second = secondTask
            secondTask.cancel()
            try #require(await waitUntil { server.stopAttemptCountForTesting() >= 2 })
            try #require(await waitUntil { await server.engineStoppingForTesting() })
            #expect(!firstDone.isFired && !secondDone.isFired)
            await gate.release()
            await firstTask.value; await secondTask.value
            #expect(firstDone.isFired && secondDone.isFired)
            #expect(await waitForEOF(fd))
            #expect(server.completedHandoffCountForTesting() == 1)
            #expect(server.acceptedHandoffCountForTesting() == 0)
            #expect(server.admittedCountForTesting() == 0)
            #expect(await server.trackedRequestCountForTesting() == 0)
            #expect(await registry.hasPendingCleanup() == false)
            #expect(server.stopAttemptCountForTesting() == 2)
            close(fd); fd = -1
        } catch {
            await gate.release()
            await first?.value; await second?.value
            await server.stop()
            if fd >= 0 { close(fd) }
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func adoptedRequestAndHandoffConcurrentStopJoinOnce() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot(), generation = UUID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = f.root.appendingPathComponent("g")
        let authorization = HoldGate(), handoff = HoldGate()
        let server = OpenCodeServiceServer(socketURL: path, registry: registry) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            if acquire.environment["hold"] == "1" { await authorization.arriveAndWait() }
            return snapshot
        }
        let firstDone = CompletionFlag(), secondDone = CompletionFlag(), thirdDone = CompletionFlag()
        var heldFD: Int32 = -1, handoffFD: Int32 = -1
        var first: Task<Void, Never>?, second: Task<Void, Never>?, third: Task<Void, Never>?
        do {
            try server.start()
            let t = try ticket(await query(.acquire(acquire(snapshot, generation)), path))
            _ = try await query(.awaitReady(t), path)
            guard case .bound = try await query(.bind(t), path).body else { throw OpenCodeServiceError.invalidRequest }
            #expect(try await query(.release(t), path).body == .released)
            let deadline = ContinuousClock.now + .seconds(5)
            while try !f.events().contains("eof"), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try f.events().contains("eof"))

            let base = acquire(snapshot, generation)
            let held = OpenCodeServiceAcquire(
                hostGeneration: base.hostGeneration, launch: base.launch, authorization: base.authorization,
                executablePath: base.executablePath, reportedVersion: base.reportedVersion,
                workingDirectory: base.workingDirectory,
                environment: base.environment.merging(["hold": "1"]) { _, new in new })
            heldFD = try connectSocket(path)
            try send(.init(operation: .acquire(held)), on: heldFD)
            try #require(await authorization.waitUntilEntered())
            // Install only after the adopted request is already in the engine;
            // the new barrier then gates the deliberate accepted handoff.
            server.setAcceptedHandoffBarrierForTesting { await handoff.arriveAndWait() }
            handoffFD = try connectSocket(path)
            try #require(await handoff.waitUntilEntered())

            let firstTask = Task { await server.stop(); firstDone.fire() }
            first = firstTask
            let secondTask = Task { await server.stop(); secondDone.fire() }
            second = secondTask
            let thirdTask = Task { await server.stop(); thirdDone.fire() }
            third = thirdTask
            thirdTask.cancel()
            try #require(await waitUntil { server.stopAttemptCountForTesting() >= 3 })
            let anyCompletedWhileHeld = await waitUntil(.seconds(1)) {
                firstDone.isFired || secondDone.isFired || thirdDone.isFired
            }
            #expect(!anyCompletedWhileHeld)
            await authorization.release()
            await handoff.release()
            await firstTask.value; await secondTask.value; await thirdTask.value
            #expect(firstDone.isFired && secondDone.isFired && thirdDone.isFired)
            #expect(await waitForEOF(heldFD))
            #expect(await waitForEOF(handoffFD))
            #expect(server.startedHandoffCountForTesting() == server.completedHandoffCountForTesting())
            #expect(server.completedHandoffCountForTesting() > 0)
            #expect(server.acceptedHandoffCountForTesting() == 0)
            #expect(server.admittedCountForTesting() == 0)
            #expect(await server.trackedRequestCountForTesting() == 0)
            #expect(await registry.hasPendingCleanup() == false)
            #expect(server.stopAttemptCountForTesting() == 3)
            close(heldFD); heldFD = -1
            close(handoffFD); handoffFD = -1
        } catch {
            await authorization.release()
            await handoff.release()
            await first?.value; await second?.value; await third?.value
            await server.stop()
            if heldFD >= 0 { close(heldFD) }
            if handoffFD >= 0 { close(handoffFD) }
            await registry.shutdown()
            throw error
        }
        await registry.shutdown()
    }

    @Test func foreignPeerAndCrossTerminalTicketCannotBind() async throws {
        try await run { _, snapshot, generation, path, _, _ in
            let t = try ticket(await query(.acquire(acquire(snapshot, generation)), path))
            let other = OpenCodeServiceTicket(hostGeneration: t.hostGeneration, serviceGeneration: t.serviceGeneration, leaseID: t.leaseID,
                                             launch: .init(terminalID: TerminalSessionID(), bridgeID: UUID()))
            #expect(try await query(.bind(other), path).body == .failure(.wrongGeneration))
            _ = try await query(.awaitReady(t), path)
            #expect(try await query(.release(t), path).body == .released)
        }
    }
    @Test func execClosesControlSocketWithoutReleasingBoundLease() async throws {
        try await run { f, snapshot, generation, path, _, _ in
            let t = try ticket(await query(.acquire(acquire(snapshot, generation)), path))
            _ = try await query(.awaitReady(t), path)
            guard case .bound(_, let endpoint) = try await query(.bind(t), path).body else { throw OpenCodeServiceError.invalidRequest }
            // Each query has closed its CLOEXEC socket; the client process is still alive.
            _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
            #expect(try !f.events().contains("eof"))
            _ = try await query(.release(t), path)
            #expect(try f.events().contains("eof"))
        }
    }
    @Test func partialOversizedAndUnknownFramesCloseOnlyPeer() async throws {
        try await run { _, snapshot, generation, path, _, _ in
            for header: [UInt8] in [[0,0,0,0], [0,1,0,1], [0,0,0,1,123]] {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                try #require(fd >= 0)
                var address = try IngressSocket.address(path)
                let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
                try #require(connected == 0)
                _ = header.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
                _ = shutdown(fd, SHUT_WR); close(fd)
            }
            let t = try ticket(await query(.acquire(acquire(snapshot, generation)), path))
            _ = try await query(.awaitReady(t), path)
            _ = try await query(.release(t), path)
        }
    }
    @Test func peerExitReleasesOnlyItsLease() async throws {
        try await run { f, snapshot, generation, path, _, _ in
            let inputFile = f.root.appendingPathComponent("request.json"), gate = f.root.appendingPathComponent("bound")
            let request = OpenCodeServiceRequest(operation: .acquire(acquire(snapshot, generation)))
            let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            let directory = try IngressDirectory(f.root, create: false)
            try directory.writePrivateFile(.init(url: inputFile, contents: JSONSerialization.data(withJSONObject: object["body"]!)), until: .now + .seconds(1))
            let program = #"""
            import socket,struct,json,uuid,sys,os,fcntl,threading
            ownership_lock=os.environ.get('FAKE_OWNERSHIP_LOCK')
            if ownership_lock:
                def watch_owner():
                    try:
                        owner=os.open(ownership_lock, os.O_RDWR)
                        fcntl.flock(owner, fcntl.LOCK_EX)
                    except Exception:
                        return
                    os._exit(70)
                threading.Thread(target=watch_owner,daemon=True).start()
            def rpc(kind,body):
                s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
                data=json.dumps({'revision':1,'id':str(uuid.uuid4()),'type':kind,'body':body}).encode()
                s.sendall(struct.pack('>I',len(data))+data)
                def read(n):
                    result=b''
                    while len(result)<n:
                        chunk=s.recv(n-len(result))
                        if not chunk: raise RuntimeError('broker closed')
                        result+=chunk
                    return result
                n=struct.unpack('>I',read(4))[0]; response=json.loads(read(n)); s.close()
                if response['type']=='failure': raise RuntimeError('broker rejected')
                return response['body']
            ticket=rpc('acquire',json.load(open(sys.argv[2])))
            rpc('awaitReady',ticket); rpc('bind',ticket)
            with open(sys.argv[3],'w') as f: f.write(ticket['serviceGeneration'])
            os.chmod(sys.argv[3],0o600)
            sys.stdin.buffer.read()
            """#
            let child = Process(), input = Pipe()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = ["-c", program, path.path, inputFile.path, gate.path]
            child.environment = ["PATH":"/usr/bin:/bin", "FAKE_OWNERSHIP_LOCK": f.ownershipLock.path]
            child.standardInput = input
            child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
            try child.run()
            // Avoid waitUntilExit's run-loop join after an executor hop; cleanup must also join when cancelled.
            func waitForChildExit() async {
                while child.isRunning {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                            continuation.resume()
                        }
                    }
                }
            }
            do {
                let deadline = ContinuousClock.now + TestDeadline.progress
                while !FileManager.default.fileExists(atPath: gate.path) {
                    try #require(child.isRunning && .now < deadline)
                    try await Task.sleep(for: .milliseconds(10))
                }
                let b = try ticket(await query(.acquire(acquire(snapshot, generation)), path))
                #expect(try String(contentsOf: gate, encoding: .utf8) == b.serviceGeneration.uuidString)
                _ = try await query(.awaitReady(b), path)
                guard case .bound(_, let endpoint) = try await query(.bind(b), path).body else { throw OpenCodeServiceError.invalidRequest }
                try input.fileHandleForWriting.close(); await waitForChildExit()
                #expect(child.terminationStatus == 0)
                _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
                #expect(try f.events().filter { $0 == "start" }.count == 1)
                #expect(try !f.events().contains("eof"))
                _ = try await query(.release(b), path)
                let ended = ContinuousClock.now + .seconds(3)
                while try !f.events().contains("eof"), .now < ended { try await Task.sleep(for: .milliseconds(10)) }
                #expect(try f.events().contains("eof"))
            } catch {
                try? input.fileHandleForWriting.close()
                if child.isRunning { child.terminate() }; await waitForChildExit(); throw error
            }
        }
    }

    @Test func retireThenClientExitDoesNotCallEnd() async throws {
        try await run { f, snapshot, generation, path, _, server in
            let terminalID = TerminalSessionID()
            let client = try startBoundClient(path: path, root: f.root, ownershipLock: f.ownershipLock, acquire: acquire(snapshot, generation, terminalID: terminalID))
            var waitedForExit = false
            defer {
                try? client.input.fileHandleForWriting.close()
                if client.child.isRunning { client.child.terminate() }
                // Foundation can hang when waitUntilExit follows an earlier successful
                // wait for the same Process; the body owns the first wait on success.
                if !waitedForExit { client.child.waitUntilExit() }
            }
            try await waitForGate(client.gate, child: client.child)
            let survivor = try ticket(await query(.acquire(acquire(snapshot, generation)), path))
            _ = try await query(.awaitReady(survivor), path)
            guard case .bound(_, let endpoint) = try await query(.bind(survivor), path).body else { throw OpenCodeServiceError.invalidRequest }
            #expect(try String(contentsOf: client.gate, encoding: .utf8) == survivor.serviceGeneration.uuidString)

            try await server.retire(terminalID: terminalID)
            try client.input.fileHandleForWriting.close()
            client.child.waitUntilExit()
            waitedForExit = true
            #expect(client.child.terminationStatus == 0)
            try await Task.sleep(for: .milliseconds(150))

            #expect(try !f.events().contains(where: { $0.hasPrefix("interrupt:") }))
            #expect(try !f.events().contains("eof"))
            _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
            _ = try await query(.release(survivor), path)
            #expect(try await waitForEvent(f, "eof"))
        }
    }

    /// Best-effort service identity from the fixture's own event channel plus
    /// the kernel's actual argv. It only reads fixture files: an unreadable
    /// channel or identity remains a diagnostic gap and never changes the test
    /// result.
    private func observeService(_ fixture: OpenCodeServiceFixture, label: String,
                                trace: TestStageTrace) {
        let events: [String]
        do { events = try fixture.events() }
        catch {
            trace.mark("\(label):service:identity", "events=unreadable error=\(String(reflecting: error))")
            return
        }
        let pid = events.reversed().compactMap { line -> pid_t? in
            guard line.hasPrefix("pid:"), let value = Int32(line.dropFirst(4)) else { return nil }
            return value
        }.first
        let recordedArgv = events.reversed().first { $0.hasPrefix("argv:") } ?? "argv=missing"
        guard let pid else {
            trace.mark("\(label):service:identity", "pid=missing events=\(events.suffix(6).joined(separator: "|"))")
            return
        }
        trace.mark("\(label):service:identity", "pid=\(pid) \(recordedArgv) \(TestProcessIdentity.read(pid: pid)?.description ?? "actual=unavailable")")
    }

    /// Diagnostic self-check only. When the operator names this stage, block
    /// without a Swift concurrency suspension or cancellation check until the
    /// process deadline fires. A healthy run never takes this branch. The
    /// optional stderr fill deliberately wedges the diagnostic pipe so expiry
    /// must reach its independent exit without waiting for trace output.
    private func stallForDiagnosticIfRequested(_ stage: String, _ trace: TestStageTrace) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MUXHAVEN_TEST_RETIRE_STALL_AT"] == stage else { return }
        trace.mark("forced-stall:begin", "stage=\(stage) mechanism=DispatchSemaphore.wait")
        if environment["MUXHAVEN_TEST_RETIRE_STALL_FILL_STDERR"] == "1" {
            DispatchQueue.global().async {
                let chunk = [UInt8](repeating: 0x78, count: 64 * 1024)
                for _ in 0..<64 {
                    _ = chunk.withUnsafeBytes { Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count) }
                }
            }
        }
        DispatchSemaphore(value: 0).wait()
    }

    @Test func retireRemovesEveryBridgeWatcherBeforeReleasing() async throws {
        let trace = TestStageTrace("OpenCodeServiceServerTests.retireRemovesEveryBridgeWatcherBeforeReleasing")
        // The synchronous child joins below cannot be released by Swift Testing
        // cancellation, so a hung helper needs its own process-level bound.
        // Expiry fails this shared helper, which deliberately means later cases
        // do not run; a healthy run disarms it and keeps the original ordering.
        let deadline = TestProcessDeadline(trace: trace)
        deadline.arm()
        defer {
            deadline.disarm()
            trace.mark("end")
        }
        trace.mark("begin")
        trace.mark("fixture-a:make:begin")
        let fixtureA = try OpenCodeServiceFixture.make(mode: "ignore-eof")
        trace.mark("fixture-a:make:completed", "root=\(fixtureA.root.path)")
        trace.mark("fixture-b:make:begin")
        let fixtureB = try OpenCodeServiceFixture.make(mode: "ignore-eof")
        trace.mark("fixture-b:make:completed", "root=\(fixtureB.root.path)")
        trace.mark("fixture-a:snapshot:begin")
        let snapshotA = try fixtureA.snapshot()
        trace.mark("fixture-a:snapshot:completed")
        trace.mark("fixture-b:snapshot:begin")
        let snapshotB = try fixtureB.snapshot()
        trace.mark("fixture-b:snapshot:completed")
        let generation = UUID(), terminalID = TerminalSessionID()
        let registry = OpenCodeServiceRegistry(hostGeneration: generation)
        let path = fixtureA.root.appendingPathComponent("g")
        let server = OpenCodeServiceServer(socketURL: path, registry: registry) { acquire, _ in
            guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
            if acquire.executablePath == snapshotA.runtime.executable.path { return snapshotA }
            if acquire.executablePath == snapshotB.runtime.executable.path { return snapshotB }
            throw OpenCodeServiceError.invalidRequest
        }
        trace.mark("server:start:begin")
        try server.start()
        trace.mark("server:start:completed")
        let ticketAFile = fixtureA.root.appendingPathComponent("ticket-a")
        let ticketBFile = fixtureB.root.appendingPathComponent("ticket-b")
        trace.mark("client-a:launch:begin")
        let clientA = try startBoundClient(path: path, root: fixtureA.root, ownershipLock: fixtureA.ownershipLock, acquire: acquire(snapshotA, generation, terminalID: terminalID),
                                          ticketFile: ticketAFile)
        trace.mark("client-a:launch:completed", "pid=\(clientA.child.processIdentifier) \(TestProcessIdentity.read(pid: clientA.child.processIdentifier)?.description ?? "actual=unavailable")")
        trace.mark("client-b:launch:begin")
        let clientB = try startBoundClient(path: path, root: fixtureB.root, ownershipLock: fixtureB.ownershipLock, acquire: acquire(snapshotB, generation, terminalID: terminalID),
                                          ticketFile: ticketBFile)
        trace.mark("client-b:launch:completed", "pid=\(clientB.child.processIdentifier) \(TestProcessIdentity.read(pid: clientB.child.processIdentifier)?.description ?? "actual=unavailable")")
        var survivor: OpenCodeServiceTicket?
        do {
            stallForDiagnosticIfRequested("before-gates", trace)
            trace.mark("client-a:gate:begin")
            try await waitForGate(clientA.gate, child: clientA.child)
            trace.mark("client-a:gate:completed")
            // The first service has started but has not been observed yet: the
            // exact window where an expiry used to leave an unregistered child.
            stallForDiagnosticIfRequested("before-service-registration", trace)
            observeService(fixtureA, label: "fixture-a", trace: trace)
            trace.mark("client-b:gate:begin")
            try await waitForGate(clientB.gate, child: clientB.child)
            trace.mark("client-b:gate:completed")
            observeService(fixtureB, label: "fixture-b", trace: trace)
            stallForDiagnosticIfRequested("after-gates", trace)
            trace.mark("tickets:read:begin")
            let ticketA = try readTicket(ticketAFile), ticketB = try readTicket(ticketBFile)
            trace.mark("tickets:read:completed")
            trace.mark("publish-alpha:begin")
            await publish(ticketA, root: "alpha", to: registry)
            trace.mark("publish-alpha:completed")
            trace.mark("publish-beta:begin")
            await publish(ticketB, root: "beta", to: registry)
            trace.mark("publish-beta:completed")
            trace.mark("retire:task:start")
            let retiring = Task { try await server.retire(terminalID: terminalID) }
            trace.mark("drain:begin")
            let drained = try await waitForDrain([(fixtureA, ticketA), (fixtureB, ticketB)])
            trace.mark("drain:completed", "drained=\(drained.fixture.root.lastPathComponent)")
            // The other bridge is still watched during the first release. Give it a
            // different-root survivor on its own generation so a leaked End would
            // have exclusive work to interrupt.
            let remaining = drained.ticket == ticketA ? (ticket: ticketB, fixture: fixtureB, snapshot: snapshotB)
                                                      : (ticket: ticketA, fixture: fixtureA, snapshot: snapshotA)
            trace.mark("survivor:reserve:begin")
            let lease = try await registry.reserveConversation(terminalID: TerminalSessionID(), surfaceID: UUID(),
                                                              snapshot: remaining.snapshot, pinned: remaining.ticket.serviceGeneration, at: .now)
            survivor = lease
            trace.mark("survivor:reserve:completed")
            trace.mark("survivor:bind:begin")
            let endpoint = try await registry.bindConversation(lease)
            trace.mark("survivor:bind:completed")
            trace.mark("survivor:publish:begin")
            await publish(lease, root: "survivor", to: registry)
            trace.mark("survivor:publish:completed")
            trace.mark("client-a:stdin-close:begin")
            try clientA.input.fileHandleForWriting.close()
            trace.mark("client-a:stdin-close:completed")
            trace.mark("client-b:stdin-close:begin")
            try clientB.input.fileHandleForWriting.close()
            trace.mark("client-b:stdin-close:completed")
            trace.mark("client-a:join:begin")
            clientA.child.waitUntilExit()
            trace.mark("client-a:join:completed")
            trace.mark("client-b:join:begin")
            clientB.child.waitUntilExit()
            trace.mark("client-b:join:completed")
            trace.mark("client-a:status:begin")
            #expect(clientA.child.terminationStatus == 0)
            trace.mark("client-a:status:completed")
            trace.mark("client-b:status:begin")
            #expect(clientB.child.terminationStatus == 0)
            trace.mark("client-b:status:completed")
            trace.mark("retire:join:begin")
            try await retiring.value
            trace.mark("retire:join:completed")
            trace.mark("watchers:check")
            #expect(try !fixtureA.events().contains(where: { $0.hasPrefix("interrupt:") }))
            #expect(try !fixtureB.events().contains(where: { $0.hasPrefix("interrupt:") }))
            trace.mark("survivor:health:begin")
            _ = try await OpenCodeServiceProcess.request(endpoint: endpoint, path: "/api/info", until: .now + .seconds(2))
            trace.mark("survivor:health:completed")
            trace.mark("survivor:release:begin")
            try await registry.release(lease)
            survivor = nil
            trace.mark("survivor:release:completed")
            trace.mark("eof-a:begin")
            let sawEofA = try await waitForEvent(fixtureA, "eof")
            trace.mark("eof-a:completed", "observed=\(sawEofA)")
            #expect(sawEofA)
            trace.mark("eof-b:begin")
            let sawEofB = try await waitForEvent(fixtureB, "eof")
            trace.mark("eof-b:completed", "observed=\(sawEofB)")
            #expect(sawEofB)
        } catch {
            trace.mark("catch:begin", "error=\(String(reflecting: error))")
            trace.mark("catch:close-a:begin")
            try? clientA.input.fileHandleForWriting.close()
            trace.mark("catch:close-a:completed")
            trace.mark("catch:close-b:begin")
            try? clientB.input.fileHandleForWriting.close()
            trace.mark("catch:close-b:completed")
            trace.mark("catch:terminate-a:begin", "running=\(clientA.child.isRunning)")
            if clientA.child.isRunning { clientA.child.terminate() }
            trace.mark("catch:terminate-a:completed")
            trace.mark("catch:terminate-b:begin", "running=\(clientB.child.isRunning)")
            if clientB.child.isRunning { clientB.child.terminate() }
            trace.mark("catch:terminate-b:completed")
            trace.mark("catch:join-a:begin")
            clientA.child.waitUntilExit()
            trace.mark("catch:join-a:completed")
            trace.mark("catch:join-b:begin")
            clientB.child.waitUntilExit()
            trace.mark("catch:join-b:completed")
            if let survivor {
                trace.mark("catch:release-survivor:begin")
                try? await registry.release(survivor)
                trace.mark("catch:release-survivor:completed")
            }
            trace.mark("catch:server-stop:begin")
            await server.stop()
            trace.mark("catch:server-stop:completed")
            trace.mark("catch:registry-shutdown:begin")
            await registry.shutdown()
            trace.mark("catch:registry-shutdown:completed")
            throw error
        }
        trace.mark("server:stop:begin")
        await server.stop()
        trace.mark("server:stop:completed")
        trace.mark("registry:shutdown:begin")
        await registry.shutdown()
        trace.mark("registry:shutdown:completed")
    }

    @Test func acquireRacingRetireIsRejectedWithoutLease() async throws {
        let trace = AcquireRaceTrace()
        var barrier: RetireAcquireBarrier?
        var server: OpenCodeServiceServer?
        var registry: OpenCodeServiceRegistry?
        var pending: Task<OpenCodeServiceResponse, any Error>?
        var fixture: OpenCodeServiceFixture?
        var failure: (any Error)?
        do {
            trace.mark(.fixture)
            let f = try OpenCodeServiceFixture.make()
            fixture = f
            trace.mark(.snapshot)
            let snapshot = try f.snapshot()
            let generation = UUID()
            let createdRegistry = OpenCodeServiceRegistry(hostGeneration: generation)
            registry = createdRegistry
            let path = f.root.appendingPathComponent("g")
            let createdBarrier = RetireAcquireBarrier()
            barrier = createdBarrier
            let createdServer = OpenCodeServiceServer(socketURL: path, registry: createdRegistry) { acquire, _ in
                guard acquire.authorization == generation else { throw OpenCodeServiceError.invalidRequest }
                trace.mark(.authorizeEnter)
                await createdBarrier.pause()
                trace.mark(.authorizeReturn)
                return snapshot
            }
            server = createdServer
            trace.mark(.serverStart)
            try createdServer.start()
            let terminalID = TerminalSessionID()
            let request = OpenCodeServiceRequest(operation: .acquire(acquire(snapshot, generation, terminalID: terminalID)))
            trace.mark(.requestStart)
            pending = Task.detached {
                trace.mark(.clientConnect)
                // The test deliberately holds authorization until retire returns. This bound
                // only catches a hung client; it must not race the parallel suite's start-up
                // scheduling burst before the barrier is even reached.
                return try OpenCodeServiceClient.request(request, to: path, until: .now + TestDeadline.progress)
            }
            // The acquisition is past its first terminal check and held in authorization.
            trace.mark(.barrierPause)
            await createdBarrier.waitUntilPaused()
            trace.mark(.retire)
            try await createdServer.retire(terminalID: terminalID)
            trace.mark(.barrierOpen)
            await createdBarrier.open()
            trace.mark(.response)
            let response = try await pending!.value
            #expect(response.body == .failure(.unavailable))
            trace.mark(.leaseCheck)
            #expect(await createdRegistry.generation(for: terminalID) == nil)
            #expect(await createdRegistry.hasLeaseForTesting(terminalID: terminalID) == false)
        } catch {
            await barrier?.open()
            _ = try? await pending?.value
            failure = error
        }
        await server?.stop()
        await registry?.shutdown()
        if let fixture {
            let events = try fixture.events()
            let pids = events.compactMap { line -> pid_t? in
                guard line.hasPrefix("pid:") else { return nil }
                return pid_t(line.dropFirst(4))
            }
            // The pre-fix path can start a provisional child. Join its real owner
            // above and check its PID, rather than relying on VM disposal as cleanup.
            for pid in pids {
                let result = kill(pid, 0)
                let code = errno
                #expect(result == -1 && code == ESRCH, "owned service PID=\(pid) cleanup errno=\(code)")
            }
            #expect(events.filter { $0 == "start" }.count == events.filter { $0 == "eof" }.count)
            #expect(pids.isEmpty, "A retired acquisition must not start a service; registry shutdown joined and owned PID absence checked")
        }
        if let failure { throw trace.failure(failure) }
    }

    @Test func clientExitWithoutRetireStillEnds() async throws {
        try await run { f, snapshot, generation, path, _, _ in
            let client = try startBoundClient(path: path, root: f.root, ownershipLock: f.ownershipLock, acquire: acquire(snapshot, generation))
            // waitUntilExit can miss an exit that races its run-loop join, so poll the
            // borrowed child from a cooperative task instead. Both success and cleanup
            // use the deadline; the join must never hang the suite.
            func waitForChildExit(timeout: Duration = TestDeadline.progress) async -> Bool {
                let deadline = ContinuousClock.now + timeout
                while client.child.isRunning {
                    guard ContinuousClock.now < deadline else { return false }
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                            continuation.resume()
                        }
                    }
                }
                return true
            }
            do {
                try await waitForGate(client.gate, child: client.child)
                try client.input.fileHandleForWriting.close()
                try #require(await waitForChildExit(), "client process did not exit before the deadline")
                #expect(client.child.terminationStatus == 0)
                #expect(try await waitForEvent(f, "eof"))
                #expect(try !f.events().contains(where: { $0.hasPrefix("interrupt:") }))
            } catch {
                try? client.input.fileHandleForWriting.close()
                if client.child.isRunning { client.child.terminate() }
                if !(await waitForChildExit(timeout: .seconds(2))) {
                    _ = kill(client.child.processIdentifier, SIGKILL)
                    #expect(await waitForChildExit(timeout: .seconds(1)), "client did not exit after SIGKILL")
                }
                throw error
            }
        }
    }

    @Test func brokerAdmissionIsBounded() async throws {
        // The silent peers must outlive filling the broker. The production three-second first-frame
        // timeout would otherwise free slots whenever the fill itself is delayed by more than that.
        try await run(firstFrameTimeout: 60) { _, snapshot, generation, path, _, server in
            var connections: [Int32] = []
            defer { for fd in connections { close(fd) } }
            let deadline = ContinuousClock.now + TestDeadline.progress
            while server.admittedPeerCount < 32 {
                try #require(ContinuousClock.now < deadline)
                if connections.count < 32 {
                    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                    try #require(fd >= 0)
                    var address = try IngressSocket.address(path)
                    let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
                    // A delayed listener can leave its OS backlog full; that attempt was never admitted.
                    if result == 0 { connections.append(fd) } else { close(fd) }
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            await #expect(throws: (any Error).self) { try await query(.acquire(acquire(snapshot, generation)), path) }
        }
    }

    @Test func replacedSocketAndRuntimeDirectoryAreRejected() async throws {
        try await run { _, snapshot, generation, path, _, _ in
            try FileManager.default.setAttributes([.posixPermissions:0o666], ofItemAtPath:path.path)
            await #expect(throws: (any Error).self) { try await query(.acquire(acquire(snapshot, generation)), path) }
            try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:path.path)
        }
    }
    @Test func hostRuntimeRequiresAuthorizationAndPTYAncestry() async throws {
        let f = try OpenCodeServiceFixture.make(), snapshot = try f.snapshot()
        let runtime = try HostRuntime(configuration: .init(runtimeBase: f.root))
        defer { runtime.removeAll() }
        let id = TerminalSessionID(), bridge = UUID()
        let root = try runtime.terminalDirectory(id)
        let directory = try IngressDirectory(root, create: false)
        let auth = try OpenCodeServiceClient.authorization(in: directory, until: .now + .seconds(1))
        try directory.writePrivateFile(OpenCodeExecution.file(runtime: snapshot.runtime, bridge: bridge, directory: root), until: .now + .seconds(1))
        try runtime.registerTerminalOwner(id, pid: getpid())
        let identity = try OpenCodeClientProcess.identity(of: getpid())
        let request = OpenCodeServiceAcquire(hostGeneration: runtime.generation, launch: .init(terminalID: id, bridgeID: bridge), authorization: auth.token,
            executablePath: snapshot.runtime.executable.path, reportedVersion: snapshot.key.version, workingDirectory: f.root.path, environment: snapshot.serverEnvironment)
        #expect(try await runtime.authorizeServiceLaunch(request, peer: identity) == snapshot.runtime)
        let other = OpenCodeServiceAcquire(hostGeneration: request.hostGeneration, launch: .init(terminalID: TerminalSessionID(), bridgeID: bridge), authorization: auth.token,
            executablePath: request.executablePath, reportedVersion: request.reportedVersion, workingDirectory: request.workingDirectory, environment: request.environment)
        await #expect(throws: (any Error).self) { try await runtime.authorizeServiceLaunch(other, peer: identity) }
    }
}

/// Test-only record for one bounded broker-admission attempt. The lock owns all mutable
/// state; `fixturePin` keeps the socket directory alive until every spawned client thread
/// has finished. Detached threads cannot be joined, so a missed absolute deadline is
/// reported by name and the fixture is intentionally pinned instead of pretending clean
/// shutdown. Counters and first/last monotonic timestamps are diagnostic only; bounded
/// snapshots are emitted at watchdog expiry and at a failed wait/drain.
private final class BrokerAdmissionBatch: @unchecked Sendable {
    private struct Phase {
        var first: ContinuousClock.Instant?
        var last: ContinuousClock.Instant?

        mutating func note(_ instant: ContinuousClock.Instant) {
            if first == nil { first = instant }
            last = instant
        }
    }

    private let path: URL
    private let fixturePin: OpenCodeServiceFixture
    private let requests: [OpenCodeServiceRequest]
    private let createdAt: ContinuousClock.Instant
    private let deadline: ContinuousClock.Instant
    let cleanupDeadline: ContinuousClock.Instant
    private let watchdogDelay: Duration
    private let lock = NSLock()
    private var results: [Int: Result<OpenCodeServiceResponse, any Error>] = [:]
    private var enteredCount = 0
    private var startedCount = 0
    private var begunCount = 0
    private var requestBegunCount = 0
    private var beforeConnectPassedCount = 0
    private var finishedCount = 0
    private var maxHeldCount = 0
    private var reservedResponseCount = 0
    private var failedResponseCount = 0
    private var otherResponseCount = 0
    private var closedFailureCount = 0
    private var timedOutCount = 0
    private var socketFailureCount = 0
    private var unsafeDirectoryFailureCount = 0
    private var unavailableCount = 0
    private var invalidRequestCount = 0
    private var otherFailureCount = 0
    private var released = false
    private var expired = false
    private var admissionsClosed = false
    private var startInvokedAt: ContinuousClock.Instant?
    private var begunPhase = Phase()
    private var requestPhase = Phase()
    private var connectPhase = Phase()
    private var authorizePhase = Phase()
    private var finishPhase = Phase()
    private var expiredAt: ContinuousClock.Instant?
    private var admissionsClosedAt: ContinuousClock.Instant?
    private var releasedAt: ContinuousClock.Instant?
    private var releasedHolds = 0
    private var releasedArrivals = 0
    private var lastFailureObservation: String?
    private var holds: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [(target: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var watchdog: Task<Void, Never>?

    init(path: URL, fixture: OpenCodeServiceFixture, requests: [OpenCodeServiceRequest],
         timeout: Duration, watchdogDelay: Duration) {
        self.path = path
        fixturePin = fixture
        self.requests = requests
        let now = ContinuousClock.now
        createdAt = now
        deadline = now + timeout
        cleanupDeadline = deadline + .seconds(1)
        self.watchdogDelay = watchdogDelay
    }
    deinit { watchdog?.cancel() }
    func start() {
        lock.withLock { startInvokedAt = ContinuousClock.now }
        for (index, request) in requests.enumerated() {
            lock.withLock { startedCount += 1 }
            Thread.detachNewThread { [self] in
                let open = lock.withLock { () -> Bool in
                    begunCount += 1
                    begunPhase.note(ContinuousClock.now)
                    return !admissionsClosed
                }
                let result: Result<OpenCodeServiceResponse, any Error>
                if open {
                    lock.withLock {
                        requestBegunCount += 1
                        requestPhase.note(ContinuousClock.now)
                    }
                    result = Result {
                        try OpenCodeServiceClient.request(request, to: path, until: deadline,
                                                          beforeConnect: { try self.noteBeforeConnectPassed() })
                    }
                } else {
                    result = .failure(BrokerAdmissionClosed())
                }
                lock.withLock {
                    results[index] = result
                    finishedCount += 1
                    finishPhase.note(ContinuousClock.now)
                    noteOutcomeLocked(result)
                }
            }
        }
        let delay = watchdogDelay
        let watchdog = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.expire()
        }
        lock.withLock { self.watchdog = watchdog }
    }
    func stopWatchdog() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let task = watchdog
            watchdog = nil
            return task
        }
        task?.cancel()
        await task?.value
    }
    func enter() async throws {
        var wait = false
        try lock.withLock {
            guard !admissionsClosed else { throw BrokerAdmissionClosed() }
            enteredCount += 1
            authorizePhase.note(ContinuousClock.now)
            wait = !released
        }
        guard wait else { return }
        await withCheckedContinuation { continuation in
            var ready: [CheckedContinuation<Bool, Never>] = []
            let resumeNow = lock.withLock { () -> Bool in
                guard !released else { return true }
                holds.append(continuation)
                maxHeldCount = max(maxHeldCount, holds.count)
                ready = takeSatisfiedArrivalsLocked()
                return false
            }
            for waiter in ready { waiter.resume(returning: true) }
            if resumeNow { continuation.resume() }
        }
    }
    func waitForHeld(_ count: Int) async -> Bool {
        if let immediate = lock.withLock({ () -> Bool? in
            guard !released else { return false }
            return holds.count >= count ? true : nil
        }) {
            if !immediate { recordFailureObservation("wait-for-held") }
            return immediate
        }
        let result = await withCheckedContinuation { continuation in
            let immediate = lock.withLock { () -> Bool? in
                guard !released else { return false }
                guard holds.count < count else { return true }
                arrivals.append((target: count, continuation: continuation))
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
        if !result { recordFailureObservation("wait-for-held") }
        return result
    }
    func release() {
        let pending = lock.withLock { () -> ([CheckedContinuation<Bool, Never>], [CheckedContinuation<Void, Never>])? in
            guard !released else { return nil }
            released = true
            releasedAt = ContinuousClock.now
            releasedHolds = holds.count
            releasedArrivals = arrivals.count
            let arrivals = self.arrivals.map { $0.continuation }
            let holds = self.holds
            self.arrivals.removeAll()
            self.holds.removeAll()
            return (arrivals, holds)
        }
        guard let pending else { return }
        for waiter in pending.0 { waiter.resume(returning: false) }
        for waiter in pending.1 { waiter.resume() }
    }
    func expire() {
        let snapshot = lock.withLock { () -> String in
            expired = true
            let now = ContinuousClock.now
            if expiredAt == nil { expiredAt = now }
            let snapshot = summaryLocked("watchdog-expired", now: now)
            lastFailureObservation = snapshot
            return snapshot
        }
        release()
        print("broker-admission diagnostic \(snapshot)")
    }
    func closeAdmissions() {
        lock.withLock {
            admissionsClosed = true
            if admissionsClosedAt == nil { admissionsClosedAt = ContinuousClock.now }
        }
    }
    func entered() -> Int { lock.withLock { enteredCount } }
    func heldCount() -> Int { lock.withLock { holds.count } }
    func didExpire() -> Bool { lock.withLock { expired } }
    func wait(until deadline: ContinuousClock.Instant) async -> [Result<OpenCodeServiceResponse, any Error>]? {
        while true {
            if let snapshot = lock.withLock({ () -> [Result<OpenCodeServiceResponse, any Error>]? in
                guard finishedCount == requests.count else { return nil }
                let snapshot = requests.indices.compactMap { results[$0] }
                return snapshot.count == requests.count ? snapshot : nil
            }) { return snapshot }
            guard ContinuousClock.now < deadline else {
                recordFailureObservation("drain-timeout")
                return nil
            }
            do { try await Task.sleep(for: .milliseconds(10)) } catch {
                recordFailureObservation("drain-cancelled")
                return nil
            }
        }
    }
    func unresolvedDescription() -> String {
        lock.withLock {
            let missing = requests.indices.filter { results[$0] == nil }
            let summary = summaryLocked("unresolved", now: ContinuousClock.now)
            return "\(summary) missing_indices=\(missing.map { String($0) }.joined(separator: ",")) last_failure=\(lastFailureObservation ?? "none")"
        }
    }
    func diagnostic(_ phase: String) -> String {
        lock.withLock { summaryLocked(phase, now: ContinuousClock.now) }
    }
    private func noteBeforeConnectPassed() throws {
        try lock.withLock {
            guard !admissionsClosed else { throw BrokerAdmissionClosed() }
            beforeConnectPassedCount += 1
            connectPhase.note(ContinuousClock.now)
        }
    }
    private func noteOutcomeLocked(_ result: Result<OpenCodeServiceResponse, any Error>) {
        switch result {
        case .success(let response):
            switch response.body {
            case .reserved: reservedResponseCount += 1
            case .failure(let error):
                failedResponseCount += 1
                noteServiceErrorLocked(error)
            default: otherResponseCount += 1
            }
        case .failure(let error):
            if error is BrokerAdmissionClosed {
                closedFailureCount += 1
            } else if let status = error as? StatusIngressError {
                switch status {
                case .timedOut: timedOutCount += 1
                case .socketFailure: socketFailureCount += 1
                case .unsafeDirectory: unsafeDirectoryFailureCount += 1
                default: otherFailureCount += 1
                }
            } else if let service = error as? OpenCodeServiceError {
                noteServiceErrorLocked(service)
            } else {
                otherFailureCount += 1
            }
        }
    }
    private func noteServiceErrorLocked(_ error: OpenCodeServiceError) {
        switch error {
        case .unavailable: unavailableCount += 1
        case .invalidRequest: invalidRequestCount += 1
        default: otherFailureCount += 1
        }
    }
    @discardableResult
    private func recordFailureObservation(_ phase: String) -> String {
        let snapshot = lock.withLock { () -> String in
            let now = ContinuousClock.now
            let snapshot = summaryLocked(phase, now: now)
            lastFailureObservation = snapshot
            return snapshot
        }
        print("broker-admission diagnostic \(snapshot)")
        return snapshot
    }
    private func summaryLocked(_ phase: String, now: ContinuousClock.Instant) -> String {
        let sinceStart = now - (startInvokedAt ?? createdAt)
        return [
            "phase=\(phase)",
            "elapsed_ms=\(milliseconds(now - createdAt))",
            "since_start_ms=\(milliseconds(sinceStart))",
            "client_deadline_in_ms=\(milliseconds(deadline - now))",
            "cleanup_deadline_in_ms=\(milliseconds(cleanupDeadline - now))",
            "start_ms=\(offset(startInvokedAt))",
            "created=\(startedCount)",
            "thread_started=\(begunCount)",
            "request_begun=\(requestBegunCount)",
            "before_connect_passed=\(beforeConnectPassedCount)",
            "authorize_entered=\(enteredCount)",
            "held_now=\(holds.count)",
            "held_max=\(maxHeldCount)",
            "finished=\(finishedCount)",
            "not_started=\(startedCount - begunCount)",
            "pre_request=\(begunCount - requestBegunCount)",
            "pre_connect=\(requestBegunCount - beforeConnectPassedCount)",
            "connect_to_authorize=\(beforeConnectPassedCount - enteredCount)",
            "expired=\(expired)",
            "admissions_closed=\(admissionsClosed)",
            "gate_released=\(released)",
            "released_holds=\(releasedHolds)",
            "released_arrivals=\(releasedArrivals)",
            "outcomes=reserved:\(reservedResponseCount),response_failure:\(failedResponseCount),other_response:\(otherResponseCount),closed:\(closedFailureCount),timed_out:\(timedOutCount),socket_failure:\(socketFailureCount),unsafe_directory:\(unsafeDirectoryFailureCount),unavailable:\(unavailableCount),invalid_request:\(invalidRequestCount),other:\(otherFailureCount)",
            "phase_ms=begun:\(phaseRange(begunPhase)),request:\(phaseRange(requestPhase)),connect:\(phaseRange(connectPhase)),authorize:\(phaseRange(authorizePhase)),finish:\(phaseRange(finishPhase))",
            "state_ms=expired:\(offset(expiredAt)),closed:\(offset(admissionsClosedAt)),released:\(offset(releasedAt))"
        ].joined(separator: " ")
    }
    private func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
    }
    private func offset(_ instant: ContinuousClock.Instant?) -> String {
        guard let instant else { return "none" }
        return "\(milliseconds(instant - createdAt))"
    }
    private func phaseRange(_ phase: Phase) -> String {
        guard let first = phase.first, let last = phase.last else { return "none" }
        return "\(milliseconds(first - createdAt))..\(milliseconds(last - createdAt))"
    }
    private func takeSatisfiedArrivalsLocked() -> [CheckedContinuation<Bool, Never>] {
        guard !released else { return [] }
        let satisfied = arrivals.filter { holds.count >= $0.target }
        arrivals.removeAll { holds.count >= $0.target }
        return satisfied.map { $0.continuation }
    }
}

private struct BrokerAdmissionClosed: Error {}

/// Structural, privacy-safe diagnostics for the acquire/retire race. A default-mode
/// failure names each completed phase with its elapsed time and the error case, never
/// a path, payload or provider data.
private enum AcquireRacePhase: String {
    case fixture, snapshot, serverStart, requestStart, clientConnect, authorizeEnter, barrierPause, authorizeReturn, retire, barrierOpen, response, leaseCheck
}

private struct AcquireRacePhaseFailure: Error, CustomStringConvertible {
    let phases: [String]
    let cause: String
    let total: Duration
    var description: String {
        "acquire race \(phases.joined(separator: " ")) error=\(cause) total=\(total)"
    }
}

private func acquireRaceCause(_ error: any Error) -> String {
    if let error = error as? OpenCodeServiceError { return "OpenCodeServiceError.\(error.rawValue)" }
    if let error = error as? StatusIngressError {
        switch error {
        case .timedOut: return "StatusIngressError.timedOut"
        case .messageTooLarge: return "StatusIngressError.messageTooLarge"
        case .unsafeDirectory: return "StatusIngressError.unsafeDirectory"
        case .socketPathTooLong: return "StatusIngressError.socketPathTooLong"
        case .socketExists: return "StatusIngressError.socketExists"
        case .socketFailure: return "StatusIngressError.socketFailure"
        case .unsupportedPlatform: return "StatusIngressError.unsupportedPlatform"
        }
    }
    if let error = error as? OpenCodeVersionProbe.Failure { return "OpenCodeVersionProbe.Failure.\(error)" }
    if error is CancellationError { return "CancellationError" }
    return String(describing: type(of: error))
}

private final class AcquireRaceTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let started = ContinuousClock.now
    private var marks: [(phase: AcquireRacePhase, instant: ContinuousClock.Instant)] = []

    func mark(_ phase: AcquireRacePhase) {
        let instant = ContinuousClock.now
        lock.withLock { marks.append((phase, instant)) }
    }

    func failure(_ error: any Error) -> AcquireRacePhaseFailure {
        lock.withLock {
            AcquireRacePhaseFailure(
                phases: marks.map { "\($0.phase.rawValue)=\(started.duration(to: $0.instant))" },
                cause: acquireRaceCause(error),
                total: started.duration(to: .now)
            )
        }
    }
}

/// Holds one acquire inside the server's authorization boundary so a test can
/// retire its terminal before the lease reservation is made.
private actor RetireAcquireBarrier {
    private var paused = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func pause() async {
        paused = true
        arrival?.resume(); arrival = nil
        await withCheckedContinuation { release = $0 }
    }
    func waitUntilPaused() async {
        guard !paused else { return }
        await withCheckedContinuation { arrival = $0 }
    }
    func open() {
        release?.resume(); release = nil
    }
}

#endif
