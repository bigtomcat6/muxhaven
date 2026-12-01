#if canImport(Darwin)
import CSQLite
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// A synthetic v2 OpenCode release. It answers only the bounded version and
/// database-path probes used by native recovery; no user provider is touched.
private struct SyntheticOpenCodeRelease {
    let directory: URL
    let database: URL
    let executable: URL

    init(version: String, sessionID: String = "ses-root") throws {
        let directory = URL(fileURLWithPath: "/private/tmp/MH-release-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let bin = directory.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let executable = bin.appendingPathComponent("opencode")
        let database = directory.appendingPathComponent("opencode.db")
        var db: OpaquePointer?
        guard sqlite3_open(database.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, """
            CREATE TABLE session_v2(id TEXT PRIMARY KEY, parent_id TEXT, project_id TEXT, directory TEXT);
            INSERT INTO session_v2 VALUES('\(sessionID)',NULL,'project','\(directory.path)');
            """, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        try Data("""
            #!/bin/sh
            if [ "$1" = "--version" ]; then printf '\(version)\\n'; exit 0; fi
            if [ "$1" = "debug" ] && [ "$2" = "paths" ] && [ "$3" = "db" ]; then
              printf '\(database.path)\\n'; exit 0
            fi
            exec /bin/sleep 20
            """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data("export PATH=\"$HOME/bin:/usr/bin:/bin\"\n".utf8)
            .write(to: directory.appendingPathComponent(".zprofile"))
        try Data("export PATH=\"$HOME/bin:/usr/bin:/bin\"\n".utf8)
            .write(to: directory.appendingPathComponent(".zshrc"))
        self.directory = directory
        self.database = database
        self.executable = executable
    }

    func resume(version: String, sessionID: String = "ses-root") -> OpenCodeResumeContext {
        var launch = OpenCodeLaunchContext(workingDirectory: directory.path, home: directory.path)
        launch.profile = .v2_1_4
        launch.reportedVersion = version
        return OpenCodeResumeContext(sessionID: HarnessSessionID(sessionID), launch: launch)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A HostLifecyclePeer fake whose only real behavior is the advertised launch
/// policy and the source review/end/import counters. The coordinator consumes
/// no PTY here; every effect is an explicit fake result.
private actor RevisionGatePeer: HostLifecyclePeer {
    private let key: HostBuildKey
    private let hostID: UUID
    private let generation: UUID
    private var launchRevision: Int
    private let sourceSession: TerminalSession?
    private let context: HostRecreateContext
    private(set) var endCalls = 0
    private(set) var importCalls = 0

    init(key: HostBuildKey, hostID: UUID, generation: UUID, launchRevision: Int,
         sourceSession: TerminalSession? = nil, context: HostRecreateContext) {
        self.key = key
        self.hostID = hostID
        self.generation = generation
        self.launchRevision = launchRevision
        self.sourceSession = sourceSession
        self.context = context
    }

    func setLaunchRevision(_ value: Int) { launchRevision = value }
    func endCallCount() -> Int { endCalls }
    func importCallCount() -> Int { importCalls }

    func runtimeInfo() async -> HostRuntimeInfo? {
        HostRuntimeInfo(
            buildIdentity: RuntimeBuildIdentity(
                version: "fixture", build: "1",
                hostBuild: HostBuildIdentity(key: key, inputsSchema: 1)),
            hostID: hostID, generation: generation,
            openCodeLaunchRevision: launchRevision,
            openCodeSharedServiceRevision: 1,
            repositoryRevision: 1, worktreeRevision: 1,
            openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1,
            surfaceLifecycleRevision: 1)
    }

    func availabilityProblem() async -> String? { nil }
    func sessions() async -> [TerminalSession] { sourceSession.map { [$0] } ?? [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        throw TerminalHostError.notRunning
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment {
        throw TerminalHostError.notRunning
    }
    func detach(_ attachmentID: UUID) async {}
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        throw TerminalHostError.notRunning
    }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        throw TerminalHostError.notRunning
    }
    func terminate(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func forget(_ id: TerminalSessionID) async throws { throw TerminalHostError.notRunning }
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        throw TerminalHostError.notRunning
    }
    func setAppearance(_ appearance: TerminalAppearance) async {}

    func reviewForUpgrade(recordID: SessionRecordID,
                          restoration: HostRestoration?) async throws -> HostRecreateContext {
        context
    }
    func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        endCalls += 1
        return HostSourceEndReceipt(operationID: plan.id, source: plan.route.current,
                                    context: plan.context)
    }
    func importForUpgrade(_ authorization: HostRecreateAuthorization,
                          operationID: UUID) async throws -> HostUpgradeStatus {
        importCalls += 1
        let source: HostedTerminalReference
        switch authorization {
        case .ended(let receipt): source = receipt.source
        case .reviewedRecovery(let review): source = review.route.current
        }
        return HostUpgradeStatus(id: operationID, phase: .committed, source: source,
                                 target: nil, issue: nil)
    }
    func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        throw TerminalHostError.notRunning
    }
    func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        throw TerminalHostError.notRunning
    }
    func endForMaintenance(_ request: HostMaintenanceEndRequest) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.notRunning
    }
    func maintenanceStatus(_ identity: HostMaintenanceEffectIdentity) async throws
        -> HostMaintenanceEffectStatus {
        throw TerminalHostError.notRunning
    }
}

private actor RevisionVersionResolver {
    private var version: String?
    private(set) var specs: [TerminalLaunchSpec] = []

    init(version: String?) { self.version = version }
    func setVersion(_ value: String?) { version = value }
    func resolve(_ spec: TerminalLaunchSpec) -> String? {
        specs.append(spec)
        return version
    }
}

private final class RevisionGateScenario {
    let files: HostDirectoryFixture
    let release: SyntheticOpenCodeRelease
    let directory: HostDirectoryStore
    let sourcePeer: RevisionGatePeer
    let targetPeer: RevisionGatePeer
    let facade: MultiplexedTerminalHost
    let coordinator: HostRecordUpgradeCoordinator
    let route: HostRecordRoute
    let context: HostRecreateContext
    let versionResolver: RevisionVersionResolver

