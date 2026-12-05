import Foundation
import MuxHavenCore

extension PersistentTerminalHost: HostLifecyclePeer {
    // MARK: - Source review

    public func reviewForUpgrade(recordID: SessionRecordID,
                                 restoration: HostRestoration?) async throws -> HostRecreateContext {
        let policy = try requireLifecyclePolicy()
        guard let record = try store.record(id: recordID) else {
            throw TerminalHostError.unknownTerminal
        }
        try requireNoMaintenanceMutation(recordID: record.id)
        guard let route = try await policy.route(recordID: recordID),
              route.current.host.hostID == hostID,
              route.current.terminalID == record.terminal.id,
              route.current.host.generation == record.generation else {
            throw lifecycleFailure(.wrongOwner)
        }
        try requireNoMaintenanceMutation(recordID: record.id)
        guard try store.isAttemptTransferred(terminalID: record.terminal.id) == false else {
            throw lifecycleFailure(.wrongOwner)
        }
        try requireReviewedCleanup(record: record, host: route.current.host)
        if !record.terminal.process.isLive {
            // Ended history always needs the committed ended attempt and its
            // cleanup acknowledgement, even when a retained Local screen still
            // exists. A live owner read below only refreshes those final facts.
            try await requireDurableEndedSource(record: record, route: route, policy: policy)
            try requireNoMaintenanceMutation(recordID: record.id)
        }
        let reconciled: HostSourceEndLiveState?
        if try await local.surfaceSourceEndLiveStateIfPresent(record.terminal.id) == nil {
            if record.terminal.process.isLive {
                throw lifecycleFailure(.staleReview)
            }
            reconciled = nil
        } else {
            reconciled = try await reconcileLiveSourceFacts(
                recordID: recordID, terminalID: record.terminal.id)
        }
        try requireNoMaintenanceMutation(recordID: record.id)
        guard let current = try store.record(id: recordID),
              current.terminal.id == record.terminal.id,
              current.generation == record.generation else {
            throw lifecycleFailure(.wrongOwner)
        }
        let selected = try await resolvedRestoration(for: current.terminal,
                                                     requested: restoration)
        try requireNoMaintenanceMutation(recordID: record.id)
        try validateRestoration(selected, matches: current)
        guard let latest = try store.record(id: recordID),
              latest.terminal.id == record.terminal.id,
              latest.generation == record.generation else {
            throw lifecycleFailure(.wrongOwner)
        }
        guard try await policy.route(recordID: recordID) == route else {
            throw lifecycleFailure(.staleReview)
        }
        try requireNoMaintenanceMutation(recordID: record.id)
        try requireReviewedCleanup(record: latest, host: route.current.host)
        try validateRestoration(selected, matches: latest)
        if let reconciled {
            guard try await local.surfaceSourceEndLiveState(record.terminal.id).stamp == reconciled.stamp else {
                throw lifecycleFailure(.staleReview)
            }
        } else {
            try await requireDurableEndedSource(record: latest, route: route, policy: policy)
        }
        return try reviewContext(latest, restoration: selected)
    }

    // MARK: - Acknowledged source end

