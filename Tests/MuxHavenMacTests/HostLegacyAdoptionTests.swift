#if os(macOS)
import Foundation
import AppKit
import CryptoKit
import CSQLite
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

private final class MacRegistrationSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [HostServiceRegistration?]
    private let fallback: HostServiceRegistration?

    init(_ values: [HostServiceRegistration?]) {
        self.values = values
        fallback = values.last ?? nil
    }

    func next() -> HostServiceRegistration? {
        lock.withLock {
            guard !values.isEmpty else { return fallback }
            return values.removeFirst()
        }
    }
}

private final class MacCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class MacRegistrationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HostServiceRegistration?

    init(_ value: HostServiceRegistration?) { self.value = value }

    func set(_ registration: HostServiceRegistration?) {
        lock.withLock { value = registration }
    }

    func read() -> HostServiceRegistration? { lock.withLock { value } }
}

private final class MacAdoptionEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.withLock { values.append(value) }
    }

    func snapshot() -> [String] { lock.withLock { values } }

    func waitFor(_ value: String, timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if lock.withLock({ values.contains(value) }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { values.contains(value) }
    }
}

/// Records whether a *separate open file description* of the exact source lock
/// can be acquired at a production boundary. `flock` is associated with the
/// description, so a refusal while the action owns the original lock is the
/// same exclusion another process observes.
private final class MacOwnershipProbe: @unchecked Sendable {
    enum Outcome: Equatable, Sendable {
        case acquired
        case refused(String)
        case notReached
    }

    private let paths: HostServicePaths
    private let lock = NSLock()
    private var values: [String: Outcome] = [:]

    init(paths: HostServicePaths) { self.paths = paths }

    func probe(_ stage: String) {
        let outcome: Outcome
        if let refusal = macSourceLockRefusal(paths) {
            outcome = .refused(refusal)
        } else {
            outcome = .acquired
        }
        lock.withLock { values[stage] = outcome }
    }

    func outcome(_ stage: String) -> Outcome {
        lock.withLock { values[stage] ?? .notReached }
    }
}

/// `nil` means a second description acquired the original lock. Otherwise it is
/// the concrete refusal reason (`socketExists` for a live owner).
private func macSourceLockRefusal(_ paths: HostServicePaths) -> String? {
    do {
        let ownership = try HostServiceOwnership(paths: paths)
        withExtendedLifetime(ownership) {}
        return nil
    } catch {
        let description = String(describing: error)
        return description == "socketExists" ? "socketExists" : description
    }
}

enum MacUnregisterFailure: String, CaseIterable, Sendable {
    case throwsIssue
    case requiresApproval
}

/// The four action outcomes that must all release the source ownership before
/// the caller regains control.
enum MacLockReleaseMode: String, CaseIterable, Sendable {
    case success
    case unregisterThrows
    case requiresApproval
    case cancelledDuringUnregister
}

private final class MacLegacyServiceProbe: @unchecked Sendable {
    enum UnregisterBehavior: Sendable {
        case status(HostServiceRegistration)
        case throwsHostIssue(HostLifecycleIssue)
    }

    private let eventLog: MacAdoptionEventLog
    private let registration: MacRegistrationBox
    private let behavior: UnregisterBehavior
    private let validateGate: MacAdoptionGate?
    private let validationFailure: HostLifecycleIssue?
    private let unregisterGate: MacAdoptionGate?
    private let lockProbe: MacOwnershipProbe?

    init(eventLog: MacAdoptionEventLog,
         registration: MacRegistrationBox,
         behavior: UnregisterBehavior = .status(.notRegistered),
         validateGate: MacAdoptionGate? = nil,
         validationFailure: HostLifecycleIssue? = nil,
         unregisterGate: MacAdoptionGate? = nil,
         lockProbe: MacOwnershipProbe? = nil) {
        self.eventLog = eventLog
        self.registration = registration
        self.behavior = behavior
        self.validateGate = validateGate
        self.validationFailure = validationFailure
        self.unregisterGate = unregisterGate
        self.lockProbe = lockProbe
    }

    func boundary() -> LegacyHostServiceBoundary {
        LegacyHostServiceBoundary(
            validateBundle: { [self] _ in
                eventLog.append("validate")
                lockProbe?.probe("validate")
                if let validationFailure { throw validationFailure }
                if let validateGate { try await validateGate.waitForRelease() }
            },
            unregister: { [self] in
                lockProbe?.probe("unregister")
                eventLog.append("unregister")
                if let unregisterGate { try await unregisterGate.waitForRelease() }
                switch behavior {
                case .status(let status):
                    if status == .notRegistered {
                        registration.set(.notRegistered)
                    }
                    return status
                case .throwsHostIssue(let issue):
                    throw issue
                }
            })
    }
}

