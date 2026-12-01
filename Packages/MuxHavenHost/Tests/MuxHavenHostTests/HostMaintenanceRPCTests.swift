#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

private func maintenanceRPCIssue(_ error: any Error) -> HostLifecycleIssue? {
    if let issue = error as? HostLifecycleIssue { return issue }
    guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
    return HostLifecycleIssue(rawValue: raw)
}

private func maintenanceRPCThrows(_ issue: HostLifecycleIssue,
                                  _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch {
        return maintenanceRPCIssue(error) == issue
    }
}

private func maintenanceRPCPublication(
    _ runtime: HostRuntimeRecord
) throws -> HostMaintenancePublicationIdentity {
    try HostMaintenancePublicationIdentity(
        build: runtime.key, namespace: runtime.namespace,
        bundleRelativePath: runtime.bundleRelativePath,
        entries: [
            try .init(path: "", device: 1, inode: 2, linkCount: 1,
                      mode: 0o40700, size: 0, modifiedSeconds: 1,
                      modifiedNanoseconds: 0),
        ])
}

private final class MaintenanceRPCFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.lock(); fired = true; lock.unlock()
    }

    var isFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }
}

private func waitForMaintenanceRPCFlag(_ flag: MaintenanceRPCFlag,
                                       timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if flag.isFired { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return flag.isFired
}

private enum MaintenanceRPCFixtureError: Error {
    case timedOut
    case inconclusiveOwnedChildJoin
}

/// Fixture-owned barrier. The production path records that it reached the seam;
/// teardown can always release it from the success, failure or cancellation path.
private final class MaintenanceRPCGate: @unchecked Sendable {
    let reached = MaintenanceRPCFlag()
    private let lock = NSLock()
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        reached.fire()
        await withCheckedContinuation { continuation in
            addWaiter(continuation)
        }
    }

    private func addWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if released {
            lock.unlock()
            continuation.resume()
            return
        }
        waiters.append(continuation)
        lock.unlock()
    }

    func release() {
        lock.lock()
        let alreadyReleased = released
        released = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        guard !alreadyReleased else { return }
        for continuation in pending { continuation.resume() }
    }
}

/// Counts submissions at the actual external termination boundary. Caller entry,
/// task creation and catalogue rows are never treated as effect evidence.
private final class MaintenanceRPCTerminationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var cleanups = 0
    private var ptys = 0

    func ownedCleanupSubmitted() {
        lock.lock(); cleanups += 1; lock.unlock()
    }

    func ptySubmitted() {
        lock.lock(); ptys += 1; lock.unlock()
    }

    var cleanupSubmissions: Int {
        lock.lock(); defer { lock.unlock() }
        return cleanups
    }

    var ptyEndSubmissions: Int {
        lock.lock(); defer { lock.unlock() }
        return ptys
    }
}

