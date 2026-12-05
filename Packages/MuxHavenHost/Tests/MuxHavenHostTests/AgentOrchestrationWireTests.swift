#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(1)))
struct AgentOrchestrationWireTests {
    private static let hostID = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
    private static let generationID = UUID(uuidString: "88888888-8888-4888-8888-888888888888")!
    private static let observed = Date(timeIntervalSinceReferenceDate: 1_234.5)

    @Test func legacyHelloKeepsWorkingAndRefusesEveryAgentFrame() throws {
        let data = Data("""
            {"version":1,"hostID":"77777777-7777-4777-8777-777777777777","generation":"88888888-8888-4888-8888-888888888888"}
            """.utf8)
        let legacy = try JSONDecoder().decode(HostHello.self, from: data)
        #expect(legacy.agentOrchestrationRevision == nil)
        #expect(!legacy.supportsAgentOrchestration)
        #expect(throws: AgentOrchestrationError.unsupported) {
            try legacy.validateAgentOrchestration(.createAgentMain(
                AgentMainLaunchRequest(workingDirectory: "/tmp/synthetic"), 1))
        }
        #expect(throws: AgentOrchestrationError.unsupported) {
            try legacy.validateAgentOrchestration(.agentCommand(.list, "credential", 1))
        }
        #expect(throws: AgentOrchestrationError.unsupported) {
            try legacy.validateAgentOrchestration(.agentUI(.snapshot, 1))
        }
        // Ordinary frames and other revisions are untouched by the new gate.
        try legacy.validateAgentOrchestration(.list)
        try legacy.validateAgentOrchestration(.input(TerminalSessionID(), UUID(), Data()))
        try legacy.validateDiscovery(.create(
            TerminalLaunchSpec(executable: "/bin/zsh", workingDirectory: "/tmp",
                               title: "fixture", harness: .shell)))
    }

    @Test func onlyExactRevisionOneAdvertisesOrchestration() {
        for (revision, expected) in [(nil, false), (0, false), (1, true), (2, false)] as [(Int?, Bool)] {
            let hello = HostHello(version: HostHello.version, hostID: Self.hostID,
                                  generation: Self.generationID,
                                  agentOrchestrationRevision: revision)
            #expect(hello.supportsAgentOrchestration == expected)
            let info = HostRuntimeInfo(buildIdentity: nil,
                                       agentOrchestrationRevision: revision)
            #expect(info.supportsAgentOrchestration == expected)
        }
        let decoded = try? JSONDecoder().decode(
            HostHello.self,
            from: JSONEncoder().encode(HostHello(
                version: HostHello.version, hostID: Self.hostID,
                generation: Self.generationID, agentOrchestrationRevision: 1)))
        #expect(decoded?.supportsAgentOrchestration == true)
        let legacyInfo = try? JSONDecoder().decode(
            HostRuntimeInfo.self, from: JSONEncoder().encode(HostRuntimeInfo(buildIdentity: nil)))
        #expect(legacyInfo?.agentOrchestrationRevision == nil)
        #expect(legacyInfo?.supportsAgentOrchestration == false)
    }

    @Test func agentRequestAndResponseShapesRoundTrip() throws {
        let parent = SessionRecordID(UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
        let child = SessionRecordID(UUID(uuidString: "22222222-2222-4222-8222-222222222222")!)
        let terminal = TerminalSessionID(UUID(uuidString: "33333333-3333-4333-8333-333333333333")!)
        let childStatus = AgentChildStatus(
            parentID: parent, childID: child, terminalID: terminal, title: "Child",
            activity: .working, isActive: true,
            recentMessages: ["bounded"], pendingRequestDescriptions: ["allow read"],
            changedFiles: ["Sources/A.swift"])
        let notice = AgentNotice(parentID: parent, childID: child, kind: .approvalRequired,
                                 message: "Approve?", requestID: "req-1", createdAt: Self.observed)
        let event = AgentOrchestrationEvent(
            id: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!,
            claimID: UUID(uuidString: "55555555-5555-4555-8555-555555555555")!,
            childID: child, kind: .permission, observedAt: Self.observed,
            detail: "read", requestID: "req-1",
            result: AgentTurnResult(status: .completed, session: HarnessSessionID("ses-1"),
                                    outcome: "done", finishedAt: Self.observed, duration: .seconds(1)))

        let operations: [HostRequest.Operation] = [
            .createAgentMain(AgentMainLaunchRequest(workingDirectory: "/tmp/synthetic", firstPrompt: "fix"), 1),
            .agentCommand(.spawn(directory: "/tmp/child", task: "fix"), "credential", 1),
            .agentCommand(.answer(child: child, requestID: "req-1",
                                  values: ["choice": .choices(["a"]), "ok": .bool(true)]), "credential", 1),
            .agentCommand(.wait(timeoutMilliseconds: 2_500), "credential", 1),
            .agentUI(.returnControl(child: child), 1),
        ]
        for operation in operations {
            let request = HostRequest(id: UUID(), generation: Self.generationID,
                                      issuedAt: Self.observed, operation: operation)
            let decoded = try JSONDecoder().decode(
                HostRequest.self, from: JSONEncoder().encode(request))
            #expect(decoded.operation == operation)
            #expect(decoded.id == request.id)
            #expect(decoded.generation == request.generation)
        }

        let bodies: [HostResponse.Body] = [
            .agentCommand(.spawned(child)),
            .agentCommand(.accepted),
            .agentCommand(.children([childStatus])),
            .agentCommand(.status(childStatus)),
            .agentCommand(.event(event)),
            .agentCommand(.timedOut),
            .agentFamily(AgentFamilySnapshot(mainIDs: [parent], children: [childStatus], notices: [notice])),
            .agentFailure(.approvalRequired),
        ]
        for body in bodies {
            let response = HostResponse(id: UUID(), generation: Self.generationID, body: body)
            let decoded = try JSONDecoder().decode(
                HostResponse.self, from: JSONEncoder().encode(response))
            #expect(decoded.generation == response.generation)
            #expect(Self.kind(of: decoded.body) == Self.kind(of: body))
        }
    }

    @Test func legacyHostReceivesNoAgentFrameAndStillServesCatalogue() async throws {
        let fixture = try AgentWireFixtureHost(supportsAgent: false)
        defer { fixture.stop() }
        let client = RemoteTerminalHost(paths: fixture.paths,
                                        ensureService: { throw TerminalHostError.notRunning })
        #expect(await client.sessions().isEmpty)
        await #expect(throws: AgentOrchestrationError.unsupported) {
            _ = try await client.createAgentMain(
                AgentMainLaunchRequest(workingDirectory: "/tmp/synthetic"), operationID: UUID())
        }
        await #expect(throws: AgentOrchestrationError.unsupported) {
            _ = try await client.agentCommand(.list, credential: "opaque", operationID: UUID())
        }
        await #expect(throws: AgentOrchestrationError.unsupported) {
            _ = try await client.agentUI(.snapshot)
        }
        try await Task.sleep(for: .milliseconds(100))
        let operations = fixture.recordedOperations
        #expect(operations.contains { if case .hello = $0 { true } else { false } })
        #expect(operations.contains { if case .list = $0 { true } else { false } })
        #expect(!operations.contains(where: Self.isAgentOperation))
        await client.disconnect()
    }

    @Test func supportingHostReceivesAgentFramesAndKeepsTypedFailure() async throws {
        let fixture = try AgentWireFixtureHost(supportsAgent: true)
        defer { fixture.stop() }
        let client = RemoteTerminalHost(paths: fixture.paths,
                                        ensureService: { throw TerminalHostError.notRunning })
        await #expect(throws: AgentOrchestrationError.invalidCredential) {
            _ = try await client.agentCommand(.list, credential: "opaque", operationID: UUID())
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.recordedOperations.contains(where: Self.isAgentOperation))
        await client.disconnect()
    }

    @Test func unconfiguredHostAdvertisesNothingAndServerRefusesAgentFrames() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-agent-wire-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try PersistentTerminalHost(
            local: LocalTerminalHost(configuration: HostConfiguration(
                runtimeBase: URL(fileURLWithPath: "/private/tmp"))),
            store: SessionStore(directory: directory))
        let paths = try HostServicePaths(namespace: "test." + UUID().uuidString,
                                         base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        try server.start()
        defer { server.stop() }
        let channel = try HostRPCChannel(paths: paths)
        defer { channel.close() }
        let helloResponse = try await channel.request(
            HostRequest(operation: .hello(HostHello.version)))
        guard case .hello(let hello) = helloResponse.body else {
            Issue.record("The Host did not complete the handshake")
            await host.shutdown()
            return
        }
        #expect(hello.agentOrchestrationRevision == nil)
        #expect(!hello.supportsAgentOrchestration)
        // The server gate must reject even a caller that bypasses the client's
        // preflight; it must stay typed rather than becoming a terminal failure.
        for operation: HostRequest.Operation in [
            .agentCommand(.list, "opaque", 1),
            .agentUI(.snapshot, 1),
            .createAgentMain(AgentMainLaunchRequest(workingDirectory: "/tmp/synthetic"), 1),
        ] {
            let response = try await channel.request(
                HostRequest(generation: hello.generation, operation: operation))
            guard case .agentFailure(.unsupported) = response.body else {
                Issue.record("An unconfigured Host accepted an agent frame")
                continue
            }
        }
        #expect(await host.sessions().isEmpty)
        await host.shutdown()
    }

    private static func isAgentOperation(_ operation: HostRequest.Operation) -> Bool {
        switch operation {
        case .createAgentMain, .agentCommand, .agentUI: true
        default: false
        }
    }

    private static func kind(of body: HostResponse.Body) -> String {
        switch body {
        case .agentCommand(.spawned): "spawned"
        case .agentCommand(.accepted): "accepted"
        case .agentCommand(.children): "children"
        case .agentCommand(.status): "status"
        case .agentCommand(.event): "event"
        case .agentCommand(.timedOut): "timedOut"
        case .agentFamily: "family"
        case .agentFailure: "failure"
        default: "unexpected"
        }
    }
}