/// A blocking, test-owned barrier for the fake legacy service. The legacy
/// process is represented only at its RPC/lock boundary; no personal Host or
/// real service registration is involved.
private final class MacAdoptionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    private var isReleased: Bool { lock.withLock { released } }

    func arriveAndWait(timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        while !isReleased, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    func waitForRelease(timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            // Cancellation is observed even if release raced with it, so a
            // cancelled action cannot look like a successful barrier exit.
            try Task.checkCancellation()
            if isReleased { return }
            guard ContinuousClock.now < deadline else {
                throw MacLifecycleTestError.expected
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func release() {
        lock.withLock { released = true }
    }
}

/// Pauses one durable adoption phase through the existing package observer so
/// the test can inspect the source lock while the transaction is mid-flight.
private final class MacPhaseBarrier: @unchecked Sendable {
    private let phase: LegacyAdoptionPhase
    private let gate: MacAdoptionGate
    private let eventLog: MacAdoptionEventLog

    init(phase: LegacyAdoptionPhase, gate: MacAdoptionGate,
         eventLog: MacAdoptionEventLog) {
        self.phase = phase
        self.gate = gate
        self.eventLog = eventLog
    }

    func observe(_ current: LegacyAdoptionPhase) {
        guard current == phase else { return }
        eventLog.append("phase-\(current.rawValue)")
        gate.arriveAndWait()
    }
}

/// A disposable Unix-socket peer that owns the legacy runtime lock and speaks
/// the existing Host RPC surface. It is deliberately not a Host implementation:
/// it only answers the wire operations this action may issue and records the
/// exact external boundary it reached.
private final class MacLegacyRPCService: @unchecked Sendable {
    enum Mode: Sendable {
        case idle
        case busy
        case gated
        case ackBeforeExit
        /// Test-only fixture behavior: acknowledge the idle stop, release the
        /// original lock and unlink the socket while keeping the already
        /// accepted connection open. It models an old Host response still in
        /// flight at the adoption switch, not a production server behavior.
        case lingering
    }

    enum Boundary: String, Sendable {
        case stopRequest = "stop-request"
        case stopAcknowledged = "stop-acknowledged"
        case lockReleased = "lock-released"
        case terminate = "terminate"
    }

    private let paths: HostServicePaths
    private let mode: Mode
    private let gate: MacAdoptionGate?
    private let eventLog: MacAdoptionEventLog?
    private var catalogueRows: [TerminalSession]
    private let holdsOwnership: Bool
    private let companions: [HostServicePaths]
    private let lock = NSLock()
    private var ownership: HostServiceOwnership?
    private var listener: Int32 = -1
    private var connections: Set<Int32> = []
    private var activeWorkers = 0
    private var subscription: (request: UUID, descriptor: Int32)?
    private var subscribeRequests = 0
    private var stopping = false
    private var finished = true
    private var boundaries: [Boundary] = []
    private let generation = UUID()
    private let hostID = UUID()

    init(paths: HostServicePaths, mode: Mode, gate: MacAdoptionGate? = nil,
         eventLog: MacAdoptionEventLog? = nil,
         catalogueRows: [TerminalSession] = [],
          holdsOwnership: Bool = true, companions: [HostServicePaths] = []) {
        self.paths = paths
        self.mode = mode
        self.gate = gate
        self.eventLog = eventLog
        self.catalogueRows = catalogueRows
        self.holdsOwnership = holdsOwnership
        self.companions = companions
    }

    func start() throws {
        let owner: HostServiceOwnership? = holdsOwnership
            ? try HostServiceOwnership(paths: paths, companions: companions)
            : nil
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MacLifecycleTestError.expected }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(fd)
            throw MacLifecycleTestError.expected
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
            Darwin.close(fd)
            throw MacLifecycleTestError.expected
        }
        lock.lock()
        ownership = owner
        listener = fd
        finished = false
        lock.unlock()
        Thread.detachNewThread { [self] in run(fd) }
    }

    func hasBoundary(_ boundary: Boundary) -> Bool {
        lock.withLock { boundaries.contains(boundary) }
    }

    func recordedBoundaries() -> [Boundary] {
        lock.withLock { boundaries }
    }

    func waitForBoundary(_ boundary: Boundary,
                         timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if hasBoundary(boundary) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return hasBoundary(boundary)
    }

    func stopAndJoin(timeout: Duration = .seconds(5)) -> Bool {
        lock.lock()
        stopping = true
        if listener >= 0 { _ = Darwin.shutdown(listener, SHUT_RDWR) }
        for descriptor in connections { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
        lock.unlock()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if lock.withLock({ finished }) {
                _ = Darwin.unlink(paths.socket.path)
                return true
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return lock.withLock { finished }
    }

    private func record(_ boundary: Boundary) {
        lock.withLock { boundaries.append(boundary) }
        eventLog?.append(boundary.rawValue)
    }

    private func run(_ fd: Int32) {
        while !lock.withLock({ stopping }) {
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 50)
            if ready > 0, (event.revents & Int16(POLLIN)) != 0 {
                let accepted = Darwin.accept(fd, nil, nil)
                guard accepted >= 0 else {
                    if errno == EINTR || errno == EAGAIN { continue }
                    break
                }
                let flags = fcntl(accepted, F_GETFL)
                if flags >= 0 { _ = fcntl(accepted, F_SETFL, flags & ~O_NONBLOCK) }
                var yes: Int32 = 1
                _ = setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &yes,
                               socklen_t(MemoryLayout<Int32>.size))
                var timeout = timeval(tv_sec: 10, tv_usec: 0)
                _ = setsockopt(accepted, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                               socklen_t(MemoryLayout<timeval>.size))
                lock.lock()
                connections.insert(accepted)
                activeWorkers += 1
                lock.unlock()
                Thread.detachNewThread { [self] in
                    serve(accepted)
                    lock.lock()
                    connections.remove(accepted)
                    Darwin.close(accepted)
                    activeWorkers -= 1
                    lock.unlock()
                }
                continue
            }
            if ready < 0, errno != EINTR { break }
        }
        if case .busy = mode {
            // A refused idle stop leaves the process and its lock alive. Keep
            // that evidence until the owned fixture is shut down.
            while !lock.withLock({ stopping }) {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        lock.lock()
        if listener == fd {
            listener = -1
            Darwin.close(fd)
        }
        lock.unlock()
        while lock.withLock({ activeWorkers > 0 }) {
            Thread.sleep(forTimeInterval: 0.005)
        }
        releaseOwnership()
        lock.lock()
        finished = true
        lock.unlock()
        _ = Darwin.unlink(paths.socket.path)
    }

    private func releaseOwnership() {
        let owner: HostServiceOwnership?
        lock.lock()
        owner = ownership
        ownership = nil
        lock.unlock()
        withExtendedLifetime(owner) {}
    }

    private func closeListener() {
        lock.lock()
        let fd = listener
        listener = -1
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func serve(_ fd: Int32) {
        while !lock.withLock({ stopping }) {
            guard let frame = readFrame(fd),
                  let request = try? JSONDecoder().decode(HostRequest.self, from: frame) else {
                return
            }
            let body: HostResponse.Body
            switch request.operation {
            case .hello:
                body = .hello(HostHello(version: HostHello.version,
                                        hostID: hostID, generation: generation))
            case .list:
                body = .sessions(catalogueRows, false)
            case .subscribe:
                lock.lock()
                subscribeRequests += 1
                subscription = (request.id, fd)
                lock.unlock()
                let initial = HostResponse(id: request.id, generation: generation,
                                           body: .sessions(catalogueRows, false))
                guard send(initial, to: fd) else { return }
                continue
            case .stopIfIdle:
                record(.stopRequest)
                switch mode {
                case .busy:
                    body = .failure(.stillRunning)
                case .idle, .gated:
                    if case .gated = mode { gate?.arriveAndWait() }
                    releaseOwnership()
                    record(.lockReleased)
                    closeListener()
                    _ = Darwin.unlink(paths.socket.path)
                    body = .ok
                    let response = HostResponse(id: request.id, generation: generation,
                                                body: body)
                    _ = send(response, to: fd)
                    return
                case .ackBeforeExit:
                    closeListener()
                    _ = Darwin.unlink(paths.socket.path)
                    body = .ok
                    let response = HostResponse(id: request.id, generation: generation,
                                                body: body)
                    guard send(response, to: fd) else { return }
                    record(.stopAcknowledged)
                    gate?.arriveAndWait()
                    releaseOwnership()
                    record(.lockReleased)
                    return
                case .lingering:
                    // The old Host has accepted the idle stop. Its already-owned
                    // connection and subscription stay open so the fixture can
                    // publish one late old-Host catalogue snapshot.
                    releaseOwnership()
                    record(.lockReleased)
                    closeListener()
                    body = .ok
                    let response = HostResponse(id: request.id, generation: generation,
                                                body: body)
                    guard send(response, to: fd) else { return }
                    while !lock.withLock({ stopping }) {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    return
                }
            case .terminate, .terminateForQuit:
                record(.terminate)
                body = .failure(.stillRunning)
            default:
                body = .failure(.notRunning)
            }
            let response = HostResponse(id: request.id, generation: generation, body: body)
            guard send(response, to: fd) else { return }
        }
    }

    /// Test-only late publication on the retained old-Host subscription. It
    /// uses the same response shape an old Host would send after the switch.
    func publishLateOldHostSnapshot(_ rows: [TerminalSession]) -> Bool {
        lock.lock()
        catalogueRows = rows
        guard let subscription else { lock.unlock(); return false }
        lock.unlock()
        let response = HostResponse(id: subscription.request, generation: generation,
                                    body: .sessions(rows, false))
        return send(response, to: subscription.descriptor)
    }

    func subscriptionCount() -> Int {
        lock.withLock { subscribeRequests }
    }

    private func send(_ response: HostResponse, to fd: Int32) -> Bool {
        guard let data = try? JSONEncoder().encode(response) else { return false }
        var size = UInt32(data.count).bigEndian
        let header = Data(bytes: &size, count: 4)
        return writeAll(fd, header) && writeAll(fd, data)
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
        while result.count < count, !lock.withLock({ stopping }) {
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

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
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

private struct MacAdoptionModelHost: TerminalHost {
    func runtimeInfo() async -> HostRuntimeInfo? { nil }
    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }
    func sessions() async -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.unknownTerminal
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}
}

private struct MacLifecycleFixture {
    let root: URL
    let sourcePaths: HostServicePaths
    let sourceCatalogue: URL
    let hostDirectory: URL
    let baseDirectory: URL
    let directory: HostDirectoryStore
    let namespace = HostDeploymentNamespace.development
    let published: HostPublishedRuntime
    let managedPaths: HostServicePaths

    init(records: Int) async throws {
        root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("mh-mac-" + String(UUID().uuidString.prefix(12)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let runtime = root.appendingPathComponent("Runtime", isDirectory: true)
        sourceCatalogue = root.appendingPathComponent("Sessions", isDirectory: true)
        hostDirectory = root.appendingPathComponent("Directory", isDirectory: true)
        baseDirectory = root.appendingPathComponent("AppSupport", isDirectory: true)
        for directory in [runtime, sourceCatalogue, hostDirectory, baseDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        sourcePaths = try HostServicePaths(namespace: namespace, base: runtime)
        // A stopped legacy source retains its original lock entry.
        do {
            let original = try HostServiceOwnership(paths: sourcePaths)
            withExtendedLifetime(original) {}
        }
        directory = try HostDirectoryStore(directory: hostDirectory)
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let key = try HostBuildKey(rawValue: uuid + uuid)
        let relative = "Development/\(namespace)/Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app"
        published = HostPublishedRuntime(
            key: key, namespace: namespace, bundleRelativePath: relative,
            bundleURL: baseDirectory.appendingPathComponent(relative, isDirectory: true))
        managedPaths = try HostServicePaths.managed(namespace: namespace, build: key,
                                                     base: FileManager.default.temporaryDirectory)
        let source = try SessionStore(directory: sourceCatalogue)
        for index in 0..<records {
            try source.save(RetainedSession(
                generation: UUID(),
                terminal: TerminalSession(title: "legacy \(index)",
                                          workingDirectory: "/tmp/project", harness: .shell,
                                          process: .exited(code: 0),
                                          metadata: SessionMetadata(customName: "Legacy \(index)"))))
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: managedPaths.directory)
    }

    func sourceDatabase() -> URL { sourceCatalogue.appendingPathComponent("sessions.sqlite") }

    func targetCatalogue() -> URL {
        hostDirectory.appendingPathComponent(published.key.rawValue, isDirectory: true)
            .appendingPathComponent("Catalogue", isDirectory: true)
    }

    /// Prepare the exact current target the same way normal managed selection
    /// will see it after adoption. This does not adopt or start anything.
    func registerAndActivateTarget() async throws {
        let catalogue = targetCatalogue()
        let keyed = catalogue.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: keyed, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: catalogue, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let store = try SessionStore(directory: catalogue, managed: true,
                                     namespace: namespace, layout: directory.managedSessionLayout)
        try store.claimNamespace(namespace)
        try await directory.register(HostRuntimeRecord(
            key: published.key, hostID: store.hostID, namespace: namespace,
            bundleRelativePath: published.bundleRelativePath, phase: .ready))
        let revision = try await directory.snapshot().revision
        try await directory.activate(published.key, order: nil,
                                     expectedRevision: revision, explicit: true)
    }

    func controller(evidence: MacRegistrationSequence,
                    legacyCalls: MacCallCounter,
                    managedCalls: MacCallCounter,
                    legacyService: LegacyHostServiceBoundary? = nil,
                    phaseObserver: LegacyHostAdoption.PhaseObserver? = nil,
                    retirement: HostRetirementDependencies? = nil,
                    distributionOrder: HostDistributionOrder? = nil,
                    managedGeneration: UUID? = nil) -> HostLifecycleController {
        controller(registrationEvidence: { evidence.next() },
                   legacyCalls: legacyCalls, managedCalls: managedCalls,
                   legacyService: legacyService, phaseObserver: phaseObserver,
                   retirement: retirement, distributionOrder: distributionOrder,
                   managedGeneration: managedGeneration)
    }

    func controller(registrationEvidence: @escaping @Sendable () async
                        -> HostServiceRegistration?,
                    legacyCalls: MacCallCounter,
                    managedCalls: MacCallCounter,
                    legacyService: LegacyHostServiceBoundary? = nil,
                    legacyEndpoints: HostLifecycleController.LegacyEndpoints? = nil,
                    legacyExitWaitTimeout: Duration = .seconds(10),
                    phaseObserver: LegacyHostAdoption.PhaseObserver? = nil,
                    retirement: HostRetirementDependencies? = nil,
                    distributionOrder: HostDistributionOrder? = nil,
                    managedGeneration: UUID? = nil) -> HostLifecycleController {
        let adoption = LegacyHostAdoption(
            directory: directory,
            registrationEvidence: registrationEvidence,
            phaseObserver: phaseObserver)
        return HostLifecycleController(
            directory: directory,
            adoption: adoption,
            legacyPaths: sourcePaths,
            legacyCatalogue: sourceCatalogue,
            baseDirectory: baseDirectory,
            legacyEndpoints: legacyEndpoints,
            legacyExitWaitTimeout: legacyExitWaitTimeout,
            targetProvider: { published },
            legacyEnsure: { legacyCalls.increment() },
            managedEnsure: { runtime, _ in
                #expect(runtime.key == published.key)
                managedCalls.increment()
                if let managedGeneration {
                    // A real Host startup publishes its own executing
                    // generation. A restored row has no stale generation left,
                    // so this is the fresh evidence activation can accept.
                    try await directory.publishExecutingGeneration(
                        HostReference(hostID: runtime.hostID,
                                      generation: managedGeneration),
                        build: runtime.key)
                }
            },
            legacyService: legacyService,
            retirement: retirement,
            distributionOrder: distributionOrder)
    }
}

private func macExecuteSQLite(_ url: URL, _ sql: String) throws {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database,
                          SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                          nil) == SQLITE_OK, let database else {
        if let database { sqlite3_close(database) }
        throw MacLifecycleTestError.expected
    }
    defer { sqlite3_close(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK,
          chmod(url.path, 0o600) == 0 else {
        throw MacLifecycleTestError.expected
    }
}

private func macSHA256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

/// The concrete busy-adoption copy this pass requires. The English sentence is
/// the localized-table key; the zh-Hans table must carry the matching translation.
private enum MacLegacyBusyCopy {
    static let english = "The legacy Host still has running terminals. End them, then try again."
    static let simplifiedChinese = "旧版 Host 中还有运行中的终端，请结束后重试。"
    static let copies = [english, simplifiedChinese]
}

private func macLocalizationTable(_ locale: String) throws -> [String: String] {
    let appDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Apps/MuxHavenMac")
    let url = appDirectory.appending(path: "Resources/\(locale).lproj/Localizable.strings")
    return try #require(NSDictionary(contentsOf: url) as? [String: String])
}

private enum MacLifecycleTestError: Error { case expected }

/// Managed peer used by the endpoint-switch regression. It performs no PTY work;
/// it only answers the facade's catalogue/identity reads and publishes rows the
/// test changes at the managed owner boundary.
private actor MacManagedPeer: HostLifecyclePeer {
    let info: HostRuntimeInfo
    private var rows: [TerminalSession]
    private var subscribers: [UUID: AsyncStream<[TerminalSession]>.Continuation] = [:]

    init(info: HostRuntimeInfo, rows: [TerminalSession]) {
        self.info = info
        self.rows = rows
    }

    func runtimeInfo() async -> HostRuntimeInfo? { info }
    func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? { info }
    func sessions() async -> [TerminalSession] { rows }
    func availabilityProblem() async -> String? { nil }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[TerminalSession]>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        continuation.yield(rows)
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    func publish(_ next: [TerminalSession]) {
        rows = next
        for continuation in subscribers.values { continuation.yield(next) }
    }

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.unknownTerminal
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func terminate(_ id: TerminalSessionID) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) async {}
    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unavailable.rawValue)
    }
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
    }
}

private final class MacRowLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[TerminalSession]] = []

    func append(_ rows: [TerminalSession]) {
        lock.withLock { values.append(rows) }
    }

    func ids() -> [TerminalSessionID] {
        lock.withLock { values.flatMap { $0.map(\.id) } }
    }

    func waitFor(_ id: TerminalSessionID,
                 timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if ids().contains(id) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return ids().contains(id)
    }
}

private final class MacRetirementLog: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<HostBuildKey> = []

    func record(_ key: HostBuildKey) {
        lock.withLock { _ = keys.insert(key) }
    }

    func contains(_ key: HostBuildKey) -> Bool {
        lock.withLock { keys.contains(key) }
    }
}

private func macManagedHostInfo(_ published: HostPublishedRuntime,
                                reference: HostReference) -> HostRuntimeInfo {
    HostRuntimeInfo(
        buildIdentity: RuntimeBuildIdentity(
            version: "test", build: "1",
            hostBuild: HostBuildIdentity(key: published.key, inputsSchema: 1)),
        hostID: reference.hostID, generation: reference.generation,
        hostLifecycleRevision: 1, recordTransferRevision: 1,
        maintenanceRevision: 1)
}

private func macVerifiedPublication(
    _ published: HostPublishedRuntime
) -> HostVerifiedPublishedRuntime {
    HostVerifiedPublishedRuntime(
        published: published, identity: HostRuntimeTreeIdentity(entries: [
            .init(path: "", device: 1, inode: 1, mode: 0o40700, size: 0,
                  modifiedSeconds: 0, modifiedNanoseconds: 0, linkCount: 1)
        ]))
}

/// The real directory retirement sequence with scripted external owners. The
/// fixture target is actually moved through retiring/retired so a pre-fix
/// cleanup pass has the same destructive effect as production.
private func macRetirementDependencies(
    target: HostPublishedRuntime,
    generation: UUID,
    paths: HostServicePaths,
    directory: HostDirectoryStore,
    retired: MacRetirementLog,
    additionalTargets: [HostBuildKey: (published: HostPublishedRuntime,
                                      generation: UUID,
                                      paths: HostServicePaths)] = [:]
) -> HostRetirementDependencies {
    var resolved: [HostBuildKey: (published: HostPublishedRuntime,
                                  generation: UUID,
                                  paths: HostServicePaths)] = [
        target.key: (target, generation, paths)
    ]
    resolved.merge(additionalTargets) { existing, _ in existing }
    let targets = resolved
    return HostRetirementDependencies(
        peerInfo: { runtime in
            guard let entry = targets[runtime.key] else { return nil }
            return macManagedHostInfo(
                entry.published,
                reference: HostReference(hostID: runtime.hostID,
                                         generation: entry.generation))
        },
        prepareRetirement: { runtime, expected in
            guard targets[runtime.key] != nil else {
                throw HostLifecycleIssue.unsupported
            }
            let revision = try await directory.snapshot().revision
            try await directory.beginRetirement(expected, expectedRevision: revision)
            let after = try await directory.snapshot().revision
            let receipt = HostRetirementReceipt(host: expected,
                                                directoryRevision: after)
            try await directory.recordRetirementReceipt(receipt)
            return receipt
        },
        endForMaintenance: { _, _ in throw HostLifecycleIssue.unsupported },
        maintenanceStatus: { _, _ in throw HostLifecycleIssue.unsupported },
        published: { runtime in
            targets[runtime.key].map { macVerifiedPublication($0.published) }
        },
        retireRuntime: { runtime, receipt in
            guard targets[runtime.key] != nil else {
                return .deferred(runtime.key, .unsupported)
            }
            do {
                try await directory.finishRetirement(receipt)
                retired.record(runtime.key)
                return .retired(runtime.key)
            } catch {
                return .deferred(runtime.key, .unavailable)
            }
        },
        reconcileRetirement: { runtime, _ in
            .deferred(runtime.key, .unsupported)
        },
        acquireRestorationGuard: { runtime in
            guard let entry = targets[runtime.key] else {
                throw HostLifecycleIssue.unsupported
            }
            return try HostServiceOwnership.acquireExistingForRetirement(
                paths: entry.paths)
        })
}

/// Reproduce the already-broken directory left by the 0.1.19 premature cleanup:
/// the adopted target is durably retired while no owner is active. The stopped
/// owner's original instance lock remains, as it does in production.
private func macRetireAdoptedTarget(
    _ runtime: HostRuntimeRecord,
    generation: UUID,
    paths: HostServicePaths,
    directory: HostDirectoryStore
) async throws -> HostReference {
    do {
        let stoppedOwner = try HostServiceOwnership(paths: paths)
        withExtendedLifetime(stoppedOwner) {}
    }
    let reference = HostReference(hostID: runtime.hostID, generation: generation)
    try await directory.publishExecutingGeneration(reference, build: runtime.key)
    let revision = try await directory.snapshot().revision
    try await directory.beginRetirement(reference, expectedRevision: revision)
    let after = try await directory.snapshot().revision
    let receipt = HostRetirementReceipt(host: reference, directoryRevision: after)
    try await directory.recordRetirementReceipt(receipt)
    try await directory.finishRetirement(receipt)
    return reference
}

/// Register a bundled runtime with its own managed catalogue, mirroring the
/// immutable identity prepared by the normal candidate path.
private func macRegisterBundledRuntime(
    key: HostBuildKey,
    namespace: String,
    hostDirectory: URL,
    baseDirectory: URL,
    directory: HostDirectoryStore
) async throws -> HostRuntimeRecord {
    let relative = "Development/\(namespace)/Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app"
    let catalogue = hostDirectory.appendingPathComponent(key.rawValue, isDirectory: true)
        .appendingPathComponent("Catalogue", isDirectory: true)
    try FileManager.default.createDirectory(
        at: catalogue.deletingLastPathComponent(), withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(
        at: catalogue, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let store = try SessionStore(directory: catalogue, managed: true,
                                 namespace: namespace, layout: directory.managedSessionLayout)
    try store.claimNamespace(namespace)
    let runtime = HostRuntimeRecord(
        key: key, hostID: store.hostID, namespace: namespace,
        bundleRelativePath: relative, phase: .ready)
    try await directory.register(runtime)
    try FileManager.default.createDirectory(
        at: baseDirectory.appendingPathComponent(relative, isDirectory: true),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return runtime
}

private func macPublicationIdentity(
    _ published: HostPublishedRuntime
) throws -> HostMaintenancePublicationIdentity {
    try HostMaintenancePublicationIdentity(
        build: published.key, namespace: published.namespace,
        bundleRelativePath: published.bundleRelativePath,
        entries: [.init(path: "", device: 1, inode: 1, linkCount: 1,
                        mode: 0o40700, size: 0, modifiedSeconds: 0,
                        modifiedNanoseconds: 0)])
}

private func macNewBundledKey() throws -> HostBuildKey {
    let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    return try HostBuildKey(rawValue: uuid + uuid)
}

/// The same managed endpoint the fixture target uses, for a different bundled
/// build. Callers clean this temporary directory up themselves.
private func macManagedPaths(for key: HostBuildKey,
                             namespace: String) throws -> HostServicePaths {
    try HostServicePaths.managed(namespace: namespace, build: key,
                                  base: FileManager.default.temporaryDirectory)
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostLegacyAdoptionTests {
    @Test func waitingLegacySelectionKeepsOriginalEndpointAndCatalogue() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let evidence = MacRegistrationSequence([.enabled])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        #expect(await controller.adoptionState() == .waitingForSafeStop)
        switch await controller.hostSelection() {
        case .legacy(let paths, let catalogue):
            #expect(paths.directory == fixture.sourcePaths.directory)
            #expect(catalogue == fixture.sourceCatalogue)
        default:
            Issue.record("A waiting legacy source must keep its own endpoint")
        }
        try await controller.ensureSelectedHostRunning()
        #expect(legacy.count == 1)
        #expect(managed.count == 0)
        #expect(try await fixture.directory.legacyAdoption() == nil)
    }

    @Test func readySourceKeepsLegacySelectionUntilExplicitAdoption() async throws {
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        #expect(await controller.adoptionState() == .ready)
        switch await controller.hostSelection() {
        case .legacy: break
        default: Issue.record("No adoption row yet means the legacy owner is still selected")
        }
        try await controller.ensureSelectedHostRunning()
        #expect(legacy.count == 1)
        #expect(managed.count == 0)
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
    }

    @Test func registrationRaceDuringMigrationLeavesSourceUntouched() async throws {
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        // The first observation (inspect) is safe; the old desktop registers
        // before adoptStopped's authoritative recheck.
        let evidence = MacRegistrationSequence([.notRegistered, .enabled])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await controller.adoptLegacyAfterSafeStop()
        }
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.hostDirectory.appendingPathComponent("LegacyAdoptions").path))
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    @Test func completedAdoptionNeverReinstallsLegacySingleton() async throws {
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        let adoptedState = try await controller.adoptLegacyAfterSafeStop()
        #expect(adoptedState == .adopted)
        let revision = try await fixture.directory.snapshot().revision
        try await fixture.directory.activate(fixture.published.key, order: nil,
                                             expectedRevision: revision, explicit: true)
        let selection = await controller.hostSelection()
        switch selection {
        case .managed(let runtime, _, let catalogue):
            #expect(runtime.key == fixture.published.key)
            #expect(catalogue == fixture.targetCatalogue())
        default:
            Issue.record("A completed adoption must select the verified managed runtime")
        }
        try await controller.ensureSelectedHostRunning()
        try await controller.ensureSelectedHostRunning()
        #expect(legacy.count == 0)
        #expect(managed.count == 2)

        // An old desktop may still request its top-level agent after adoption.
        // The marker remains authoritative and the manager never selects legacy.
        let postEvidence = MacRegistrationSequence([.enabled])
        let postLegacy = MacCallCounter(), postManaged = MacCallCounter()
        let postController = fixture.controller(evidence: postEvidence,
                                                legacyCalls: postLegacy,
                                                managedCalls: postManaged)
        #expect(await postController.adoptionState() == .adopted)
        try await postController.ensureSelectedHostRunning()
        #expect(postLegacy.count == 0)
        #expect(postManaged.count == 1)

        let target = try SessionStore(directory: fixture.targetCatalogue(), readOnly: true,
                                      managed: true, namespace: fixture.namespace)
        #expect(try target.count() == 2)
        #expect(try target.page().allSatisfy {
            $0.terminal.metadata?.customName?.hasPrefix("Legacy ") == true
        })
        #expect(throws: SessionStoreError.incompatibleSchema) {
            _ = try SessionStore(directory: fixture.sourceCatalogue, readOnly: true)
        }
    }

    @Test func managedSelectionFallbackRefusalRetainsControllerReport() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        #expect(try await controller.adoptLegacyAfterSafeStop() == .adopted)
        let revision = try await fixture.directory.snapshot().revision
        try await fixture.directory.activate(fixture.published.key, order: nil,
                                             expectedRevision: revision, explicit: true)
        let remote = RemoteTerminalHost(
            paths: fixture.managedPaths,
            ensureService: {
                try await BackgroundHostService.ensureRunning(using: controller)
            })
        await #expect(throws: (any Error).self) {
            try await remote.stopIfIdle()
        }
        // Assert the report retained by the controller that performed this
        // refusal. There is no process-wide mirror; the Settings UI reads this
        // controller-owned value through AppModel.
        let report = try #require(await controller.lastReconciliation())
        #expect(report.issues.isEmpty)
        #expect(report.update == nil)
        #expect(report.retirements.isEmpty)
        #expect(legacy.count == 0)
        // Task 11 starts the durably adopted managed target; it never falls
        // back to the legacy singleton.
        #expect(managed.count == 1)
        await remote.disconnect()
    }

    @Test func completedAdoptionSurvivesNormalManagedCatalogueChanges() async throws {
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        let adoptedState = try await controller.adoptLegacyAfterSafeStop()
        #expect(adoptedState == .adopted)
        let revision = try await fixture.directory.snapshot().revision
        try await fixture.directory.activate(fixture.published.key, order: nil,
                                             expectedRevision: revision, explicit: true)
        let target = try SessionStore(directory: fixture.targetCatalogue(), managed: true,
                                      namespace: fixture.namespace, layout: fixture.directory.managedSessionLayout)
        let imported = try #require(try target.page().first)
        for index in 0..<2 {
            try target.save(RetainedSession(
                generation: UUID(),
                terminal: TerminalSession(title: "new managed \(index)", workingDirectory: "/tmp",
                                          harness: .shell, process: .exited(code: 0))))
        }
        try target.remove(id: imported.id)
        #expect(try target.count() == 3)

        #expect(await controller.adoptionState() == .adopted)
        switch await controller.hostSelection() {
        case .managed(let runtime, _, let catalogue):
            #expect(runtime.key == fixture.published.key)
            #expect(catalogue == fixture.targetCatalogue())
        default:
            Issue.record("Normal managed catalogue changes must not revive the legacy singleton")
        }
        try await controller.ensureSelectedHostRunning()
        #expect(legacy.count == 0)
        #expect(managed.count == 1)
    }

    @Test func blockedSourceIsNeverRegisteredOrImported() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let database = fixture.sourceDatabase()
        try macExecuteSQLite(database, "CREATE TABLE unrelated(value TEXT); PRAGMA user_version=999")
        let before = try macSHA256(database)
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        #expect(await controller.adoptionState() == .blocked(.incompatibleSchema))
        switch await controller.hostSelection() {
        case .blocked(.incompatibleSchema): break
        default: Issue.record("An unknown legacy schema must block selection")
        }
        await #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            try await controller.ensureSelectedHostRunning()
        }
        await #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            try await controller.adoptLegacyAfterSafeStop()
        }
        #expect(try macSHA256(database) == before)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.targetCatalogue().path))
    }

    @Test func adoptionAThenBundledBUsesCurrentSelection() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(evidence: evidence, legacyCalls: legacy,
                                            managedCalls: managed)
        #expect(try await controller.adoptLegacyAfterSafeStop() == .adopted)
        let adoption = try #require(try await fixture.directory.legacyAdoption())
        #expect(adoption.target == fixture.published.key)

        // A later bundled build becomes the active selection after the update.
        // Adoption provenance stays immutable at A and must not pin selection.
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let bundledB = try HostBuildKey(rawValue: uuid + uuid)
        let relativeB = "Development/\(fixture.namespace)/Runtimes/\(bundledB.rawValue)/MuxHavenHostRuntime.app"
        let runtimeB = HostRuntimeRecord(
            key: bundledB, hostID: UUID(), namespace: fixture.namespace,
            bundleRelativePath: relativeB, phase: .ready)
        try await fixture.directory.register(runtimeB)
        let beforeActivation = try await fixture.directory.snapshot().revision
        try await fixture.directory.activate(bundledB, order: nil,
                                             expectedRevision: beforeActivation,
                                             explicit: true)

        switch await controller.hostSelection() {
        case .managed(let runtime, _, _):
            #expect(runtime.key == bundledB)
        default:
            Issue.record("A completed adoption must follow the current active selection")
        }
        #expect(try await fixture.directory.legacyAdoption()?.target == fixture.published.key)
    }

    /// A real adoption commits the target `.ready` with no active key. The next
    /// reconnect must activate that candidate before guarded cleanup; otherwise
    /// the cleanup pass is free to retire the only verified target.
    @Test func reconnectActivatesRealAdoptionTargetBeforeCleanup() async throws {
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let retired = MacRetirementLog()
        let generation = UUID()
        // The dependency closures read the published key and the runtime row's
        // own hostID, so adoption may choose that identity after this point.
        let controller = fixture.controller(
            evidence: evidence, legacyCalls: legacy, managedCalls: managed,
            retirement: macRetirementDependencies(
                target: fixture.published, generation: generation,
                paths: fixture.managedPaths,
                directory: fixture.directory, retired: retired),
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1))

        #expect(try await controller.adoptLegacyAfterSafeStop() == .adopted)
        let snapshot = try await fixture.directory.snapshot()
        let targetRuntime = try #require(snapshot.runtimes.first {
            $0.key == fixture.published.key
        })
        #expect(snapshot.active == nil)
        #expect(targetRuntime.phase == .ready)
        try await fixture.directory.publishExecutingGeneration(
            HostReference(hostID: targetRuntime.hostID, generation: generation),
            build: fixture.published.key)

        // Model an older durable owner that is no longer the verified bundled
        // candidate. Cleanup currently sees it as a valid active key, so only
        // activating the adoption target first protects that target.
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let staleKey = try HostBuildKey(rawValue: uuid + uuid)
        try await fixture.directory.register(HostRuntimeRecord(
            key: staleKey, hostID: UUID(), namespace: fixture.namespace,
            bundleRelativePath: "Runtimes/\(staleKey.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready))
        let beforeSelection = try await fixture.directory.snapshot().revision
        try await fixture.directory.activate(
            staleKey,
            order: HostDistributionOrder(channel: HostDeploymentNamespace.production,
                                         major: 0, minor: 1, patch: 18, build: 1),
            expectedRevision: beforeSelection, explicit: true)
        #expect(try await fixture.directory.snapshot().active == staleKey)

        try await BackgroundHostService.ensureRunning(using: controller)

        let completed = try await fixture.directory.snapshot()
        #expect(completed.active == fixture.published.key)
        #expect(completed.runtimes.first {
            $0.key == fixture.published.key
        }?.phase == .active)
        #expect(!retired.contains(fixture.published.key),
                "Cleanup retired the adoption target before activation")
        #expect(legacy.count == 0, "Adoption stays authoritative over the legacy singleton")
        #expect(managed.count == 1)
    }

    /// The already-broken 0.1.19 directory has the adopted target `.retired`
    /// with no active owner. Reopening must restore that exact bundled runtime
    /// from durable adoption provenance and then activate it.
    @Test func reopeningRestoresPrematurelyRetiredAdoptionTarget() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let evidence = MacRegistrationSequence([.notRegistered])
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let retired = MacRetirementLog()
        let generation = UUID()
        let controller = fixture.controller(
            evidence: evidence, legacyCalls: legacy, managedCalls: managed,
            retirement: macRetirementDependencies(
                target: fixture.published, generation: generation,
                paths: fixture.managedPaths,
                directory: fixture.directory, retired: retired),
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1))

        #expect(try await controller.adoptLegacyAfterSafeStop() == .adopted)
        let ready = try #require(try await fixture.directory.snapshot().runtimes.first {
            $0.key == fixture.published.key
        })
        let reference = try await macRetireAdoptedTarget(
            ready, generation: generation, paths: fixture.managedPaths,
            directory: fixture.directory)
        #expect(try await fixture.directory.retirement(reference) != nil)
        #expect(try await fixture.directory.snapshot().active == nil)
        #expect(try await fixture.directory.snapshot().runtimes.first {
            $0.key == fixture.published.key
        }?.phase == .retired)
        // Adoption provenance is still valid; only the active selection is
        // missing and the target phase blocks the ordinary verification path.
        #expect(await controller.adoptionState() == .adopted)

        // Rebuild the controller after the broken state so its verification
        // boundary observes the generation persisted before retirement.
        let restoring = fixture.controller(
            evidence: MacRegistrationSequence([.notRegistered]),
            legacyCalls: legacy, managedCalls: managed,
            retirement: macRetirementDependencies(
                target: fixture.published, generation: generation,
                paths: fixture.managedPaths,
                directory: fixture.directory, retired: retired),
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1),
            managedGeneration: generation)
        try await BackgroundHostService.ensureRunning(using: restoring)

        let completed = try await fixture.directory.snapshot()
        #expect(completed.active == fixture.published.key)
        #expect(completed.runtimes.first {
            $0.key == fixture.published.key
        }?.phase == .active)
        #expect(try await fixture.directory.retirement(reference) == nil,
                "The stale retirement receipt was not cleared with the restored phase")
        #expect(!retired.contains(fixture.published.key))
        #expect(legacy.count == 0)
        #expect(managed.count == 1)
    }

    /// A newer bundled build can be the prematurely retired runtime while the
    /// durable adoption still names an older import. No owner is active, and
    /// the exact bundled publication is authenticated with its completed
    /// retirement record, so reopening restores the bundled build rather than
    /// refusing on adoption provenance.
    @Test func retiredBundledRuntimeRestoresWithDifferentAdoptionProvenance() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let adopted = fixture.controller(
            evidence: MacRegistrationSequence([.notRegistered]),
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter())
        #expect(try await adopted.adoptLegacyAfterSafeStop() == .adopted)

        let bundledKey = try macNewBundledKey()
        let runtime = try await macRegisterBundledRuntime(
            key: bundledKey, namespace: fixture.namespace,
            hostDirectory: fixture.hostDirectory, baseDirectory: fixture.baseDirectory,
            directory: fixture.directory)
        let published = HostPublishedRuntime(
            key: bundledKey, namespace: fixture.namespace,
            bundleRelativePath: runtime.bundleRelativePath,
            bundleURL: fixture.baseDirectory.appendingPathComponent(
                runtime.bundleRelativePath, isDirectory: true))
        let paths = try macManagedPaths(for: bundledKey, namespace: fixture.namespace)
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let retiredGeneration = UUID(), startedGeneration = UUID()
        _ = try await macRetireAdoptedTarget(
            runtime, generation: retiredGeneration, paths: paths,
            directory: fixture.directory)

        #expect(try await fixture.directory.legacyAdoption()?.target
            == fixture.published.key, "Adoption provenance stays on the older import")
        #expect(try await fixture.directory.snapshot().active == nil)
        #expect(try await fixture.directory.snapshot().runtimes.first {
            $0.key == bundledKey
        }?.phase == .retired)

        let retired = MacRetirementLog(), managed = MacCallCounter()
        let legacy = MacCallCounter()
        let controller = HostLifecycleController(
            directory: fixture.directory,
            adoption: LegacyHostAdoption(directory: fixture.directory,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: fixture.sourcePaths, legacyCatalogue: fixture.sourceCatalogue,
            baseDirectory: fixture.baseDirectory,
            targetProvider: { published },
            legacyEnsure: { legacy.increment() },
            managedEnsure: { record, _ in
                guard record.key == bundledKey else {
                    throw HostLifecycleIssue.wrongOwner
                }
                managed.increment()
                try await fixture.directory.publishExecutingGeneration(
                    HostReference(hostID: record.hostID, generation: startedGeneration),
                    build: record.key)
            },
            retirement: macRetirementDependencies(
                target: published, generation: startedGeneration, paths: paths,
                directory: fixture.directory, retired: retired),
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1))

        try await BackgroundHostService.ensureRunning(using: controller)

        let completed = try await fixture.directory.snapshot()
        #expect(completed.active == bundledKey)
        #expect(completed.runtimes.first { $0.key == bundledKey }?.phase == .active)
        #expect(try await fixture.directory.retirement(hostID: runtime.hostID) == nil,
                "The completed retirement record must be consumed by the restore")
        #expect(!retired.contains(bundledKey))
        #expect(legacy.count == 0)
        #expect(managed.count == 1,
                "Activation already started the restored candidate")
        #expect(FileManager.default.fileExists(atPath: published.bundleURL.path))
        #expect(try await fixture.directory.legacyAdoption()?.target
            == fixture.published.key)
    }

    /// A retired phase alone is not restoration authority. The durable
    /// completed retirement record for this exact generation must authenticate;
    /// a missing record keeps the row retired and never starts the runtime.
    @Test func retiredBundledRuntimeWithoutRetirementRecordIsRefused() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let adopted = fixture.controller(
            evidence: MacRegistrationSequence([.notRegistered]),
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter())
        #expect(try await adopted.adoptLegacyAfterSafeStop() == .adopted)

        let bundledKey = try macNewBundledKey()
        let runtime = try await macRegisterBundledRuntime(
            key: bundledKey, namespace: fixture.namespace,
            hostDirectory: fixture.hostDirectory, baseDirectory: fixture.baseDirectory,
            directory: fixture.directory)
        let published = HostPublishedRuntime(
            key: bundledKey, namespace: fixture.namespace,
            bundleRelativePath: runtime.bundleRelativePath,
            bundleURL: fixture.baseDirectory.appendingPathComponent(
                runtime.bundleRelativePath, isDirectory: true))
        let paths = try macManagedPaths(for: bundledKey, namespace: fixture.namespace)
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        _ = try await macRetireAdoptedTarget(
            runtime, generation: UUID(), paths: paths, directory: fixture.directory)
        try macExecuteSQLite(
            fixture.hostDirectory.appendingPathComponent("directory.sqlite"),
            "DELETE FROM retirements WHERE host_id = '\(runtime.hostID.uuidString)'")
        #expect(try await fixture.directory.retirement(hostID: runtime.hostID) == nil)

        let managed = MacCallCounter()
        let controller = HostLifecycleController(
            directory: fixture.directory,
            adoption: LegacyHostAdoption(directory: fixture.directory,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: fixture.sourcePaths, legacyCatalogue: fixture.sourceCatalogue,
            baseDirectory: fixture.baseDirectory,
            targetProvider: { published },
            legacyEnsure: {},
            managedEnsure: { record, _ in
                managed.increment()
                try await fixture.directory.publishExecutingGeneration(
                    HostReference(hostID: record.hostID, generation: UUID()),
                    build: record.key)
            },
            retirement: macRetirementDependencies(
                target: published, generation: UUID(), paths: paths,
                directory: fixture.directory, retired: MacRetirementLog()),
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1))

        let activation = await controller.activateBundledCandidate()
        if case .failed = activation {
            // The missing completed record is not restoration authority.
        } else {
            Issue.record("A missing retirement record must refuse restoration: \(activation)")
        }
        #expect(try await fixture.directory.snapshot().runtimes.first {
            $0.key == bundledKey
        }?.phase == .retired)
        #expect(managed.count == 0)
    }

    /// Retirement holds the original instance lock through unregister/delete.
    /// A restore that observes the same retired row must refuse while that lock
    /// is held, preserve the retired state and executing generation, and only
    /// then restore with a freshly published generation.
    @Test func inFlightRetirementRefusesBundledRestoreUntilLockReleased() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let adopted = fixture.controller(
            evidence: MacRegistrationSequence([.notRegistered]),
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter())
        #expect(try await adopted.adoptLegacyAfterSafeStop() == .adopted)

        let bundledKey = try macNewBundledKey()
        let runtime = try await macRegisterBundledRuntime(
            key: bundledKey, namespace: fixture.namespace,
            hostDirectory: fixture.hostDirectory, baseDirectory: fixture.baseDirectory,
            directory: fixture.directory)
        let published = HostPublishedRuntime(
            key: bundledKey, namespace: fixture.namespace,
            bundleRelativePath: runtime.bundleRelativePath,
            bundleURL: fixture.baseDirectory.appendingPathComponent(
                runtime.bundleRelativePath, isDirectory: true))
        let paths = try macManagedPaths(for: bundledKey, namespace: fixture.namespace)
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let retiredGeneration = UUID(), startedGeneration = UUID()
        _ = try await macRetireAdoptedTarget(
            runtime, generation: retiredGeneration, paths: paths,
            directory: fixture.directory)

        let retired = MacRetirementLog(), managed = MacCallCounter()
        let controller = HostLifecycleController(
            directory: fixture.directory,
            adoption: LegacyHostAdoption(directory: fixture.directory,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: fixture.sourcePaths, legacyCatalogue: fixture.sourceCatalogue,
            baseDirectory: fixture.baseDirectory,
            targetProvider: { published },
            legacyEnsure: {},
            managedEnsure: { record, _ in
                guard record.key == bundledKey else {
                    throw HostLifecycleIssue.wrongOwner
                }
                managed.increment()
                try await fixture.directory.publishExecutingGeneration(
                    HostReference(hostID: record.hostID, generation: startedGeneration),
                    build: record.key)
            },
            retirement: macRetirementDependencies(
                target: published, generation: startedGeneration, paths: paths,
                directory: fixture.directory, retired: retired),
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1))

        do {
            let inFlight = try HostServiceOwnership.acquireExistingForRetirement(
                paths: paths)
            let activation = await controller.activateBundledCandidate()
            withExtendedLifetime(inFlight) {}
            if case .failed = activation {
                // Refused while the retirement lock is held.
            } else {
                Issue.record("An in-flight retirement must refuse the restore: \(activation)")
            }
        }

        let preserved = try await fixture.directory.snapshot()
        #expect(preserved.active == nil)
        #expect(preserved.runtimes.first { $0.key == bundledKey }?.phase == .retired)
        #expect(try await fixture.directory.retirement(hostID: runtime.hostID) != nil)
        #expect(try await fixture.directory.executingGeneration(build: bundledKey)
            == HostReference(hostID: runtime.hostID, generation: retiredGeneration))
        #expect(managed.count == 0, "A refused restore must not start the runtime")

        try await BackgroundHostService.ensureRunning(using: controller)

        let completed = try await fixture.directory.snapshot()
        #expect(completed.active == bundledKey)
        #expect(completed.runtimes.first { $0.key == bundledKey }?.phase == .active)
        #expect(try await fixture.directory.executingGeneration(build: bundledKey)
            == HostReference(hostID: runtime.hostID, generation: startedGeneration),
                "Activation must use the generation published by the restarted runtime")
        #expect(!retired.contains(bundledKey))
    }

    /// Readiness may start the verified bundled candidate before the directory
    /// refuses the distribution move while an older owner is active. Shared
    /// cleanup must keep that candidate's bundle for the explicit approval or
    /// retry instead of retiring it.
    @Test func refusedActivationKeepsVerifiedBundledCandidate() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let adopted = fixture.controller(
            evidence: MacRegistrationSequence([.notRegistered]),
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter())
        #expect(try await adopted.adoptLegacyAfterSafeStop() == .adopted)

        let activeKey = fixture.published.key
        let activationRevision = try await fixture.directory.snapshot().revision
        try await fixture.directory.activate(
            activeKey,
            order: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1),
            expectedRevision: activationRevision, explicit: true)

        let bundledKey = try macNewBundledKey()
        let runtime = try await macRegisterBundledRuntime(
            key: bundledKey, namespace: fixture.namespace,
            hostDirectory: fixture.hostDirectory, baseDirectory: fixture.baseDirectory,
            directory: fixture.directory)
        let published = HostPublishedRuntime(
            key: bundledKey, namespace: fixture.namespace,
            bundleRelativePath: runtime.bundleRelativePath,
            bundleURL: fixture.baseDirectory.appendingPathComponent(
                runtime.bundleRelativePath, isDirectory: true))
        let paths = try macManagedPaths(for: bundledKey, namespace: fixture.namespace)
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let managedGeneration = UUID(), activeGeneration = UUID()
        let retired = MacRetirementLog(), managed = MacCallCounter()
        let legacy = MacCallCounter()

        let controller = HostLifecycleController(
            directory: fixture.directory,
            adoption: LegacyHostAdoption(directory: fixture.directory,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: fixture.sourcePaths, legacyCatalogue: fixture.sourceCatalogue,
            baseDirectory: fixture.baseDirectory,
            targetProvider: { published },
            legacyEnsure: { legacy.increment() },
            managedEnsure: { record, _ in
                managed.increment()
                let generation = record.key == bundledKey
                    ? managedGeneration : activeGeneration
                try await fixture.directory.publishExecutingGeneration(
                    HostReference(hostID: record.hostID, generation: generation),
                    build: record.key)
            },
            retirement: macRetirementDependencies(
                target: published, generation: managedGeneration, paths: paths,
                directory: fixture.directory, retired: retired,
                additionalTargets: [
                    activeKey: (fixture.published, activeGeneration,
                                fixture.managedPaths)
                ]),
            // Older than the active owner's durable high-water mark, so the real
            // distribution guard refuses the move after readiness has started
            // the candidate.
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 18, build: 1))

        let activation = await controller.activateBundledCandidate()
        #expect(activation == .failed(bundledKey, .unsupported))
        #expect(managed.count == 1, "Readiness started the verified candidate")

        try await BackgroundHostService.ensureRunning(using: controller)

        let completed = try await fixture.directory.snapshot()
        #expect(completed.active == activeKey)
        #expect(completed.runtimes.first { $0.key == bundledKey }?.phase == .ready)
        #expect(!retired.contains(bundledKey),
                "The verified bundled candidate was retired by shared cleanup")
        #expect(FileManager.default.fileExists(atPath: published.bundleURL.path))
        #expect(legacy.count == 0)
    }

    /// Retirement admission needs a read-only selected-target validation. A
    /// retained claimed review whose target runtime is missing must block the
    /// connection before candidate activation changes the active selection;
    /// the cleanup pass still re-reads the same protection set afterwards.
    @Test func retainedMissingReviewTargetBlocksBeforeActivation() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let adopted = fixture.controller(
            evidence: MacRegistrationSequence([.notRegistered]),
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter())
        #expect(try await adopted.adoptLegacyAfterSafeStop() == .adopted)

        let activeKey = fixture.published.key
        let activationRevision = try await fixture.directory.snapshot().revision
        try await fixture.directory.activate(
            activeKey,
            order: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 19, build: 1),
            expectedRevision: activationRevision, explicit: true)

        let bundledKey = try macNewBundledKey()
        let runtime = try await macRegisterBundledRuntime(
            key: bundledKey, namespace: fixture.namespace,
            hostDirectory: fixture.hostDirectory, baseDirectory: fixture.baseDirectory,
            directory: fixture.directory)
        let published = HostPublishedRuntime(
            key: bundledKey, namespace: fixture.namespace,
            bundleRelativePath: runtime.bundleRelativePath,
            bundleURL: fixture.baseDirectory.appendingPathComponent(
                runtime.bundleRelativePath, isDirectory: true))
        let paths = try macManagedPaths(for: bundledKey, namespace: fixture.namespace)
        defer { try? FileManager.default.removeItem(at: paths.directory) }
        let reviewGeneration = UUID()
        try await fixture.directory.publishExecutingGeneration(
            HostReference(hostID: runtime.hostID, generation: reviewGeneration),
            build: bundledKey)
        let review = try await fixture.directory.reviewMaintenance(
            target: bundledKey,
            targetHost: HostReference(hostID: runtime.hostID,
                                      generation: reviewGeneration),
            publication: try macPublicationIdentity(published))
        _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
        _ = try await fixture.directory.revokeMaintenance(review.id)
        try macExecuteSQLite(
            fixture.hostDirectory.appendingPathComponent("directory.sqlite"),
            "DELETE FROM runtimes WHERE key = '\(bundledKey.rawValue)'")
        await #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try await fixture.directory.selectedMaintenanceTarget()
        }

        let managed = MacCallCounter(), legacy = MacCallCounter()
        let controller = HostLifecycleController(
            directory: fixture.directory,
            adoption: LegacyHostAdoption(directory: fixture.directory,
                                          registrationEvidence: { .notRegistered }),
            legacyPaths: fixture.sourcePaths, legacyCatalogue: fixture.sourceCatalogue,
            baseDirectory: fixture.baseDirectory,
            targetProvider: { published },
            legacyEnsure: { legacy.increment() },
            managedEnsure: { record, _ in
                managed.increment()
                try await fixture.directory.publishExecutingGeneration(
                    HostReference(hostID: record.hostID, generation: UUID()),
                    build: record.key)
            },
            retirement: macRetirementDependencies(
                target: published, generation: UUID(), paths: paths,
                directory: fixture.directory, retired: MacRetirementLog()),
            distributionOrder: HostDistributionOrder(
                channel: HostDeploymentNamespace.production,
                major: 0, minor: 1, patch: 20, build: 1))

        // The direct activation surface used by AppModel must make the same
        // pre-admission refusal, not only the connection reconciliation.
        let directActivation = await controller.activateBundledCandidate()
        if case .failed = directActivation {
            // Blocked before publication or readiness.
        } else {
            Issue.record("A missing review target must refuse activation: \(directActivation)")
        }
        #expect(managed.count == 0)

        await #expect(throws: (any Error).self) {
            try await BackgroundHostService.ensureRunning(using: controller)
        }

        let completed = try await fixture.directory.snapshot()
        #expect(completed.active == activeKey,
                "Candidate activation ran after the blocking review validation")
        #expect(completed.runtimes.contains { $0.key == bundledKey } == false)
        #expect(managed.count == 0, "No candidate was started before the refusal")
        #expect(legacy.count == 0)
        let report = try #require(await controller.lastReconciliation())
        #expect(report.issues.contains(.incompatibleSchema))
    }

    /// An ordinary non-adopted candidate must stay a candidate when activation
    /// is not admitted. With no active owner, the guarded cleanup pass must not
    /// retire anything at all.
    @Test func nonAdoptedCandidateSurvivesReconnectWithoutRetirement() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let candidate = HostRuntimeRecord(
            key: fixture.published.key, hostID: UUID(), namespace: fixture.namespace,
            bundleRelativePath: fixture.published.bundleRelativePath, phase: .ready)
        try await fixture.directory.register(candidate)
        #expect(try await fixture.directory.snapshot().active == nil)

        let legacy = MacCallCounter(), managed = MacCallCounter()
        let retired = MacRetirementLog()
        let generation = UUID()
        try await fixture.directory.publishExecutingGeneration(
            HostReference(hostID: candidate.hostID, generation: generation),
            build: candidate.key)
        let controller = fixture.controller(
            evidence: MacRegistrationSequence([.notRegistered]),
            legacyCalls: legacy, managedCalls: managed,
            retirement: macRetirementDependencies(
                target: fixture.published, generation: generation,
                paths: fixture.managedPaths,
                directory: fixture.directory, retired: retired))
        #expect(await controller.activateBundledCandidate() == .skipped)

        try await BackgroundHostService.ensureRunning(using: controller)

        let completed = try await fixture.directory.snapshot()
        #expect(completed.active == nil)
        #expect(completed.runtimes.first {
            $0.key == fixture.published.key
        }?.phase == .ready)
        #expect(!retired.contains(fixture.published.key))
        #expect(legacy.count == 1, "The pre-adoption legacy owner is still selected")
        #expect(managed.count == 0)
    }

    /// Design §8: the one "Adopt Legacy Host…" action owns the explicit safe
    /// stop. An idle source must be stopped through the existing RPC, its
    /// instance lock must be positively released, and only then may adoption
    /// run. The legacy ensure boundary must remain untouched throughout.
    @Test @MainActor func idleLegacyAdoptionStopsBeforeConfirmingLockReleaseAndAdopting() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle)
        try service.start()
        defer { _ = service.stopAndJoin() }
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .held)

        let evidence = MacRegistrationBox(.notRegistered)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(eventLog: serviceEvents,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()
        #expect(model.hostRuntimeSettings.adoption == .legacyWaiting(
            namespace: fixture.namespace, socket: fixture.sourcePaths.socket,
            catalogue: fixture.sourceCatalogue))

        await model.adoptLegacyHost()

        #expect(service.hasBoundary(.stopRequest),
                "The existing adopt action never asked the idle legacy Host to stop")
        #expect(Array(serviceEvents.snapshot().suffix(2)) == ["validate", "unregister"])
        #expect(service.recordedBoundaries() == [.stopRequest, .lockReleased])
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .available,
                "Adoption must wait for the old instance lock, not just the socket reply")
        #expect(model.hostAdoptionProblem == nil)
        #expect(model.hostRuntimeSettings.adoption == .adopted)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// A busy legacy Host refuses the idle stop. The action must not unregister
    /// it, end any PTY, or record an adoption row while the source is alive.
    @Test @MainActor func busyLegacyAdoptionRefusesWithoutUnregistrationOrTermination() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .busy)
        try service.start()
        defer { _ = service.stopAndJoin() }

        let evidence = MacRegistrationBox(.enabled)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(eventLog: serviceEvents,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        #expect(service.hasBoundary(.stopRequest),
                "A busy source must still be observed through the idle-stop RPC")
        #expect(!service.hasBoundary(.lockReleased))
        #expect(!service.hasBoundary(.terminate), "The action must never terminate a PTY")
        #expect(serviceEvents.snapshot().isEmpty,
                "A busy refusal must not validate or unregister the legacy service")
        #expect(MacLegacyBusyCopy.copies.contains(model.hostAdoptionProblem ?? ""),
                "A busy refusal must state that the legacy Host still has running terminals")
        #expect(model.hostAdoptionProblem != Strings.hostUpgradeFailed,
                "A busy refusal must not show the terminal-upgrade fallback")
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .held)
        #expect(evidence.read() == .enabled)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// The pre-upgrade temporary endpoint must never mask a new durable writer.
    /// The controller resolves the actual source once per operation; a busy
    /// durable Host is stopped/refused and the idle temporary endpoint is not
    /// adopted behind its back.
    @Test @MainActor func busyDurableLegacyHostIsNotBypassedByThePreUpgradeEndpoint() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        // The old install left its original lock behind, unlocked.
        var previousOwner: HostServiceOwnership? = try HostServiceOwnership(
            paths: fixture.sourcePaths)
        previousOwner = nil

        let durableBase = fixture.root.appendingPathComponent("Durable", isDirectory: true)
        try FileManager.default.createDirectory(
            at: durableBase, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let durable = try HostServicePaths(namespace: fixture.namespace, base: durableBase)
        let service = MacLegacyRPCService(paths: durable, mode: .busy,
                                          companions: [fixture.sourcePaths])
        try service.start()
        defer { _ = service.stopAndJoin() }
        let endpoints = HostServiceEndpoints(primary: durable,
                                             companions: [fixture.sourcePaths])

        let evidence = MacRegistrationBox(.enabled)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(eventLog: serviceEvents,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(
            registrationEvidence: { evidence.read() },
            legacyCalls: legacy, managedCalls: managed,
            legacyService: serviceProbe.boundary(),
            legacyEndpoints: { endpoints })
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        #expect(service.hasBoundary(.stopRequest),
                "Adoption must address the actual durable writer, not the idle pre-upgrade lock")
        #expect(!service.hasBoundary(.lockReleased))
        #expect(serviceEvents.snapshot().isEmpty,
                "A busy durable refusal must not validate or unregister the legacy service")
        #expect(MacLegacyBusyCopy.copies.contains(model.hostAdoptionProblem ?? ""),
                "The durable busy refusal must report the running-terminal prerequisite")
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .held,
                "A busy durable Host must retain its pre-upgrade guard")
        #expect(HostServiceOwnership.lockState(paths: durable) == .held)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// A held durable endpoint that has not listened yet is still the actual
    /// source: adoption must not fall back to the idle pre-upgrade endpoint.
    @Test @MainActor func unlisteningDurableLegacyHostIsNotBypassed() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        var previousOwner: HostServiceOwnership? = try HostServiceOwnership(
            paths: fixture.sourcePaths)
        previousOwner = nil

        let durableBase = fixture.root.appendingPathComponent("Durable", isDirectory: true)
        try FileManager.default.createDirectory(
            at: durableBase, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let durable = try HostServicePaths(namespace: fixture.namespace, base: durableBase)
        let holder = try HostServiceOwnership(paths: durable)
        defer { withExtendedLifetime(holder) {} }
        #expect(!FileManager.default.fileExists(atPath: durable.socket.path))
        let endpoints = HostServiceEndpoints(primary: durable,
                                             companions: [fixture.sourcePaths])

        let evidence = MacRegistrationBox(.notRegistered)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(eventLog: serviceEvents,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(
            registrationEvidence: { evidence.read() },
            legacyCalls: legacy, managedCalls: managed,
            legacyService: serviceProbe.boundary(),
            legacyEndpoints: { endpoints })
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        #expect(serviceEvents.snapshot().isEmpty,
                "A held but unlistening durable source must not validate or unregister")
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .available,
                "The idle pre-upgrade endpoint must not be adopted as a fallback")
        #expect(HostServiceOwnership.lockState(paths: durable) == .held)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// P2 regression: a busy legacy Host must report the actual prerequisite
    /// (end its terminals and retry), not the generic upgrade fallback. Both
    /// localized tables must carry that exact message.
    @Test @MainActor func busyLegacyAdoptionReportsThatRunningTerminalsMustEnd() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .busy)
        try service.start()
        defer { _ = service.stopAndJoin() }

        let evidence = MacRegistrationBox(.enabled)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(eventLog: serviceEvents,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        let problem = try #require(model.hostAdoptionProblem)
        #expect(MacLegacyBusyCopy.copies.contains(problem),
                "Busy adoption reported a fallback instead of the running-terminal reason: \(problem)")
        #expect(problem != Strings.hostUpgradeFailed,
                "Busy adoption must not use the terminal-upgrade failure fallback")
        let english = try macLocalizationTable("en")
        let chinese = try macLocalizationTable("zh-Hans")
        #expect(english[MacLegacyBusyCopy.english] == MacLegacyBusyCopy.english,
                "The English busy-adoption message is missing from the localized table")
        #expect(chinese[MacLegacyBusyCopy.english] == MacLegacyBusyCopy.simplifiedChinese,
                "The zh-Hans busy-adoption message is missing or changed")
        #expect(serviceEvents.snapshot().isEmpty,
                "A busy refusal must not validate or unregister the legacy service")
        #expect(!service.hasBoundary(.terminate), "The action must never terminate a PTY")
        #expect(try await fixture.directory.legacyAdoption() == nil)
    }

    /// Once the idle-stop request is in flight, a normal reconnection must not
    /// run legacy registration or kickstart. The pause is controlled by the
    /// fake legacy process, not a sleep-based race.
    @Test @MainActor func adoptionInFlightBlocksLegacyEnsureUntilStopCompletes() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let gate = MacAdoptionGate()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .gated,
                                          gate: gate)
        try service.start()
        defer { gate.release(); _ = service.stopAndJoin() }

        let evidence = MacRegistrationBox(.notRegistered)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(eventLog: serviceEvents,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        let adoption = Task { await model.adoptLegacyHost() }
        #expect(await service.waitForBoundary(.stopRequest),
                "Adoption never reached the idle-stop boundary")
        #expect(!service.hasBoundary(.lockReleased))
        #expect(try await fixture.directory.legacyAdoption() == nil)

        // This is the production reconnection/start path. It must refuse while
        // the explicit stop/unregister sequence is incomplete.
        await #expect(throws: (any Error).self) {
            try await BackgroundHostService.ensureRunning(using: controller)
        }
        #expect(legacy.count == 0,
                "A reconnect resurrected the legacy singleton between stop and adoption")

        gate.release()
        await adoption.value

        #expect(model.hostAdoptionProblem == nil)
        #expect(service.hasBoundary(.lockReleased))
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(legacy.count == 0)
    }

    /// A service state that still needs approval after the process exited must
    /// leave the source untouched, show a visible problem, and record no
    /// adoption row.
    @Test @MainActor func legacyAdoptionKeepsSourceWhenServiceApprovalIsRequired() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        let gate = MacAdoptionGate()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .gated,
                                          gate: gate)
        try service.start()
        defer { gate.release(); _ = service.stopAndJoin() }

        let evidence = MacRegistrationBox(.enabled)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(
            eventLog: serviceEvents, registration: evidence,
            behavior: .status(.requiresApproval))
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        let adoption = Task { await model.adoptLegacyHost() }
        #expect(await service.waitForBoundary(.stopRequest),
                "Adoption never reached the idle-stop boundary")
        gate.release()
        await adoption.value

        #expect(service.hasBoundary(.lockReleased))
        #expect(!service.hasBoundary(.terminate))
        #expect(serviceEvents.snapshot() == ["validate", "unregister"])
        #expect(model.hostAdoptionProblem != nil)
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(evidence.read() == .enabled)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// One registered, idle source must complete the whole §8 order in one
    /// action: stop RPC, actual lock release, bundle validation, unregistration,
    /// then the existing adoption transaction.
    @Test @MainActor func registeredIdleAdoptionRunsStopLockReleaseValidateUnregisterThenAdoption() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let eventLog = MacAdoptionEventLog()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle,
                                          eventLog: eventLog)
        try service.start()
        defer { _ = service.stopAndJoin() }
        let evidence = MacRegistrationBox(.enabled)
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        #expect(eventLog.snapshot()
                == ["stop-request", "lock-released", "validate", "unregister"])
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .available)
        #expect(evidence.read() == .notRegistered)
        #expect(model.hostAdoptionProblem == nil)
        #expect(model.hostRuntimeSettings.adoption == .adopted)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// v0.1.15 replies `.ok` before its 100 ms onIdleStop/exit path and does not
    /// release the instance lock at RPC acknowledgement. The action must keep
    /// waiting after the reply and must not unregister while the lock is held.
    @Test @MainActor func adoptionWaitsForActualExitAfterStopAcknowledgementBeforeUnregistering() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let gate = MacAdoptionGate()
        let eventLog = MacAdoptionEventLog()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths,
                                          mode: .ackBeforeExit, gate: gate,
                                          eventLog: eventLog)
        try service.start()
        defer { gate.release(); _ = service.stopAndJoin() }
        let evidence = MacRegistrationBox(.enabled)
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        let adoption = Task { await model.adoptLegacyHost() }
        #expect(await service.waitForBoundary(.stopAcknowledged))
        #expect(eventLog.snapshot() == ["stop-request", "stop-acknowledged"])
        #expect(!eventLog.snapshot().contains("validate"))
        #expect(!eventLog.snapshot().contains("unregister"))
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .held)
        #expect(try await fixture.directory.legacyAdoption() == nil)

        gate.release()
        await adoption.value

        #expect(eventLog.snapshot()
                == ["stop-request", "stop-acknowledged", "lock-released",
                    "validate", "unregister"])
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .available)
        #expect(model.hostAdoptionProblem == nil)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(legacy.count == 0)
    }

    @Test func durableAdoptionWaitsForGuardWithoutSendingItStopRPC() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let durableBase = fixture.root.appendingPathComponent("Durable", isDirectory: true)
        try FileManager.default.createDirectory(
            at: durableBase, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let durable = try HostServicePaths(namespace: fixture.namespace, base: durableBase)
        let endpoints = HostServiceEndpoints(primary: durable, companions: [fixture.sourcePaths])
        let gate = MacAdoptionGate(), events = MacAdoptionEventLog()
        let service = MacLegacyRPCService(paths: durable, mode: .ackBeforeExit,
                                          gate: gate, eventLog: events,
                                          companions: endpoints.companions)
        try service.start()
        defer { gate.release(); _ = service.stopAndJoin() }
        let registration = MacRegistrationBox(.enabled)
        let boundary = LegacyHostServiceBoundary(
            validateBundle: { _ in
                #expect(HostServiceOwnership.executionState(paths: durable) == .held)
                #expect(HostServiceOwnership.executionState(paths: fixture.sourcePaths) == .held)
                events.append("validate")
            }, unregister: {
                #expect(HostServiceOwnership.executionState(paths: durable) == .held)
                #expect(HostServiceOwnership.executionState(paths: fixture.sourcePaths) == .held)
                events.append("unregister")
                registration.set(.notRegistered)
                return .notRegistered
            })
        let controller = fixture.controller(
            registrationEvidence: { registration.read() },
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter(),
            legacyService: boundary, legacyEndpoints: { endpoints })
        let action = Task { try await controller.adoptLegacyHostSafely() }
        #expect(await service.waitForBoundary(.stopAcknowledged))
        // Keep both locks held beyond the production 100 ms exit delay. The
        // companion has no RPC socket, so addressing it would fail adoption.
        try await Task.sleep(for: .milliseconds(150))
        #expect(events.snapshot() == ["stop-request", "stop-acknowledged"])
        #expect(HostServiceOwnership.executionState(paths: durable) == .held)
        #expect(HostServiceOwnership.executionState(paths: fixture.sourcePaths) == .held)
        #expect(!FileManager.default.fileExists(atPath: fixture.sourcePaths.socket.path))
        gate.release()
        #expect(try await action.value == .adopted)
        #expect(events.snapshot() == ["stop-request", "stop-acknowledged", "lock-released",
                                      "validate", "unregister"])
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
    }

    @Test func adoptionRefusesACompanionThatRemainsHeldAfterSourceExit() async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let companion = try HostServicePaths(namespace: fixture.namespace + ".guard",
                                              base: fixture.root)
        let guardOwner = try HostServiceOwnership(paths: companion)
        defer { withExtendedLifetime(guardOwner) {} }
        let endpoints = HostServiceEndpoints(primary: fixture.sourcePaths, companions: [companion])
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle)
        try service.start()
        defer { _ = service.stopAndJoin() }
        let registration = MacRegistrationBox(.enabled), events = MacAdoptionEventLog()
        let controller = fixture.controller(
            registrationEvidence: { registration.read() },
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter(),
            legacyService: MacLegacyServiceProbe(eventLog: events,
                                                 registration: registration).boundary(),
            legacyEndpoints: { endpoints }, legacyExitWaitTimeout: .milliseconds(200))
        await #expect(throws: HostLifecycleIssue.unavailable) {
            try await controller.adoptLegacyHostSafely()
        }
        #expect(service.recordedBoundaries() == [.stopRequest, .lockReleased])
        #expect(HostServiceOwnership.executionState(paths: companion) == .held)
        #expect(events.snapshot().isEmpty)
        #expect(try await fixture.directory.legacyAdoption() == nil)
    }

    @Test(arguments: [false, true])
    func adoptionNeverRecreatesAMissingSourceLock(safeStop: Bool) async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let originalLock = fixture.sourcePaths.directory.appendingPathComponent("l")
        try FileManager.default.removeItem(at: originalLock)
        let before = try macSHA256(fixture.sourceDatabase())
        let registration = MacRegistrationBox(.notRegistered), events = MacAdoptionEventLog()
        let controller = fixture.controller(
            registrationEvidence: { registration.read() },
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter(),
            legacyService: MacLegacyServiceProbe(eventLog: events,
                                                 registration: registration).boundary())
        await #expect(throws: HostLifecycleIssue.unavailable) {
            if safeStop { return try await controller.adoptLegacyHostSafely() }
            return try await controller.adoptLegacyAfterSafeStop()
        }
        #expect(!FileManager.default.fileExists(atPath: originalLock.path))
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(events.snapshot().isEmpty)
        #expect(try await fixture.directory.legacyAdoption() == nil)
    }

    @Test(arguments: [false, true])
    func adoptionRefusesMissingOrReplacedSourceGeneration(replace: Bool) async throws {
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        let gate = MacAdoptionGate()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .ackBeforeExit,
                                          gate: gate)
        try service.start()
        defer { gate.release(); _ = service.stopAndJoin() }
        let registration = MacRegistrationBox(.enabled), events = MacAdoptionEventLog()
        let controller = fixture.controller(
            registrationEvidence: { registration.read() },
            legacyCalls: MacCallCounter(), managedCalls: MacCallCounter(),
            legacyService: MacLegacyServiceProbe(eventLog: events,
                                                 registration: registration).boundary())
        let action = Task { try await controller.adoptLegacyHostSafely() }
        #expect(await service.waitForBoundary(.stopAcknowledged))
        let originalLock = fixture.sourcePaths.directory.appendingPathComponent("l")
        try FileManager.default.removeItem(at: originalLock)
        if replace {
            try Data().write(to: originalLock)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: originalLock.path)
        }
        gate.release()
        await #expect(throws: HostLifecycleIssue.unavailable) { try await action.value }
        #expect(FileManager.default.fileExists(atPath: originalLock.path) == replace)
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(events.snapshot().isEmpty)
        #expect(try await fixture.directory.legacyAdoption() == nil)
    }

    /// Pausing after the legacy process actually exited but before
    /// unregistration: the action now owns the source instance lock across
    /// validation and unregistration, so an external observation sees it held
    /// while a reconnect that started earlier is still refused by the actor
    /// fence. It cannot ensure/register/kickstart during that window.
    @Test @MainActor func reconnectCannotEnsureBetweenLockReleaseAndUnregistration() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let validateGate = MacAdoptionGate()
        let eventLog = MacAdoptionEventLog()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle,
                                          eventLog: eventLog)
        try service.start()
        defer { validateGate.release(); _ = service.stopAndJoin() }
        let evidence = MacRegistrationBox(.enabled)
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence,
                                                 validateGate: validateGate)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        let adoption = Task { await model.adoptLegacyHost() }
        #expect(await eventLog.waitFor("validate"))
        #expect(eventLog.snapshot()
                == ["stop-request", "lock-released", "validate"])
        // The action now owns the source instance lock itself here; it is not
        // merely observing an unlocked source between validation and
        // unregistration.
        #expect(HostServiceOwnership.lockState(paths: fixture.sourcePaths) == .held)

        await #expect(throws: (any Error).self) {
            try await BackgroundHostService.ensureRunning(using: controller)
        }
        #expect(legacy.count == 0)
        #expect(managed.count == 0)

        validateGate.release()
        await adoption.value

        #expect(eventLog.snapshot()
                == ["stop-request", "lock-released", "validate", "unregister"])
        #expect(model.hostAdoptionProblem == nil)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(legacy.count == 0)
    }

    /// A reconnect that already entered the legacy ensure closure must be
    /// drained before the safe-stop sequence starts. New reconnects see the
    /// in-progress fence, and the action rechecks it after the actor await.
    @Test @MainActor func adoptionDrainsAnAlreadyEnteredLegacyEnsureBeforeStarting() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let ensureGate = MacAdoptionGate()
        let eventLog = MacAdoptionEventLog()
        let evidence = MacRegistrationBox(.notRegistered)
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence)
        let adoption = LegacyHostAdoption(
            directory: fixture.directory,
            registrationEvidence: { evidence.read() })
        let ensureCalls = MacCallCounter()
        let controller = HostLifecycleController(
            directory: fixture.directory,
            adoption: adoption,
            legacyPaths: fixture.sourcePaths,
            legacyCatalogue: fixture.sourceCatalogue,
            baseDirectory: fixture.baseDirectory,
            targetProvider: { fixture.published },
            legacyEnsure: {
                ensureCalls.increment()
                eventLog.append("legacy-ensure-entered")
                try await ensureGate.waitForRelease()
            },
            managedEnsure: { _, _ in },
            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()
        defer { ensureGate.release() }

        let ensureTask = Task { try await controller.ensureSelectedHostRunning() }
        #expect(await eventLog.waitFor("legacy-ensure-entered"))
        let adoptTask = Task { await model.adoptLegacyHost() }

        var sawAdoptionPending = false
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let selection = await controller.hostSelection()
            if case .adoptionPending = selection {
                sawAdoptionPending = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sawAdoptionPending,
                "The adoption fence was not visible while an ensure was in flight")
        #expect(!eventLog.snapshot().contains("validate"))
        #expect(!eventLog.snapshot().contains("unregister"))
        #expect(try await fixture.directory.legacyAdoption() == nil)

        ensureGate.release()
        try await ensureTask.value
        await adoptTask.value

        #expect(eventLog.snapshot()
                == ["legacy-ensure-entered", "validate", "unregister"])
        #expect(ensureCalls.count == 1)
        #expect(model.hostAdoptionProblem == nil)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
    }

    /// An unregister throw or a non-notRegistered result must fail before any
    /// adoption row is written and leave the source catalogue unchanged.
    @Test(arguments: MacUnregisterFailure.allCases)
    @MainActor func legacyUnregisterFailureNeverAdoptsOrTerminates(
        _ failure: MacUnregisterFailure
    ) async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        let eventLog = MacAdoptionEventLog()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle,
                                          eventLog: eventLog)
        try service.start()
        defer { _ = service.stopAndJoin() }
        let evidence = MacRegistrationBox(.enabled)
        let behavior: MacLegacyServiceProbe.UnregisterBehavior
        switch failure {
        case .throwsIssue:
            behavior = .throwsHostIssue(.unavailable)
        case .requiresApproval:
            behavior = .status(.requiresApproval)
        }
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence,
                                                 behavior: behavior)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        #expect(eventLog.snapshot()
                == ["stop-request", "lock-released", "validate", "unregister"])
        #expect(model.hostAdoptionProblem != nil)
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(evidence.read() == .enabled)
        #expect(!service.hasBoundary(.terminate))
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// Cancellation while waiting for the actual exit is a visible failure and
    /// must not unregister or record an adoption.
    @Test @MainActor func cancelledAdoptionShowsProblemAndNeverUnregisters() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        let gate = MacAdoptionGate()
        let eventLog = MacAdoptionEventLog()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths,
                                          mode: .ackBeforeExit, gate: gate,
                                          eventLog: eventLog)
        try service.start()
        defer { gate.release(); _ = service.stopAndJoin() }
        let evidence = MacRegistrationBox(.enabled)
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        let adoption = Task { await model.adoptLegacyHost() }
        #expect(await service.waitForBoundary(.stopAcknowledged))
        adoption.cancel()
        // Assert the exact pre-release log here: the fixture appends
        // `lock-released` only after `gate.release()` returns, so reading
        // the snapshot before release cannot race that append. Releasing
        // afterwards keeps the deferred cleanup deterministic and still
        // lets the cancelled action observe a visible problem below.
        #expect(eventLog.snapshot() == ["stop-request", "stop-acknowledged"])
        gate.release()
        await adoption.value

        #expect(model.hostAdoptionProblem != nil)
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(evidence.read() == .enabled)
        #expect(!service.hasBoundary(.terminate))
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// Bundle validation precedes unregistration. A validation refusal must not
    /// reach the service boundary at all.
    @Test @MainActor func validationFailureStopsBeforeUnregistration() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        let eventLog = MacAdoptionEventLog()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle,
                                          eventLog: eventLog)
        try service.start()
        defer { _ = service.stopAndJoin() }
        let evidence = MacRegistrationBox(.enabled)
        let serviceProbe = MacLegacyServiceProbe(
            eventLog: eventLog, registration: evidence,
            validationFailure: .invalidRuntime)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        #expect(eventLog.snapshot() == ["stop-request", "lock-released", "validate"])
        #expect(!eventLog.snapshot().contains("unregister"))
        #expect(model.hostAdoptionProblem != nil)
        #expect(try macSHA256(fixture.sourceDatabase()) == before)
        #expect(try await fixture.directory.legacyAdoption() == nil)
        #expect(evidence.read() == .enabled)
        #expect(!service.hasBoundary(.terminate))
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// P1 regression: the action must *own* the legacy instance lock from
    /// before bundle validation through the actual service unregistration.
    /// The probe opens a second file description of the same lock; `flock`
    /// refuses it exactly as it would refuse another process while the action
    /// holds the original descriptor.
    @Test @MainActor func adoptionOwnsLegacyLockThroughValidationAndUnregister() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle)
        try service.start()
        defer { _ = service.stopAndJoin() }

        let evidence = MacRegistrationBox(.enabled)
        let eventLog = MacAdoptionEventLog()
        let probe = MacOwnershipProbe(paths: fixture.sourcePaths)
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence,
                                                 lockProbe: probe)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        await model.adoptLegacyHost()

        #expect(eventLog.snapshot() == ["validate", "unregister"],
                "The idle-stop peer records its own boundaries separately")
        #expect(probe.outcome("validate") == .refused("socketExists"),
                "Validation ran without owning the legacy instance lock")
        #expect(probe.outcome("unregister") == .refused("socketExists"),
                "The actual unregister ran without owning the legacy instance lock")
        #expect(model.hostAdoptionProblem == nil)
        #expect(model.hostRuntimeSettings.adoption == .adopted)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(macSourceLockRefusal(fixture.sourcePaths) == nil,
                "The action left the legacy instance lock held after success")
        #expect(!service.hasBoundary(.terminate))
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }

    /// The owned lock must be released after every action outcome, probed by a
    /// real second acquisition only after the action returns. A success adopts
    /// and imports; failures never create an adoption row or end a PTY.
    @Test(arguments: MacLockReleaseMode.allCases)
    @MainActor func adoptionReleasesLegacyLockAfterEveryOutcome(
        _ mode: MacLockReleaseMode
    ) async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        let before = try macSHA256(fixture.sourceDatabase())
        if mode == .success { try await fixture.registerAndActivateTarget() }
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle)
        try service.start()
        defer { _ = service.stopAndJoin() }

        let evidence = MacRegistrationBox(.enabled)
        let eventLog = MacAdoptionEventLog()
        let unregisterGate = mode == .cancelledDuringUnregister ? MacAdoptionGate() : nil
        defer { unregisterGate?.release() }
        let probe = MacOwnershipProbe(paths: fixture.sourcePaths)
        let behavior: MacLegacyServiceProbe.UnregisterBehavior
        switch mode {
        case .success:
            behavior = .status(.notRegistered)
        case .unregisterThrows:
            behavior = .throwsHostIssue(.unavailable)
        case .requiresApproval:
            behavior = .status(.requiresApproval)
        case .cancelledDuringUnregister:
            behavior = .status(.notRegistered)
        }
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence,
                                                 behavior: behavior,
                                                 unregisterGate: unregisterGate,
                                                 lockProbe: probe)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary())
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        if let unregisterGate {
            let adoption = Task { await model.adoptLegacyHost() }
            #expect(await eventLog.waitFor("unregister"),
                    "Adoption never reached the owned unregister boundary")
            #expect(probe.outcome("unregister") == .refused("socketExists"),
                    "Cancellation probe ran without owning the legacy instance lock")
            adoption.cancel()
            unregisterGate.release()
            await adoption.value
        } else {
            await model.adoptLegacyHost()
        }

        #expect(probe.outcome("unregister") == .refused("socketExists"),
                "The service boundary ran without owning the legacy instance lock")
        #expect(macSourceLockRefusal(fixture.sourcePaths) == nil,
                "The action did not release the legacy instance lock after \(mode.rawValue)")
        #expect(!service.hasBoundary(.terminate), "The action must never terminate a PTY")
        #expect(legacy.count == 0, "No legacy ensure may run during adoption")
        #expect(managed.count == 0, "No managed ensure may run during adoption")

        switch mode {
        case .success:
            #expect(model.hostAdoptionProblem == nil)
            #expect(model.hostRuntimeSettings.adoption == .adopted)
            #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
            #expect(try SessionStore(directory: fixture.targetCatalogue(), readOnly: true,
                                     managed: true, namespace: fixture.namespace).count() == 2)
        case .unregisterThrows, .requiresApproval, .cancelledDuringUnregister:
            #expect(model.hostAdoptionProblem != nil)
            #expect(try macSHA256(fixture.sourceDatabase()) == before)
            #expect(try await fixture.directory.legacyAdoption() == nil,
                    "\(mode.rawValue) recorded a bogus adoption row")
        }
    }

    /// While the adoption transaction is paused at a durable archive/sentinel
    /// phase, another acquirer must still be refused; after release the same
    /// action must finish adoption without deadlocking on its own lock.
    @Test(arguments: [LegacyAdoptionPhase.archived, LegacyAdoptionPhase.sentinelPublished])
    @MainActor func adoptionHoldsLockThroughDurableTransactionPhases(
        _ phase: LegacyAdoptionPhase
    ) async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 2)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()
        let service = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .idle)
        try service.start()
        defer { _ = service.stopAndJoin() }

        let gate = MacAdoptionGate()
        defer { gate.release() }
        let evidence = MacRegistrationBox(.enabled)
        let eventLog = MacAdoptionEventLog()
        let phaseBarrier = MacPhaseBarrier(phase: phase, gate: gate, eventLog: eventLog)
        let serviceProbe = MacLegacyServiceProbe(eventLog: eventLog,
                                                 registration: evidence)
        let legacy = MacCallCounter(), managed = MacCallCounter()
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: legacy, managedCalls: managed,
                                            legacyService: serviceProbe.boundary(),
                                            phaseObserver: { phaseBarrier.observe($0) })
        let model = AppModel(host: MacAdoptionModelHost(), isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test",
                                                                          build: "1") },
                             hostLifecycle: controller)
        await model.refreshHostRuntimes()

        let adoption = Task { await model.adoptLegacyHost() }
        #expect(await eventLog.waitFor("phase-\(phase.rawValue)"),
                "Adoption never reached the \(phase.rawValue) transaction phase")
        #expect(macSourceLockRefusal(fixture.sourcePaths) == "socketExists",
                "A third party acquired the lock during the \(phase.rawValue) phase")
        #expect(try await fixture.directory.legacyAdoption()?.phase == phase)

        gate.release()
        await adoption.value

        #expect(model.hostAdoptionProblem == nil,
                "Adoption did not finish after releasing the \(phase.rawValue) barrier")
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)
        #expect(macSourceLockRefusal(fixture.sourcePaths) == nil)
        #expect(legacy.count == 0)
        #expect(managed.count == 0)
    }
    /// Adoption moves an already subscribed production endpoint to the managed
    /// Host. The subscription starts on the legacy endpoint, receives the
    /// managed publication after the durable adoption, and never surfaces a
    /// late old-Host snapshot.
    @Test @MainActor func backgroundSwitchSubscriptionFollowsManagedAdoption() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 1)
        defer { fixture.remove() }
        try await fixture.registerAndActivateTarget()

        let targetStore = try SessionStore(directory: fixture.targetCatalogue(),
                                           readOnly: true, managed: true,
                                           namespace: fixture.namespace)
        let peerInfo = HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "test", build: "1",
                hostBuild: HostBuildIdentity(key: fixture.published.key, inputsSchema: 1)),
            hostID: targetStore.hostID, generation: UUID(),
            openCodeLaunchRevision: 4, openCodeTabAttentionRevision: 1,
            openCodeNativeTabsRevision: 1, openCodeSharedServiceRevision: 1,
            repositoryRevision: 1, worktreeRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1,
            maintenanceRevision: 1)
        let managedPeer = MacManagedPeer(info: peerInfo, rows: [])

        // The legacy endpoint is a controlled socket peer, not a Host
        // implementation. Its `list`/`subscribe` replies use the real wire types.
        let legacyRow = TerminalSession(
            id: TerminalSessionID(), title: "Legacy endpoint",
            workingDirectory: "/tmp", harness: .shell, process: .running)
        let staleRow = TerminalSession(
            id: TerminalSessionID(), title: "Late old Host row",
            workingDirectory: "/tmp", harness: .shell, process: .running)
        let legacyPeer = MacLegacyRPCService(paths: fixture.sourcePaths, mode: .lingering,
                                             catalogueRows: [legacyRow])
        try legacyPeer.start()
        defer { _ = legacyPeer.stopAndJoin() }

        let evidence = MacRegistrationBox(.notRegistered)
        let serviceEvents = MacAdoptionEventLog()
        let serviceProbe = MacLegacyServiceProbe(eventLog: serviceEvents,
                                                 registration: evidence)
        let controller = fixture.controller(registrationEvidence: { evidence.read() },
                                            legacyCalls: MacCallCounter(),
                                            managedCalls: MacCallCounter(),
                                            legacyService: serviceProbe.boundary())
        let facade = MultiplexedTerminalHost(
            directory: fixture.directory, catalogueBase: fixture.root,
            connect: { (record: HostRuntimeRecord) -> any HostLifecyclePeer in
                guard record.key == fixture.published.key else {
                    throw TerminalHostError.notRunning
                }
                return managedPeer
            })
        let legacy = RemoteTerminalHost(paths: fixture.sourcePaths)
        let deployment = HostRuntimeDeployment(baseDirectory: fixture.baseDirectory)
        let switchHost: BackgroundHostSwitch = BackgroundHostSwitch(
            controller: controller,
            facade: facade,
            legacy: legacy,
            bundledSupport: fixture.published.bundleURL,
            deployment: deployment,
            desktopNamespace: fixture.namespace,
            initialLegacySelectionForTesting: true)

        let model = AppModel(host: switchHost, isDemo: false,
                             captureBuildIdentity: { RuntimeBuildIdentity(version: "test", build: "1") },
                             hostLifecycle: controller)
        await model.start()
        defer { Task { try? await model.prepareToQuit(ending: nil) } }

        let subscribed = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < subscribed {
            if model.sessions.contains(where: { $0.id == legacyRow.id }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.sessions.contains { $0.id == legacyRow.id },
                "the existing subscription did not start on the legacy endpoint")

        await model.adoptLegacyHost()
        #expect(model.hostAdoptionProblem == nil)
        #expect(try await fixture.directory.legacyAdoption()?.phase == .adopted)

        let managedRow = TerminalSession(
            id: TerminalSessionID(), title: "Managed endpoint row",
            workingDirectory: "/tmp", harness: .shell, process: .running)
        await managedPeer.publish([managedRow])
        let switched = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < switched {
            if model.sessions.contains(where: { $0.id == managedRow.id }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.sessions.contains { $0.id == managedRow.id },
                "the pre-adoption subscription did not receive the managed Host publication")

        #expect(legacyPeer.publishLateOldHostSnapshot([staleRow]))
        let quiet = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < quiet {
            #expect(!model.sessions.contains { $0.id == staleRow.id },
                    "a late old-Host publication reached the switched subscription")
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.sessions.contains { $0.id == managedRow.id })
        #expect(!model.sessions.contains { $0.id == legacyRow.id },
                "the old endpoint's catalogue must not survive the switch")
    }
}

