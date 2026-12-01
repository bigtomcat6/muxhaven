#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostMaintenanceDirectoryTests {
    @Test func conversationMaintenanceRequiresAdmittedExactStopInsteadOfPTYEvidence() async throws {
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (store, runtime) = try await f.activeStore()
        let (route, allocation) = try await f.startedRoute(store: store, runtime: runtime, surface: .conversation)
        let target = f.runtime(key: try f.key())
        try await store.register(target)
        let targetHost = HostReference(hostID: target.hostID, generation: UUID())
        try await store.publishExecutingGeneration(targetHost, build: target.key)
        let review = try await store.reviewMaintenance(target: target.key, targetHost: targetHost,
            publication: publication(target))
        let driver = UUID(), invocation = UUID()
        _ = try await store.claimMaintenance(review, driverID: driver)
        let request = try MaintenanceSelectionFixture.endRequest(review, driverID: driver)
        _ = try await store.admitMaintenance(request, executor: route.current.host, invocationID: invocation)
        await #expect(throws: (any Error).self) {
            _ = try await store.recordMaintenanceEvidence(request.identity, invocationID: invocation,
                evidence: HostMaintenanceEvidence(pty: .ended, cleanup: .confirmed, issues: []))
        }
        let ticket = OpenCodeServiceTicket(hostGeneration: route.current.host.generation,
            serviceGeneration: UUID(), leaseID: UUID(),
            launch: OpenCodeServiceLaunch(terminalID: route.current.terminalID, bridgeID: UUID()))
        let identity = HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id,
            operationID: request.identity.effectID, terminal: route.current, ticket: ticket, purpose: .maintenance)
        let stop = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: true,
            ownedWorkQuiesced: true, callbacksFenced: true)
        let evidence = try HostMaintenanceConversationEvidence(stop: stop, cleanup: .confirmed, issues: [])
        await #expect(throws: (any Error).self) {
            _ = try await store.recordMaintenanceOwnedEvidence(request.identity, invocationID: UUID(), evidence: .conversation(evidence))
        }
        await #expect(throws: (any Error).self) {
            _ = try await store.recordMaintenanceOwnedEvidence(request.identity, invocationID: invocation, evidence: .conversation(evidence))
        }
        try await store.recordConversationStop(stop, cleanupConfirmed: false)
        await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            _ = try await store.recordMaintenanceOwnedEvidence(request.identity, invocationID: invocation,
                evidence: .conversation(evidence))
        }
        let incomplete = try await store.recordMaintenanceOwnedEvidence(request.identity, invocationID: invocation,
            evidence: .conversation(HostMaintenanceConversationEvidence(stop: stop, cleanup: .unconfirmed, issues: [])))
        #expect(!incomplete.hasConfirmedOwnedExecution)
        #expect(try await store.capacityCount() == 1)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await store.activateMaintenanceTarget(review.id, driverID: driver)
        }
        try await store.recordConversationStop(stop, cleanupConfirmed: true)
        let wrongGeneration = HostReference(hostID: route.current.host.hostID, generation: UUID())
        let wrongTicket = OpenCodeServiceTicket(hostGeneration: ticket.hostGeneration,
            serviceGeneration: UUID(), leaseID: ticket.leaseID, launch: ticket.launch)
        let wrongLease = OpenCodeServiceTicket(hostGeneration: ticket.hostGeneration,
            serviceGeneration: ticket.serviceGeneration, leaseID: UUID(), launch: ticket.launch)
        let wrongLaunch = OpenCodeServiceTicket(hostGeneration: ticket.hostGeneration,
            serviceGeneration: ticket.serviceGeneration, leaseID: ticket.leaseID,
            launch: OpenCodeServiceLaunch(terminalID: route.current.terminalID, bridgeID: UUID()))
        let variants = [
            HostConversationStopIdentity(recordID: route.recordID, allocationID: UUID(), operationID: identity.operationID,
                terminal: route.current, ticket: ticket, purpose: .maintenance),
            HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id, operationID: identity.operationID,
                terminal: .init(host: wrongGeneration, terminalID: route.current.terminalID),
                ticket: OpenCodeServiceTicket(hostGeneration: wrongGeneration.generation,
                    serviceGeneration: ticket.serviceGeneration, leaseID: ticket.leaseID, launch: ticket.launch), purpose: .maintenance),
            HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id, operationID: identity.operationID,
                terminal: route.current, ticket: wrongTicket, purpose: .maintenance),
            HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id, operationID: identity.operationID,
                terminal: route.current, ticket: wrongLease, purpose: .maintenance),
            HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id, operationID: identity.operationID,
                terminal: route.current, ticket: wrongLaunch, purpose: .maintenance),
            HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id, operationID: identity.operationID,
                terminal: route.current, ticket: ticket, purpose: .userEnd)
        ]
        for variant in variants {
            await #expect(throws: (any Error).self) {
                let forged = try HostConversationStopReceipt(identity: variant, actionAdmissionClosed: true,
                    ownedWorkQuiesced: true, callbacksFenced: true)
                _ = try await store.recordMaintenanceOwnedEvidence(request.identity, invocationID: invocation,
                    evidence: .conversation(HostMaintenanceConversationEvidence(stop: forged, cleanup: .confirmed, issues: [])))
            }
            #expect(try await store.maintenanceStatus(request.identity).evidenceRevision == incomplete.evidenceRevision)
        }
        let status = try await store.recordMaintenanceOwnedEvidence(request.identity, invocationID: invocation,
            evidence: .conversation(evidence))
        #expect(status.pty == .unconfirmed)
        #expect(status.conversation?.stop == stop)
        #expect(status.hasConfirmedOwnedExecution)
        #expect(try await store.maintenanceStatus(request.identity) == status)
        #expect(try await store.capacityCount() == 0)
        #expect(try f.scalarSQL("SELECT count(*) FROM ordinary_end_facts") == 0)
        try await store.activateMaintenanceTarget(review.id, driverID: driver)
        #expect(try await store.snapshot().active == target.key)
    }

    @Test func conversationEndBindsGenerationAllocationTicketPurposeAndNeverPTYFacts() async throws {
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (store, runtime) = try await f.activeStore()
        let (route, allocation) = try await f.startedRoute(store: store, runtime: runtime, surface: .conversation)
        let ticket = OpenCodeServiceTicket(hostGeneration: route.current.host.generation,
            serviceGeneration: UUID(), leaseID: UUID(),
            launch: OpenCodeServiceLaunch(terminalID: route.current.terminalID, bridgeID: UUID()))
        let identity = HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id,
            operationID: allocation.id, terminal: route.current, ticket: ticket, purpose: .userEnd)
        let receipt = try HostConversationStopReceipt(identity: identity, actionAdmissionClosed: true,
                                                       ownedWorkQuiesced: true, callbacksFenced: true)
        await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            try await store.recordConversationStop(receipt, cleanupConfirmed: true)
        }
        try await store.recordAttemptEndIntent(recordID: route.recordID, terminalID: route.current.terminalID, host: route.current.host)
        try await store.recordConversationStop(receipt, cleanupConfirmed: false)
        #expect(try await store.capacityCount() == 1)
        let wrongAllocation = HostConversationStopIdentity(recordID: route.recordID, allocationID: UUID(),
            operationID: allocation.id, terminal: route.current, ticket: ticket, purpose: .userEnd)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.recordConversationStop(HostConversationStopReceipt(identity: wrongAllocation,
                actionAdmissionClosed: true, ownedWorkQuiesced: true, callbacksFenced: true), cleanupConfirmed: true)
        }
        let wrongTicket = OpenCodeServiceTicket(hostGeneration: ticket.hostGeneration,
            serviceGeneration: ticket.serviceGeneration, leaseID: UUID(), launch: ticket.launch)
        let changed = HostConversationStopIdentity(recordID: route.recordID, allocationID: allocation.id,
            operationID: allocation.id, terminal: route.current, ticket: wrongTicket, purpose: .userEnd)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.recordConversationStop(HostConversationStopReceipt(identity: changed,
                actionAdmissionClosed: true, ownedWorkQuiesced: true, callbacksFenced: true), cleanupConfirmed: true)
        }
        try await store.recordConversationStop(receipt, cleanupConfirmed: true)
        try await store.recordConversationStop(receipt, cleanupConfirmed: true)
        #expect(try await store.capacityCount() == 0)
        #expect(try f.scalarSQL("SELECT count(*) FROM ordinary_end_facts") == 0)
        #expect(try f.scalarSQL("SELECT count(*) FROM conversation_stops") == 1)
    }
    @Test func selectionAwayAndBackInvalidatesAdmission() async throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let sourceKey = try fixture.key()
        let sourceRuntime = fixture.runtime(key: sourceKey)
        let otherKey = try fixture.key()
        try await store.register(sourceRuntime)
        try await store.register(fixture.runtime(key: otherKey))
        try await store.activate(sourceKey, order: fixture.order(), expectedRevision: 0,
                                 explicit: true)
        let started = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let targetHost = HostReference(hostID: targetRuntime.hostID, generation: UUID())
        // The preparation fence requires the owner's published generation. Use
        // the real owning API instead of a fixture-only approval.
        try await store.publishExecutingGeneration(targetHost, build: targetKey)
        let review = try await store.reviewMaintenance(
            target: targetKey, targetHost: targetHost,
            publication: try publication(targetRuntime))
        let driverID = UUID()
        let claim = try await store.claimMaintenance(review, driverID: driverID)
        guard case .driver = claim else {
            Issue.record("The first claim must receive the driver")
            return
        }
        let request = try MaintenanceSelectionFixture.endRequest(review,
                                                                 driverID: driverID)
        let afterBegin = try await store.snapshot()

        // An unrelated selection moves away and back. The final active build
        // matches again, but the reviewed selection lineage is stale.
        try await store.activate(otherKey, order: nil,
                                 expectedRevision: afterBegin.revision, explicit: true)
        let afterAway = try await store.snapshot()
        try await store.activate(sourceKey, order: nil,
                                 expectedRevision: afterAway.revision, explicit: true)
        #expect(try await store.snapshot().active == sourceKey)

        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.admitMaintenance(
                request, executor: started.route.current.host,
                invocationID: UUID())
        }
    }

    @Test func adoptedHistoryWithoutOperationRemainsReviewable() async throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        try await store.activate(targetKey, order: fixture.order(), expectedRevision: 0,
                                 explicit: true)

        let adoptionID = UUID()
        let sourceHostID = UUID()
        let prepared = try await store.beginLegacyAdoption(
            id: adoptionID, target: targetRuntime, sourceHostID: sourceHostID,
            sourceRecordCount: 1)
        _ = try await store.recordLegacyArchive(
            id: adoptionID, relativePath: nil, sha256: nil, size: nil,
            sourceHostID: prepared.sourceHostID, recordCount: 1)
        _ = try await store.recordLegacySentinelPublished(id: adoptionID)
        let route = HostRecordRoute(
            recordID: SessionRecordID(),
            current: fixture.reference(hostID: targetRuntime.hostID,
                                       terminalID: TerminalSessionID()),
            revision: 1)
        try await store.bindLegacyRecordRoutes(id: adoptionID, target: targetRuntime,
                                               routes: [route])
        _ = try await store.recordLegacyImported(id: adoptionID)
        _ = try await store.commitLegacyAdoption(id: adoptionID, expectedRoutes: [route])
        #expect(try await store.snapshot().maintenanceID == nil)

        let operationsBefore = try fixture.scalarSQL("SELECT count(*) FROM operations")
        let countedBefore = try fixture.scalarSQL(
            "SELECT count(*) FROM operations WHERE counted = 1")
        let nextTargetKey = try fixture.key()
        let nextTarget = fixture.runtime(key: nextTargetKey)
        try await store.register(nextTarget)
        let targetHost = HostReference(hostID: nextTarget.hostID, generation: UUID())
        try await store.publishExecutingGeneration(targetHost, build: nextTargetKey)
        let review = try await store.reviewMaintenance(
            target: nextTargetKey, targetHost: targetHost,
            publication: try publication(nextTarget))

        // An authenticated imported history route has no live operation. It is
        // a valid reviewed binding and must not acquire invented end/cleanup or
        // capacity rows merely to pass preflight.
        #expect(review.attempts.count == 1)
        #expect(review.attempts.first?.effectID == nil)
        #expect(review.terminals == [route.current])
        let driverID = UUID()
        let claim = try await store.claimMaintenance(review, driverID: driverID)
        guard case .driver = claim else {
            Issue.record("The first claim must receive the driver")
            return
        }
        #expect(try fixture.scalarSQL("SELECT count(*) FROM operations") == operationsBefore)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM operations WHERE counted = 1") == countedBefore)
        #expect(try await store.maintenance()?.statuses.isEmpty == true)
    }

    @Test func lateAggregateAfterAuthorizedActivationRemainsMonotonic() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        let decision = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        guard case .execute = decision else {
            Issue.record("An exact owner admission must execute once")
            return
        }
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .confirmed, issues: []))
        try await fixture.store.activateMaintenanceTarget(fixture.review.id,
                                                          driverID: driverID)
        #expect(try await fixture.store.snapshot().active == fixture.targetRuntime.key)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        let terminal = fixture.route.current
        let partial = HostUpdateResult(
            reviewID: fixture.review.id, target: fixture.targetRuntime.key,
            ended: [], retired: [], targetActivated: false, unresolved: [])
        try await fixture.store.recordUpdateResult(partial)
        let complete = HostUpdateResult(
            reviewID: fixture.review.id, target: fixture.targetRuntime.key,
            ended: [terminal], retired: [], targetActivated: true,
            unresolved: [])
        try await fixture.store.recordUpdateResult(complete)
        let merged = try #require(try await fixture.store.lastUpdateResult())
        #expect(merged.ended == [terminal])
        #expect(merged.targetActivated)
        #expect(merged.retired.isEmpty)
        #expect(merged.unresolved.isEmpty)

        // Reordered weaker aggregates cannot erase confirmed end or activation.
        try await fixture.store.recordUpdateResult(partial)
        let stable = try #require(try await fixture.store.lastUpdateResult())
        #expect(stable.ended == [terminal])
        #expect(stable.targetActivated)
        #expect(stable.unresolved.isEmpty)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
    }

    @Test func readOnlySameReviewProjectionBindsFullIdentityAndActivation() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .confirmed, issues: []))
        try await fixture.store.activateMaintenanceTarget(fixture.review.id,
                                                          driverID: driverID)
        #expect(try await fixture.store.lastUpdateResult() == nil)

        let canonical = try #require(
            try await fixture.store.maintenanceResult(for: fixture.review))
        #expect(canonical.targetActivated)
        #expect(canonical.ended == [fixture.route.current])
        #expect(canonical.unresolved.isEmpty)
        // The exact lookup is read-only and leaves the activation gate set.
        #expect(try await fixture.store.maintenance()?.authorityActive == true)

        let forged = HostUpdateReview(
            id: fixture.review.id,
            directoryRevision: fixture.review.directoryRevision + 1,
            attempts: fixture.review.attempts, target: fixture.review.target,
            authority: fixture.review.authority)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            _ = try await fixture.store.maintenanceResult(for: forged)
        }
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        let afterRevoke = try #require(
            try await fixture.store.maintenanceResult(for: fixture.review))
        #expect(afterRevoke.targetActivated)
        #expect(afterRevoke.ended == [fixture.route.current])
        #expect(afterRevoke.unresolved.isEmpty)
    }

    @Test func incompleteAdmittedEffectPreservesOwnerDiagnosticAcrossProjectionPersistAndRevoke() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        let decision = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        guard case .execute = decision else {
            Issue.record("An exact owner admission must execute")
            return
        }
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .unconfirmed, issues: [.storageUnavailable]))

        let terminal = fixture.route.current
        let expected = HostUpdateIssue(
            owner: terminal.host, build: nil, terminal: terminal,
            issue: .storageUnavailable)
        let projected = try #require(
            try await fixture.store.maintenanceResult(for: fixture.review))
        #expect(projected.ended.isEmpty)
        #expect(!projected.targetActivated)
        #expect(projected.unresolved == [expected])
        #expect(!projected.unresolved.contains { $0.issue == .cleanupIncomplete })

        try await fixture.store.recordUpdateResult(projected)
        let saved = try #require(try await fixture.store.lastUpdateResult())
        #expect(saved.unresolved == [expected])
        #expect(!saved.unresolved.contains { $0.issue == .cleanupIncomplete })
        let afterPersist = try #require(
            try await fixture.store.maintenanceResult(for: fixture.review))
        #expect(afterPersist.unresolved == [expected])

        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        let afterRevoke = try #require(
            try await fixture.store.maintenanceResult(for: fixture.review))
        #expect(afterRevoke.ended.isEmpty)
        #expect(!afterRevoke.targetActivated)
        #expect(afterRevoke.unresolved == [expected])
        #expect(!afterRevoke.unresolved.contains { $0.issue == .cleanupIncomplete })
        let status = try await fixture.store.maintenanceStatus(request.identity)
        #expect(status.pty == .ended)
        #expect(status.cleanup == .unconfirmed)
        #expect(status.issues == [.storageUnavailable])
    }

    @Test func stickyCleanupFailureCannotBecomeHistoryInLaterReview() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .failed(.cleanupIncomplete),
                issues: [.cleanupIncomplete]))
        // The owner acknowledges the operation end. That generic operation
        // state still is not owned-cleanup proof.
        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            _ = try await fixture.store.reviewMaintenance(
                target: fixture.targetRuntime.key, targetHost: fixture.targetHost,
                publication: try publication(fixture.targetRuntime))
        }
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
        let status = try await fixture.store.maintenanceStatus(request.identity)
        #expect(status.pty == .ended)
        #expect(status.cleanup == .failed(.cleanupIncomplete))

        // A hand-built review cannot relabel the same attempt as ended history
        // and must not acquire a second gate or executor.
        let revision = try await fixture.store.snapshot().revision
        let forged = HostUpdateReview(
            id: UUID(), directoryRevision: revision,
            attempts: [HostMaintenanceReviewedAttempt(
                route: fixture.route, effectID: nil)],
            target: fixture.targetRuntime.key, authority: fixture.review.authority)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            _ = try await fixture.store.claimMaintenance(forged, driverID: UUID())
        }
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 1)
    }

    @Test func exactCompletedEffectIsHistoryWithoutASecondExecutor() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .confirmed, issues: []))
        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        let review = try await fixture.store.reviewMaintenance(
            target: fixture.targetRuntime.key, targetHost: fixture.targetHost,
            publication: try publication(fixture.targetRuntime))
        #expect(review.attempts.count == 1)
        #expect(review.attempts.first?.effectID == nil)
        let claim = try await fixture.store.claimMaintenance(review, driverID: UUID())
        guard case .driver = claim else {
            Issue.record("The completed-history attempt must not block the new driver")
            return
        }
        #expect(try await fixture.store.maintenance()?.statuses.isEmpty == true)
        #expect(try await fixture.store.maintenanceStatus(request.identity).cleanup
            == .confirmed)
    }

    @Test func forgedAggregateAfterRevokeRejectedWithoutMutation() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: UUID())
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        let terminal = fixture.route.current

        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [terminal], retired: [], targetActivated: false,
                unresolved: []))
        }
        await #expect(throws: HostLifecycleIssue.unsupported) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [], retired: [fixture.sourceRuntime.key],
                targetActivated: false, unresolved: []))
        }
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [], retired: [], targetActivated: true,
                unresolved: []))
        }
        #expect(try await fixture.store.lastUpdateResult() == nil)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
    }

    @Test func stickyCleanupFailureCannotBeErasedByAggregate() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .failed(.cleanupIncomplete),
                issues: [.cleanupIncomplete]))
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.activateMaintenanceTarget(
                fixture.review.id, driverID: driverID)
        }
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        let terminal = fixture.route.current
        let issue = HostUpdateIssue(
            owner: terminal.host, build: fixture.sourceRuntime.key,
            terminal: terminal, issue: .cleanupIncomplete)
        try await fixture.store.recordUpdateResult(HostUpdateResult(
            reviewID: fixture.review.id, target: fixture.targetRuntime.key,
            ended: [], retired: [], targetActivated: false,
            unresolved: [issue]))
        let sticky = try #require(try await fixture.store.lastUpdateResult())
        #expect(sticky.ended.isEmpty)
        #expect(!sticky.targetActivated)
        #expect(sticky.unresolved.contains(issue))

        // No aggregate may convert the failed cleanup into a completed end or
        // target activation.
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [terminal], retired: [], targetActivated: false,
                unresolved: []))
        }
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [], retired: [], targetActivated: true,
                unresolved: []))
        }
        let afterForgery = try #require(try await fixture.store.lastUpdateResult())
        #expect(afterForgery.ended.isEmpty)
        #expect(!afterForgery.targetActivated)
        #expect(afterForgery.unresolved.contains(issue))

        // The original invocation can report later evidence, but an owned
        // cleanup failure is sticky and can never become clean.
        let late = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .confirmed, issues: []))
        #expect(late.pty == .ended)
        #expect(late.cleanup == .failed(.cleanupIncomplete))
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [terminal], retired: [], targetActivated: false,
                unresolved: []))
        }
        let stillFailed = try #require(try await fixture.store.lastUpdateResult())
        #expect(stillFailed.ended.isEmpty)
        #expect(!stillFailed.targetActivated)
        #expect(stillFailed.unresolved.contains(issue))

        // Late evidence never mints activation authority after revocation.
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [terminal], retired: [], targetActivated: true,
                unresolved: []))
        }
        #expect(try await fixture.store.lastUpdateResult()?.targetActivated == false)
    }

    @Test func lateOwnerEvidenceImprovesOnlyItsMatchingEffect() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .unconfirmed, issues: []))
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        let terminal = fixture.route.current
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [terminal], retired: [], targetActivated: false,
                unresolved: []))
        }
        #expect(try await fixture.store.lastUpdateResult() == nil)

        let late = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .confirmed, issues: []))
        #expect(late.cleanup == .confirmed)
        try await fixture.store.recordUpdateResult(HostUpdateResult(
            reviewID: fixture.review.id, target: fixture.targetRuntime.key,
            ended: [terminal], retired: [], targetActivated: false,
            unresolved: []))
        let improved = try #require(try await fixture.store.lastUpdateResult())
        #expect(improved.ended == [terminal])
        #expect(improved.unresolved.isEmpty)
        #expect(!improved.targetActivated)

        // Evidence improves reporting only. It does not grant activation.
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.recordUpdateResult(HostUpdateResult(
                reviewID: fixture.review.id, target: fixture.targetRuntime.key,
                ended: [terminal], retired: [], targetActivated: true,
                unresolved: []))
        }
        #expect(try await fixture.store.lastUpdateResult()?.targetActivated == false)
        #expect(try await fixture.store.maintenanceStatus(request.identity).cleanup
            == .confirmed)
    }

    @Test func activationRequiresAffirmativeEvidence() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)

        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.activateMaintenanceTarget(fixture.review.id,
                                                             driverID: driverID)
        }
        #expect(try await fixture.store.snapshot().active == fixture.sourceRuntime.key)

        let status = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .confirmed, issues: []))
        #expect(status.pty == .ended)
        #expect(status.cleanup == .confirmed)
        try await fixture.store.activateMaintenanceTarget(fixture.review.id,
                                                         driverID: driverID)
        let snapshot = try await fixture.store.snapshot()
        #expect(snapshot.active == fixture.targetRuntime.key)
        #expect(snapshot.maintenanceID == fixture.review.id)
        #expect(try await fixture.store.maintenanceStatus(request.identity) == status)
    }

    @Test func activationRejectsFailedOwnedCleanup() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .failed(.cleanupIncomplete),
                issues: [.cleanupIncomplete]))

        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.activateMaintenanceTarget(fixture.review.id,
                                                             driverID: driverID)
        }
        #expect(try await fixture.store.snapshot().active == fixture.sourceRuntime.key)
        #expect(try await fixture.store.snapshot().maintenanceID == fixture.review.id)
    }

    // MARK: - A.4 successor fences against retained maintenance admission

    /// Exact PTY accounting may release the live charge even with cleanup debt,
    /// but it never makes cleanup complete and never grants a successor.
    @Test func endedPTYWithStickyCleanupStillFencesRecovery() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let second = try fixture.directoryFixture.store()
        let driver = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driver)
        let request = try fixture.endRequest(driverID: driver)
        let invocation = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocation)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocation,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .failed(.cleanupIncomplete),
                issues: [.cleanupIncomplete]))
        // A generic catalogue end that follows the confirmed PTY fact is still
        // only an operation end, not owned-cleanup success.
        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        let capacityAfterEnd = try await fixture.store.capacityCount()
        #expect(try await fixture.store.maintenanceStatus(request.identity).pty == .ended)
        #expect(try await fixture.store.maintenanceStatus(request.identity).cleanup
            == .failed(.cleanupIncomplete))

        let recovery = fixture.recoveryReview()
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await second.reserveRecovery(recovery)
        }
        #expect(try await fixture.store.recoveryReview(recovery.id) == nil)
        #expect(try await fixture.store.route(fixture.route.recordID) == fixture.route)
        #expect(try await fixture.store.capacityCount() == capacityAfterEnd)
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 1)
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM attempts") == 0)
    }

    /// After an exact admission is released, a new and a repeated recovery
    /// reservation for that same attempt must both refuse. The pre-admission
    /// ordering (a pending recovery reservation before maintenance admission) is
    /// also unreachable: the maintenance claim itself refuses pending work, so
    /// no successor can be created first.
    @Test func retainedAdmissionBlocksRecoveryReservationReplay() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let second = try fixture.directoryFixture.store()

        let driver = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driver)
        let request = try fixture.endRequest(driverID: driver)
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: UUID())

        // While the exact admission is unresolved, a recovery reservation for
        // the same attempt cannot even be created before the gate is released.
        await #expect(throws: HostLifecycleIssue.unavailable) {
            try await second.reserveRecovery(fixture.recoveryReview())
        }
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)

        // Original attempt, admission and charge survive the refusal.
        let before = try await fixture.store.snapshot()
        let recovery = fixture.recoveryReview()
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.reserveRecovery(recovery)
        }
        // Repeating the exact same request is likewise refused, and no review
        // row, operation or ownership is created by either attempt.
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await second.reserveRecovery(recovery)
        }
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await second.reserveRecovery(fixture.recoveryReview())
        }
        #expect(try await fixture.store.recoveryReview(recovery.id) == nil)
        #expect(try await fixture.store.lifecycleStatus(recovery.id) == nil)
        #expect(try await fixture.store.route(fixture.route.recordID) == fixture.route)
        #expect(try await fixture.store.snapshot().revision == before.revision)
        #expect(try fixture.directoryFixture.scalarSQL("""
            SELECT count(*) FROM operations WHERE kind = 'recovery'
            """) == 0)
        #expect(try fixture.directoryFixture.scalarSQL("""
            SELECT counted FROM operations WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 1)
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 1)
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM attempts") == 0)
        #expect(try await fixture.store.maintenanceStatus(request.identity).cleanup
            == .unconfirmed)
    }

    /// The replay branch now runs against an operation that actually exists in
    /// the directory. The persisted pending reservation has otherwise valid
    /// authority; only the retained unresolved admission blocks reacquisition.
    /// This is defensive storage coverage for an unreachable public ordering, not
    /// a reproduced race.
    @Test func retainedAdmissionBlocksPersistedRecoveryReplay() async throws {
        let fenced = try await MaintenanceSelectionFixture.make()
        defer { fenced.directoryFixture.remove() }
        let fencedSecond = try fenced.directoryFixture.store()
        let admission = try await fenced.claimAndAdmitUnresolvedMaintenance()
        try await fenced.activateTargetRuntime()
        let review = fenced.recoveryReview()
        try await fenced.persistPendingRecovery(review)

        let before = try await fenced.store.snapshot()
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fencedSecond.reserveRecovery(review)
        }
        #expect(try await fenced.store.route(fenced.route.recordID) == fenced.route)
        #expect(try await fenced.store.snapshot().revision == before.revision)
        #expect(try await fenced.store.recoveryReview(review.id) == review)
        #expect(try await fenced.store.targetOperation(review.id)?.terminalID == nil)
        #expect(try await fenced.store.targetOperation(review.id)?.started == false)
        #expect(try fenced.directoryFixture.scalarSQL("""
            SELECT counted FROM operations WHERE id = '\(fenced.allocation.id.uuidString)'
            """) == 1)
        #expect(try await fenced.store.maintenanceStatus(admission.request.identity).cleanup
            == .unconfirmed)

        // Control: the same persisted operation, with no unresolved admission,
        // reacquires ownership. That proves the fixture authority is otherwise
        // valid and the refusal above came from the new admission fence.
        let control = try await MaintenanceSelectionFixture.make()
        defer { control.directoryFixture.remove() }
        try await control.activateTargetRuntime()
        let controlSecond = try control.directoryFixture.store()
        let controlReview = control.recoveryReview()
        try await control.persistPendingRecovery(controlReview)
        try await control.store.reserveRecovery(controlReview)
        #expect(try await control.store.recoveryReview(controlReview.id) == controlReview)
        #expect(try await control.store.targetOperation(controlReview.id)?.terminalID == nil)
        #expect(try await control.store.route(control.route.recordID) == control.route)
    }

    /// First-pin and duplicate-pin reviewed-recovery imports over a persisted
    /// pending operation. Both reach the new admission fence before the pin, and
    /// the otherwise valid control fixture pins and duplicates successfully.
    @Test func retainedAdmissionBlocksPersistedTargetImportFirstAndDuplicatePin() async throws {
        let fenced = try await MaintenanceSelectionFixture.make()
        defer { fenced.directoryFixture.remove() }
        let admission = try await fenced.claimAndAdmitUnresolvedMaintenance()
        try await fenced.activateTargetRuntime()
        let review = fenced.recoveryReview()
        try await fenced.persistPendingRecovery(review)
        let target = HostedTerminalReference(
            host: HostReference(hostID: fenced.targetRuntime.hostID, generation: UUID()),
            terminalID: TerminalSessionID())
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fenced.store.beginTargetImport(
                operationID: review.id, authorization: .reviewedRecovery(review),
                target: target)
        }
        #expect(try await fenced.store.targetOperation(review.id)?.terminalID == nil)
        #expect(try await fenced.store.targetOperation(review.id)?.started == false)
        #expect(try await fenced.store.route(fenced.route.recordID) == fenced.route)
        #expect(try fenced.directoryFixture.scalarSQL("""
            SELECT counted FROM operations WHERE id = '\(fenced.allocation.id.uuidString)'
            """) == 1)
        #expect(try await fenced.store.maintenanceStatus(admission.request.identity).cleanup
            == .unconfirmed)

        // Duplicate-pin path: the persisted operation already names the exact
        // target, so only the admission fence prevents the duplicate return.
        let duplicate = try await MaintenanceSelectionFixture.make()
        defer { duplicate.directoryFixture.remove() }
        _ = try await duplicate.claimAndAdmitUnresolvedMaintenance()
        try await duplicate.activateTargetRuntime()
        let duplicateReview = duplicate.recoveryReview()
        let duplicateTarget = HostedTerminalReference(
            host: HostReference(hostID: duplicate.targetRuntime.hostID, generation: UUID()),
            terminalID: TerminalSessionID())
        try await duplicate.persistPendingRecovery(duplicateReview, pinned: duplicateTarget)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await duplicate.store.beginTargetImport(
                operationID: duplicateReview.id,
                authorization: .reviewedRecovery(duplicateReview),
                target: duplicateTarget)
        }
        #expect(try await duplicate.store.targetOperation(duplicateReview.id)?.terminalID
            == duplicateTarget.terminalID)
        #expect(try await duplicate.store.route(duplicate.route.recordID) == duplicate.route)

        // Control: without the unresolved admission, the first pin succeeds and
        // the duplicate call returns the same target.
        let control = try await MaintenanceSelectionFixture.make()
        defer { control.directoryFixture.remove() }
        try await control.activateTargetRuntime()
        let controlReview = control.recoveryReview()
        try await control.persistPendingRecovery(controlReview)
        let controlTarget = HostedTerminalReference(
            host: HostReference(hostID: control.targetRuntime.hostID, generation: UUID()),
            terminalID: TerminalSessionID())
        try await control.store.beginTargetImport(
            operationID: controlReview.id,
            authorization: .reviewedRecovery(controlReview), target: controlTarget)
        #expect(try await control.store.targetOperation(controlReview.id)?.terminalID
            == controlTarget.terminalID)
        try await control.store.beginTargetImport(
            operationID: controlReview.id,
            authorization: .reviewedRecovery(controlReview), target: controlTarget)
        #expect(try await control.store.targetOperation(controlReview.id)?.terminalID
            == controlTarget.terminalID)
    }

    /// The recovery commit guard runs before capacity transfer or history writes
    /// for a persisted existing operation; the same operation commits without
    /// the retained admission.
    @Test func retainedAdmissionBlocksPersistedRecoveryCommit() async throws {
        let fenced = try await MaintenanceSelectionFixture.make()
        defer { fenced.directoryFixture.remove() }
        let admission = try await fenced.claimAndAdmitUnresolvedMaintenance()
        try await fenced.activateTargetRuntime()
        let review = fenced.recoveryReview()
        try await fenced.persistPendingRecovery(review)
        let successor = HostRecordRoute(
            recordID: fenced.route.recordID,
            current: HostedTerminalReference(
                host: HostReference(hostID: fenced.targetRuntime.hostID, generation: UUID()),
                terminalID: TerminalSessionID()),
            revision: fenced.route.revision + 1)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fenced.store.commitRoute(successor, operationID: review.id)
        }
        #expect(try await fenced.store.route(fenced.route.recordID) == fenced.route)
        #expect(try await fenced.store.capacityCount() == 1)
        #expect(try await fenced.store.targetOperation(review.id)?.committed == false)
        #expect(try fenced.directoryFixture.scalarSQL(
            "SELECT count(*) FROM attempts") == 0)
        #expect(try fenced.directoryFixture.scalarSQL("""
            SELECT counted FROM operations WHERE id = '\(fenced.allocation.id.uuidString)'
            """) == 1)
        #expect(try await fenced.store.maintenanceStatus(admission.request.identity).cleanup
            == .unconfirmed)

        let control = try await MaintenanceSelectionFixture.make()
        defer { control.directoryFixture.remove() }
        try await control.activateTargetRuntime()
        let controlReview = control.recoveryReview()
        try await control.persistPendingRecovery(controlReview)
        let controlTarget = HostedTerminalReference(
            host: HostReference(hostID: control.targetRuntime.hostID, generation: UUID()),
            terminalID: TerminalSessionID())
        let controlSuccessor = HostRecordRoute(
            recordID: control.route.recordID, current: controlTarget,
            revision: control.route.revision + 1)
        try await control.store.commitRoute(controlSuccessor, operationID: controlReview.id)
        #expect(try await control.store.route(control.route.recordID) == controlSuccessor)
        #expect(try control.directoryFixture.scalarSQL(
            "SELECT count(*) FROM attempts") == 1)
    }

    @Test func retainedAdmissionKeepsOriginalCapacityAtLimit() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driver = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driver)
        let request = try fixture.endRequest(driverID: driver)
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: UUID())
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        // Fill every remaining slot around the retained original charge.
        var extra: [HostAllocation] = []
        for _ in 0..<31 {
            extra.append(try await fixture.directoryFixture.reserveCreate(
                store: fixture.store, runtime: fixture.sourceRuntime))
        }
        #expect(try await fixture.store.capacityCount() == 32)
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.directoryFixture.reserveCreate(
                store: fixture.store, runtime: fixture.sourceRuntime)
        }
        #expect(try fixture.directoryFixture.scalarSQL("""
            SELECT counted FROM operations WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 1)

        // Freeing one unrelated slot does not free the retained charge.
        try await fixture.store.recordAllocationOutcome(id: extra[0].id, outcome: .ended)
        _ = try await fixture.directoryFixture.reserveCreate(
            store: fixture.store, runtime: fixture.sourceRuntime)
        #expect(try await fixture.store.capacityCount() == 32)
        let recovery = fixture.recoveryReview()
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await fixture.store.reserveRecovery(recovery)
        }
        #expect(try await fixture.store.capacityCount() == 32)
        #expect(try await fixture.store.maintenanceStatus(request.identity).admission
            == .admitted)
    }

    /// An exact COMPLETED admission is history; it must not fence an unrelated
    /// new attempt, and a fresh review that includes it stays claimable. Only
    /// unresolved effects fence successors.
    @Test func exactCompletedAdmissionDoesNotFenceUnrelatedAttempt() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driver = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driver)
        let request = try fixture.endRequest(driverID: driver)
        let invocation = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocation)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocation,
            evidence: HostMaintenanceEvidence(pty: .ended, cleanup: .confirmed, issues: []))
        try await fixture.store.recordAllocationOutcome(
            id: fixture.allocation.id, outcome: .ended)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        #expect(try await fixture.store.maintenanceStatus(request.identity).cleanup
            == .confirmed)

        // A completed admission is history, so a fresh review of the same route
        // is claimable: it must not fence its own next attempt.
        let fresh = try await fixture.store.reviewMaintenance(
            target: fixture.targetRuntime.key, targetHost: fixture.targetHost,
            publication: try publication(fixture.targetRuntime))
        #expect(fresh.attempts.count == 1)
        #expect(fresh.attempts.first?.effectID == nil)
        let claim = try await fixture.store.claimMaintenance(fresh, driverID: UUID())
        guard case .driver = claim else {
            Issue.record("A completed admission must not fence the next review")
            return
        }
        _ = try await fixture.store.revokeMaintenance(fresh.id)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)

        // The fence is exact-attempt scoped: a genuinely unrelated new attempt
        // can still be reserved for recovery after the gate release.
        let unrelated = try await fixture.directoryFixture.reserveCreate(
            store: fixture.store, runtime: fixture.sourceRuntime)
        let unrelatedReference = fixture.directoryFixture.reference(
            hostID: fixture.sourceRuntime.hostID, terminalID: unrelated.terminalID)
        try await fixture.store.recordAllocationOutcome(
            id: unrelated.id, outcome: .started(unrelatedReference))
        let unrelatedRoute = HostRecordRoute(
            recordID: unrelated.recordID, current: unrelatedReference, revision: 1)
        try await fixture.store.commitRoute(unrelatedRoute, operationID: unrelated.id)

        let unrelatedReview = HostRecoveryReview(
            id: UUID(), route: unrelatedRoute,
            context: fixture.directoryFixture.context(route: unrelatedRoute),
            observedOwner: unrelatedRoute.current.host, reason: .interrupted)
        try await fixture.store.reserveRecovery(unrelatedReview)
        #expect(try await fixture.store.recoveryReview(unrelatedReview.id) == unrelatedReview)
        #expect(try await fixture.store.route(unrelatedRoute.recordID) == unrelatedRoute)
        #expect(try await fixture.store.route(fixture.route.recordID) == fixture.route)
    }

    /// After an exact admission, revocation and a concurrent recovery never let
    /// the successor succeed; a later recovery still refuses.
    @Test func concurrentRevocationAndRecoveryKeepsAdmittedCharge() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let second = try fixture.directoryFixture.store()
        let recovery = fixture.recoveryReview()
        let driver = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driver)
        let request = try fixture.endRequest(driverID: driver)
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: UUID())

        async let revoked = fixture.store.revokeMaintenance(fixture.review.id)
        async let reserved: Void = second.reserveRecovery(recovery)
        let revokeSummary = try await revoked
        var recoveryIssue: HostLifecycleIssue?
        do { try await reserved }
        catch let issue as HostLifecycleIssue { recoveryIssue = issue }
        catch { Issue.record("Recovery failed with an unexpected error: \(error)") }
        #expect(revokeSummary.statuses.count == 1)
        #expect(recoveryIssue == .unavailable || recoveryIssue == .cleanupIncomplete)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
        #expect(try await fixture.store.route(fixture.route.recordID) == fixture.route)
        #expect(try await fixture.store.capacityCount() == 1)
        #expect(try fixture.directoryFixture.scalarSQL("""
            SELECT counted FROM operations WHERE id = '\(fixture.allocation.id.uuidString)'
            """) == 1)
        #expect(try await fixture.store.maintenanceStatus(request.identity).admission
            == .admitted)

        // Both have joined; a further recovery still refuses.
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await second.reserveRecovery(fixture.recoveryReview())
        }
        #expect(try await fixture.store.route(fixture.route.recordID) == fixture.route)
        #expect(try await fixture.store.capacityCount() == 1)
    }

    @Test func oneDriverAcrossStoreInstances() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let second = try fixture.directoryFixture.store()
        async let firstClaim = fixture.store.claimMaintenance(
            fixture.review, driverID: UUID())
        async let secondClaim = second.claimMaintenance(
            fixture.review, driverID: UUID())
        let claims = try await [firstClaim, secondClaim]
        #expect(claims.filter {
            if case .driver = $0 { return true }
            return false
        }.count == 1)
        #expect(claims.filter {
            if case .observer = $0 { return true }
            return false
        }.count == 1)
        #expect(try await fixture.store.snapshot().maintenanceID == fixture.review.id)
        #expect(fixture.review.authority.active == fixture.sourceRuntime.key)
        #expect(fixture.review.authority.selectionChannel == "production")
        #expect(fixture.review.authority.selectionOrder == fixture.order)
        #expect(fixture.review.terminals == [fixture.route.current])
        #expect(fixture.review.attempts.compactMap(\.effectID).count == 1)
    }

    @Test func ambiguousAdmissionCommitNeverStartsOrReplays() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        await fixture.store.setMaintenanceFaultForTesting { point in
            if point == .admissionAfterCommit { throw MaintenanceTestFault.admission }
        }
        await #expect(throws: MaintenanceTestFault.self) {
            _ = try await fixture.store.admitMaintenance(
                request, executor: fixture.route.current.host, invocationID: UUID())
        }
        await fixture.store.setMaintenanceFaultForTesting(nil)

        // The insert committed before the acknowledgement was lost. Querying
        // reveals the durable admission; a fresh invocation only observes.
        let status = try await fixture.store.maintenanceStatus(request.identity)
        #expect(status.admission == .admitted)
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 1)
        let retry = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: UUID())
        guard case .observe(let observed) = retry else {
            Issue.record("An ambiguous committed admission must not grant a second execution")
            return
        }
        #expect(observed.admission == .admitted)
        #expect(observed.identity == request.identity)
    }

    @Test func revocationWinsBeforeOwnerAdmission() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)

        let request = try fixture.endRequest(driverID: driverID)
        let decision = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: UUID())
        guard case .observe(let status) = decision else {
            Issue.record("Revoked work must never receive a new executor")
            return
        }
        #expect(status.admission == .revokedBeforeAdmission)
        #expect(status.pty == .unconfirmed)
        #expect(status.cleanup == .unconfirmed)
    }

    @Test func admissionWinsBeforeRevocation() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        let decision = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        guard case .execute(let owner) = decision else {
            Issue.record("A new exact-owner admission must execute")
            return
        }
        #expect(owner == invocationID)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        let status = try await fixture.store.maintenanceStatus(request.identity)
        #expect(status.admission == .admitted)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
    }

    @Test func duplicateInvocationOnlyObserves() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let second = try fixture.directoryFixture.store()
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        async let firstDecision = fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        async let secondDecision = second.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        let decisions = try await [firstDecision, secondDecision]
        #expect(decisions.filter {
            if case .execute = $0 { return true }
            return false
        }.count == 1)
        #expect(decisions.filter {
            if case .observe(let status) = $0 { return status.admission == .admitted }
            return false
        }.count == 1)
    }

    @Test func differentReviewCannotReadmitUnresolvedAttempt() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let firstDriver = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: firstDriver)
        let firstRequest = try fixture.endRequest(driverID: firstDriver)
        _ = try await fixture.store.admitMaintenance(
            firstRequest, executor: fixture.route.current.host, invocationID: UUID())
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        let secondReview = try await fixture.store.reviewMaintenance(
            target: fixture.targetRuntime.key,
            targetHost: fixture.targetHost,
            publication: try publication(fixture.targetRuntime))
        #expect(secondReview.id != fixture.review.id)
        let secondDriver = UUID()
        _ = try await fixture.store.claimMaintenance(secondReview, driverID: secondDriver)
        let secondRequest = try MaintenanceSelectionFixture.endRequest(secondReview, driverID: secondDriver)
        #expect(secondRequest.identity.effectID != firstRequest.identity.effectID)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await fixture.store.admitMaintenance(
                secondRequest, executor: fixture.route.current.host, invocationID: UUID())
        }
    }

    @Test func lateEvidenceAfterLaterReviewIsMonotonic() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let firstDriver = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: firstDriver)
        let request = try fixture.endRequest(driverID: firstDriver)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host, invocationID: invocationID)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)

        let laterReview = try await fixture.store.reviewMaintenance(
            target: fixture.targetRuntime.key,
            targetHost: fixture.targetHost,
            publication: try publication(fixture.targetRuntime))
        let laterDriver = UUID()
        _ = try await fixture.store.claimMaintenance(laterReview, driverID: laterDriver)
        #expect(try await fixture.store.snapshot().maintenanceID == laterReview.id)

        let late = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .failed(.cleanupIncomplete),
                issues: [.cleanupIncomplete]))
        #expect(late.admission == .admitted)
        #expect(late.pty == .ended)
        #expect(late.cleanup == .failed(.cleanupIncomplete))
        #expect(late.evidenceRevision > 0)

        // A reordered weaker publication cannot downgrade stronger facts.
        let weaker = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .unconfirmed, cleanup: .confirmed, issues: []))
        #expect(weaker.pty == .ended)
        #expect(weaker.cleanup == .failed(.cleanupIncomplete))
        #expect(weaker.evidenceRevision > late.evidenceRevision)
        #expect(try await fixture.store.snapshot().maintenanceID == laterReview.id)
    }

    @Test func revocationCommitFailureKeepsGate() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        await fixture.store.setMaintenanceFaultForTesting { point in
            if point == .revocationBeforeCommit { throw MaintenanceTestFault.revocation }
        }
        await #expect(throws: MaintenanceTestFault.self) {
            _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        }
        #expect(try await fixture.store.snapshot().maintenanceID == fixture.review.id)
        #expect(try await fixture.store.maintenance()?.authorityActive == true)
        let request = try fixture.endRequest(driverID: driverID)
        let status = try await fixture.store.maintenanceStatus(request.identity)
        #expect(status.admission == .notAdmitted)

        await fixture.store.setMaintenanceFaultForTesting(nil)
        _ = try await fixture.store.revokeMaintenance(fixture.review.id)
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
    }

    @Test func targetGenerationPublicationInvalidatesReview() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let beforePublication = try await fixture.store.snapshot().revision
        let newHost = HostReference(hostID: fixture.targetRuntime.hostID,
                                    generation: UUID())
        try await fixture.store.publishExecutingGeneration(
            newHost, build: fixture.targetRuntime.key)
        #expect(try await fixture.store.executingGeneration(
            build: fixture.targetRuntime.key) == newHost)
        #expect(try await fixture.store.snapshot().revision > beforePublication)
        #expect(fixture.review.attempts.map(\.route.current)
            == [fixture.route.current])

        let request = try fixture.endRequest(driverID: driverID)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await fixture.store.admitMaintenance(
                request, executor: fixture.route.current.host, invocationID: UUID())
        }
    }

    @Test func reviewRequiresPublishedTargetGeneration() async throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let sourceKey = try fixture.key()
        let sourceRuntime = fixture.runtime(key: sourceKey)
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(sourceRuntime)
        try await store.register(targetRuntime)
        try await store.activate(sourceKey, order: fixture.order(),
                                 expectedRevision: 0, explicit: true)
        _ = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetHost = HostReference(hostID: targetRuntime.hostID, generation: UUID())
        let before = try await store.snapshot()

        // Absence of a persisted executing generation is unknown, never
        // permission to approve a supplied target identity.
        await #expect(throws: HostLifecycleIssue.unavailable) {
            _ = try await store.reviewMaintenance(
                target: targetKey, targetHost: targetHost,
                publication: try publication(targetRuntime))
        }
        let after = try await store.snapshot()
        #expect(after.revision == before.revision)
        #expect(after.maintenanceID == nil)
        #expect(try await store.executingGeneration(build: targetKey) == nil)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 0)
    }

    @Test func claimRequiresPersistedTargetGeneration() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        try fixture.directoryFixture.executeSQL("""
            UPDATE runtimes SET executing_generation = NULL
            WHERE key = '\(fixture.targetRuntime.key.rawValue)';
            """)

        await #expect(throws: HostLifecycleIssue.staleReview) {
            _ = try await fixture.store.claimMaintenance(
                fixture.review, driverID: UUID())
        }
        #expect(try await fixture.store.snapshot().maintenanceID == nil)
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 0)
    }

    @Test func admissionRequiresPersistedTargetGeneration() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        try fixture.directoryFixture.executeSQL("""
            UPDATE runtimes SET executing_generation = NULL
            WHERE key = '\(fixture.targetRuntime.key.rawValue)';
            """)
        let request = try fixture.endRequest(driverID: driverID)

        await #expect(throws: HostLifecycleIssue.staleReview) {
            _ = try await fixture.store.admitMaintenance(
                request, executor: fixture.route.current.host,
                invocationID: UUID())
        }
        #expect(try fixture.directoryFixture.scalarSQL(
            "SELECT count(*) FROM maintenance_effects") == 0)
        #expect(try await fixture.store.snapshot().maintenanceID
            == fixture.review.id)
    }

    @Test func activationRequiresPersistedTargetGeneration() async throws {
        let fixture = try await MaintenanceSelectionFixture.make()
        defer { fixture.directoryFixture.remove() }
        let driverID = UUID()
        _ = try await fixture.store.claimMaintenance(fixture.review, driverID: driverID)
        let request = try fixture.endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await fixture.store.admitMaintenance(
            request, executor: fixture.route.current.host,
            invocationID: invocationID)
        _ = try await fixture.store.recordMaintenanceEvidence(
            request.identity, invocationID: invocationID,
            evidence: HostMaintenanceEvidence(
                pty: .ended, cleanup: .confirmed, issues: []))
        try fixture.directoryFixture.executeSQL("""
            UPDATE runtimes SET executing_generation = NULL
            WHERE key = '\(fixture.targetRuntime.key.rawValue)';
            """)

        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await fixture.store.activateMaintenanceTarget(
                fixture.review.id, driverID: driverID)
        }
        #expect(try await fixture.store.snapshot().active
            == fixture.sourceRuntime.key)
        #expect(try await fixture.store.snapshot().maintenanceID
            == fixture.review.id)
    }

    @Test func schema5EndingRejectedBeforeWAL() throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        try fixture.executeSQL("""
            CREATE TABLE update_reviews (
                id TEXT PRIMARY KEY,
                review BLOB NOT NULL,
                phase TEXT NOT NULL,
                result BLOB,
                updated REAL NOT NULL
            );
            INSERT INTO update_reviews(id, review, phase, result, updated)
                VALUES('ending', X'00', 'ending', NULL, 0);
            PRAGMA user_version=5;
            """)
        let before = try Data(contentsOf: fixture.databaseURL)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try fixture.store()
        }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))
    }

    @Test func forgedSchema6ConstraintsRejectedBeforeWAL() async throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        try await createSchemaSix(fixture)
        try fixture.executeSQL("""
            DROP TABLE update_reviews;
            CREATE TABLE update_reviews (
                id TEXT PRIMARY KEY NOT NULL,
                review BLOB NOT NULL,
                authorized_revision INTEGER NOT NULL,
                authority_active INTEGER NOT NULL,
                result BLOB,
                updated REAL NOT NULL
            );
            PRAGMA journal_mode=DELETE;
            """)
        removeSidecars(fixture.databaseURL)
        let before = try Data(contentsOf: fixture.databaseURL)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try fixture.store()
        }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))
    }

    @Test func schemaSixWithoutOrdinaryEndFactsRejectedBeforeWAL() async throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        try await createSchemaSix(fixture)
        try fixture.executeSQL("""
            DROP TABLE ordinary_end_facts;
            PRAGMA journal_mode=DELETE;
            """)
        removeSidecars(fixture.databaseURL)
        let before = try Data(contentsOf: fixture.databaseURL)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))

        // The unreleased schema-6 layout now owns durable ordinary-end facts.
        // An older schema-6 store is rejected intact, not migrated or rewritten.
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try fixture.store()
        }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))
    }

    @Test func forgedOrdinaryEndFactLayoutRejectedBeforeWAL() async throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        try await createSchemaSix(fixture)
        try fixture.executeSQL("""
            DROP TABLE ordinary_end_facts;
            CREATE TABLE ordinary_end_facts (
                terminal_id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL,
                operation_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                pty TEXT NOT NULL,
                cleanup TEXT NOT NULL,
                updated REAL NOT NULL
            );
            PRAGMA journal_mode=DELETE;
            """)
        removeSidecars(fixture.databaseURL)
        let before = try Data(contentsOf: fixture.databaseURL)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))

        // Removing the positive-fact CHECK constraints would let a generic end
        // or unconfirmed cleanup masquerade as history. Exact owning DDL is
        // verified before WAL or any schema write.
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try fixture.store()
        }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))
    }

    @Test func priorSchemaSixLayoutRejectedBeforeWAL() async throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        try await createSchemaSix(fixture)
        try fixture.executeSQL("""
            DROP TABLE update_reviews;
            CREATE TABLE update_reviews (
                id TEXT PRIMARY KEY NOT NULL,
                review BLOB NOT NULL,
                authorized_revision INTEGER NOT NULL,
                authority_active INTEGER NOT NULL CHECK (authority_active IN (0, 1)),
                result BLOB,
                updated REAL NOT NULL
            );
            PRAGMA journal_mode=DELETE;
            """)
        removeSidecars(fixture.databaseURL)
        let before = try Data(contentsOf: fixture.databaseURL)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))

        // The unreleased schema-6 amendment adds the durable activation fact.
        // The previous schema-6 shape must be rejected intact, not migrated.
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try fixture.store()
        }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))
    }

    @Test func unsupportedVersionRejectedWithoutMutation() throws {
        let fixture = try HostDirectoryFixture()
        defer { fixture.remove() }
        try fixture.executeSQL("""
            CREATE TABLE unrelated(value TEXT);
            INSERT INTO unrelated(value) VALUES('preserve');
            PRAGMA user_version=7;
            """)
        let before = try Data(contentsOf: fixture.databaseURL)
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try fixture.store()
        }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.databaseURL.path + "-shm"))
    }
}

private struct MaintenanceSelectionFixture {
    let directoryFixture: HostDirectoryFixture
    let store: HostDirectoryStore
    let sourceRuntime: HostRuntimeRecord
    let targetRuntime: HostRuntimeRecord
    let route: HostRecordRoute
    let allocation: HostAllocation
    let review: HostUpdateReview
    let order: HostDistributionOrder
    let targetHost: HostReference

    static func make() async throws -> MaintenanceSelectionFixture {
        let directoryFixture = try HostDirectoryFixture()
        do {
            let store = try directoryFixture.store()
            let sourceKey = try directoryFixture.key()
            let sourceRuntime = directoryFixture.runtime(key: sourceKey)
            let targetKey = try directoryFixture.key()
            let targetRuntime = directoryFixture.runtime(key: targetKey)
            try await store.register(sourceRuntime)
            try await store.register(targetRuntime)
            let order = directoryFixture.order()
            try await store.activate(sourceKey, order: order, expectedRevision: 0,
                                     explicit: true)
            let started = try await directoryFixture.startedRoute(
                store: store, runtime: sourceRuntime)
            let targetHost = HostReference(hostID: targetRuntime.hostID,
                                           generation: UUID())
            // Preparation approval requires the exact persisted owner
            // generation, published only through its owning API.
            try await store.publishExecutingGeneration(targetHost, build: targetKey)
            let review = try await store.reviewMaintenance(
                target: targetKey, targetHost: targetHost,
                publication: try publication(targetRuntime))
            return MaintenanceSelectionFixture(
                directoryFixture: directoryFixture, store: store,
                sourceRuntime: sourceRuntime, targetRuntime: targetRuntime,
                route: started.route, allocation: started.allocation,
                review: review, order: order, targetHost: targetHost)
        } catch {
            directoryFixture.remove()
            throw error
        }
    }

    func endRequest(driverID: UUID) throws -> HostMaintenanceEndRequest {
        try Self.endRequest(review, driverID: driverID)
    }

    /// A reviewed recovery for the fixture route, whose source attempt carries
    /// the reviewed maintenance effect. The caller decides when to reserve it.
    func recoveryReview(reason: SessionRetentionReason = .interrupted) -> HostRecoveryReview {
        HostRecoveryReview(
            id: UUID(), route: route,
            context: directoryFixture.context(route: route),
            observedOwner: route.current.host, reason: reason)
    }

    /// Claim, admit one unresolved maintenance effect, then release the gate.
    /// The admitted effect remains the exact attempt's retained admission.
    func claimAndAdmitUnresolvedMaintenance() async throws
        -> (request: HostMaintenanceEndRequest, invocationID: UUID) {
        let driverID = UUID()
        _ = try await store.claimMaintenance(review, driverID: driverID)
        let request = try endRequest(driverID: driverID)
        let invocationID = UUID()
        _ = try await store.admitMaintenance(
            request, executor: route.current.host, invocationID: invocationID)
        _ = try await store.revokeMaintenance(review.id)
        return (request, invocationID)
    }

    func activateTargetRuntime() async throws {
        let revision = try await store.snapshot().revision
        try await store.activate(targetRuntime.key,
                                 order: directoryFixture.order(major: 0, minor: 2,
                                                               patch: 0, build: 3),
                                 expectedRevision: revision, explicit: true)
    }

    /// Persist the exact pending recovery operation/review that the old public
    /// ordering could leave behind. This is defensive storage coverage only.
    func persistPendingRecovery(_ review: HostRecoveryReview,
                                pinned: HostedTerminalReference? = nil) async throws {
        try await store.insertOperation(
            id: review.id, recordID: review.route.recordID, kind: .recovery,
            state: .pending, counted: false,
            terminalID: pinned?.terminalID.rawValue,
            build: targetRuntime.key, activationRevision: nil,
            pinnedHostID: targetRuntime.hostID)
        if let pinned {
            try directoryFixture.executeSQL("""
                UPDATE operations SET started = 1,
                    outcome_host_id = '\(pinned.host.hostID.uuidString)',
                    outcome_generation = '\(pinned.host.generation.uuidString)'
                WHERE id = '\(review.id.uuidString)';
                """)
        }
        let blob = try JSONEncoder().encode(review)
        let hex = blob.map { String(format: "%02x", $0) }.joined()
        try directoryFixture.executeSQL("""
            INSERT INTO reviews(id, record_id, review)
            VALUES('\(review.id.uuidString)',
                   '\(review.route.recordID.rawValue.uuidString)', X'\(hex)');
            """)
    }

    static func endRequest(_ review: HostUpdateReview,
                           driverID: UUID) throws -> HostMaintenanceEndRequest {
        guard let attempt = review.attempts.first(where: { $0.effectID != nil }),
              let effectID = attempt.effectID else {
            throw HostLifecycleIssue.invalidRuntime
        }
        return HostMaintenanceEndRequest(
            identity: HostMaintenanceEffectIdentity(
                reviewID: review.id, effectID: effectID,
                recordID: attempt.route.recordID,
                terminal: attempt.route.current),
            driverID: driverID)
    }
}

private enum MaintenanceTestFault: Error {
    case admission
    case revocation
}

private func publication(_ runtime: HostRuntimeRecord) throws
    -> HostMaintenancePublicationIdentity {
    try HostMaintenancePublicationIdentity(
        build: runtime.key, namespace: runtime.namespace,
        bundleRelativePath: runtime.bundleRelativePath,
        entries: [
            try .init(path: "", device: 1, inode: 2, linkCount: 1,
                      mode: 0o40700, size: 0, modifiedSeconds: 1,
                      modifiedNanoseconds: 0),
        ])
}

private func createSchemaSix(_ fixture: HostDirectoryFixture) async throws {
    let store = try fixture.store()
    _ = try await store.snapshot()
}

private func removeSidecars(_ database: URL) {
    for suffix in ["-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: database.path + suffix)
    }
}
#endif
