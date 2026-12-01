import Foundation
import MuxHavenCore

extension PersistentTerminalHost {
    /// Reviews one live original managed PTY. Recovery/import/surface successors
    /// and processless conversations are deliberately ineligible: their route
    /// revision or surface cannot satisfy this exact first-attempt contract.
    public func reviewEndAndForget(_ id: TerminalSessionID) async throws
        -> HostEndAndForgetReview? {
        guard let policy,
              let record = try store.record(terminalID: id),
              record.terminal.id == id,
              record.terminal.recordID == record.id,
              record.terminal.surface != .conversation,
              record.terminal.process.isLive,
              try !store.isAttemptTransferred(terminalID: id),
              !endingRecords.contains(record.id),
              !recovering.contains(record.id),
              switchOperations[record.id] == nil,
              let live = await local.surfaceSession(id),
              live.process.isLive else {
            return nil
        }
        let host = HostReference(hostID: hostID, generation: generation)
        guard let route = try await policy.route(recordID: record.id),
              route.revision == 1,
              route.current == HostedTerminalReference(host: host, terminalID: id),
              let attempt = try await policy.attemptState(recordID: record.id,
                                                          terminalID: id),
              attempt.kind == .create,
              attempt.state == .live,
              let outcome = attempt.outcome,
              case .started(let owner) = outcome,
              owner == route.current else {
            return nil
        }
        return HostEndAndForgetReview(route: route)
    }

    /// Ends and removes the exact reviewed original PTY. A missing route,
    /// changed successor, unresolved cleanup or absent owner observation keeps
    /// the record; only the owner-observed exit can authorize deletion.
    public func endAndForget(_ review: HostEndAndForgetReview) async throws {
        guard let policy else { throw TerminalHostError.endAndForget(.unsupported) }
        let id = review.route.current.terminalID
        let host = HostReference(hostID: hostID, generation: generation)
        guard review.route.revision == 1,
              review.route.current.host == host,
              let initial = try store.record(terminalID: id),
              initial.terminal.id == id,
              initial.terminal.recordID == initial.id,
              initial.generation == host.generation,
              initial.terminal.surface != .conversation,
              try !store.isAttemptTransferred(terminalID: id) else {
            throw TerminalHostError.endAndForget(.staleReview)
        }

        // Claim before any suspension. A same-Host switch or recovery must not
        // advance this record while the reviewed end is being admitted.
        guard endingRecords.insert(initial.id).inserted else {
            throw TerminalHostError.endAndForget(.staleReview)
        }
        defer { endingRecords.remove(initial.id) }
        guard !recovering.contains(initial.id),
              switchOperations[initial.id] == nil,
              !retirementInProgress else {
            throw TerminalHostError.endAndForget(.staleReview)
        }

        let route: HostRecordRoute
        let attempt: HostDirectoryStore.AttemptState
        do {
            guard let current = try await policy.route(recordID: initial.id),
                  current == review.route else {
                throw TerminalHostError.endAndForget(.staleReview)
            }
            route = current
            guard let currentAttempt = try await policy.attemptState(
                recordID: initial.id, terminalID: id),
                  currentAttempt.kind == .create else {
                throw TerminalHostError.endAndForget(.staleReview)
            }
            if currentAttempt.state == .live {
                guard let outcome = currentAttempt.outcome,
                      case .started(let owner) = outcome,
                      owner == current.current else {
                    throw TerminalHostError.endAndForget(.staleReview)
                }
            } else {
                guard currentAttempt.state == .ended else {
                    throw TerminalHostError.endAndForget(.staleReview)
                }
            }
            attempt = currentAttempt
        } catch let error as TerminalHostError {
            throw error
        } catch {
            throw TerminalHostError.endAndForget(.exitUnconfirmed)
        }

        let live = await local.sourceEndLiveStateIfPresent(id)
        if live?.session.process.isLive == true {
            guard attempt.state == .live else {
                throw TerminalHostError.endAndForget(.staleReview)
            }
            do {
                try await terminateResolved(id, acceptingNaturalPTYExit: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if try await reconcileEndAndForgetExit(route) != nil {
                    // A real cleanup or persistence failure after end is not
                    // permission to clear, even if we can now prove the exit.
                    throw TerminalHostError.endAndForget(.endedNotCleared)
                }
                throw TerminalHostError.endAndForget(.exitUnconfirmed)
            }
        }

        guard try await reconcileEndAndForgetExit(route) != nil else {
            throw TerminalHostError.endAndForget(.exitUnconfirmed)
        }

        do {
            try requireNoMaintenanceMutation(recordID: initial.id)
            guard sourceEndFence != initial.id else { throw HostLifecycleIssue.cleanupIncomplete }
            let host = route.current.host
            switch try store.attemptCleanup(recordID: initial.id, terminalID: id, host: host) {
            case .unconfirmed:
                throw HostLifecycleIssue.cleanupIncomplete
            case nil:
                // Natural exit needs the same canonical resource cleanup (but
                // no PTY signal) and ordinary-end proof if the clear rolls back.
                try store.recordAttemptCleanup(recordID: initial.id, terminalID: id,
                                               host: host, state: .unconfirmed)
                try await local.cleanupNaturallyExitedPTY(id)
                try store.recordAttemptCleanup(recordID: initial.id, terminalID: id,
                                               host: host, state: .confirmed)
            case .confirmed:
                break
            }
            try await publishOrdinaryEndFact(recordID: initial.id, terminalID: id,
                                             generation: host.generation)
            try await local.forgetObservedPTYIfPresent(id)
            try await policy.commitEndAndForget(review, store: store)
            try store.finishEndAndForget(review, committed: true)
        } catch {
            throw TerminalHostError.endAndForget(.endedNotCleared)
        }
        known.removeValue(forKey: id)
        publish()
    }

    // Use the exact same owner facts as the asynchronous process-end callback,
    // without waiting for that callback or mistaking an absent projection for exit.
    private func reconcileEndAndForgetExit(_ route: HostRecordRoute) async throws -> RetainedSession? {
        let id = route.current.terminalID
        let live = await local.sourceEndLiveStateIfPresent(id)
        do {
            guard var current = try store.record(id: route.recordID), current.terminal.id == id,
                  current.generation == route.current.host.generation else { return nil }
            if let live {
                guard live.processEndObserved, case .exited = live.session.process else { return nil }
                guard let updated = try commitSourceFactObservation(SourceFactObservation(
                    session: live.session, stamp: live.stamp, processEndObserved: true), terminalID: id) else {
                    return nil
                }
                current = updated
                // A prior publication can contain the same `.exited` projection
                // without its owner observation. The merge may have been a no-op.
                if try !store.hasObservedProcessEnd(recordID: current.id, terminalID: id,
                                                   host: route.current.host) {
                    try store.recordObservedProcessEnd(recordID: current.id, terminalID: id,
                                                       host: route.current.host)
                }
            }
            guard case .exited = current.terminal.process,
                  try store.hasObservedProcessEnd(recordID: current.id, terminalID: id,
                                                  host: route.current.host) else { return nil }
            return current
        } catch {
            throw TerminalHostError.endAndForget(.endedNotCleared)
        }
    }

    /// Called under the service's exclusive catalogue ownership before it accepts RPCs.
    package func replayEndAndForget() async throws {
        guard let policy else { return }
        for review in try store.pendingEndAndForget() {
            let committed = try await policy.didCommitEndAndForget(review)
            try store.finishEndAndForget(review, committed: committed)
        }
    }
}