private actor InterruptedAdoptionTargetService {
    private var server: HostRPCServer?
    private var host: PersistentTerminalHost?

    func start(_ runtime: HostRuntimeRecord, fixture: MacLifecycleFixture) async throws {
        guard server == nil else { return }
        let ownership = try HostServiceOwnership(paths: fixture.managedPaths)
        let store = try SessionStore(directory: fixture.targetCatalogue(), managed: true,
                                     namespace: runtime.namespace, layout: fixture.directory.managedSessionLayout)
        let generation = UUID()
        let policy = ManagedHostPolicy(
            directory: fixture.directory, build: runtime.key,
            reference: HostReference(hostID: runtime.hostID, generation: generation))
        try await policy.publishExecutingGeneration()
        let local = LocalTerminalHost(configuration: HostConfiguration(runtimeBase: fixture.root))
        let host = try PersistentTerminalHost(local: local, store: store,
                                              generation: generation, policy: policy)
        let server = HostRPCServer(host: host, paths: fixture.managedPaths, ownership: ownership,
                                   onIdleStop: { [weak self] in
            Task { await self?.join() }
        })
        try server.start()
        self.host = host
        self.server = server
    }

    func join() async {
        if let host { await host.shutdown() }
        if let server { #expect(await server.stopAndJoinForTesting()) }
        self.server = nil
        self.host = nil
    }
}


@Suite(.timeLimit(.minutes(2)))
struct InterruptedLegacyAdoptionTests {
    @Test @MainActor func reviewAndResumePreserveTheOriginalAdoption() async throws {
        _ = NSApplication.shared
        let fixture = try await MacLifecycleFixture(records: 5)
        defer { fixture.remove() }
        let service = InterruptedAdoptionTargetService()
        let target = fixture.published
        let replacementKey = try HostBuildKey(rawValue: String(repeating: "f", count: 64))
        let replacement = HostPublishedRuntime(
            key: replacementKey, namespace: target.namespace,
            bundleRelativePath: target.bundleRelativePath.replacingOccurrences(
                of: target.key.rawValue, with: replacementKey.rawValue),
            bundleURL: fixture.baseDirectory.appendingPathComponent("NewCandidate.app"))
        let publication = HostVerifiedPublishedRuntime(
            published: target,
            identity: HostRuntimeTreeIdentity(entries: [
                .init(path: "", device: 1, inode: 1, mode: 0o40700, size: 0,
                      modifiedSeconds: 0, modifiedNanoseconds: 0, linkCount: 1)
            ]))
        let dependencies = HostRetirementDependencies(
            peerInfo: { _ in
                let client = RemoteTerminalHost(paths: fixture.managedPaths)
                _ = await client.sessions()
                let info = await client.runtimeInfo()
                await client.disconnect()
                return info
            },
            prepareRetirement: { _, _ in throw HostLifecycleIssue.unsupported },
            endForMaintenance: { _, _ in throw HostLifecycleIssue.unsupported },
            maintenanceStatus: { _, _ in throw HostLifecycleIssue.unsupported },
            published: { runtime in runtime.key == target.key ? publication : nil },
            retireRuntime: { runtime, _ in .deferred(runtime.key, .unavailable) },
            reconcileRetirement: { runtime, _ in .deferred(runtime.key, .unavailable) },
            acquireRestorationGuard: { _ in
                try HostServiceOwnership.acquireExistingForRetirement(
                    paths: fixture.managedPaths)
            })
        func controller(
            publishing: HostPublishedRuntime, calls: MacCallCounter,
            phaseObserver: LegacyHostAdoption.PhaseObserver? = nil
        ) -> HostLifecycleController {
            let adoption = LegacyHostAdoption(
                directory: fixture.directory, registrationEvidence: { .notRegistered },
                targetPaths: { _ in HostServiceEndpoints(primary: fixture.managedPaths, companions: []) },
                phaseObserver: phaseObserver)
            return HostLifecycleController(
                directory: fixture.directory, adoption: adoption, legacyPaths: fixture.sourcePaths,
                legacyCatalogue: fixture.sourceCatalogue, baseDirectory: fixture.baseDirectory,
                managedPaths: { _, _ in fixture.managedPaths },
                targetProvider: { calls.increment(); return publishing },
                legacyEnsure: { Issue.record("The legacy source must stay stopped") },
                managedEnsure: { runtime, _ in
                    guard runtime.key == target.key else { throw HostLifecycleIssue.approvalRequired }
                    try await service.start(runtime, fixture: fixture)
                },
                legacyService: LegacyHostServiceBoundary(validateBundle: { _ in },
                                                         unregister: { .notRegistered }),
                retirement: dependencies,
                distributionOrder: HostDistributionOrder(channel: HostDeploymentNamespace.production,
                                                         major: 0, minor: 1, patch: 18, build: 53))
        }
        do {
            let originalCalls = MacCallCounter()
            let original = controller(publishing: target, calls: originalCalls) { phase in
                if phase == .sentinelPublished { throw MacLifecycleTestError.expected }
            }
            await #expect(throws: HostLifecycleIssue.unavailable) {
                try await original.reviewUpdateAll()
            }
            #expect(originalCalls.count == 0, "A review cannot stage or start before adoption")
            #expect(HostServiceOwnership.lockState(paths: fixture.managedPaths) == .available)
            await service.join()

            await #expect(throws: MacLifecycleTestError.self) {
                try await original.adoptLegacyHostSafely()
            }
            let pending = try #require(try await fixture.directory.legacyAdoption())
            #expect(pending.phase == .sentinelPublished)
            let runtime = try #require(try await fixture.directory.snapshot().runtimes.first)
            try await service.start(runtime, fixture: fixture)
            let executing = try #require(try await fixture.directory.executingGeneration(build: target.key))
            let archivePath = try #require(pending.archiveRelativePath)
            let archiveDirectory = fixture.hostDirectory.appendingPathComponent(archivePath)
            let archiveDB = archiveDirectory.appendingPathComponent("sessions.sqlite")
            let archiveHash = try macSHA256(archiveDB)
            #expect(archiveHash == pending.archiveSHA256)
            let records = try SessionStore(directory: archiveDirectory, readOnly: true).page()
            #expect(records.count == 5)

            let replacementCalls = MacCallCounter()
            let resumed = controller(publishing: replacement, calls: replacementCalls)
            let report = await resumed.reconcileOnConnection()
            #expect(report.issues.isEmpty, "The adoption gate is valid storage")
            #expect(report.retirements.isEmpty, "The adoption target is protected from retirement")

            let wrong = HostReference(hostID: executing.hostID, generation: UUID())
            try await fixture.directory.publishExecutingGeneration(wrong, build: target.key)
            await #expect(throws: HostLifecycleIssue.wrongOwner) {
                try await resumed.adoptLegacyHostSafely()
            }
            #expect(HostServiceOwnership.lockState(paths: fixture.managedPaths) == .held)
            #expect(try await fixture.directory.legacyAdoption()?.phase == .sentinelPublished)
            #expect(try macSHA256(archiveDB) == archiveHash)
            try await fixture.directory.publishExecutingGeneration(executing, build: target.key)
            #expect(replacementCalls.count == 0)

            let bundleFixture = try HostRuntimeDeploymentTests.Fixture(key: replacementKey)
            defer { withExtendedLifetime(bundleFixture) {} }
            let (bundle, deployment) = try bundleFixture.makeInspectableCandidate()
            let info = HostRuntimeInfo(
                buildIdentity: RuntimeBuildIdentity(
                    version: "test", build: "1",
                    hostBuild: HostBuildIdentity(key: target.key, inputsSchema: 1)),
                hostID: runtime.hostID, generation: executing.generation)
            let managedPeer = MacManagedPeer(info: info, rows: [])
            let facade = MultiplexedTerminalHost(
                directory: fixture.directory, catalogueBase: fixture.root,
                connect: { (record: HostRuntimeRecord) -> any HostLifecyclePeer in
                    guard record.key == target.key else { throw HostLifecycleIssue.approvalRequired }
                    return managedPeer
                })
            let switchHost = BackgroundHostSwitch(
                controller: resumed, facade: facade, legacy: MacAdoptionModelHost(),
                bundledSupport: bundle, deployment: deployment, desktopNamespace: fixture.namespace)
            let stream = await switchHost.sessionUpdates()
            #expect(await switchHost.availabilityProblem() == Strings.hostAdoptionPending)
            let catalogues = MacAdoptionEventLog()
            let observer = Task {
                for await rows in stream where Set(rows.map(\.id)) == Set(records.map { $0.terminal.id }) {
                    catalogues.append("imported catalogue")
                }
            }
            defer { observer.cancel() }
            let model = AppModel(host: switchHost, isDemo: false,
                                 captureBuildIdentity: { RuntimeBuildIdentity(version: "test", build: "1") },
                                 hostLifecycle: resumed)
            await model.refreshHostRuntimes()
            #expect(model.hostRuntimeSettings.adoption == .pending)
            #expect(replacementCalls.count == 0)

            await model.adoptLegacyHost()
            #expect(model.hostAdoptionProblem == nil)
            #expect(model.hostRuntimeSettings.adoption == .adopted)
            #expect(model.hostRuntimeSettings.selected?.runtime.key == target.key)
            #expect(model.hostRuntimeSettings.newWorkProblem != nil,
                    "The bundled replacement still requires approval")
            await managedPeer.publish(records.map(\.terminal))
            #expect(await catalogues.waitFor("imported catalogue", timeout: .seconds(5)))

            #expect(try await resumed.adoptLegacyHostSafely() == .adopted)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try macSHA256(archiveDB) == archiveHash)
            let imported = try SessionStore(directory: fixture.targetCatalogue(), readOnly: true,
                                             managed: true, namespace: fixture.namespace)
            #expect(try imported.count() == 5)
            #expect(try imported.legacyImportMarker()?.state == .complete)
            for record in records {
                #expect(try imported.record(id: record.id)?.terminal == record.terminal)
                #expect(try await fixture.directory.route(record.id)?.current.terminalID == record.terminal.id)
            }

            let allocation = HostAllocation(
                id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
                build: target.key, activationRevision: try await fixture.directory.snapshot().revision)
            try await fixture.directory.reserveCreate(allocation)
            #expect(try await fixture.directory.allocation(id: allocation.id)?.allocation == allocation)
            await switchHost.disconnect()
        } catch {
            await service.join()
            throw error
        }
        await service.join()
    }
}
#endif