    init(launchRevision: Int, version: String, fresh: Bool = false,
         conversation: Bool = false) async throws {
        let files = try HostDirectoryFixture()
        let release = try SyntheticOpenCodeRelease(version: version)
        let sourceKey = try files.key()
        let targetKey = try files.key()
        let sourceHostID = UUID(), targetHostID = UUID()
        let sourceGeneration = UUID()
        let sourceRuntime = files.runtime(key: sourceKey, hostID: sourceHostID)
        let targetRuntime = files.runtime(key: targetKey, hostID: targetHostID)
        let directory = try files.store()
        try await directory.register(sourceRuntime)
        try await directory.register(targetRuntime)
        try await directory.activate(
            sourceKey, order: files.order(major: 0, minor: 1, patch: 0, build: 1),
            expectedRevision: 0, explicit: true)
        let recordID = SessionRecordID(), terminalID = TerminalSessionID()
        let route = try await files.startedRoute(
            store: directory, runtime: sourceRuntime, recordID: recordID,
            terminalID: terminalID, generation: sourceGeneration).route
        try await directory.activate(
            targetKey, order: files.order(major: 0, minor: 1, patch: 0, build: 2),
            expectedRevision: try await directory.snapshot().revision, explicit: true)
        // Fresh restoration must resolve the next launch, not reuse this old release.
        let resume = release.resume(version: fresh ? "2.2.7" : version)
        let restoration: HostRestoration
        if conversation {
            restoration = .openCodeConversation(try HostConversationRestoration(
                launch: resume.launch, configuration: nil,
                tabs: [resume.sessionID], selected: resume.sessionID))
        } else if fresh {
            restoration = .freshHarness(.opencode, directory: release.directory.path, configuration: nil)
        } else {
            restoration = .openCode(resume)
        }
        let context = HostRecreateContext(
            recordID: recordID,
            metadata: SessionMetadata(customName: "Gate", pinned: true),
            restoration: restoration,
            sourceRevision: route.revision)
        let session = TerminalSession(
            id: terminalID, title: "source", workingDirectory: release.directory.path,
            harness: .opencode, process: .running,
            recordID: recordID,
            openCodeResume: resume, surface: conversation ? .conversation : nil,
            openCodeConversationTabs: conversation ? [resume.sessionID] : nil,
            openCodeConversationSelected: conversation ? resume.sessionID : nil)
        let sourcePeer = RevisionGatePeer(
            key: sourceKey, hostID: sourceHostID, generation: sourceGeneration,
            launchRevision: 5, sourceSession: session, context: context)
        let targetPeer = RevisionGatePeer(
            key: targetKey, hostID: targetHostID, generation: UUID(),
            launchRevision: launchRevision, context: context)
        let facade = MultiplexedTerminalHost(directory: directory,
                                             catalogueBase: files.root) { record in
            if record.key == sourceKey { return sourcePeer }
            if record.key == targetKey { return targetPeer }
            throw TerminalHostError.notRunning
        }
        let versionResolver = RevisionVersionResolver(version: version)
        let coordinator = HostRecordUpgradeCoordinator(
            directory: directory, peers: facade, catalogueBase: files.root,
            resolveOpenCodeVersion: { await versionResolver.resolve($0) })
        self.files = files
        self.release = release
        self.directory = directory
        self.route = route
        self.context = context
        self.sourcePeer = sourcePeer
        self.targetPeer = targetPeer
        self.facade = facade
        self.coordinator = coordinator
        self.versionResolver = versionResolver
    }

