import Foundation
import MuxHavenCore

/// Exact-owner execution for one reviewed maintenance effect. The directory
/// admission is the cross-process linearization point; the local permit is the
/// in-process mutation/termination exclusion that survives every await.
extension PersistentTerminalHost {
    public func endForMaintenance(
        _ request: HostMaintenanceEndRequest
    ) async throws -> HostMaintenanceEffectStatus {
        guard policy != nil else { throw maintenanceFailure(.unsupported) }
        let effectID = request.identity.effectID
        if let flight = maintenanceFlights[effectID] {
            guard flight.request == request else {
                throw maintenanceFailure(.wrongOwner)
            }
            return try await flight.task.value
        }

        // No await occurs before the permit and flight are installed. A second
        // caller therefore joins this exact invocation instead of admitting or
        // executing another one.
        let permit = try acquireMaintenancePermit(request)
        let token = UUID()
        let task = Task { try await self.performEndForMaintenance(request, permit: permit) }
        maintenanceFlights[effectID] = MaintenanceFlight(
            token: token, request: request, task: task)
        do {
            let status = try await task.value
            if maintenanceFlights[effectID]?.token == token {
                maintenanceFlights.removeValue(forKey: effectID)
            }
            return status
        } catch {
            if maintenanceFlights[effectID]?.token == token {
                maintenanceFlights.removeValue(forKey: effectID)
            }
            throw error
        }
    }

    /// Read-only durable status. It never admits, executes, revokes or
    /// reconstructs an executor from absence.
    public func maintenanceStatus(
        _ identity: HostMaintenanceEffectIdentity
    ) async throws -> HostMaintenanceEffectStatus {
        guard let policy else { throw maintenanceFailure(.unsupported) }
        // A current generation may read retained evidence for an older effect of
        // this same Host ID. A different Host ID is never the same owner.
        guard identity.terminal.host.hostID == hostID,
              identity.terminal.host.hostID == policy.reference.hostID else {
            throw maintenanceFailure(.wrongOwner)
        }
        return try await policy.maintenanceStatus(identity)
    }

    private func performEndForMaintenance(
        _ request: HostMaintenanceEndRequest,
        permit: MaintenanceMutationPermit
    ) async throws -> HostMaintenanceEffectStatus {
        guard let policy else { throw maintenanceFailure(.unsupported) }
        defer { releaseMaintenancePermit(permit) }
        try validateMaintenancePermit(permit, request: request)
        if let barrier = maintenancePreAdmissionBarrier { await barrier() }
        try validateMaintenancePermit(permit, request: request)
        guard !stopped, !Task.isCancelled else {
            throw maintenanceFailure(.unavailable)
        }

        let decision: HostMaintenanceAdmissionDecision
        do {
            decision = try await policy.admitMaintenance(
                request, executor: policy.reference,
                invocationID: permit.invocationID)
        } catch {
            // A committed insert whose acknowledgement was lost is queryable
            // uncertainty. It never authorizes effects or a replacement
            // executor. A definitive pre-commit rejection stays an error.
            if let status = try? await policy.maintenanceStatus(request.identity),
               status.identity == request.identity,
               status.admission == .admitted {
                return status
            }
            throw error
        }

        switch decision {
        case .observe(let status):
            // Existing rows, revocations, duplicates and every reopened owner
            // observe only. The durable row cannot mint a new invocation.
            return status
        case .execute(let invocationID):
            guard invocationID == permit.invocationID else {
                throw maintenanceFailure(.wrongOwner)
            }
            if let barrier = maintenancePostAdmissionBarrier { await barrier() }
            try validateMaintenancePermit(permit, request: request)
            guard !stopped, !Task.isCancelled else {
                // A committed admission remains queryable uncertainty. Owner
                // shutdown or cancellation never starts a replacement effect.
                if let status = try? await policy.maintenanceStatus(request.identity),
                   status.admission == .admitted {
                    return status
                }
                throw maintenanceFailure(.unavailable)
            }
            return try await executeMaintenanceEnd(
                request, permit: permit, policy: policy)
        }
    }