private struct RawWireKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ value: String) { stringValue = value }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// Encodes controlled JSON without a production raw-send hook. It exists only
/// to exercise malformed hello values that a valid `HostHello` cannot express.
private indirect enum RawWireJSON: Encodable {
    case object([String: RawWireJSON])
    case string(String)
    case integer(Int)
    case number(Double)
    case null

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .object(let values):
            var container = encoder.container(keyedBy: RawWireKey.self)
            for (key, value) in values {
                try container.encode(value, forKey: RawWireKey(key))
            }
        case .string(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .integer(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .number(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        }
    }
}

private enum SyntheticMaintenanceCapability: Sendable {
    case absent
    case null
    case integer(Int)
    case malformedString
    case malformedFraction
}

/// Test-only external Host boundary with a controlled hello and operation log.
/// It starts no real service and owns one accept worker that `stop` joins.
private final class SyntheticMaintenanceCapabilityServer: @unchecked Sendable {
    let paths: HostServicePaths
    private let lifecycleRevision: Int?
    private let transferRevision: Int?
    private let maintenance: SyntheticMaintenanceCapability
    private let generation = UUID()
    private let hostID = UUID()
    private let realAttachment = UUID()
    private let lock = NSLock()
    private let workerGroup = DispatchGroup()
    private var listener: Int32 = -1
    private var wakeRead: Int32 = -1
    private var wakeWrite: Int32 = -1
    private var connections: [HostSocketConnection] = []
    private var acceptedConnections = 0
    private var stopped = false
    private var cleaned = false
    private var workerFinished = false
    private var recorded: [String] = []
    private var helloVersion: Int?

    var operations: [String] { lock.withLock { recorded } }
    var observedHelloVersion: Int? { lock.withLock { helloVersion } }
    var acceptedConnectionCount: Int { lock.withLock { acceptedConnections } }
    var maintenanceOperations: [String] {
        operations.filter { $0 == "endForMaintenance" || $0 == "maintenanceStatus" }
    }

    init(paths: HostServicePaths, lifecycleRevision: Int?, transferRevision: Int?,
         maintenance: SyntheticMaintenanceCapability) throws {
        self.paths = paths
        self.lifecycleRevision = lifecycleRevision
        self.transferRevision = transferRevision
        self.maintenance = maintenance
        let listenerDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenerDescriptor >= 0 else { throw POSIXError(.EIO) }
        _ = fcntl(listenerDescriptor, F_SETFD, FD_CLOEXEC)
        var address = try hostSocketAddress(paths.socket)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenerDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, chmod(paths.socket.path, 0o600) == 0,
              listen(listenerDescriptor, 1) == 0 else {
            Darwin.close(listenerDescriptor)
            throw POSIXError(.EIO)
        }
        var wake = [Int32](repeating: -1, count: 2)
        guard pipe(&wake) == 0 else {
            Darwin.close(listenerDescriptor)
            throw POSIXError(.EIO)
        }
        for descriptor in [listenerDescriptor] + wake {
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
                Darwin.close(listenerDescriptor)
                Darwin.close(wake[0]); Darwin.close(wake[1])
                throw POSIXError(.EIO)
            }
        }
        let wakeReadDescriptor = wake[0]
        let wakeWriteDescriptor = wake[1]
        listener = listenerDescriptor
        wakeRead = wakeReadDescriptor
        wakeWrite = wakeWriteDescriptor
        workerGroup.enter()
        Thread.detachNewThread { [self] in
            defer {
                lock.withLock {
                    // The accept worker alone closes these descriptors. stop()
                    // only writes the wake byte while holding the same lock.
                    Darwin.close(listenerDescriptor)
                    Darwin.close(wakeReadDescriptor)
                    Darwin.close(wakeWriteDescriptor)
                    if listener == listenerDescriptor { listener = -1 }
                    if wakeRead == wakeReadDescriptor { wakeRead = -1 }
                    if wakeWrite == wakeWriteDescriptor { wakeWrite = -1 }
                    workerFinished = true
                }
                workerGroup.leave()
            }
            while true {
                var events = [
                    pollfd(fd: listenerDescriptor, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wakeReadDescriptor, events: Int16(POLLIN), revents: 0),
                ]
                let ready = poll(&events, 2, -1)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if events[1].revents != 0 { break }
                guard lock.withLock({ !stopped }) else { break }
                let descriptor = accept(listenerDescriptor, nil, nil)
                if descriptor < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    break
                }
                // Darwin accepts inherit the listener's status flags.
                let flags = fcntl(descriptor, F_GETFL)
                guard flags >= 0, fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
                    Darwin.close(descriptor)
                    continue
                }
                let peer = HostSocketConnection(descriptor: descriptor, maxReceived: 1_048_576)
                lock.withLock {
                    connections.append(peer)
                    acceptedConnections += 1
                }
                peer.start(onFrame: { [weak self, weak peer] bytes in
                    guard let self, let peer else { return }
                    do {
                        let request = try JSONDecoder().decode(HostRequest.self, from: bytes)
                        let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                        let operation = object?["operation"] as? [String: Any]
                        let tag = operation?.keys.first ?? "unknown"
                        lock.withLock {
                            recorded.append(tag)
                            if case .hello(let version) = request.operation {
                                helloVersion = version
                            }
                        }
                        switch request.operation {
                        case .hello:
                            try peer.send(helloResponse(id: request.id))
                        case .attach:
                            try peer.send(HostResponse(id: request.id, generation: generation,
                                                       body: .attachment(realAttachment, true)))
                            try peer.send(HostResponse(id: request.id, generation: generation,
                                                       sequence: 0,
                                                       body: .update(.bytes(Data([27, 99])))))
                        default:
                            try peer.send(HostResponse(id: request.id, generation: generation,
                                                       body: .ok))
                        }
                    } catch {
                        peer.close()
                    }
                }, onClose: {})
            }
        }
    }

    private func helloResponse(id: UUID) -> RawWireJSON {
        var hello: [String: RawWireJSON] = [
            "version": .integer(HostHello.version),
            "hostID": .string(hostID.uuidString),
            "generation": .string(generation.uuidString),
        ]
        if let lifecycleRevision { hello["hostLifecycleRevision"] = .integer(lifecycleRevision) }
        if let transferRevision { hello["recordTransferRevision"] = .integer(transferRevision) }
        switch maintenance {
        case .absent:
            break
        case .null:
            hello["maintenanceRevision"] = .null
        case .integer(let value):
            hello["maintenanceRevision"] = .integer(value)
        case .malformedString:
            hello["maintenanceRevision"] = .string("1")
        case .malformedFraction:
            hello["maintenanceRevision"] = .number(1.5)
        }
        return .object([
            "id": .string(id.uuidString),
            "generation": .string(generation.uuidString),
            "body": .object(["hello": .object(["_0": .object(hello)])]),
        ])
    }

    private func signalStop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            var byte: UInt8 = 1
            if wakeWrite >= 0 { _ = Darwin.write(wakeWrite, &byte, 1) }
        }
    }

    private func finishCleanup() {
        let peers = lock.withLock { () -> [HostSocketConnection] in
            guard !cleaned else { return [] }
            cleaned = true
            let values = connections
            connections.removeAll()
            return values
        }
        for peer in peers { peer.close() }
        try? FileManager.default.removeItem(at: paths.directory)
    }

    /// Bounded test teardown. The accept worker owns descriptor closure; a wake
    /// byte releases poll even when no client ever connected.
    func stopAndJoinForTesting(timeout: Duration = .seconds(3)) async -> Bool {
        signalStop()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if lock.withLock({ workerFinished }) {
                finishCleanup()
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard lock.withLock({ workerFinished }) else { return false }
        finishCleanup()
        return true
    }

    func stop() {
        signalStop()
        workerGroup.wait()
        finishCleanup()
    }

    deinit { stop() }
}

/// Real managed owner/directory fixture for negotiated maintenance RPC tests.
private final class MaintenanceRPCFixture: @unchecked Sendable {
    /// Failure-only retention that keeps the real owners, RPC workers and every
    /// affected path alive when an owned join is inconclusive.
    private final class PartialOwner: @unchecked Sendable {
        let local: LocalTerminalHost?
        let host: PersistentTerminalHost?
        let directoryRoot: HostDirectoryFixture
        let runtimeRoot: URL
        let base: URL

        init(local: LocalTerminalHost?, host: PersistentTerminalHost?,
             directoryRoot: HostDirectoryFixture, runtimeRoot: URL, base: URL) {
            self.local = local
            self.host = host
            self.directoryRoot = directoryRoot
            self.runtimeRoot = runtimeRoot
            self.base = base
        }
    }