    func shutdown() async {
        await facade.disconnect()
        release.remove()
        files.remove()
    }
}

private func coordinatorIssue(_ error: any Error) -> HostLifecycleIssue? {
    if let issue = error as? HostLifecycleIssue { return issue }
    guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
    return HostLifecycleIssue(rawValue: raw)
}

private func throwsCoordinatorIssue(_ issue: HostLifecycleIssue,
                                    _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch {
        return coordinatorIssue(error) == issue
    }
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenCodeHostRevisionGateTests {
    @Test(arguments: [false, true])
    func revision4TargetRejects23ReviewBeforeSourceEnd(fresh: Bool) async throws {
        let scenario = try await RevisionGateScenario(launchRevision: 4, version: "2.3.0", fresh: fresh)
        do {
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await scenario.coordinator.prepare(
                    recordID: scenario.route.recordID,
                    restoration: scenario.context.restoration)
            })
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test(arguments: [false, true])
    func revision5TargetRejects24ReviewBeforeSourceEnd(fresh: Bool) async throws {
        let scenario = try await RevisionGateScenario(launchRevision: 5, version: "2.4.0", fresh: fresh)
        do {
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await scenario.coordinator.prepare(
                    recordID: scenario.route.recordID,
                    restoration: scenario.context.restoration)
            })
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test func revision6TargetRejectsA24ConversationBeforeSourceEnd() async throws {
        let scenario = try await RevisionGateScenario(
            launchRevision: 6, version: "2.4.0", conversation: true)
        do {
            #expect(await throwsCoordinatorIssue(.unsupported) {
                _ = try await scenario.coordinator.prepare(
                    recordID: scenario.route.recordID,
                    restoration: scenario.context.restoration)
            })
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test func targetDowngradeFromSevenBeforeExecuteCannotEndAnUnrestorable24Conversation() async throws {
        let scenario = try await RevisionGateScenario(
            launchRevision: 7, version: "2.4.0", conversation: true)
        do {
            let plan = try await scenario.coordinator.prepare(
                recordID: scenario.route.recordID,
                restoration: scenario.context.restoration)
            await scenario.targetPeer.setLaunchRevision(6)
            #expect(await throwsCoordinatorIssue(.unsupported) {
                _ = try await scenario.coordinator.execute(plan)
            })
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test(arguments: [false, true])
    func targetDowngradeBeforeExecuteCannotEndAnUnrestorableSource(fresh: Bool) async throws {
        let scenario = try await RevisionGateScenario(launchRevision: 5, version: "2.3.0", fresh: fresh)
        do {
            let plan = try await scenario.coordinator.prepare(
                recordID: scenario.route.recordID,
                restoration: scenario.context.restoration)
            await scenario.targetPeer.setLaunchRevision(4)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await scenario.coordinator.execute(plan)
            })
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test func targetDowngradeFromSixBeforeExecuteCannotEndAnUnrestorable24Source() async throws {
        let scenario = try await RevisionGateScenario(launchRevision: 6, version: "2.4.0")
        do {
            let plan = try await scenario.coordinator.prepare(
                recordID: scenario.route.recordID,
                restoration: scenario.context.restoration)
            await scenario.targetPeer.setLaunchRevision(5)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await scenario.coordinator.execute(plan)
            })
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test func freshRuntimeChangeBeforeExecutePreservesSource() async throws {
        let scenario = try await RevisionGateScenario(launchRevision: 4, version: "2.2.7", fresh: true)
        do {
            let plan = try await scenario.coordinator.prepare(
                recordID: scenario.route.recordID, restoration: scenario.context.restoration)
            await scenario.versionResolver.setVersion("2.3.0")
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await scenario.coordinator.execute(plan)
            })
            #expect(await scenario.versionResolver.specs.count == 2)
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test func fresh24RuntimeChangeBeforeExecutePreservesSource() async throws {
        let scenario = try await RevisionGateScenario(launchRevision: 5, version: "2.3.0", fresh: true)
        do {
            let plan = try await scenario.coordinator.prepare(
                recordID: scenario.route.recordID, restoration: scenario.context.restoration)
            await scenario.versionResolver.setVersion("2.4.0")
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await scenario.coordinator.execute(plan)
            })
            #expect(await scenario.versionResolver.specs.count == 2)
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test func unresolvedFreshRuntimePreservesSource() async throws {
        let scenario = try await RevisionGateScenario(launchRevision: 4, version: "2.2.7", fresh: true)
        do {
            await scenario.versionResolver.setVersion(nil)
            #expect(await throwsCoordinatorIssue(.recoveryUnavailable) {
                _ = try await scenario.coordinator.prepare(
                    recordID: scenario.route.recordID, restoration: scenario.context.restoration)
            })
            #expect(await scenario.sourcePeer.endCallCount() == 0)
            #expect(await scenario.targetPeer.importCallCount() == 0)
            #expect(await scenario.sourcePeer.sessions().first?.process.isLive == true)
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    private func assertSupportedTarget(revision: Int, version: String, fresh: Bool) async throws {
        let scenario = try await RevisionGateScenario(launchRevision: revision, version: version, fresh: fresh)
        do {
            let plan = try await scenario.coordinator.prepare(
                recordID: scenario.route.recordID,
                restoration: scenario.context.restoration)
            let status = try await scenario.coordinator.execute(plan)
            #expect(status.phase == .committed)
            #expect(await scenario.sourcePeer.endCallCount() == 1)
            #expect(await scenario.targetPeer.importCallCount() == 1)
            if fresh {
                let specs = await scenario.versionResolver.specs
                #expect(specs.count == 2)
                #expect(specs.allSatisfy {
                    $0.workingDirectory == scenario.release.directory.path
                        && $0.harness == .opencode && $0.startup?.harness == .opencode
                })
            }
        } catch {
            await scenario.shutdown()
            throw error
        }
        await scenario.shutdown()
    }

