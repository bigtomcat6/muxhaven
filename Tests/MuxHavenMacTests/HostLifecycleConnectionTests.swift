#if os(macOS)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

private enum ConnectionFixtureError: Error {
    case expected
    case socket(Int32)
}

/// Only the selected external endpoint is replaced. The real switch still owns
/// selection and protocol dispatch; no app/store/provider is started here.
private actor ConversationSwitchPeer: TerminalHost {
    let terminal = TerminalSession(id: TerminalSessionID(), title: "native", workingDirectory: "/tmp",
                                   harness: .opencode, process: .running, surface: .conversation)
    let attachment = UUID()
    private(set) var actions: [OpenCodeConversationAction] = []
    private(set) var sequences: [UInt64] = []
    private(set) var operations: [UUID] = []
    private(set) var detached: [UUID] = []
    private(set) var ended: [TerminalSessionID] = []
    private(set) var automationRequests: [OpenCodeAutomationRequest] = []
    private(set) var agentMainLaunches: [(request: AgentMainLaunchRequest, operationID: UUID)] = []
    private var automationResponse: OpenCodeAutomationResponse = .failure(.unavailable)
    private var continuation: AsyncStream<OpenCodeConversationUpdate>.Continuation?
    func setAutomationResponse(_ response: OpenCodeAutomationResponse) { automationResponse = response }
    func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        automationRequests.append(request)
        return automationResponse
    }
    func createAgentMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession {
        agentMainLaunches.append((request, operationID))
        return terminal
    }
    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession { terminal }
    func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession {
        operations.append(operationID); return terminal
    }
    func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        guard id == terminal.id else { throw TerminalHostError.unknownTerminal }
        let pair = AsyncStream<OpenCodeConversationUpdate>.makeStream()
        continuation = pair.continuation
        pair.continuation.yield(.snapshot(sequence: 0, OpenCodeConversationState(selectionGeneration: 1)))
        return OpenCodeConversationAttachment(id: attachment, terminalID: id, controlling: true, updates: pair.stream)
    }
    func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID,
                                   requestSequence: UInt64, action: OpenCodeConversationAction) async throws {
        guard id == terminal.id, attachmentID == attachment else { throw TerminalHostError.unknownTerminal }
        actions.append(action); sequences.append(requestSequence)
    }
    func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID,
                                messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        OpenCodeToolDetail(input: session.rawValue + "/" + messageID + "/" + toolID)
    }
    func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws {
        guard id == terminal.id, session.rawValue == "ses-root" else { throw TerminalHostError.unknownTerminal }
    }
    func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] { [query] }
    func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface,
                       operationID: UUID, draft: String?) async throws -> TerminalSession {
        guard id == terminal.id, target == .tui, draft == "kept" else { throw TerminalHostError.unknownTerminal }
        operations.append(operationID); return terminal
    }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() async -> [TerminalSession] { [terminal] }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) async { detached.append(id); continuation?.finish(); continuation = nil }
    func setFocus(_ id: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws { throw TerminalHostError.notRunning }
    func terminate(_ id: TerminalSessionID) async throws { ended.append(id) }
    func forget(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}

    /// Stand-in for the legacy singleton's LAN surface. The switch must never
    /// consult it once a legacy selection is cached; the counter proves it.
    private(set) var lanReads = 0
}

extension ConversationSwitchPeer: LANSharingStatusReading {
    func lanSharingStatusOfActiveConnectedOwner() async throws -> OwnedLANSharingStatus {
        lanReads += 1
        throw DeviceAdministrationError.unavailable
    }
}

private final class ManagedEnsureObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var reconciled = false
    private var started = false
    func recordReconciled(_ value: Bool) { lock.withLock { reconciled = value } }
    func recordServiceStart() { lock.withLock { started = true } }
    var reconciliationWasVisible: Bool { lock.withLock { reconciled } }
    var serviceDidStart: Bool { lock.withLock { started } }
}

/// Failure-only retention for an owned listener whose actual worker could not
/// be joined. Keeping the server and fixture alive retains the real socket,
/// owners and paths instead of deleting a fixture that may still be in use.
@MainActor
private final class OwnedListenerRetention {
    static let shared = OwnedListenerRetention()
    private var listeners: [AnyObject] = []

    func retain(_ listener: AnyObject) {
        guard !listeners.contains(where: { $0 === listener }) else { return }
        listeners.append(listener)
    }

    func release(_ listener: AnyObject) {
        listeners.removeAll { $0 === listener }
    }

    func contains(_ listener: AnyObject) -> Bool {
        listeners.contains { $0 === listener }
    }
}

/// Finish an owned listener before fixture deletion. The fixture is deleted only
/// after an affirmative join; an inconclusive join retains the actual listener,
/// fixture owners and paths for later bounded diagnosis.
@MainActor
private func finishListener(
    _ listener: AnyObject,
    fixture: HostMaintenanceFixture,
    join: @Sendable () async -> Bool
) async -> Bool {
    guard await join() else {
        OwnedListenerRetention.shared.retain(listener)
        fixture.retainForUnresolvedOwnership()
        return false
    }
    await fixture.shutdown()
    return true
}

/// Controlled final descriptor-release gate for the listener ownership
/// regression. The worker blocks here before retiring its owned descriptors;
/// an affirmative bounded join is therefore not possible while it is held.
private final class DescriptorReleaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private var didEnter = false

    func waitForRelease() {
        lock.lock(); didEnter = true; lock.unlock()
        entered.signal()
        release.wait()
    }

    var hasEntered: Bool {
        lock.lock(); defer { lock.unlock() }
        return didEnter
    }

    func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if hasEntered { return true }
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { return hasEntered }
        }
        return hasEntered
    }

    func releaseGate() { release.signal() }
}

/// Actual disposable Unix-socket peer for wire-level connection coverage. It
/// owns one listener and one accepted connection and joins both with a bounded
/// poll; no detached child is left unowned on failure.
private final class ConnectionWireServer: @unchecked Sendable {
    enum Mode: Sendable {
        case normal
        case malformedHello
        case malformedAfterHello
    }

    private let paths: HostServicePaths
    private let mode: Mode
    private let finalReleaseGate: DescriptorReleaseGate?
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var connection: Int32 = -1
    private var stopping = false
    private var finished = true
    private var listRequests = 0
    private var malformedClientEOF = false
    private var malformedPeerOpenAtEOF = false

    init(paths: HostServicePaths, mode: Mode,
         finalReleaseGate: DescriptorReleaseGate? = nil) {
        self.paths = paths
        self.mode = mode
        self.finalReleaseGate = finalReleaseGate
    }