    private func executeMaintenanceEnd(
        _ request: HostMaintenanceEndRequest,
        permit: MaintenanceMutationPermit,
        policy: ManagedHostPolicy
    ) async throws -> HostMaintenanceEffectStatus {
        let identity = permit.identity
        let terminalID = identity.terminal.terminalID
        try validateMaintenancePermit(permit, request: request)

        guard let record = try store.record(terminalID: terminalID),
              record.id == identity.recordID,
              record.terminal.id == terminalID,
              record.generation == identity.terminal.host.generation else {
            throw maintenanceFailure(.wrongOwner)
        }
        guard record.terminal.process.isLive,
              record.terminal.process != .terminating,
              try store.attemptCleanup(
                recordID: identity.recordID,
                terminalID: terminalID,
                host: identity.terminal.host) != .unconfirmed else {
            // The admitted invocation cannot recreate or replay an already
            // ended, independently terminating or cleanup-uncertain attempt.
            // Publish only facts the exact attempt already has.
            return try await publishMaintenanceEvidence(
                permit, policy: policy, issue: .cleanupIncomplete)
        }

        if record.terminal.surface == .conversation {
            try await assertMaintenanceExecution(permit: permit, request: request, policy: policy)
            guard let attempt = try await policy.attemptState(recordID: record.id, terminalID: terminalID) else {
                throw maintenanceFailure(.wrongOwner)
            }
            try validateMaintenancePermit(permit, request: request)
            try markEnding(terminalID, reason: .quit)
            let stop = try await stopManagedConversation(recordID: record.id, allocationID: attempt.operationID,
                operationID: identity.effectID, terminal: identity.terminal, purpose: .maintenance, policy: policy)
            try await policy.recordConversationStop(stop, cleanupConfirmed: true)
            let evidence = try HostMaintenanceConversationEvidence(stop: stop, cleanup: .confirmed, issues: [])
            let result = try await policy.recordMaintenanceConversationEvidence(identity,
                invocationID: permit.invocationID, evidence: evidence)
            guard var ended = try store.record(id: record.id), ended.terminal.id == terminalID else {
                throw maintenanceFailure(.wrongOwner)
            }
            ended.terminal.process = .exited(code: nil)
            ended.terminal.retentionReason = .quit
            ended.revision += 1
            try persist(ended)
            known[terminalID] = ended
            publish()
            return result
        }

        do {
            try markEnding(terminalID, reason: .quit)
        } catch {
            return try await publishMaintenanceEvidence(
                permit, policy: policy,
                issue: maintenanceIssue(from: error) ?? .cleanupIncomplete)
        }

        // `terminateForQuitAdmitted` persists the exact cleanup intent
        // immediately before the destructive PTY step and confirms it only
        // after the real owner end. A maintenance caller must not pre-seed an
        // unconfirmed row, which is reserved for an already-failed attempt.
        // This callback runs after every existing ownership/cleanup await and
        // immediately before the PTY submission. It checks the exact admitted
        // invocation/attempt, never revocable driver authority or Task 8 rows.
        let admission: HostTerminationAdmission = { [request, permit, policy] _ in
            try await self.assertMaintenanceExecution(
                permit: permit, request: request, policy: policy)
        }
        var executionError: (any Error)?
        do {
            try await terminateForQuitAdmitted(
                [terminalID], admission: admission,
                maintenancePermit: permit)
        } catch {
            executionError = error
        }
        let issue = executionError.flatMap(maintenanceIssue(from:))
            ?? (executionError == nil ? nil : .sourceEndUnconfirmed)
        return try await publishMaintenanceEvidence(
            permit, policy: policy, issue: issue)
    }

    private func assertMaintenanceExecution(
        permit: MaintenanceMutationPermit,
        request: HostMaintenanceEndRequest,
        policy: ManagedHostPolicy
    ) async throws {
        try validateMaintenancePermit(permit, request: request)
        guard sourceEndFence == nil else {
            throw maintenanceFailure(.cleanupIncomplete)
        }
        guard let route = try await policy.route(
            recordID: permit.identity.recordID),
              route.current == permit.identity.terminal else {
            throw maintenanceFailure(.wrongOwner)
        }
        try validateMaintenancePermit(permit, request: request)
    }