    @Test(arguments: [false, true])
    func revision4TargetAcceptsA227Recovery(fresh: Bool) async throws {
        try await assertSupportedTarget(revision: 4, version: "2.2.7", fresh: fresh)
    }

    @Test(arguments: [false, true])
    func revision5TargetAcceptsA23Recovery(fresh: Bool) async throws {
        try await assertSupportedTarget(revision: 5, version: "2.3.0", fresh: fresh)
    }

    @Test(arguments: [false, true])
    func revision6TargetAcceptsA24TUIRecovery(fresh: Bool) async throws {
        try await assertSupportedTarget(revision: 6, version: "2.4.0", fresh: fresh)
    }

    @Test func createResolutionReadsTheLaunchShellsActualRelease() async throws {
        let release = try SyntheticOpenCodeRelease(version: "2.4.0")
        defer { release.remove() }
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: release.directory.path)
        spec.startup = HarnessStartup(harness: .opencode)
        spec.environment["HOME"] = release.directory.path
        spec.environment["ZDOTDIR"] = release.directory.path
        spec.environment["PATH"] = release.executable.deletingLastPathComponent().path + ":/usr/bin:/bin"
        let version = await RemoteTerminalHost.resolvedOpenCodeVersion(spec)
        #expect(version == "2.4.0")
    }
}