    private final class Retention: @unchecked Sendable {
        private let lock = NSLock()
        private var fixtures: [MaintenanceRPCFixture] = []
        private var partialOwners: [PartialOwner] = []

        func retain(_ fixture: MaintenanceRPCFixture) {
            lock.lock(); fixtures.append(fixture); lock.unlock()
        }

        func retain(_ partial: PartialOwner) {
            lock.lock(); partialOwners.append(partial); lock.unlock()
        }
    }
    private static let failedRetention = Retention()

    let base: URL
    let runtimeRoot: URL
    let directoryRoot: HostDirectoryFixture
    let directory: HostDirectoryStore
    let sourceBuild: HostBuildKey
    let targetBuild: HostBuildKey
    let sourceRuntime: HostRuntimeRecord
    let targetRuntime: HostRuntimeRecord
    let store: SessionStore
    let generation: UUID
    let targetGeneration: UUID
    let policy: ManagedHostPolicy
    let local: LocalTerminalHost
    let host: PersistentTerminalHost
    let paths: HostServicePaths

    private var servers: [HostRPCServer] = []
    private var clients: [RemoteTerminalHost] = []
    private var owners: [(local: LocalTerminalHost, host: PersistentTerminalHost)] = []
    private var serviceDirectories: [URL] = []
    private var gates: [MaintenanceRPCGate] = []
    private var services: [OpenCodeServiceFixture] = []
    private var originalStopped = false
    private var retainPaths = false
    private var finished = false

    private init(base: URL, runtimeRoot: URL, directoryRoot: HostDirectoryFixture,
                 directory: HostDirectoryStore, sourceBuild: HostBuildKey,
                 targetBuild: HostBuildKey, sourceRuntime: HostRuntimeRecord,
                 targetRuntime: HostRuntimeRecord, store: SessionStore,
                 generation: UUID, targetGeneration: UUID, policy: ManagedHostPolicy,
                 local: LocalTerminalHost, host: PersistentTerminalHost,
                 paths: HostServicePaths) {
        self.base = base
        self.runtimeRoot = runtimeRoot
        self.directoryRoot = directoryRoot
        self.directory = directory
        self.sourceBuild = sourceBuild
        self.targetBuild = targetBuild
        self.sourceRuntime = sourceRuntime
        self.targetRuntime = targetRuntime
        self.store = store
        self.generation = generation
        self.targetGeneration = targetGeneration
        self.policy = policy
        self.local = local
        self.host = host
        self.paths = paths
        owners = [(local: local, host: host)]
        serviceDirectories = [paths.directory]
    }

    var sourceReference: HostReference {
        HostReference(hostID: sourceRuntime.hostID, generation: generation)
    }

    var targetReference: HostReference {
        HostReference(hostID: targetRuntime.hostID, generation: targetGeneration)
    }

