#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenIngress

public typealias HostPermissionPeerVerifier = @Sendable (Int32) -> Bool

public final class HostRPCServer: @unchecked Sendable {
    private let paths: HostServicePaths
    private let engine: HostRPCEngine
    private let permissionPeerVerifier: HostPermissionPeerVerifier
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var listenerWakeWrite: Int32 = -1
    private var ownership: HostServiceOwnership?
    private var directory: IngressDirectory?
    private var socketIdentity: stat?
    private var workerToken = UUID()
    private var workerFinished = true

    public init(host: PersistentTerminalHost, paths: HostServicePaths, ownership: HostServiceOwnership? = nil,
                deviceAccessEnabled: Bool = true,
                permissionPeerVerifier: @escaping HostPermissionPeerVerifier = { descriptor in
                    HostClaudePermissionPeerTrust.authenticate(descriptor: descriptor)
                },
                onIdleStop: @escaping @Sendable () -> Void = {}) {
        self.paths = paths; self.ownership = ownership
        self.permissionPeerVerifier = permissionPeerVerifier
        engine = HostRPCEngine(host: host, onIdleStop: onIdleStop,
                               deviceAccessEnabled: deviceAccessEnabled)
    }

    init(host: PersistentTerminalHost, paths: HostServicePaths, beforeRepositoryAdmission: @escaping @Sendable () async -> Void,
         afterWorktreeReplyEnqueued: (@Sendable () async -> Void)? = nil,
         afterWorktreeHandlerCleanup: (@Sendable (UUID) -> Void)? = nil,
         attachConversation: (@Sendable (TerminalSessionID) async throws -> OpenCodeConversationAttachment)? = nil,
         deviceAccessEnabled: Bool = true,
         permissionPeerVerifier: @escaping HostPermissionPeerVerifier = { descriptor in
             HostClaudePermissionPeerTrust.authenticate(descriptor: descriptor)
         }) {
        self.paths = paths; ownership = nil
        self.permissionPeerVerifier = permissionPeerVerifier
        engine = HostRPCEngine(host: host, onIdleStop: {}, beforeRepositoryAdmission: beforeRepositoryAdmission,
                               afterWorktreeReplyEnqueued: afterWorktreeReplyEnqueued,
                               afterWorktreeHandlerCleanup: afterWorktreeHandlerCleanup,
                               attachConversation: attachConversation,
                               deviceAccessEnabled: deviceAccessEnabled)
    }

    /// Test seam matching the managed runtime's own host-build.json identity.
    init(host: PersistentTerminalHost, paths: HostServicePaths,
         buildIdentity: RuntimeBuildIdentity, deviceAccessEnabled: Bool = true,
         permissionPeerVerifier: @escaping HostPermissionPeerVerifier = { descriptor in
             HostClaudePermissionPeerTrust.authenticate(descriptor: descriptor)
         }) {
        self.paths = paths; ownership = nil
        self.permissionPeerVerifier = permissionPeerVerifier
        engine = HostRPCEngine(host: host, onIdleStop: {}, buildIdentity: buildIdentity,
                               deviceAccessEnabled: deviceAccessEnabled)
    }

    public func start() throws {
        try lock.withLock {
            guard listener == -1 else { throw StatusIngressError.socketExists }
            let owner = try ownership ?? HostServiceOwnership(paths: paths)
            guard owner.paths.namespace == paths.namespace else { throw StatusIngressError.unsafeDirectory }
            try owner.claimListener()
            let folder = owner.directory
            if let previous = folder.socketInfo("c") {
                guard previous.st_mode & S_IFMT == S_IFSOCK, previous.st_uid == geteuid() else {
                    throw StatusIngressError.unsafeDirectory
                }
                folder.removeSocket("c", identity: previous)
            }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw StatusIngressError.socketFailure(errno) }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var address = try hostSocketAddress(paths.socket)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0, chmod(paths.socket.path, 0o600) == 0, listen(fd, 16) == 0 else {
                Darwin.close(fd); throw StatusIngressError.socketFailure(errno)
            }
            var wake = [Int32](repeating: -1, count: 2)
            guard pipe(&wake) == 0 else { Darwin.close(fd); throw StatusIngressError.socketFailure(errno) }
            for descriptor in [fd] + wake {
                guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
                      fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
                    let failure = errno
                    Darwin.close(fd); Darwin.close(wake[0]); Darwin.close(wake[1])
                    throw StatusIngressError.socketFailure(failure)
                }
            }
            let wakeRead = wake[0], wakeWrite = wake[1]
            directory = folder; socketIdentity = folder.socketInfo("c"); ownership = owner; listener = fd; listenerWakeWrite = wakeWrite
            let token = UUID()
            workerToken = token
            workerFinished = false
            Thread.detachNewThread { [self] in
                defer {
                    lock.withLock {
                        // This worker alone closes listener/wake descriptors. stop writes while
                        // holding the same lock, so it cannot hit a reused FD or a closed reader.
                        Darwin.close(fd); Darwin.close(wakeRead); Darwin.close(wakeWrite)
                        listenerWakeWrite = -1
                        if listener == fd { listener = -1 }
                        if let socketIdentity { folder.removeSocket("c", identity: socketIdentity) }
                        ownership = nil
                        if workerToken == token { workerFinished = true }
                    }
                }
                while lock.withLock({ listener == fd }) {
                    var events = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
                    let ready = poll(&events, 2, -1)
                    if ready < 0 { if errno == EINTR { continue }; break }
                    if events[1].revents != 0 { break }
                    guard lock.withLock({ listener == fd }) else { break }
                    let accepted = accept(fd, nil, nil)
                    if accepted < 0 { if errno == EINTR || errno == EAGAIN { continue }; break }
                    guard lock.withLock({ listener == fd }) else { Darwin.close(accepted); continue }
                    let permissionTrusted = permissionPeerVerifier(accepted)
                    // Darwin accepts inherit the listener's status flags. Framed connections
                    // retain their existing blocking read/write and send-timeout contract.
                    let flags = fcntl(accepted, F_GETFL)
                    guard flags >= 0, fcntl(accepted, F_SETFL, flags & ~O_NONBLOCK) == 0 else { Darwin.close(accepted); continue }
                    let connection = HostSocketConnection(descriptor: accepted, maxReceived: 1_048_576)
                    // The peer capability is minted only from the verified Unix
                    // socket. Client fields never provide owner identity.
                    guard let peer = try? HostPeer.verifiedUnix(
                        descriptor: accepted, connectionID: connection.id) else {
                        connection.close(); continue
                    }
                    Task { await engine.add(connection, peer: peer,
                                            permissionTrusted: permissionTrusted) }
                }
            }
        }
    }

    private func signalStop() {
        lock.withLock {
            if listener >= 0 {
                listener = -1
                // shutdown on a listening Unix socket returns ENOTCONN on macOS and does
                // not wake accept. A private wake pipe releases the worker without polling.
                var byte: UInt8 = 1
                _ = Darwin.write(listenerWakeWrite, &byte, 1)
            }
        }
    }

    public func stop() {
        signalStop()
        Task { await engine.stopConnections() }
    }

    /// Test-only evidence that a client omitted an unsupported request rather
    /// than relying on server-side rejection.
    func deviceAdministrationFrameCountForTesting() async -> Int {
        await engine.deviceAdministrationFrameCount()
    }

    /// Test-only bounded teardown. Production `stop()` intentionally remains
    /// fire-and-forget; fixtures need confirmation that the accept worker closed
    /// its descriptors before they delete the service path.
    func stopAndJoinForTesting(timeout: Duration = .seconds(5)) async -> Bool {
        signalStop()
        await engine.stopConnections()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if lock.withLock({ workerFinished }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { workerFinished }
    }
}