/// A minimal Host wire peer: it advertises a chosen launch revision and records
/// whether a create/import frame ever crossed the socket.
private final class RevisionWirePeer: @unchecked Sendable {
    let paths: HostServicePaths
    let terminal = TerminalSession(title: "created", workingDirectory: "/tmp",
                                   harness: .opencode, process: .running)
    private let generation = UUID(), hostID = UUID()
    private let launchRevision: Int
    private let lock = NSLock()
    private let listener: Int32
    private var listenerClosed = false
    private var connection: HostSocketConnection?
    private var stopped = false
    private var createFrames = 0
    private var importFrames = 0
    private var createEnvironmentVersions: [String?] = []

    init(launchRevision: Int) throws {
        self.launchRevision = launchRevision
        paths = try HostServicePaths(namespace: "test.revision." + UUID().uuidString,
                                     base: URL(fileURLWithPath: "/private/tmp"))
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw TerminalHostError.notRunning }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.socket.path, 0o600) == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener)
            throw TerminalHostError.notRunning
        }
        Thread.detachNewThread { [self] in
            defer { lock.withLock { Darwin.close(listener); listenerClosed = true } }
            let accepted = accept(listener, nil, nil)
            guard accepted >= 0 else { return }
            let socket = HostSocketConnection(descriptor: accepted, maxReceived: 1_048_576)
            let keep = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                connection = socket
                return true
            }
            guard keep else { socket.close(); return }
            socket.start(onFrame: { [weak self, weak socket] bytes in
                guard let self, let socket else { return }
                do {
                    let request = try JSONDecoder().decode(HostRequest.self, from: bytes)
                    func reply(_ body: HostResponse.Body) throws {
                        try socket.send(HostResponse(id: request.id, generation: self.generation,
                                                     body: body))
                    }
                    switch request.operation {
                    case .hello:
                        try reply(.hello(HostHello(
                            version: HostHello.version, hostID: self.hostID,
                            generation: self.generation,
                            openCodeLaunchRevision: self.launchRevision,
                            repositoryRevision: 1, worktreeRevision: 1,
                            openCodeSharedServiceRevision: 1,
                            openCodeConversationRevision: 1,
                            hostLifecycleRevision: 1, recordTransferRevision: 1,
                            surfaceLifecycleRevision: 1)))
                    case .create(let spec):
                        self.lock.withLock {
                            self.createFrames += 1
                            self.createEnvironmentVersions.append(
                                spec.environment["MUXHAVEN_OPENCODE_RECOVERY_VERSION"])
                        }
                        try reply(.session(self.terminal))
                    case .importForUpgrade(let authorization, let operationID):
                        self.lock.withLock { self.importFrames += 1 }
                        let source: HostedTerminalReference
                        switch authorization {
                        case .ended(let receipt): source = receipt.source
                        case .reviewedRecovery(let review): source = review.route.current
                        }
                        try reply(.upgradeStatus(HostUpgradeStatus(
                            id: operationID, phase: .committed, source: source,
                            target: nil, issue: nil)))
                    default:
                        try reply(.ok)
                    }
                } catch { socket.close() }
            }, onClose: {})
        }
    }

    var createCount: Int { lock.withLock { createFrames } }
    var importCount: Int { lock.withLock { importFrames } }
    var createVersions: [String?] { lock.withLock { createEnvironmentVersions } }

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