    private func publishMaintenanceEvidence(
        _ permit: MaintenanceMutationPermit,
        policy: ManagedHostPolicy,
        issue: HostLifecycleIssue?
    ) async throws -> HostMaintenanceEffectStatus {
        let evidence = try maintenanceEvidence(permit, issue: issue)
        return try await policy.recordMaintenanceEvidence(
            permit.identity, invocationID: permit.invocationID, evidence: evidence)
    }

    /// PTY and cleanup facts are aggregated independently from the exact
    /// attempt. A generic operation end or a missing cache row never becomes
    /// either fact.
    private func maintenanceEvidence(
        _ permit: MaintenanceMutationPermit,
        issue: HostLifecycleIssue?
    ) throws -> HostMaintenanceEvidence {
        let terminal = permit.identity.terminal
        let observed = try store.hasObservedProcessEnd(
            recordID: permit.identity.recordID,
            terminalID: terminal.terminalID, host: terminal.host)
        let cleanup = try store.attemptCleanup(
            recordID: permit.identity.recordID,
            terminalID: terminal.terminalID, host: terminal.host)
        let cleanupState: HostMaintenanceCleanupState
        switch cleanup {
        case .confirmed:
            cleanupState = .confirmed
        case .unconfirmed:
            cleanupState = .failed(.sourceEndUnconfirmed)
        case nil:
            cleanupState = observed ? .failed(.sourceEndUnconfirmed) : .unconfirmed
        }
        return HostMaintenanceEvidence(
            pty: observed ? .ended : .unconfirmed,
            cleanup: cleanupState,
            issues: issue.map { [$0] } ?? [])
    }

    private func acquireMaintenancePermit(
        _ request: HostMaintenanceEndRequest
    ) throws -> MaintenanceMutationPermit {
        guard let policy else { throw maintenanceFailure(.unsupported) }
        let identity = request.identity
        let executing = HostReference(hostID: hostID, generation: generation)
        guard identity.terminal.host == executing,
              identity.terminal.host == policy.reference else {
            throw maintenanceFailure(.wrongOwner)
        }
        guard sourceEndFence == nil else {
            throw maintenanceFailure(.cleanupIncomplete)
        }
        guard let record = try known[identity.terminal.terminalID]
                ?? store.record(terminalID: identity.terminal.terminalID),
              record.id == identity.recordID,
              record.terminal.id == identity.terminal.terminalID,
              record.generation == identity.terminal.host.generation else {
            throw maintenanceFailure(.wrongOwner)
        }
        if try store.isAttemptTransferred(
            terminalID: identity.terminal.terminalID) {
            throw maintenanceFailure(.wrongOwner)
        }
        try requireNoMaintenanceMutation(recordID: identity.recordID)
        let permit = MaintenanceMutationPermit(
            identity: identity, invocationID: UUID())
        maintenanceMutationPermits[identity.recordID] = permit
        return permit
    }

    private func validateMaintenancePermit(
        _ permit: MaintenanceMutationPermit,
        request: HostMaintenanceEndRequest
    ) throws {
        guard permit.identity == request.identity,
              maintenanceMutationPermits[permit.identity.recordID] == permit else {
            throw maintenanceFailure(.wrongOwner)
        }
        let terminal = permit.identity.terminal
        guard let record = try store.record(terminalID: terminal.terminalID),
              record.id == permit.identity.recordID,
              record.terminal.id == terminal.terminalID,
              record.generation == terminal.host.generation,
              HostReference(hostID: hostID, generation: generation) == terminal.host else {
            throw maintenanceFailure(.wrongOwner)
        }
        if try store.isAttemptTransferred(terminalID: terminal.terminalID) {
            throw maintenanceFailure(.wrongOwner)
        }
    }

    private func releaseMaintenancePermit(_ permit: MaintenanceMutationPermit) {
        if maintenanceMutationPermits[permit.identity.recordID] == permit {
            maintenanceMutationPermits.removeValue(forKey: permit.identity.recordID)
        }
    }

    private func maintenanceFailure(_ issue: HostLifecycleIssue) -> TerminalHostError {
        .launchFailed(issue.rawValue)
    }

    private func maintenanceIssue(from error: any Error) -> HostLifecycleIssue? {
        if let issue = error as? HostLifecycleIssue { return issue }
        guard case .launchFailed(let raw) = error as? TerminalHostError else {
            return nil
        }
        return HostLifecycleIssue(rawValue: raw)
    }
}