    static func make() async throws -> MaintenanceRPCFixture {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-maint-rpc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let runtimeRoot = URL(fileURLWithPath: "/private/tmp/mh-mrpc-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let directoryRoot = try HostDirectoryFixture()
        var startedLocal: LocalTerminalHost?
        var startedHost: PersistentTerminalHost?
        do {
            let sourceBuild = try directoryRoot.key()
            let targetBuild = try directoryRoot.key()
            let catalogue = try HostServicePaths.managedCatalogueDirectory(
                namespace: HostDeploymentNamespace.production, build: sourceBuild, base: base)
            let store = try SessionStore(directory: catalogue, managed: true,
                                         namespace: HostDeploymentNamespace.production)
            let sourceRuntime = directoryRoot.runtime(key: sourceBuild, hostID: store.hostID)
            let targetRuntime = directoryRoot.runtime(key: targetBuild, hostID: UUID())
            let directory = try directoryRoot.store()
            try await directory.register(sourceRuntime)
            try await directory.register(targetRuntime)
            try await directory.activate(sourceBuild, order: directoryRoot.order(),
                                          expectedRevision: 0, explicit: true)
            let generation = UUID()
            let targetGeneration = UUID()
            let policy = ManagedHostPolicy(
                directory: directory, build: sourceBuild,
                reference: HostReference(hostID: store.hostID, generation: generation),
                catalogueBase: base)
            try await policy.publishExecutingGeneration()
            try await directory.publishExecutingGeneration(
                HostReference(hostID: targetRuntime.hostID, generation: targetGeneration),
                build: targetBuild)
            let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: runtimeRoot))
            startedLocal = local
            let host = try PersistentTerminalHost(
                local: local, store: store, generation: generation,
                policy: policy, recoveryValidator: { _, _ in })
            startedHost = host
            let paths = try HostServicePaths(
                namespace: "test.maintenance.rpc." + UUID().uuidString,
                base: URL(fileURLWithPath: "/private/tmp"))
            return MaintenanceRPCFixture(
                base: base, runtimeRoot: runtimeRoot, directoryRoot: directoryRoot,
                directory: directory, sourceBuild: sourceBuild, targetBuild: targetBuild,
                sourceRuntime: sourceRuntime, targetRuntime: targetRuntime, store: store,
                generation: generation, targetGeneration: targetGeneration, policy: policy,
                local: local, host: host, paths: paths)
        } catch {
            var unresolved: [TerminalSessionID] = []
            if let startedHost, let startedLocal {
                unresolved = await Self.stopOwner(local: startedLocal, host: startedHost)
            } else if let startedLocal {
                unresolved = await Self.stopLocal(startedLocal)
            }
            guard unresolved.isEmpty else {
                // Keep the actual owners and their roots alive. A path string
                // alone would not retain Local, its runtime or the live child.
                Self.failedRetention.retain(PartialOwner(
                    local: startedLocal, host: startedHost,
                    directoryRoot: directoryRoot, runtimeRoot: runtimeRoot, base: base))
                let paths = [base.path, runtimeRoot.path, directoryRoot.root.path]
                    .joined(separator: ", ")
                let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
                Issue.record("Construction cleanup was inconclusive; retained \(paths) unresolved: \(ids)")
                throw error
            }
            directoryRoot.remove()
            try? FileManager.default.removeItem(at: runtimeRoot)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    private static func stopOwner(local: LocalTerminalHost,
                                  host: PersistentTerminalHost) async
        -> [TerminalSessionID] {
        await host.setMaintenancePreAdmissionBarrierForTesting(nil)
        await host.setMaintenancePostAdmissionBarrierForTesting(nil)
        await host.setManagedTerminateIntentBarrierForTesting(nil)
        await host.joinMaintenanceFlightsForTesting()
        // No Persistent publication or already-scheduled process-end callback
        // may observe the fixture-only child termination. Local's real reap
        // observation remains the only proof used by the join poll below.
        await host.quiesceObservationWritersForTesting()
        let unresolved = await local.terminateAndJoinOwnedChildrenForTesting()
        if unresolved.isEmpty { await host.shutdown() }
        return unresolved
    }

    private static func stopLocal(_ local: LocalTerminalHost) async
        -> [TerminalSessionID] {
        let unresolved = await local.terminateAndJoinOwnedChildrenForTesting()
        if unresolved.isEmpty { await local.shutdown() }
        return unresolved
    }

    func createTerminal() async throws -> TerminalSession {
        try await host.create(TerminalLaunchSpec(
            executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
            title: "maintenance RPC fixture", harness: .shell), operationID: UUID())
    }

    func reviewAndClaim() async throws -> (review: HostUpdateReview, driverID: UUID) {
        let review = try await directory.reviewMaintenance(
            target: targetBuild, targetHost: targetReference,
            publication: try maintenanceRPCPublication(targetRuntime))
        let driverID = UUID()
        guard case .driver(let granted) = try await directory.claimMaintenance(
            review, driverID: driverID), granted == driverID else {
            throw HostLifecycleIssue.staleReview
        }
        return (review, driverID)
    }

    func request(_ review: HostUpdateReview, terminal: TerminalSession,
                 driverID: UUID) throws -> HostMaintenanceEndRequest {
        guard let attempt = review.attempts.first(where: {
            $0.route.current.terminalID == terminal.id
        }), let effectID = attempt.effectID else {
            throw HostLifecycleIssue.invalidRuntime
        }
        return HostMaintenanceEndRequest(
            identity: HostMaintenanceEffectIdentity(
                reviewID: review.id, effectID: effectID,
                recordID: attempt.route.recordID, terminal: attempt.route.current),
            driverID: driverID)
    }

    func startRPC(on host: PersistentTerminalHost? = nil,
                  paths: HostServicePaths? = nil) async throws -> RemoteTerminalHost {
        let servingHost = host ?? self.host
        let servicePaths = paths ?? self.paths
        track(servicePaths)
        let server = HostRPCServer(host: servingHost, paths: servicePaths)
        do { try server.start() }
        catch {
            _ = await server.stopAndJoinForTesting()
            throw error
        }
        let client = makeClient(paths: servicePaths)
        servers.append(server)
        return client
    }

    func makeClient(paths: HostServicePaths? = nil) -> RemoteTerminalHost {
        let servicePaths = paths ?? self.paths
        track(servicePaths)
        let client = RemoteTerminalHost(paths: servicePaths)
        clients.append(client)
        return client
    }

    private func track(_ paths: HostServicePaths) {
        guard !serviceDirectories.contains(paths.directory) else { return }
        serviceDirectories.append(paths.directory)
    }

    func makeService(mode: String = "ready") throws -> OpenCodeServiceFixture {
        let service = try OpenCodeServiceFixture.make(mode: mode)
        services.append(service)
        return service
    }

    /// A real owned service lease/process at the controlled fixture boundary. It
    /// stays unbound so cleanup exercises the actual lease removal and drain
    /// path rather than a prepared interrupt.
    func installOwnedServiceLease(_ service: OpenCodeServiceFixture,
                                  terminal: TerminalSessionID) async throws {
        guard let registry = await local.openCodeServicesForTesting() else {
            throw HostLifecycleIssue.unavailable
        }
        let snapshot = try service.snapshot()
        let hostGeneration = await registry.hostGeneration
        let acquire = OpenCodeServiceAcquire(
            hostGeneration: hostGeneration,
            launch: .init(terminalID: terminal, bridgeID: UUID()),
            authorization: UUID(), executablePath: snapshot.runtime.executable.path,
            reportedVersion: snapshot.runtime.version ?? "2.2.0",
            workingDirectory: snapshot.workingDirectory,
            environment: snapshot.serverEnvironment)
        let ticket = try await registry.reserve(
            requestID: UUID(), acquire: acquire, snapshot: snapshot, at: .now)
        _ = try await registry.awaitReady(ticket)
    }

    func install(_ probe: MaintenanceRPCTerminationProbe) async {
        await local.setTerminationSubmissionProbeForTesting(
            ownedCleanup: { probe.ownedCleanupSubmitted() },
            pty: { _ in probe.ptySubmitted() })
    }

    /// Every test gate is registered so an early assertion failure or
    /// cancellation can still release the production wait before joining.
    func gate() -> MaintenanceRPCGate {
        let gate = MaintenanceRPCGate()
        gates.append(gate)
        return gate
    }

    private func releaseGates() {
        for gate in gates { gate.release() }
        gates.removeAll()
    }

    func nextGeneration() async throws -> PersistentTerminalHost {
        let nextGeneration = UUID()
        let nextPolicy = ManagedHostPolicy(
            directory: directory, build: sourceBuild,
            reference: HostReference(hostID: store.hostID, generation: nextGeneration),
            catalogueBase: base)
        try await nextPolicy.publishExecutingGeneration()
        let nextLocal = LocalTerminalHost(configuration: HostConfiguration(
            runtimeBase: runtimeRoot))
        do {
            let nextHost = try PersistentTerminalHost(
                local: nextLocal, store: store, generation: nextGeneration,
                policy: nextPolicy, recoveryValidator: { _, _ in })
            owners.append((local: nextLocal, host: nextHost))
            return nextHost
        } catch {
            let unresolved = await Self.stopLocal(nextLocal)
            guard unresolved.isEmpty else {
                Self.failedRetention.retain(PartialOwner(
                    local: nextLocal, host: nil, directoryRoot: directoryRoot,
                    runtimeRoot: runtimeRoot, base: base))
                let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
                Issue.record("Next-generation construction cleanup was inconclusive; unresolved: \(ids)")
                throw error
            }
            throw error
        }
    }

    func authoritySnapshot(_ request: HostMaintenanceEndRequest,
                           status: HostMaintenanceEffectStatus) async throws
        -> MaintenanceRPCAuthoritySnapshot {
        MaintenanceRPCAuthoritySnapshot(
            directory: try await directory.snapshot(),
            maintenance: try await directory.maintenance(),
            status: status)
    }

    /// Joins the original owner's exact flights, observation writers and
    /// controlled child before a reopened owner is allowed to read the same
    /// catalogue.
    func stopOriginalOwnerForReopen() async throws {
        guard !originalStopped else { return }
        releaseGates()
        let unresolved = await Self.stopOwner(local: local, host: host)
        originalStopped = true
        guard unresolved.isEmpty else {
            retainPaths = true
            Self.failedRetention.retain(self)
            let retained = [base.path, runtimeRoot.path, directoryRoot.root.path]
                .joined(separator: ", ")
            let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
            Issue.record("Original owner join was inconclusive; retained \(retained) unresolved: \(ids)")
            throw MaintenanceRPCFixtureError.inconclusiveOwnedChildJoin
        }
    }

    func shutdown() async {
        guard !finished else { return }
        finished = true
        releaseGates()
        var unresolved: [TerminalSessionID] = []
        var rpcJoined = true
        let stoppedClients = clients
        clients.removeAll()
        for client in stoppedClients { await client.disconnect() }
        for server in servers {
            if !(await server.stopAndJoinForTesting()) { rpcJoined = false }
        }
        if rpcJoined { servers.removeAll() }
        for owner in owners {
            if owner.host === host, originalStopped { continue }
            let ownerUnresolved = await Self.stopOwner(local: owner.local, host: owner.host)
            if owner.host === host { originalStopped = true }
            if !ownerUnresolved.isEmpty {
                unresolved += ownerUnresolved
            }
        }
        if unresolved.isEmpty, rpcJoined { owners.removeAll() }
        guard unresolved.isEmpty, rpcJoined, !retainPaths else {
            retainPaths = true
            Self.failedRetention.retain(self)
            let retained = ([base.path, runtimeRoot.path, directoryRoot.root.path]
                + serviceDirectories.map(\.path)).joined(separator: ", ")
            let ids = unresolved.map(\.rawValue.uuidString).joined(separator: ", ")
            Issue.record("Maintenance RPC fixture teardown was inconclusive; retained \(retained) unresolved: \(ids)")
            return
        }
        for service in services {
            do { try await service.close() }
            catch {
                retainPaths = true
                Self.failedRetention.retain(self)
                Issue.record("Controlled service fixture cleanup failed; retained \(base.path): \(error)")
                return
            }
        }
        services.removeAll()
        for directory in serviceDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        serviceDirectories.removeAll()
        directoryRoot.remove()
        try? FileManager.default.removeItem(at: runtimeRoot)
        try? FileManager.default.removeItem(at: base)
    }
}

private struct MaintenanceRPCAuthoritySnapshot: Equatable {
    let directory: HostDirectorySnapshot
    let maintenance: HostUpdateMaintenance?
    let status: HostMaintenanceEffectStatus
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostMaintenanceRPCTests {
    @Test func missingMaintenanceCapabilitySendsNoRequest() async throws {
        let cases: [(lifecycle: Int?, transfer: Int?,
                     maintenance: SyntheticMaintenanceCapability)] = [
            (1, 1, .absent),
            (1, 1, .null),
            (nil, 1, .integer(1)),
            (1, nil, .integer(1)),
        ]
        for value in cases {
            let paths = try HostServicePaths(
                namespace: "test.maintenance.missing." + UUID().uuidString,
                base: URL(fileURLWithPath: "/private/tmp"))
            let server = try SyntheticMaintenanceCapabilityServer(
                paths: paths, lifecycleRevision: value.lifecycle,
                transferRevision: value.transfer, maintenance: value.maintenance)
            defer { server.stop() }
            let client = RemoteTerminalHost(paths: paths)
            let terminal = TerminalSessionID()
            let request = HostMaintenanceEndRequest(
                identity: HostMaintenanceEffectIdentity(
                    reviewID: UUID(), effectID: UUID(), recordID: SessionRecordID(),
                    terminal: HostedTerminalReference(
                        host: HostReference(hostID: UUID(), generation: UUID()),
                        terminalID: terminal)),
                driverID: UUID())

            #expect(await maintenanceRPCThrows(.unsupported) {
                _ = try await client.endForMaintenance(request)
            })
            #expect(await maintenanceRPCThrows(.unsupported) {
                _ = try await client.maintenanceStatus(request.identity)
            })
            let info = await client.runtimeInfo()
            switch value.maintenance {
            case .absent, .null:
                #expect(info?.maintenanceRevision == nil)
            case .integer(let revision):
                #expect(info?.maintenanceRevision == revision)
            case .malformedString, .malformedFraction:
                Issue.record("Malformed capability used in the missing-capability cases")
            }
            #expect(info?.supportsMaintenance == false)
            #expect(server.observedHelloVersion == 1)
            #expect(server.operations == ["hello"])
            #expect(server.maintenanceOperations.isEmpty)
            await client.disconnect()
        }
    }

    @Test func malformedMaintenanceCapabilityFailsClosed() async throws {
        for raw in ["\"1\"", "1.5"] {
            let data = Data("""
                {"version":1,"hostID":"11111111-1111-4111-8111-111111111111","generation":"22222222-2222-4222-8222-222222222222","hostLifecycleRevision":1,"recordTransferRevision":1,"maintenanceRevision":\(raw)}
                """.utf8)
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(HostHello.self, from: data)
            }
        }

        for value in [SyntheticMaintenanceCapability.malformedString,
                      SyntheticMaintenanceCapability.malformedFraction] {
            let paths = try HostServicePaths(
                namespace: "test.maintenance.malformed." + UUID().uuidString,
                base: URL(fileURLWithPath: "/private/tmp"))
            let server = try SyntheticMaintenanceCapabilityServer(
                paths: paths, lifecycleRevision: 1, transferRevision: 1,
                maintenance: value)
            defer { server.stop() }
            let client = RemoteTerminalHost(paths: paths)
            let request = HostMaintenanceEndRequest(
                identity: HostMaintenanceEffectIdentity(
                    reviewID: UUID(), effectID: UUID(), recordID: SessionRecordID(),
                    terminal: HostedTerminalReference(
                        host: HostReference(hostID: UUID(), generation: UUID()),
                        terminalID: TerminalSessionID())),
                driverID: UUID())
            var failure: (any Error)?
            do {
                _ = try await client.endForMaintenance(request)
            } catch {
                failure = error
            }
            #expect(failure != nil)
            #expect(await client.runtimeInfo() == nil)
            #expect(server.observedHelloVersion == 1)
            #expect(server.operations == ["hello"])
            #expect(server.maintenanceOperations.isEmpty)
            await client.disconnect()
        }
    }

    @Test func unknownMaintenanceRevisionIsUnsupported() async throws {
        for revision in [0, -1, 2] {
            let paths = try HostServicePaths(
                namespace: "test.maintenance.unknown." + UUID().uuidString,
                base: URL(fileURLWithPath: "/private/tmp"))
            let server = try SyntheticMaintenanceCapabilityServer(
                paths: paths, lifecycleRevision: 1, transferRevision: 1,
                maintenance: .integer(revision))
            defer { server.stop() }
            let client = RemoteTerminalHost(paths: paths)
            let request = HostMaintenanceEndRequest(
                identity: HostMaintenanceEffectIdentity(
                    reviewID: UUID(), effectID: UUID(), recordID: SessionRecordID(),
                    terminal: HostedTerminalReference(
                        host: HostReference(hostID: UUID(), generation: UUID()),
                        terminalID: TerminalSessionID())),
                driverID: UUID())
            #expect(await maintenanceRPCThrows(.unsupported) {
                _ = try await client.endForMaintenance(request)
            })
            #expect(await maintenanceRPCThrows(.unsupported) {
                _ = try await client.maintenanceStatus(request.identity)
            })
            let info = await client.runtimeInfo()
            #expect(info?.maintenanceRevision == revision)
            #expect(info?.supportsMaintenance == false)
            #expect(server.operations == ["hello"])
            #expect(server.maintenanceOperations.isEmpty)
            await client.disconnect()
        }
    }

    @Test func syntheticServerStopWithoutAcceptedClientIsBounded() async throws {
        let paths = try HostServicePaths(
            namespace: "test.maintenance.synthetic.stop." + UUID().uuidString,
            base: URL(fileURLWithPath: "/private/tmp"))
        let server = try SyntheticMaintenanceCapabilityServer(
            paths: paths, lifecycleRevision: 1, transferRevision: 1,
            maintenance: .integer(1))
        let joined = await server.stopAndJoinForTesting()
        #expect(joined)
        #expect(server.acceptedConnectionCount == 0)
        #expect(!FileManager.default.fileExists(atPath: paths.directory.path))
    }

    @Test func syntheticServerStopAfterFailedConnectionIsBounded() async throws {
        let paths = try HostServicePaths(
            namespace: "test.maintenance.synthetic.failed." + UUID().uuidString,
            base: URL(fileURLWithPath: "/private/tmp"))
        let server = try SyntheticMaintenanceCapabilityServer(
            paths: paths, lifecycleRevision: 1, transferRevision: 1,
            maintenance: .integer(1))
        // Registered before any throwing operation: the detached accept worker
        // strongly retains the server, so a thrown connect setup must still join
        // and release its listener, wake pipe and service directory.
        defer { server.stop() }

        let raw = try HostSocketConnection.connect(paths: paths)
        raw.close()
        let deadline = ContinuousClock.now + .seconds(3)
        while server.acceptedConnectionCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(server.acceptedConnectionCount == 1)

        // Replace the disposable listening endpoint with an owned, listener-less
        // socket. The real connect below then fails in the syscall with
        // ECONNREFUSED while the original server and its worker remain alive.
        #expect(unlink(paths.socket.path) == 0)
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        guard stale >= 0 else { throw POSIXError(.EIO) }
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0 else {
            Darwin.close(stale)
            throw POSIXError(.EIO)
        }
        Darwin.close(stale)

        var failure: (any Error)?
        do {
            _ = try HostSocketConnection.connect(paths: paths)
        } catch {
            failure = error
        }
        var isSocketFailure = false
        if case .socketFailure? = failure as? StatusIngressError { isSocketFailure = true }
        #expect(isSocketFailure,
                "Expected a real connect(2) failure, got \(String(describing: failure))")
        #expect(server.acceptedConnectionCount == 1)

        let joined = await server.stopAndJoinForTesting()
        // A true join returns only after the worker's defer closed the listener
        // and both wake descriptors; the same cleanup removes the directory.
        #expect(joined)
        #expect(!FileManager.default.fileExists(atPath: paths.directory.path))
    }

    @Test func serverRejectsUnadvertisedMaintenance() async throws {
        let base = URL(fileURLWithPath: "/private/tmp/mh-maint-server-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let host = try PersistentTerminalHost(
            local: LocalTerminalHost(configuration: .init(runtimeBase: base)),
            store: SessionStore(directory: base.appendingPathComponent("db")))
        let paths = try HostServicePaths(
            namespace: "test.maintenance.server." + UUID().uuidString,
            base: URL(fileURLWithPath: "/private/tmp"))
        let server = HostRPCServer(host: host, paths: paths)
        do {
            try server.start()
        } catch {
            await host.shutdown()
            try? FileManager.default.removeItem(at: paths.directory)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        do {
            let channel = try HostRPCChannel(paths: paths)
            defer { channel.close() }
            let helloResponse = try await channel.request(
                HostRequest(operation: .hello(HostHello.version)))
            guard case .hello(let hello) = helloResponse.body else {
                Issue.record("The unadvertised Host did not answer hello")
                _ = await server.stopAndJoinForTesting()
                await host.shutdown()
                try? FileManager.default.removeItem(at: paths.directory)
                try? FileManager.default.removeItem(at: base)
                return
            }
            #expect(hello.version == 1)
            #expect(hello.maintenanceRevision == nil)
            #expect(hello.supportsMaintenance == false)

            let identity = HostMaintenanceEffectIdentity(
                reviewID: UUID(), effectID: UUID(), recordID: SessionRecordID(),
                terminal: HostedTerminalReference(
                    host: HostReference(hostID: host.hostID, generation: host.generation),
                    terminalID: TerminalSessionID()))
            let request = HostMaintenanceEndRequest(identity: identity, driverID: UUID())
            let end = try await channel.request(HostRequest(
                generation: host.generation, operation: .endForMaintenance(request)))
            guard case .failure(let endError) = end.body else {
                Issue.record("An unadvertised Host accepted maintenance end")
                _ = await server.stopAndJoinForTesting()
                await host.shutdown()
                try? FileManager.default.removeItem(at: paths.directory)
                try? FileManager.default.removeItem(at: base)
                return
            }
            #expect(maintenanceRPCIssue(endError) == .unsupported)
            let status = try await channel.request(HostRequest(
                generation: host.generation, operation: .maintenanceStatus(identity)))
            guard case .failure(let statusError) = status.body else {
                Issue.record("An unadvertised Host accepted maintenance status")
                _ = await server.stopAndJoinForTesting()
                await host.shutdown()
                try? FileManager.default.removeItem(at: paths.directory)
                try? FileManager.default.removeItem(at: base)
                return
            }
            #expect(maintenanceRPCIssue(statusError) == .unsupported)
            #expect(await host.sessions().isEmpty)
        } catch {
            _ = await server.stopAndJoinForTesting()
            await host.shutdown()
            try? FileManager.default.removeItem(at: paths.directory)
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        _ = await server.stopAndJoinForTesting()
        await host.shutdown()
        try? FileManager.default.removeItem(at: paths.directory)
        try? FileManager.default.removeItem(at: base)
    }

    @Test func oldGenerationEndRejectedButStatusReadOnly() async throws {
        let fixture = try await MaintenanceRPCFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let invocation = UUID()
            guard case .execute = try await fixture.directory.admitMaintenance(
                request, executor: fixture.sourceReference, invocationID: invocation) else {
                Issue.record("The original owner was not admitted")
                await fixture.shutdown()
                return
            }
            let recorded = try await fixture.directory.recordMaintenanceEvidence(
                request.identity, invocationID: invocation,
                evidence: .init(pty: .ended, cleanup: .confirmed, issues: []))
            // The reopened catalogue must not be observed until the original
            // owner's flights, writers and controlled child are joined.
            try await fixture.stopOriginalOwnerForReopen()

            let next = try await fixture.nextGeneration()
            let paths = try HostServicePaths(
                namespace: "test.maintenance.next." + UUID().uuidString,
                base: URL(fileURLWithPath: "/private/tmp"))
            let client = try await fixture.startRPC(on: next, paths: paths)
            #expect(await maintenanceRPCThrows(.wrongOwner) {
                _ = try await client.endForMaintenance(request)
            })
            let info = await client.runtimeInfo()
            #expect(info?.maintenanceRevision == 1)
            #expect(info?.supportsMaintenance == true)

            let before = try await fixture.authoritySnapshot(
                request, status: try await next.maintenanceStatus(request.identity))
            let status = try await client.maintenanceStatus(request.identity)
            let after = try await fixture.authoritySnapshot(request, status: status)
            #expect(status == recorded)
            #expect(status.identity == request.identity)
            #expect(before == after)
            #expect(after.maintenance?.authorityActive == true)
            #expect(after.directory.maintenanceID == review.id)

            let foreignHost = HostMaintenanceEffectIdentity(
                reviewID: request.identity.reviewID,
                effectID: request.identity.effectID,
                recordID: request.identity.recordID,
                terminal: HostedTerminalReference(
                    host: HostReference(
                        hostID: UUID(),
                        generation: request.identity.terminal.host.generation),
                    terminalID: request.identity.terminal.terminalID))
            #expect(await maintenanceRPCThrows(.wrongOwner) {
                _ = try await client.maintenanceStatus(foreignHost)
            })

            let channel = try HostRPCChannel(paths: paths)
            defer { channel.close() }
            let helloResponse = try await channel.request(
                HostRequest(operation: .hello(HostHello.version)))
            guard case .hello(let hello) = helloResponse.body else {
                Issue.record("The next generation did not answer hello")
                await fixture.shutdown()
                return
            }
            #expect(hello.version == 1)
            #expect(hello.maintenanceRevision == 1)
            #expect(hello.supportsMaintenance)

            func expectStaleEnvelope(_ operation: HostRequest.Operation) async throws {
                let response = try await channel.request(HostRequest(
                    generation: fixture.generation, operation: operation))
                guard case .failure(.launchFailed(let reason)) = response.body else {
                    Issue.record("A stale connection envelope was accepted: \(operation)")
                    return
                }
                #expect(reason.contains("generation"))
            }
            try await expectStaleEnvelope(.endForMaintenance(request))
            try await expectStaleEnvelope(.maintenanceStatus(request.identity))
            let stable = try await fixture.authoritySnapshot(
                request, status: try await next.maintenanceStatus(request.identity))
            #expect(after == stable)
            #expect(try await fixture.directory.maintenance()?.statuses.count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func lostReplyReturnsSameEffect() async throws {
        let fixture = try await MaintenanceRPCFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let service = try fixture.makeService()
            try await fixture.installOwnedServiceLease(service, terminal: terminal.id)
            let probe = MaintenanceRPCTerminationProbe()
            await fixture.install(probe)
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let firstClient = try await fixture.startRPC()
            let secondClient = fixture.makeClient()

            let raw = try HostSocketConnection.connect(paths: fixture.paths)
            let helloSeen = MaintenanceRPCFlag()
            raw.start(onFrame: { bytes in
                guard let response = try? JSONDecoder().decode(HostResponse.self, from: bytes),
                      case .hello = response.body else { return }
                helloSeen.fire()
            }, onClose: {})
            defer { raw.close() }
            try raw.send(HostRequest(operation: .hello(HostHello.version)))
            #expect(await waitForMaintenanceRPCFlag(helloSeen))

            // Hold the original request after its durable admission and before
            // execution. Reaching this seam proves the raw request was actually
            // delivered; the queued send or a durable status row alone do not.
            let gate = fixture.gate()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting {
                await gate.wait()
            }
            try raw.send(HostRequest(generation: fixture.host.generation,
                                     operation: .endForMaintenance(request)))
            let admitted = await waitForMaintenanceRPCFlag(gate.reached)
            #expect(admitted)
            guard admitted else {
                gate.release()
                throw MaintenanceRPCFixtureError.timedOut
            }
            let durable = try await fixture.directory.maintenanceStatus(request.identity)
            #expect(durable.admission == .admitted)

            // Only now disconnect the original connection, release the admitted
            // execution and reconcile through independent clients.
            raw.close()
            gate.release()
            await fixture.host.setMaintenancePostAdmissionBarrierForTesting(nil)

            let firstStatus = try await firstClient.endForMaintenance(request)
            let duplicateStatus = try await secondClient.endForMaintenance(request)
            #expect(firstStatus.identity == duplicateStatus.identity)
            #expect(firstStatus == duplicateStatus)
            #expect(firstStatus.admission == .admitted)
            #expect(firstStatus.pty == .ended)
            #expect(firstStatus.cleanup == .confirmed)
            #expect(probe.ptyEndSubmissions == 1)
            #expect(probe.cleanupSubmissions == 1)
            #expect(await fixture.host.sessions().first {
                $0.id == terminal.id
            }?.process.isLive == false)
            #expect(try await fixture.directory.maintenance()?.statuses.count == 1)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func ordinaryEndAndAttachWorkWithoutMaintenanceCapability() async throws {
        let paths = try HostServicePaths(
            namespace: "test.maintenance.ordinary." + UUID().uuidString,
            base: URL(fileURLWithPath: "/private/tmp"))
        let server = try SyntheticMaintenanceCapabilityServer(
            paths: paths, lifecycleRevision: 1, transferRevision: 1,
            maintenance: .absent)
        defer { server.stop() }
        let client = RemoteTerminalHost(paths: paths)
        let terminal = TerminalSessionID()
        let attached = try await client.attach(terminal)
        #expect(attached.terminalID == terminal)
        try await client.terminate(terminal)
        #expect(server.operations.contains("attach"))
        #expect(server.operations.filter { $0 == "terminate" }.count == 1)
        #expect(server.maintenanceOperations.isEmpty)
        await client.disconnect()
    }

    @Test func statusDoesNotRevokeOrClearGate() async throws {
        let fixture = try await MaintenanceRPCFixture.make()
        do {
            let terminal = try await fixture.createTerminal()
            let (review, driverID) = try await fixture.reviewAndClaim()
            let request = try fixture.request(review, terminal: terminal, driverID: driverID)
            let before = try await fixture.authoritySnapshot(
                request, status: try await fixture.host.maintenanceStatus(request.identity))
            #expect(before.status.admission == .notAdmitted)
            #expect(before.directory.maintenanceID == review.id)
            #expect(before.maintenance?.authorityActive == true)
            #expect(before.maintenance?.statuses.allSatisfy {
                $0.admission == .notAdmitted
            } == true)

            let client = try await fixture.startRPC()
            let status = try await client.maintenanceStatus(request.identity)
            let after = try await fixture.authoritySnapshot(request, status: status)
            #expect(status.admission == .notAdmitted)
            #expect(before == after)
            #expect(after.directory.maintenanceID == review.id)
            #expect(after.maintenance?.authorityActive == true)
            #expect(after.maintenance?.statuses.allSatisfy {
                $0.admission == .notAdmitted
            } == true)
            #expect(await maintenanceRPCThrows(.unavailable) {
                _ = try await fixture.directory.reviewMaintenance(
                    target: fixture.targetBuild, targetHost: fixture.targetReference,
                    publication: try maintenanceRPCPublication(fixture.targetRuntime))
            })
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }
}
#endif