@Suite(.serialized, .timeLimit(.minutes(1)))
struct RemoteTerminalHostRevisionGateTests {
    private func freshAuthorization(reviewedRecovery: Bool) -> HostRecreateAuthorization {
        let context = HostRecreateContext(
            recordID: SessionRecordID(), metadata: SessionMetadata(customName: "Fresh"),
            restoration: .freshHarness(.opencode, directory: "/tmp", configuration: nil),
            sourceRevision: 1)
        let source = HostedTerminalReference(
            host: HostReference(hostID: UUID(), generation: UUID()),
            terminalID: TerminalSessionID())
        if reviewedRecovery {
            return .reviewedRecovery(HostRecoveryReview(
                id: UUID(), route: HostRecordRoute(recordID: context.recordID, current: source, revision: 1),
                context: context, observedOwner: source.host, reason: .interrupted))
        }
        return .ended(HostSourceEndReceipt(operationID: UUID(), source: source, context: context))
    }

    @Test(arguments: [false, true])
    func revision4HostNeverReceivesA23FreshImport(reviewedRecovery: Bool) async throws {
        let peer = try RevisionWirePeer(launchRevision: 4)
        defer { peer.stop() }
        let resolver = RevisionVersionResolver(version: "2.3.0")
        let client = RemoteTerminalHost(
            paths: peer.paths, ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { await resolver.resolve($0) })
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.importForUpgrade(
                freshAuthorization(reviewedRecovery: reviewedRecovery), operationID: UUID())
        }
        #expect(await resolver.specs.count == 1)
        #expect(peer.importCount == 0)
        await client.disconnect()
    }

    @Test(arguments: [false, true])
    func revision5HostNeverReceivesA24FreshImport(reviewedRecovery: Bool) async throws {
        let peer = try RevisionWirePeer(launchRevision: 5)
        defer { peer.stop() }
        let resolver = RevisionVersionResolver(version: "2.4.0")
        let client = RemoteTerminalHost(
            paths: peer.paths, ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { await resolver.resolve($0) })
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.importForUpgrade(
                freshAuthorization(reviewedRecovery: reviewedRecovery), operationID: UUID())
        }
        #expect(await resolver.specs.count == 1)
        #expect(peer.importCount == 0)
        await client.disconnect()
    }

    @Test func unresolvedFreshImportIsNotSent() async throws {
        let peer = try RevisionWirePeer(launchRevision: 5)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths, ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in nil })
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)) {
            _ = try await client.importForUpgrade(
                freshAuthorization(reviewedRecovery: false), operationID: UUID())
        }
        #expect(peer.importCount == 0)
        await client.disconnect()
    }

    @Test(arguments: [false, true])
    func supportedFreshImportsStillReachTarget(reviewedRecovery: Bool) async throws {
        for (revision, version) in [(4, "2.2.7"), (5, "2.3.0"), (6, "2.4.0")] {
            let peer = try RevisionWirePeer(launchRevision: revision)
            defer { peer.stop() }
            let resolver = RevisionVersionResolver(version: version)
            let client = RemoteTerminalHost(
                paths: peer.paths, ensureService: { throw TerminalHostError.notRunning },
                resolveOpenCodeVersion: { await resolver.resolve($0) })
            let status = try await client.importForUpgrade(
                freshAuthorization(reviewedRecovery: reviewedRecovery), operationID: UUID())
            #expect(status.phase == .committed)
            #expect(peer.importCount == 1)
            let spec = try #require(await resolver.specs.first)
            #expect(spec.workingDirectory == "/tmp")
            #expect(spec.harness == .opencode && spec.startup?.harness == .opencode)
            await client.disconnect()
        }
    }

    @Test func revision4HostNeverReceivesA23Create() async throws {
        let peer = try RevisionWirePeer(launchRevision: 4)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in "2.3.0" })
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        spec.startup = HarnessStartup(harness: .opencode)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.create(spec)
        }
        #expect(peer.createCount == 0)
        #expect(peer.createVersions.isEmpty)
        await client.disconnect()
    }

    @Test func revision4HostAcceptsA227Create() async throws {
        let peer = try RevisionWirePeer(launchRevision: 4)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in "2.2.7" })
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        spec.startup = HarnessStartup(harness: .opencode)
        let created = try await client.create(spec)
        #expect(created.id == peer.terminal.id)
        #expect(peer.createCount == 1)
        #expect(peer.createVersions == ["2.2.7"])
        await client.disconnect()
    }

    @Test func revision5HostNeverReceivesA24Create() async throws {
        let peer = try RevisionWirePeer(launchRevision: 5)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in "2.4.0" })
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        spec.startup = HarnessStartup(harness: .opencode)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.create(spec)
        }
        #expect(peer.createCount == 0)
        #expect(peer.createVersions.isEmpty)
        await client.disconnect()
    }

    @Test func revision5HostAcceptsA23Create() async throws {
        let peer = try RevisionWirePeer(launchRevision: 5)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in "2.3.0" })
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        spec.startup = HarnessStartup(harness: .opencode)
        let created = try await client.create(spec)
        #expect(created.id == peer.terminal.id)
        #expect(peer.createCount == 1)
        #expect(peer.createVersions == ["2.3.0"])
        await client.disconnect()
    }

    @Test func revision6HostAcceptsA24Create() async throws {
        let peer = try RevisionWirePeer(launchRevision: 6)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning },
            resolveOpenCodeVersion: { _ in "2.4.0" })
        var spec = TerminalLaunchSpec.loginShell(workingDirectory: "/tmp")
        spec.startup = HarnessStartup(harness: .opencode)
        let created = try await client.create(spec)
        #expect(created.id == peer.terminal.id)
        #expect(peer.createCount == 1)
        // Revision 6 predates this build's launch policy, so the resolved release
        // travels with the create for the executing Host to verify before allocation.
        #expect(peer.createVersions == ["2.4.0"])
        await client.disconnect()
    }

    @Test func revision4HostNeverReceivesA23Import() async throws {
        let peer = try RevisionWirePeer(launchRevision: 4)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning })
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.profile = .v2_1_4
        launch.reportedVersion = "2.3.0"
        let context = HostRecreateContext(
            recordID: SessionRecordID(),
            metadata: SessionMetadata(customName: "Import", pinned: true),
            restoration: .openCode(OpenCodeResumeContext(
                sessionID: HarnessSessionID("ses-root"), launch: launch)),
            sourceRevision: 1)
        let receipt = HostSourceEndReceipt(
            operationID: UUID(),
            source: HostedTerminalReference(
                host: HostReference(hostID: UUID(), generation: UUID()),
                terminalID: TerminalSessionID()),
            context: context)
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.importForUpgrade(.ended(receipt), operationID: receipt.operationID)
        }
        #expect(peer.importCount == 0)
        await client.disconnect()
    }

    @Test func revision4HostAcceptsA227Import() async throws {
        let peer = try RevisionWirePeer(launchRevision: 4)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning })
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.profile = .v2_1_4
        launch.reportedVersion = "2.2.7"
        let context = HostRecreateContext(
            recordID: SessionRecordID(),
            metadata: SessionMetadata(customName: "Import", pinned: true),
            restoration: .openCode(OpenCodeResumeContext(
                sessionID: HarnessSessionID("ses-root"), launch: launch)),
            sourceRevision: 1)
        let receipt = HostSourceEndReceipt(
            operationID: UUID(),
            source: HostedTerminalReference(
                host: HostReference(hostID: UUID(), generation: UUID()),
                terminalID: TerminalSessionID()),
            context: context)
        let status = try await client.importForUpgrade(.ended(receipt),
                                                       operationID: receipt.operationID)
        #expect(status.phase == .committed)
        #expect(peer.importCount == 1)
        await client.disconnect()
    }

    private func openCodeReceipt(version: String) -> HostSourceEndReceipt {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.profile = .v2_1_4
        launch.reportedVersion = version
        let context = HostRecreateContext(
            recordID: SessionRecordID(),
            metadata: SessionMetadata(customName: "Import", pinned: true),
            restoration: .openCode(OpenCodeResumeContext(
                sessionID: HarnessSessionID("ses-root"), launch: launch)),
            sourceRevision: 1)
        return HostSourceEndReceipt(
            operationID: UUID(),
            source: HostedTerminalReference(
                host: HostReference(hostID: UUID(), generation: UUID()),
                terminalID: TerminalSessionID()),
            context: context)
    }

    private func conversationReceipt(version: String) throws -> HostSourceEndReceipt {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.profile = .v2_1_4
        launch.reportedVersion = version
        let sessionID = HarnessSessionID("ses-root")
        let restoration = try HostConversationRestoration(
            launch: launch, configuration: nil, tabs: [sessionID], selected: sessionID)
        let operationID = UUID()
        let source = HostedTerminalReference(
            host: HostReference(hostID: UUID(), generation: UUID()),
            terminalID: TerminalSessionID())
        let ticket = OpenCodeServiceTicket(
            hostGeneration: source.host.generation, serviceGeneration: UUID(), leaseID: UUID(),
            launch: OpenCodeServiceLaunch(terminalID: source.terminalID, bridgeID: UUID()))
        let stop = try HostConversationStopReceipt(
            identity: HostConversationStopIdentity(
                recordID: SessionRecordID(), allocationID: UUID(), operationID: operationID,
                terminal: source, ticket: ticket, purpose: .upgrade),
            actionAdmissionClosed: true, ownedWorkQuiesced: true, callbacksFenced: true)
        let context = HostRecreateContext(
            recordID: stop.identity.recordID,
            metadata: SessionMetadata(customName: "Conversation", pinned: true),
            restoration: .openCodeConversation(restoration),
            sourceRevision: 1)
        return HostSourceEndReceipt(
            operationID: operationID, source: source, context: context,
            conversationStop: stop, sourceSurface: .conversation)
    }

    @Test func revision6HostNeverReceivesA24ConversationImport() async throws {
        let peer = try RevisionWirePeer(launchRevision: 6)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning })
        let receipt = try conversationReceipt(version: "2.4.0")
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.importForUpgrade(.ended(receipt), operationID: receipt.operationID)
        }
        #expect(peer.importCount == 0)
        await client.disconnect()
    }

    @Test func revision7HostAcceptsA24ConversationImport() async throws {
        let peer = try RevisionWirePeer(launchRevision: 7)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning })
        let receipt = try conversationReceipt(version: "2.4.0")
        let status = try await client.importForUpgrade(.ended(receipt),
                                                       operationID: receipt.operationID)
        #expect(status.phase == .committed)
        #expect(peer.importCount == 1)
        await client.disconnect()
    }

    @Test func revision5HostNeverReceivesA24Import() async throws {
        let peer = try RevisionWirePeer(launchRevision: 5)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning })
        let receipt = openCodeReceipt(version: "2.4.0")
        await #expect(throws: TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)) {
            _ = try await client.importForUpgrade(.ended(receipt), operationID: receipt.operationID)
        }
        #expect(peer.importCount == 0)
        await client.disconnect()
    }

    @Test func revision5HostAcceptsA23Import() async throws {
        let peer = try RevisionWirePeer(launchRevision: 5)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning })
        let receipt = openCodeReceipt(version: "2.3.0")
        let status = try await client.importForUpgrade(.ended(receipt),
                                                       operationID: receipt.operationID)
        #expect(status.phase == .committed)
        #expect(peer.importCount == 1)
        await client.disconnect()
    }

    @Test func revision6HostAcceptsA24Import() async throws {
        let peer = try RevisionWirePeer(launchRevision: 6)
        defer { peer.stop() }
        let client = RemoteTerminalHost(
            paths: peer.paths,
            ensureService: { throw TerminalHostError.notRunning })
        let receipt = openCodeReceipt(version: "2.4.0")
        let status = try await client.importForUpgrade(.ended(receipt),
                                                       operationID: receipt.operationID)
        #expect(status.phase == .committed)
        #expect(peer.importCount == 1)
        await client.disconnect()
    }
}
#endif
