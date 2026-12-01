#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(HeavyTestWork(), .serialized, .timeLimit(.minutes(2)))
struct RepositoryRPCTests {
    @Test func defaultUnsupportedHostDoesNotTouchTerminalControl() async {
        let recorder = TerminalConnectionTests.RecordingHost()
        let host: any TerminalHost = recorder
        await #expect(throws: RepositoryProblem.unsupported) { _ = try await host.repositorySnapshot(at: "/synthetic") }
        await #expect(throws: RepositoryProblem.unsupported) { _ = try await host.repositoryDiff(at: "/synthetic", path: "file", side: .unstaged) }
        #expect(await recorder.calls.isEmpty)
    }

    @Test func newClientNeverSendsRepositoryOperationsToLegacyHost() async throws {
        let legacy = try RepositoryWirePeer(); defer { legacy.stop() }
        let client = RemoteTerminalHost(paths: legacy.paths)
        #expect(await client.sessions().first?.id == legacy.terminal.id)
        await #expect(throws: RepositoryProblem.unsupported) { _ = try await client.repositorySnapshot(at: "/synthetic") }
        await #expect(throws: RepositoryProblem.unsupported) { _ = try await client.repositoryDiff(at: "/synthetic", path: "file", side: .unstaged) }
        #expect(legacy.repositoryAttempts == 0)
        let attachment = try await client.attach(legacy.terminal.id)
        let receiving = Task { for await _ in attachment.updates {} }
        try await client.sendInput([120], to: legacy.terminal.id)
        #expect(legacy.inputByteCount == 1)
        #expect(await client.availabilityProblem() == nil)
        await client.disconnect(); receiving.cancel()
    }

    @Test func phaseFourHostDoesNotReceiveWorktreeOperations() async throws {
        let peer = try RepositoryWirePeer(repositoryRevision: 1); defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        await #expect(throws: RepositoryProblem.unsupported) { _ = try await client.worktrees(at: "/synthetic") }
        await #expect(throws: RepositoryProblem.unsupported) { _ = try await client.createWorktree(WorktreeCreation(sourceDirectory: "/repo", destination: "/new", newBranch: "new", baseCommit: "HEAD"), operationID: UUID()) }
        let info = await client.runtimeInfo()
        #expect(info?.supportsRepositoryReview == true && info?.supportsWorktreeLaunch == false)
        #expect(peer.repositoryAttempts == 0)
        #expect(await client.sessions().first?.id == peer.terminal.id)
        await client.disconnect()
    }
    @Test func worktreeEnumerationUsesProductionRPCAndIndependentCapability() async throws {
        let fixture = try RepositoryRPCFixture()
        let list = try await fixture.client.worktrees(at: fixture.files.a.path)
        #expect(list.map(\.path) == [fixture.files.a.path])
        #expect(await fixture.client.runtimeInfo()?.supportsWorktreeLaunch == true)
        await fixture.close()
    }