    public func endForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        if let flight = upgradeEndFlights[plan.id] {
            guard flight.plan == plan else { throw lifecycleFailure(.wrongOwner) }
            upgradeEndJoinCount += 1
            return try await flight.task.value
        }
        let token = UUID()
        let task = Task { try await self.performEndForUpgrade(plan) }
        upgradeEndFlights[plan.id] = UpgradeEndFlight(token: token, plan: plan, task: task)
        do {
            let receipt = try await task.value
            if upgradeEndFlights[plan.id]?.token == token {
                upgradeEndFlights.removeValue(forKey: plan.id)
            }
            return receipt
        } catch {
            if upgradeEndFlights[plan.id]?.token == token {
                upgradeEndFlights.removeValue(forKey: plan.id)
            }
            throw error
        }
    }

    private func performEndForUpgrade(_ plan: HostUpgradePlan) async throws -> HostSourceEndReceipt {
        let policy = try requireLifecyclePolicy()
        guard let stored = try await policy.upgradePlan(id: plan.id), stored == plan else {
            throw lifecycleFailure(.wrongOwner)
        }
        try requireNoMaintenanceMutation(recordID: plan.route.recordID)
        guard plan.route.current.host.hostID == hostID else {
            throw lifecycleFailure(.wrongOwner)
        }
        // A durable phase/route is not enough to submit a destructive source end.
        // The owner requires the exact private admission created after the
        // initial/retry validation decision, so a phase-only row, a delayed
        // observer or a reopened successor can never acquire this effect.
        guard let sourceAdmission = try await policy.sourceEndAdmission(plan.id),
              sourceAdmission.recordID == plan.route.recordID,
              sourceAdmission.host == plan.route.current.host,
              sourceAdmission.terminalID == plan.route.current.terminalID,
              sourceAdmission.contextRevision == stored.context.sourceRevision else {
            throw lifecycleFailure(.staleReview)
        }
        if let receipt = try await policy.sourceEnd(id: plan.id) {
            guard receipt.operationID == plan.id,
                  receipt.source == stored.route.current,
                  receipt.context == stored.context else {
                throw lifecycleFailure(.staleReview)
            }
            return receipt
        }
        // The cleanup kind belongs to the original routed allocation, not to
        // the restoration the user chose for the target. A native conversation
        // upgraded to a shell/fresh target still needs its exact conversation
        // stop; a PTY source upgraded to a native target still ends as a PTY.
        if try sourceExecutionSurface(for: plan) == .conversation {
            return try await endConversationForUpgrade(plan, stored: stored, policy: policy)
        }
        if let existing = try store.transferEnd(operationID: plan.id) {
            switch existing.state {
            case .cleanupUnconfirmed, .staleReview:
                throw lifecycleFailure(.sourceEndUnconfirmed)
            case .pending:
                // The intent is durable but no later proof exists. Never run a
                // second termination from a retried request.
                throw lifecycleFailure(.sourceEndUnconfirmed)
            case .ended:
                guard let receipt = existing.receipt,
                      receipt.operationID == plan.id,
                      receipt.source == plan.route.current else {
                    throw lifecycleFailure(.staleReview)
                }
                // A local durable receipt may predate the directory publication
                // that failed after it was written. Republishing it is still an
                // authority transfer, so the exact ORIGINAL attempt's observed
                // PTY row must be re-read here; the older owner's ended row and
                // confirmed cleanup are not substitutes.
                try requireRetainedReceiptProvenance(
                    receipt, recordID: plan.route.recordID,
                    terminalID: plan.route.current.terminalID)
                try await policy.recordSourceEnd(receipt)
                return receipt
            }
        }
        guard let route = try await policy.route(recordID: plan.route.recordID),
              route == stored.route else {
            throw lifecycleFailure(.staleReview)
        }
        guard let status = try await policy.lifecycleStatus(id: plan.id),
              status.phase == .endingSource else {
            throw lifecycleFailure(.staleReview)
        }
        guard let record = try store.record(id: plan.route.recordID),
              record.terminal.id == plan.route.current.terminalID,
              record.generation == plan.route.current.host.generation,
              plan.route.current.host.hostID == hostID else {
            throw lifecycleFailure(.wrongOwner)
        }
        try validateRestoration(stored.context.restoration, matches: record)
        let current = try reviewContext(record, restoration: stored.context.restoration)
        guard current == stored.context else {
            throw lifecycleFailure(.staleReview)
        }
        if let cleanup = try store.attemptCleanup(
            recordID: record.id, terminalID: record.terminal.id, host: route.current.host),
           cleanup == .unconfirmed {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        // A durable ended attempt does not need a live HostedTerminal. Require
        // the committed ended outcome, exact attempt/generation and confirmed
        // cleanup before issuing the same receipt path as a live end. The
        // presence read above is unfenced, so the fence is taken here and the
        // LATEST attempt/restoration/full context/counter is revalidated after
        // every remaining await before any durable receipt is written.
        if await local.sourceEndLiveStateIfPresent(record.terminal.id) == nil {
            if let barrier = managedDurableHistoryPresenceBarrier { await barrier() }
            guard !record.terminal.process.isLive else {
                throw lifecycleFailure(.staleReview)
            }
            guard sourceEndFence == nil else {
                throw lifecycleFailure(.cleanupIncomplete)
            }
            sourceEndFence = plan.route.recordID
            defer { if sourceEndFence == plan.route.recordID { sourceEndFence = nil } }
            guard await local.sourceEndLiveStateIfPresent(record.terminal.id) == nil else {
                throw lifecycleFailure(.staleReview)
            }
            guard let currentRoute = try await policy.route(recordID: plan.route.recordID),
                  currentRoute == stored.route,
                  let latest = try store.record(id: plan.route.recordID),
                  latest.terminal.id == plan.route.current.terminalID,
                  latest.generation == plan.route.current.host.generation else {
                throw lifecycleFailure(.staleReview)
            }
            try await requireDurableReceiptContext(plan: plan, stored: stored)
            try await requireDurableEndedSource(record: latest, route: currentRoute,
                                                policy: policy)
            // `requireDurableEndedSource` and the route read suspend on the
            // directory actor. A metadata edit, replacement or context-counter
            // change that committed meanwhile cannot be omitted from a receipt.
            try await requireDurableReceiptContext(plan: plan, stored: stored)
            let receipt = HostSourceEndReceipt(
                operationID: plan.id, source: stored.route.current, context: stored.context,
                sourceSurface: .tui)
            try await persistTransferReceipt(receipt, recordID: plan.route.recordID,
                                             terminalID: plan.route.current.terminalID)
            return receipt
        }
        if let barrier = managedSourceEndPreAdmissionBarrier { await barrier() }

        // Exact admission immediately before the destructive call. The record's
        // mutation fence stays held through the owner/TUI awaits so metadata,
        // root, configuration or session changes cannot slip into this attempt.
        guard sourceEndFence == nil else {
            throw lifecycleFailure(.cleanupIncomplete)
        }
        sourceEndFence = plan.route.recordID
        defer { if sourceEndFence == plan.route.recordID { sourceEndFence = nil } }

        var admitted = try await validateSourceEndAdmission(plan: plan, stored: stored, policy: policy)
        let alreadyEnded: Bool
        if let operationID = try store.operationID(terminalID: admitted.record.terminal.id),
           let outcome = try await policy.operationOutcome(id: operationID) {
            if case .ended = outcome { alreadyEnded = true }
            else { alreadyEnded = false }
        } else {
            alreadyEnded = false
        }
        // `operationOutcome` suspends on the directory actor. Recheck the exact
        // context before deciding whether this attempt is already ended.
        admitted = try await validateSourceEndAdmission(plan: plan, stored: stored, policy: policy)
        if !admitted.record.terminal.process.isLive {
            guard alreadyEnded, admitted.cleanup == .confirmed else {
                throw lifecycleFailure(.sourceEndUnconfirmed)
            }
            let receipt = HostSourceEndReceipt(
                operationID: plan.id, source: stored.route.current, context: stored.context,
                sourceSurface: .tui)
            try await persistTransferReceipt(receipt, recordID: plan.route.recordID,
                                             terminalID: plan.route.current.terminalID)
            return receipt
        }
        guard !alreadyEnded else { throw lifecycleFailure(.staleReview) }

        // Persist the exact attempt intent before termination. A crash/failure
        // after this point never authorizes a silent retry or a synthetic receipt.
        try requireNoMaintenanceMutation(recordID: plan.route.recordID)
        _ = try store.beginTransferEnd(
            operationID: plan.id, recordID: plan.route.recordID,
            terminalID: plan.route.current.terminalID, host: stored.route.current.host)
        if let barrier = managedSourceEndPostAdmissionBarrier { await barrier() }
        do {
            admitted = try await validateSourceEndAdmission(plan: plan, stored: stored,
                                                           policy: policy)
        } catch {
            let issue = lifecycleIssue(from: error) ?? .staleReview
            try store.recordTransferEndOutcome(
                operationID: plan.id,
                state: issue == .sourceEndUnconfirmed ? .cleanupUnconfirmed : .staleReview,
                receipt: nil)
            try await failAdmittedUpgrade(policy, id: plan.id, issue: issue)
            throw error
        }
        let admission: HostTerminationAdmission
        var sourceEndCommitment: HostSourceEndCommitment?
        defer { sourceEndCommitment?.disarm() }
        do {
            let commitment = try await local.armSourceEndAdmission(
                HostSourceEndAdmission.Identity(
                    operationID: plan.id, recordID: plan.route.recordID,
                    terminalID: plan.route.current.terminalID, hostID: hostID,
                    generation: plan.route.current.host.generation,
                    contextRevision: plan.context.sourceRevision),
                expectedStamp: admitted.stamp)
            sourceEndCommitment = commitment
            admission = { [plan, stored, policy, commitment] cleanupAttempted in
                do {
                    _ = try await self.validateSourceEndAdmission(
                        plan: plan, stored: stored, policy: policy,
                        allowUnconfirmedCleanup: cleanupAttempted)
                    try commitment.assertAdmitted()
                } catch let failure as SourceEndAdmissionFailure {
                    throw failure
                } catch {
                    throw SourceEndAdmissionFailure(issue: self.lifecycleIssue(from: error) ?? .staleReview)
                }
            }
            originalEndSubmissionCount += 1
            try await terminateForQuitAdmitted([plan.route.current.terminalID],
                                               admission: admission,
                                               commitment: commitment)
        } catch let failure as SourceEndAdmissionFailure {
            // A permit may have been revoked after part of the owned cleanup was
            // already admitted. Keep the newest verified facts before failing;
            // the changed review itself is expected to reject here.
            _ = try? await reconcileLiveSourceEnd(plan, stored: stored)
            let state: SessionStore.TransferEndState = failure.issue == .sourceEndUnconfirmed
                ? .cleanupUnconfirmed : .staleReview
            try store.recordTransferEndOutcome(
                operationID: plan.id, state: state, receipt: nil)
            try await failAdmittedUpgrade(policy, id: plan.id, issue: failure.issue)
            throw lifecycleFailure(failure.issue)
        } catch {
            try store.recordTransferEndOutcome(
                operationID: plan.id, state: .cleanupUnconfirmed, receipt: nil)
            try await failAdmittedUpgrade(policy, id: plan.id,
                                          issue: .sourceEndUnconfirmed)
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }

        guard let latestRecord = try store.record(id: plan.route.recordID),
              latestRecord.terminal.id == plan.route.current.terminalID,
              latestRecord.generation == plan.route.current.host.generation else {
            try store.recordTransferEndOutcome(
                operationID: plan.id, state: .staleReview, receipt: nil)
            try await failAdmittedUpgrade(policy, id: plan.id, issue: .staleReview)
            throw lifecycleFailure(.staleReview)
        }
        do {
            _ = try await reconcileLiveSourceEnd(plan, stored: stored)
            if let sourceEndCommitment {
                do { try sourceEndCommitment.assertAdmitted() }
                catch { throw lifecycleFailure(.staleReview) }
            }
            guard let finalRecord = try store.record(id: plan.route.recordID),
                  finalRecord.terminal.id == plan.route.current.terminalID,
                  finalRecord.generation == plan.route.current.host.generation else {
                throw lifecycleFailure(.staleReview)
            }
            try validateRestoration(stored.context.restoration, matches: finalRecord)
            let latestContext = try reviewContext(finalRecord,
                                                  restoration: stored.context.restoration)
            guard latestContext == stored.context else {
                throw lifecycleFailure(.staleReview)
            }
            guard try store.attemptCleanup(
                recordID: finalRecord.id, terminalID: finalRecord.terminal.id,
                host: stored.route.current.host) == .confirmed else {
                throw lifecycleFailure(.sourceEndUnconfirmed)
            }
        } catch {
            let issue = lifecycleIssue(from: error) ?? .staleReview
            try store.recordTransferEndOutcome(
                operationID: plan.id,
                state: issue == .sourceEndUnconfirmed ? .cleanupUnconfirmed : .staleReview,
                receipt: nil)
            try await failAdmittedUpgrade(policy, id: plan.id, issue: issue)
            throw error
        }
        guard try await policy.route(recordID: plan.route.recordID) == stored.route else {
            try store.recordTransferEndOutcome(
                operationID: plan.id, state: .staleReview, receipt: nil)
            try await failAdmittedUpgrade(policy, id: plan.id, issue: .staleReview)
            throw lifecycleFailure(.staleReview)
        }

        let receipt = HostSourceEndReceipt(
            operationID: plan.id, source: stored.route.current, context: stored.context,
            sourceSurface: .tui)
        try await finishTransferReceipt(receipt, recordID: plan.route.recordID,
                                        terminalID: plan.route.current.terminalID,
                                        policy: policy)
        return receipt
    }

    private func endConversationForUpgrade(_ plan: HostUpgradePlan,
        stored: HostUpgradePlan, policy: ManagedHostPolicy) async throws -> HostSourceEndReceipt {
        if let saved = try store.transferEnd(operationID: plan.id) {
            guard saved.state == .ended, let receipt = saved.receipt,
                  receipt.operationID == plan.id, receipt.source == stored.route.current,
                  receipt.context == stored.context else { throw lifecycleFailure(.sourceEndUnconfirmed) }
            try receipt.validateExecutionKind()
            try requireRetainedReceiptProvenance(receipt, recordID: plan.route.recordID,
                terminalID: plan.route.current.terminalID)
            try await policy.recordSourceEnd(receipt)
            return receipt
        }
        guard sourceEndFence == nil,
              let route = try await policy.route(recordID: plan.route.recordID), route == stored.route,
              let status = try await policy.lifecycleStatus(id: plan.id), status.phase == .endingSource,
              let record = try store.record(id: plan.route.recordID),
              record.terminal.id == plan.route.current.terminalID,
              record.generation == plan.route.current.host.generation else {
            throw lifecycleFailure(.staleReview)
        }
        guard record.terminal.process.isLive else {
            return try await endAlreadyEndedConversationForUpgrade(plan, stored: stored,
                                                                 record: record, policy: policy)
        }
        // A live conversation client can only be stopped by its exact executing
        // generation. A historical ended attempt never takes this path.
        guard plan.route.current.host == policy.reference else {
            throw lifecycleFailure(.wrongOwner)
        }
        let live = try await reconcileLiveSourceEnd(plan, stored: stored)
        guard live.session.process.isLive else {
            return try await endAlreadyEndedConversationForUpgrade(plan, stored: stored,
                                                                 record: record, policy: policy)
        }
        let identity = HostSourceEndAdmission.Identity(operationID: plan.id, recordID: plan.route.recordID,
            terminalID: plan.route.current.terminalID, hostID: hostID, generation: generation,
            contextRevision: plan.context.sourceRevision)
        let fence = try await local.beginSurfaceContextPublication(identity, expectedStamp: live.stamp)
        guard sourceEndFence == nil else {
            await local.finishSurfaceContextPublication(identity)
            throw lifecycleFailure(.cleanupIncomplete)
        }
        sourceEndFence = plan.route.recordID
        do {
            _ = try await reconcileLiveSourceEnd(plan, stored: stored)
            guard try await policy.route(recordID: plan.route.recordID) == route,
                  let allocation = try await policy.attemptState(recordID: route.recordID,
                    terminalID: route.current.terminalID) else { throw lifecycleFailure(.staleReview) }
            try requireNoMaintenanceMutation(recordID: route.recordID)
            try fence.assertAdmitted()
            _ = try store.beginTransferEnd(operationID: plan.id, recordID: route.recordID,
                terminalID: route.current.terminalID, host: route.current.host)
            originalEndSubmissionCount += 1
            let stop = try await stopManagedConversation(recordID: route.recordID, allocationID: allocation.operationID,
                operationID: plan.id, terminal: route.current, purpose: .upgrade, policy: policy, commitment: fence)
            try await policy.recordConversationStop(stop, cleanupConfirmed: true)
            guard var ended = try store.record(id: route.recordID), ended.terminal.id == route.current.terminalID,
                  try reviewContext(ended, restoration: stored.context.restoration) == stored.context else {
                throw lifecycleFailure(.staleReview)
            }
            ended.terminal.process = .exited(code: nil)
            ended.terminal.retentionReason = .quit
            ended.revision += 1
            try persist(ended)
            known[ended.terminal.id] = ended
            let receipt = HostSourceEndReceipt(operationID: plan.id, source: route.current,
                context: stored.context, conversationStop: stop, sourceSurface: .conversation)
            try receipt.validateExecutionKind()
            try store.markAttemptTransferred(recordID: route.recordID,
                terminalID: route.current.terminalID, host: route.current.host)
            try store.recordTransferEndOutcome(operationID: plan.id, state: .ended, receipt: receipt)
            try await policy.recordSourceEnd(receipt)
            sourceEndFence = nil
            await local.finishSurfaceContextPublication(identity)
            fence.disarm()
            publish()
            return receipt
        } catch {
            sourceEndFence = nil
            await local.finishSurfaceContextPublication(identity)
            fence.disarm()
            throw error
        }
    }

    /// Reuse the exact durable stop that already ended a processless native
    /// attempt. No second client stop and no PTY observation can authorize this
    /// source end; its cleanup, ended attempt and confirmed stop are the proof.
    private func endAlreadyEndedConversationForUpgrade(_ plan: HostUpgradePlan,
        stored: HostUpgradePlan, record: RetainedSession,
        policy: ManagedHostPolicy) async throws -> HostSourceEndReceipt {
        if let barrier = managedDurableHistoryPresenceBarrier { await barrier() }
        guard sourceEndFence == nil else { throw lifecycleFailure(.cleanupIncomplete) }
        sourceEndFence = plan.route.recordID
        defer { if sourceEndFence == plan.route.recordID { sourceEndFence = nil } }
        guard !record.terminal.process.isLive,
              record.terminal.surface == .conversation,
              let currentRoute = try await policy.route(recordID: plan.route.recordID),
              currentRoute == stored.route,
              let latest = try store.record(id: plan.route.recordID),
              latest.terminal.id == plan.route.current.terminalID,
              latest.generation == plan.route.current.host.generation,
              latest.terminal.surface == .conversation,
              !latest.terminal.process.isLive else {
            throw lifecycleFailure(.staleReview)
        }
        try await requireDurableReceiptContext(plan: plan, stored: stored)
        guard let stop = try await requireDurableEndedSource(record: latest, route: currentRoute,
                                                            policy: policy) else {
            throw lifecycleFailure(.staleReview)
        }
        try await requireDurableReceiptContext(plan: plan, stored: stored)
        guard try await policy.route(recordID: plan.route.recordID) == stored.route else {
            throw lifecycleFailure(.staleReview)
        }
        let receipt = HostSourceEndReceipt(operationID: plan.id, source: stored.route.current,
                                           context: stored.context, conversationStop: stop,
                                           sourceSurface: .conversation)
        try receipt.validateExecutionKind()
        try await persistTransferReceipt(receipt, recordID: plan.route.recordID,
                                         terminalID: plan.route.current.terminalID)
        return receipt
    }

    /// Post-admission failures must retain the pending phase: the directory
    /// refuses a failed/reopenable successor while the admitted call may still
    /// arrive. The caller still reports its exact original failure.
    private func failAdmittedUpgrade(_ policy: ManagedHostPolicy, id: UUID,
                                     issue: HostLifecycleIssue) async throws {
        do {
            try await policy.failUpgrade(id: id, expected: .endingSource, issue: issue)
        } catch {
            guard lifecycleIssue(from: error) == .sourceEndUnconfirmed else { throw error }
        }
    }

    private struct SourceEndAdmission {
        let record: RetainedSession
        let cleanup: SessionStore.AttemptCleanupState?
        let stamp: UInt64
    }

    /// Recheck the exact directory route/phase, catalogue attempt, restoration
    /// and independent context counter. It is called at every admission
    /// suspension boundary because another actor may have written while this one
    /// awaited. Before reading the catalogue it reconciles the actual
    /// HostedTerminal facts, so a throttled publication cannot qualify an old
    /// review.
    private func validateSourceEndAdmission(plan: HostUpgradePlan,
                                            stored: HostUpgradePlan,
                                            policy: ManagedHostPolicy,
                                            allowUnconfirmedCleanup: Bool = false) async throws
        -> SourceEndAdmission {
        try requireNoMaintenanceMutation(recordID: plan.route.recordID)
        let live = try await reconcileLiveSourceEnd(plan, stored: stored)
        try requireNoMaintenanceMutation(recordID: plan.route.recordID)
        guard let route = try await policy.route(recordID: plan.route.recordID),
              route == stored.route else {
            throw lifecycleFailure(.staleReview)
        }
        guard let status = try await policy.lifecycleStatus(id: plan.id),
              status.phase == .endingSource else {
            throw lifecycleFailure(.staleReview)
        }
        try requireNoMaintenanceMutation(recordID: plan.route.recordID)
        guard let record = try store.record(id: plan.route.recordID),
              record.terminal.id == plan.route.current.terminalID,
              record.generation == plan.route.current.host.generation,
              stored.route.current.host.hostID == hostID else {
            throw lifecycleFailure(.wrongOwner)
        }
        try validateRestoration(stored.context.restoration, matches: record)
        guard try reviewContext(record, restoration: stored.context.restoration) == stored.context else {
            throw lifecycleFailure(.staleReview)
        }
        let cleanup = try store.attemptCleanup(
            recordID: record.id, terminalID: record.terminal.id, host: route.current.host)
        // The post-cleanup admission expects the unconfirmed intent this
        // operation persisted immediately before owned cleanup began. It must
        // still reject a changed context before the PTY is destroyed.
        guard allowUnconfirmedCleanup || cleanup != .unconfirmed else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        return SourceEndAdmission(record: record, cleanup: cleanup, stamp: live.stamp)
    }

    /// Read the facts from the actual terminal owner, persist only those facts
    /// through this Host's existing writer, and require the stamp not to advance
    /// while doing so. A queued older publication is never treated as authority.
    @discardableResult
    private func reconcileLiveSourceFacts(recordID: SessionRecordID,
                                          terminalID: TerminalSessionID) async throws
        -> HostSourceEndLiveState {
        let first = try await local.surfaceSourceEndLiveState(terminalID)
        if let barrier = managedSourceFactsReadBarrier { await barrier() }
        // The owner read suspended this writer; persist only after reloading the
        // latest durable row/watermark inside the commit.
        try persistLiveSourceFacts(first, recordID: recordID)
        if first.session.surface == .conversation {
            let restoration = try await liveConversationRestoration(first.session)
            guard let current = try store.record(id: recordID), current.terminal.id == terminalID else {
                throw lifecycleFailure(.wrongOwner)
            }
            try store.saveConversation(current, restoration: restoration)
        }
        let second = try await local.surfaceSourceEndLiveState(terminalID)
        guard second.stamp == first.stamp else {
            // Preserve the newest observed recovery facts before rejecting the
            // review, then never qualify the older snapshot.
            try persistLiveSourceFacts(second, recordID: recordID)
            throw lifecycleFailure(.staleReview)
        }
        return second
    }

    @discardableResult
    private func reconcileLiveSourceEnd(_ plan: HostUpgradePlan,
                                        stored: HostUpgradePlan) async throws
        -> HostSourceEndLiveState {
        let live = try await reconcileLiveSourceFacts(
            recordID: plan.route.recordID,
            terminalID: plan.route.current.terminalID)
        guard let record = try store.record(id: plan.route.recordID),
              record.terminal.id == plan.route.current.terminalID,
              record.generation == plan.route.current.host.generation else {
            throw lifecycleFailure(.wrongOwner)
        }
        try validateRestoration(stored.context.restoration, matches: record)
        guard try reviewContext(record, restoration: stored.context.restoration) == stored.context else {
            throw lifecycleFailure(.staleReview)
        }
        return live
    }

    private func persistLiveSourceFacts(_ live: HostSourceEndLiveState,
                                        recordID: SessionRecordID) throws {
        guard let record = try store.record(id: recordID),
              record.terminal.id == live.session.id else {
            throw lifecycleFailure(.wrongOwner)
        }
        // The watermark belongs to this writer's last committed recovery facts.
        // An owner snapshot older than it may still advance status/process but
        // never replaces the reviewed target or lowers the watermark.
        let stale = live.stamp < (sourceEndPublicationStamps[live.session.id] ?? 0)
        try commitSourceFactObservation(
            SourceFactObservation(session: live.session, stamp: live.stamp,
                                  processEndObserved: live.processEndObserved),
            terminalID: live.session.id, preserveReviewedFacts: stale)
    }

    private func persistTransferReceipt(_ receipt: HostSourceEndReceipt,
                                        recordID: SessionRecordID,
                                        terminalID: TerminalSessionID) async throws {
        guard let policy else { throw lifecycleFailure(.unsupported) }
        // The request's durable identity is the operation ID: a retry must reuse
        // this exact source attempt and receipt, never a newly captured context.
        guard let existing = try store.transferEnd(operationID: receipt.operationID) else {
            _ = try store.beginTransferEnd(operationID: receipt.operationID, recordID: recordID,
                                           terminalID: terminalID, host: receipt.source.host)
            guard let pending = try store.transferEnd(operationID: receipt.operationID),
                  pending.state == .pending else {
                throw lifecycleFailure(.sourceEndUnconfirmed)
            }
            try await finishTransferReceipt(receipt, recordID: recordID, terminalID: terminalID,
                                            policy: policy)
            return
        }
        switch existing.state {
        case .ended:
            guard existing.receipt == receipt else { throw lifecycleFailure(.staleReview) }
            // Same lost-publication replay as the source-end entry path: the
            // retained receipt alone cannot re-authorize a directory publication
            // without the exact original attempt's observed end.
            try requireRetainedReceiptProvenance(
                receipt, recordID: recordID, terminalID: terminalID)
            try await policy.recordSourceEnd(receipt)
        case .pending, .cleanupUnconfirmed, .staleReview:
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
    }

    /// Revalidate a locally retained `ended` receipt before it is republished to
    /// the directory. The receipt's source attempt must still be this Host's
    /// exact original record/terminal/generation with confirmed owned cleanup.
    /// The proof kind must match the original routed allocation: a conversation
    /// ends with its exact confirmed stop, never a fabricated PTY observation;
    /// a PTY attempt requires its exact owner-observed end. Missing observation
    /// is an unconfirmed end; an unreadable/mismatched row is a storage failure.
    private func requireRetainedReceiptProvenance(_ receipt: HostSourceEndReceipt,
                                                  recordID: SessionRecordID,
                                                  terminalID: TerminalSessionID) throws {
        guard receipt.source.host.hostID == hostID,
              receipt.source.terminalID == terminalID,
              receipt.context.recordID == recordID,
              let record = try store.record(id: recordID),
              record.terminal.id == terminalID,
              record.generation == receipt.source.host.generation else {
            throw lifecycleFailure(.wrongOwner)
        }
        let originalSurface: OpenCodeSurface = record.terminal.surface == .conversation
            ? .conversation : .tui
        guard receipt.executionSurface == originalSurface else {
            throw lifecycleFailure(.wrongOwner)
        }
        try receipt.validateExecutionKind()
        guard try store.attemptCleanup(
            recordID: recordID, terminalID: terminalID,
            host: receipt.source.host) == .confirmed else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        if receipt.executionSurface == .conversation {
            guard let stop = receipt.conversationStop,
                  let saved = try store.conversationStop(stop.identity), saved.receipt == stop,
                  saved.cleanupConfirmed else { throw lifecycleFailure(.sourceEndUnconfirmed) }
            return
        }
        // The observed row must name the ORIGINAL Host ID and generation. An
        // unreadable/mismatched row is a storage failure, never absent proof.
        let observedEnd: Bool
        do {
            observedEnd = try store.hasObservedProcessEnd(
                recordID: recordID, terminalID: terminalID, host: receipt.source.host)
        } catch {
            throw lifecycleFailure(.storageUnavailable)
        }
        guard observedEnd else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
    }

    private func finishTransferReceipt(_ receipt: HostSourceEndReceipt,
                                       recordID: SessionRecordID,
                                       terminalID: TerminalSessionID,
                                       policy: ManagedHostPolicy) async throws {
        // A successful source-end receipt requires the exact attempt's durable
        // execution proof and owned cleanup acknowledgement. The proof kind is
        // selected by the original allocated surface, not the destination.
        try requireRetainedReceiptProvenance(receipt, recordID: recordID,
                                             terminalID: terminalID)
        // Late source mutations are refused before the successful receipt is
        // exposed. If this marker cannot be committed, no receipt is issued.
        do {
            try store.markAttemptTransferred(recordID: recordID, terminalID: terminalID,
                                             host: receipt.source.host)
        } catch {
            throw lifecycleFailure(.wrongOwner)
        }
        try store.recordTransferEndOutcome(operationID: receipt.operationID, state: .ended,
                                           receipt: receipt)
        // Directory receipt publication is joined into this call. If it fails,
        // the local durable receipt remains available for an exact retry.
        try await policy.recordSourceEnd(receipt)
    }

    // MARK: - Durable status

    public func upgradeStatus(_ operationID: UUID) async throws -> HostUpgradeStatus {
        let policy = try requireLifecyclePolicy()
        guard let status = try await policy.lifecycleStatus(id: operationID) else {
            throw lifecycleFailure(.unavailable)
        }
        return status
    }

    // MARK: - Target import

    public func importForUpgrade(_ authorization: HostRecreateAuthorization,
                                 operationID: UUID) async throws -> HostUpgradeStatus {
        if let flight = upgradeImportFlights[operationID] {
            guard flight.authorization == authorization else {
                throw lifecycleFailure(.wrongOwner)
            }
            upgradeImportJoinCount += 1
            return try await flight.task.value
        }
        let token = UUID()
        let task = Task { try await self.performImportForUpgrade(authorization,
                                                                 operationID: operationID) }
        upgradeImportFlights[operationID] = UpgradeImportFlight(
            token: token, authorization: authorization, task: task)
        do {
            let status = try await task.value
            if upgradeImportFlights[operationID]?.token == token {
                upgradeImportFlights.removeValue(forKey: operationID)
            }
            return status
        } catch {
            if upgradeImportFlights[operationID]?.token == token {
                upgradeImportFlights.removeValue(forKey: operationID)
            }
            throw error
        }
    }

    private func performImportForUpgrade(_ authorization: HostRecreateAuthorization,
                                         operationID: UUID) async throws -> HostUpgradeStatus {
        let policy = try requireLifecyclePolicy()
        guard let operation = try await policy.targetOperation(id: operationID) else {
            throw lifecycleFailure(.wrongOwner)
        }
        guard let status = try await policy.lifecycleStatus(id: operationID) else {
            throw lifecycleFailure(.unavailable)
        }
        let importContext = try await validateImportAuthorization(
            authorization, operationID: operationID, operation: operation,
            status: status, policy: policy)

        if status.phase == .committed {
            guard let target = status.target,
                  target.host.hostID == policy.reference.hostID,
                  operation.terminalID == target.terminalID else {
                throw lifecycleFailure(.wrongOwner)
            }
            return status
        }
        if status.phase == .failed {
            throw lifecycleFailure(status.issue ?? .targetOutcomeUnknown)
        }
        guard let route = try await policy.route(recordID: operation.recordID),
              route == importContext.sourceRoute else {
            throw lifecycleFailure(.staleReview)
        }

        let isOwnedRecovery = operation.kind == .recovery && operation.build == policy.build
        let isAgentChild: Bool
        do {
            isAgentChild = try importedAgentChildRole(importContext.context, source: route)
            if isOwnedRecovery, isAgentChild {
                guard case .openCodeConversation = importContext.context.restoration else {
                    throw lifecycleFailure(.recoveryUnavailable)
                }
            }
        } catch {
            if isOwnedRecovery, operation.terminalID == nil {
                // Release the unused reservation so the retained child can
                // still be repaired by conversation recovery.
                try await policy.cancelUnstartedRecovery(id: operationID)
            }
            throw error
        }

        if let terminalID = operation.terminalID {
            // The target was pinned before spawn. Only an owner-written catalogue
            // start may resume publication; anything else stays unknown.
            guard let pinned = operation.pinnedTarget,
                  pinned.terminalID == terminalID,
                  pinned.host.hostID == policy.reference.hostID,
                  operation.build == policy.build,
                  let localOperation = try store.operation(id: operationID),
                  localOperation.state == .started,
                  localOperation.terminalID == terminalID else {
                throw lifecycleFailure(.targetOutcomeUnknown)
            }
            return try await finishImportedAttempt(
                terminalID: terminalID, operationID: operationID, target: pinned,
                context: importContext.context, source: importContext.sourceRoute,
                policy: policy)
        }
        guard operation.state == .pending, !operation.started, !operation.committed else {
            throw lifecycleFailure(.targetOutcomeUnknown)
        }

        let terminalID = TerminalSessionID()
        let target = HostedTerminalReference(host: policy.reference, terminalID: terminalID)
        try await policy.beginTargetImport(operationID: operationID,
                                           authorization: authorization, target: target)
        do {
            _ = try store.beginOperation(id: operationID, recordID: operation.recordID,
                                         terminalID: terminalID,
                                         intent: "import:" + operationID.uuidString)
        } catch {
            throw lifecycleFailure(.storageUnavailable)
        }
        do {
            originalImportSpawnCount += 1
            _ = try await spawnImported(context: importContext.context,
                                        operationID: operationID,
                                        terminalID: terminalID,
                                        isAgentChild: isAgentChild,
                                        source: importContext.sourceRoute,
                                        policy: policy)
        } catch {
            try? store.recordOperationOutcome(id: operationID, state: .unknown, session: nil)
            try? await policy.recordUnknown(operationID: operationID)
            try? await policy.failUpgrade(id: operationID, expected: .startingTarget,
                                          issue: .targetOutcomeUnknown)
            throw error
        }
        do {
            return try await finishImportedAttempt(
                terminalID: terminalID, operationID: operationID, target: target,
                context: importContext.context, source: importContext.sourceRoute,
                policy: policy)
        } catch {
            // The process may already be live. Keep the pinned target/starting
            // phase visible; a retry publishes the same attempt and never spawns.
            if var visible = known[terminalID] {
                visible.terminal.retentionWarning = "The replacement terminal's outcome could not be saved"
                known[terminalID] = visible
                publish()
            }
            throw error
        }
    }

    private struct ImportContext {
        let context: HostRecreateContext
        let sourceRoute: HostRecordRoute
    }

    private func validateImportAuthorization(_ authorization: HostRecreateAuthorization,
                                             operationID: UUID,
                                             operation: HostDirectoryStore.TargetOperation,
                                             status: HostUpgradeStatus,
                                             policy: ManagedHostPolicy) async throws -> ImportContext {
        switch authorization {
        case .ended(let receipt):
            guard operation.kind == .upgrade else { throw lifecycleFailure(.unsupported) }
            guard let plan = try await policy.upgradePlan(id: operationID) else {
                throw lifecycleFailure(.wrongOwner)
            }
            guard plan.id == operationID,
                  plan.route.recordID == operation.recordID,
                  receipt.operationID == operationID,
                  receipt.source == plan.route.current,
                  receipt.context == plan.context,
                  status.source == receipt.source else {
                throw lifecycleFailure(.staleReview)
            }
            guard plan.target == policy.build else {
                throw lifecycleFailure(.wrongOwner)
            }
            guard let storedReceipt = try await policy.sourceEnd(id: operationID) else {
                throw status.phase == .failed
                    ? lifecycleFailure(status.issue ?? .sourceEndUnconfirmed)
                    : lifecycleFailure(.sourceEndUnconfirmed)
            }
            guard storedReceipt == receipt else {
                throw lifecycleFailure(.staleReview)
            }
            if status.phase == .committed {
                guard let target = status.target, target.host.hostID == policy.reference.hostID else {
                    throw lifecycleFailure(.wrongOwner)
                }
            } else {
                switch status.phase {
                case .sourceEnded, .authorizedRecovery, .importingTarget:
                    break
                case .startingTarget:
                    // A lost start/route publication is repaired only for the
                    // exact pinned target of this operation. A new attempt is not
                    // inferred from the phase alone.
                    guard operation.terminalID != nil,
                          let pinned = operation.pinnedTarget,
                          let target = status.target,
                          target == pinned,
                          pinned.host.hostID == policy.reference.hostID,
                          operation.build == policy.build,
                          operation.build == plan.target else {
                        throw lifecycleFailure(.targetOutcomeUnknown)
                    }
                case .failed:
                    throw lifecycleFailure(status.issue ?? .sourceEndUnconfirmed)
                default:
                    throw lifecycleFailure(.sourceEndUnconfirmed)
                }
            }
            return ImportContext(context: plan.context, sourceRoute: plan.route)
        case .reviewedRecovery(let review):
            guard operation.kind == .recovery,
                  review.id == operationID,
                  review.route.recordID == operation.recordID,
                  try await policy.recoveryReview(id: operationID) == review else {
                throw lifecycleFailure(.wrongOwner)
            }
            guard review.context.recordID == operation.recordID else {
                throw lifecycleFailure(.staleReview)
            }
            if status.phase == .committed {
                guard let target = status.target, target.host.hostID == policy.reference.hostID else {
                    throw lifecycleFailure(.wrongOwner)
                }
                // The committed target outcome is durable corroboration. Do not
                // require an unreachable/removed source catalogue for a lost-reply
                // or restart query of that same operation.
                return ImportContext(context: review.context, sourceRoute: review.route)
            }
            if operation.terminalID != nil,
               let pinned = operation.pinnedTarget,
               pinned.host.hostID == policy.reference.hostID,
               operation.build == policy.build {
                // `beginTargetImport` pins the exact target only after this Host
                // corroborated the recovery evidence. A same-build target spawn
                // may have replaced the source's CURRENT catalogue row; the
                // pinned authorization is the durable proof and must be retried
                // without rereading that overwritten row.
                return ImportContext(context: review.context, sourceRoute: review.route)
            }
            try await validateRecoveryEvidence(review, policy: policy)
            return ImportContext(context: review.context, sourceRoute: review.route)
        }
    }

    /// A reviewed recovery is accepted only from committed owner evidence at its
    /// verified namespace/build path. The source catalogue is opened read-only; no
    /// unreachable socket, changed generation or client-supplied receipt can
    /// substitute. Interrupted history requires the committed interruption reason;
    /// ended/retired history requires the exact retention reason, an
    /// owner-acknowledged ended operation and no unresolved cleanup.
    private func validateRecoveryEvidence(_ review: HostRecoveryReview,
                                          policy: ManagedHostPolicy) async throws {
        let snapshot = try await policy.snapshot()
        guard let sourceRuntime = snapshot.runtimes.first(where: {
            $0.hostID == review.observedOwner.hostID
        }), let targetRuntime = snapshot.runtimes.first(where: { $0.key == policy.build }),
            targetRuntime.hostID == policy.reference.hostID,
            targetRuntime.phase == .active || targetRuntime.phase == .draining,
            targetRuntime.namespace == sourceRuntime.namespace else {
            throw lifecycleFailure(.wrongOwner)
        }
        if review.reason == .interrupted {
            if sourceRuntime.key == policy.build {
                // A same-build restart may recover its own confirmed interruption
                // only under a different (new) executing generation.
                guard review.observedOwner.hostID == policy.reference.hostID,
                      review.observedOwner.generation != policy.reference.generation else {
                    throw lifecycleFailure(.wrongOwner)
                }
            } else {
                guard sourceRuntime.key != policy.build else {
                    throw lifecycleFailure(.wrongOwner)
                }
            }
        } else {
            guard sourceRuntime.phase != .retiring else {
                throw lifecycleFailure(.cleanupIncomplete)
            }
        }
        let directory = try policy.sourceCatalogueDirectory(namespace: sourceRuntime.namespace,
                                                            build: sourceRuntime.key)
        let sourceStore: SessionStore
        do { sourceStore = try SessionStore(directory: directory, readOnly: true, managed: true) }
        catch { throw lifecycleFailure(.recoveryUnavailable) }
        guard sourceStore.hostID == sourceRuntime.hostID,
              let record = try? sourceStore.record(id: review.route.recordID),
              record.terminal.id == review.route.current.terminalID,
              record.generation == review.route.current.host.generation,
              record.terminal.process.isLive == false else {
            throw lifecycleFailure(.recoveryUnavailable)
        }
        let metadata = record.terminal.metadata ?? SessionMetadata()
        guard metadata.customName == review.context.metadata.customName,
              metadata.group == review.context.metadata.group,
              metadata.pinned == review.context.metadata.pinned,
              try sourceStore.upgradeContextRevision(recordID: review.route.recordID)
                == review.context.sourceRevision else {
            throw lifecycleFailure(.staleReview)
        }
        if case .claudeCode = review.context.restoration {
            try validateRestoration(review.context.restoration, matches: record)
        }
        guard try sourceStore.isAttemptTransferred(terminalID: record.terminal.id) == false else {
            throw lifecycleFailure(.wrongOwner)
        }
        if review.reason == .interrupted {
            guard record.terminal.retentionReason == .interrupted else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            guard try !sourceStore.unresolvedConversationStops().contains(where: { $0.terminal == review.route.current }),
                  try sourceStore.attemptCleanup(recordID: record.id, terminalID: record.terminal.id,
                    host: review.route.current.host) != .unconfirmed else { throw lifecycleFailure(.cleanupIncomplete) }
        } else {
            if record.terminal.surface == .conversation {
                guard let stop = try sourceStore.confirmedConversationEnd(recordID: record.id,
                    terminal: review.route.current),
                      let retained = try await policy.retainedConversationStop(stop.identity), retained.receipt == stop,
                      retained.cleanupConfirmed,
                      let attempt = try await policy.attemptState(recordID: record.id, terminalID: record.terminal.id),
                      attempt.operationID == stop.identity.allocationID, attempt.state == .ended,
                      attempt.outcome == .ended,
                      (record.terminal.retentionReason ?? .naturalExit) == review.reason,
                      try !sourceStore.hasUnresolvedTransferEnds(hostID: sourceRuntime.hostID) else {
                    throw lifecycleFailure(.recoveryUnavailable)
                }
                return
            }
            let cleanup: SessionStore.AttemptCleanupState?
            do {
                cleanup = try sourceStore.attemptCleanup(
                    recordID: review.route.recordID,
                    terminalID: review.route.current.terminalID,
                    host: HostReference(hostID: sourceRuntime.hostID,
                                        generation: review.route.current.host.generation))
            } catch {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            // Ended history additionally requires the exact original attempt's
            // owner-observed PTY row. The provenance read is a NEW failure
            // surface: a valid catalogue whose row names another record/Host/
            // generation is a storage fault, not absent evidence.
            let observedEnd: Bool
            do {
                observedEnd = try sourceStore.hasObservedProcessEnd(
                    recordID: review.route.recordID,
                    terminalID: review.route.current.terminalID,
                    host: HostReference(hostID: sourceRuntime.hostID,
                                        generation: review.route.current.host.generation))
            } catch {
                throw lifecycleFailure(.storageUnavailable)
            }
            guard (record.terminal.retentionReason ?? .naturalExit) == review.reason,
                  cleanup == .confirmed,
                  // Confirmed cleanup plus a generic ended operation is weaker
                  // evidence, so a genuinely absent observation stays
                  // recoveryUnavailable rather than becoming a storage fault.
                  observedEnd,
                  let attempt = try await policy.attemptState(
                    recordID: review.route.recordID,
                    terminalID: review.route.current.terminalID),
                  attempt.state == .ended,
                  attempt.outcome == .ended,
                  try sourceStore.hasUnresolvedTransferEnds(hostID: sourceRuntime.hostID) == false else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
        }
    }

    private func finishImportedAttempt(terminalID: TerminalSessionID, operationID: UUID,
                                       target: HostedTerminalReference,
                                       context: HostRecreateContext,
                                       source: HostRecordRoute,
                                       policy: ManagedHostPolicy) async throws -> HostUpgradeStatus {
        if let barrier = managedImportStartBarrier { try await barrier(terminalID) }
        if let pending = pendingImportPublications[terminalID] {
            try await publishImportedAttempt(terminalID: terminalID, operationID: operationID,
                                             context: pending.context, source: pending.source,
                                             target: target, policy: policy)
        } else if let localOperation = try store.operation(id: operationID),
                  localOperation.state == .started,
                  let record = try store.record(terminalID: terminalID) {
            try await publishImportedAttempt(terminalID: terminalID, operationID: operationID,
                                             context: context, source: source,
                                             target: target, policy: policy,
                                             session: record.terminal)
        } else {
            throw lifecycleFailure(.targetOutcomeUnknown)
        }
        if let record = try store.record(terminalID: terminalID), !record.terminal.process.isLive {
            await endManagedAttempt(terminalID, current: record.terminal)
        }
        guard let status = try await policy.lifecycleStatus(id: operationID) else {
            throw lifecycleFailure(.unavailable)
        }
        return status
    }

    private func spawnImported(context: HostRecreateContext, operationID: UUID,
                               terminalID: TerminalSessionID, isAgentChild: Bool, source: HostRecordRoute,
                               policy: ManagedHostPolicy) async throws -> TerminalSession {
        guard !stopped else { throw TerminalHostError.notRunning }
        observeIfNeeded()
        await local.setProcessEndObserver { [weak self, processEndObservations] final, stamp, observed in
            processEndObservations.schedule { [weak self] in
                await self?.finalized(final, stamp: stamp, processEndObserved: observed)
            }
        }
        var spec = try await importedSpec(context)
        // An imported rebuild is a normal launch for launch preferences: apply
        // the same existing load before creation that `spawn` already applies.
        if let launchPreferences {
            spec.shellIntegrationEnabled = launchPreferences.load().shellIntegration
        }
        if let reference = spec.openCodeConfiguration {
            try OpenCodeConfigurationFile.validate(path: reference.path)
        }
        let harness = spec.startup?.harness ?? spec.harness
        var intent = TerminalSession(
            id: terminalID, title: spec.title, workingDirectory: spec.workingDirectory,
            harness: harness, openCodeConfiguration: spec.openCodeConfiguration,
            recordID: context.recordID, metadata: context.metadata,
            claudeCodeSession: spec.claudeCodeSession)
        if case .openCode(let resume) = context.restoration {
            intent.openCodeResume = resume
        }
        var record = RetainedSession(id: context.recordID, generation: generation,
                                     terminal: intent, revision: 1)
        // A reviewed Claude resume is provisional until the hook-observed
        // successor proves `--resume` found the session. Do not replace the
        // target catalogue row (which may be the old retained attempt) before
        // that evidence; a rejected/deleted session must leave the old record.
        let claudeResume: HarnessSessionID?
        if case .claudeCode(let session, _) = context.restoration {
            claudeResume = session.sessionID
        } else {
            claudeResume = nil
        }
        if claudeResume == nil {
            try persist(record)
            known[terminalID] = record
            pendingInitialPublication.insert(terminalID)
            pendingImportPublications[terminalID] = .init(
                operationID: operationID, context: context, source: source)
        }
        let created: TerminalSession
        var credentialHash: String?
        do {
            if let claudeResume {
                let proof = try await verifyClaudeRestore(spec, terminalID: terminalID,
                                                          expected: claudeResume, source: source)
                created = proof.session
                credentialHash = proof.credentialHash
            } else if case .openCodeConversation(let restoration) = context.restoration {
                created = try await local.createConversation(
                    OpenCodeConversationRequest(workingDirectory: restoration.launch.workingDirectory,
                        configuration: restoration.configuration, metadata: context.metadata),
                    id: terminalID, tabs: restoration.tabs, selected: restoration.selected,
                    environment: restoration.launch.environment, launchContext: restoration.launch,
                    agentChild: isAgentChild, freshAgentRoot: false)
            } else {
                created = try await local.create(spec, id: terminalID)
            }
        } catch {
            pendingInitialPublication.remove(terminalID)
            pendingImportPublications.removeValue(forKey: terminalID)
            if claudeResume != nil {
                // The old target record remains the only durable attempt.
                throw error
            }
            record.terminal.process = .failedToStart(reason: "The terminal could not be started")
            record.terminal.retentionReason = .failedToStart
            record.terminal.retentionWarning = "The replacement terminal could not be started"
            known[terminalID] = record
            try? persist(record)
            publish()
            throw error
        }
        if claudeResume != nil {
            record.terminal = projected(created, previous: intent)
            record.revision += 1
            pendingInitialPublication.insert(terminalID)
            do { try persistVerifiedClaudeRestore(record, credentialHash: credentialHash) }
            catch {
                pendingInitialPublication.remove(terminalID)
                try? await local.terminate(terminalID)
                throw lifecycleFailure(.storageUnavailable)
            }
            known[terminalID] = record
            pendingImportPublications[terminalID] = .init(
                operationID: operationID, context: context, source: source)
            publish()
            return record.terminal
        }
        if created.surface == .conversation, stopped || Task.isCancelled {
            guard let allocation = try await policy.allocation(id: operationID),
                  allocation.allocation.terminalID == terminalID,
                  allocation.allocation.recordID == context.recordID,
                  allocation.allocation.build == policy.build else { throw lifecycleFailure(.targetOutcomeUnknown) }
            try await discardManagedConversation(created, allocation: allocation.allocation, policy: policy)
            record.terminal.process = .interrupted
            record.terminal.retentionReason = .interrupted
            try persist(record)
            known[terminalID] = record
            throw CancellationError()
        }
        var current = known[terminalID] ?? record
        if current.revision == 1 {
            current.terminal = projected(created, previous: current.terminal)
            current.revision += 1
            do { try persist(current) }
            catch { current.terminal.retentionWarning = "Recovery information could not be saved" }
        }
        known[terminalID] = current
        if case .openCodeConversation(let restoration) = context.restoration {
            try store.saveConversation(current, restoration: restoration)
        }
        publish()
        return current.terminal
    }

    private func publishImportedAttempt(terminalID: TerminalSessionID, operationID: UUID,
                                        context: HostRecreateContext, source: HostRecordRoute,
                                        target: HostedTerminalReference,
                                        policy: ManagedHostPolicy,
                                        session explicit: TerminalSession? = nil) async throws {
        let session = try explicit ?? store.record(terminalID: terminalID)?.terminal
        guard let session else { throw lifecycleFailure(.targetOutcomeUnknown) }
        if try store.operation(id: operationID)?.state != .started {
            try store.recordOperationOutcome(id: operationID, state: .started,
                                             session: operationSession(session))
        }
        try await policy.recordStarted(operationID: operationID, terminalID: terminalID,
                                       reference: target.host)
        if let barrier = managedImportPublicationBarrier { try await barrier(terminalID) }
        guard let route = try await policy.route(recordID: context.recordID) else {
            throw lifecycleFailure(.wrongOwner)
        }
        if route.current.host.hostID == target.host.hostID,
           route.current.terminalID == terminalID {
            // Already committed by a previous reply whose transport was lost.
        } else {
            guard route == source else { throw lifecycleFailure(.staleReview) }
            let updated = HostRecordRoute(
                recordID: route.recordID,
                current: HostedTerminalReference(host: target.host, terminalID: terminalID),
                revision: route.revision + 1)
            try await policy.commitRoute(updated, operationID: operationID)
        }
        pendingInitialPublication.remove(terminalID)
        pendingImportPublications.removeValue(forKey: terminalID)
        if let final = deferredFinalizations.removeValue(forKey: terminalID) {
            await endManagedAttempt(terminalID, current: final)
        }
    }

    /// Same-Host recovery keeps the stable child role recorded for the exact
    /// authorized source record. A different Host retains the existing ordinary
    /// peer semantics; a role read failure is refused rather than downgraded.
    private func importedAgentChildRole(_ context: HostRecreateContext,
                                        source: HostRecordRoute) throws -> Bool {
        guard source.current.host.hostID == hostID else { return false }
        guard source.recordID == context.recordID else {
            throw lifecycleFailure(.wrongOwner)
        }
        do {
            return try store.agentChildMain(context.recordID) != nil
        } catch {
            throw lifecycleFailure(.storageUnavailable)
        }
    }

    private func importedSpec(_ context: HostRecreateContext) async throws -> TerminalLaunchSpec {
        let title = context.metadata.customName
        switch context.restoration {
        case .openCodeConversation(let restoration):
            if let configuration = restoration.configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw lifecycleFailure(.recoveryUnavailable) }
            }
            for tab in restoration.tabs {
                try await recoveryValidator(OpenCodeResumeContext(sessionID: tab, launch: restoration.launch,
                    configuration: restoration.configuration), restoration.configuration)
            }
            // This descriptor supplies existing import metadata. spawnImported
            // dispatches the distinct restoration to Local's processless client.
            var spec = TerminalLaunchSpec.loginShell(workingDirectory: restoration.launch.workingDirectory)
            spec.harness = .opencode
            spec.openCodeConfiguration = restoration.configuration
            if let title { spec.title = title }
            return spec
        case .shell(let directory):
            guard isSafeRestorationDirectory(directory) else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            var spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
            if let title { spec.title = title }
            return spec
        case .freshHarness(let harness, let directory, let configuration):
            guard isSafeRestorationDirectory(directory) else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            guard harness == .shell || harness.launchCommand != nil else {
                throw lifecycleFailure(.unsupported)
            }
            if harness == .shell {
                return try await importedSpec(HostRecreateContext(
                    recordID: context.recordID, metadata: context.metadata,
                    restoration: .shell(directory: directory),
                    sourceRevision: context.sourceRevision))
            }
            if let configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw lifecycleFailure(.recoveryUnavailable) }
            }
            var spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
            spec.harness = harness
            spec.startup = HarnessStartup(harness: harness)
            spec.openCodeConfiguration = configuration
            if let title { spec.title = title }
            return spec
        case .openCode(let original):
            var target = original
            target.launch.bridgeID = nil
            guard target.isValid else { throw lifecycleFailure(.recoveryUnavailable) }
            if let configuration = target.configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw lifecycleFailure(.recoveryUnavailable) }
            }
            try await recoveryValidator(target, target.configuration)
            var spec = TerminalLaunchSpec.loginShell(
                workingDirectory: target.launch.workingDirectory)
            spec.directHarnessStartup = true
            spec.workingDirectory = target.launch.workingDirectory
            spec.environment = target.launch.environment
            for key in ["XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME"] {
                spec.environment[key] = target.launch.environment[key] ?? ""
            }
            spec.environment["MUXHAVEN_OPENCODE_RECOVERY_PROFILE"] =
                (target.launch.profile ?? .v1).rawValue
            if target.launch.profile?.isV2 == true {
                spec.environment["MUXHAVEN_OPENCODE_RECOVERY_VERSION"] =
                    target.launch.reportedVersion
            }
            spec.startup = HarnessStartup(harness: .opencode,
                                          resumeSessionID: target.sessionID)
            spec.openCodeConfiguration = target.configuration
            if let title { spec.title = title }
            return spec
        case .claudeCode(let session, let directory):
            guard isSafeRestorationDirectory(directory),
                  session.hasResumableIdentity else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            var spec = TerminalLaunchSpec.loginShell(workingDirectory: directory)
            spec.harness = .claudeCode
            // The dedicated Claude program is the PTY program; its launch adds
            // the private settings and `--resume <uuid>` without a shell wrapper.
            spec.directHarnessStartup = true
            spec.startup = HarnessStartup(harness: .claudeCode,
                                          resumeSessionID: session.sessionID)
            spec.claudeCodeSession = session.resuming
            spec.title = title ?? (session.title.isEmpty ? session.sessionID.rawValue : session.title)
            return spec
        }
    }

    // MARK: - Retirement

    public func prepareRetirement(expected: HostReference) async throws -> HostRetirementReceipt {
        let policy = try requireLifecyclePolicy()
        guard expected.hostID == hostID, expected.generation == generation else {
            throw lifecycleFailure(.wrongOwner)
        }
        guard !retirementInProgress else { throw lifecycleFailure(.cleanupIncomplete) }
        retirementInProgress = true
        defer { retirementInProgress = false }
        guard sourceEndFence == nil else { throw lifecycleFailure(.cleanupIncomplete) }

        #if os(macOS)
        let saved = try await policy.retirement(expected) { [lanStopGate] in lanStopGate.closeWhen { true } }
        #else
        let saved = try await policy.retirement(expected)
        #endif
        if let receipt = saved {
            let snapshot = try await policy.snapshot()
            guard let runtime = snapshot.runtimes.first(where: { $0.key == policy.build }),
                  runtime.hostID == expected.hostID else {
                throw lifecycleFailure(.unavailable)
            }
            if runtime.phase == .retired { return receipt }
            guard runtime.phase == .retiring else { throw lifecycleFailure(.unavailable) }
            // The receipt is durable authorization, not proof that the local
            // stop and final directory publication already completed.
            return try await completeRetirement(receipt, policy: policy)
        }

        let revision: UInt64
        do {
            revision = try await policy.beginOrResumeRetirement(expected)
        } catch {
            if lifecycleIssue(from: error) == .wrongOwner {
                let snapshot = try await policy.snapshot()
                let phase = snapshot.runtimes.first(where: { $0.key == policy.build })?.phase
                if phase == .draining || phase == .ready {
                    throw lifecycleFailure(.cleanupIncomplete)
                }
            }
            throw error
        }
        let receipt = HostRetirementReceipt(host: expected, directoryRevision: revision)

        // Close local attach/launch admission before the receipt persistence
        // suspension. The gate stays closed through the clean stop so an ended
        // screen cannot enter between the obstruction check and teardown.
        let (obstruction, ownsGate) = await local.admitRetirement()
        if obstruction != nil {
            await local.releaseRetirementAdmission(ifOwned: ownsGate)
            throw lifecycleFailure(.cleanupIncomplete)
        }
        do {
            if try retirementHostObstruction() {
                throw lifecycleFailure(.cleanupIncomplete)
            }
            if let barrier = managedRetirementReceiptBarrier { await barrier() }
            #if os(macOS)
            try await policy.recordRetirementReceipt(receipt) { [lanStopGate] commit in
                lanStopGate.closeWhen(commit)
            }
            #else
            try await policy.recordRetirementReceipt(receipt)
            #endif
        } catch {
            // If commit outcome could not be proved, retain both gates. A
            // later retry resolves the durable outcome; it cannot reopen LAN.
            #if os(macOS)
            if !lanStopGate.isClosed { await local.releaseRetirementAdmission(ifOwned: ownsGate) }
            #else
            await local.releaseRetirementAdmission(ifOwned: ownsGate)
            #endif
            throw error
        }
        return try await completeRetirement(receipt, policy: policy)
    }

    /// The receipt is already durable when this runs. Never return it before the
    /// local stop and `retired` publication succeed; the RPC server keys its
    /// controlled exit on this return value. The local admission remains closed
    /// even on a failed teardown so a retry can finish without admitting new work.
    private func completeRetirement(_ receipt: HostRetirementReceipt,
                                    policy: ManagedHostPolicy) async throws -> HostRetirementReceipt {
        let (obstruction, _) = await local.admitRetirement()
        if obstruction != nil { throw lifecycleFailure(.cleanupIncomplete) }
        if try retirementHostObstruction() { throw lifecycleFailure(.cleanupIncomplete) }
        if let barrier = managedRetirementPostReceiptBarrier { try await barrier() }
        #if os(macOS)
        // The durable receipt has already fenced LAN, even if local teardown
        // now refuses and must be retried.
        do { try await local.admitIdleStop() }
        catch { throw lifecycleFailure(.cleanupIncomplete) }
        if let barrier = lanFenceBarrierForTesting { await barrier() }
        await local.stopAfterIdleAdmission()
        #else
        do { try await local.stopIfIdle() }
        catch { throw lifecycleFailure(.cleanupIncomplete) }
        #endif
        #if os(macOS)
        await stopLANSharing()
        #endif
        try await policy.finishRetirement(receipt)
        return receipt
    }

    private func retirementHostObstruction() throws -> Bool {
        if !pendingInitialPublication.isEmpty || !deferredFinalizations.isEmpty
            || !pendingImportPublications.isEmpty || !recovering.isEmpty || !endingRecords.isEmpty {
            return true
        }
        if try !store.pendingEndAndForget().isEmpty { return true }
        if try store.hasUnresolvedTransferEnds(hostID: hostID) { return true }
        if try store.hasUnresolvedAttemptCleanups(hostID: hostID) { return true }
        if try !store.unresolvedConversationStops().isEmpty { return true }
        if try store.pendingSurfaceReplacementCount() > 0 { return true }
        if !pendingSurfacePublications.isEmpty { return true }
        return false
    }

    // MARK: - Context and validation helpers

    private func requireLifecyclePolicy() throws -> ManagedHostPolicy {
        guard let policy else { throw lifecycleFailure(.unsupported) }
        return policy
    }

    /// The original routed attempt's execution surface. Destination restoration
    /// chooses what the target recreates, never which source cleanup proof is
    /// required.
    private func sourceExecutionSurface(for plan: HostUpgradePlan) throws -> OpenCodeSurface {
        guard let record = try store.record(id: plan.route.recordID),
              record.terminal.id == plan.route.current.terminalID,
              record.generation == plan.route.current.host.generation,
              plan.route.current.host.hostID == hostID else {
            throw lifecycleFailure(.wrongOwner)
        }
        if record.terminal.surface == .conversation { return .conversation }
        // A durable native context is proof of the original allocation even if
        // a legacy catalogue row omitted the surface bit.
        if try store.conversationRestoration(terminalID: record.terminal.id) != nil {
            return .conversation
        }
        return .tui
    }

    private func resolvedRestoration(for terminal: TerminalSession,
                                      requested: HostRestoration?) async throws -> HostRestoration {
        let configuration = terminal.openCodeConfiguration
        switch requested {
        case .openCodeConversation(let restoration):
            if let configuration = restoration.configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw lifecycleFailure(.recoveryUnavailable) }
            }
            for tab in restoration.tabs {
                try await recoveryValidator(OpenCodeResumeContext(sessionID: tab, launch: restoration.launch,
                    configuration: restoration.configuration), restoration.configuration)
            }
            return .openCodeConversation(restoration)
        case .shell(let directory):
            guard isSafeRestorationDirectory(directory) else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            return .shell(directory: directory)
        case .freshHarness(let harness, let directory, let configuration):
            guard isSafeRestorationDirectory(directory) else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            guard harness == .shell || harness.launchCommand != nil else {
                throw lifecycleFailure(.unsupported)
            }
            if let configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw lifecycleFailure(.recoveryUnavailable) }
            }
            return .freshHarness(harness, directory: directory, configuration: configuration)
        case .claudeCode(let session, let directory):
            guard isSafeRestorationDirectory(directory),
                  session.hasResumableIdentity,
                  let saved = terminal.claudeCodeSession,
                  saved.sessionID == session.sessionID,
                  saved.hasResumableIdentity,
                  directory == terminal.workingDirectory else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            return .claudeCode(session, directory: directory)
        case .openCode(var resume):
            resume.launch.bridgeID = nil
            if resume.configuration == nil { resume.configuration = configuration }
            guard resume.isValid else { throw lifecycleFailure(.recoveryUnavailable) }
            if let configuration = resume.configuration {
                do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                catch { throw lifecycleFailure(.recoveryUnavailable) }
            }
            do { try await recoveryValidator(resume, resume.configuration) }
            catch { throw lifecycleFailure(.recoveryUnavailable) }
            if terminal.surface == .conversation {
                return .openCodeConversation(try Self.conversationRestoration(for: resume,
                    saved: store.conversationRestoration(terminalID: terminal.id)))
            }
            return .openCode(resume)
        case nil:
            if terminal.surface == .conversation {
                guard let restoration = try store.conversationRestoration(terminalID: terminal.id) else {
                    throw lifecycleFailure(.recoveryUnavailable)
                }
                return try await resolvedRestoration(for: terminal, requested: .openCodeConversation(restoration))
            }
            let harness = terminal.recoveryHarness ?? terminal.harness
            if harness == .opencode {
                guard var resume = terminal.openCodeResume, resume.isValid else {
                    throw lifecycleFailure(.recoveryUnavailable)
                }
                resume.launch.bridgeID = nil
                if resume.configuration == nil { resume.configuration = configuration }
                if let configuration = resume.configuration {
                    do { try OpenCodeConfigurationFile.validate(path: configuration.path) }
                    catch { throw lifecycleFailure(.recoveryUnavailable) }
                }
                do { try await recoveryValidator(resume, resume.configuration) }
                catch { throw lifecycleFailure(.recoveryUnavailable) }
                return .openCode(resume)
            }
            guard isSafeRestorationDirectory(terminal.workingDirectory) else {
                throw lifecycleFailure(.recoveryUnavailable)
            }
            return .shell(directory: terminal.workingDirectory)
        }
    }

    func reviewContext(_ record: RetainedSession,
                               restoration: HostRestoration) throws -> HostRecreateContext {
        let metadata = SessionMetadata(
            group: record.terminal.metadata?.group,
            customName: record.terminal.metadata?.customName,
            pinned: record.terminal.metadata?.pinned ?? false)
        let revision: UInt64
        do { revision = try store.upgradeContextRevision(recordID: record.id) }
        catch { throw lifecycleFailure(.storageUnavailable) }
        return HostRecreateContext(recordID: record.id, metadata: metadata,
                                   restoration: restoration, sourceRevision: revision)
    }

    /// A reviewed restoration is a statement about the current source attempt,
    /// not a free-form destination. A changed root/configuration/session must be
    /// reviewed again before the destructive admission.
    private func validateRestoration(_ restoration: HostRestoration,
                                     matches record: RetainedSession) throws {
        switch restoration {
        case .openCodeConversation(let requested):
            guard record.terminal.surface == .conversation,
                  try store.conversationRestoration(terminalID: record.terminal.id) == requested,
                  record.terminal.openCodeConfiguration == requested.configuration,
                  (record.terminal.openCodeConversationTabs ?? []) == requested.tabs,
                  record.terminal.openCodeConversationSelected == requested.selected else {
                throw lifecycleFailure(.staleReview)
            }
        case .shell(let directory):
            guard directory == record.terminal.workingDirectory else {
                throw lifecycleFailure(.staleReview)
            }
        case .openCode(let requested):
            guard var saved = record.terminal.openCodeResume else {
                throw lifecycleFailure(.staleReview)
            }
            saved.launch.bridgeID = nil
            if saved.configuration == nil {
                saved.configuration = record.terminal.openCodeConfiguration
            }
            var normalized = requested
            normalized.launch.bridgeID = nil
            if normalized.configuration == nil {
                normalized.configuration = record.terminal.openCodeConfiguration
            }
            guard normalized.sessionID == saved.sessionID,
                  normalized.launch == saved.launch,
                  normalized.configuration == saved.configuration else {
                throw lifecycleFailure(.staleReview)
            }
        case .freshHarness(_, let directory, let configuration):
            guard directory == record.terminal.workingDirectory else {
                throw lifecycleFailure(.staleReview)
            }
            if let configuration, configuration != record.terminal.openCodeConfiguration {
                throw lifecycleFailure(.staleReview)
            }
        case .claudeCode(let requested, let directory):
            // Termination updates the snapshot state to `.ended`; that is
            // expected and must not invalidate an otherwise reviewed restore.
            // Compare the stable conversation identity and its directory, not
            // mutable state/title/transcript.
            guard record.terminal.harness == .claudeCode,
                  directory == record.terminal.workingDirectory,
                  requested.hasResumableIdentity,
                  let saved = record.terminal.claudeCodeSession,
                  saved.sessionID == requested.sessionID,
                  saved.hasResumableIdentity else {
                throw lifecycleFailure(.staleReview)
            }
        }
    }

    private func requireReviewedCleanup(record: RetainedSession,
                                        host: HostReference) throws {
        let cleanup = try store.attemptCleanup(
            recordID: record.id, terminalID: record.terminal.id, host: host)
        if cleanup == .unconfirmed {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        if !record.terminal.process.isLive, cleanup != .confirmed {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
    }

    /// Revalidate the exact reviewed attempt, restoration, full context and its
    /// independent counter against the LATEST durable catalogue row. It runs
    /// after every suspension on the durable ended-history path, so a rename,
    /// group or pin committed in that gap can never be omitted from a receipt.
    private func requireDurableReceiptContext(plan: HostUpgradePlan,
                                              stored: HostUpgradePlan) async throws {
        guard let record = try store.record(id: plan.route.recordID),
              record.terminal.id == plan.route.current.terminalID,
              record.generation == plan.route.current.host.generation,
              stored.route.current.host.hostID == hostID else {
            throw lifecycleFailure(.wrongOwner)
        }
        try validateRestoration(stored.context.restoration, matches: record)
        guard try reviewContext(record, restoration: stored.context.restoration) == stored.context else {
            throw lifecycleFailure(.staleReview)
        }
        guard try store.isAttemptTransferred(terminalID: record.terminal.id) == false else {
            throw lifecycleFailure(.wrongOwner)
        }
        guard try store.attemptCleanup(
            recordID: record.id, terminalID: record.terminal.id,
            host: stored.route.current.host) == .confirmed else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
    }

    /// Strict durable proof for an ended historical attempt whose Local ended
    /// screen is gone. Absence of a terminal is not success: the directory route,
    /// exact attempt generation, acknowledged end and attempt-qualified cleanup
    /// must all still describe this record.
    @discardableResult
    private func requireDurableEndedSource(record: RetainedSession,
                                           route: HostRecordRoute,
                                           policy: ManagedHostPolicy) async throws
        -> HostConversationStopReceipt? {
        guard !record.terminal.process.isLive else {
            throw lifecycleFailure(.staleReview)
        }
        guard let currentRoute = try await policy.route(recordID: record.id),
              currentRoute == route,
              route.current.host.hostID == hostID,
              route.current.terminalID == record.terminal.id,
              route.current.host.generation == record.generation else {
            throw lifecycleFailure(.staleReview)
        }
        guard try store.isAttemptTransferred(terminalID: record.terminal.id) == false else {
            throw lifecycleFailure(.wrongOwner)
        }
        guard try store.attemptCleanup(
            recordID: record.id, terminalID: record.terminal.id,
            host: route.current.host) == .confirmed else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        if record.terminal.surface == .conversation {
            return try await requireDurableEndedConversationStop(record: record, route: currentRoute,
                                                                 policy: policy)
        }
        // Exact owner-observed PTY provenance for the ORIGINAL attempt. A bare
        // `.exited` projection, a generic catalogue end and a cleanup
        // acknowledgement are separate facts and never substitute.
        let observedEnd: Bool
        do {
            observedEnd = try store.hasObservedProcessEnd(
                recordID: record.id, terminalID: record.terminal.id,
                host: route.current.host)
        } catch {
            // An unreadable/mismatched provenance row is a storage failure, not
            // an absent-and-clean result.
            throw lifecycleFailure(.storageUnavailable)
        }
        guard observedEnd else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        guard let operationID = try store.operationID(terminalID: record.terminal.id),
              let operation = try store.operation(id: operationID),
              operation.state == .ended,
              let outcome = try await policy.operationOutcome(id: operationID),
              outcome == .ended else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        return nil
    }

    /// Exact committed native stop for an already-ended attempt. The stop must
    /// belong to the source allocation and be acknowledged by the directory;
    /// this is proof of the existing end, not a request for a second stop.
    private func requireDurableEndedConversationStop(record: RetainedSession,
                                                     route: HostRecordRoute,
                                                     policy: ManagedHostPolicy) async throws
        -> HostConversationStopReceipt {
        guard record.terminal.surface == .conversation,
              let stop = try store.confirmedConversationEnd(recordID: record.id,
                                                             terminal: route.current),
              let positive = try await policy.conversationStop(stop.identity),
              positive.receipt == stop, positive.cleanupConfirmed,
              let attempt = try await policy.attemptState(recordID: record.id,
                                                          terminalID: record.terminal.id),
              attempt.operationID == stop.identity.allocationID,
              attempt.state == .ended, attempt.outcome == .ended else {
            throw lifecycleFailure(.sourceEndUnconfirmed)
        }
        return stop
    }

    private func isSafeRestorationDirectory(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 8_192 && !value.utf8.contains(0)
    }

    private func lifecycleFailure(_ issue: HostLifecycleIssue) -> TerminalHostError {
        .launchFailed(issue.rawValue)
    }

    nonisolated private func lifecycleIssue(from error: any Error) -> HostLifecycleIssue? {
        guard case .launchFailed(let raw) = error as? TerminalHostError else { return nil }
        return HostLifecycleIssue(rawValue: raw)
    }
}