private actor HostRPCEngine {
    final class Client {
        let socket: HostSocketConnection
        let peer: HostPeer
        var hello = false
        var tasks: [UUID: Task<Void, Never>] = [:]
        let repositoryAdmission = RepositoryReadAdmission()
        var repositoryTasks: [UUID: Task<Void, Never>] = [:]
        var worktreeRequests: [UUID: Int] = [:]
        struct Attachment {
            enum Kind { case terminal, conversation }
            let terminal: TerminalSessionID
            let request: UUID
            var sequence: UInt64 = 0
            var tabsRevision: Int?
            var pendingControl: Bool?
            let kind: Kind
        }
        var joining: [UUID: Task<TerminalAttachment, any Error>] = [:]
        var conversationJoining: [UUID: Task<OpenCodeConversationAttachment, any Error>] = [:]
        let permissionWatches = ClaudePermissionWatch.Registry()
        var tabCommands: [UUID: (attachment: UUID, task: Task<Void, any Error>)] = [:]
        var attachments: [UUID: Attachment] = [:]
        let permissionTrusted: Bool
        init(_ socket: HostSocketConnection, peer: HostPeer, permissionTrusted: Bool) {
            self.socket = socket; self.peer = peer
            self.permissionTrusted = permissionTrusted
        }
    }
    private let host: PersistentTerminalHost
    private let attachConversation: @Sendable (TerminalSessionID) async throws -> OpenCodeConversationAttachment
    private let buildIdentity: RuntimeBuildIdentity
    /// Advertised only by a production Host that explicitly adopts the agent
    /// orchestration capability; the `TerminalHost` defaults never opt in.
    private let agentOrchestrationRevision: Int?
    private let onIdleStop: @Sendable () -> Void
    private let access: HostAccessCoordinator
    private let deviceAccessEnabled: Bool
    private var clients: [UUID: Client] = [:]
    private var creates: [UUID: (Date, Task<TerminalSession, any Error>, TerminalLaunchSpec)] = [:]
    private struct RepositoryReadKey: Hashable { let client: UUID; let request: UUID }
    private var repositoryReads: Set<RepositoryReadKey> = []
    private var stopping = false
    private let beforeRepositoryAdmission: (@Sendable () async -> Void)?
    private let afterWorktreeReplyEnqueued: (@Sendable () async -> Void)?
    private let afterWorktreeHandlerCleanup: (@Sendable (UUID) -> Void)?
    private var controlObservationID: UUID?
    private var controlEvents: Task<Void, Never>?
    var deviceAdministrationFrames = 0

    init(host: PersistentTerminalHost, onIdleStop: @escaping @Sendable () -> Void,
         beforeRepositoryAdmission: (@Sendable () async -> Void)? = nil,
         afterWorktreeReplyEnqueued: (@Sendable () async -> Void)? = nil,
         afterWorktreeHandlerCleanup: (@Sendable (UUID) -> Void)? = nil,
         attachConversation: (@Sendable (TerminalSessionID) async throws -> OpenCodeConversationAttachment)? = nil,
         buildIdentity: RuntimeBuildIdentity = .current,
         deviceAccessEnabled: Bool = true) {
        self.beforeRepositoryAdmission = beforeRepositoryAdmission
        self.afterWorktreeReplyEnqueued = afterWorktreeReplyEnqueued
        self.afterWorktreeHandlerCleanup = afterWorktreeHandlerCleanup
        self.host = host; self.onIdleStop = onIdleStop
        self.attachConversation = attachConversation ?? { try await host.attachConversation($0) }
        self.access = host.accessCoordinator
        self.deviceAccessEnabled = deviceAccessEnabled
        self.buildIdentity = buildIdentity
        self.agentOrchestrationRevision = host.agentOrchestrationRevision
    }

    func add(_ connection: HostSocketConnection, peer: HostPeer,
             permissionTrusted: Bool) async {
        guard clients.count < 16, !stopping else {
            connection.close(); await access.disconnect(peer: peer); return
        }
        if controlEvents == nil {
            let observationID = UUID()
            controlObservationID = observationID
            controlEvents = Task { [weak self, access] in
                let stream = await access.changes()
                for await change in stream {
                    guard !Task.isCancelled else { return }
                    await self?.controlChanged(change, observationID: observationID)
                }
                guard !Task.isCancelled else { return }
                await self?.controlObservationEnded(observationID)
            }
        }
        clients[connection.id] = Client(connection, peer: peer,
                                        permissionTrusted: permissionTrusted)
        let beforeRepositoryAdmission = beforeRepositoryAdmission
        let repositoryAdmission = clients[connection.id]!.repositoryAdmission
        let permissionWatches = clients[connection.id]!.permissionWatches
        let generation = host.generation
        connection.start(onFrame: { [weak self, weak connection] bytes in
            guard let connection else { return }
            guard let request = try? JSONDecoder().decode(HostRequest.self, from: bytes) else { connection.close(); return }
            let read = (request.operation.isRepositoryRead || request.operation.isWorktreeMutation) ? repositoryAdmission.register(request.id) : nil
            if case .cancel(let target) = request.operation { repositoryAdmission.cancel(target) }
            let watch: ClaudePermissionWatch?
            if permissionTrusted, request.generation == generation, abs(request.issuedAt.timeIntervalSinceNow) <= 120 {
                switch request.operation {
                case .watchClaudePermission(let terminal, let attachment, let revision)
                    where revision == HostRuntimeInfo.currentClaudePermissionRevision:
                    watch = permissionWatches.open(request.id, terminal: terminal, attachment: attachment)
                case .cancel(let target):
                    watch = permissionWatches.watch(target)
                    watch?.cancel()
                default: watch = nil
                }
            } else { watch = nil }
            let task = Task {
                if request.operation.isRepositoryRead, let beforeRepositoryAdmission { await beforeRepositoryAdmission() }
                await self?.handle(request, client: connection.id, readAdmission: read, permissionWatch: watch)
            }
            if request.operation.isWorktreeMutation { read?.install(task) }
        }, onClose: { [weak self, id = connection.id] in
            repositoryAdmission.cancelAll()
            permissionWatches.close()
            Task { await self?.remove(id) }
        })
        Task { [weak self, id = connection.id] in
            try? await Task.sleep(for: .seconds(5))
            await self?.expireHandshake(id)
        }
    }

    private func controlChanged(_ change: HostAccessCoordinator.ControlChange,
                                observationID: UUID) async {
        guard !stopping, controlObservationID == observationID,
              let client = clients[change.connectionID] else { return }
        if change.controlling, let terminal = client.attachments[change.attachmentID]?.terminal {
            let retired = retireIneligiblePermissionWatches(
                terminal, newClient: client.socket.id,
                newAttachment: change.attachmentID)
            for watch in retired { await host.removeClaudePermissionWatch(watch) }
        } else if !change.controlling {
            cancelTabCommands(client, attachment: change.attachmentID)
            let stale = client.permissionWatches.retire { _, watch in
                watch.attachment == change.attachmentID
            }
            for (request, watch) in stale {
                reply(.failure(.notRunning), to: client, request: request)
                await host.removeClaudePermissionWatch(watch)
            }
        }
        presentation(.control(change.controlling), client: change.connectionID,
                     attachment: change.attachmentID)
    }

    private func cancelControlObservation() {
        controlObservationID = nil
        controlEvents?.cancel(); controlEvents = nil
    }

    private func controlObservationEnded(_ observationID: UUID) async {
        guard !stopping, controlObservationID == observationID else { return }
        cancelControlObservation()
        // A lost control transition cannot be repaired by replay. Reconnect
        // clients so they obtain fresh attachment state; the PTYs stay alive.
        let affected = Array(clients.keys)
        for id in affected { clients[id]?.socket.close() }
        for id in affected { await remove(id) }
    }

    func deviceAdministrationFrameCount() -> Int { deviceAdministrationFrames }

    private func expireHandshake(_ id: UUID) { if let client = clients[id], !client.hello { client.socket.close() } }

    func stopConnections() {
        stopping = true
        cancelControlObservation()
        for client in clients.values { client.socket.close() }
    }

    private func remove(_ id: UUID) async {
        guard let client = clients.removeValue(forKey: id) else { return }
        for watch in client.permissionWatches.retire(where: { _, _ in true }).values {
            await host.removeClaudePermissionWatch(watch)
        }
        for task in client.tasks.values { task.cancel() }
        for task in client.repositoryTasks.values { task.cancel() }
        for id in client.worktreeRequests.keys { await host.cancelWorktreeCreation(id) }
        for task in client.joining.values { task.cancel() }
        for task in client.conversationJoining.values { task.cancel() }
        for command in client.tabCommands.values { command.task.cancel() }
        // The coordinator owns terminal attachment/detach and barrier release.
        // Conversation attachments never enter the network authority.
        for attachment in client.attachments where attachment.value.kind == .conversation {
            await host.detach(attachment.key)
        }
        await access.disconnect(peer: client.peer)
    }

    private func reply(_ body: HostResponse.Body, to client: Client, request: UUID, sequence: UInt64? = nil, snapshot: Bool = false) {
        do { try client.socket.send(HostResponse(id: request, generation: host.generation, sequence: sequence, body: body), snapshot: snapshot) }
        catch {
            if !client.socket.isClosed {
                HostFailureDiagnostics.record("reply.sendFailed", request: request, connection: client.socket.id, generation: host.generation)
            }
            client.socket.close()
        }
    }

    func handle(_ request: HostRequest, client id: UUID, readAdmission: RepositoryReadAdmission.Read?,
                permissionWatch: ClaudePermissionWatch?) async {
        guard let client = clients[id], !stopping else { return }
        // Registered before the admission defer below so it runs after that cleanup. The
        // worktreeRequests decrement is registered later and runs first. When this fires,
        // no repository state owned by this request remains in the handler.
        defer {
            if request.operation.isWorktreeMutation, let afterWorktreeHandlerCleanup {
                afterWorktreeHandlerCleanup(request.id)
            }
        }
        var admissionHandled = false
        defer { if !admissionHandled { client.repositoryAdmission.finish(request.id, read: readAdmission) } }
        do {
            if case .hello(let version) = request.operation {
                guard version == HostHello.version else { throw TerminalHostError.launchFailed("The app and background Host use incompatible protocols") }
                client.hello = true
                let runtime = await host.runtimeInfo()
                reply(.hello(HostHello(version: HostHello.version, hostID: host.hostID, generation: host.generation,
                                      openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
                                      openCodeLaunchRevision: HostRuntimeInfo.currentOpenCodeLaunchRevision,
                                      repositoryRevision: 1, worktreeRevision: 1, openCodeSharedServiceRevision: 1,
                                      openCodeConversationRevision: runtime?.openCodeConversationRevision,
                                      hostLifecycleRevision: host.hostLifecycleRevision,
                                      recordTransferRevision: host.recordTransferRevision,
                                      maintenanceRevision: host.maintenanceRevision,
                                      surfaceLifecycleRevision: runtime?.surfaceLifecycleRevision,
                                      endAndForgetRevision: runtime?.endAndForgetRevision,
                                      claudeRecoveryRevision: runtime?.claudeRecoveryRevision,
                                      claudePermissionRevision: runtime?.claudePermissionRevision,
                                      agentOrchestrationRevision: agentOrchestrationRevision,
                                      agentMessagingRevision: runtime?.agentMessagingRevision,
                                      openCodeAutomationsRevision: runtime?.openCodeAutomationsRevision,
                                      pinnedAutomationDraftRevision: runtime?.pinnedAutomationDraftRevision,
                                      deviceAccessRevision: deviceAccessEnabled ? 1 : nil,
                                      deviceAccessAdministrationRevision: deviceAccessEnabled ? 1 : nil,
                                      buildIdentity: buildIdentity)), to: client, request: request.id)
                return
            }
            if request.operation.isRepositoryRead || request.operation.isWorktreeOperation {
                guard client.hello else { throw RepositoryProblem.invalidRequest }
                guard request.generation == host.generation, abs(request.issuedAt.timeIntervalSinceNow) <= 120 else { throw RepositoryProblem.changed }
            }
            guard client.hello, request.generation == host.generation else { throw TerminalHostError.launchFailed("The background Host generation changed; reconnect before continuing") }
            guard abs(request.issuedAt.timeIntervalSinceNow) <= 120 else { throw TerminalHostError.launchFailed("The Host request expired; review it again") }
            if request.operation.requiresAgentOrchestration {
                guard agentOrchestrationRevision == HostRuntimeInfo.currentAgentOrchestrationRevision else {
                    throw AgentOrchestrationError.unsupported
                }
            }
            if request.operation.requiresSurfaceLifecycle {
                guard host.allowsSurfaceOperations else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
                }
            }
            if request.operation.isLifecycleOperation {
                guard (host.hostLifecycleRevision ?? 0) >= HostRuntimeInfo.currentHostLifecycleRevision,
                      (host.recordTransferRevision ?? 0) >= HostRuntimeInfo.currentRecordTransferRevision else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
                }
            }
            if request.operation.isMaintenanceOperation {
                guard host.maintenanceRevision == HostRuntimeInfo.currentMaintenanceRevision,
                      (host.hostLifecycleRevision ?? 0) >= HostRuntimeInfo.currentHostLifecycleRevision,
                      (host.recordTransferRevision ?? 0) >= HostRuntimeInfo.currentRecordTransferRevision else {
                    throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
                }
            }
            switch request.operation {
            case .hello: break
            case .deviceAdministration(let operation):
                deviceAdministrationFrames += 1
                let owner = try client.peer.localOwner()
                guard deviceAccessEnabled else { throw RemoteControlAccessError.unsupported }
                try await administer(operation, owner: owner, client: client,
                                     request: request.id)
            case .createWorktree(let payload):
                guard let readAdmission, !readAdmission.isCancelled, !Task.isCancelled else { throw RepositoryProblem.cancelled }
                client.worktreeRequests[request.id, default: 0] += 1
                defer {
                    let remaining = (client.worktreeRequests[request.id] ?? 1) - 1
                    if remaining == 0 { client.worktreeRequests.removeValue(forKey: request.id) }
                    else { client.worktreeRequests[request.id] = remaining }
                }
                let worktree = try await host.createWorktree(payload, operationID: request.id)
                // A completed operation ID must be reusable before its reply is observable.
                // Otherwise the next frame registers later and is reported as cancellation
                // instead of reaching the creation cache's payload check.
                client.repositoryAdmission.finish(request.id, read: readAdmission)
                admissionHandled = true
                reply(.worktree(worktree), to: client, request: request.id)
                if let afterWorktreeReplyEnqueued { await afterWorktreeReplyEnqueued() }
            case .repositorySnapshot, .repositoryDiff, .worktrees:
                try startRepositoryRead(request, client: id, admission: readAdmission)
                admissionHandled = true
            case .list:
                reply(.sessions(await host.sessions(), await host.moreHistoryAvailable()), to: client, request: request.id, snapshot: true)
            case .subscribe:
                client.tasks[request.id]?.cancel()
                client.tasks[request.id] = Task { [weak self, host] in
                    for await sessions in await host.sessionUpdates() {
                        guard !Task.isCancelled else { break }
                        await self?.catalogue(sessions, client: id, request: request.id)
                    }
                }
            case .cancel(let target):
                if let permissionWatch {
                    _ = client.permissionWatches.retire { $0 == target && $1 === permissionWatch }
                    await host.removeClaudePermissionWatch(permissionWatch)
                }
                await host.cancelWorktreeCreation(target)
                client.repositoryTasks.removeValue(forKey: target)?.cancel()
                client.tasks.removeValue(forKey: target)?.cancel()
                client.joining.removeValue(forKey: target)?.cancel()
                client.conversationJoining.removeValue(forKey: target)?.cancel()
                client.tabCommands.removeValue(forKey: target)?.task.cancel()
                // A conversation stream canceled after a sequence gap is a read-only
                // release of that attachment. It never Ends the surface.
                let released = client.attachments
                    .filter { $0.value.request == target && $0.value.kind == .conversation }
                    .map(\.key)
                for attachment in released {
                    await dropConversation(attachment, client: id, request: target)
                }
                reply(.ok, to: client, request: request.id)
            case .create(let spec):
                creates = creates.filter { $0.value.0.timeIntervalSinceNow > -120 }
                let task: Task<TerminalSession, any Error>
                if let previous = creates[request.id] {
                    if host.policy != nil {
                        guard previous.2 == spec else {
                            throw TerminalHostError.launchFailed(HostLifecycleIssue.wrongOwner.rawValue)
                        }
                    }
                    task = previous.1
                } else {
                    guard creates.count < 2_048 else { throw TerminalHostError.launchFailed("Too many pending terminal creations") }
                    task = Task { try await host.create(spec, operationID: request.id) }
                    creates[request.id] = (Date(), task, spec)
                }
                do { reply(.session(try await task.value), to: client, request: request.id) }
                catch {
                    // A failed managed cache entry is not durable authority. A retry
                    // asks the Host's operation intent instead of receiving a stale
                    // task. Nonmanaged cache behavior remains unchanged.
                    if host.policy != nil { creates.removeValue(forKey: request.id) }
                    throw error
                }
            case .createAgentMain(let launch, let revision):
                guard revision == HostRuntimeInfo.currentAgentOrchestrationRevision else {
                    throw AgentOrchestrationError.unsupported
                }
                do {
                    let session = try await host.createAgentMain(launch, operationID: request.id)
                    reply(.session(session), to: client, request: request.id)
                } catch let error as AgentOrchestrationError {
                    reply(.agentFailure(error), to: client, request: request.id)
                }
            case .agentCommand(let command, let credential, let revision):
                guard revision == HostRuntimeInfo.currentAgentOrchestrationRevision else {
                    throw AgentOrchestrationError.unsupported
                }
                do {
                    let replyValue = try await host.agentCommand(command, credential: credential, operationID: request.id)
                    reply(.agentCommand(replyValue), to: client, request: request.id, snapshot: true)
                } catch let error as AgentOrchestrationError {
                    reply(.agentFailure(error), to: client, request: request.id)
                }
            case .agentUI(let uiRequest, let revision):
                guard revision == HostRuntimeInfo.currentAgentOrchestrationRevision else {
                    throw AgentOrchestrationError.unsupported
                }
                do {
                    let snapshot = try await host.agentUI(uiRequest)
                    reply(.agentFamily(snapshot), to: client, request: request.id, snapshot: true)
                } catch let error as AgentOrchestrationError {
                    reply(.agentFailure(error), to: client, request: request.id)
                }
            case .createConversation(let payload):
                reply(.session(try await host.createConversation(payload, operationID: request.id)), to: client, request: request.id)
            case .createPinnedAutomationDraft(let directory, let service, let revision):
                guard revision == HostRuntimeInfo.currentPinnedAutomationDraftRevision else {
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
                }
                let created = try await host.createPinnedAutomationDraft(in: directory, service: service, operationID: request.id)
                reply(.session(created), to: client, request: request.id)
            case .recover(let terminal, let configuration, let target, let newConversation):
                reply(.session(try await host.recover(terminal, configuration: configuration, operationID: request.id, target: target, newConversation: newConversation)), to: client, request: request.id)
            case .mutation(let terminal, let mutation):
                try await host.mutateMetadata(terminal, mutation: mutation); reply(.ok, to: client, request: request.id)
            case .metadata(let terminal, let metadata):
                try await host.updateMetadata(terminal, metadata: metadata); reply(.ok, to: client, request: request.id)
            case .attach(let terminal), .attachWithOpenCodeTabs(let terminal, _):
                let revision: Int?
                if case .attachWithOpenCodeTabs(_, let value) = request.operation {
                    guard value == 1 else { throw TerminalHostError.openCodeTabs(.unsupported) }
                    revision = 1
                } else { revision = nil }
                guard client.joining.count < 32 else { throw revision == 1 ? TerminalHostError.openCodeTabs(.unavailable) : HostFailureDiagnostics.notRunning("attach.joinLimit", terminal: terminal, generation: host.generation, count: client.joining.count) }
                let joining = Task { [host] in try await host.attach(terminal, openCodeNativeTabsRevision: revision) }
                client.joining[request.id] = joining
                defer { client.joining.removeValue(forKey: request.id) }
                let attachment = try await joining.value
                guard clients[id] === client else { await host.detach(attachment.id); return }
                let controlling: Bool
                do {
                    // The attachment's owner admission ran above. The control
                    // authority binds this exact attachment, owner generation
                    // and authenticated peer before any input is possible.
                    let target = try await host.remoteControlTerminal(terminal)
                    guard clients[id] === client else { await host.detach(attachment.id); return }
                    controlling = try await access.register(
                        peer: client.peer, terminalID: terminal,
                        attachmentID: attachment.id, target: target)
                    guard clients[id] === client else {
                        await access.detach(peer: client.peer, attachmentID: attachment.id)
                        return
                    }
                } catch {
                    await host.detach(attachment.id)
                    throw error
                }
                client.attachments[attachment.id] = Client.Attachment(
                    terminal: terminal, request: request.id,
                    tabsRevision: revision, kind: .terminal)
                reply(.attachment(attachment.id, controlling), to: client, request: request.id)
                client.tasks[request.id] = Task { [weak self] in
                    var first = true
                    for await update in attachment.updates {
                        guard !Task.isCancelled else { break }
                        await self?.presentation(update, client: id, attachment: attachment.id, snapshot: first)
                        first = false
                    }
                }
            case .watchClaudePermission(let terminal, let attachment, let revision):
                guard revision == HostRuntimeInfo.currentClaudePermissionRevision,
                      client.permissionTrusted, let watch = permissionWatch else { throw TerminalHostError.notRunning }
                guard let info = client.attachments[attachment],
                      info.kind == .terminal, info.terminal == terminal,
                      info.sequence > 0,
                      await access.isControlling(peer: client.peer,
                                                 attachmentID: attachment) else {
                    throw TerminalHostError.launchFailed("This terminal is not an eligible permission viewer")
                }
                guard let epoch = await access.controlEpoch(
                    peer: client.peer, terminalID: terminal,
                    attachmentID: attachment), watch.bindControlEpoch(epoch) else {
                    throw TerminalHostError.notRunning
                }
                let stream = await host.watchClaudePermission(watch)
                var iterator = stream.makeAsyncIterator()
                if let initial = await iterator.next(), watch.activate() {
                    claudePermission(initial, client: client, request: request.id)
                    while let value = await iterator.next(), watch.isLive {
                        claudePermission(value, client: client, request: request.id)
                    }
                }
                if !client.permissionWatches.retire(where: { $0 == request.id && $1 === watch }).isEmpty {
                    reply(.failure(.notRunning), to: client, request: request.id)
                }
                await host.removeClaudePermissionWatch(watch)
            case .answerClaudePermission(let terminal, let attachment, let watchID,
                                          let requestID, let decision, let revision):
                guard revision == HostRuntimeInfo.currentClaudePermissionRevision,
                      client.permissionTrusted else { throw TerminalHostError.notRunning }
                guard let watch = client.permissionWatches.watch(watchID), watch.isLive,
                      watch.terminal == terminal, watch.attachment == attachment else {
                    throw TerminalHostError.notRunning
                }
                // Recheck the current holder and writable synchronized attachment
                // at the reply boundary, not only when the watch was opened.
                guard let info = client.attachments[attachment],
                      info.kind == .terminal, info.terminal == terminal,
                      info.sequence > 0,
                      await access.isControlling(peer: client.peer,
                                                 attachmentID: attachment),
                      watch.controlEpoch != nil else {
                    throw TerminalHostError.launchFailed("This terminal is not an eligible permission viewer")
                }
                try await host.answerClaudePermission(
                    requestID, decision: decision, watch: watch)
                reply(.ok, to: client, request: request.id)
            case .attachConversation(let terminal, let revision):
                // An older App attaching a conversation record must see the existing
                // unavailable behavior, not an unknown error.
                guard revision == 1 else { throw HostFailureDiagnostics.notRunning("attachConversation.revision", terminal: terminal, generation: host.generation) }
                guard client.conversationJoining.count < 32 else { throw HostFailureDiagnostics.notRunning("attachConversation.joinLimit", terminal: terminal, generation: host.generation, count: client.conversationJoining.count) }
                let joining = Task { [attachConversation] in try await attachConversation(terminal) }
                client.conversationJoining[request.id] = joining
                defer { client.conversationJoining.removeValue(forKey: request.id) }
                let attachment = try await joining.value
                guard clients[id] === client else { await host.detach(attachment.id); return }
                let controlling: Bool
                do {
                    controlling = try await access.register(
                        peer: client.peer, terminalID: terminal,
                        attachmentID: attachment.id, target: nil)
                } catch {
                    await host.detach(attachment.id)
                    throw error
                }
                guard clients[id] === client else {
                    await access.detach(peer: client.peer, attachmentID: attachment.id)
                    await host.detach(attachment.id)
                    return
                }
                client.attachments[attachment.id] = Client.Attachment(
                    terminal: terminal, request: request.id, kind: .conversation
                )
                reply(.attachment(attachment.id, controlling), to: client, request: request.id)
                client.tasks[request.id] = Task { [weak self] in
                    var first = true
                    for await update in attachment.updates {
                        guard !Task.isCancelled else { return }
                        if first, case .snapshot = update {} else if first {
                            // The attachment contract promises a full snapshot first.
                            break
                        }
                        await self?.conversation(update, client: id, attachment: attachment.id, snapshot: true)
                        first = false
                    }
                    guard !Task.isCancelled else { return }
                    await self?.dropConversation(attachment.id, client: id, request: request.id,
                                                 producerEnded: true)
                }
            case .detach(let attachment):
                if let info = client.attachments.removeValue(forKey: attachment) {
                    cancelTabCommands(client, attachment: attachment)
                    let staleWatches = client.permissionWatches.retire { _, watch in watch.attachment == attachment }
                    for (watch, value) in staleWatches {
                        reply(.failure(.notRunning), to: client, request: watch)
                        await host.removeClaudePermissionWatch(value)
                    }
                    client.tasks.removeValue(forKey: info.request)?.cancel()
                    await access.detach(peer: client.peer, attachmentID: attachment)
                    if info.kind == .conversation { await host.detach(attachment) }
                }
                reply(.ok, to: client, request: request.id)
            case .conversationAction(let terminal, let attachment, let sequence, let action):
                try await ownsConversation(terminal, attachment: attachment, client: id)
                try await host.performConversationAction(terminal, attachmentID: attachment,
                                                         requestSequence: sequence, action: action)
                reply(.ok, to: client, request: request.id)
            case .conversationToolDetail(let terminal, let session, let messageID, let toolID):
                try await ownsConversationRead(terminal, client: id)
                // A bounded viewport detail may exceed the ordinary message allowance;
                // it is a one-off snapshot-shaped reply, never a persistent stream.
                reply(.conversationToolDetail(try await host.conversationToolDetail(
                    terminal, session: session, messageID: messageID, toolID: toolID
                )), to: client, request: request.id, snapshot: true)
            case .conversationLoadOlder(let terminal, let session):
                try await ownsConversationRead(terminal, client: id)
                try await host.loadOlderConversation(terminal, session: session)
                reply(.ok, to: client, request: request.id)
            case .conversationFiles(let terminal, let query):
                try await ownsConversationRead(terminal, client: id)
                reply(.conversationFiles(try await host.conversationFiles(terminal, query: query)), to: client, request: request.id)
            case .openCodeAutomation(let automation, let revision):
                guard revision == HostRuntimeInfo.currentOpenCodeAutomationsRevision else {
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
                }
                guard await host.runtimeInfo()?.supportsOpenCodeAutomations == true else {
                    reply(.openCodeAutomation(.failure(.unsupportedHost)),
                          to: client, request: request.id)
                    return
                }
                reply(.openCodeAutomation(await host.openCodeAutomation(automation)),
                      to: client, request: request.id, snapshot: true)
            case .switchSurface(let terminal, let target, let attachment, let draft):
                try await ownsSwitch(terminal, attachment: attachment, client: id)
                reply(.session(try await host.switchSurface(terminal, to: target, operationID: request.id, draft: draft)), to: client, request: request.id)
            case .focus(let attachment, let focused):
                guard let info = client.attachments[attachment] else { throw HostFailureDiagnostics.notRunning("focus.binding", connection: id, attachment: attachment, generation: host.generation) }
                try await access.localEvent(peer: client.peer, terminalID: info.terminal,
                                            attachmentID: attachment, event: .focus(focused))
                reply(.ok, to: client, request: request.id)
            case .input(let terminal, let attachment, let data):
                guard data.count <= 65_536 else { throw TerminalHostError.launchFailed("Input exceeds the terminal byte limit") }
                try await access.localEvent(peer: client.peer, terminalID: terminal,
                                            attachmentID: attachment, event: .input(data))
                reply(.ok, to: client, request: request.id)
            case .resize(let terminal, let attachment, let columns, let rows):
                let grid = try TerminalGrid(columns: columns, rows: rows)
                try await access.localEvent(peer: client.peer, terminalID: terminal,
                                            attachmentID: attachment, event: .resize(grid))
                reply(.ok, to: client, request: request.id)
            case .openCodeTabOperation(let terminal, let attachment, let bridge, let layout, let operation):
                try ownsTabs(terminal, attachment: attachment, client: client)
                guard await access.isControlling(peer: client.peer,
                                                  attachmentID: attachment) else {
                    throw TerminalHostError.openCodeTabs(.readOnly)
                }
                cancelTabCommands(client, attachment: attachment)
                guard client.tabCommands.count < 32 else { throw TerminalHostError.openCodeTabs(.unavailable) }
                let task = Task { [host] in
                    try await host.performOpenCodeTabOperation(terminal, attachmentID: attachment, bridgeID: bridge, layoutGeneration: layout, operation: operation)
                }
                client.tabCommands[request.id] = (attachment, task)
                defer { client.tabCommands.removeValue(forKey: request.id) }
                try await task.value
                reply(.ok, to: client, request: request.id)
            case .openCodeTabsPresentation(let terminal, let attachment, let bridge, let layout, let reportSequence, let ready):
                try ownsTabs(terminal, attachment: attachment, client: client)
                try await host.setOpenCodeTabsPresentation(terminal, attachmentID: attachment, bridgeID: bridge,
                    layoutGeneration: layout, reportSequence: reportSequence, ready: ready)
                reply(.ok, to: client, request: request.id)
            case .takeControl(let terminal, let attachment):
                guard client.attachments[attachment]?.terminal == terminal else { throw HostFailureDiagnostics.notRunning("takeControl.binding", connection: id, terminal: terminal, attachment: attachment, generation: host.generation) }
                try await access.takeControl(peer: client.peer, terminalID: terminal,
                                             attachmentID: attachment)
                reply(.ok, to: client, request: request.id)
            case .terminate(let terminal):
                try await host.terminate(terminal); reply(.ok, to: client, request: request.id)
            case .terminateForQuit(let terminals):
                try await host.terminateForQuit(terminals); reply(.ok, to: client, request: request.id)
            case .forget(let terminal):
                try await host.forget(terminal); reply(.ok, to: client, request: request.id)
            case .reviewEndAndForget(let terminal):
                reply(.endAndForgetReview(try await host.reviewEndAndForget(terminal)),
                      to: client, request: request.id)
            case .endAndForget(let review):
                try await host.endAndForget(review); reply(.ok, to: client, request: request.id)
            case .preview(let terminal, let lines):
                reply(.preview(try await host.preview(terminal, lines: lines)), to: client, request: request.id)
            case .appearance(let appearance):
                guard appearance.ansi.count == 16 else { throw TerminalHostError.launchFailed("Invalid terminal palette") }
                await host.setAppearance(appearance); reply(.ok, to: client, request: request.id)
            case .loadMore:
                await host.loadMoreHistory(); reply(.ok, to: client, request: request.id)
            case .stopIfIdle:
                try await host.stopIfIdle(); stopping = true
                reply(.ok, to: client, request: request.id)
                Task { [onIdleStop] in try? await Task.sleep(for: .milliseconds(100)); onIdleStop() }
            case .reviewForUpgrade(let record, let restoration):
                reply(.recreateContext(try await host.reviewForUpgrade(recordID: record,
                                                                       restoration: restoration)),
                      to: client, request: request.id)
            case .endForUpgrade(let plan):
                reply(.sourceEndReceipt(try await host.endForUpgrade(plan)),
                      to: client, request: request.id)
            case .importForUpgrade(let authorization, let operationID):
                reply(.upgradeStatus(try await host.importForUpgrade(authorization,
                                                                     operationID: operationID)),
                      to: client, request: request.id)
            case .upgradeStatus(let operationID):
                reply(.upgradeStatus(try await host.upgradeStatus(operationID)),
                      to: client, request: request.id)
            case .prepareRetirement(let expected):
                let receipt = try await host.prepareRetirement(expected: expected)
                reply(.retirementReceipt(receipt), to: client, request: request.id)
                // The durable receipt is already persisted before the local stop.
                // Exit after the reply, or after a bounded lost-reply path, using
                // the existing service clean-exit callback.
                stopping = true
                Task { [onIdleStop] in try? await Task.sleep(for: .milliseconds(100)); onIdleStop() }
            case .endForMaintenance(let maintenance):
                reply(.maintenanceEffectStatus(
                    try await host.endForMaintenance(maintenance)),
                      to: client, request: request.id)
            case .maintenanceStatus(let identity):
                reply(.maintenanceEffectStatus(
                    try await host.maintenanceStatus(identity)),
                      to: client, request: request.id)
            }
        } catch let error as RemoteControlAccessError {
            // `.controlFailure` is additive and only understood by a client
            // that negotiated device administration. Legacy input/focus/resize/
            // takeControl callers may be an older App, so they keep the
            // existing failure shape and an explicit rejection.
            if case .deviceAdministration = request.operation {
                reply(.controlFailure(error), to: client, request: request.id)
            } else {
                reply(.failure(legacyControlFailure(error)), to: client,
                      request: request.id)
            }
        } catch let error as DeviceAdministrationError {
            // Additive administration refusal. Only the negotiated owner route
            // sends these frames, so the typed body cannot reach an old client.
            if case .deviceAdministration = request.operation {
                reply(.deviceAccessFailure(error), to: client, request: request.id)
            } else {
                reply(.failure(.launchFailed("The background Host operation is unavailable")),
                      to: client, request: request.id)
            }
        } catch {
            if case TerminalHostError.notRunning = error {
                let context = request.operation.failureContext
                HostFailureDiagnostics.record("rpc.failure", operation: context.name, request: request.id,
                                              connection: id, terminal: context.terminal, attachment: context.attachment,
                                              generation: host.generation)
            }
            if case .watchClaudePermission = request.operation, let permissionWatch {
                _ = client.permissionWatches.retire { $0 == request.id && $1 === permissionWatch }
            }
            // Typed local orchestration failures must stay distinguishable from
            // notRunning: a timeout is not success and an older Host is not a crash.
            if let agentError = error as? AgentOrchestrationError {
                reply(.agentFailure(agentError), to: client, request: request.id)
                return
            }
            if request.operation.isWorktreeMutation {
                // The failure reply must not become visible while this request still owns
                // an admission token that a retry with the same operation ID must replace.
                client.repositoryAdmission.finish(request.id, read: readAdmission)
                admissionHandled = true
            }
            if request.operation.isRepositoryRead || request.operation.isWorktreeOperation {
                reply(.repositoryFailure((error as? RepositoryProblem) ?? .gitFailed(exitCode: -EIO)), to: client, request: request.id)
                return
            }
            reply(.failure((error as? TerminalHostError) ?? .launchFailed("The background Host operation could not be completed")), to: client, request: request.id)
        }
    }

    /// A legacy control rejection keeps the response shape older Apps decode.
    /// The additive administration body is reserved for the negotiated path.
    private func legacyControlFailure(_ error: RemoteControlAccessError) -> TerminalHostError {
        switch error {
        case .readOnly, .denied:
            return .launchFailed("This terminal is read-only until local control is reclaimed")
        case .stale, .expired:
            return .notRunning
        case .unsupported, .unavailable, .pending, .capacity, .wrongOwner:
            return .launchFailed("The background Host could not apply this control operation")
        }
    }

    private func startRepositoryRead(_ request: HostRequest, client id: UUID, admission: RepositoryReadAdmission.Read?) throws {
        guard let client = clients[id] else { return }
        guard let admission else { throw RepositoryProblem.busy }
        guard !admission.isCancelled else { throw RepositoryProblem.cancelled }
        let key = RepositoryReadKey(client: id, request: request.id)
        guard repositoryReads.count < 18, !repositoryReads.contains(key),
              client.repositoryTasks[request.id] == nil, client.tasks[request.id] == nil else { throw RepositoryProblem.busy }
        repositoryReads.insert(key)
        let task = Task { [weak self, host] in
            let body: HostResponse.Body
            do {
                switch request.operation {
                case .worktrees(let directory): body = .worktrees(try await host.worktrees(at: directory))
                case .repositorySnapshot(let directory): body = .repositorySnapshot(try await host.repositorySnapshot(at: directory))
                case .repositoryDiff(let directory, let path, let side): body = .repositoryDiff(try await host.repositoryDiff(at: directory, path: path, side: side))
                default: throw RepositoryProblem.invalidRequest
                }
                if Task.isCancelled { throw RepositoryProblem.cancelled }
            } catch {
                let problem = Task.isCancelled ? RepositoryProblem.cancelled : ((error as? RepositoryProblem) ?? .gitFailed(exitCode: -EIO))
                await self?.finishRepositoryRead(.repositoryFailure(problem), key: key, admission: admission)
                return
            }
            await self?.finishRepositoryRead(body, key: key, admission: admission)
        }
        client.repositoryTasks[request.id] = task
        admission.install(task)
    }
    private func finishRepositoryRead(_ body: HostResponse.Body, key: RepositoryReadKey, admission: RepositoryReadAdmission.Read) {
        repositoryReads.remove(key)
        guard let client = clients[key.client] else { return }
        client.repositoryTasks.removeValue(forKey: key.request)
        client.repositoryAdmission.finish(key.request, read: admission)
        var bounded = body
        do {
            let bytes = try JSONEncoder().encode(HostResponse(id: key.request, generation: host.generation, body: body))
            if bytes.count > 524_288 { bounded = .repositoryFailure(.tooLarge) }
        } catch { bounded = .repositoryFailure(.invalidRequest) }
        reply(bounded, to: client, request: key.request) // Ordinary message: never use snapshot allowance.
    }

    private func claudePermission(_ value: ClaudePermissionRequest?, client: Client,
                                  request: UUID) {
        reply(.claudePermission(HostClaudePermissionUpdate(
            version: HostRuntimeInfo.currentClaudePermissionRevision, request: value)),
              to: client, request: request)
    }

    private func retireIneligiblePermissionWatches(_ terminal: TerminalSessionID, newClient: UUID,
                                                    newAttachment: UUID) -> [ClaudePermissionWatch] {
        var retired: [ClaudePermissionWatch] = []
        for client in clients.values {
            let stale = client.permissionWatches.retire { _, watch in
                watch.terminal == terminal && (newClient != client.socket.id || newAttachment != watch.attachment)
            }
            for (request, watch) in stale {
                reply(.failure(.notRunning), to: client, request: request)
                retired.append(watch)
            }
        }
        return retired
    }

    private func ownsTabs(_ terminal: TerminalSessionID, attachment: UUID, client: Client) throws {
        guard let info = client.attachments[attachment], info.terminal == terminal, info.sequence > 0 else { throw TerminalHostError.openCodeTabs(.cancelled) }
        // A PTY attachment must have negotiated the native-tabs revision. A conversation
        // attachment is itself the native surface and has no PTY tab negotiation.
        switch info.kind {
        case .terminal:
            guard info.tabsRevision == 1 else { throw TerminalHostError.openCodeTabs(.unsupported) }
        case .conversation:
            break
        }
    }
    private func cancelTabCommands(_ client: Client, attachment: UUID) {
        for (id, command) in client.tabCommands where command.attachment == attachment {
            client.tabCommands.removeValue(forKey: id)?.task.cancel()
        }
    }

    /// Local Unix owner administration only. Every transition is revalidated by
    /// the exact owner coordinator; no decoded client identity grants authority.
    private func administer(_ operation: DeviceAdministrationOperation,
                            owner: LocalOwnerContext, client: Client,
                            request: UUID) async throws {
        switch operation {
        case .controlStatus:
            reply(.remoteControl(try await access.status(owner: owner)),
                  to: client, request: request, snapshot: true)
        case .approveControl(let id):
            _ = try await access.approve(requestID: id, owner: owner)
            reply(.ok, to: client, request: request)
        case .denyControl(let id):
            try await access.deny(requestID: id, owner: owner)
            reply(.ok, to: client, request: request)
        case .reclaimControl(let terminal):
            try await access.reclaim(terminalID: terminal, owner: owner)
            reply(.ok, to: client, request: request)
        case .lanSharingStatus:
            // Read-only: this must not construct the service, open the namespace
            // inbound store or activate identity. A missing prerequisite is
            // reported as unavailable rather than creating it.
            reply(.lanSharing(await host.lanSharingStatus()),
                  to: client, request: request, snapshot: true)
        case .authorizeLANSharing(let selection):
            // The request generation and verified Unix peer were checked above.
            // The service repeats exact executing-generation, durable policy,
            // live numeric-address and trusted-identity checks before mutating.
            reply(.lanSharing(try await host.authorizeLANSharing(selection)),
                  to: client, request: request)
        }
    }

    /// Conversation mutations and reads require the exact current controller attachment.
    private func ownsConversation(_ terminal: TerminalSessionID, attachment: UUID, client: UUID) async throws {
        guard let info = clients[client]?.attachments[attachment],
              info.kind == .conversation, info.terminal == terminal,
              await access.isControlling(peer: clients[client]!.peer,
                                         attachmentID: attachment) else {
            throw TerminalHostError.launchFailed("This conversation is read-only; take control before continuing")
        }
    }

    /// Task 11 switches either a conversation or a TUI, so a synchronized attachment of
    /// either kind may reach the Host stub. Noncontrollers keep the read-only refusal.
    private func ownsSwitch(_ terminal: TerminalSessionID, attachment: UUID, client: UUID) async throws {
        guard let info = clients[client]?.attachments[attachment],
              info.terminal == terminal,
              info.kind == .terminal || info.kind == .conversation else {
            throw HostFailureDiagnostics.notRunning("ownsSwitch.binding", connection: client, terminal: terminal, attachment: attachment, generation: host.generation)
        }
        guard await access.isControlling(peer: clients[client]!.peer,
                                         attachmentID: attachment) else {
            throw TerminalHostError.launchFailed("This conversation is read-only; take control before continuing")
        }
        guard info.sequence > 0 else { throw HostFailureDiagnostics.notRunning("ownsSwitch.unsynchronized", connection: client, terminal: terminal, attachment: attachment, generation: host.generation, synced: false) }
    }

    /// Reads that have no attachment parameter still require the calling client to
    /// hold control of that conversation, never a stale or foreign grant.
    private func ownsConversationRead(_ terminal: TerminalSessionID, client: UUID) async throws {
        guard let client = clients[client],
              let attachment = await access.controllingAttachment(peer: client.peer,
                                                                  terminalID: terminal),
              let info = client.attachments[attachment],
              info.kind == .conversation, info.terminal == terminal else {
            throw TerminalHostError.launchFailed("This conversation is read-only; take control before continuing")
        }
    }

    private func dropConversation(_ attachment: UUID, client id: UUID, request: UUID,
                                  producerEnded: Bool = false) async {
        guard let client = clients[id], let info = client.attachments[attachment],
              info.kind == .conversation, info.request == request else { return }
        client.attachments.removeValue(forKey: attachment)
        let task = client.tasks.removeValue(forKey: request)
        if !producerEnded { task?.cancel() }
        cancelTabCommands(client, attachment: attachment)
        await access.detach(peer: client.peer, attachmentID: attachment)
        await host.detach(attachment)
        // Revision 1 has no EOF message. The existing failure body tells the
        // conversation reader to discard this request and reattach, not end the surface.
        if producerEnded, clients[id] === client, client.tasks[request] == nil,
           client.conversationJoining[request] == nil {
            reply(.failure(.notRunning), to: client, request: request)
        }
    }

    private func catalogue(_ sessions: [TerminalSession], client id: UUID, request: UUID) async {
        guard let client = clients[id], client.tasks[request] != nil else { return }
        reply(.sessions(sessions, await host.moreHistoryAvailable()), to: client, request: request, snapshot: true)
    }

    private func presentation(_ update: PresentationUpdate, client id: UUID, attachment: UUID, snapshot: Bool = false) {
        guard let client = clients[id], var info = client.attachments[attachment], info.kind == .terminal else { return }
        // Grant notifications cannot overtake the initial attachment acknowledgement/snapshot.
        if info.sequence == 0, case .control(let controlling) = update {
            info.pendingControl = controlling
            client.attachments[attachment] = info
            return
        }
        guard let wire = WirePresentation(update) else { return }
        reply(.update(wire), to: client, request: info.request, sequence: info.sequence, snapshot: snapshot)
        info.sequence += 1
        let pending = info.pendingControl
        info.pendingControl = nil
        client.attachments[attachment] = info
        if let pending { presentation(.control(pending), client: id, attachment: attachment) }
    }

    /// Conversation attachments use the same per-attachment wire sequence as terminal
    /// presentation. Every conversation update is a full state snapshot, so its packet
    /// uses the snapshot allowance that keeps a multi-megabyte state under the 64 MiB frame.
    private func conversation(_ update: OpenCodeConversationUpdate, client id: UUID, attachment: UUID, snapshot: Bool) {
        guard let client = clients[id], var info = client.attachments[attachment], info.kind == .conversation else { return }
        reply(.conversation(update), to: client, request: info.request, sequence: info.sequence, snapshot: snapshot)
        info.sequence += 1; client.attachments[attachment] = info
    }
}
#endif