    func start() throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ConnectionFixtureError.socket(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            let failure = errno
            Darwin.close(fd)
            throw ConnectionFixtureError.socket(failure)
        }
        _ = Darwin.unlink(paths.socket.path)
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0,
              Darwin.listen(fd, 4) == 0 else {
            let failure = errno
            Darwin.close(fd)
            throw ConnectionFixtureError.socket(failure)
        }
        lock.lock()
        listener = fd
        finished = false
        lock.unlock()
        Thread.detachNewThread { [self] in run(fd) }
    }

    func listRequestCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return listRequests
    }

    /// True only after the peer actually observed client-initiated EOF after
    /// malformed bytes, while the accepted descriptor was still owned/open.
    func malformedClientCloseObserved() -> (eof: Bool, peerOpen: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (malformedClientEOF, malformedPeerOpenAtEOF)
    }

    func waitForMalformedClientClose(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if malformedClientCloseObserved().eof { return true }
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { return malformedClientCloseObserved().eof }
        }
        return malformedClientCloseObserved().eof
    }

    func stopAndJoin(timeout: Duration = .seconds(5)) -> Bool {
        // Shutdown is serialized with descriptor retirement under the ownership
        // lock. A stale copied FD can therefore never target a reused socket.
        lock.lock()
        stopping = true
        if listener >= 0 { _ = Darwin.shutdown(listener, SHUT_RDWR) }
        if connection >= 0 { _ = Darwin.shutdown(connection, SHUT_RDWR) }
        lock.unlock()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if isFinished { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return isFinished
    }

    private var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    private func run(_ fd: Int32) {
        var accepted: Int32 = -1
        while !isStopping {
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 50)
            if ready > 0, (event.revents & Int16(POLLIN)) != 0 {
                accepted = Darwin.accept(fd, nil, nil)
                if accepted >= 0 { break }
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
            if ready < 0, errno != EINTR { break }
        }
        if accepted >= 0 {
            let flags = fcntl(accepted, F_GETFL)
            if flags >= 0 { _ = fcntl(accepted, F_SETFL, flags & ~O_NONBLOCK) }
            var yes: Int32 = 1
            _ = setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &yes,
                           socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 10, tv_usec: 0)
            _ = setsockopt(accepted, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                           socklen_t(MemoryLayout<timeval>.size))
            lock.lock(); connection = accepted; lock.unlock()
            serve(accepted)
        }
        // Hold the controlled release before descriptor retirement so a join
        // cannot become affirmative while an owned descriptor remains open.
        finalReleaseGate?.waitForRelease()
        // Both owned descriptors are closed under the same ownership lock, and
        // completion is published only after neither can still be touched.
        lock.lock()
        if connection >= 0 {
            Darwin.close(connection)
            connection = -1
        }
        if listener == fd { listener = -1 }
        Darwin.close(fd)
        finished = true
        lock.unlock()
    }

    private var isStopping: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopping
    }

    private func serve(_ fd: Int32) {
        guard let first = readFrame(fd),
              let helloRequest = try? JSONDecoder().decode(HostRequest.self, from: first),
              case .hello = helloRequest.operation else { return }
        if mode == .malformedHello {
            send(fd, Data("not-json".utf8))
            observeClientClose(fd)
            return
        }
        let generation = UUID()
        let hello = HostResponse(
            id: helloRequest.id, generation: generation,
            body: .hello(HostHello(version: HostHello.version,
                                   hostID: UUID(), generation: generation)))
        guard let helloData = try? JSONEncoder().encode(hello) else { return }
        send(fd, helloData)
        if mode == .malformedAfterHello {
            guard readFrame(fd) != nil else { return }
            send(fd, Data("not-json".utf8))
            observeClientClose(fd)
            return
        }
        while !isStopping {
            guard let frame = readFrame(fd),
                  let request = try? JSONDecoder().decode(HostRequest.self, from: frame) else {
                return
            }
            let body: HostResponse.Body
            switch request.operation {
            case .hello:
                body = .hello(HostHello(version: HostHello.version,
                                        hostID: UUID(), generation: generation))
            case .list:
                lock.lock(); listRequests += 1; lock.unlock()
                body = .sessions([], false)
            case .cancel:
                body = .ok
            default:
                body = .failure(.notRunning)
            }
            let response = HostResponse(id: request.id, generation: generation, body: body)
            guard let data = try? JSONEncoder().encode(response) else { return }
            send(fd, data)
        }
    }

    /// Keep the accepted peer owned/open after malformed bytes and observe an
    /// actual client-side EOF. A server-side close or a timeout must not be
    /// recorded as client rejection evidence.
    private func observeClientClose(_ fd: Int32, timeout: Duration = .seconds(2)) {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, !isStopping {
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 50)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            guard (event.revents & (Int16(POLLIN) | Int16(POLLHUP))) != 0 else {
                continue
            }
            var byte: UInt8 = 0
            let received = recv(fd, &byte, 1, 0)
            if received == 0 {
                lock.lock()
                malformedClientEOF = true
                malformedPeerOpenAtEOF = connection == fd
                lock.unlock()
                return
            }
            if received < 0, errno == EINTR || errno == EAGAIN { continue }
            if received < 0 { return }
            // Unexpected bytes before EOF do not establish the client close.
        }
    }

    private func readFrame(_ fd: Int32) -> Data? {
        guard let header = readExactly(fd, 4) else { return nil }
        let count = header.withUnsafeBytes {
            Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)))
        }
        guard count > 0, count <= 1_048_576 else { return nil }
        return readExactly(fd, count)
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var result = Data()
        result.reserveCapacity(count)
        var buffer = [UInt8](repeating: 0, count: min(count, 65_536))
        while result.count < count, !isStopping {
            let received = recv(fd, &buffer, min(buffer.count, count - result.count), 0)
            if received > 0 {
                result.append(contentsOf: buffer.prefix(received))
            } else if received < 0, errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return result.count == count ? result : nil
    }

    private func send(_ fd: Int32, _ data: Data) {
        var size = UInt32(data.count).bigEndian
        let header = Data(bytes: &size, count: 4)
        _ = writeAll(fd, header)
        _ = writeAll(fd, data)
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count, !isStopping {
                let count = Darwin.send(fd, base.advanced(by: offset),
                                        min(65_536, raw.count - offset), 0)
                if count > 0 {
                    offset += count
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return offset == raw.count
        }
    }
}

private func retirementKey(_ result: HostRetirementResult) -> HostBuildKey {
    switch result {
    case .retired(let key), .deferred(let key, _): return key
    }
}

