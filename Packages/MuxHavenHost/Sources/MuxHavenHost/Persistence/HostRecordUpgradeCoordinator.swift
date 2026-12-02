#if canImport(Darwin)
import Foundation
import MuxHavenCore

/// Coordinates one durable terminal upgrade across independently owned Hosts.
///
/// The coordinator is a client of the private directory and the owner-qualified
/// facade. It never writes a catalogue, never terminates a PTY itself and never
/// treats a disconnect, a changed generation or a missing process list as an
/// acknowledged source end. Every external phase transition is persisted before
/// or immediately after the corresponding effect so a reopened window, a second
/// coordinator instance or a GUI restart can reconcile the same operation.
public actor HostRecordUpgradeCoordinator {
    /// Resolves the executable a fresh-harness preflight would launch. Production
    /// uses the user's login shell; tests inject a controlled private lookup so
    /// preflight never depends on a globally installed provider.
    public typealias HarnessLookup = @Sendable (HarnessKind, String) async -> URL?
    /// Runs the target-side native OpenCode validation. Production uses the
    /// account login shell; fixtures inject a controlled shell and environment.
    typealias NativeRecoveryValidation = @Sendable (OpenCodeResumeContext, OpenCodeConfigurationReference?) async throws -> Void

    static func defaultHarnessLookup(_ harness: HarnessKind,
                                     directory: String) async -> URL? {
        let spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
        let locator = HarnessLocator(shell: spec.executable,
                                     environment: AgentMessagingOperatorPolicy.removingPeerAnswers(
                                        from: ProcessInfo.processInfo.environment))
        let resolution = await locator.resolution(for: harness)
        await locator.shutdown()
        return resolution.url
    }

    private let directory: HostDirectoryStore
    private let peers: MultiplexedTerminalHost
    private let catalogueBase: URL
    private let harnessLookup: HarnessLookup
    private let resolveOpenCodeVersion: @Sendable (TerminalLaunchSpec) async -> String?
    private let nativeRecoveryValidation: NativeRecoveryValidation

    public init(directory: HostDirectoryStore, peers: MultiplexedTerminalHost) {
        self.directory = directory
        self.peers = peers
        catalogueBase = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        harnessLookup = Self.defaultHarnessLookup
        resolveOpenCodeVersion = RemoteTerminalHost.resolvedOpenCodeVersion
        nativeRecoveryValidation = PersistentTerminalHost.validateNativeRecovery
    }

    init(directory: HostDirectoryStore, peers: MultiplexedTerminalHost,
         catalogueBase: URL, harnessLookup: HarnessLookup? = nil,
         resolveOpenCodeVersion: (@Sendable (TerminalLaunchSpec) async -> String?)? = nil,
         nativeRecoveryValidation: NativeRecoveryValidation? = nil) {
        self.directory = directory
        self.peers = peers
        self.catalogueBase = catalogueBase
        self.harnessLookup = harnessLookup ?? Self.defaultHarnessLookup
        self.resolveOpenCodeVersion = resolveOpenCodeVersion ?? RemoteTerminalHost.resolvedOpenCodeVersion
        self.nativeRecoveryValidation = nativeRecoveryValidation ?? PersistentTerminalHost.validateNativeRecovery
    }

    // MARK: - Review

    public func prepare(recordID: SessionRecordID,
                        restoration: HostRestoration?) async throws -> HostUpgradePlan {
        let snapshot = try await directory.snapshot()
        guard snapshot.maintenanceID == nil else { throw failure(.unavailable) }
        guard let active = snapshot.active,
              let target = snapshot.runtimes.first(where: { $0.key == active }),
              target.phase == .active else {
            throw failure(.unavailable)
        }
        guard let route = try await directory.route(recordID) else {
            throw failure(.wrongOwner)
        }
        guard let source = snapshot.runtimes.first(where: {
            $0.hostID == route.current.host.hostID
        }) else {
            throw failure(.unavailable)
        }
        guard source.key != target.key else {
            // Same-build recovery is an explicit retained-history action, not a
            // normal source-end-and-import upgrade.
            throw failure(.unsupported)
        }
        guard source.namespace == target.namespace else {
            throw failure(.wrongOwner)
        }
        guard source.phase != .retired else {
            throw failure(.unavailable)
        }
        let sourcePeer = try await peers.peer(for: source.key)
        let session = try await sourceSession(recordID: recordID, route: route,
                                              peer: sourcePeer)
        // Home has no resume ID. Its owning catalogue, not the coordinator,
        // supplies the validated storage/configuration and ordered native tabs.
        let selected: HostRestoration? = session.surface == .conversation && restoration == nil
            ? nil : try resolvedRestoration(session: session, requested: restoration, recordID: recordID)
        let context: HostRecreateContext
        do {
            context = try await sourcePeer.reviewForUpgrade(recordID: recordID,
                                                            restoration: selected)
        } catch {
            throw failure(issue(from: error) ?? .recoveryUnavailable)
        }
        let targetPeer = try await peers.peer(for: target.key)
        try await preflightTarget(target: target, context: context,
                                  peer: targetPeer, requireActive: true)
        return HostUpgradePlan(id: UUID(), route: route, target: target.key,
                               context: context)
    }

    // MARK: - Execute

    public func execute(_ reviewed: HostUpgradePlan) async throws -> HostUpgradeStatus {
        try await peers.coordinateLifecycleOperation(reviewed.id) {
            try await self.performExecute(reviewed)
        }
    }

    private func performExecute(_ plan: HostUpgradePlan) async throws -> HostUpgradeStatus {
        var status = try await directory.upgrade(plan.id)
        if let existing = try await directory.upgradePlan(plan.id) {
            guard existing == plan else { throw failure(.wrongOwner) }
        }
        if status == nil {
            // Persist the reviewed intent before any external effect.
            try await directory.reserveUpgrade(plan)
            status = try await directory.upgrade(plan.id)
        }
        guard var current = status else { throw failure(.unavailable) }
        switch current.phase {
        case .committed:
            return current
        case .cancelled:
            throw failure(.staleReview)
        case .failed:
            current = try await directory.retryUpgrade(plan)
        default:
            break
        }

        let existingReceipt = try await directory.sourceEnd(operationID: plan.id)
        if existingReceipt == nil, current.phase == .prepared {
            // Only the executor that owns the pre-effect phase runs the review.
            // An `endingSource` operation already has a durable pending intent
            // owned by another executor; a second independent observer joins
            // the exact owner-side end, whose own admission revalidates the
            // route/context/counter before any destructive step. It must not
            // rerun this preflight and fail the active effect for its pending
            // unconfirmed intent.
            do {
                try await preflightBeforeEnd(plan)
            } catch {
                try? await markFailed(plan, expected: current.phase,
                                      issue: issue(from: error) ?? .staleReview)
                throw error
            }
        } else if existingReceipt == nil, current.phase == .endingSource,
                  current.issue != nil {
            // `retryUpgrade` reopens a failed receipt-less operation at
            // `endingSource` with its failure issue retained as a visible marker
            // and a new private per-operation validation token. The source may
            // still be live and no destination check has run for this instance.
            // Validate only the pinned target — never the source cleanup review
            // of another executor's pending intent — then atomically consume the
            // exact token so a stale success cannot authorize a later retry and a
            // losing validation failure cannot fail a winner's consumed instance.
            guard let validation = try await directory.retryValidation(plan.id) else {
                throw failure(.staleReview)
            }
            var joined = false
            if validation.state == .pending {
                do {
                    try await preflightRetryTarget(plan)
                } catch {
                    let decision = try await directory.failUpgradeRetry(
                        plan, token: validation.token,
                        issue: issue(from: error) ?? .staleReview)
                    guard decision == .joined else { throw error }
                    joined = true
                }
            }
            if !joined {
                switch try await directory.confirmUpgradeRetryTarget(
                    plan, token: validation.token) {
                case .consumed, .joined:
                    break
                case .failed, .stale:
                    throw failure(.staleReview)
                }
            }
        }
        if current.phase == .prepared {
            current = try await advance(from: current, to: .endingSource)
        }

        var receipt = try await directory.sourceEnd(operationID: plan.id)
        if receipt == nil {
            guard current.phase == .endingSource else { throw failure(.staleReview) }
            let sourcePeer = try await sourcePeer(for: plan)
            // Persist the non-revocable admission before any possible submission.
            // A concurrent receipt from another executor is reconciled, but a
            // changed route/plan or an unconfirmed retry instance is not admitted.
            do {
                _ = try await directory.admitSourceEnd(plan)
            } catch {
                receipt = try await directory.sourceEnd(operationID: plan.id)
                guard receipt != nil else { throw error }
            }
            if receipt == nil {
                do {
                    receipt = try await sourcePeer.endForUpgrade(plan)
                } catch {
                    // A lost reply may hide an already-committed receipt. Re-read
                    // the durable directory. Without that receipt the admitted
                    // call may still arrive/execute, so a failed/reopenable
                    // successor is never written; the operation retains pending
                    // uncertainty even when this transport failed pre-forward.
                    receipt = try await directory.sourceEnd(operationID: plan.id)
                    guard receipt != nil else { throw error }
                }
            }
            guard let receipt else { throw failure(.sourceEndUnconfirmed) }
            do {
                try await directory.recordSourceEnd(receipt)
            } catch {
                if let saved = try await directory.sourceEnd(operationID: plan.id),
                   saved == receipt {
                    // Another coordinator committed the same exact receipt.
                } else {
                    try? await markFailed(plan, expected: .endingSource,
                                          issue: issue(from: error) ?? .storageUnavailable)
                    throw error
                }
            }
        }
        guard let receipt else { throw failure(.sourceEndUnconfirmed) }
        if let latest = try await directory.upgrade(plan.id) {
            if latest.phase == .endingSource {
                current = try await advance(from: latest, to: .sourceEnded)
            } else {
                current = latest
            }
        }
        switch current.phase {
        case .sourceEnded, .authorizedRecovery:
            current = try await advance(from: current, to: .importingTarget)
        case .importingTarget, .startingTarget, .committed, .failed:
            break
        default:
            throw failure(.staleReview)
        }
        if current.phase == .committed { return current }
        if current.phase == .failed {
            throw failure(current.issue ?? .staleReview)
        }
        let targetPeer = try await peers.peer(for: plan.target)
        do {
            return try await targetPeer.importForUpgrade(.ended(receipt),
                                                         operationID: plan.id)
        } catch {
            if let reconciled = try await directory.upgrade(plan.id),
               reconciled.phase == .committed {
                return reconciled
            }
            let current = try await directory.upgrade(plan.id)
            if let current, current.phase != .failed, current.phase != .committed {
                try? await markFailed(plan, expected: current.phase,
                                      issue: issue(from: error) ?? .targetOutcomeUnknown)
            }
            throw error
        }
    }

    private func preflightBeforeEnd(_ plan: HostUpgradePlan) async throws {
        let snapshot = try await directory.snapshot()
        guard let route = try await directory.route(plan.route.recordID),
              route == plan.route else {
            throw failure(.staleReview)
        }
        guard let source = snapshot.runtimes.first(where: {
            $0.hostID == plan.route.current.host.hostID
        }), source.phase != .retired else {
            throw failure(.unavailable)
        }
        let sourcePeer = try await peers.peer(for: source.key)
        _ = try await sourceSession(recordID: plan.route.recordID, route: route,
                                    peer: sourcePeer)
        let latest = try await sourcePeer.reviewForUpgrade(
            recordID: plan.route.recordID, restoration: plan.context.restoration)
        guard latest == plan.context else { throw failure(.staleReview) }
        guard let target = snapshot.runtimes.first(where: { $0.key == plan.target }) else {
            throw failure(.unavailable)
        }
        let targetPeer = try await peers.peer(for: plan.target)
        try await preflightTarget(target: target, context: plan.context,
                                  peer: targetPeer, requireActive: false)
    }

    /// Nondestructive destination validation for an explicitly reopened,
    /// receipt-less retry. It deliberately does not rerun the source cleanup
    /// review: another executor may already own the shared pending intent.
    private func preflightRetryTarget(_ plan: HostUpgradePlan) async throws {
        let snapshot = try await directory.snapshot()
        guard let target = snapshot.runtimes.first(where: { $0.key == plan.target }) else {
            throw failure(.unavailable)
        }
        let targetPeer = try await peers.peer(for: plan.target)
        try await preflightTarget(target: target, context: plan.context,
                                  peer: targetPeer, requireActive: false)
    }

    private func sourceSession(recordID: SessionRecordID, route: HostRecordRoute,
                               peer: any HostLifecyclePeer) async throws -> TerminalSession {
        guard await peer.availabilityProblem() == nil else {
            throw failure(.unavailable)
        }
        let rows = await peer.sessions()
        guard let session = rows.first(where: {
            $0.recordID == recordID && $0.id == route.current.terminalID
        }) else {
            throw failure(.staleReview)
        }
        return session
    }

    private func resolvedRestoration(session: TerminalSession,
                                     requested: HostRestoration?,
                                     recordID: SessionRecordID) throws -> HostRestoration {
        if let requested { return requested }
        let harness = session.recoveryHarness ?? session.harness
        switch harness {
        case .shell:
            guard let directory = safeDirectory(session.workingDirectory) else {
                throw failure(.recoveryUnavailable)
            }
            return .shell(directory: directory)
        case .opencode:
            guard var resume = session.openCodeResume, resume.isValid else {
                throw failure(.recoveryUnavailable)
            }
            resume.launch.bridgeID = nil
            if resume.configuration == nil {
                resume.configuration = session.openCodeConfiguration
            }
            return .openCode(resume)
        case .claudeCode, .codexCLI:
            // Live host upgrades need an explicit fresh-harness/shell choice;
            // Restore Session uses the retained-recovery path instead.
            throw failure(.unsupported)
        }
    }

    private func sourcePeer(for plan: HostUpgradePlan) async throws -> any HostLifecyclePeer {
        let snapshot = try await directory.snapshot()
        guard let source = snapshot.runtimes.first(where: {
            $0.hostID == plan.route.current.host.hostID
        }), source.phase != .retired else {
            throw failure(.unavailable)
        }
        return try await peers.peer(for: source.key)
    }

    private func advance(from current: HostUpgradeStatus,
                         to phase: HostUpgradePhase) async throws -> HostUpgradeStatus {
        // Re-reading the expected phase here could turn a lost CAS into a backward transition.
        do {
            try await directory.advance(
                HostUpgradeStatus(id: current.id, phase: phase, source: current.source,
                                  target: current.target, issue: nil),
                expected: current.phase)
        } catch let issue as HostLifecycleIssue where issue == .staleReview {
            guard let latest = try await directory.upgrade(current.id),
                  latest.source == current.source,
                  current.target == nil || latest.target == current.target,
                  latest.issue == nil, Self.isAtLeast(latest.phase, phase) else {
                throw issue
            }
            return latest
        }
        guard let latest = try await directory.upgrade(current.id) else {
            throw failure(.unavailable)
        }
        return latest
    }

    private func markFailed(_ plan: HostUpgradePlan, expected: HostUpgradePhase,
                            issue: HostLifecycleIssue) async throws {
        guard let current = try await directory.upgrade(plan.id),
              current.phase == expected, current.phase != .committed else { return }
        try await directory.advance(
            HostUpgradeStatus(id: plan.id, phase: .failed, source: current.source,
                              target: current.target, issue: issue),
            expected: expected)
    }

    // MARK: - Status and cancellation

    /// The exact retained operation for a record, used to reopen a failed or
    /// uncertain replacement without minting a second operation UUID. The
    /// durable directory remains the source of truth across GUI/window loss.
    public func retainedUpgrade(recordID: SessionRecordID) async throws
        -> (plan: HostUpgradePlan, status: HostUpgradeStatus)? {
        try await directory.retainedUpgrade(recordID: recordID)
    }

    public func status(_ operationID: UUID) async throws -> HostUpgradeStatus {
        if let upgrade = try await directory.upgrade(operationID) { return upgrade }
        if let recovery = try await directory.lifecycleStatus(operationID) { return recovery }
        throw failure(.unavailable)
    }

    public func cancel(_ operationID: UUID) async throws -> HostUpgradeStatus {
        if let status = try await directory.upgrade(operationID) {
            guard status.phase == .prepared else { return status }
            do {
                try await directory.advance(
                    HostUpgradeStatus(id: operationID, phase: .cancelled,
                                      source: status.source, target: nil, issue: nil),
                    expected: .prepared)
            } catch let issue as HostLifecycleIssue where issue == .staleReview {
                return try await self.status(operationID)
            }
            return try await self.status(operationID)
        }
        if let recovery = try await directory.lifecycleStatus(operationID) {
            switch recovery.phase {
            case .committed, .failed:
                return recovery
            default:
                return try await directory.cancelRecovery(operationID)
            }
        }
        throw failure(.unavailable)
    }

    // MARK: - Retained-history recovery

    public func prepareRecovery(recordID: SessionRecordID, restoration: HostRestoration,
                                operationID: UUID) async throws -> HostRecoveryReview {
        let snapshot = try await directory.snapshot()
        guard snapshot.maintenanceID == nil else { throw failure(.unavailable) }
        guard let active = snapshot.active,
              let target = snapshot.runtimes.first(where: { $0.key == active }),
              target.phase == .active else {
            throw failure(.unavailable)
        }
        let evidence = try await recoveryEvidence(recordID: recordID, restoration: restoration,
                                                  expectedReason: nil)
        let targetPeer = try await peers.peer(for: target.key)
        try await preflightTarget(target: target, context: evidence.context,
                                  peer: targetPeer, requireActive: true)
        if evidence.reason == .interrupted, target.key == evidence.source.key {
            guard let info = await targetPeer.runtimeInfo(),
                  info.generation != evidence.route.current.host.generation else {
                throw failure(.wrongOwner)
            }
        }
        return HostRecoveryReview(id: operationID, route: evidence.route,
                                  context: evidence.context,
                                  observedOwner: evidence.route.current.host,
                                  reason: evidence.reason)
    }

    /// Explicit read-only reconciliation for an ordinary-end fact whose original
    /// publication failed. It re-verifies the exact canonical attempt (record,
    /// terminal, original generation, non-live process and confirmed owned
    /// cleanup) and the directory's ended operation, then republishes only that
    /// positive fact. It never repeats an end or cleanup and cannot reconstruct
    /// a missing PTY observation from a cleanup receipt alone.
    public func publishOrdinaryEndFact(recordID: SessionRecordID) async throws
        -> HostOrdinaryEndFact {
        let snapshot = try await directory.snapshot()
        guard let route = try await directory.route(recordID) else {
            throw failure(.wrongOwner)
        }
        guard let source = snapshot.runtimes.first(where: {
            $0.hostID == route.current.host.hostID
        }) else {
            throw failure(.unavailable)
        }
        guard source.phase != .retiring else {
            throw failure(.cleanupIncomplete)
        }
        let catalogue = try sourceCatalogueDirectory(source)
        let store: SessionStore
        do {
            store = try SessionStore(directory: catalogue, readOnly: true, managed: true)
        } catch {
            throw failure(.recoveryUnavailable)
        }
        guard let record = try? store.record(id: recordID) else {
            throw failure(.recoveryUnavailable)
        }
        let observable: Bool
        do {
            observable = try store.hasObservedProcessEnd(
                recordID: recordID, terminalID: record.terminal.id,
                host: route.current.host)
        } catch {
            throw failure(.recoveryUnavailable)
        }
        guard store.hostID == source.hostID,
              record.terminal.id == route.current.terminalID,
              record.generation == route.current.host.generation,
              hasOwnerObservedPTYEnd(record),
              observable else {
            throw failure(.recoveryUnavailable)
        }
        guard try endedAttemptHasConfirmedCleanup(
                store: store, record: record, source: source),
              let attempt = try await directory.attemptState(
                recordID: recordID, terminalID: route.current.terminalID),
              attempt.state == .ended,
              attempt.outcome == .ended,
              try store.hasUnresolvedTransferEnds(hostID: source.hostID) == false else {
            throw failure(.recoveryUnavailable)
        }
        let fact = HostOrdinaryEndFact(
            recordID: recordID, operationID: attempt.operationID,
            terminal: route.current)
        do {
            try await directory.recordOrdinaryEnd(fact)
        } catch let issue as HostLifecycleIssue {
            throw failure(issue)
        }
        return fact
    }

    public func recover(_ reviewed: HostRecoveryReview) async throws -> HostUpgradeStatus {
        try await peers.coordinateLifecycleOperation(reviewed.id) {
            try await self.performRecover(reviewed)
        }
    }

    private func performRecover(_ review: HostRecoveryReview) async throws -> HostUpgradeStatus {
        if let status = try await directory.lifecycleStatus(review.id) {
            if status.phase == .committed { return status }
            if status.phase == .failed {
                throw failure(status.issue ?? .targetOutcomeUnknown)
            }
        }
        if let stored = try await directory.recoveryReview(review.id) {
            guard stored == review else { throw failure(.wrongOwner) }
            if let operation = try await directory.targetOperation(review.id),
               operation.terminalID != nil {
                return try await importRecovery(review)
            }
            try await directory.reserveRecovery(review)
            try await validateRecovery(review)
            return try await importRecovery(review)
        }
        try await directory.reserveRecovery(review)
        guard try await directory.recoveryReview(review.id) == review else {
            throw failure(.wrongOwner)
        }
        try await validateRecovery(review)
        return try await importRecovery(review)
    }

    private func importRecovery(_ review: HostRecoveryReview) async throws -> HostUpgradeStatus {
        let operation = try await directory.targetOperation(review.id)
        let build: HostBuildKey
        if let pinned = operation?.build {
            build = pinned
        } else {
            build = try await pinnedTargetBuild(review)
        }
        let peer = try await peers.peer(for: build)
        do {
            return try await peer.importForUpgrade(.reviewedRecovery(review),
                                                   operationID: review.id)
        } catch {
            if let reconciled = try await directory.lifecycleStatus(review.id),
               reconciled.phase == .committed {
                return reconciled
            }
            throw error
        }
    }

    private func pinnedTargetBuild(_ review: HostRecoveryReview) async throws -> HostBuildKey {
        let snapshot = try await directory.snapshot()
        guard let active = snapshot.active else { throw failure(.unavailable) }
        guard let runtime = snapshot.runtimes.first(where: { $0.key == active }),
              runtime.phase == .active else { throw failure(.unavailable) }
        return active
    }

    private func validateRecovery(_ review: HostRecoveryReview) async throws {
        let evidence = try await recoveryEvidence(
            recordID: review.route.recordID,
            restoration: review.context.restoration,
            expectedReason: review.reason)
        guard evidence.route == review.route,
              evidence.context == review.context,
              evidence.reason == review.reason else {
            throw failure(.staleReview)
        }
        guard let operation = try await directory.targetOperation(review.id),
              let build = operation.build else {
            throw failure(.wrongOwner)
        }
        let snapshot = try await directory.snapshot()
        guard let target = snapshot.runtimes.first(where: { $0.key == build }),
              target.phase == .active || target.phase == .draining else {
            throw failure(.invalidRuntime)
        }
        let peer = try await peers.peer(for: build)
        try await preflightTarget(target: target, context: review.context,
                                  peer: peer, requireActive: false)
    }

    private struct RecoveryEvidence {
        let source: HostRuntimeRecord
        let route: HostRecordRoute
        let context: HostRecreateContext
        let reason: SessionRetentionReason
    }

    private func recoveryEvidence(recordID: SessionRecordID,
                                  restoration: HostRestoration,
                                  expectedReason: SessionRetentionReason?) async throws
        -> RecoveryEvidence {
        let snapshot = try await directory.snapshot()
        guard let route = try await directory.route(recordID) else {
            throw failure(.wrongOwner)
        }
        guard let source = snapshot.runtimes.first(where: {
            $0.hostID == route.current.host.hostID
        }) else {
            throw failure(.unavailable)
        }
        guard source.phase != .retiring else { throw failure(.cleanupIncomplete) }
        let catalogue = try sourceCatalogueDirectory(source)
        let store: SessionStore
        do {
            store = try SessionStore(directory: catalogue, readOnly: true, managed: true)
        } catch {
            throw failure(.recoveryUnavailable)
        }
        guard store.hostID == source.hostID,
              let record = try? store.record(id: recordID),
              record.terminal.id == route.current.terminalID,
              record.generation == route.current.host.generation,
              !record.terminal.process.isLive else {
            throw failure(.recoveryUnavailable)
        }
        let reason = record.terminal.retentionReason ?? .naturalExit
        if let expectedReason, reason != expectedReason { throw failure(.staleReview) }
        let processEnd: SessionStore.ProcessEndRecord?
        do {
            processEnd = try store.processEndRecord(
                recordID: recordID, terminalID: route.current.terminalID,
                host: route.current.host)
        } catch {
            throw failure(.recoveryUnavailable)
        }
        if reason == .interrupted {
            // A durable `.terminating` intent survives reconcile as an
            // unresolved process-end marker. Host disappearance is not an end,
            // ordinary interruption, or permission to transfer its charge.
            guard processEnd == nil else { throw failure(.cleanupIncomplete) }
            if record.terminal.surface == .conversation {
                guard try !store.unresolvedConversationStops().contains(where: { $0.terminal == route.current }),
                      try store.attemptCleanup(recordID: recordID, terminalID: route.current.terminalID,
                        host: route.current.host) != .unconfirmed else { throw failure(.cleanupIncomplete) }
            }
        } else {
            if record.terminal.surface == .conversation {
                guard let stop = try store.confirmedConversationEnd(recordID: recordID, terminal: route.current),
                      let retained = try await directory.conversationStop(stop.identity), retained.receipt == stop,
                      retained.cleanupConfirmed,
                      let attempt = try await directory.attemptState(recordID: recordID,
                        terminalID: route.current.terminalID), attempt.operationID == stop.identity.allocationID,
                      attempt.state == .ended, attempt.outcome == .ended,
                      try !store.hasUnresolvedTransferEnds(hostID: source.hostID) else { throw failure(.recoveryUnavailable) }
            } else {
            guard processEnd?.state == .observed,
                  try endedAttemptHasConfirmedCleanup(
                    store: store, record: record, source: source),
                  let attempt = try await directory.attemptState(
                    recordID: recordID, terminalID: route.current.terminalID),
                  attempt.state == .ended,
                  attempt.outcome == .ended,
                  try store.hasUnresolvedTransferEnds(hostID: source.hostID) == false else {
                throw failure(.recoveryUnavailable)
            }
            }
        }
        let destination: HostRestoration
        if record.terminal.surface == .conversation, case .openCode(let explicit) = restoration {
            destination = .openCodeConversation(try PersistentTerminalHost.conversationRestoration(for: explicit,
                saved: store.conversationRestoration(terminalID: route.current.terminalID)))
        } else { destination = restoration }
        let context = HostRecreateContext(
            recordID: recordID,
            metadata: SessionMetadata(group: record.terminal.metadata?.group,
                                      customName: record.terminal.metadata?.customName,
                                      pinned: record.terminal.metadata?.pinned ?? false),
            restoration: destination,
            sourceRevision: try store.upgradeContextRevision(recordID: recordID))
        try validateRecoveryRestoration(destination, matches: record)
        return RecoveryEvidence(source: source, route: route, context: context,
                                reason: reason)
    }

    // MARK: - Shared preflight

    private func preflightTarget(target: HostRuntimeRecord, context: HostRecreateContext,
                                 peer: any HostLifecyclePeer,
                                 requireActive: Bool) async throws {
        guard target.phase != .retired, target.phase != .retiring else {
            throw failure(.invalidRuntime)
        }
        if requireActive {
            guard target.phase == .active else { throw failure(.unavailable) }
        } else {
            guard target.phase == .active || target.phase == .draining else {
                throw failure(.invalidRuntime)
            }
        }
        guard await peer.availabilityProblem() == nil,
              let info = await peer.runtimeInfo(),
              info.hostID == target.hostID,
              info.buildIdentity?.hostBuild?.key == target.key,
              info.generation != nil,
              info.supportsHostLifecycle,
              info.supportsRecordTransfer else {
            throw failure(.unsupported)
        }
        // The target Host's advertised launch policy is authoritative. The
        // native-recovery check below resolves an executable in this App's
        // environment, so it can succeed for a 2.4 resume even when the target
        // Host is revision 5; the source end is non-revocable, so reject that
        // combination here before any destructive step.
        if case .openCode = context.restoration {
            do {
                try HostHello.validateOpenCodeLaunch(
                    required: true,
                    providerVersion: context.restoration.openCodeProviderVersion,
                    launchRevision: info.openCodeLaunchRevision,
                    sharedServiceRevision: info.openCodeSharedServiceRevision)
            } catch {
                throw failure(.recoveryUnavailable)
            }
        }
        // An older target's HostRestoration decoder has no `.claudeCode` case and
        // would reopen a fresh Claude session. Refuse before reserving the review.
        if case .claudeCode = context.restoration, !info.supportsClaudeRecovery {
            throw failure(.unsupported)
        }
        // A fresh Claude replacement needs the same six-hook launch contract.
        // An older target would silently start the legacy hook set instead.
        if case .freshHarness(.claudeCode, _, _) = context.restoration,
           !info.supportsClaudeRecovery {
            throw failure(.unsupported)
        }
        try await directory.validateRestoration(context.restoration)
        let workingDirectory: String
        switch context.restoration {
        case .openCodeConversation(let restoration):
            // The target Host's launch revision also selects its native GUI admission:
            // revision 5 keeps the historical exact 2.2.5 rule, revision 6 keeps the
            // exact 2.2.5/2.2.7 pair, and revision 7+ adds the verified 2.4 line. The
            // local native-recovery check below resolves this App's executable, so it
            // cannot prove that the target Host admits the saved release's event contract.
            guard info.supportsSurfaceLifecycle,
                  info.admitsNativeConversation(restoration.launch.reportedVersion) else {
                throw failure(.unsupported)
            }
            workingDirectory = restoration.launch.workingDirectory
        case .shell(let directory):
            workingDirectory = directory
        case .openCode(let resume):
            workingDirectory = resume.launch.workingDirectory
        case .freshHarness(_, let directory, _):
            workingDirectory = directory
        case .claudeCode(_, let directory):
            workingDirectory = directory
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workingDirectory,
                                             isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: workingDirectory),
              FileManager.default.isExecutableFile(atPath: workingDirectory) else {
            throw failure(.recoveryUnavailable)
        }
        switch context.restoration {
        case .openCodeConversation(let restoration):
            if let configuration = restoration.configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw failure(.recoveryUnavailable) }
            }
            for tab in restoration.tabs {
                do {
                    try await nativeRecoveryValidation(
                        OpenCodeResumeContext(sessionID: tab, launch: restoration.launch,
                            configuration: restoration.configuration), restoration.configuration)
                } catch { throw failure(issue(from: error) ?? .recoveryUnavailable) }
            }
        case .shell:
            break
        case .openCode(let resume):
            if let configuration = resume.configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw failure(.recoveryUnavailable) }
            }
            do {
                try await nativeRecoveryValidation(
                    resume, resume.configuration)
            } catch {
                throw failure(issue(from: error) ?? .recoveryUnavailable)
            }
        case .freshHarness(let harness, let directory, let configuration):
            if let configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw failure(.recoveryUnavailable) }
            }
            if harness == .opencode {
                // Match the fresh spec constructed by the target's importedSpec;
                // no saved source version describes this new conversation.
                var spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
                spec.harness = harness
                spec.startup = HarnessStartup(harness: harness)
                spec.openCodeConfiguration = configuration
                guard let version = await resolveOpenCodeVersion(spec) else {
                    throw failure(.recoveryUnavailable)
                }
                do {
                    try HostHello.validateOpenCodeLaunch(
                        required: true, providerVersion: version,
                        launchRevision: info.openCodeLaunchRevision,
                        sharedServiceRevision: info.openCodeSharedServiceRevision)
                } catch {
                    throw failure(.recoveryUnavailable)
                }
            } else if harness != .shell {
                guard await harnessLookup(harness, directory) != nil else {
                    throw failure(.recoveryUnavailable)
                }
            }
        case .claudeCode(_, let directory):
            guard await harnessLookup(.claudeCode, directory) != nil else {
                throw failure(.recoveryUnavailable)
            }
        }
    }

    private func validateRestoration(_ restoration: HostRestoration,
                                     matches record: RetainedSession) throws {
        switch restoration {
        case .openCodeConversation(let requested):
            guard record.terminal.surface == .conversation,
                  record.terminal.workingDirectory == requested.launch.workingDirectory,
                  record.terminal.openCodeConfiguration == requested.configuration,
                  (record.terminal.openCodeConversationTabs ?? []) == requested.tabs,
                  record.terminal.openCodeConversationSelected == requested.selected else {
                throw failure(.staleReview)
            }
            if let resume = record.terminal.openCodeResume {
                var launch = resume.launch
                launch.bridgeID = nil
                guard launch == requested.launch else { throw failure(.staleReview) }
            }
        case .shell(let directory):
            guard directory == record.terminal.workingDirectory else {
                throw failure(.staleReview)
            }
        case .openCode(let requested):
            guard var saved = record.terminal.openCodeResume else {
                throw failure(.recoveryUnavailable)
            }
            saved.launch.bridgeID = nil
            if saved.configuration == nil { saved.configuration = record.terminal.openCodeConfiguration }
            var normalized = requested
            normalized.launch.bridgeID = nil
            if normalized.configuration == nil {
                normalized.configuration = record.terminal.openCodeConfiguration
            }
            guard normalized.sessionID == saved.sessionID,
                  normalized.launch == saved.launch,
                  normalized.configuration == saved.configuration else {
                throw failure(.staleReview)
            }
        case .freshHarness(_, let directory, let configuration):
            guard directory == record.terminal.workingDirectory else {
                throw failure(.staleReview)
            }
            if let configuration, configuration != record.terminal.openCodeConfiguration {
                throw failure(.staleReview)
            }
        case .claudeCode(let requested, let directory):
            // A reviewed Claude restore survives the source termination's
            // state/title changes. Keep the stable UUID and directory checks;
            // process, route, generation and cleanup checks still fail closed.
            guard record.terminal.harness == .claudeCode,
                  directory == record.terminal.workingDirectory,
                  requested.hasResumableIdentity,
                  let saved = record.terminal.claudeCodeSession,
                  saved.sessionID == requested.sessionID,
                  saved.hasResumableIdentity else {
                throw failure(.staleReview)
            }
        }
    }

    /// Ordinary-end history needs the owner's retained affirmative process exit.
    /// Restart reconciliation synthesizes `.interrupted` without observing the
    /// PTY, `.unavailable` records an absence of evidence, and `.failedToStart`
    /// never created a PTY. None of those, nor a cleanup receipt, is proof of an
    /// observed end. The exhaustive switch requires future process projections
    /// to state their classification explicitly.
    private func hasOwnerObservedPTYEnd(_ record: RetainedSession) -> Bool {
        switch record.terminal.process {
        case .exited:
            return true
        case .starting, .running, .interrupted, .terminating, .failedToStart,
             .unavailable:
            return false
        }
    }

    /// Ended historical recovery needs affirmative cleanup for this exact attempt
    /// (record, terminal, HostID and original generation), never merely the
    /// absence of an unresolved row. An unreadable/mismatched row fails closed.
    private func endedAttemptHasConfirmedCleanup(store: SessionStore,
                                                 record: RetainedSession,
                                                 source: HostRuntimeRecord) throws -> Bool {
        do {
            return try store.attemptCleanup(
                recordID: record.id, terminalID: record.terminal.id,
                host: HostReference(hostID: source.hostID, generation: record.generation))
                == .confirmed
        } catch {
            throw failure(.recoveryUnavailable)
        }
    }

    /// Retained recovery keeps the SOURCE attempt identity, metadata and
    /// independent context counter as the authorization anchor. The DESTINATION
    /// is an explicitly reviewed repair, so a confirmed child->parent, root,
    /// storage or configuration change is validated by the target Host's native
    /// OpenCode proposal/recovery rules in `preflightTarget`, not by requiring
    /// it to equal the old saved descriptor. Live upgrades keep the strict
    /// `validateRestoration` equality above.
    private func validateRecoveryRestoration(_ restoration: HostRestoration,
                                             matches record: RetainedSession) throws {
        switch restoration {
        case .openCodeConversation:
            guard record.terminal.surface == .conversation,
                  record.terminal.harness == .opencode else { throw failure(.recoveryUnavailable) }
        case .shell(let directory):
            guard safeDirectory(directory) != nil else {
                throw failure(.recoveryUnavailable)
            }
        case .openCode(let requested):
            guard record.terminal.openCodeResume != nil
                    || record.terminal.harness == .opencode,
                  requested.launch.bridgeID == nil,
                  requested.isValid else {
                throw failure(.recoveryUnavailable)
            }
        case .freshHarness(let harness, let directory, let configuration):
            guard safeDirectory(directory) != nil,
                  harness == .shell || harness.launchCommand != nil else {
                throw failure(.recoveryUnavailable)
            }
            if let configuration, safeDirectory(configuration.path) == nil {
                throw failure(.recoveryUnavailable)
            }
        case .claudeCode(let session, let directory):
            // Termination and later status changes may alter state, title or
            // transcript. The reviewed authorization is the exact conversation
            // identity in the retained source record, not a full snapshot.
            guard record.terminal.harness == .claudeCode,
                  directory == record.terminal.workingDirectory,
                  session.hasResumableIdentity,
                  let saved = record.terminal.claudeCodeSession,
                  saved.sessionID == session.sessionID,
                  saved.hasResumableIdentity else {
                throw failure(.recoveryUnavailable)
            }
        }
    }

    private func sourceCatalogueDirectory(_ runtime: HostRuntimeRecord) throws -> URL {
        do {
            return try HostServicePaths.managedCatalogueDirectory(
                namespace: runtime.namespace, build: runtime.key, base: catalogueBase)
        } catch {
            throw failure(.storageUnavailable)
        }
    }

    private func safeDirectory(_ value: String) -> String? {
        value.hasPrefix("/") && value.utf8.count <= 8_192
            && !value.utf8.contains(0) ? value : nil
    }

    private static func isAtLeast(_ value: HostUpgradePhase,
                                  _ other: HostUpgradePhase) -> Bool {
        let order: [HostUpgradePhase] = [.prepared, .endingSource, .sourceEnded,
                                         .authorizedRecovery, .importingTarget,
                                         .startingTarget, .committed]
        guard let left = order.firstIndex(of: value),
              let right = order.firstIndex(of: other) else { return false }
        return left >= right
    }

    private func issue(from error: any Error) -> HostLifecycleIssue? {
        if let issue = error as? HostLifecycleIssue { return issue }
        guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
        return HostLifecycleIssue(rawValue: raw)
    }

    private func failure(_ issue: HostLifecycleIssue) -> TerminalHostError {
        .launchFailed(issue.rawValue)
    }
}
#endif