    @Test func clientRejectsDifferentPayloadBeforeCoalescing() async throws {
        let peer = try RepositoryWirePeer(repositoryRevision: 1, worktreeRevision: 1); defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths), id = UUID()
        let original = WorktreeCreation(sourceDirectory: "/repo", destination: "/new", newBranch: "new", baseCommit: "HEAD")
        let first = Task { try await client.createWorktree(original, operationID: id) }
        let sentDeadline = ContinuousClock.now + TestDeadline.progress
        while peer.repositoryAttempts == 0, ContinuousClock.now < sentDeadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(peer.repositoryAttempts == 1)
        let changed = WorktreeCreation(sourceDirectory: "/repo", destination: "/different", newBranch: "new", baseCommit: "HEAD")
        await #expect(throws: RepositoryProblem.invalidRequest) { _ = try await client.createWorktree(changed, operationID: id) }
        let same = Task { try await client.createWorktree(original, operationID: id) }
        // Replying before this caller joins would complete the operation, so it would transmit again
        // and wait out the 90-second mutation timeout.
        let joinDeadline = ContinuousClock.now + TestDeadline.progress
        while await client.pendingCallerCount(for: id) < 2, ContinuousClock.now < joinDeadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await client.pendingCallerCount(for: id) == 2)
        #expect(await client.sessions().first?.id == peer.terminal.id)
        #expect(peer.repositoryAttempts == 1)
        try peer.finishMutation(path: "/new")
        #expect(try await first.value.path == "/new")
        #expect(try await same.value.path == "/new")
        #expect(peer.repositoryAttempts == 1)
        await client.disconnect()
    }
    @Test func hostCacheRejectsDifferentPayloadAcrossConnectionsAndAfterCompletion() async throws {
        let fixture = try RepositoryRPCFixture(), other = RemoteTerminalHost(paths: fixture.paths), id = UUID()
        let destination = fixture.files.root.appendingPathComponent("rpc worktree")
        let request = WorktreeCreation(sourceDirectory: fixture.files.a.path, destination: destination.path, newBranch: "rpc", baseCommit: "HEAD")
        let first = try await fixture.client.createWorktree(request, operationID: id)
        #expect(try await other.createWorktree(request, operationID: id) == first)
        await #expect(throws: RepositoryProblem.invalidRequest) {
            _ = try await other.createWorktree(WorktreeCreation(sourceDirectory: request.sourceDirectory, destination: request.destination, newBranch: "other", baseCommit: request.baseCommit), operationID: id)
        }
        #expect(try await other.worktrees(at: fixture.files.a.path).count == 2)
        #expect(await other.availabilityProblem() == nil)
        await other.disconnect(); await fixture.close()
    }

    @Test func lostReplyKeepsStartedMutationAndSameGenerationCanReconcile() async throws {
        let files = try GitRepositoryFixture(), destination = files.root.appendingPathComponent("lost-reply"), ready = files.root.appendingPathComponent("ready"), release = files.root.appendingPathComponent("release")
        let script = try files.script("""
        import os,sys,time
        if 'worktree' in sys.argv and 'add' in sys.argv:
         open(\(String(reflecting: ready.path)),'w').close()
         while not os.path.exists(\(String(reflecting: release.path))): time.sleep(.005)
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """)
        let fixture = try RepositoryRPCFixture(files: files, executable: script), id = UUID()
        let request = WorktreeCreation(sourceDirectory: files.a.path, destination: destination.path, newBranch: "lost-reply", baseCommit: "HEAD")
        let first = Task { try await fixture.client.createWorktree(request, operationID: id) }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: ready.path) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        await fixture.client.disconnect()
        if case .success = await first.result { Issue.record("Disconnected caller received a success reply") }
        try Data().write(to: release)
        let other = RemoteTerminalHost(paths: fixture.paths)
        let result = try await other.createWorktree(request, operationID: id)
        #expect(result.path == destination.path && result.branch == "lost-reply")
        #expect(try await other.worktrees(at: files.a.path).count == 2)
        await other.disconnect(); await fixture.close()
    }

    @Test func hostGenerationChangeCannotReplayPreviousMutation() async throws {
        let fixture = try RepositoryRPCFixture(), id = UUID(), destination = fixture.files.root.appendingPathComponent("generation-worktree")
        let request = WorktreeCreation(sourceDirectory: fixture.files.a.path, destination: destination.path, newBranch: "generation", baseCommit: "HEAD")
        _ = try await fixture.client.createWorktree(request, operationID: id)
        fixture.server.stop(); await fixture.host.shutdown()
        for _ in 0..<500 where FileManager.default.fileExists(atPath: fixture.paths.socket.path) { try await Task.sleep(for: .milliseconds(5)) }
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")), monitorSession: .shared, environment: fixture.files.environment)
        let next = try PersistentTerminalHost(local: local, store: SessionStore(directory: fixture.files.root.appendingPathComponent("replacement-state")))
        let server = HostRPCServer(host: next, paths: fixture.paths)
        try server.start()
        do {
            #expect(await fixture.client.sessions().isEmpty)
            await #expect(throws: RepositoryProblem.changed) { _ = try await fixture.client.createWorktree(request, operationID: id) }
            #expect(try await fixture.client.worktrees(at: fixture.files.a.path).count == 2)
        } catch { server.stop(); await next.shutdown(); await fixture.close(); throw error }
        server.stop(); await next.shutdown(); await fixture.close()
    }

    @Test func oversizedWorktreePayloadDoesNotTransmitOrBreakTheChannel() async throws {
        let peer = try RepositoryWirePeer(repositoryRevision: 1, worktreeRevision: 1); defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        let request = WorktreeCreation(sourceDirectory: "/repo", destination: "/" + String(repeating: "x", count: 300_000), newBranch: "new", baseCommit: "HEAD")
        await #expect(throws: RepositoryProblem.tooLarge) { _ = try await client.createWorktree(request, operationID: UUID()) }
        #expect(peer.repositoryAttempts == 0)
        #expect(await client.sessions().first?.id == peer.terminal.id)
        await client.disconnect()
    }

    @Test func maintenanceRejectsCreationBeforeAnyRepositoryMutation() async throws {
        let fixture = try RepositoryRPCFixture(), destination = fixture.files.root.appendingPathComponent("maintenance")
        await fixture.client.setMaintenance(true)
        let request = WorktreeCreation(sourceDirectory: fixture.files.a.path, destination: destination.path, newBranch: "maintenance", baseCommit: "HEAD")
        do { _ = try await fixture.client.createWorktree(request, operationID: UUID()); Issue.record("Maintenance admitted a mutation") }
        catch { #expect(error is TerminalHostError) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(try await fixture.client.worktrees(at: fixture.files.a.path).count == 1)
        await fixture.close()
    }

    @Test func readDeadlineCancelsOnlyItsRequestAndKeepsTransportUsable() async throws {
        let peer = try RepositoryWirePeer(repositoryRevision: 1); defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        await #expect(throws: RepositoryProblem.timedOut) { _ = try await client.repositorySnapshot(at: "/synthetic") }
        #expect(await client.sessions().first?.id == peer.terminal.id)
        #expect(peer.repositoryAttempts == 1 && peer.cancelledRequestCount == 1)
        #expect(await client.availabilityProblem() == nil)
        await client.disconnect()
    }

    @Test func oversizedRepositoryRequestDoesNotPoisonTheConnection() async throws {
        let peer = try RepositoryWirePeer(repositoryRevision: 1); defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        let oversized = "/" + String(repeating: "x", count: 1_048_576)
        await #expect(throws: RepositoryProblem.tooLarge) { _ = try await client.repositorySnapshot(at: oversized) }
        #expect(await client.sessions().first?.id == peer.terminal.id)
        #expect(peer.repositoryAttempts == 0)
        #expect(await client.availabilityProblem() == nil)
        await client.disconnect()
    }

    @Test func readPendingBudgetAndCancellationCannotAccumulateWaiters() async throws {
        let peer = try RepositoryWirePeer(repositoryRevision: 1); defer { peer.stop() }
        let client = RemoteTerminalHost(paths: peer.paths)
        var results: [RepositoryProblem] = []
        await withTaskGroup(of: RepositoryProblem.self) { group in
            for _ in 0..<19 { group.addTask {
                do { _ = try await client.repositorySnapshot(at: "/synthetic"); return .invalidRequest }
                catch { return error as? RepositoryProblem ?? .invalidRequest }
            } }
            if let first = await group.next() { results.append(first); #expect(first == .busy) }
            group.cancelAll()
            for await result in group { results.append(result) }
        }
        #expect(results.filter { $0 == .busy }.count == 1)
        #expect(results.filter { $0 == .cancelled }.count == 18)
        #expect(await client.sessions().first?.id == peer.terminal.id)
        #expect(peer.repositoryAttempts == 18 && peer.cancelledRequestCount == 18)
        #expect(await client.availabilityProblem() == nil)
        await client.disconnect()
    }

    @Test func legacyClientCanReadNewHelloAndCatalogueWithoutNewCases() async throws {
        let fixture = try RepositoryRPCFixture()
        let socket = try HostSocketConnection.connect(paths: fixture.paths)
        let pair = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(4))
        socket.start(onFrame: { pair.continuation.yield($0) }, onClose: { pair.continuation.finish() })
        var iterator = pair.stream.makeAsyncIterator()
        try socket.send(LegacyRepositoryRequest(operation: .hello(1)))
        let bytes = try #require(await iterator.next())
        let first = try JSONDecoder().decode(LegacyRepositoryPacket.self, from: bytes)
        guard case .hello(let hello) = first.body else { Issue.record("Legacy hello was replaced"); socket.close(); await fixture.close(); return }
        #expect(hello.version == 1)
        try socket.send(LegacyRepositoryRequest(generation: hello.generation, operation: .list))
        let listed = try #require(await iterator.next())
        guard case .sessions = try JSONDecoder().decode(LegacyRepositoryPacket.self, from: listed).body else { Issue.record("Legacy list was replaced"); socket.close(); await fixture.close(); return }
        socket.close(); await fixture.close()
    }

    @Test func wrongGenerationAndExpiredRepositoryReadsAreTypedAndIsolated() async throws {
        let fixture = try RepositoryRPCFixture(), channel = try HostRPCChannel(paths: fixture.paths)
        let first = try await channel.request(HostRequest(operation: .hello(1)))
        guard case .hello(let hello) = first.body else { Issue.record("No hello"); channel.close(); await fixture.close(); return }
        let requests = [HostRequest(generation: UUID(), operation: .repositorySnapshot(fixture.files.a.path)),
                        HostRequest(generation: hello.generation, issuedAt: Date(timeIntervalSinceNow: -121), operation: .repositorySnapshot(fixture.files.a.path))]
        for request in requests {
            let reply = try await channel.requestRepository(request)
            if case .repositoryFailure(.changed) = reply.body {} else { Issue.record("Stale repository read was accepted") }
        }
        let reply = try await channel.request(HostRequest(generation: hello.generation, operation: .list))
        if case .sessions = reply.body {} else { Issue.record("Domain failure broke list") }
        #expect(!channel.isClosed)
        channel.close(); await fixture.close()
    }

    @Test func repositoryFailureDoesNotInterruptBusyPTYOrFollowingInput() async throws {
        let fixture = try RepositoryRPCFixture(), client = fixture.client
        let terminal = try await client.create(TerminalLaunchSpec(executable: "/usr/bin/python3", arguments: ["-u", "-c", "import sys,time,select\nwhile True:\n print('tick',flush=True)\n if select.select([sys.stdin],[],[],.02)[0]: print('echo:'+sys.stdin.readline(),flush=True)"],
            workingDirectory: fixture.files.a.path, title: "owned busy fixture", harness: .shell))
        let attachment = try await client.attach(terminal.id)
        let receiving = Task { for await _ in attachment.updates {} }
        await #expect(throws: RepositoryProblem.notRepository) { _ = try await client.repositorySnapshot(at: fixture.files.root.path) }
        try await client.sendInput(Array("repository-probe\n".utf8), to: terminal.id)
        var echoed = false
        for _ in 0..<100 {
            if try await client.preview(terminal.id, lines: 10).contains(where: { $0.contains("repository-probe") }) { echoed = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(echoed)
        #expect(await client.sessions().first?.id == terminal.id)
        #expect(await client.availabilityProblem() == nil)
        receiving.cancel(); await fixture.close()
    }

    @Test(arguments: ["missing", "timeout", "overflow"])
    func gitFailuresAreDomainRepliesAndLeaveCatalogueUsable(_ mode: String) async throws {
        let files = try GitRepositoryFixture()
        let executable: URL
        let problem: RepositoryProblem
        switch mode {
        case "missing": executable = files.root.appendingPathComponent("missing-git"); problem = .gitFailed(exitCode: -ENOENT)
        case "timeout": executable = try files.script("import time\nwhile True: time.sleep(.1)"); problem = .timedOut
        default: executable = try files.script("import os\nwhile True: os.write(1,b'x'*65536)"); problem = .tooLarge
        }
        let fixture = try RepositoryRPCFixture(files: files, executable: executable), client = fixture.client
        let terminal = try await client.create(TerminalLaunchSpec(executable: "/bin/cat", workingDirectory: files.a.path, title: "owned input fixture", harness: .shell))
        let attachment = try await client.attach(terminal.id)
        let receiving = Task { for await _ in attachment.updates {} }
        defer { receiving.cancel() }
        await #expect(throws: problem) { _ = try await client.repositorySnapshot(at: files.a.path) }
        try await client.sendInput([120, 13], to: terminal.id)
        #expect(await client.sessions().first?.id == terminal.id)
        #expect(await client.availabilityProblem() == nil)
        await fixture.close()
    }

    @Test func escapedPreviewAndStatusLimitUseOrdinaryBoundedReplies() async throws {
        let fixture = try RepositoryRPCFixture(), client = fixture.client
        try Data((String(repeating: "\u{1}", count: 160_000) + "\n").utf8).write(to: fixture.files.a.appendingPathComponent("tracked.txt"))
        let preview = try await client.repositoryDiff(at: fixture.files.a.path, path: "tracked.txt", side: .unstaged)
        #expect(preview.isTruncated)
        let body = HostResponse(id: UUID(), generation: fixture.host.generation, body: .repositoryDiff(preview))
        #expect(try JSONEncoder().encode(body).count <= 524_288)
        #expect(await client.availabilityProblem() == nil)
        _ = await client.sessions(); await fixture.close()
        let files = try GitRepositoryFixture()
        let executable = try files.script(#"""
        import os,sys
        if 'status' in sys.argv:
         for i in range(500): os.write(1,b'?? '+b'\x01'*160+str(i).encode()+b'\0')
         sys.exit(0)
        os.execv('/usr/bin/git',['/usr/bin/git']+sys.argv[1:])
        """#)
        let oversized = try RepositoryRPCFixture(files: files, executable: executable)
        await #expect(throws: RepositoryProblem.tooLarge) { _ = try await oversized.client.repositorySnapshot(at: files.a.path) }
        _ = await oversized.client.sessions()
        #expect(await oversized.client.availabilityProblem() == nil)
        await oversized.close()
    }

    @Test func cancelledReadAndHostShutdownReapOwnedGitWithoutClosingChannel() async throws {
        let files = try GitRepositoryFixture(), pidFile = files.root.appendingPathComponent("git-pid")
        let executable = try files.script("import os,time\nopen(\(String(reflecting: pidFile.path)),'w').write(str(os.getpid()))\nwhile True: time.sleep(.1)")
        let fixture = try RepositoryRPCFixture(files: files, executable: executable), client = fixture.client
        let directory = files.a.path
        let read = Task { try await client.repositorySnapshot(at: directory) }
        defer { read.cancel() }
        try await waitForFile(pidFile)
        read.cancel()
        await #expect(throws: RepositoryProblem.cancelled) { _ = try await read.value }
        try await waitForReap(pidFile)
        _ = await client.sessions(); #expect(await client.availabilityProblem() == nil)
        try FileManager.default.removeItem(at: pidFile)
        let local = fixture.local
        let inProcess = Task { try await local.repositorySnapshot(at: directory) }
        defer { inProcess.cancel() }
        try await waitForFile(pidFile)
        await local.shutdown()
        await #expect(throws: RepositoryProblem.cancelled) { _ = try await inProcess.value }
        try await waitForReap(pidFile)
        await fixture.close()
    }

    @Test func cancellationBeforeAdmissionCannotStartAnOwnedGitRead() async throws {
        let files = try GitRepositoryFixture(), pidFile = files.root.appendingPathComponent("admission-git-pid")
        let executable = try files.script("import os,time\nopen(\(String(reflecting: pidFile.path)),'w').write(str(os.getpid()))\nwhile True: time.sleep(.1)")
        let gate = RepositoryAdmissionTestGate()
        let fixture = try RepositoryRPCFixture(files: files, executable: executable, beforeAdmission: { await gate.hold() })
        defer { Task { await gate.release(); await fixture.close() } }
        let socket = try HostSocketConnection.connect(paths: fixture.paths), inbox = RepositoryReplyInbox()
        defer { socket.close() }
        socket.start(onFrame: { data in
            if let reply = try? JSONDecoder().decode(HostResponse.self, from: data) { Task { await inbox.put(reply) } }
        }, onClose: {})
        let helloRequest = HostRequest(operation: .hello(1)); try socket.send(helloRequest)
        let helloReply = try await inbox.take(helloRequest.id)
        guard case .hello(let hello) = helloReply.body else { Issue.record("Missing hello"); return }
        let read = HostRequest(generation: hello.generation, operation: .repositorySnapshot(files.a.path)); try socket.send(read)
        for _ in 0..<500 where await !gate.entered { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.entered)
        let cancel = HostRequest(generation: hello.generation, operation: .cancel(read.id)); try socket.send(cancel)
        let acknowledgement = try await inbox.take(cancel.id)
        guard case .ok = acknowledgement.body else { Issue.record("Cancel not acknowledged"); return }
        let list = HostRequest(generation: hello.generation, operation: .list); try socket.send(list)
        let listed = try await inbox.take(list.id)
        guard case .sessions = listed.body else { Issue.record("Admission blocked catalogue"); return }
        await gate.release()
        let result = try await inbox.take(read.id)
        if case .repositoryFailure(.cancelled) = result.body {} else { Issue.record("Cancellation before registration was lost") }
        #expect(!FileManager.default.fileExists(atPath: pidFile.path), "Cancelled pre-admission read launched Git")
        await fixture.close()
    }

    private func waitForFile(_ url: URL) async throws {
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: url.path) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(FileManager.default.fileExists(atPath: url.path))
    }
    private func waitForReap(_ file: URL) async throws {
        let text = try String(contentsOf: file, encoding: .utf8), pid = try #require(Int32(text))
        for _ in 0..<200 {
            if kill(pid, 0) < 0 && errno == ESRCH { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        var status: Int32 = 0
        #expect(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD)
    }
}

private final class RepositoryRPCFixture: Sendable {
    let files: GitRepositoryFixture
    let local: LocalTerminalHost
    let host: PersistentTerminalHost
    let paths: HostServicePaths
    let server: HostRPCServer
    let client: RemoteTerminalHost
    init(files: GitRepositoryFixture? = nil, executable: URL = URL(fileURLWithPath: "/usr/bin/git"), beforeAdmission: (@Sendable () async -> Void)? = nil) throws {
        let files = try files ?? GitRepositoryFixture(); self.files = files
        local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: URL(fileURLWithPath: "/private/tmp")),
            monitorSession: .shared, environment: files.environment, repositoryExecutable: executable)
        host = try PersistentTerminalHost(local: local, store: SessionStore(directory: files.root.appendingPathComponent("state")))
        paths = try HostServicePaths(namespace: "test.repository." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        if let beforeAdmission { server = HostRPCServer(host: host, paths: paths, beforeRepositoryAdmission: beforeAdmission) }
        else { server = HostRPCServer(host: host, paths: paths) }
        try server.start()
        client = RemoteTerminalHost(paths: paths)
    }
    deinit {
        server.stop()
        let client = client, host = host, files = files, directory = paths.directory
        Task {
            await client.disconnect(); await host.shutdown()
            try? FileManager.default.removeItem(at: directory)
            withExtendedLifetime(files) {}
        }
    }
    func close() async {
        await client.disconnect(); server.stop(); await host.shutdown()
        try? FileManager.default.removeItem(at: paths.directory)
    }
}

// Models deliberately omit repository fields/cases: these are the old peer's actual codec boundary.
private struct LegacyRepositoryHello: Codable {
    let version: Int
    let hostID: UUID
    let generation: UUID
    var discoveryRevision: Int? = 1
    var openCodeLaunchRevision: Int? = 2
}
private struct LegacyRepositoryRequest: Codable {
    var id = UUID()
    var generation: UUID?
    var issuedAt = Date()
    var operation: Operation
    enum Operation: Codable { case hello(Int), list }
}
private struct LegacyRepositoryPacket: Codable {
    let id: UUID
    let generation: UUID
    var sequence: UInt64?
    let body: Body
    enum Body: Codable {
        case hello(LegacyRepositoryHello), sessions([TerminalSession], Bool), attachment(UUID, Bool)
        case update(WirePresentation), ok, failure(TerminalHostError)
    }
}

/// The lock protects socket/lifecycle/counters. The listener descriptor is closed under
/// that lock by its accept thread; stop only shuts down a still-owned listener.
private final class RepositoryWirePeer: @unchecked Sendable {
    let paths: HostServicePaths
    let terminal = TerminalSession(title: "legacy fixture", workingDirectory: "/synthetic", harness: .shell, process: .running)
    private let generation = UUID(), hostID = UUID(), attachment = UUID()
    private let lock = NSLock()
    private let listener: Int32
    private var listenerClosed = false, stopped = false
    private var connection: HostSocketConnection?
    private var repositoryFrames = 0, inputBytes = 0
    private var cancellations: Set<UUID> = []
    private let repositoryRevision: Int?
    private let worktreeRevision: Int?
    private var mutationRequests: Set<UUID> = []
    var repositoryAttempts: Int { lock.withLock { repositoryFrames } }
    var inputByteCount: Int { lock.withLock { inputBytes } }
    var cancelledRequestCount: Int { lock.withLock { cancellations.count } }
    init(repositoryRevision: Int? = nil, worktreeRevision: Int? = nil) throws {
        self.worktreeRevision = worktreeRevision
        self.repositoryRevision = repositoryRevision
        paths = try HostServicePaths(namespace: "test.legacy." + UUID().uuidString, base: URL(fileURLWithPath: "/private/tmp"))
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw TerminalHostError.notRunning }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) { pointer in pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 1) == 0 else { Darwin.close(listener); throw TerminalHostError.notRunning }
        Thread.detachNewThread { [self] in
            defer { lock.withLock { Darwin.close(listener); listenerClosed = true } }
            let accepted = accept(listener, nil, nil)
            guard accepted >= 0 else { return }
            let socket = HostSocketConnection(descriptor: accepted, maxReceived: 1_048_576)
            let keep = lock.withLock { () -> Bool in guard !stopped else { return false }; connection = socket; return true }
            guard keep else { socket.close(); return }
            socket.start(onFrame: { [weak self, weak socket] bytes in
                guard let self, let socket else { return }
                do {
                    let request = try JSONDecoder().decode(HostRequest.self, from: bytes)
                    let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                    let operation = raw?["operation"] as? [String: Any]
                    if operation?.keys.contains(where: { $0.hasPrefix("repository") || $0 == "worktrees" || $0 == "createWorktree" }) == true {
                        lock.withLock { repositoryFrames += 1; if case .createWorktree = request.operation { mutationRequests.insert(request.id) } }
                        if repositoryRevision == nil { socket.close() }
                        if case .createWorktree(let payload) = request.operation, payload.destination.utf8.count > 262_144 {
                            try socket.send(HostResponse(id: request.id, generation: generation, body: .worktree(GitWorktree(path: "/unexpected-transmission"))))
                        }
                        return // Modern mode intentionally withholds reads to test ownership/deadlines.
                    }
                    func reply(_ body: LegacyRepositoryPacket.Body, sequence: UInt64? = nil) throws {
                        try socket.send(LegacyRepositoryPacket(id: request.id, generation: generation, sequence: sequence, body: body))
                    }
                    switch request.operation {
                    case .hello:
                        if let repositoryRevision {
                            try socket.send(HostResponse(id: request.id, generation: generation,
                                body: .hello(HostHello(version: 1, hostID: hostID, generation: generation, repositoryRevision: repositoryRevision, worktreeRevision: worktreeRevision))))
                        } else { try reply(.hello(LegacyRepositoryHello(version: 1, hostID: hostID, generation: generation))) }
                    case .cancel(let id): lock.withLock { _ = cancellations.insert(id) }; try reply(.ok)
                    case .list: try reply(.sessions([terminal], false))
                    case .attach: try reply(.attachment(attachment, true)); try reply(.update(.bytes(Data("legacy".utf8))), sequence: 0)
                    case .input(let id, let supplied, let bytes):
                        guard id == terminal.id, supplied == attachment else { try reply(.failure(.notRunning)); return }
                        lock.withLock { inputBytes += bytes.count }; try reply(.ok)
                    default: try reply(.ok)
                    }
                } catch { socket.close() }
            }, onClose: {})
        }
    }
    func finishMutation(path: String) throws {
        let (socket, requests) = lock.withLock { (connection, mutationRequests) }
        for id in requests { try socket?.send(HostResponse(id: id, generation: generation, body: .worktree(GitWorktree(path: path)))) }
    }
    func stop() {
        let socket = lock.withLock { () -> HostSocketConnection? in
            stopped = true
            if !listenerClosed { _ = shutdown(listener, SHUT_RDWR) }
            return connection
        }
        socket?.close()
        try? FileManager.default.removeItem(at: paths.directory)
    }
    deinit { stop() }
}
#endif

#if canImport(Darwin)
private actor RepositoryAdmissionTestGate {
    var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async { entered = true; if !released { await withCheckedContinuation { waiter = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
private actor RepositoryReplyInbox {
    private var replies: [UUID: HostResponse] = [:]
    func put(_ response: HostResponse) { replies[response.id] = response }
    func take(_ id: UUID) async throws -> HostResponse {
        let until = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < until {
            if let reply = replies.removeValue(forKey: id) { return reply }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Owned RPC reply deadline exceeded"); throw RepositoryProblem.timedOut
    }
}
#endif