private func retirement(_ results: [HostRetirementResult],
                        for key: HostBuildKey) -> HostRetirementResult? {
    results.first { retirementKey($0) == key }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostLifecycleConnectionTests {
    /// The passive LAN status surface must not follow a cached legacy selection
    /// into the old singleton, and must not resolve/activate a candidate for it.
    @Test func passiveLANStatusNeverFollowsTheLegacySelection() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let peer = ConversationSwitchPeer()
            let facade = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.root,
                connect: { _ in throw TerminalHostError.notRunning })
            let probe = MaintenanceProbe()
            let host = BackgroundHostSwitch(
                controller: fixture.controller(probe: probe), facade: facade, legacy: peer,
                bundledSupport: fixture.targetVerified.published.bundleURL,
                deployment: HostRuntimeDeployment(baseDirectory: fixture.baseDirectory),
                desktopNamespace: fixture.namespace, initialLegacySelectionForTesting: true)
            await #expect(throws: DeviceAdministrationError.self) {
                _ = try await host.lanSharingStatusOfActiveConnectedOwner()
            }
            // The status read neither queried the legacy endpoint nor asked the
            // controller to inspect or activate a candidate.
            #expect(await peer.lanReads == 0)
            #expect(await probe.events().isEmpty)
            await host.disconnect()
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func selectedEndpointForwardsEveryConversationMethodWithoutProtocolDefaults() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let peer = ConversationSwitchPeer()
            let facade = MultiplexedTerminalHost(directory: fixture.directory, catalogueBase: fixture.root,
                                                   connect: { _ in throw TerminalHostError.notRunning })
            let host = BackgroundHostSwitch(
                controller: fixture.controller(probe: MaintenanceProbe()), facade: facade, legacy: peer,
                bundledSupport: fixture.targetVerified.published.bundleURL,
                deployment: HostRuntimeDeployment(baseDirectory: fixture.baseDirectory),
                desktopNamespace: fixture.namespace, initialLegacySelectionForTesting: true)
            let request = OpenCodeConversationRequest(workingDirectory: "/tmp")
            let terminal = try await host.createConversation(request)
            let create = UUID(), replacement = UUID()
            #expect(try await host.createConversation(request, operationID: create).id == terminal.id)
            let attachment = try await host.attachConversation(terminal.id)
            let action = OpenCodeConversationAction.cancelForm(id: "form")
            try await host.performConversationAction(terminal.id, attachmentID: attachment.id,
                                                       requestSequence: 42, action: action)
            #expect(try await host.conversationToolDetail(terminal.id, session: .init("ses-root"),
                                                          messageID: "message", toolID: "tool").input == "ses-root/message/tool")
            try await host.loadOlderConversation(terminal.id, session: .init("ses-root"))
            #expect(try await host.conversationFiles(terminal.id, query: "file") == ["file"])
            _ = try await host.switchSurface(terminal.id, to: .tui, operationID: replacement, draft: "kept")
            #expect(await peer.actions == [action]); #expect(await peer.sequences == [42])
            #expect(await peer.operations == [create, replacement])
            await host.detach(attachment.id)
            #expect(await peer.detached == [attachment.id]); #expect(await peer.ended.isEmpty)
            await host.disconnect()
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func selectedEndpointForwardsAutomationCatalogueAndMutation() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let peer = ConversationSwitchPeer()
            let facade = MultiplexedTerminalHost(directory: fixture.directory, catalogueBase: fixture.root,
                                                 connect: { _ in throw TerminalHostError.notRunning })
            let host = BackgroundHostSwitch(
                controller: fixture.controller(probe: MaintenanceProbe()), facade: facade, legacy: peer,
                bundledSupport: fixture.targetVerified.published.bundleURL,
                deployment: HostRuntimeDeployment(baseDirectory: fixture.baseDirectory),
                desktopNamespace: fixture.namespace, initialLegacySelectionForTesting: true)
            let service = OpenCodeAutomationService(
                hostID: UUID(), hostGeneration: UUID(), serviceGeneration: UUID(),
                version: "2.4.3", serverDirectory: "/tmp")
            let reference = OpenCodeAutomationReference(service: service, automationID: "aut_one")
            let catalogue = OpenCodeAutomationCatalogue(
                scope: .all,
                hosts: [OpenCodeAutomationHostStatus(host: reference.host, supported: true)],
                services: [], observedAt: Date(timeIntervalSince1970: 1))
            await peer.setAutomationResponse(.catalogue(catalogue))
            #expect(await host.openCodeAutomation(.catalogue(.all)) == .catalogue(catalogue))

            let mutation = OpenCodeAutomationMutationResult(
                service: service, automationID: reference.automationID,
                row: nil, outcome: .succeeded)
            await peer.setAutomationResponse(.mutation(mutation))
            #expect(await host.openCodeAutomation(.pause(reference)) == .mutation(mutation))
            #expect(await peer.automationRequests == [.catalogue(.all), .pause(reference)])
            await host.disconnect()
            await facade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The GUI's agent client wraps this production switch. A new main must
    /// reach the selected endpoint with the caller's exact request and
    /// operation ID instead of stopping at the protocol's `unsupported`
    /// default. A selected legacy endpoint without orchestration keeps its own
    /// unsupported failure.
    @Test func selectedEndpointForwardsAgentMainCreationWithoutProtocolDefault() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let peer = ConversationSwitchPeer()
            let facade = MultiplexedTerminalHost(directory: fixture.directory, catalogueBase: fixture.root,
                                                 connect: { _ in throw TerminalHostError.notRunning })
            let host = BackgroundHostSwitch(
                controller: fixture.controller(probe: MaintenanceProbe()), facade: facade, legacy: peer,
                bundledSupport: fixture.targetVerified.published.bundleURL,
                deployment: HostRuntimeDeployment(baseDirectory: fixture.baseDirectory),
                desktopNamespace: fixture.namespace, initialLegacySelectionForTesting: true)
            let client = HostAgentOrchestrationClient(host: host)
            let request = AgentMainLaunchRequest(workingDirectory: "/tmp", firstPrompt: "fix")
            let operationID = UUID()
            let created = try await client.createMain(request, operationID: operationID)
            #expect(created.id == peer.terminal.id)
            let launches = await peer.agentMainLaunches
            let launch = try #require(launches.first)
            #expect(launch.request == request)
            #expect(launch.operationID == operationID)
            await host.disconnect()
            await facade.disconnect()

            let legacyFacade = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.root,
                connect: { _ in throw TerminalHostError.notRunning })
            let legacyHost = BackgroundHostSwitch(
                controller: fixture.controller(probe: MaintenanceProbe()), facade: legacyFacade,
                legacy: UnavailableTerminalHost(),
                bundledSupport: fixture.targetVerified.published.bundleURL,
                deployment: HostRuntimeDeployment(baseDirectory: fixture.baseDirectory),
                desktopNamespace: fixture.namespace, initialLegacySelectionForTesting: true)
            await #expect(throws: AgentOrchestrationError.unsupported) {
                _ = try await legacyHost.createAgentMain(request, operationID: operationID)
            }
            await legacyHost.disconnect()
            await legacyFacade.disconnect()
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Persist a real owner receipt while the controlled owner is idle. The
    /// receipt continues on the next connection without starting that owner.
    private func saveReceipt(_ fixture: HostMaintenanceFixture,
                             for key: HostBuildKey) async throws
        -> HostRetirementReceipt {
        switch key {
        case fixture.formerKey:
            return try await fixture.formerHost.prepareRetirement(
                expected: HostReference(hostID: fixture.formerRuntime.hostID,
                                        generation: fixture.formerGeneration))
        case fixture.sourceKey:
            return try await fixture.sourceHost.prepareRetirement(
                expected: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration))
        case fixture.targetKey:
            return try await fixture.targetHost.prepareRetirement(
                expected: HostReference(hostID: fixture.targetRuntime.hostID,
                                        generation: fixture.targetGeneration))
        default:
            throw ConnectionFixtureError.expected
        }
    }

    /// A non-absence owner observation failure must block both retirement and
    /// selection/start while retaining the specific typed diagnostic.
    private func assertObservationFailureBlocks(
        _ failure: MaintenanceObservationFailure,
        expected: HostLifecycleIssue
    ) async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: terminal.id,
                                              driverID: driverID)
            let invocationID = UUID()
            _ = try await fixture.directory.admitMaintenance(
                request,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: invocationID)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript(
                unreachable: [fixture.targetKey],
                serviceStatus: .enabled, unregisterResult: .notRegistered,
                mapping: .unmapped, proofValid: true)
            script.observationFailures[fixture.sourceKey] = failure
            let controller = fixture.controller(script, probe: probe)

            await #expect(throws: (any Error).self) {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.isEmpty)
            #expect(report.ownerIssues[fixture.sourceRuntime.hostID] == expected)
            #expect(await probe.retirementCallCount() == 0)
            #expect(await probe.selectedStartCount() == 0)
            #expect(await probe.unregisterCount() == 0)
            #expect(await probe.removeCount() == 0)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A review claimed while the retirement pass awaits peer information becomes
    /// the current selected target. Retirement admission must refuse that exact
    /// runtime before any service or deletion boundary is reached.
    @Test func selectedClaimWhilePassAwaitsPreventsRetirementEffects() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            // Use the historical owner: the verified bundled target is now
            // protected from retirement independently of review selection.
            let review = try await fixture.maintenanceReview(target: fixture.formerKey)
            // An unclaimed in-memory review is not directory authority.
            #expect(try await fixture.directory.selectedMaintenanceTarget() == nil)
            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                gatedPeerInfo: [fixture.formerKey], peerInfoGate: gate)
            let controller = fixture.controller(script, probe: probe)
            let running = fixture.call {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            do {
                try await gate.waitUntilEntered()
                // The pass filtered its candidates before this claim committed.
                _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
                await gate.release()
                try await running.value
            } catch {
                await gate.release()
                _ = await running.result
                throw error
            }
            let report = try #require(await controller.lastReconciliation())
            #expect(report.retirements.contains(
                .deferred(fixture.formerKey, .cleanupIncomplete)))
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 0)
            #expect(await probe.removeCount(for: fixture.formerKey) == 0)
            #expect(await probe.serviceActions(for: fixture.formerKey).isEmpty)
            #expect(await probe.unregisterCount() == 0)
            #expect(await probe.removeCount() == 0)
            #expect(await probe.endRequests().isEmpty)
            let snapshot = try await fixture.directory.snapshot()
            #expect(snapshot.maintenanceID == review.id)
            #expect(snapshot.runtimes.first { $0.key == fixture.formerKey }?.phase == .draining)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Two independent connection passes share the real Task 5 original-lock
    /// guard. Both complete reconciliation; only the lock winner obtains
    /// destructive permission and there is no duplicate unregister/removal/proof.
    @Test func independentPassesContendOnRealGuardWithoutDuplicateEffects() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.targetKey],
                serviceStatus: .enabled, unregisterResult: .notRegistered,
                mapping: .unmapped, proofValid: true,
                gatedSignatureVerification: 1, signatureGate: gate)
            let first = fixture.controller(script, probe: probe)
            let second = fixture.controller(script, probe: probe)
            let firstPass = fixture.call {
                try await BackgroundHostService.ensureRunning(using: first)
            }
            do {
                try await gate.waitUntilEntered()
                let secondPass = fixture.call {
                    try await BackgroundHostService.ensureRunning(using: second)
                }
                try await secondPass.value
                await gate.release()
                try await firstPass.value
            } catch {
                await gate.release()
                _ = await firstPass.result
                throw error
            }
            let firstReport = try #require(await first.lastReconciliation())
            let secondReport = try #require(await second.lastReconciliation())
            #expect(firstReport.retirements.contains(.retired(fixture.formerKey)))
            #expect(secondReport.retirements.contains(
                .deferred(fixture.formerKey, .unavailable)))
            #expect(await probe.retirementCallCount() == 2)
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            #expect(await probe.removeCount(for: fixture.formerKey) == 1)
            #expect(probe.mapping.acquisitionCount() == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// An owned real RPC socket must reconcile before the client publishes the
    /// channel. Cached reuse performs no new pass; concurrent callers joining the
    /// same connecting task share one complete pass; a separate connection runs
    /// its own bounded pass.
    @Test func listeningConnectionReconcilesBeforePublishingAndSharesPasses() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = HostRPCServer(host: fixture.targetHost, paths: fixture.targetPaths)
        var client: RemoteTerminalHost?
        var concurrent: RemoteTerminalHost?
        do {
            try server.start()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.sourceKey,
                                                        fixture.targetKey])
            let controller = fixture.controller(script, probe: probe)
            let hook: @Sendable () async throws -> Void = {
                try await BackgroundHostService.reconcileConnection(using: controller)
                await probe.recordConnectionPass()
            }
            let first = RemoteTerminalHost(
                paths: fixture.targetPaths,
                ensureService: {
                    await probe.recordEnsureCall()
                    throw TerminalHostError.launchFailed("unexpected service start")
                },
                connectionReconciliation: hook)
            client = first
            _ = await first.sessions()
            #expect(await probe.ensureCallCount() == 0)
            #expect(await probe.connectionPassCount() == 1)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.isEmpty)
            #expect(report.update == nil)
            #expect(await first.runtimeInfo() != nil)

            // A healthy published channel is reused without a new pass.
            _ = await first.sessions()
            #expect(await probe.connectionPassCount() == 1)
            await first.disconnect()
            client = nil

            let shared = RemoteTerminalHost(
                paths: fixture.targetPaths,
                ensureService: {
                    await probe.recordEnsureCall()
                    throw TerminalHostError.launchFailed("unexpected service start")
                },
                connectionReconciliation: hook)
            concurrent = shared
            async let left = shared.sessions()
            async let right = shared.sessions()
            let (one, two) = await (left, right)
            #expect(one.count == two.count)
            #expect(await probe.connectionPassCount() == 2)
            #expect(await probe.ensureCallCount() == 0)
            await shared.disconnect()
            concurrent = nil
            guard await finishListener(
                server, fixture: fixture,
                join: { await server.stopAndJoinForTesting() }) else {
                Issue.record("Listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
                return
            }
        } catch {
            await client?.disconnect()
            await concurrent?.disconnect()
            if await finishListener(
                server, fixture: fixture,
                join: { await server.stopAndJoinForTesting() }) == false {
                Issue.record("Listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    /// A failed initial open uses the existing ensureRunning fallback, which owns
    /// one complete reconciliation plus selection/start. The already-listening
    /// hook must not run again after that fallback opens the socket, and a cached
    /// healthy channel must not repeat the complete pass.
    @Test func productionFallbackCompletesOneReconciliationWithoutListeningHook() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = HostRPCServer(host: fixture.targetHost, paths: fixture.targetPaths)
        let probe = MaintenanceProbe()
        var remote: RemoteTerminalHost?
        do {
            try await fixture.activateSource()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let script = MaintenanceScript(
                unreachable: [fixture.targetKey],
                serviceStatus: .enabled, unregisterResult: .notRegistered,
                mapping: .unmapped, proofValid: true)
            let controller = fixture.controller(script, probe: probe)
            let hook: @Sendable () async throws -> Void = {
                await probe.recordConnectionPass()
                throw TerminalHostError.launchFailed("reconciliation ran after fallback")
            }
            let client = RemoteTerminalHost(
                paths: fixture.targetPaths,
                ensureService: {
                    await probe.recordEnsureCall()
                    try await BackgroundHostService.ensureRunning(using: controller)
                    try server.start()
                },
                connectionReconciliation: hook)
            remote = client
            _ = await client.sessions()
            #expect(await probe.ensureCallCount() == 1)
            #expect(await probe.connectionPassCount() == 0)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.retirements.contains(.retired(fixture.formerKey)))
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            #expect(await client.runtimeInfo() != nil)

            // The published channel is reused: no second fallback pass and no
            // duplicate guarded retirement work.
            _ = await client.sessions()
            #expect(await probe.ensureCallCount() == 1)
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            await client.disconnect()
            remote = nil
            guard await finishListener(
                server, fixture: fixture,
                join: { await server.stopAndJoinForTesting() }) else {
                Issue.record("Listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
                return
            }
        } catch {
            await remote?.disconnect()
            if await finishListener(
                server, fixture: fixture,
                join: { await server.stopAndJoinForTesting() }) == false {
                Issue.record("Listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    /// A throwing hook leaves the new channel unpublished; a later request opens
    /// a complete replacement. Cancellation and disconnect while the hook awaits
    /// must also prevent publication.
    @Test func failedOrCancelledHookNeverPublishesTheChannel() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = HostRPCServer(host: fixture.targetHost, paths: fixture.targetPaths)
        var failing: RemoteTerminalHost?
        var cancelled: RemoteTerminalHost?
        var disconnected: RemoteTerminalHost?
        do {
            try server.start()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.sourceKey,
                                                        fixture.targetKey])
            let controller = fixture.controller(script, probe: probe)
            let failingClient = RemoteTerminalHost(
                paths: fixture.targetPaths,
                ensureService: {
                    await probe.recordEnsureCall()
                    throw TerminalHostError.launchFailed("unexpected service start")
                },
                connectionReconciliation: {
                    await probe.recordConnectionPass()
                    if await probe.connectionPassCount() == 1 {
                        throw TerminalHostError.launchFailed("hook refused")
                    }
                    try await BackgroundHostService.reconcileConnection(using: controller)
                })
            failing = failingClient
            _ = await failingClient.sessions()
            #expect(await probe.connectionPassCount() == 1)
            #expect(await failingClient.runtimeInfo() == nil)
            _ = await failingClient.sessions()
            #expect(await probe.connectionPassCount() == 2)
            #expect(await failingClient.runtimeInfo() != nil)
            await failingClient.disconnect()
            failing = nil

            let gate = MaintenancePeerGate()
            let cancelledClient = RemoteTerminalHost(
                paths: fixture.targetPaths,
                connectionReconciliation: {
                    await probe.recordConnectionPass()
                    try await gate.arriveAndWait()
                })
            cancelled = cancelledClient
            let running = Task { _ = await cancelledClient.sessions() }
            do {
                try await gate.waitUntilEntered()
                running.cancel()
                await gate.release()
                _ = await running.value
                #expect(await cancelledClient.runtimeInfo() == nil)
            } catch {
                await gate.release()
                _ = await running.result
                throw error
            }
            await cancelledClient.disconnect()
            cancelled = nil

            let disconnectGate = MaintenancePeerGate()
            let disconnectedClient = RemoteTerminalHost(
                paths: fixture.targetPaths,
                connectionReconciliation: {
                    await probe.recordConnectionPass()
                    try await disconnectGate.arriveAndWait()
                })
            disconnected = disconnectedClient
            let waiting = Task { _ = await disconnectedClient.sessions() }
            do {
                try await disconnectGate.waitUntilEntered()
                await disconnectedClient.disconnect()
                await disconnectGate.release()
                _ = await waiting.value
                #expect(await disconnectedClient.runtimeInfo() == nil)
            } catch {
                await disconnectGate.release()
                _ = await waiting.result
                throw error
            }
            disconnected = nil
            guard await finishListener(
                server, fixture: fixture,
                join: { await server.stopAndJoinForTesting() }) else {
                Issue.record("Listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
                return
            }
        } catch {
            await failing?.disconnect()
            await cancelled?.disconnect()
            await disconnected?.disconnect()
            if await finishListener(
                server, fixture: fixture,
                join: { await server.stopAndJoinForTesting() }) == false {
                Issue.record("Listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    /// A second caller that joins one connecting task must not publish or send
    /// on that shared channel after it is cancelled. The initiating caller's
    /// pass and channel remain healthy.
    @Test func cancelledJoinerNeverPublishesOrSendsOnSharedConnection() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = ConnectionWireServer(paths: fixture.targetPaths, mode: .normal)
        var remote: RemoteTerminalHost?
        do {
            try server.start()
            let probe = MaintenanceProbe()
            let gate = MaintenancePeerGate()
            let client = RemoteTerminalHost(
                paths: fixture.targetPaths,
                ensureService: {
                    await probe.recordEnsureCall()
                    throw TerminalHostError.launchFailed("unexpected service start")
                },
                connectionReconciliation: {
                    await probe.recordConnectionPass()
                    try await gate.arriveAndWait()
                })
            remote = client
            let first = Task { _ = await client.sessions() }
            try await gate.waitUntilEntered()
            let second = Task { _ = await client.sessions() }
            // Let the second caller suspend on the shared connecting task before
            // cancelling it. A missed join fails the list-count assertion rather
            // than turning this into a false pass.
            try await Task.sleep(for: .milliseconds(100))
            second.cancel()
            await gate.release()
            _ = await first.value
            _ = await second.value
            #expect(await probe.connectionPassCount() == 1)
            #expect(await probe.ensureCallCount() == 0)
            #expect(server.listRequestCount() == 1)
            #expect(await client.runtimeInfo() != nil)
            #expect(await client.availabilityProblem() == nil)

            // The shared healthy channel is still reusable for the initiator.
            _ = await client.sessions()
            #expect(server.listRequestCount() == 2)
            await client.disconnect()
            remote = nil
            guard await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) else {
                Issue.record("Wire listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
                return
            }
        } catch {
            await remote?.disconnect()
            if await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) == false {
                Issue.record("Wire listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    /// A malformed hello frame is an actual wire failure: the hook never runs,
    /// no channel is published, and the still-open peer observes the client
    /// initiating the close after the malformed frame (not a server-side EOF).
    @Test func malformedWireHelloNeverPublishesOrRunsHook() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = ConnectionWireServer(paths: fixture.targetPaths, mode: .malformedHello)
        var remote: RemoteTerminalHost?
        var request: Task<[TerminalSession], Never>?
        do {
            try server.start()
            let probe = MaintenanceProbe()
            let client = RemoteTerminalHost(
                paths: fixture.targetPaths,
                ensureService: {
                    await probe.recordEnsureCall()
                    throw TerminalHostError.launchFailed("unexpected service start")
                },
                connectionReconciliation: {
                    await probe.recordConnectionPass()
                })
            remote = client
            let running = Task { await client.sessions() }
            request = running
            let observed = await server.waitForMalformedClientClose()
            let close = server.malformedClientCloseObserved()
            if !observed { await client.disconnect() }
            #expect(observed)
            #expect(close.peerOpen)
            _ = await running.value
            request = nil
            #expect(await probe.connectionPassCount() == 0)
            #expect(await probe.ensureCallCount() == 0)
            #expect(await client.runtimeInfo() == nil)
            #expect(await client.availabilityProblem() != nil)
            await client.disconnect()
            remote = nil
            guard await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) else {
                Issue.record("Wire listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
                return
            }
        } catch {
            await remote?.disconnect()
            if let request { _ = await request.value }
            if await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) == false {
                Issue.record("Wire listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    /// A malformed response after a valid, reconciled hello closes the published
    /// channel instead of keeping stale runtime identity usable. The actual
    /// request caller runs concurrently while the still-owned peer observes the
    /// client's close well before any ordinary RPC request timeout.
    @Test func malformedWireResponseAfterHelloClosesPublishedChannel() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = ConnectionWireServer(paths: fixture.targetPaths, mode: .malformedAfterHello)
        var remote: RemoteTerminalHost?
        var request: Task<[TerminalSession], Never>?
        do {
            try server.start()
            let probe = MaintenanceProbe()
            let client = RemoteTerminalHost(
                paths: fixture.targetPaths,
                ensureService: {
                    await probe.recordEnsureCall()
                    throw TerminalHostError.launchFailed("unexpected service start")
                },
                connectionReconciliation: {
                    await probe.recordConnectionPass()
                })
            remote = client
            let running = Task { await client.sessions() }
            request = running
            let observed = await server.waitForMalformedClientClose()
            let close = server.malformedClientCloseObserved()
            if !observed { await client.disconnect() }
            #expect(observed)
            #expect(close.peerOpen)
            _ = await running.value
            request = nil
            #expect(await probe.connectionPassCount() == 1)
            #expect(await client.runtimeInfo() == nil)
            #expect(await client.availabilityProblem() != nil)
            await client.disconnect()
            remote = nil
            guard await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) else {
                Issue.record("Wire listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
                return
            }
        } catch {
            await remote?.disconnect()
            if let request { _ = await request.value }
            if await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) == false {
                Issue.record("Wire listener join was inconclusive; retained actual server, fixture owners and \(fixture.root.path)")
            }
            throw error
        }
    }

    /// An affirmative listener join must not be published until the worker's
    /// owned descriptors are actually released. While the controlled final
    /// release is held, a bounded join cannot return true or delete the fixture;
    /// releasing the actual descriptor retirement makes the join succeed.
    @Test func boundedJoinCannotSucceedWhileFinalDescriptorReleaseIsHeld() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = DescriptorReleaseGate()
        let server = ConnectionWireServer(paths: fixture.targetPaths, mode: .normal,
                                          finalReleaseGate: gate)
        do {
            try server.start()
            let held = await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin(timeout: .milliseconds(150)) })
            #expect(await gate.waitUntilEntered())
            #expect(held == false)
            #expect(OwnedListenerRetention.shared.contains(server))
            #expect(FileManager.default.fileExists(atPath: fixture.root.path))
            #expect(FileManager.default.fileExists(atPath: fixture.targetPaths.socket.path))

            gate.releaseGate()
            guard await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) else {
                Issue.record("Listener join remained inconclusive after descriptor release; retained actual server, fixture owners and \(fixture.root.path)")
                return
            }
            OwnedListenerRetention.shared.release(server)
            #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
        } catch {
            gate.releaseGate()
            if await finishListener(
                server, fixture: fixture,
                join: { server.stopAndJoin() }) == false {
                Issue.record("Listener join was inconclusive after descriptor release; retained actual server, fixture owners and \(fixture.root.path)")
            }
            OwnedListenerRetention.shared.release(server)
            throw error
        }
    }

    /// An injected inconclusive listener join must retain the actual server and
    /// fixture rather than taking a delete-shaped teardown.
    @Test func inconclusiveListenerJoinRetainsActualServerAndFixture() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = HostRPCServer(host: fixture.targetHost, paths: fixture.targetPaths)
        do {
            try server.start()
            let joined = await finishListener(
                server, fixture: fixture, join: { false })
            #expect(joined == false)
            #expect(OwnedListenerRetention.shared.contains(server))
            #expect(FileManager.default.fileExists(atPath: fixture.root.path))
            #expect(FileManager.default.fileExists(atPath: fixture.targetPaths.socket.path))
            guard await finishListener(
                server, fixture: fixture,
                join: { await server.stopAndJoinForTesting() }) else {
                Issue.record("Actual listener join remained inconclusive; retained server, fixture owners and \(fixture.root.path)")
                return
            }
            OwnedListenerRetention.shared.release(server)
        } catch {
            OwnedListenerRetention.shared.release(server)
            await fixture.shutdown()
            throw error
        }
    }

    @Test func productionConnectionInvokesRecoveryThenGuardedRetirement() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            // The saved receipt is independently eligible while the active
            // maintenance intent belongs to another owner set.
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let sourceTerminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: sourceTerminal.id,
                                              driverID: driverID)
            let status = try await fixture.sourceHost.endForMaintenance(request)
            #expect(status.pty == .ended && status.cleanup == .confirmed)

            var script = MaintenanceScript(serviceStatus: .enabled,
                                           unregisterResult: .notRegistered,
                                           mapping: .unmapped,
                                           proofValid: true)
            script.connectionEventOrder = true
            let probe = MaintenanceProbe()
            let controller = fixture.controller(script, probe: probe)
            let endsBefore = await probe.endRequests().count
            let activationBefore = try await fixture.directory.snapshot().active

            try await BackgroundHostService.ensureRunning(using: controller)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.update?.reviewID == review.id)
            #expect(report.update?.targetActivated == false)
            #expect(retirement(report.retirements, for: fixture.formerKey)
                == .retired(fixture.formerKey))

            let events = await probe.events()
            let revocation = try #require(events.firstIndex(of: "revocation-committed"))
            let observed = try #require(events.firstIndex(of: "maintenance-status"))
            let guardIndex = try #require(events.firstIndex(of: "retirement-guard"))
            let unregister = try #require(events.firstIndex(of: "unregister"))
            let selected = try #require(events.firstIndex(of: "selected-start"))
            #expect(revocation < observed)
            #expect(observed < guardIndex)
            #expect(guardIndex < unregister)
            #expect(unregister < selected)
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.formerKey }.isEmpty)
            #expect(await probe.endRequests().count == endsBefore)
            #expect(try await fixture.directory.snapshot().active == activationBefore)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)

            // A repeated connection performs one more bounded pass but does not
            // replay the maintenance end, activation or retired owner start.
            try await BackgroundHostService.ensureRunning(using: controller)
            let repeated = try #require(await controller.lastReconciliation())
            // Retained history is refreshed on every bounded pass; the newest
            // review remains first class without selecting it as a new target.
            #expect(repeated.update?.reviewID == review.id)
            #expect(repeated.update?.targetActivated == false)
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            #expect(await probe.endRequests().count == endsBefore)
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.formerKey }.isEmpty)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase != .retired)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test(arguments: [false, true], [false, true])
    func invalidReplacementDoesNotBlockActiveHostConnection(
        coldStart: Bool, bundledIdentityAvailable: Bool
    ) async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = HostRPCServer(host: fixture.sourceHost, paths: fixture.sourcePaths)
        let probe = MaintenanceProbe()
        let script = MaintenanceScript(serviceStatus: .enabled,
                                       unregisterResult: .notRegistered,
                                       mapping: .unmapped, proofValid: true)
        let controller = fixture.controller(
            script, probe: probe, bundledIdentityAvailable: bundledIdentityAvailable,
            targetFailure: bundledIdentityAvailable ? .invalidSignature : .invalidBundle)
        let remote = RemoteTerminalHost(
            paths: fixture.sourcePaths,
            ensureService: {
                try await BackgroundHostService.ensureManagedRuntime(
                    fixture.sourceRuntime, using: controller
                ) {
                    try server.start()
                }
            },
            connectionReconciliation: {
                try await BackgroundHostService.reconcileConnection(
                    using: controller, owner: fixture.sourceRuntime.hostID)
            })
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            // This owner's retirement was independently admitted, but the
            // owner has not completed its stop yet.
            let former = HostReference(hostID: fixture.formerRuntime.hostID,
                                       generation: fixture.formerGeneration)
            let revision = try await fixture.directory.snapshot().revision
            try await fixture.directory.beginRetirement(former, expectedRevision: revision)
            let admittedRevision = try await fixture.directory.snapshot().revision
            try await fixture.directory.recordRetirementReceipt(
                HostRetirementReceipt(host: former, directoryRevision: admittedRevision))

            // Exercise the post-handshake reconnect or the managed cold-start
            // boundary, depending on whether the peer is already listening.
            if !coldStart { try server.start() }
            #expect(await remote.sessions().contains { $0.id == terminal.id })
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.isEmpty)
            #expect(!(await probe.events()).contains("bundled-stage"))
            let snapshot = try await fixture.directory.snapshot()
            #expect(snapshot.active == fixture.sourceKey)
            #expect(snapshot.runtimes.first { $0.key == fixture.targetKey }?.phase == .ready)
            #expect(snapshot.runtimes.first { $0.key == fixture.formerKey }?.phase == .retired)
            #expect(FileManager.default.fileExists(atPath: fixture.targetVerified.published.bundleURL.path))
            #expect(await probe.removeCount(for: fixture.formerKey) == 1)
        } catch {
            await remote.disconnect()
            _ = await finishListener(server, fixture: fixture) { await server.stopAndJoinForTesting() }
            throw error
        }
        await remote.disconnect()
        #expect(await finishListener(server, fixture: fixture) { await server.stopAndJoinForTesting() })
    }

    @Test func savedReceiptConnectionResumesUnregisterWithoutOwnerStart() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let recordsBefore = try fixture.formerStore.count()
            let script = MaintenanceScript(unreachable: [fixture.targetKey],
                                           serviceStatus: .enabled,
                                           unregisterResult: .notRegistered,
                                           mapping: .unmapped,
                                           proofValid: true)
            let probe = MaintenanceProbe()
            let controller = fixture.controller(script, probe: probe)

            try await BackgroundHostService.ensureRunning(using: controller)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.update == nil)
            #expect(report.issues.isEmpty)
            #expect(retirement(report.retirements, for: fixture.formerKey)
                == .retired(fixture.formerKey))
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            #expect(await probe.removeCount(for: fixture.formerKey) == 1)
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.formerKey }.isEmpty)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.formerKey }?.phase == .retired)
            #expect(!FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            #expect(try fixture.formerStore.count() == recordsBefore)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)

            // A later connection has no eligible work left for this receipt and
            // must not start the historical owner or repeat unregister.
            try await BackgroundHostService.ensureRunning(using: controller)
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.formerKey }.isEmpty)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func connectionUnknownMappingRetainsFilesAndReportsDeferred() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let sourceTerminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(serviceStatus: .enabled,
                                           unregisterResult: .notRegistered,
                                           mapping: .unknown,
                                           proofValid: true)
            let controller = fixture.controller(script, probe: probe)

            try await BackgroundHostService.ensureRunning(using: controller)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.retirements.contains(
                .deferred(fixture.formerKey, .cleanupIncomplete)))
            #expect(await probe.removeCount(for: fixture.formerKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .ready)
            try await fixture.sourceHost.terminateForQuit([sourceTerminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func failedRevocationBlocksRetirementContinuation() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let sourceTerminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            await fixture.directory.setMaintenanceFaultForTesting { point in
                if point == .revocationBeforeCommit {
                    throw ConnectionFixtureError.expected
                }
            }

            await #expect(throws: (any Error).self) {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.contains(.storageUnavailable))
            #expect(await probe.retirementCallCount() == 0)
            #expect(await probe.selectedStartCount() == 0)
            #expect(await probe.endRequests().isEmpty)
            #expect(await probe.unregisterCount() == 0)
            #expect(try await fixture.directory.snapshot().maintenanceID == review.id)
            #expect(try await fixture.directory.retirement(
                hostID: fixture.formerRuntime.hostID) != nil)
            #expect(FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            try await fixture.sourceHost.terminateForQuit([sourceTerminal.id])
        } catch {
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func connectionPreservesActiveAndSelectedTarget() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let sourceTerminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)

            try await BackgroundHostService.ensureRunning(using: controller)
            let report = try #require(await controller.lastReconciliation())
            let retirementCandidates = Set(report.retirements.map(retirementKey))
            #expect(!retirementCandidates.contains(fixture.sourceKey))
            #expect(!retirementCandidates.contains(fixture.targetKey))
            #expect(await probe.removeCount(for: fixture.sourceKey) == 0)
            #expect(await probe.removeCount(for: fixture.targetKey) == 0)
            let snapshot = try await fixture.directory.snapshot()
            #expect(snapshot.active == fixture.sourceKey)
            #expect(snapshot.runtimes.first { $0.key == fixture.sourceKey }?.phase == .active)
            #expect(snapshot.runtimes.first { $0.key == fixture.targetKey }?.phase == .ready)
            #expect(report.update?.targetActivated == false)
            try await fixture.sourceHost.terminateForQuit([sourceTerminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func recoveryDoesNotRestartRetiredHistory() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let formerTerminal = try await fixture.createFormerTerminal()
            try await fixture.formerHost.terminateForQuit([formerTerminal.id])
            try await fixture.activateSource()
            let recordsBefore = try fixture.formerStore.count()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let sourceTerminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.targetKey],
                                           serviceStatus: .enabled,
                                           unregisterResult: .notRegistered,
                                           mapping: .unmapped,
                                           proofValid: true)
            let controller = fixture.controller(script, probe: probe)

            try await BackgroundHostService.ensureRunning(using: controller)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.formerKey }?.phase == .retired)
            #expect(try fixture.formerStore.count() == recordsBefore)

            try await BackgroundHostService.ensureRunning(using: controller)
            let report = try #require(await controller.lastReconciliation())
            #expect(retirement(report.retirements, for: fixture.formerKey)
                == .deferred(fixture.formerKey, .unavailable))
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.formerKey }?.phase == .retired)
            #expect(try fixture.formerStore.count() == recordsBefore)
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.formerKey }.isEmpty)
            #expect(await probe.endRequests().isEmpty)
            #expect(await probe.unregisterCount(for: fixture.formerKey) == 1)
            #expect(await probe.removeCount(for: fixture.formerKey) == 1)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(probe.eventLog.snapshot().contains("selected-start"))
            try await fixture.sourceHost.terminateForQuit([sourceTerminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// An already-revoked review with complete owner evidence but no persisted
    /// aggregate must be refreshed from retained history on connection, even
    /// though no unresolved maintenance gate exists.
    @Test func connectionRefreshesStaleAggregateForCompletedEffects() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: terminal.id,
                                              driverID: driverID)
            let invocationID = UUID()
            _ = try await fixture.directory.admitMaintenance(
                request,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: invocationID)
            _ = try await fixture.directory.recordMaintenanceEvidence(
                request.identity, invocationID: invocationID,
                evidence: HostMaintenanceEvidence(pty: .ended, cleanup: .confirmed,
                                                  issues: []))
            _ = try await fixture.directory.revokeMaintenance(review.id)
            #expect(try fixture.storedUpdateResult(for: review.id) == nil)

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.formerKey,
                                                        fixture.targetKey])
            let controller = fixture.controller(script, probe: probe)
            try await BackgroundHostService.ensureRunning(using: controller)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.update?.reviewID == review.id)
            #expect(report.update?.ended == [request.identity.terminal])
            #expect(report.update?.targetActivated == false)
            let stored = try #require(try fixture.storedUpdateResult(for: review.id))
            #expect(stored.ended == [request.identity.terminal])
            #expect(stored.targetActivated == false)
            #expect(await probe.statusAttemptCount(identity: request.identity) == 1)
            #expect(try await fixture.directory.lastUpdateResult()?.reviewID == review.id)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .ready)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// The history array is one finite snapshot. A review claimed while an
    /// earlier review's owner observation is suspended is neither revoked nor
    /// used to pick the report's update; its active authority remains intact.
    @Test func historySnapshotDoesNotChaseClaimMadeDuringThePass() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let firstReview = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(firstReview,
                                                             driverID: driverID)
            let request = try fixture.request(firstReview, terminalID: terminal.id,
                                              driverID: driverID)
            let invocationID = UUID()
            _ = try await fixture.directory.admitMaintenance(
                request,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: invocationID)
            _ = try await fixture.directory.recordMaintenanceEvidence(
                request.identity, invocationID: invocationID,
                evidence: HostMaintenanceEvidence(pty: .ended, cleanup: .unconfirmed,
                                                  issues: []))
            _ = try await fixture.directory.revokeMaintenance(firstReview.id)

            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey, fixture.targetKey],
                gatedStatus: [fixture.sourceKey], statusGate: gate)
            let controller = fixture.controller(script, probe: probe)
            let running = fixture.call {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            do {
                try await gate.waitUntilEntered()
                let claimedDuringPass = try await fixture.maintenanceReview()
                _ = try await fixture.directory.claimMaintenance(
                    claimedDuringPass, driverID: UUID())
                await gate.release()
                try await running.value
                #expect(try await fixture.directory.maintenance()?.review.id
                    == claimedDuringPass.id)
                let report = try #require(await controller.lastReconciliation())
                #expect(report.update?.reviewID == firstReview.id)
                #expect(report.update?.ended.isEmpty == true)
                let stored = try #require(
                    try fixture.storedUpdateResult(for: firstReview.id))
                #expect(stored.ended.isEmpty)
                #expect(stored.unresolved.contains {
                    $0.terminal == request.identity.terminal
                })
                #expect(try await fixture.directory.lastUpdateResult()?.reviewID
                    == firstReview.id)
                #expect(await probe.statusAttemptCount(
                    identity: request.identity) == 1)
            } catch {
                await gate.release()
                _ = await running.result
                throw error
            }
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A review claimed after recovery commits but before the finite history
    /// snapshot is live authority, not retained history. This connection must
    /// not observe its effect, refresh its aggregate or name it in the report.
    @Test func claimBetweenRecoveryAndHistoryIsNotObservedRefreshedOrReported() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let firstTerminal = try await fixture.createSourceTerminal()
            let secondTerminal = try await fixture.createSourceTerminal()
            let firstReview = try await fixture.maintenanceReview()
            let firstDriver = UUID()
            _ = try await fixture.directory.claimMaintenance(firstReview,
                                                             driverID: firstDriver)
            let firstRequest = try fixture.request(firstReview,
                                                   terminalID: firstTerminal.id,
                                                   driverID: firstDriver)
            let firstInvocation = UUID()
            _ = try await fixture.directory.admitMaintenance(
                firstRequest,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: firstInvocation)
            _ = try await fixture.directory.recordMaintenanceEvidence(
                firstRequest.identity, invocationID: firstInvocation,
                evidence: HostMaintenanceEvidence(pty: .ended,
                                                  cleanup: .unconfirmed,
                                                  issues: []))

            let gate = MaintenancePeerGate()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(
                unreachable: [fixture.formerKey, fixture.targetKey],
                gatedStatus: [fixture.sourceKey], statusGate: gate)
            let controller = fixture.controller(script, probe: probe)
            let running = fixture.call {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            do {
                // Recovery has committed the first review's revocation and is
                // observing its exact owner evidence when the second review is
                // durably claimed.
                try await gate.waitUntilEntered()
                let secondReview = try await fixture.maintenanceReview()
                let secondDriver = UUID()
                _ = try await fixture.directory.claimMaintenance(secondReview,
                                                                 driverID: secondDriver)
                let secondRequest = try fixture.request(secondReview,
                                                        terminalID: secondTerminal.id,
                                                        driverID: secondDriver)
                _ = try await fixture.directory.admitMaintenance(
                    secondRequest,
                    executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                            generation: fixture.sourceGeneration),
                    invocationID: UUID())
                await gate.release()
                try await running.value

                let report = try #require(await controller.lastReconciliation())
                #expect(report.update?.reviewID == firstReview.id)
                #expect(report.issues.isEmpty)
                #expect(await probe.statusAttemptCount(
                    identity: secondRequest.identity) == 0)
                #expect(try fixture.storedUpdateResult(for: secondReview.id) == nil)
                #expect(try await fixture.directory.lastUpdateResult()?.reviewID
                    == firstReview.id)
                #expect(try await fixture.directory.maintenance()?.review.id
                    == secondReview.id)
                #expect(try await fixture.directory.selectedMaintenanceTarget()
                    == secondReview.target)
                #expect(try await fixture.directory.snapshot().maintenanceID
                    == secondReview.id)
            } catch {
                await gate.release()
                _ = await running.result
                throw error
            }
            try await fixture.sourceHost.terminateForQuit(
                [firstTerminal.id, secondTerminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unrelatedOwnerObservationFailureDoesNotBlockHealthyConnection() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = HostRPCServer(host: fixture.sourceHost, paths: fixture.sourcePaths)
        do {
            // Leave an admitted maintenance effect owned by B, then select the
            // healthy A runtime for new work. B's later observation failure is
            // owner-scoped evidence, not a connection failure for A.
            try await fixture.activateSource()
            let sourceTerminal: TerminalSession
            do { sourceTerminal = try await fixture.createSourceTerminal() }
            catch { Issue.record("source create failed: \(error)"); throw error }
            try await fixture.activateTarget()
            let targetTerminal = try await fixture.createTargetTerminal()
            let review = try await fixture.maintenanceReview(target: fixture.targetKey)
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: targetTerminal.id,
                                              driverID: driverID)
            let status: HostMaintenanceEffectStatus
            do { status = try await fixture.targetHost.endForMaintenance(request) }
            catch { Issue.record("target end failed: \(error)"); throw error }
            #expect(status.pty == .ended)
            #expect(status.cleanup == .confirmed)
            let revision = try await fixture.directory.snapshot().revision
            try await fixture.directory.activate(
                fixture.sourceKey,
                order: HostDistributionOrder(channel: "production", major: 0, minor: 2,
                                             patch: 0, build: 1),
                expectedRevision: revision, explicit: true)

            var script = MaintenanceScript(unreachable: [fixture.targetKey])
            script.observationFailures[fixture.targetKey] = .notRunning
            let probe = MaintenanceProbe()
            let controller = fixture.controller(script, probe: probe)
            do { try server.start() }
            catch { Issue.record("server start failed: \(error)"); throw error }
            let remote = RemoteTerminalHost(
                paths: fixture.sourcePaths,
                connectionReconciliation: {
                    try await BackgroundHostService.reconcileConnection(
                        using: controller, owner: fixture.sourceRuntime.hostID)
                })

            let sessions = await remote.sessions()
            #expect(sessions.contains { $0.id == sourceTerminal.id })
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.isEmpty)
            #expect(report.ownerIssues[fixture.targetRuntime.hostID] == .unavailable)
            let attachment: TerminalAttachment
            do { attachment = try await remote.attach(sourceTerminal.id) }
            catch { Issue.record("attach failed: \(error)"); throw error }
            #expect(attachment.controlling)
            do { try await fixture.sourceHost.sendInput([0x56, 0x0a],
                                                        to: sourceTerminal.id) }
            catch { Issue.record("input failed: \(error)"); throw error }

            do { try await BackgroundHostService.ensureRunning(using: controller) }
            catch { Issue.record("selected start failed: \(error)"); throw error }
            #expect(await probe.selectedStartCount() == 1)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)

            await remote.disconnect()
            _ = await server.stopAndJoinForTesting()
            try await fixture.sourceHost.terminateForQuit([sourceTerminal.id])
        } catch {
            _ = await server.stopAndJoinForTesting()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func globalStorageFailureStillBlocksHealthyConnectionAndSelectedStart() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let server = HostRPCServer(host: fixture.sourceHost, paths: fixture.sourcePaths)
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview(target: fixture.sourceKey)
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            await fixture.directory.setMaintenanceFaultForTesting { point in
                if point == .revocationBeforeCommit { throw ConnectionFixtureError.expected }
            }
            do { try server.start() }
            catch { Issue.record("server start failed: \(error)"); throw error }
            let remote = RemoteTerminalHost(
                paths: fixture.sourcePaths,
                connectionReconciliation: {
                    try await BackgroundHostService.reconcileConnection(
                        using: controller, owner: fixture.sourceRuntime.hostID)
                })

            await #expect(throws: (any Error).self) {
                _ = try await remote.create(TerminalLaunchSpec(
                    executable: "/bin/sleep", arguments: ["20"],
                    workingDirectory: "/tmp", title: "must not start", harness: .shell))
            }
            await #expect(throws: (any Error).self) {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.contains(.storageUnavailable))
            #expect(await probe.selectedStartCount() == 0)
            #expect(await probe.endRequests().isEmpty)

            await fixture.directory.setMaintenanceFaultForTesting(nil)
            await remote.disconnect()
            _ = await server.stopAndJoinForTesting()
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            _ = await server.stopAndJoinForTesting()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func typedObservationFailuresBlockRetirementAndSelection() async throws {
        try await assertObservationFailureBlocks(
            .typed(.storageUnavailable), expected: .storageUnavailable)
        try await assertObservationFailureBlocks(
            .wrapped(.incompatibleSchema), expected: .incompatibleSchema)
        try await assertObservationFailureBlocks(
            .notRunning, expected: .unavailable)
        try await assertObservationFailureBlocks(
            .genericStartFailure, expected: .unavailable)
        try await assertObservationFailureBlocks(
            .unclassified, expected: .unavailable)
    }

    @Test func mismatchedObservationIdentityBlocksRetirementAndSelection() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await saveReceipt(fixture, for: fixture.formerKey)
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: terminal.id,
                                              driverID: driverID)
            _ = try await fixture.directory.admitMaintenance(
                request,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: UUID())
            let probe = MaintenanceProbe()
            var script = MaintenanceScript(
                unreachable: [fixture.targetKey],
                serviceStatus: .enabled, unregisterResult: .notRegistered,
                mapping: .unmapped, proofValid: true)
            script.mismatchedObservationIdentity = [fixture.sourceKey]
            let controller = fixture.controller(script, probe: probe)

            await #expect(throws: (any Error).self) {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.isEmpty)
            #expect(report.ownerIssues[fixture.sourceRuntime.hostID] == .wrongOwner)
            #expect(await probe.retirementCallCount() == 0)
            #expect(await probe.selectedStartCount() == 0)
            #expect(await probe.unregisterCount() == 0)
            #expect(await probe.removeCount() == 0)
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A runtime row missing from a successful directory read is positively
    /// proven owner absence. It must not call that owner or block reconnection,
    /// while the retained aggregate is still refreshed from directory evidence.
    @Test func absentHistoricalOwnerIsNonblockingAndNeverStarted() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: terminal.id,
                                              driverID: driverID)
            _ = try await fixture.directory.admitMaintenance(
                request,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: UUID())
            try fixture.executeDirectorySQL(
                "DELETE FROM runtimes WHERE key = '\(fixture.sourceKey.rawValue)'")
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.formerKey,
                                                        fixture.targetKey])
            let controller = fixture.controller(script, probe: probe)

            try await BackgroundHostService.ensureRunning(using: controller)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.isEmpty)
            #expect(report.update?.reviewID == review.id)
            #expect(await probe.statusAttemptCount(for: fixture.sourceKey) == 0)
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.sourceKey }.isEmpty)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().runtimes
                .contains { $0.key == fixture.sourceKey } == false)
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A later connection must observe the retained exact effect once and write
    /// the improved aggregate back to the original review even without a later
    /// review row.
    @Test func lateEvidenceWithoutLaterReviewRefreshesPersistedAggregate() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: terminal.id,
                                              driverID: driverID)
            let invocationID = UUID()
            _ = try await fixture.directory.admitMaintenance(
                request,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: invocationID)
            _ = try await fixture.directory.recordMaintenanceEvidence(
                request.identity, invocationID: invocationID,
                evidence: HostMaintenanceEvidence(pty: .ended, cleanup: .unconfirmed,
                                                  issues: []))
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.formerKey,
                                                        fixture.targetKey])
            let controller = fixture.controller(script, probe: probe)
            try await BackgroundHostService.ensureRunning(using: controller)
            let first = try #require(await controller.lastReconciliation())
            #expect(first.update?.reviewID == review.id)
            #expect(first.update?.ended.isEmpty == true)
            let before = try #require(try fixture.storedUpdateResult(for: review.id))
            #expect(before.ended.isEmpty)

            let late = try await fixture.directory.recordMaintenanceEvidence(
                request.identity, invocationID: invocationID,
                evidence: HostMaintenanceEvidence(pty: .ended, cleanup: .confirmed,
                                                  issues: []))
            #expect(late.cleanup == .confirmed)
            try await BackgroundHostService.ensureRunning(using: controller)
            let second = try #require(await controller.lastReconciliation())
            #expect(second.update?.reviewID == review.id)
            #expect(second.update?.ended == [request.identity.terminal])
            #expect(second.update?.targetActivated == false)
            let after = try #require(try fixture.storedUpdateResult(for: review.id))
            #expect(after.ended == [request.identity.terminal])
            #expect(after.targetActivated == false)
            #expect(try await fixture.directory.lastUpdateResult()?.reviewID == review.id)
            #expect(await probe.statusAttemptCount(identity: request.identity) == 2)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// Late evidence published after an earlier connection and a later review
    /// must refresh the persisted aggregate for the original review. One effect
    /// completes; another carries a sticky cleanup failure. The later review
    /// stays newest by insertion order and no target activation is invented.
    @Test func lateEvidenceAfterLaterReviewIsMonotonic() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let completedTerminal = try await fixture.createSourceTerminal()
            let stickyTerminal = try await fixture.createSourceTerminal()
            let firstReview = try await fixture.maintenanceReview(target: fixture.formerKey)
            let firstDriver = UUID()
            _ = try await fixture.directory.claimMaintenance(firstReview,
                                                             driverID: firstDriver)
            let completedRequest = try fixture.request(
                firstReview, terminalID: completedTerminal.id, driverID: firstDriver)
            let stickyRequest = try fixture.request(
                firstReview, terminalID: stickyTerminal.id, driverID: firstDriver)
            let completedInvocation = UUID()
            let stickyInvocation = UUID()
            _ = try await fixture.directory.admitMaintenance(
                completedRequest,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: completedInvocation)
            _ = try await fixture.directory.admitMaintenance(
                stickyRequest,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: stickyInvocation)
            _ = try await fixture.directory.recordMaintenanceEvidence(
                completedRequest.identity, invocationID: completedInvocation,
                evidence: HostMaintenanceEvidence(pty: .ended,
                                                  cleanup: .unconfirmed,
                                                  issues: []))
            _ = try await fixture.directory.recordMaintenanceEvidence(
                stickyRequest.identity, invocationID: stickyInvocation,
                evidence: HostMaintenanceEvidence(
                    pty: .ended, cleanup: .failed(.cleanupIncomplete),
                    issues: [.cleanupIncomplete]))

            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.formerKey,
                                                        fixture.targetKey])
            let controller = fixture.controller(script, probe: probe)
            try await BackgroundHostService.ensureRunning(using: controller)
            let first = try #require(await controller.lastReconciliation())
            #expect(first.update?.reviewID == firstReview.id)
            #expect(first.update?.ended.isEmpty == true)
            let before = try #require(try fixture.storedUpdateResult(for: firstReview.id))
            #expect(before.ended.isEmpty)

            // A later review exists before the original effects publish their
            // late evidence, so processing order cannot choose the report.
            let laterReview = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(laterReview,
                                                             driverID: UUID())
            let completedLate = try await fixture.directory.recordMaintenanceEvidence(
                completedRequest.identity, invocationID: completedInvocation,
                evidence: HostMaintenanceEvidence(pty: .ended,
                                                  cleanup: .confirmed,
                                                  issues: []))
            let stickyLate = try await fixture.directory.recordMaintenanceEvidence(
                stickyRequest.identity, invocationID: stickyInvocation,
                evidence: HostMaintenanceEvidence(pty: .ended,
                                                  cleanup: .confirmed,
                                                  issues: []))
            #expect(completedLate.cleanup == .confirmed)
            #expect(stickyLate.cleanup == .failed(.cleanupIncomplete))
            #expect(stickyLate.evidenceRevision > 1)

            try await BackgroundHostService.ensureRunning(using: controller)
            let second = try #require(await controller.lastReconciliation())
            #expect(second.update?.reviewID == laterReview.id)
            #expect(second.update?.targetActivated == false)
            #expect(try await fixture.directory.selectedMaintenanceTarget()
                == laterReview.target)
            #expect(try await fixture.directory.lastUpdateResult()?.reviewID
                == laterReview.id)
            let after = try #require(try fixture.storedUpdateResult(for: firstReview.id))
            #expect(after.ended == [completedRequest.identity.terminal])
            #expect(!after.ended.contains(stickyRequest.identity.terminal))
            #expect(after.unresolved.contains {
                $0.terminal == stickyRequest.identity.terminal
                    && $0.issue == .cleanupIncomplete
            })
            #expect(!after.targetActivated)
            #expect(await probe.statusAttemptCount(
                identity: completedRequest.identity) == 2)
            #expect(await probe.statusAttemptCount(
                identity: stickyRequest.identity) == 2)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .ready)
            try await fixture.sourceHost.terminateForQuit(
                [completedTerminal.id, stickyTerminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    /// A specific owner observation issue must survive a later projection or
    /// persistence failure in the same recovery pass. The later failure still
    /// blocks retirement and selection.
    @Test func laterRecoveryFailurePreservesEarlierObservationIssue() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: terminal.id,
                                              driverID: driverID)
            _ = try await fixture.directory.admitMaintenance(
                request,
                executor: HostReference(hostID: fixture.sourceRuntime.hostID,
                                        generation: fixture.sourceGeneration),
                invocationID: UUID())
            let probe = MaintenanceProbe()
            var script = MaintenanceScript(unreachable: [fixture.targetKey])
            script.mismatchedObservationIdentity = [fixture.sourceKey]
            let controller = fixture.controller(script, probe: probe)
            await fixture.directory.setMaintenanceFaultForTesting { point in
                if point == .recordResultBeforeCommit {
                    throw ConnectionFixtureError.expected
                }
            }

            let running = fixture.call {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            let result = await running.result
            #expect(throws: (any Error).self) { try result.get() }
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            let report = try #require(await controller.lastReconciliation())
            #expect(report.ownerIssues[fixture.sourceRuntime.hostID] == .wrongOwner)
            #expect(report.issues.contains(.storageUnavailable))
            #expect(await probe.statusAttemptCount(identity: request.identity) == 1)
            #expect(await probe.retirementCallCount() == 0)
            #expect(await probe.selectedStartCount() == 0)
            #expect(await probe.unregisterCount() == 0)
            #expect(await probe.removeCount() == 0)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func recoveryStorageFailureDoesNotClaimGateReleased() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let sourceTerminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            // The gate table remains readable while the review/evidence read
            // fails, so the test can distinguish a released gate from a failed
            // storage read.
            try fixture.executeDirectorySQL("DROP TABLE update_reviews")
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)

            await #expect(throws: (any Error).self) {
                try await BackgroundHostService.ensureRunning(using: controller)
            }
            let report = try #require(await controller.lastReconciliation())
            #expect(report.issues.contains(.storageUnavailable))
            #expect(report.retirements.isEmpty)
            #expect(await probe.retirementCallCount() == 0)
            #expect(await probe.selectedStartCount() == 0)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == review.id)
            try await fixture.sourceHost.terminateForQuit([sourceTerminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func managedRemoteEnsureReconcilesOwnerBeforeServiceStart() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            try await fixture.activateTarget()
            let targetTerminal = try await fixture.createTargetTerminal()
            let review = try await fixture.maintenanceReview(target: fixture.targetKey)
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: targetTerminal.id,
                                              driverID: driverID)
            _ = try await fixture.targetHost.endForMaintenance(request)
            var script = MaintenanceScript()
            script.observationFailures[fixture.targetKey] = .notRunning
            let probe = MaintenanceProbe()
            let controller = fixture.controller(script, probe: probe)
            let observation = ManagedEnsureObservation()

            try await BackgroundHostService.ensureManagedRuntime(
                fixture.sourceRuntime, using: controller
            ) {
                observation.recordReconciled(
                    await controller.lastReconciliation() != nil)
                await probe.recordEnsureCall()
            }

            #expect(observation.reconciliationWasVisible)
            #expect(await probe.ensureCallCount() == 1)
            #expect(await probe.selectedStartCount() == 0)
            let report = await controller.lastReconciliation()
            #expect(report?.ownerIssues[fixture.targetRuntime.hostID] == .unavailable)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func managedRemoteEnsureRefusesGlobalBlockBeforeServiceStart() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let review = try await fixture.maintenanceReview(target: fixture.sourceKey)
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            await fixture.directory.setMaintenanceFaultForTesting { point in
                if point == .revocationBeforeCommit {
                    throw ConnectionFixtureError.expected
                }
            }
            let observation = ManagedEnsureObservation()

            await #expect(throws: (any Error).self) {
                try await BackgroundHostService.ensureManagedRuntime(
                    fixture.sourceRuntime, using: controller
                ) {
                    observation.recordServiceStart()
                    await probe.recordEnsureCall()
                }
            }

            await fixture.directory.setMaintenanceFaultForTesting(nil)
            #expect(!observation.serviceDidStart)
            #expect(await probe.ensureCallCount() == 0)
            #expect(await probe.selectedStartCount() == 0)
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.directory.setMaintenanceFaultForTesting(nil)
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }
}
#endif
