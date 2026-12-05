#if canImport(Darwin)
import Foundation
import MuxHavenCore
import MuxHavenIngress

struct HostCatalogueRead: Sendable {
    let rows: [TerminalSession]
    let info: HostRuntimeInfo?
    let failure: (any Error)?
}

/// GUI-side client. Closing a connection never sends terminal termination or Host shutdown.
public actor RemoteTerminalHost: TerminalHost, HostLifecyclePeer, RemoteControlAdministrationHost {
    public func runtimeInfo() async -> HostRuntimeInfo? { connectedRuntimeInfo }

    private var connectedRuntimeInfo: HostRuntimeInfo? {
        guard let channel, !channel.isClosed, let hello else { return nil }
        return HostRuntimeInfo(buildIdentity: hello.buildIdentity, hostID: hello.hostID, generation: hello.generation, openCodeLaunchRevision: hello.openCodeLaunchRevision, openCodeTabAttentionRevision: hello.openCodeTabAttentionRevision, openCodeNativeTabsRevision: hello.openCodeNativeTabsRevision, openCodeSharedServiceRevision: hello.openCodeSharedServiceRevision, repositoryRevision: hello.repositoryRevision, worktreeRevision: hello.worktreeRevision, openCodeConversationRevision: hello.openCodeConversationRevision, hostLifecycleRevision: hello.hostLifecycleRevision, recordTransferRevision: hello.recordTransferRevision, maintenanceRevision: hello.maintenanceRevision, surfaceLifecycleRevision: hello.surfaceLifecycleRevision, endAndForgetRevision: hello.endAndForgetRevision, claudeRecoveryRevision: hello.claudeRecoveryRevision, claudePermissionRevision: hello.claudePermissionRevision, agentOrchestrationRevision: hello.agentOrchestrationRevision, agentMessagingRevision: hello.agentMessagingRevision, openCodeAutomationsRevision: hello.openCodeAutomationsRevision,
            pinnedAutomationDraftRevision: hello.pinnedAutomationDraftRevision,
            deviceAccessRevision: hello.deviceAccessRevision,
            deviceAccessAdministrationRevision: hello.deviceAccessAdministrationRevision)
    }

    public func remoteControlStatus(for owner: HostReference) async throws -> RemoteControlStatus {
        let response = try await controlAdministration(.controlStatus)
        guard case .remoteControl(let status) = response.body,
              let hello,
              owner.hostID == hello.hostID,
              owner.generation == hello.generation,
              status.owner == owner else {
            throw RemoteControlAccessError.wrongOwner
        }
        return status
    }

    public func approveRemoteControl(_ request: ControlRequest) async throws {
        let response = try await controlAdministration(.approveControl(request.id),
                                                       matching: request)
        guard case .ok = response.body else { throw RemoteControlAccessError.stale }
    }

    public func denyRemoteControl(_ request: ControlRequest) async throws {
        let response = try await controlAdministration(.denyControl(request.id),
                                                       matching: request)
        guard case .ok = response.body else { throw RemoteControlAccessError.stale }
    }

    public func reclaimRemoteControl(_ terminal: HostedTerminalReference) async throws {
        // The owner check is repeated inside `controlAdministration` after any
        // reconnect await, against the exact connection that sends the frame.
        let response = try await controlAdministration(
            .reclaimControl(terminal.terminalID), owner: terminal.host)
        guard case .ok = response.body else { throw RemoteControlAccessError.stale }
    }

    /// Explicit local administration, not a passive Settings read. An older
    /// Host without the additive revision is refused before any frame is sent.
    public func lanSharingStatus(for owner: HostReference) async throws -> LANSharingStatus {
        let response = try await deviceAccessAdministration(.lanSharingStatus, owner: owner)
        guard case .lanSharing(let status) = response.body else {
            throw DeviceAdministrationError.unavailable
        }
        return status
    }

    /// Explicit local-owner sharing authorization for one numeric selection.
    /// The exact sender is rechecked after connection and before mutation, and
    /// the Host alone revalidates the running generation and live address.
    public func authorizeLANSharing(interface: String, address: String,
                                    for owner: HostReference) async throws -> LANSharingStatus {
        let response = try await deviceAccessAdministration(
            .authorizeLANSharing(LANSharingSelection(interface: interface, address: address)),
            owner: owner)
        guard case .lanSharing(let status) = response.body else {
            throw DeviceAdministrationError.unavailable
        }
        return status
    }

    /// Additive administration seam. It requires both the existing control
    /// revision and the new administration revision; a Host advertising only
    /// revision 1 never receives one of these frames. After the negotiated
    /// request, a typed administration or control refusal is rethrown
    /// unchanged and an ordinary Host failure keeps its existing failure
    /// surface; `.unsupported` is reserved for the pre-send revision guard.
    private func deviceAccessAdministration(_ operation: DeviceAdministrationOperation,
                                            owner: HostReference) async throws -> HostResponse {
        let channel = try await connected()
        guard channel === self.channel, let hello,
              hello.supportsDeviceAccessAdministration else {
            throw DeviceAdministrationError.unsupported
        }
        guard owner.hostID == hello.hostID, owner.generation == hello.generation else {
            throw RemoteControlAccessError.wrongOwner
        }
        let expected = hello.generation
        let response = try await channel.request(HostRequest(
            generation: expected,
            operation: .deviceAdministration(operation)))
        guard response.generation == expected else {
            channel.close()
            throw RemoteControlAccessError.stale
        }
        if case .deviceAccessFailure(let error) = response.body { throw error }
        if case .controlFailure(let error) = response.body { throw error }
        if case .failure(let error) = response.body { throw error }
        return response
    }

    /// Never transmits an administration frame before both peers negotiated
    /// the optional revision. An older Host therefore stays byte-compatible.
    private func controlAdministration(_ operation: DeviceAdministrationOperation,
                                       owner: HostReference? = nil,
                                       matching request: ControlRequest? = nil) async throws -> HostResponse {
        let channel = try await connected()
        guard channel === self.channel, let hello, hello.supportsDeviceAccess else {
            throw RemoteControlAccessError.unsupported
        }
        if let owner {
            guard owner.hostID == hello.hostID,
                  owner.generation == hello.generation else {
                throw RemoteControlAccessError.wrongOwner
            }
        }
        if let request {
            guard request.generation == hello.generation,
                  request.session.hostID == hello.hostID else {
                throw RemoteControlAccessError.wrongOwner
            }
        }
        let response = try await channel.request(HostRequest(
            generation: hello.generation,
            operation: .deviceAdministration(operation)))
        guard response.generation == hello.generation else {
            channel.close()
            throw RemoteControlAccessError.stale
        }
        if case .controlFailure(let error) = response.body { throw error }
        return response
    }

    /// Re-resolved before every cold connect so an app update can join a Host
    /// left at the pre-durable temporary location, then follow it to the durable
    /// location after that Host stops.
    private let resolvePaths: @Sendable () throws -> HostServicePaths
    private let ensureService: @Sendable () async throws -> Void
    private let connectionReconciliation: (@Sendable () async throws -> Void)?
    /// Resolves the OpenCode release a create or fresh import would launch. Current Remote
    /// peers own a local Host's Unix socket, so this runs the same account
    /// login-shell resolution in the App process. A future remote transport
    /// must resolve on the target Host instead of reusing this local probe.
    private let resolveProviderVersion: @Sendable (TerminalLaunchSpec) async -> String?
    private var channel: HostRPCChannel?
    private var connecting: Task<(HostRPCChannel, HostHello), any Error>?
    private var hello: HostHello?
    private var maintenance = false
    private var generation: UUID?
    private var cached: [TerminalSession] = []
    private var hasMore = false
    private var stopped = false
    public private(set) var connectionProblem: String?
    private struct Attachment {
        var nativeTabsRevision: Int?
        var generation: UUID
        var terminal: TerminalSessionID
        var real: UUID
        var controlling: Bool
        var synced = false
        var sequence: UInt64 = 0
        var continuation: AsyncStream<PresentationUpdate>.Continuation
        var task: Task<Void, Never>?
    }
    private var attachments: [UUID: Attachment] = [:]
    private struct PermissionWatch {
        let terminal: TerminalSessionID
        let attachment: UUID
        let generation: UUID
        var requestID: UUID?
    }
    /// Exact watch identity for the current attachment stream. A verdict is
    /// accepted only for a watch that emitted this request on this attachment.
    private var permissionWatches: [UUID: PermissionWatch] = [:]
    private struct ConversationAttachment {
        var generation: UUID
        var terminal: TerminalSessionID
        var real: UUID
        var requestID: UUID
        var controlling: Bool
        var synced = false
        var sequence: UInt64 = 0
        var continuation: AsyncStream<OpenCodeConversationUpdate>.Continuation
        var task: Task<Void, Never>?
    }
    private var conversationAttachments: [UUID: ConversationAttachment] = [:]
    /// Bounded operation-ID authority for switch retries, scoped to one Host generation.
    private var switchGenerations: [UUID: (UUID, Date)] = [:]

    public init(paths: HostServicePaths, catalogueDirectory: URL? = nil, ensureService: @escaping @Sendable () async throws -> Void = {}, connectionReconciliation: (@Sendable () async throws -> Void)? = nil, resolveOpenCodeVersion: (@Sendable (TerminalLaunchSpec) async -> String?)? = nil) {
        self.init(resolvePaths: { paths }, catalogueDirectory: catalogueDirectory,
                  ensureService: ensureService,
                  connectionReconciliation: connectionReconciliation,
                  resolveOpenCodeVersion: resolveOpenCodeVersion)
    }

    public init(resolvePaths: @escaping @Sendable () throws -> HostServicePaths, catalogueDirectory: URL? = nil, ensureService: @escaping @Sendable () async throws -> Void = {}, connectionReconciliation: (@Sendable () async throws -> Void)? = nil, resolveOpenCodeVersion: (@Sendable (TerminalLaunchSpec) async -> String?)? = nil) {
        self.resolvePaths = resolvePaths; self.ensureService = ensureService
        self.connectionReconciliation = connectionReconciliation
        resolveProviderVersion = resolveOpenCodeVersion ?? Self.resolvedOpenCodeVersion
        if let catalogueDirectory, let store = try? SessionStore(directory: catalogueDirectory, readOnly: true) {
            cached = (try? store.page().map(\.terminal)) ?? []
            hasMore = ((try? store.count()) ?? 0) > cached.count
        }
        connectionProblem = "Connecting to the background Host; saved task state is not yet confirmed"
    }

    private func connected() async throws -> HostRPCChannel {
        guard !stopped else { throw HostFailureDiagnostics.notRunning("connected.stopped", role: .client, generation: generation, stopped: stopped) }
        if let channel, !channel.isClosed { return channel }
        if let connecting {
            let (connection, identity) = try await connecting.value
            // A waiter that is cancelled must not publish or use another
            // caller's shared connection. It also must not close that healthy
            // channel; the initiating caller still owns it.
            try Task.checkCancellation()
            guard !stopped else {
                connection.close()
                throw TerminalHostError.notRunning
            }
            channel = connection; generation = identity.generation; hello = identity
            return connection
        }
        let resolvePaths = resolvePaths, ensureService = ensureService
        let reconciliation = connectionReconciliation
        let task = Task<(HostRPCChannel, HostHello), any Error> {
            let connection: HostRPCChannel
            let reconcilesAfterHello: Bool
            do {
                connection = try HostRPCChannel(paths: try resolvePaths())
                reconcilesAfterHello = true
            } catch let initial as HostEndpointUnavailable {
                try await ensureService()
                var opened: HostRPCChannel?
                var unavailable = initial
                for _ in 0..<100 {
                    do {
                        opened = try HostRPCChannel(paths: try resolvePaths())
                        break
                    } catch let error as HostEndpointUnavailable {
                        unavailable = error
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let opened else { throw unavailable }
                connection = opened
                reconcilesAfterHello = false
            }
            do {
                let response = try await connection.request(HostRequest(operation: .hello(HostHello.version)))
                if case .failure(let error) = response.body {
                    throw error
                }
                guard case .hello(let hello) = response.body, hello.version == HostHello.version else {
                    throw TerminalHostError.launchFailed("The app and background Host are incompatible")
                }
                try Task.checkCancellation()
                if reconcilesAfterHello, let reconciliation {
                    try await reconciliation()
                }
                try Task.checkCancellation()
                return (connection, hello)
            } catch {
                connection.close()
                throw error
            }
        }
        connecting = task
        do {
            let (connection, identity) = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard !stopped else {
                connection.close()
                connecting = nil
                throw TerminalHostError.notRunning
            }
            do { try Task.checkCancellation() } catch {
                connection.close()
                throw error
            }
            generation = identity.generation; hello = identity; channel = connection; connecting = nil; connectionProblem = nil
            return connection
        } catch {
            connecting = nil
            if !Task.isCancelled { connectionProblem = Self.connectionDetail(error) }
            throw error
        }
    }

    private static func connectionDetail(_ error: any Error) -> String {
        if case TerminalHostError.launchFailed(let reason) = error { return reason }
        if let issue = error as? HostLifecycleIssue { return issue.rawValue }
        return "The background Host is unavailable; saved tasks have not been replaced"
    }

    private func request(_ operation: HostRequest.Operation, id: UUID = UUID(), cancellation: OpenCodeTabCancellation? = nil) async throws -> HostResponse {
        let channel = try await connected()
        let requestGeneration = generation
        switch operation {
        case .create, .recover, .createConversation, .createAgentMain:
            guard !maintenance else { throw TerminalHostError.launchFailed("The background Host is being updated; retry when the update finishes") }
        default: break
        }
        try hello?.validateDiscovery(operation)
        try hello?.validateAgentOrchestration(operation)
        let needsOpenCode: Bool
        var needsConversation = false
        var requiresConversationVersion = false
        var providerVersion: String?
        var effectiveOperation = operation
        switch operation {
        case .create(let spec):
            needsOpenCode = spec.startup?.harness == .opencode
            // A create carries no saved provider version. A target that predates
            // this build's launch policy needs the actual launch resolution to
            // distinguish, for example, the 2.4 TUI (revision 6) from 2.5
            // (unsupported). The executing Host still rejects an unsupported
            // runtime on its own before allocating a PTY.
            if needsOpenCode, let revision = hello?.openCodeLaunchRevision,
               revision >= 2, revision < HostRuntimeInfo.currentOpenCodeLaunchRevision {
                guard let resolved = await resolveProviderVersion(spec) else {
                    try Task.checkCancellation()
                    throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
                }
                providerVersion = resolved
                // The same pre-existing Host check used for recovery makes the
                // target compare the claimed release with its own resolution
                // before allocating a PTY. A stale local probe therefore cannot
                // masquerade as the target's installed runtime.
                var launch = spec
                launch.environment["MUXHAVEN_OPENCODE_RECOVERY_VERSION"] = resolved
                effectiveOperation = .create(launch)
            }
        case .recover(let id, _, let target, let newConversation):
            // Refresh identity before gating a retained record. Shell recovery remains available.
            let response = try await channel.request(HostRequest(generation: generation, operation: .list))
            guard response.generation == requestGeneration else {
                channel.close()
                throw TerminalHostError.notRunning
            }
            guard case .sessions(let sessions, _) = response.body,
                  let record = sessions.first(where: { $0.id == id }) else { throw TerminalHostError.unknownTerminal }
            needsOpenCode = target != nil || (record.recoveryHarness ?? record.harness) == .opencode
            needsConversation = record.surface == .conversation
            requiresConversationVersion = needsConversation && !newConversation
            providerVersion = newConversation ? nil : target?.launch.reportedVersion ?? record.openCodeResume?.launch.reportedVersion
            if newConversation, needsOpenCode,
               (hello?.openCodeLaunchRevision ?? 0) < HostRuntimeInfo.minimumOpenCodeConversationLaunchRevision {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
            }
        case .createConversation:
            needsOpenCode = true
            needsConversation = true
        default: needsOpenCode = false
        }
        guard channel === self.channel, generation == requestGeneration,
              let hello, hello.generation == requestGeneration else { throw TerminalHostError.notRunning }
        if needsConversation, !hello.supportsConversation {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
        }
        // A retained conversation is recoverable only when this exact owner's launch
        // policy admits its saved release. The list reply above and the channel/
        // generation fence are already established; the launch policy admits TUI 2.3/2.4
        // without authorizing every minor for the native GUI event contract.
        if requiresConversationVersion,
           !OpenCodeConversationCompatibility.supports(
               providerVersion, launchRevision: hello.openCodeLaunchRevision) {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
        }
        try hello.validateSurfaceLifecycle(required: operation.requiresSurfaceLifecycle || needsConversation)
        try hello.validateOpenCodeLaunch(required: needsOpenCode, providerVersion: providerVersion)
        let response = try await channel.request(HostRequest(id: id, generation: generation, operation: effectiveOperation), cancellation: cancellation)
        guard response.generation == generation else { channel.close(); throw TerminalHostError.notRunning }
        if case .failure(let error) = response.body { throw error }
        return response
    }

    /// Lifecycle/transfer revision 1 is negotiated before any request that could
    /// end a source terminal or consume a target reservation.
    private func lifecycleRequest(_ operation: HostRequest.Operation) async throws -> HostResponse {
        let connection = try await connected()
        guard let hello,
              (hello.hostLifecycleRevision ?? 0) >= HostRuntimeInfo.currentHostLifecycleRevision,
              (hello.recordTransferRevision ?? 0) >= HostRuntimeInfo.currentRecordTransferRevision else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        try hello.validateSurfaceLifecycle(required: operation.requiresSurfaceLifecycle)
        let response = try await connection.request(HostRequest(generation: hello.generation,
                                                                operation: operation))
        guard response.generation == hello.generation else {
            connection.close()
            throw TerminalHostError.notRunning
        }
        if case .failure(let error) = response.body { throw error }
        return response
    }

    public func reviewForUpgrade(recordID: SessionRecordID,
                                 restoration: HostRestoration?) async throws -> HostRecreateContext {
        let response = try await lifecycleRequest(.reviewForUpgrade(recordID, restoration))
        guard case .recreateContext(let context) = response.body else {
            throw TerminalHostError.notRunning
        }
        return context
    }

    public func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        let response = try await lifecycleRequest(.endForUpgrade(plan))
        guard case .sourceEndReceipt(let receipt) = response.body else {
            throw TerminalHostError.notRunning
        }
        return receipt
    }

    public func importForUpgrade(_ authorization: HostRecreateAuthorization,
                                 operationID: UUID) async throws -> HostUpgradeStatus {
        _ = try await connected()
        // Keep the same launch-policy gate at the send boundary. A target Host
        // whose generation/revision changed after review must not receive a
        // restoration it cannot launch, even though the source end already happened.
        guard let hello else { throw TerminalHostError.notRunning }
        switch authorization.restoration {
        case .openCode:
            try hello.validateOpenCodeLaunch(
                required: true,
                providerVersion: authorization.restoration.openCodeProviderVersion)
        case .openCodeConversation(let restoration):
            // Native admission is selected by the TARGET Host's launch revision, not
            // this build's. Recheck it at the send boundary: a target that downgraded
            // after review may still support the 2.4 TUI while its conversation policy
            // keeps 2.4 closed, and the source end is already non-revocable.
            try hello.validateOpenCodeLaunch(
                required: true, providerVersion: restoration.launch.reportedVersion)
            guard hello.supportsConversation,
                  OpenCodeConversationCompatibility.supports(
                    restoration.launch.reportedVersion,
                    launchRevision: hello.openCodeLaunchRevision) else {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
            }
        case .freshHarness(.opencode, let directory, let configuration):
            var spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
            spec.harness = .opencode
            spec.startup = HarnessStartup(harness: .opencode)
            spec.openCodeConfiguration = configuration
            guard let version = await resolveProviderVersion(spec) else {
                try Task.checkCancellation()
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue)
            }
            try hello.validateOpenCodeLaunch(required: true, providerVersion: version)
        default:
            break
        }
        // A fresh Claude replacement needs the same six-hook launch contract.
        // An older target would silently start the legacy hook set instead.
        let needsClaude: Bool
        if case .claudeCode = authorization.restoration {
            needsClaude = true
        } else if case .freshHarness(.claudeCode, _, _) = authorization.restoration {
            needsClaude = true
        } else {
            needsClaude = false
        }
        if needsClaude, !hello.supportsClaudeRecovery {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        let response = try await lifecycleRequest(.importForUpgrade(authorization, operationID))
        guard case .upgradeStatus(let status) = response.body else {
            throw TerminalHostError.notRunning
        }
        return status
    }

    public func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        let response = try await lifecycleRequest(.upgradeStatus(operationID))
        guard case .upgradeStatus(let status) = response.body else {
            throw TerminalHostError.notRunning
        }
        return status
    }

    public func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        let response = try await lifecycleRequest(.prepareRetirement(expected))
        guard case .retirementReceipt(let receipt) = response.body else {
            throw TerminalHostError.notRunning
        }
        return receipt
    }

    /// Revision 1 plus the existing lifecycle/transfer prerequisites are
    /// checked before any maintenance operation can reach an older Host.
    private func maintenanceRequest(_ operation: HostRequest.Operation) async throws -> HostResponse {
        let connection = try await connected()
        guard let hello, hello.supportsMaintenance else {
            throw TerminalHostError.launchFailed(HostLifecycleIssue.unsupported.rawValue)
        }
        let response = try await connection.request(HostRequest(generation: hello.generation,
                                                                operation: operation))
        guard response.generation == hello.generation else {
            connection.close()
            throw TerminalHostError.notRunning
        }
        if case .failure(let error) = response.body { throw error }
        return response
    }

    public func endForMaintenance(
        _ request: HostMaintenanceEndRequest
    ) async throws -> HostMaintenanceEffectStatus {
        let response = try await maintenanceRequest(.endForMaintenance(request))
        guard case .maintenanceEffectStatus(let status) = response.body else {
            throw TerminalHostError.notRunning
        }
        return status
    }

    public func maintenanceStatus(
        _ identity: HostMaintenanceEffectIdentity
    ) async throws -> HostMaintenanceEffectStatus {
        let response = try await maintenanceRequest(.maintenanceStatus(identity))
        guard case .maintenanceEffectStatus(let status) = response.body else {
            throw TerminalHostError.notRunning
        }
        return status
    }

    private func repositoryRequest(_ operation: HostRequest.Operation) async throws -> HostResponse {
        let connection = try await connected()
        guard !stopped, channel === connection, let hello else { throw RepositoryProblem.cancelled }
        try hello.validateRepository(operation) // Gate before transmitting anything an older Host cannot decode.
        let response = try await connection.requestRepository(HostRequest(generation: hello.generation, operation: operation))
        guard response.generation == hello.generation else { connection.close(); throw RepositoryProblem.changed }
        if case .repositoryFailure(let problem) = response.body { throw problem }
        return response
    }
    private var worktreeGenerations: [UUID: (UUID, Date)] = [:]
    func pendingCallerCount(for operationID: UUID) -> Int { channel?.pendingCallerCount(for: operationID) ?? 0 }
    public func createWorktree(_ payload: WorktreeCreation, operationID: UUID) async throws -> GitWorktree {
        if Task.isCancelled { throw RepositoryProblem.cancelled }
        let connection = try await connected()
        guard !stopped, !Task.isCancelled, channel === connection, let hello else { throw RepositoryProblem.cancelled }
        guard !maintenance else { throw TerminalHostError.launchFailed("The background Host is being updated; retry when the update finishes") }
        try hello.validateRepository(.createWorktree(payload))
        if let previous = worktreeGenerations[operationID], previous.0 != hello.generation { throw RepositoryProblem.changed }
        // Retain recent generation authority within the same 128/120s operation envelope.
        worktreeGenerations = worktreeGenerations.filter { $0.value.1.timeIntervalSinceNow > -120 }
        guard worktreeGenerations[operationID] != nil || worktreeGenerations.count < 128 else { throw RepositoryProblem.busy }
        worktreeGenerations[operationID] = (hello.generation, Date())
        let response = try await connection.request(HostRequest(id: operationID, generation: hello.generation, operation: .createWorktree(payload)))
        guard response.generation == hello.generation else { connection.close(); throw RepositoryProblem.changed }
        if case .repositoryFailure(let problem) = response.body { throw problem }
        guard case .worktree(let value) = response.body else { throw RepositoryProblem.invalidRequest }
        return value
    }
    public func worktrees(at directory: String) async throws -> [GitWorktree] {
        let response = try await repositoryRequest(.worktrees(directory))
        guard case .worktrees(let value) = response.body else { throw RepositoryProblem.invalidRequest }
        return value
    }
    public func repositorySnapshot(at directory: String) async throws -> RepositorySnapshot {
        let response = try await repositoryRequest(.repositorySnapshot(directory))
        guard case .repositorySnapshot(let value) = response.body else { throw RepositoryProblem.invalidRequest }
        return value
    }
    public func repositoryDiff(at directory: String, path: String, side: GitDiffSide) async throws -> GitDiffPreview {
        let response = try await repositoryRequest(.repositoryDiff(directory, path, side))
        guard case .repositoryDiff(let value) = response.body else { throw RepositoryProblem.invalidRequest }
        return value
    }

    public func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        let response = try await request(.create(spec))
        guard case .session(let session) = response.body else { throw HostFailureDiagnostics.notRunning("create.response", role: .client, request: response.id, generation: generation) }
        return session
    }

    // MARK: - Local agent orchestration

    /// These operations stay on the local same-UID Host RPC. They are never
    /// forwarded to SSH observation or remote-control surfaces.
    private func agentRequest(_ operation: HostRequest.Operation, id: UUID) async throws -> HostResponse {
        let response = try await request(operation, id: id)
        if case .agentFailure(let error) = response.body { throw error }
        return response
    }

    public func createAgentMain(_ request: AgentMainLaunchRequest, operationID: UUID) async throws -> TerminalSession {
        let response = try await agentRequest(
            .createAgentMain(request, HostRuntimeInfo.currentAgentOrchestrationRevision), id: operationID)
        guard case .session(let session) = response.body else {
            throw AgentOrchestrationError.unavailable
        }
        return session
    }

    public func agentCommand(_ command: AgentCommand, credential: String,
                             operationID: UUID) async throws -> AgentCommandReply {
        let response = try await agentRequest(
            .agentCommand(command, credential, HostRuntimeInfo.currentAgentOrchestrationRevision),
            id: operationID)
        guard case .agentCommand(let reply) = response.body else {
            throw AgentOrchestrationError.unavailable
        }
        return reply
    }

    public func agentUI(_ request: AgentUIRequest) async throws -> AgentFamilySnapshot {
        let response = try await agentRequest(
            .agentUI(request, HostRuntimeInfo.currentAgentOrchestrationRevision), id: UUID())
        guard case .agentFamily(let snapshot) = response.body else {
            throw AgentOrchestrationError.unavailable
        }
        return snapshot
    }

    private struct ConversationContext {
        let channel: HostRPCChannel
        let generation: UUID
    }

    /// Capability is checked against the connection the request will use, after any
    /// reconnect. A conversation operation must never reach an older replacement Host.
    private func conversationContext() async throws -> ConversationContext {
        let connection = try await connected()
        // Native 2.2.5 creation/recovery requires launch >= 5 together with the conversation
        // attach revision exactly 1 on the exact connection. The runtime-info snapshot is advisory.
        guard !stopped, channel === connection, let hello,
              hello.generation == generation, hello.supportsConversation else {
            if !stopped, let hello, !hello.supportsConversation {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
            }
            throw HostFailureDiagnostics.notRunning("conversationContext.connection", role: .client, connection: connection.socket.id, generation: generation, stopped: stopped)
        }
        return ConversationContext(channel: connection, generation: hello.generation)
    }

    private func confirmedConversationContext() async throws -> ConversationContext {
        let first = try await conversationContext()
        let second = try await conversationContext()
        guard first.channel === second.channel, first.generation == second.generation,
              let currentHello = hello, channel === second.channel,
              currentHello.generation == second.generation else {
            if !stopped, let hello, !hello.supportsConversation {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
            }
            throw HostFailureDiagnostics.notRunning("confirmedConversationContext.changed", role: .client, generation: generation, stopped: stopped)
        }
        return second
    }

    private func validateConversationContext(_ context: ConversationContext) throws {
        guard !stopped, channel === context.channel, let hello,
              generation == context.generation, hello.generation == context.generation,
              hello.supportsConversation else {
            if !stopped, let hello, !hello.supportsConversation {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
            }
            throw HostFailureDiagnostics.notRunning("validateConversationContext.changed", role: .client, connection: context.channel.socket.id, generation: generation, stopped: stopped)
        }
    }

    private func validateConversationAttachment(_ context: ConversationContext, id: TerminalSessionID,
                                                attachmentID: UUID, state: ConversationAttachment) throws {
        try validateConversationContext(context)
        guard let current = conversationAttachments[attachmentID],
              current.terminal == id, current.generation == context.generation,
              current.synced, current.real == state.real, current.requestID == state.requestID else {
            throw HostFailureDiagnostics.notRunning("validateConversationAttachment.changed", role: .client, terminal: id, attachment: attachmentID, generation: generation, synced: conversationAttachments[attachmentID]?.synced)
        }
    }

    /// Reads without an attachment parameter still verify the exact stream that was
    /// authorized before the await, not a replacement attachment on another Host.
    private func validateConversationState(_ context: ConversationContext, id: TerminalSessionID,
                                           state: ConversationAttachment) throws {
        try validateConversationContext(context)
        guard conversationAttachments.values.contains(where: {
            $0.terminal == id && $0.generation == context.generation && $0.synced
                && $0.real == state.real && $0.requestID == state.requestID
        }) else {
            throw HostFailureDiagnostics.notRunning("validateConversationState.changed", role: .client, terminal: id, attachment: state.real, generation: generation)
        }
    }

    /// Whether the connected Host advertises the conversation wire revision. A Host
    /// without it stays usable through its TUI path; no conversation opcode is sent.
    public func conversationCapability() async -> Bool {
        do {
            let connection = try await connected()
            guard channel === connection, let hello, hello.generation == generation else { return false }
            return hello.supportsConversation
        } catch { return false }
    }

    public func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        try await createConversation(request, operationID: UUID())
    }

    public func createConversation(_ request: OpenCodeConversationRequest, operationID: UUID) async throws -> TerminalSession {
        guard request.pinnedServiceGeneration == nil else {
            throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
        }
        return try await sendConversationCreate(.createConversation(request), operationID: operationID)
    }

    public func createPinnedAutomationDraft(in directory: String, service: OpenCodeAutomationService,
                                            operationID: UUID) async throws -> TerminalSession {
        try await sendConversationCreate(.createPinnedAutomationDraft(
            directory, service, HostRuntimeInfo.currentPinnedAutomationDraftRevision), operationID: operationID)
    }

    private func sendConversationCreate(_ operation: HostRequest.Operation, operationID: UUID) async throws -> TerminalSession {
        let context: ConversationContext
        do {
            context = try await confirmedConversationContext()
        } catch {
            if !stopped, let hello, !hello.supportsConversation {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
            }
            throw error
        }
        guard !maintenance else {
            throw TerminalHostError.launchFailed("The background Host is being updated; retry when the update finishes")
        }
        // Direct channel send: revalidate the exact confirmed connection immediately before
        // transmission. A generic request gate or a UI runtime-info snapshot cannot authorize it.
        try validateConversationContext(context)
        try hello?.validateSurfaceLifecycle(required: true)
        if case .createPinnedAutomationDraft(_, let service, let revision) = operation {
            guard let hello, hello.hostID == service.hostID, context.generation == service.hostGeneration else {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.sharedServiceUnavailable.rawValue)
            }
            guard hello.supportsOpenCodeAutomations, hello.pinnedAutomationDraftRevision == revision else {
                throw TerminalHostError.launchFailed(OpenCodeLaunchIssue.olderHost.rawValue)
            }
        }
        try Task.checkCancellation()
        let response = try await context.channel.request(HostRequest(
            id: operationID, generation: context.generation, operation: operation
        ))
        try validateConversationContext(context)
        guard response.generation == context.generation else {
            context.channel.close()
            throw HostFailureDiagnostics.notRunning("createConversation.responseGeneration", role: .client, request: response.id, connection: context.channel.socket.id, generation: generation)
        }
        if case .failure(let error) = response.body { throw error }
        guard case .session(let session) = response.body else { throw HostFailureDiagnostics.notRunning("createConversation.response", role: .client, request: response.id, generation: generation) }
        return session
    }

    public func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        let context = try await confirmedConversationContext()
        let virtual = UUID()
        // Four full snapshots bound transient client memory to roughly the Host frame
        // allowance. Falling further behind reattaches for a fresh full state.
        let pair = AsyncStream<OpenCodeConversationUpdate>.makeStream(bufferingPolicy: .bufferingOldest(4))
        let attachRequest = HostRequest(generation: context.generation, operation: .attachConversation(id, 1))
        // Transport termination must not look like local consumption: the attachment
        // stays virtual and receiveConversation reattaches after a reconnect.
        let (first, stream) = try await context.channel.open(
            attachRequest, bufferingPolicy: .bufferingOldest(4)
        )
        guard first.generation == context.generation,
              case .attachment(let real, let controlling) = first.body else {
            _ = try? await context.channel.request(HostRequest(
                generation: context.generation, operation: .cancel(attachRequest.id)
            ))
            context.channel.discard(attachRequest.id)
            throw HostFailureDiagnostics.notRunning("attachConversation.response", role: .client, request: attachRequest.id, connection: context.channel.socket.id, terminal: id, attachment: virtual, generation: generation)
        }
        do { try validateConversationContext(context) }
        catch {
            context.channel.discard(attachRequest.id)
            throw error
        }
        conversationAttachments[virtual] = ConversationAttachment(
            generation: first.generation, terminal: id, real: real, requestID: attachRequest.id,
            controlling: controlling, continuation: pair.continuation
        )
        let task = Task { [weak self] in
            guard let self else { return }
            await self.receiveConversation(virtual, stream: stream)
        }
        conversationAttachments[virtual]?.task = task
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.detachConversation(virtual) } }
        for _ in 0..<300 {
            guard let state = conversationAttachments[virtual] else { throw HostFailureDiagnostics.notRunning("attachConversation.missingAttachment", role: .client, request: attachRequest.id, terminal: id, attachment: virtual, generation: generation) }
            if state.synced {
                return OpenCodeConversationAttachment(
                    id: virtual, terminalID: id, controlling: controlling, updates: pair.stream
                )
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        await detachConversation(virtual)
        throw TerminalHostError.launchFailed("The conversation snapshot did not arrive")
    }

    private func receiveConversation(_ virtual: UUID, stream initial: AsyncStream<HostResponse>) async {
        var stream = initial
        while !Task.isCancelled, !stopped, conversationAttachments[virtual] != nil {
            for await packet in stream {
                guard var state = conversationAttachments[virtual], !Task.isCancelled else { return }
                guard packet.generation == generation else {
                    HostFailureDiagnostics.record("conversationStream.generation", role: .client, request: packet.id, terminal: state.terminal, attachment: virtual, generation: generation)
                    // A new Host generation invalidates every attachment on this channel.
                    // Closing it makes the next connect run a full handshake before reattaching.
                    channel?.close()
                    break
                }
                guard packet.sequence == state.sequence, case .conversation(let update) = packet.body else {
                    HostFailureDiagnostics.record("conversationStream.sequenceOrBody", role: .client, request: packet.id, terminal: state.terminal, attachment: virtual, generation: generation)
                    // A lost packet or a wrong body cannot be applied: reattach for a fresh,
                    // independently sequenced stream. Canceling the old request removes only
                    // that attachment; it never Ends the conversation surface.
                    break
                }
                if !state.synced {
                    guard case .snapshot = update else {
                        HostFailureDiagnostics.record("conversationStream.initialSnapshot", role: .client, request: packet.id, terminal: state.terminal, attachment: virtual, generation: generation, synced: false)
                        channel?.close(); break
                    }
                    state.synced = true
                }
                state.sequence += 1
                var reattach = false
                switch state.continuation.yield(update) {
                case .dropped: reattach = true
                default: break
                }
                conversationAttachments[virtual] = state
                if reattach { break }
            }
            guard var state = conversationAttachments[virtual], !Task.isCancelled, !stopped else { break }
            // Cancel the previous attachment's request. The server removes only that
            // attachment; the conversation surface keeps running. The local stream must
            // be finished explicitly because its continuation will never be yielded again.
            let oldRequest = state.requestID
            _ = try? await request(.cancel(oldRequest))
            channel?.discard(oldRequest)
            state.synced = false; state.sequence = 0
            conversationAttachments[virtual] = state
            try? await Task.sleep(for: .milliseconds(500))
            do {
                try Task.checkCancellation()
                let context = try await conversationContext()
                guard conversationAttachments[virtual] != nil else { break }
                let attach = HostRequest(
                    generation: context.generation, operation: .attachConversation(state.terminal, 1)
                )
                let (first, next) = try await context.channel.open(attach, bufferingPolicy: .bufferingOldest(4))
                guard first.generation == context.generation,
                      case .attachment(let real, let controlling) = first.body,
                      channel === context.channel, generation == context.generation,
                      let current = conversationAttachments[virtual] else {
                    context.channel.discard(attach.id)
                    break
                }
                conversationAttachments[virtual] = ConversationAttachment(
                    generation: first.generation, terminal: current.terminal, real: real,
                    requestID: attach.id, controlling: controlling,
                    continuation: current.continuation, task: current.task
                )
                stream = next
            } catch {
                // A replacement Host without the conversation revision cannot carry
                // this attachment; release it instead of retrying forever.
                if !stopped, let hello, !hello.supportsConversation { break }
                continue
            }
        }
        conversationAttachments[virtual]?.continuation.finish()
    }

    private func conversationControl(_ id: TerminalSessionID, attachmentID: UUID) throws -> ConversationAttachment {
        guard let state = conversationAttachments[attachmentID], state.terminal == id,
              state.synced, state.generation == generation else {
            throw HostFailureDiagnostics.notRunning("conversationControl.binding", role: .client, terminal: id, attachment: attachmentID, generation: generation, synced: conversationAttachments[attachmentID]?.synced)
        }
        return state
    }

    private func conversationState(_ id: TerminalSessionID) throws -> ConversationAttachment {
        let live = conversationAttachments.values.filter {
            $0.terminal == id && $0.synced && $0.generation == generation
        }
        guard let state = live.first(where: \.controlling) ?? live.first else {
            throw HostFailureDiagnostics.notRunning("conversationState.missingAttachment", role: .client, terminal: id, generation: generation, count: live.count)
        }
        return state
    }

    public func performConversationAction(_ id: TerminalSessionID, attachmentID: UUID,
                                          requestSequence: UInt64, action: OpenCodeConversationAction) async throws {
        _ = try conversationControl(id, attachmentID: attachmentID)
        let context = try await confirmedConversationContext()
        let state = try conversationControl(id, attachmentID: attachmentID)
        try validateConversationAttachment(context, id: id, attachmentID: attachmentID, state: state)
        // The server-authorized real attachment, not the client's virtual handle, scopes
        // the Host's retry ledger. Two clients with the same sequence stay independent.
        let response = try await context.channel.request(HostRequest(
            generation: context.generation,
            operation: .conversationAction(id, state.real, requestSequence, action)
        ))
        try validateConversationAttachment(context, id: id, attachmentID: attachmentID, state: state)
        guard response.generation == context.generation else {
            context.channel.close()
            throw HostFailureDiagnostics.notRunning("conversationAction.responseGeneration", role: .client, request: response.id, terminal: id, attachment: state.real, generation: generation)
        }
        if case .failure(let error) = response.body { throw error }
    }

    public func conversationToolDetail(_ id: TerminalSessionID, session: HarnessSessionID,
                                       messageID: String, toolID: String) async throws -> OpenCodeToolDetail {
        _ = try conversationState(id)
        let context = try await confirmedConversationContext()
        let state = try conversationState(id)
        try validateConversationState(context, id: id, state: state)
        let response = try await context.channel.request(HostRequest(
            generation: context.generation,
            operation: .conversationToolDetail(id, session, messageID, toolID)
        ))
        try validateConversationState(context, id: id, state: state)
        guard response.generation == context.generation else {
            context.channel.close()
            throw HostFailureDiagnostics.notRunning("conversationToolDetail.responseGeneration", role: .client, request: response.id, terminal: id, generation: generation)
        }
        if case .failure(let error) = response.body { throw error }
        guard case .conversationToolDetail(let detail) = response.body else { throw HostFailureDiagnostics.notRunning("conversationToolDetail.response", role: .client, request: response.id, terminal: id, generation: generation) }
        return detail
    }

    public func loadOlderConversation(_ id: TerminalSessionID, session: HarnessSessionID) async throws {
        _ = try conversationState(id)
        let context = try await confirmedConversationContext()
        let state = try conversationState(id)
        try validateConversationState(context, id: id, state: state)
        let response = try await context.channel.request(HostRequest(
            generation: context.generation, operation: .conversationLoadOlder(id, session)
        ))
        try validateConversationState(context, id: id, state: state)
        guard response.generation == context.generation else {
            context.channel.close()
            throw HostFailureDiagnostics.notRunning("loadOlderConversation.responseGeneration", role: .client, request: response.id, terminal: id, generation: generation)
        }
        if case .failure(let error) = response.body { throw error }
    }

    public func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] {
        _ = try conversationState(id)
        let context = try await confirmedConversationContext()
        let state = try conversationState(id)
        try validateConversationState(context, id: id, state: state)
        let response = try await context.channel.request(HostRequest(
            generation: context.generation, operation: .conversationFiles(id, query)
        ))
        try validateConversationState(context, id: id, state: state)
        guard response.generation == context.generation else {
            context.channel.close()
            throw HostFailureDiagnostics.notRunning("conversationFiles.responseGeneration", role: .client, request: response.id, terminal: id, generation: generation)
        }
        if case .failure(let error) = response.body { throw error }
        guard case .conversationFiles(let files) = response.body else { throw HostFailureDiagnostics.notRunning("conversationFiles.response", role: .client, request: response.id, terminal: id, generation: generation) }
        return files
    }

    private enum SwitchAttachment {
        case terminal(Attachment)
        case conversation(ConversationAttachment)

        var real: UUID {
            switch self {
            case .terminal(let state): state.real
            case .conversation(let state): state.real
            }
        }
    }

    private func switchState(_ id: TerminalSessionID) throws -> SwitchAttachment {
        let terminals = attachments.values.filter {
            $0.terminal == id && $0.synced && $0.generation == generation
        }
        let conversations = conversationAttachments.values.filter {
            $0.terminal == id && $0.synced && $0.generation == generation
        }
        if let state = terminals.first(where: \.controlling) { return .terminal(state) }
        if let state = conversations.first(where: \.controlling) ?? conversations.first { return .conversation(state) }
        if let state = terminals.first { return .terminal(state) }
        throw HostFailureDiagnostics.notRunning("switchState.missingAttachment", role: .client, terminal: id, generation: generation)
    }

    private func validateSwitchState(_ context: ConversationContext, id: TerminalSessionID,
                                     state: SwitchAttachment) throws {
        switch state {
        case .conversation(let attachment):
            try validateConversationState(context, id: id, state: attachment)
        case .terminal(let attachment):
            try validateConversationContext(context)
            guard attachments.values.contains(where: {
                $0.terminal == id && $0.generation == context.generation && $0.synced
                    && $0.real == attachment.real
            }) else { throw HostFailureDiagnostics.notRunning("validateSwitchState.changed", role: .client, terminal: id, attachment: attachment.real, generation: generation) }
        }
    }

    /// Task 11 implements the switch itself. The wire shape and authorization land
    /// here, and a Host without the implementation refuses without side effects.
    public func switchSurface(_ id: TerminalSessionID, to target: OpenCodeSurface,
                              operationID: UUID, draft: String?) async throws -> TerminalSession {
        _ = try switchState(id)
        let context = try await confirmedConversationContext()
        let state = try switchState(id)
        try validateSwitchState(context, id: id, state: state)
        try hello?.validateSurfaceLifecycle(required: true)
        // An operation ID is authority for one Host generation only. Retrying it against
        // a replacement Host could replay a switch that already ran.
        switchGenerations = switchGenerations.filter { $0.value.1.timeIntervalSinceNow > -120 }
        if let previous = switchGenerations[operationID], previous.0 != context.generation {
            throw HostFailureDiagnostics.notRunning("switchSurface.operationGeneration", role: .client, request: operationID, terminal: id, generation: generation)
        }
        guard switchGenerations[operationID] != nil || switchGenerations.count < 128 else {
            throw HostFailureDiagnostics.notRunning("switchSurface.operationLimit", role: .client, request: operationID, terminal: id, generation: generation, count: switchGenerations.count)
        }
        switchGenerations[operationID] = (context.generation, Date())
        let response = try await context.channel.request(HostRequest(
            id: operationID, generation: context.generation,
            operation: .switchSurface(id, target, state.real, draft)
        ))
        try validateSwitchState(context, id: id, state: state)
        guard response.generation == context.generation else {
            context.channel.close()
            throw HostFailureDiagnostics.notRunning("switchSurface.responseGeneration", role: .client, request: operationID, terminal: id, generation: generation)
        }
        if case .failure(let error) = response.body { throw error }
        guard case .session(let session) = response.body else { throw HostFailureDiagnostics.notRunning("switchSurface.response", role: .client, request: operationID, terminal: id, generation: generation) }
        return session
    }
    public func openCodeAutomation(_ request: OpenCodeAutomationRequest) async -> OpenCodeAutomationResponse {
        guard !stopped else { return .failure(.cancelled) }
        let connection: HostRPCChannel
        do {
            connection = try await connected()
        } catch {
            return .failure(.unavailable)
        }
        guard let hello, hello.supportsOpenCodeAutomations else {
            return .failure(.unsupportedHost)
        }
        if let service = request.service,
           service.hostID != hello.hostID || service.hostGeneration != hello.generation {
            return .failure(.staleService)
        }
        do {
            let response = try await connection.request(HostRequest(
                generation: hello.generation,
                operation: .openCodeAutomation(request,
                                               HostRuntimeInfo.currentOpenCodeAutomationsRevision)))
            guard response.generation == hello.generation else {
                connection.close()
                return .failure(.staleService)
            }
            if case .failure = response.body { return .failure(.unavailable) }
            guard case .openCodeAutomation(let value) = response.body else {
                return .failure(.invalidResponse)
            }
            return Self.validateAutomationResponse(value, request: request, hello: hello)
        } catch is CancellationError {
            return Self.uncertainAutomationResponse(request, .cancelled)
        } catch {
            return Self.uncertainAutomationResponse(request, .unavailable)
        }
    }

    private static func validateAutomationResponse(
        _ value: OpenCodeAutomationResponse,
        request: OpenCodeAutomationRequest,
        hello: HostHello
    ) -> OpenCodeAutomationResponse {
        func valid(_ service: OpenCodeAutomationService) -> Bool {
            service.hostID == hello.hostID && service.hostGeneration == hello.generation
        }
        func validJumps(_ row: OpenCodeAutomationRow, serviceGeneration: UUID) -> Bool {
            [row.creatorJump, row.recipientJump].compactMap { $0 }.allSatisfy {
                $0.serviceGeneration == serviceGeneration
            }
        }
        switch value {
        case .catalogue(let catalogue):
            guard case .catalogue(let scope) = request, scope == catalogue.scope,
                  catalogue.hosts.allSatisfy({
                $0.host.hostID == hello.hostID && $0.host.hostGeneration == hello.generation
            }), catalogue.services.allSatisfy({ section in
                valid(section.service)
                    && section.creators.allSatisfy {
                        $0.serviceGeneration == section.service.serviceGeneration
                    }
                    && section.rows.allSatisfy {
                        validJumps($0, serviceGeneration: section.service.serviceGeneration)
                    }
            }) else {
                return .failure(.invalidResponse)
            }
            return value
        case .item(let row):
            guard let service = request.service,
                  validJumps(row, serviceGeneration: service.serviceGeneration) else {
                return .failure(.invalidResponse)
            }
            return value
        case .mutation(let result):
            guard valid(result.service) else { return .failure(.invalidResponse) }
            if let expected = request.service, result.service != expected {
                return .failure(.invalidResponse)
            }
            if let row = result.row,
               !validJumps(row, serviceGeneration: result.service.serviceGeneration) {
                return .failure(.invalidResponse)
            }
            return value
        case .replacement(let result):
            guard valid(result.original.service) else { return .failure(.invalidResponse) }
            if let replacement = result.replacement, !valid(replacement.service) {
                return .failure(.invalidResponse)
            }
            if let row = result.replacementRow,
               !validJumps(row, serviceGeneration: result.original.service.serviceGeneration) {
                return .failure(.invalidResponse)
            }
            if case .replace(let expected) = request, result.original != expected.original {
                return .failure(.invalidResponse)
            }
            return value
        case .failure:
            return value
        }
    }

    private static func uncertainAutomationResponse(
        _ request: OpenCodeAutomationRequest,
        _ failure: OpenCodeAutomationFailure
    ) -> OpenCodeAutomationResponse {
        let service = request.service
        switch request {
        case .catalogue, .item:
            return .failure(failure)
        case .create:
            guard let service else { return .failure(failure) }
            return .mutation(.init(service: service, automationID: nil, row: nil,
                                   outcome: .uncertain(.outcomeUnknown)))
        case .pause(let reference), .resume(let reference), .delete(let reference):
            return .mutation(.init(service: reference.service,
                                   automationID: reference.automationID, row: nil,
                                   outcome: .uncertain(.outcomeUnknown)))
        case .replace(let replacement):
            return .replacement(.init(
                original: replacement.original, replacement: nil, replacementRow: nil,
                outcome: .uncertain(.outcomeUnknown),
                originalState: .unknown(failure), replacementState: nil))
        case .reconcile(let reconcile):
            return .replacement(.init(
                original: reconcile.original, replacement: reconcile.replacement,
                replacementRow: nil, outcome: .uncertain(.outcomeUnknown),
                originalState: .unknown(failure),
                replacementState: .unknown(failure)))
        }
    }

    public func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?, operationID: UUID,
                        target: OpenCodeResumeContext?, newConversation: Bool = false) async throws -> TerminalSession {
        let response = try await request(.recover(id, configuration, target, newConversation), id: operationID)
        guard case .session(let session) = response.body else { throw HostFailureDiagnostics.notRunning("recover.response", role: .client, request: operationID, terminal: id, generation: generation) }
        return session
    }

    public func sessions() async -> [TerminalSession] { await readCatalogue().rows }

    /// Return the current read's error with its cached rows instead of making
    /// the facade infer transport state from a later presentation string.
    func readCatalogue() async -> HostCatalogueRead {
        do {
            let response = try await request(.list)
            guard case .sessions(let sessions, let more) = response.body else {
                throw TerminalHostError.launchFailed("The app and background Host are incompatible")
            }
            guard let info = connectedRuntimeInfo, info.generation == response.generation else {
                throw TerminalHostError.notRunning
            }
            cached = sessions; hasMore = more
            connectionProblem = nil
            return HostCatalogueRead(rows: sessions, info: info, failure: nil)
        } catch {
            // A cancelled waiter says nothing about the health of a connection
            // another caller owns, so it must not publish a false problem.
            if !Task.isCancelled { connectionProblem = Self.connectionDetail(error) }
            return HostCatalogueRead(rows: visibleCatalogue(), info: nil, failure: error)
        }
    }

    private func visibleCatalogue() -> [TerminalSession] {
        guard let connectionProblem else { return cached }
        return cached.map { value in var copy = value; copy.retentionWarning = connectionProblem; return copy }
    }

    public func sessionUpdates() -> AsyncStream<[TerminalSession]> {
        let pair = AsyncStream<[TerminalSession]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task { [weak self] in
            guard let self else { pair.continuation.finish(); return }
            await self.runCatalogue(into: pair.continuation)
        }
        pair.continuation.onTermination = { _ in task.cancel() }
        return pair.stream
    }

    public func availabilityProblem() async -> String? { connectionProblem }
    public func runtimeInfo(for terminal: TerminalSessionID) async -> HostRuntimeInfo? {
        await runtimeInfo()
    }

    private func runCatalogue(into continuation: AsyncStream<[TerminalSession]>.Continuation) async {
        continuation.yield(visibleCatalogue())
        while !Task.isCancelled, !stopped {
            do {
                let channel = try await connected()
                let (first, stream) = try await channel.open(HostRequest(generation: generation, operation: .subscribe))
                acceptCatalogue(first, into: continuation)
                for await packet in stream {
                    guard !Task.isCancelled else { break }
                    acceptCatalogue(packet, into: continuation)
                }
            } catch {}
            if Task.isCancelled || stopped { break }
            if connectionProblem == nil { connectionProblem = "The background connection was lost; reconnecting before confirming task state" }
            continuation.yield(visibleCatalogue())
            try? await Task.sleep(for: .milliseconds(500))
        }
        continuation.finish()
    }

    private func acceptCatalogue(_ response: HostResponse, into continuation: AsyncStream<[TerminalSession]>.Continuation) {
        guard response.generation == generation, case .sessions(let sessions, let more) = response.body else { return }
        cached = sessions; hasMore = more; connectionProblem = nil; continuation.yield(sessions)
    }

    public func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment { try await attach(id, openCodeNativeTabsRevision: nil) }
    public func attach(_ id: TerminalSessionID, openCodeNativeTabsRevision: Int?) async throws -> TerminalAttachment {
        let virtual = UUID(), pair = AsyncStream<PresentationUpdate>.makeStream(bufferingPolicy: .bufferingOldest(128))
        let channel = try await connected()
        let (first, stream) = try await channel.open(HostRequest(generation: generation, operation: openCodeNativeTabsRevision == 1 && hello?.supportsOpenCodeTabs == true ? .attachWithOpenCodeTabs(id, 1) : .attach(id)))
        guard case .attachment(let real, let controlling) = first.body else { throw HostFailureDiagnostics.notRunning("attach.response", role: .client, request: first.id, connection: channel.socket.id, terminal: id, attachment: virtual, generation: generation) }
        attachments[virtual] = Attachment(nativeTabsRevision: openCodeNativeTabsRevision, generation: first.generation, terminal: id, real: real, controlling: controlling, continuation: pair.continuation)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.receiveAttachment(virtual, stream: stream)
        }
        attachments[virtual]?.task = task
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.detach(virtual) } }
        for _ in 0..<300 {
            guard let state = attachments[virtual] else { throw HostFailureDiagnostics.notRunning("attach.missingAttachment", role: .client, request: first.id, terminal: id, attachment: virtual, generation: generation) }
            if state.synced { return TerminalAttachment(id: virtual, terminalID: id, updates: pair.stream, controlling: controlling) }
            try await Task.sleep(for: .milliseconds(10))
        }
        await detach(virtual)
        throw TerminalHostError.launchFailed("The terminal snapshot did not arrive")
    }

    private func receiveAttachment(_ virtual: UUID, stream initial: AsyncStream<HostResponse>) async {
        var stream = initial
        while !Task.isCancelled, !stopped, attachments[virtual] != nil {
            for await packet in stream {
                guard var state = attachments[virtual], !Task.isCancelled else { return }
                guard packet.generation == generation, packet.sequence == state.sequence,
                      case .update(let update) = packet.body else {
                    HostFailureDiagnostics.record("terminalStream.generationSequenceOrBody", role: .client, request: packet.id, terminal: state.terminal, attachment: virtual, generation: generation)
                    channel?.close(); break
                }
                state.sequence += 1
                if !state.synced {
                    guard case .bytes = update else {
                        HostFailureDiagnostics.record("terminalStream.initialSnapshot", role: .client, request: packet.id, terminal: state.terminal, attachment: virtual, generation: generation, synced: false)
                        channel?.close(); break
                    }
                    state.synced = true
                }
                if case .control(let enabled) = update { state.controlling = enabled }
                switch state.continuation.yield(update.value) {
                case .dropped: channel?.close()
                default: break
                }
                if state.sequence == 1 { state.continuation.yield(.control(state.controlling)) }
                attachments[virtual] = state
            }
            guard var state = attachments[virtual], !Task.isCancelled, !stopped else { break }
            state.synced = false; state.continuation.yield(.synchronization(false)); state.continuation.yield(.control(false)); attachments[virtual] = state
            do {
                try await Task.sleep(for: .milliseconds(500))
                let connection = try await connected()
                let (first, next) = try await connection.open(HostRequest(generation: generation, operation: state.nativeTabsRevision == 1 && hello?.supportsOpenCodeTabs == true ? .attachWithOpenCodeTabs(state.terminal, 1) : .attach(state.terminal)))
                guard case .attachment(let real, let controlling) = first.body, var current = attachments[virtual] else { break }
                current.generation = first.generation; current.real = real; current.controlling = controlling; current.sequence = 0; current.synced = false
                attachments[virtual] = current; stream = next
            } catch { continue }
        }
        attachments[virtual]?.continuation.finish()
    }

    public func performOpenCodeTabOperation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                            layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws {
        guard !Task.isCancelled else { throw TerminalHostError.openCodeTabs(.cancelled) }
        _ = try await connected()
        guard hello?.supportsOpenCodeTabs == true else { throw TerminalHostError.openCodeTabs(.unsupported) }
        // A conversation attachment uses the same typed opcode but never impersonates a
        // PTY attachment. Its real server attachment scopes membership and authorization.
        let real: UUID
        if let state = attachments[attachmentID] {
            guard state.terminal == id, state.synced, state.generation == generation else { throw TerminalHostError.openCodeTabs(.cancelled) }
            guard state.controlling else { throw TerminalHostError.openCodeTabs(.readOnly) }
            real = state.real
        } else if let state = conversationAttachments[attachmentID] {
            guard state.terminal == id, state.synced, state.generation == generation else { throw TerminalHostError.openCodeTabs(.cancelled) }
            guard state.controlling else { throw TerminalHostError.openCodeTabs(.readOnly) }
            real = state.real
        } else {
            throw TerminalHostError.openCodeTabs(.cancelled)
        }
        let requestID = UUID(), cancellation = OpenCodeTabCancellation()
        try await withTaskCancellationHandler {
            _ = try await request(.openCodeTabOperation(id, real, bridgeID, layoutGeneration, operation), id: requestID, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
            Task { [weak self] in await self?.cancelTabRequest(requestID) }
        }
    }
    private func cancelTabRequest(_ id: UUID) async {
        do { _ = try await request(.cancel(id)) }
        catch { /* A closed channel already fails its waiter; cancellation never reports success. */ }
    }
    public func setOpenCodeTabsPresentation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
                                           layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) async throws {
        _ = try await connected()
        guard hello?.supportsOpenCodeTabs == true else { throw TerminalHostError.openCodeTabs(.unsupported) }
        let real: UUID
        if let state = attachments[attachmentID] {
            guard state.terminal == id, state.synced, state.generation == generation else { throw TerminalHostError.openCodeTabs(.cancelled) }
            real = state.real
        } else if let state = conversationAttachments[attachmentID] {
            guard state.terminal == id, state.synced, state.generation == generation else { throw TerminalHostError.openCodeTabs(.cancelled) }
            real = state.real
        } else {
            throw TerminalHostError.openCodeTabs(.cancelled)
        }
        _ = try await request(.openCodeTabsPresentation(id, real, bridgeID, layoutGeneration, reportSequence, ready))
    }

    public func detach(_ id: UUID) async {
        if let state = attachments.removeValue(forKey: id) {
            state.task?.cancel(); state.continuation.finish()
            _ = try? await request(.detach(state.real))
            return
        }
        await detachConversation(id)
    }

    private func detachConversation(_ id: UUID) async {
        guard let state = conversationAttachments.removeValue(forKey: id) else { return }
        state.task?.cancel(); state.continuation.finish()
        channel?.discard(state.requestID)
        _ = try? await self.request(.detach(state.real))
    }
    public func setFocus(_ id: UUID, focused: Bool) async {
        guard let state = attachments[id], state.synced, state.controlling else { return }
        _ = try? await request(.focus(state.real, focused))
    }

    public func watchClaudePermission(_ terminal: TerminalSessionID,
                                      attachmentID: UUID) async -> AsyncStream<ClaudePermissionRequest?> {
        guard hello?.supportsClaudePermission == true,
              let state = attachments[attachmentID], state.terminal == terminal,
              state.synced, state.controlling,
              let generation = generation,
              let channel, !channel.isClosed else {
            return AsyncStream { $0.finish() }
        }
        let watchID = UUID()
        permissionWatches[watchID] = PermissionWatch(
            terminal: terminal, attachment: attachmentID, generation: generation)
        let pair = AsyncStream<ClaudePermissionRequest?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let request = HostRequest(id: watchID, generation: generation, operation: .watchClaudePermission(
            terminal, state.real, HostRuntimeInfo.currentClaudePermissionRevision))
        let task = Task { [weak self] in
            do {
                let (first, stream) = try await channel.open(request)
                guard first.generation == generation,
                      case .claudePermission(let update) = first.body,
                      update.version == HostRuntimeInfo.currentClaudePermissionRevision,
                      await self?.updatePermissionWatch(watchID, requestID: update.request?.id) == true else {
                    await self?.finishPermissionWatch(watchID)
                    pair.continuation.finish(); return
                }
                pair.continuation.yield(update.request)
                for await packet in stream {
                    guard packet.generation == generation,
                          case .claudePermission(let update) = packet.body,
                          update.version == HostRuntimeInfo.currentClaudePermissionRevision,
                          await self?.updatePermissionWatch(watchID, requestID: update.request?.id) == true else {
                        break
                    }
                    pair.continuation.yield(update.request)
                }
            } catch {}
            await self?.finishPermissionWatch(watchID)
            pair.continuation.finish()
        }
        pair.continuation.onTermination = { [weak self] _ in
            task.cancel()
            Task { await self?.finishPermissionWatch(watchID) }
        }
        return pair.stream
    }

    public func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision,
                                       terminal: TerminalSessionID,
                                       attachmentID: UUID) async throws {
        guard hello?.supportsClaudePermission == true,
              let state = attachments[attachmentID], state.terminal == terminal,
              state.synced, state.controlling,
              let watchID = permissionWatches.first(where: {
                  $0.value.generation == generation && $0.value.terminal == terminal
                      && $0.value.attachment == attachmentID && $0.value.requestID == requestID
              })?.key,
              permissionWatches[watchID] != nil else { throw TerminalHostError.notRunning }
        _ = try await request(.answerClaudePermission(
            terminal, state.real, watchID, requestID, decision,
            HostRuntimeInfo.currentClaudePermissionRevision))
    }

    private func updatePermissionWatch(_ watchID: UUID, requestID: UUID?) async -> Bool {
        guard var watch = permissionWatches[watchID], watch.generation == generation else { return false }
        watch.requestID = requestID
        permissionWatches[watchID] = watch
        return true
    }

    private func finishPermissionWatch(_ watchID: UUID) async {
        permissionWatches.removeValue(forKey: watchID)
    }

    public func revokeClaudePermission(_ requestID: UUID, terminal: TerminalSessionID) async {
        // The watch stream's cancellation/cancel frame is the release path; the
        // Host clears by exact request ID when the last eligible viewer leaves.
    }
    private func control(_ id: TerminalSessionID) throws -> Attachment {
        guard let state = attachments.values.first(where: { $0.terminal == id && $0.controlling && $0.synced }) else {
            // A valid read-only viewer is a normal denial, not a runtime failure.
            if !attachments.values.contains(where: { $0.terminal == id && $0.synced && !$0.controlling }) {
                HostFailureDiagnostics.record("control.inputUnavailable", role: .client, terminal: id, generation: generation)
            }
            throw TerminalHostError.launchFailed("This terminal is not ready for input or is read-only")
        }
        return state
    }
    public func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {
        let state = try control(id); _ = try await request(.input(id, state.real, Data(bytes)))
    }
    public func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {
        let state = try control(id); _ = try await request(.resize(id, state.real, columns, rows))
    }
    public func takeControl(_ id: TerminalSessionID) async throws {
        if let (virtual, state) = attachments.first(where: { $0.value.terminal == id }) {
            _ = try await request(.takeControl(id, state.real)); attachments[virtual]?.controlling = true
        } else if let state = conversationAttachments.values.first(where: { $0.terminal == id }) {
            _ = try await request(.takeControl(id, state.real))
        } else {
            throw HostFailureDiagnostics.notRunning("takeControl.missingAttachment", role: .client, terminal: id, generation: generation)
        }
        for (key, value) in conversationAttachments where value.terminal == id {
            conversationAttachments[key]?.controlling = true
        }
    }
    public func terminate(_ id: TerminalSessionID) async throws { _ = try await request(.terminate(id)) }
    public func terminateForQuit(_ ids: [TerminalSessionID]) async throws { _ = try await request(.terminateForQuit(ids)) }
    public func forget(_ id: TerminalSessionID) async throws { _ = try await request(.forget(id)) }
    public func reviewEndAndForget(_ id: TerminalSessionID) async throws -> HostEndAndForgetReview? {
        let response = try await request(.reviewEndAndForget(id))
        guard case .endAndForgetReview(let review) = response.body else {
            throw HostFailureDiagnostics.notRunning("reviewEndAndForget.response", role: .client,
                                                    request: response.id, terminal: id, generation: generation)
        }
        return review
    }
    public func endAndForget(_ review: HostEndAndForgetReview) async throws {
        _ = try await request(.endAndForget(review))
    }
    public func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] {
        let response = try await request(.preview(id, lines))
        guard case .preview(let lines) = response.body else { throw HostFailureDiagnostics.notRunning("preview.response", role: .client, request: response.id, terminal: id, generation: generation) }; return lines
    }
    public func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws { _ = try await request(.mutation(id, mutation)) }
    public func updateMetadata(_ id: TerminalSessionID, metadata: SessionMetadata) async throws { _ = try await request(.metadata(id, metadata)) }
    public func setAppearance(_ appearance: TerminalAppearance) async { _ = try? await request(.appearance(appearance)) }
    public func loadMoreHistory() async { _ = try? await request(.loadMore) }
    public func moreHistoryAvailable() async -> Bool { hasMore }
    public func stopIfIdle() async throws { _ = try await request(.stopIfIdle) }

    /// Send idle-stop on the same channel that identified the adoption target.
    func stopIfIdle(expected: HostReference) async throws {
        let connection = try await connected()
        try Task.checkCancellation()
        guard let hello, hello.hostID == expected.hostID,
              hello.generation == expected.generation else {
            throw HostLifecycleIssue.wrongOwner
        }
        let response = try await connection.request(
            HostRequest(generation: hello.generation, operation: .stopIfIdle))
        guard response.generation == hello.generation else { throw TerminalHostError.notRunning }
        if case .failure(let error) = response.body { throw error }
        guard case .ok = response.body else { throw TerminalHostError.notRunning }
    }

    /// Only the explicit, user-confirmed maintenance action suspends new work.
    public func setMaintenance(_ active: Bool) { maintenance = active }

    /// Production version lookup for a create or fresh import. The target Host resolves the
    /// same account login shell with this launch spec before it spawns, so this
    /// probe observes the release that launch will actually use rather than an
    /// App build constant.
    static func resolvedOpenCodeVersion(_ spec: TerminalLaunchSpec) async -> String? {
        guard spec.startup?.harness == .opencode else { return nil }
        let environment = HarnessLaunchEnvironment.make(spec, base: ProcessInfo.processInfo.environment)
        let locator = HarnessLocator(shell: spec.executable, environment: environment)
        let resolution = await locator.resolution(for: .opencode)
        await locator.shutdown()
        guard let executable = resolution.url else { return nil }
        let probe = Task.detached {
            try OpenCodeVersionProbe.read(
                executable: executable, environment: environment,
                workingDirectory: spec.workingDirectory, until: .now + .seconds(2)).version
        }
        do {
            return try await withTaskCancellationHandler {
                try await probe.value
            } onCancel: {
                probe.cancel()
            }
        } catch { return nil }
    }

    /// Actor-isolated synchronous teardown. It also witnesses the facade's async
    /// `disconnect()` requirement: closing a connection never terminates a PTY or
    /// stops the Host.
    public func disconnect() async {
        stopped = true
        connecting?.cancel(); connecting = nil
        let existing = attachments; attachments.removeAll()
        for state in existing.values { state.task?.cancel(); state.continuation.finish() }
        let conversations = conversationAttachments; conversationAttachments.removeAll()
        for state in conversations.values { state.task?.cancel(); state.continuation.finish() }
        channel?.close(); channel = nil
    }
}
#endif