private enum AgentWireFixtureError: Error {
    case socket
}

/// A minimal old-or-current Host endpoint. It answers the handshake and the
/// ordinary catalogue list, records every frame, and never answers an agent
/// command when the advertised revision is absent.
private final class AgentWireFixtureHost: @unchecked Sendable {
    let paths: HostServicePaths
    let hostID = UUID()
    let generation = UUID()
    private let listener: Int32
    private let supportsAgent: Bool
    private let lock = NSLock()
    private var requests: [HostRequest] = []
    private var connection: HostSocketConnection?
    private var stopped = false

    var recordedOperations: [HostRequest.Operation] {
        lock.withLock { requests.map(\.operation) }
    }

    init(supportsAgent: Bool) throws {
        self.supportsAgent = supportsAgent
        paths = try HostServicePaths(
            namespace: "agent.wire." + UUID().uuidString,
            base: URL(fileURLWithPath: "/private/tmp"))
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw AgentWireFixtureError.socket }
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 4) == 0 else {
            Darwin.close(listener)
            throw AgentWireFixtureError.socket
        }
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    deinit { stop() }

    func stop() {
        let socket = lock.withLock { () -> HostSocketConnection? in
            guard !stopped else { return nil }
            stopped = true
            let current = connection
            connection = nil
            return current
        }
        _ = shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        socket?.close()
        try? FileManager.default.removeItem(at: paths.directory)
    }

    private func acceptLoop() {
        let descriptor = accept(listener, nil, nil)
        guard descriptor >= 0 else { return }
        let socket = HostSocketConnection(descriptor: descriptor, maxReceived: 1_048_576)
        lock.withLock { connection = socket }
        socket.start(onFrame: { [weak self, weak socket] data in
            guard let self, let socket,
                  let request = try? JSONDecoder().decode(HostRequest.self, from: data) else {
                socket?.close()
                return
            }
            self.lock.withLock { self.requests.append(request) }
            self.respond(to: request, on: socket)
        }, onClose: {})
    }

    private func respond(to request: HostRequest, on socket: HostSocketConnection) {
        let body: HostResponse.Body?
        switch request.operation {
        case .hello:
            body = .hello(HostHello(
                version: HostHello.version, hostID: hostID, generation: generation,
                agentOrchestrationRevision: supportsAgent ? 1 : nil))
        case .list:
            body = .sessions([], false)
        case .agentCommand:
            body = supportsAgent ? .agentFailure(.invalidCredential) : nil
        default:
            body = nil
        }
        guard let body else { return }
        try? socket.send(HostResponse(id: request.id, generation: generation, body: body))
    }
}
#endif
