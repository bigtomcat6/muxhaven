#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

private func expectIssue(_ expected: HostLifecycleIssue,
                         _ body: () async throws -> Void) async -> Bool {
    do {
        try await body()
        return false
    } catch let issue as HostLifecycleIssue {
        return issue == expected
    } catch {
        return false
    }
}

private func reference(_ session: TerminalSession,
                       in directory: HostDirectoryStore) async throws
    -> HostedTerminalReference {
    let recordID = try #require(session.recordID)
    let route = try #require(try await directory.route(recordID))
    return route.current
}

private func updateOutcome(_ operation: () async throws -> HostUpdateResult)
    async -> Result<HostUpdateResult, HostLifecycleIssue> {
    do {
        return .success(try await operation())
    } catch let issue as HostLifecycleIssue {
        return .failure(issue)
    } catch {
        return .failure(.unavailable)
    }
}

private func effectIdentities(_ review: HostUpdateReview) -> Set<UUID> {
    Set(review.attempts.compactMap(\.effectID))
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostUpdateAllTests {
    @Test(arguments: [false, true])
    func freshManagedHostCanActivateAndPublishANormalPTY(surfaces: Bool) async throws {
        let fixture = try await HostMaintenanceFixture.make(surfaces: surfaces)
        do {
            try await fixture.activateTarget()
            let terminal = try await fixture.createTargetTerminal()
            let recordID = try #require(terminal.recordID)
            let route = try #require(try await fixture.directory.route(recordID))
            #expect(route.current.terminalID == terminal.id)
            #expect(route.current.host.hostID == fixture.targetStore.hostID)
            #expect(await fixture.targetHost.runtimeInfo()?.supportsSurfaceLifecycle == surfaces)
            try await fixture.targetHost.terminateForQuit([terminal.id])
        } catch { await fixture.shutdown(); throw error }
        await fixture.shutdown()
    }

    @Test(arguments: [false, true])
    func conversationMaintenanceUsesDistinctStopAndRequiresCanonicalCleanup(cleanupConfirmed: Bool) async throws {
        let fixture = try await HostMaintenanceFixture.make(surfaces: true)
        do {
            try await fixture.activateSource()
            let (session, ticket) = try await fixture.conversationOwnerBoundary()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.conversationTickets[session.id] = ticket
            script.conversationCleanupConfirmed = cleanupConfirmed
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let result = try await controller.updateAll(review)
            #expect(await probe.endRequests().count == 1)
            #expect(result.targetActivated == cleanupConfirmed)
            #expect(result.ended.count == (cleanupConfirmed ? 1 : 0))
            let retained = try #require(try await fixture.directory.retainedMaintenanceReviews().first { $0.review.id == review.id })
            let evidence = try #require(retained.statuses.first)
            #expect(evidence.pty == .unconfirmed)
            #expect(evidence.conversation?.stop.identity.ticket == ticket)
            #expect(evidence.hasConfirmedOwnedExecution == cleanupConfirmed)
        } catch { await fixture.shutdown(); throw error }
        await fixture.shutdown()
    }

    @Test(arguments: [false, true], [-1, 0, 2, 3, 4, 5])
    func conversationMaintenanceRefusesMissingOrUnknownSurfaceBeforeEnd(target: Bool, revision: Int) async throws {
        let fixture = try await HostMaintenanceFixture.make(surfaces: true)
        do {
            try await fixture.activateSource()
            let (session, ticket) = try await fixture.conversationOwnerBoundary()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.conversationTickets[session.id] = ticket
            let key = target ? fixture.targetKey : fixture.sourceKey
            if revision < 3 { script.surfaceRevisionOverrides[key] = revision }
            else { script.conversationRevisionOverrides[key] = revision == 3 ? -1 : (revision == 4 ? 0 : 2) }
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let result = try await controller.updateAll(review)
            #expect(!result.targetActivated)
            #expect(result.ended.isEmpty)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
        } catch { await fixture.shutdown(); throw error }
        await fixture.shutdown()
    }

    @Test func ptyMaintenanceDoesNotAcquireTheConversationCapabilityGate() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.surfaceRevisionOverrides[fixture.sourceKey] = -1
            script.surfaceRevisionOverrides[fixture.targetKey] = -1
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let result = try await controller.updateAll(review)
            #expect(result.targetActivated)
            #expect(result.ended.count == 1)
        } catch { await fixture.shutdown(); throw error }
        await fixture.shutdown()
    }

    @Test func newTerminalDuringReviewRequiresFreshReview() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let first = try await fixture.createSourceTerminal()
            let firstReference = try await reference(first, in: fixture.directory)
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            let review = try await controller.reviewUpdateAll()
            #expect(review.target == fixture.targetKey)
            #expect(Set(review.terminals) == [firstReference])

            // Allocators do not advance the directory revision. Only the exact
            // route set catches this new attempt between review and confirmation.
            let second = try await fixture.createSourceTerminal()
            #expect(try await fixture.directory.snapshot().revision == review.directoryRevision)
            #expect(await expectIssue(.staleReview) {
                _ = try await controller.updateAll(review)
            })
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(firstReference) == .active)
            #expect(try await fixture.directory.terminalEndState(
                try await reference(second, in: fixture.directory)) == .active)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(await probe.endRequests().isEmpty)

            let fresh = try await controller.reviewUpdateAll()
            #expect(fresh.terminals.count == 2)
            #expect(Set(fresh.terminals).isSuperset(of: [firstReference]))
            try await fixture.sourceHost.terminateForQuit([first.id, second.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unreachableOwnerPreventsFullSuccess() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let former = try await fixture.createFormerTerminal()
            try await fixture.activateSource()
            let source = try await fixture.createSourceTerminal()
            let formerReference = try await reference(former, in: fixture.directory)
            let sourceReference = try await reference(source, in: fixture.directory)
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.formerKey])
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            #expect(Set(review.terminals) == [formerReference, sourceReference])

            // Preflight-unreachable refuses the whole attempt: zero ends, no
            // claim/gate and no target activation.
            let result = try await controller.updateAll(review)
            #expect(result.ended.isEmpty)
            #expect(result.retired.isEmpty)
            #expect(!result.targetActivated)
            #expect(result.unresolved.count == 2)
            #expect(result.unresolved.allSatisfy { $0.issue == .unavailable })
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(formerReference) == .active)
            #expect(try await fixture.directory.terminalEndState(sourceReference) == .active)

            // The active source stays available and the gate is not permanent.
            let replacement = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([replacement.id])
            try await fixture.formerHost.terminateForQuit([former.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unreachableAfterPreflightReportsPartialWithoutContinuing() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let first = try await fixture.createSourceTerminal()
            let second = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachableAfterEnd: [fixture.sourceKey])
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()

            // One end is affirmative; reachability loss before the next one is
            // reported truthfully rather than fabricating full success.
            let result = try await controller.updateAll(review)
            #expect(result.ended.count == 1)
            #expect(result.unresolved.count == 1)
            #expect(result.unresolved.first?.issue == .unavailable)
            #expect(!result.targetActivated)
            #expect(await probe.endRequests().count == 1)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)

            let remaining = try #require(review.attempts.first {
                $0.effectID != nil && !result.ended.contains($0.route.current)
            })
            #expect(try await fixture.directory.terminalEndState(
                remaining.route.current) == .active)
            for terminal in [first, second] {
                if try await fixture.directory.terminalEndState(
                    try await reference(terminal, in: fixture.directory)) == .active {
                    try await fixture.sourceHost.terminateForQuit([terminal.id])
                }
            }
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func partialCleanupIsReported() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let first = try await fixture.createSourceTerminal()
            let second = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(partialTermination: [fixture.sourceKey])
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            #expect(review.terminals.count == 2)

            let result = try await controller.updateAll(review)
            #expect(result.ended.count == 1)
            #expect(result.unresolved.count == 1)
            #expect(!result.targetActivated)
            #expect(result.retired.isEmpty)
            #expect(result.unresolved.first?.issue == .cleanupIncomplete)
            let remaining = try #require(review.terminals.first { !result.ended.contains($0) })
            #expect(try await fixture.directory.terminalEndState(remaining) == .active)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)

            try await fixture.sourceHost.terminateForQuit([remaining.terminalID])
            _ = first
            _ = second
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func cancelDoesNotEndAnyTerminal() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            let review = try await fixture.maintenanceReview()

            // Cancel before confirmation: no owner/service/removal effect, then
            // revoke the durable gate exactly as the UI does when a user dismisses.
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            #expect(await probe.serviceActions().isEmpty)
            #expect(await probe.removals().isEmpty)
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            _ = try await fixture.directory.revokeMaintenance(review.id)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            #expect((await probe.removals()).isEmpty)

            let replacement = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id, replacement.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func cancelAfterFirstAdmissionRevokesOnlyRemaining() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        do {
            try await fixture.activateSource()
            let first = try await fixture.createSourceTerminal()
            let second = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.endGate = gate
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()

            let update = fixture.call { try await controller.updateAll(review) }
            try await gate.waitUntilEntered()
            update.cancel()
            await gate.release()
            await #expect(throws: CancellationError.self) {
                _ = try await update.value
            }

            // Only the already admitted effect completed. Cancellation revoked
            // every remaining admission and never activated the target.
            #expect(await probe.endRequests().count == 1)
            var statuses: [HostMaintenanceEffectStatus] = []
            for attempt in review.attempts {
                guard let effectID = attempt.effectID else { continue }
                statuses.append(try await fixture.directory.maintenanceStatus(
                    HostMaintenanceEffectIdentity(
                        reviewID: review.id, effectID: effectID,
                        recordID: attempt.route.recordID,
                        terminal: attempt.route.current)))
            }
            #expect(statuses.filter { $0.admission == .admitted }.count == 1)
            #expect(statuses.filter { $0.admission == .revokedBeforeAdmission }.count == 1)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .ready)
            let ended = statuses.filter { $0.admission == .admitted }
            #expect(ended.allSatisfy { $0.pty == .ended && $0.cleanup == .confirmed })
            _ = first
            _ = second
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func exactDetachedMultiownerReview() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let former = try await fixture.createFormerTerminal()
            try await fixture.activateSource()
            let source = try await fixture.createSourceTerminal()
            // A detached view is still part of the durable terminal set.
            let attachment = try await fixture.sourceHost.attach(source.id)
            await fixture.sourceHost.detach(attachment.id)
            let formerReference = try await reference(former, in: fixture.directory)
            let sourceReference = try await reference(source, in: fixture.directory)
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)

            let review = try await controller.reviewUpdateAll()
            #expect(review.target == fixture.targetKey)
            #expect(review.terminals.count == 2)
            #expect(Set(review.terminals) == [formerReference, sourceReference])
            #expect(Set(review.terminals) == Set(try await fixture.directory.currentTerminals()))

            try await fixture.formerHost.terminateForQuit([former.id])
            try await fixture.sourceHost.terminateForQuit([source.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func reviewIncludesDetachedAllWindowsAndHistory() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let former = try await fixture.createFormerTerminal()
            try await fixture.activateSource()
            let source = try await fixture.createSourceTerminal()
            let history = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminate(history.id)
            let attachment = try await fixture.sourceHost.attach(source.id)
            await fixture.sourceHost.detach(attachment.id)
            let formerReference = try await reference(former, in: fixture.directory)
            let sourceReference = try await reference(source, in: fixture.directory)
            let historyReference = try await reference(history, in: fixture.directory)
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)

            let review = try await controller.reviewUpdateAll()
            #expect(Set(review.terminals)
                == [formerReference, sourceReference, historyReference])
            #expect(review.attempts.count == 3)
            #expect(review.attempts.filter { $0.effectID != nil }.count == 2)
            #expect(review.attempts.first {
                $0.route.current == historyReference
            }?.effectID == nil)

            let result = try await controller.updateAll(review)
            #expect(Set(result.ended) == [formerReference, sourceReference])
            #expect(!result.ended.contains(historyReference))
            #expect(result.targetActivated)
            let endedRequests = await probe.endRequests()
            #expect(Set(endedRequests.map(\.identity.terminal))
                == [formerReference, sourceReference])
            #expect(try await fixture.directory.terminalEndState(historyReference) == .ended)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func retainedRecordsAreNotAutomaticallyRestored() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let former = try await fixture.createFormerTerminal()
            try await fixture.activateSource()
            let source = try await fixture.createSourceTerminal()
            let formerReference = try await reference(former, in: fixture.directory)
            let sourceReference = try await reference(source, in: fixture.directory)
            let formerCount = try fixture.formerStore.count()
            let sourceCount = try fixture.sourceStore.count()
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            let review = try await controller.reviewUpdateAll()

            let result = try await controller.updateAll(review)
            #expect(result.ended == [formerReference, sourceReference].sorted {
                $0.terminalID.rawValue.uuidString < $1.terminalID.rawValue.uuidString
            })
            // The update aggregate does not claim a retirement: owner phase and
            // service/resource cleanup are separate facts.
            #expect(result.retired.isEmpty)
            #expect(result.targetActivated)
            #expect(result.unresolved.isEmpty)

            #expect(try await fixture.directory.snapshot().active == fixture.targetKey)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .active)
            #expect(try fixture.formerStore.count() == formerCount)
            #expect(try fixture.sourceStore.count() == sourceCount)
            #expect(try fixture.targetStore.count() == 0)
            #expect(await fixture.targetHost.sessions().isEmpty)
            let managed = await probe.managedCalls()
            #expect(managed.contains {
                $0.0 == fixture.targetKey
                    && $0.1 == fixture.targetVerified.published.bundleURL
            })
            #expect((await probe.removals()).isEmpty)

            // Drive the real guarded retirement boundary after the update. The
            // exact owner receipts and the fake-positive deletion proof are the
            // only reason these inactive runtimes become fully retired; retained
            // catalogue history is untouched.
            let retirements = await controller.retireEligibleRuntimes()
            #expect(retirements.contains(.retired(fixture.formerKey)))
            #expect(retirements.contains(.retired(fixture.sourceKey)))
            #expect(!retirements.contains(.retired(fixture.targetKey)))
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.formerKey }?.phase == .retired)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceKey }?.phase == .retired)
            #expect(try fixture.formerStore.count() == formerCount)
            #expect(try fixture.sourceStore.count() == sourceCount)
            #expect(!FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            #expect(!FileManager.default.fileExists(
                atPath: fixture.sourceVerified.published.bundleURL.path))
            #expect(FileManager.default.fileExists(
                atPath: fixture.targetVerified.published.bundleURL.path))

            // The selected target is usable, but no retained record is replayed.
            let fresh = try await fixture.createTargetTerminal()
            #expect(fresh.process.isLive)
            try await fixture.targetHost.terminateForQuit([fresh.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func maintenanceCrashBeforeEffectsCancelsWithoutDestruction() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())

            let second = fixture.controller(probe: probe)
            let recovered = try await second.recoverInterruptedUpdate()
            #expect(recovered?.reviewID == review.id)
            #expect(recovered?.ended.isEmpty == true)
            #expect(recovered?.targetActivated == false)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            let replacement = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([terminal.id, replacement.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func maintenanceCrashAfterEffectsReportsPartialWithoutContinuing() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let former = try await fixture.createFormerTerminal()
            try await fixture.activateSource()
            let source = try await fixture.createSourceTerminal()
            let formerReference = try await reference(former, in: fixture.directory)
            let sourceReference = try await reference(source, in: fixture.directory)
            let probe = MaintenanceProbe()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: source.id,
                                              driverID: driverID)
            let status = try await fixture.sourceHost.endForMaintenance(request)
            #expect(status.pty == .ended && status.cleanup == .confirmed)

            let second = fixture.controller(probe: probe)
            let recovered = try #require(try await second.recoverInterruptedUpdate())
            #expect(recovered.reviewID == review.id)
            #expect(recovered.ended == [sourceReference])
            #expect(!recovered.targetActivated)
            #expect(recovered.retired.isEmpty)
            #expect(recovered.unresolved.contains {
                $0.terminal == formerReference && $0.issue == .cleanupIncomplete
            })
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .ready)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.sourceKey }?.phase == .active)
            #expect(try await fixture.directory.terminalEndState(formerReference) == .active)
            #expect((await probe.removals()).isEmpty)
            #expect((await probe.serviceActions()).isEmpty)

            // Recovery releases allocation without continuing destruction.
            let replacement = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminateForQuit([replacement.id])
            try await fixture.formerHost.terminateForQuit([former.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func independentControllersObserveDurableMaintenance() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            let first = fixture.controller(probe: probe)
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())

            // A second controller has no shared actor cache. It reads the durable
            // gate before target preparation and cannot mint a second review or
            // start the target while that intent is active.
            let second = fixture.controller(probe: probe)
            let managedBeforeSecondReview = await probe.managedCalls().count
            #expect(await expectIssue(.unavailable) {
                _ = try await second.reviewUpdateAll()
            })
            #expect(await probe.managedCalls().count == managedBeforeSecondReview)
            let recovered = try await second.recoverInterruptedUpdate()
            #expect(recovered?.reviewID == review.id)
            #expect(recovered?.ended.isEmpty == true)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)

            // The old driver is now an observer: no new submission, no activation.
            let observed = try await first.updateAll(review)
            #expect(observed.ended.isEmpty)
            #expect(!observed.targetActivated)
            #expect(observed.unresolved.count == 1)
            #expect(observed.unresolved.first?.issue == .cleanupIncomplete)
            #expect(await probe.endRequests().isEmpty)
            try await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func duplicateAfterRecoveryOnlyObserves() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.unreachable = [fixture.formerKey, fixture.sourceKey, fixture.targetKey]
            let controller = fixture.controller(script, probe: probe)
            let review = try await fixture.maintenanceReview()
            _ = try await fixture.directory.claimMaintenance(review, driverID: UUID())
            _ = try await fixture.directory.revokeMaintenance(review.id)

            // Later allocation and selection changes cannot invalidate retained
            // same-review facts or cause a second target preparation.
            let replacement = try await fixture.createSourceTerminal()
            let changer = try fixture.store()
            let revision = try await changer.snapshot().revision
            try await changer.activate(fixture.formerKey, order: nil,
                                       expectedRevision: revision, explicit: true)

            let observed = try await controller.updateAll(review)
            #expect(observed.reviewID == review.id)
            #expect(observed.ended.isEmpty)
            #expect(!observed.targetActivated)
            #expect(observed.unresolved.count == 1)
            #expect(observed.unresolved.first?.issue == .cleanupIncomplete)
            #expect(await probe.managedCalls().isEmpty)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.formerKey)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            try await fixture.sourceHost.terminateForQuit([terminal.id, replacement.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func completedReviewDuplicateReturnsRetainedFacts() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            let review = try await controller.reviewUpdateAll()
            let completed = try await controller.updateAll(review)
            #expect(completed.targetActivated)
            let managedAfterCompletion = await probe.managedCalls().count
            let endsAfterCompletion = await probe.endRequests().count

            // Later selection, allocation and owner unavailability are not a
            // reason to replace the retained completed aggregate.
            let targetTerminal = try await fixture.createTargetTerminal()
            let changer = try fixture.store()
            let revision = try await changer.snapshot().revision
            try await changer.activate(fixture.formerKey, order: nil,
                                       expectedRevision: revision, explicit: true)
            var script = MaintenanceScript()
            script.unreachable = [fixture.formerKey, fixture.sourceKey, fixture.targetKey]
            let duplicate = fixture.controller(script, probe: probe)
            let retained = try await duplicate.updateAll(review)
            #expect(retained == completed)
            #expect(await probe.managedCalls().count == managedAfterCompletion)
            #expect(await probe.endRequests().count == endsAfterCompletion)
            #expect(try await fixture.directory.snapshot().active == fixture.formerKey)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            try await fixture.targetHost.terminateForQuit([targetTerminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func forgedDuplicateReviewWithSameIDIsRejected() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            let review = try await controller.reviewUpdateAll()
            _ = try await controller.updateAll(review)
            let managedAfterCompletion = await probe.managedCalls().count
            let endsAfterCompletion = await probe.endRequests().count

            let forged = HostUpdateReview(
                id: review.id, directoryRevision: review.directoryRevision,
                attempts: review.attempts, target: review.target,
                authority: HostMaintenanceAuthority(
                    active: fixture.formerKey,
                    selectionChannel: review.authority.selectionChannel,
                    selectionOrder: review.authority.selectionOrder,
                    targetHost: review.authority.targetHost,
                    publication: review.authority.publication))
            #expect(await expectIssue(.wrongOwner) {
                _ = try await controller.updateAll(forged)
            })
            #expect(await probe.managedCalls().count == managedAfterCompletion)
            #expect(await probe.endRequests().count == endsAfterCompletion)
            #expect(try await fixture.directory.snapshot().active == fixture.targetKey)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            _ = terminal
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    // MARK: - Task 4 fix round 1 regressions

    @Test func cancellationAfterGatedSubmissionPreflightPreventsLateEnd() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        let cancellation = MaintenanceCallerCancellation()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.gatedPeerInfo = [fixture.sourceKey]
            script.peerInfoGate = gate
            script.gatePeerInfoOnlyAfterClaim = true
            script.cancelAfterPeerGate = cancellation
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let update = fixture.call(cancellation: cancellation) {
                try await controller.updateAll(review)
            }

            try await gate.waitUntilEntered()
            await gate.release()
            await #expect(throws: CancellationError.self) {
                _ = try await update.value
            }
            #expect(cancellation.hasFired)

            // Cancellation landed after the gated preflight await resumed. The
            // controller must not transmit the previously unadmitted end.
            #expect(await probe.endRequests().isEmpty)
            let identity = try fixture.request(review, terminalID: terminal.id,
                                               driverID: UUID()).identity
            #expect(try await fixture.directory.maintenanceStatus(identity).admission
                == .revokedBeforeAdmission)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            let recorded = try #require(try await fixture.directory.lastUpdateResult())
            #expect(!recorded.targetActivated)
            #expect(recorded.ended.isEmpty)
            #expect(recorded.unresolved.first?.issue == .cleanupIncomplete)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await gate.release()
        await fixture.shutdown()
    }

    @Test func cancellationAfterGatedFinalPreflightPreventsActivation() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        let cancellation = MaintenanceCallerCancellation()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.gatedPeerInfo = [fixture.targetKey]
            script.peerInfoGate = gate
            script.gatePeerInfoAfterEffects = true
            script.cancelAfterPeerGate = cancellation
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let update = fixture.call(cancellation: cancellation) {
                try await controller.updateAll(review)
            }

            try await gate.waitUntilEntered()
            await gate.release()
            await #expect(throws: CancellationError.self) {
                _ = try await update.value
            }
            #expect(cancellation.hasFired)

            // The effect was genuinely admitted and ended before cancellation,
            // but the activation that followed the final preflight must not
            // become authority.
            #expect(await probe.endRequests().count == 1)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().runtimes
                .first { $0.key == fixture.targetKey }?.phase == .ready)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .ended)
            let recorded = try #require(try await fixture.directory.lastUpdateResult())
            #expect(!recorded.targetActivated)
            #expect(recorded.ended == [terminalReference])
            #expect(recorded.unresolved.isEmpty)
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await gate.release()
        await fixture.shutdown()
    }

    @Test func recoveryAfterActivationCommitReturnsCanonicalAggregate() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            let review = try await fixture.maintenanceReview()
            let driverID = UUID()
            _ = try await fixture.directory.claimMaintenance(review, driverID: driverID)
            let request = try fixture.request(review, terminalID: terminal.id,
                                              driverID: driverID)
            let status = try await fixture.sourceHost.endForMaintenance(request)
            #expect(status.pty == .ended && status.cleanup == .confirmed)
            try await fixture.directory.activateMaintenanceTarget(review.id,
                                                                  driverID: driverID)
            #expect(try await fixture.directory.snapshot().active == fixture.targetKey)
            #expect(try await fixture.directory.lastUpdateResult() == nil)
            #expect(try await fixture.directory.maintenance()?.result == nil)

            // A same-review observer sees the durable activation without any
            // preparation, submission or authority mutation.
            let observer = fixture.controller(probe: probe)
            let observed = try await observer.updateAll(review)
            #expect(observed.reviewID == review.id)
            #expect(observed.targetActivated)
            #expect(observed.ended == [terminalReference])
            #expect(observed.unresolved.isEmpty)
            #expect(await probe.managedCalls().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == review.id)

            let recovered = try #require(try await observer.recoverInterruptedUpdate())
            #expect(recovered.reviewID == review.id)
            #expect(recovered.targetActivated)
            #expect(recovered.ended == [terminalReference])
            #expect(recovered.unresolved.isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            let recorded = try #require(try await fixture.directory.lastUpdateResult())
            #expect(recorded.targetActivated)
            #expect(recorded.ended == [terminalReference])
            #expect(recorded.unresolved.isEmpty)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func emptyReviewPreflightFailureReportsTargetIssue() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.unsupportedMaintenance = [fixture.targetKey]
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            #expect(review.attempts.isEmpty)

            let result = try await controller.updateAll(review)
            #expect(result.ended.isEmpty)
            #expect(!result.targetActivated)
            #expect(result.unresolved.count == 1)
            let issue = try #require(result.unresolved.first)
            #expect(issue.terminal == nil)
            #expect(issue.build == fixture.targetKey)
            #expect(issue.issue == .unsupported)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func authenticatedHistoryOnlyReviewFailureReportsTargetIssue() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let history = try await fixture.createSourceTerminal()
            try await fixture.sourceHost.terminate(history.id)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.unsupportedMaintenance = [fixture.targetKey]
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            #expect(review.attempts.count == 1)
            #expect(review.attempts.first?.effectID == nil)

            let result = try await controller.updateAll(review)
            #expect(result.ended.isEmpty)
            #expect(!result.targetActivated)
            #expect(result.unresolved.count == 1)
            let issue = try #require(result.unresolved.first)
            #expect(issue.terminal == nil)
            #expect(issue.build == fixture.targetKey)
            #expect(issue.issue == .unsupported)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func peerGateWaitsAreBoundedCancellationAwareAndClean() async throws {
        let gate = MaintenancePeerGate()
        await #expect(throws: MaintenancePeerGateError.timedOut) {
            try await gate.waitUntilEntered(timeout: .milliseconds(50))
        }

        let waiter = Task { try await gate.arriveAndWait(timeout: .seconds(10)) }
        try await gate.waitUntilEntered(timeout: .seconds(1))
        #expect(await gate.entryCount() == 1)
        waiter.cancel()
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
        await gate.release()
        #expect(await gate.isReleased())
        try await gate.arriveAndWait(timeout: .milliseconds(100))

        let stalled = MaintenancePeerGate()
        await #expect(throws: MaintenancePeerGateError.timedOut) {
            try await stalled.arriveAndWait(timeout: .milliseconds(50))
        }
        await stalled.release()
        try await stalled.arriveAndWait(timeout: .milliseconds(50))

        let releasedBeforeEntry = MaintenancePeerGate(expected: 2)
        await releasedBeforeEntry.release()
        await #expect(throws: MaintenancePeerGateError.releasedBeforeExpectedEntry) {
            try await releasedBeforeEntry.waitUntilEntered(timeout: .seconds(1))
        }
    }

    // MARK: - Task 4 pre-change controller regressions (captured by Task 1)


    @Test func recoveryWhilePeerInfoAwaitsPreventsLateEnd() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.gatedPeerInfo = [fixture.sourceKey]
            script.peerInfoGate = gate
            script.gatePeerInfoOnlyAfterClaim = true
            let first = fixture.controller(script, probe: probe)
            let review = try await first.reviewUpdateAll()
            let update = fixture.call { try await first.updateAll(review) }

            try await gate.waitUntilEntered()
            let second = fixture.controller(probe: probe)
            let recovered = try await second.recoverInterruptedUpdate()
            #expect(recovered?.reviewID == review.id)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            await gate.release()
            _ = try? await update.value

            // Recovery must win. The paused controller must not issue a late
            // owner end after its durable authority was released.
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func concurrentUpdateAllHasOneDriver() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate(expected: 2)
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.gatedPeerInfo = [fixture.sourceKey]
            script.peerInfoGate = gate
            let first = fixture.controller(script, probe: probe)
            let second = fixture.controller(script, probe: probe)
            let review = try await first.reviewUpdateAll()
            let a = fixture.call { try await first.updateAll(review) }
            let b = fixture.call { try await second.updateAll(review) }
            try await gate.waitUntilEntered()
            await gate.release()
            _ = try? await a.value
            _ = try? await b.value

            // One review grants one driver. Duplicate work must observe, not
            // issue a second owner end call.
            #expect(await probe.endRequests().count == 1)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func selectionChangeDoesNotRefreshCAS() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.gatedPeerInfo = [fixture.sourceKey]
            script.peerInfoGate = gate
            script.gatePeerInfoOnlyAfterClaim = true
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let update = fixture.call { try await controller.updateAll(review) }

            try await gate.waitUntilEntered()
            let changer = try fixture.store()
            let beforeAway = try await changer.snapshot().revision
            try await changer.activate(fixture.formerKey, order: nil,
                                       expectedRevision: beforeAway, explicit: true)
            let afterAway = try await changer.snapshot().revision
            try await changer.activate(fixture.sourceKey, order: nil,
                                       expectedRevision: afterAway, explicit: true)
            await gate.release()

            // A fresh snapshot revision must never launder this stale review,
            // even though the final active build matches the original state.
            switch await updateOutcome({ try await update.value }) {
            case .success(let result):
                #expect(!result.targetActivated)
            case .failure(let issue):
                #expect(issue == .staleReview)
            }
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(
                try await reference(terminal, in: fixture.directory)) == .active)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func selectionAwayAndBackInvalidatesAdmission() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.gatedPeerInfo = [fixture.sourceKey]
            script.peerInfoGate = gate
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let update = fixture.call { try await controller.updateAll(review) }

            try await gate.waitUntilEntered()
            let changer = try fixture.store()
            let beforeAway = try await changer.snapshot().revision
            try await changer.activate(fixture.formerKey, order: nil,
                                       expectedRevision: beforeAway, explicit: true)
            let afterAway = try await changer.snapshot().revision
            try await changer.activate(fixture.sourceKey, order: nil,
                                       expectedRevision: afterAway, explicit: true)
            await gate.release()
            _ = try? await update.value

            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func targetApprovalFailurePrecedesAnyEnd() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.unsupportedLifecycle = [fixture.targetKey]
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let result = try? await controller.updateAll(review)

            // Readiness/capability preflight is required before the first end,
            // not after activating the target.
            #expect(await probe.endRequests().isEmpty)
            #expect(result?.targetActivated == false)
            #expect(result?.unresolved.contains { $0.issue == .unsupported } == true)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .active)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func mixedCapabilitiesFailBeforeFirstEnd() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            let former = try await fixture.createFormerTerminal()
            try await fixture.activateSource()
            let source = try await fixture.createSourceTerminal()
            let formerReference = try await reference(former, in: fixture.directory)
            let sourceReference = try await reference(source, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.unsupportedLifecycle = [fixture.formerKey]
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let result = try await controller.updateAll(review)

            #expect(await probe.endRequests().isEmpty)
            #expect(!result.targetActivated)
            #expect(result.ended.isEmpty)
            #expect(result.unresolved.count == 2)
            #expect(result.unresolved.contains {
                $0.terminal == formerReference && $0.issue == .unsupported
            })
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.terminalEndState(formerReference) == .active)
            #expect(try await fixture.directory.terminalEndState(sourceReference) == .active)
            try await fixture.formerHost.terminateForQuit([former.id])
            try await fixture.sourceHost.terminateForQuit([source.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func targetGenerationChangesDuringAwaitRejectsReview() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.gatedPeerInfo = [fixture.sourceKey]
            script.peerInfoGate = gate
            script.gatePeerInfoOnlyAfterClaim = true
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let update = fixture.call { try await controller.updateAll(review) }

            try await gate.waitUntilEntered()
            try await fixture.directory.publishExecutingGeneration(
                HostReference(hostID: fixture.targetRuntime.hostID, generation: UUID()),
                build: fixture.targetKey)
            await gate.release()
            let result = try? await update.value

            #expect(result?.targetActivated == false)
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func publicationChangesBeforeNextEndRejectsReview() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        let gate = MaintenancePeerGate()
        do {
            try await fixture.activateSource()
            let first = try await fixture.createSourceTerminal()
            let second = try await fixture.createSourceTerminal()
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.endGate = gate
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let update = fixture.call { try await controller.updateAll(review) }

            try await gate.waitUntilEntered()
            await probe.replacePublication(
                fixture.targetKey, with: try fixture.alteredPublication(fixture.targetKey))
            await gate.release()
            let result = try await update.value

            #expect(result.ended.count == 1)
            #expect(result.unresolved.count == 1)
            #expect(result.unresolved.first?.issue == .staleReview)
            #expect(!result.targetActivated)
            #expect(await probe.endRequests().count == 1)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            let remaining = try #require(review.terminals.first { !result.ended.contains($0) })
            #expect(try await fixture.directory.terminalEndState(remaining) == .active)
            _ = first
            _ = second
        } catch {
            await gate.release()
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func endedPTYWithCleanupFailurePreventsActivation() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let recordID = try #require(terminal.recordID)
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let probe = MaintenanceProbe()
            var script = MaintenanceScript()
            script.endPTYWithoutCleanup = true
            let controller = fixture.controller(script, probe: probe)
            let review = try await controller.reviewUpdateAll()
            let result = try? await controller.updateAll(review)

            // An ended operation proves only the PTY fact. Missing owned-cleanup
            // evidence is a partial effect and cannot activate the target.
            #expect(result?.targetActivated == false)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.terminalEndState(terminalReference) == .ended)
            #expect(try fixture.sourceStore.attemptCleanup(
                recordID: recordID, terminalID: terminal.id,
                host: terminalReference.host) != .confirmed)
            try? await fixture.sourceHost.terminateForQuit([terminal.id])
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func unknownOperationCannotBecomeHistorical() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let terminal = try await fixture.createSourceTerminal()
            let terminalReference = try await reference(terminal, in: fixture.directory)
            let operationID = try #require(
                try fixture.sourceStore.operationID(terminalID: terminal.id))
            try fixture.executeDirectorySQL("""
                UPDATE operations SET state = 'unknown', ownership = 1
                WHERE id = '\(operationID.uuidString)';
                """)
            let probe = MaintenanceProbe()
            let controller = fixture.controller(probe: probe)
            let review = try await controller.reviewUpdateAll()
            #expect(review.attempts.compactMap(\.effectID).count == 1)

            await #expect(throws: HostLifecycleIssue.targetOutcomeUnknown) {
                _ = try await controller.updateAll(review)
            }
            #expect(await probe.endRequests().isEmpty)
            #expect(try await fixture.directory.snapshot().maintenanceID == nil)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
            #expect(try await fixture.directory.terminalEndState(
                terminalReference) == .unresolved)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test func effectIdentitiesArePreassignedAndUnique() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            let first = try await fixture.createSourceTerminal()
            let second = try await fixture.createSourceTerminal()
            let controller = fixture.controller(probe: MaintenanceProbe())
            let review = try await controller.reviewUpdateAll()
            let effectIDs = review.attempts.compactMap(\.effectID)
            #expect(effectIDs.count == 2)
            #expect(Set(effectIDs).count == 2)
            #expect(effectIdentities(review).count == 2)
            _ = first
            _ = second
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }

    @Test @MainActor func reconnectReceiptWithoutServiceCleanupStaysDeferred() async throws {
        let fixture = try await HostMaintenanceFixture.make()
        do {
            try await fixture.activateSource()
            _ = try await fixture.formerHost.prepareRetirement(
                expected: HostReference(hostID: fixture.formerRuntime.hostID,
                                        generation: fixture.formerGeneration))
            let probe = MaintenanceProbe()
            let script = MaintenanceScript(unreachable: [fixture.targetKey],
                                           serviceStatus: .enabled,
                                           unregisterResult: .enabled)
            let controller = fixture.controller(script, probe: probe)

            try await BackgroundHostService.ensureRunning(using: controller)
            let first = try #require(await controller.lastReconciliation())
            #expect(first.retirements.contains(
                .deferred(fixture.formerKey, .cleanupIncomplete)))
            #expect(await probe.removeCount(for: fixture.formerKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.formerKey }.isEmpty)
            let actions = await probe.serviceActions(for: fixture.formerKey)
            #expect(actions.contains { $0.0 == .status })
            #expect(actions.contains { $0.0 == .unregister })

            // A later connection retries only the deferred guard/service work;
            // it still must not remove files or start the historical owner.
            try await BackgroundHostService.ensureRunning(using: controller)
            let second = try #require(await controller.lastReconciliation())
            #expect(second.retirements.contains(
                .deferred(fixture.formerKey, .cleanupIncomplete)))
            #expect(await probe.removeCount(for: fixture.formerKey) == 0)
            #expect(FileManager.default.fileExists(
                atPath: fixture.formerVerified.published.bundleURL.path))
            #expect((await probe.managedCalls())
                .filter { $0.0 == fixture.formerKey }.isEmpty)
            #expect(try await fixture.directory.snapshot().active == fixture.sourceKey)
        } catch {
            await fixture.shutdown()
            throw error
        }
        await fixture.shutdown()
    }
}
#endif
