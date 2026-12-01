#if canImport(Darwin)
import CSQLite
import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

private func succeeded(_ operation: @Sendable () async throws -> Void) async -> Bool {
    do {
        try await operation()
        return true
    } catch {
        return false
    }
}

struct HostDirectoryStoreTests {
    @Test func conversationCreateCanAbortOnlyBeforeStartIntentAndNeverFromUnknown() async throws {
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (store, runtime) = try await f.activeStore()
        let allocation = try await f.reserveCreate(store: store, runtime: runtime, surface: .conversation)
        try await store.abortConversationCreateBeforeStart(allocation)
        try await store.abortConversationCreateBeforeStart(allocation)
        #expect(try await store.capacityCount() == 0)
        let uncertain = try await f.reserveCreate(store: store, runtime: runtime, surface: .conversation)
        try await store.recordAllocationOutcome(id: uncertain.id, outcome: .unknown)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) { try await store.abortConversationCreateBeforeStart(uncertain) }
        await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) { try await store.recordAllocationOutcome(id: uncertain.id, outcome: .ended) }
        #expect(try await store.capacityCount() == 1)
    }
    @Test func surfaceReplacementCASReplayAndOverlapCapacityAreDurable() async throws {
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (store, runtime) = try await f.activeStore()
        let (source, allocation) = try await f.startedRoute(store: store, runtime: runtime)
        try await store.publishExecutingGeneration(source.current.host, build: runtime.key)
        let request = try f.surfaceRequest(route: source, build: runtime.key)
        let prepared = try f.surfacePrepared(request)
        try await store.reserveSurfaceReplacement(request)
        try await store.reserveSurfaceReplacement(request)
        #expect(try await store.route(source.recordID) == source)
        #expect(try await store.capacityCount() == 2)
        let second = try f.store()
        let changedFingerprint = try HostSurfaceReplacementRequest(id: request.id, build: request.build,
            source: request.source, sourceContext: request.sourceContext, sourceSurface: request.sourceSurface,
            destination: request.destination, replacementID: request.replacementID,
            requestFingerprint: String(repeating: "b", count: 64))
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await second.reserveSurfaceReplacement(changedFingerprint)
        }
        #expect(try await store.recordSurfaceReplacementStartIntent(request) == .execute)
        #expect(try await second.recordSurfaceReplacementStartIntent(request) == .retainedUnknown)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await store.abortSurfaceReplacement(request, cleanup: .notStarted)
        }
        try await store.recordSurfaceReplacementPrepared(request, prepared: prepared)
        #expect(try await second.route(source.recordID) == source)
        async let firstCommit = store.commitSurfaceReplacement(request, sourceContext: request.sourceContext)
        async let secondCommit = second.commitSurfaceReplacement(request, sourceContext: request.sourceContext)
        let (next, replay) = try await (firstCommit, secondCommit)
        #expect(next == replay)
        #expect(next.current.terminalID == request.replacementID && next.revision == 2)
        #expect(try f.scalarSQL("SELECT count(*) FROM attempts") == 1)
        #expect(try await second.capacityCount() == 2)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await second.abortSurfaceReplacement(request, cleanup: .notStarted)
        }
        let end = HostOrdinaryEndFact(recordID: source.recordID, operationID: allocation.id, terminal: source.current)
        try await second.completeSurfaceReplacement(request, cleanup: .pty(end))
        try await store.completeSurfaceReplacement(request, cleanup: .pty(end))
        #expect(try await store.capacityCount() == 1)
        #expect(try await store.surfaceReplacement(request.id)?.phase == .completed)
    }

    @Test func surfaceReplacementExcludesEndOtherOperationsAndStaleContext() async throws {
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (store, runtime) = try await f.activeStore()
        let (source, _) = try await f.startedRoute(store: store, runtime: runtime)
        try await store.publishExecutingGeneration(source.current.host, build: runtime.key)
        let request = try f.surfaceRequest(route: source, build: runtime.key)
        try await store.reserveSurfaceReplacement(request)
        let second = try f.store()
        await #expect(throws: (any Error).self) {
            try await second.recordAttemptEndIntent(recordID: source.recordID,
                                                      terminalID: source.current.terminalID, host: source.current.host)
        }
        await #expect(throws: (any Error).self) {
            try await second.reserveSurfaceReplacement(f.surfaceRequest(route: source, build: runtime.key))
        }
        try await store.recordSurfaceReplacementStartIntent(request)
        try await store.recordSurfaceReplacementPrepared(request, prepared: f.surfacePrepared(request))
        let changed = HostRecreateContext(recordID: source.recordID, metadata: request.sourceContext.metadata,
                                           restoration: request.sourceContext.restoration,
                                           sourceRevision: request.sourceContext.sourceRevision + 1)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await second.commitSurfaceReplacement(request, sourceContext: changed)
        }
        #expect(try await store.route(source.recordID) == source)
        try await store.publishExecutingGeneration(HostReference(hostID: runtime.hostID, generation: UUID()), build: runtime.key)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await second.commitSurfaceReplacement(request, sourceContext: request.sourceContext)
        }
    }

    @Test func surfaceReservationRefusesExistingEndAndHoldsFullCapacity() async throws {
        let f = try HostDirectoryFixture(); defer { f.remove() }
        let (store, runtime) = try await f.activeStore()
        let (source, _) = try await f.startedRoute(store: store, runtime: runtime)
        try await store.publishExecutingGeneration(source.current.host, build: runtime.key)
        try await store.recordAttemptEndIntent(recordID: source.recordID,
                                                terminalID: source.current.terminalID, host: source.current.host)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await store.reserveSurfaceReplacement(f.surfaceRequest(route: source, build: runtime.key))
        }
        let (other, _) = try await f.startedRoute(store: store, runtime: runtime, generation: source.current.host.generation)
        for _ in 2..<32 { _ = try await f.reserveCreate(store: store, runtime: runtime) }
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            try await store.reserveSurfaceReplacement(f.surfaceRequest(route: other, build: runtime.key))
        }
        #expect(try await store.route(other.recordID) == other)
    }
    @Test func schemaSevenRejectsMislabelledDirectoryWithoutMutation() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do { _ = try fixture.store() }
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 7)
        try fixture.executeSQL("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA user_version=6")
        let before = try Data(contentsOf: fixture.databaseURL)
        #expect(throws: HostLifecycleIssue.incompatibleSchema) { try fixture.store() }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 6)
    }

    @Test func firstPublicationCanRetryAfterAnInterruptionWithoutClaimingScratchData() async throws {
        enum Interrupted: Error, Equatable { case beforePublication }
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let root = fixture.root, authority = fixture.databaseURL
        let abandoned = root.appendingPathComponent(".directory-bootstrap-\(UUID().uuidString)")
        let abandonedDatabase = abandoned.appendingPathComponent(authority.lastPathComponent)
        #expect(throws: Interrupted.beforePublication) {
            try HostDirectoryStore(directory: root, create: true, verifiedFreshNamespace: false,
                                   beforeFirstPublication: { scratch in
                #expect(!FileManager.default.fileExists(atPath: authority.path))
                #expect(try !HostDirectoryStore.hasNonBootstrapEntries(in: root))
                // Model a kill by preserving the committed scratch bytes past the opener's defer.
                try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.moveItem(at: scratch.appendingPathComponent(authority.lastPathComponent),
                                                 to: abandonedDatabase)
                throw Interrupted.beforePublication
            })
        }
        #expect(!FileManager.default.fileExists(atPath: authority.path))
        #expect(try !HostDirectoryStore.hasNonBootstrapEntries(in: root))
        let abandonedBytes = try Data(contentsOf: abandonedDatabase)
        let restarted = try HostDirectoryStore(directory: root)
        #expect(!restarted.supportsSurfaceLifecycle)
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 6)
        #expect(try await restarted.snapshot().runtimes.isEmpty)
        #expect(try HostDirectoryStore(directory: root, create: false).managedSessionLayout == .compatibility)
        #expect(try Data(contentsOf: abandonedDatabase) == abandonedBytes)
    }

    @Test func firstPublicationNeverClaimsAnExistingEmptyAuthorityFile() throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        try Data().write(to: fixture.databaseURL)
        try fixture.setDatabaseMode()
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            try HostDirectoryStore(directory: fixture.root, create: true, verifiedFreshNamespace: true)
        }
        #expect(try Data(contentsOf: fixture.databaseURL).isEmpty)
    }

    @Test func schemaSixReconnectSeesTheOriginalWritersRouteAndCapacityCommit() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let runtime = try await fixture.activeStore().1
        // Only the changed DDL differs from main's schema 6. Use main's old operations shape.
        try fixture.executeSQL("""
            DROP TRIGGER surface_end_fence; DROP TRIGGER surface_maintenance_fence;
            DROP TABLE surface_replacements; DROP TABLE conversation_stops;
            DROP TABLE operations;
            CREATE TABLE IF NOT EXISTS operations (
                id TEXT PRIMARY KEY,
                record_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                ownership INTEGER NOT NULL,
                state TEXT NOT NULL,
                counted INTEGER NOT NULL,
                started INTEGER NOT NULL,
                terminal_id TEXT,
                build TEXT,
                activation_revision INTEGER,
                outcome_host_id TEXT,
                outcome_generation TEXT,
                committed INTEGER NOT NULL
            );
            CREATE UNIQUE INDEX operations_owner ON operations(record_id) WHERE ownership = 1;
            CREATE UNIQUE INDEX operations_terminal ON operations(terminal_id) WHERE terminal_id IS NOT NULL;
            CREATE INDEX operations_capacity ON operations(counted, state);
            PRAGMA user_version=6;
            """)
        let id = UUID(), record = SessionRecordID(), terminal = TerminalSessionID(), generation = UUID()
        let writer = try fixture.beginInterruptedWrite("""
            INSERT INTO operations(id, record_id, kind, ownership, state, counted, started, terminal_id,
                build, activation_revision, outcome_host_id, outcome_generation, committed)
            VALUES('\(id)', '\(record.rawValue)', 'create', 0, 'live', 1, 1, '\(terminal.rawValue)',
                '\(runtime.key.rawValue)', 1, '\(runtime.hostID)', '\(generation)', 1);
            INSERT INTO routes VALUES('\(record.rawValue)', '\(runtime.hostID)', '\(generation)', '\(terminal.rawValue)', 1);
            """)
        defer { fixture.rollbackAndClose(writer) }
        let reconnected = try fixture.store()
        #expect(try await reconnected.route(record) == nil)
        #expect(sqlite3_exec(writer, "COMMIT", nil, nil, nil) == SQLITE_OK)
        let route = try #require(try await reconnected.route(record))
        #expect(route.current == fixture.reference(hostID: runtime.hostID, generation: generation, terminalID: terminal))
        for _ in 1..<32 { _ = try await fixture.reserveCreate(store: reconnected, runtime: runtime, surface: .tui) }
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            try await fixture.reserveCreate(store: reconnected, runtime: runtime)
        }
        let unsupported = try await fixture.allocation(store: reconnected, runtime: runtime)
        await #expect(throws: HostLifecycleIssue.unsupported) {
            try await reconnected.reserveCreate(unsupported, surface: .conversation)
        }
        #expect(try await reconnected.allocation(id: unsupported.id) == nil)
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 6)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM operations WHERE counted = 1") == 32)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM pragma_table_info('operations') WHERE name = 'surface'") == 0)
    }
    @Test func registrationIsPrivatePersistentAndOwnerBound() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let build = try fixture.key()
        let runtime = fixture.runtime(key: build)
        try await store.register(runtime)
        let snapshot = try await store.snapshot()
        #expect(snapshot.revision == 0)
        #expect(snapshot.active == nil)
        #expect(snapshot.maintenanceID == nil)
        #expect(snapshot.runtimes == [runtime])
        try await store.register(runtime)
        #expect(try await store.snapshot().runtimes == [runtime])

        let reopened = try fixture.store()
        #expect(try await reopened.snapshot().runtimes == [runtime])
        #expect(try await store.snapshot().revision == 0)

        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.register(fixture.runtime(key: build))
        }
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.register(fixture.runtime(key: build, namespace: HostDeploymentNamespace.development))
        }
    }

    @Test func registrationRejectsForeignNamespaceAndUnsafeBundlePath() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let build = try fixture.key()
        await #expect(throws: HostLifecycleIssue.unsupported) {
            try await store.register(fixture.runtime(key: build, namespace: "org.example.foreign"))
        }
        for path in ["/absolute.app", "Runtimes/../Escape.app", "Runtimes//Empty.app", ""] {
            let runtime = HostRuntimeRecord(key: build, hostID: UUID(), namespace: fixture.namespace,
                                            bundleRelativePath: path, phase: .ready)
            await #expect(throws: HostLifecycleIssue.invalidRuntime) {
                try await store.register(runtime)
            }
        }
        #expect(try await store.snapshot().runtimes.isEmpty)
    }

    @Test func activationRaceAcrossIndependentConnectionsHasOneWinner() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let first = try fixture.store(), second = try fixture.store()
        let firstKey = try fixture.key(), secondKey = try fixture.key()
        let firstRuntime = fixture.runtime(key: firstKey), secondRuntime = fixture.runtime(key: secondKey)
        try await first.register(firstRuntime)
        try await second.register(secondRuntime)
        let firstOrder = fixture.order(major: 1, minor: 0, patch: 0, build: 1)
        let secondOrder = fixture.order(major: 1, minor: 0, patch: 0, build: 2)
        async let a = succeeded {
            try await first.activate(firstKey, order: firstOrder, expectedRevision: 0, explicit: true)
        }
        async let b = succeeded {
            try await second.activate(secondKey, order: secondOrder, expectedRevision: 0, explicit: true)
        }
        let successes = [await a, await b].filter { $0 }.count
        #expect(successes == 1)
        let snapshot = try await first.snapshot()
        #expect(snapshot.revision == 1)
        #expect([firstKey, secondKey].contains(try #require(snapshot.active)))
    }

    @Test func numericDistributionOrderPromotesOnlyWithinOneChannel() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, olderRuntime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 9, build: 9)
        )
        let newerKey = try fixture.key()
        let newerRuntime = fixture.runtime(key: newerKey)
        try await store.register(newerRuntime)
        var revision = try await store.snapshot().revision
        try await store.activate(newerKey, order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                 expectedRevision: revision, explicit: false)
        let snapshot = try await store.snapshot()
        #expect(snapshot.active == newerKey)
        #expect(snapshot.runtimes.first { $0.key == olderRuntime.key }?.phase == .draining)
        #expect(snapshot.runtimes.first { $0.key == newerKey }?.phase == .active)

        let equalKey = try fixture.key()
        try await store.register(fixture.runtime(key: equalKey))
        revision = snapshot.revision
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await store.activate(equalKey, order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                     expectedRevision: revision, explicit: false)
        }
        #expect(try await store.snapshot().active == newerKey)

        let olderKey = try fixture.key()
        try await store.register(fixture.runtime(key: olderKey))
        await #expect(throws: HostLifecycleIssue.unsupported) {
            try await store.activate(olderKey, order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 8, build: 0),
                                     expectedRevision: revision, explicit: false)
        }
        #expect(try await store.snapshot().active == newerKey)

        let otherChannelKey = try fixture.key()
        try await store.register(fixture.runtime(key: otherChannelKey))
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await store.activate(otherChannelKey, order: fixture.order(channel: "beta", major: 9, minor: 0, patch: 0, build: 0),
                                     expectedRevision: revision, explicit: false)
        }
        #expect(try await store.snapshot().active == newerKey)
    }

    @Test func missingOrConflictingOrderNeedsExplicitSelection() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 9, build: 9)
        )
        let candidateKey = try fixture.key()
        try await store.register(fixture.runtime(key: candidateKey))
        let revision = try await store.snapshot().revision
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await store.activate(candidateKey, order: nil, expectedRevision: revision, explicit: false)
        }
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await store.activate(candidateKey,
                                     order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 9, build: 9),
                                     expectedRevision: revision, explicit: false)
        }
        #expect(try await store.snapshot().active == runtime.key)
        try await store.activate(candidateKey,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 9, build: 9),
                                 expectedRevision: revision, explicit: true)
        #expect(try await store.snapshot().active == candidateKey)

        let newerKey = try fixture.key()
        try await store.register(fixture.runtime(key: newerKey))
        try await store.activate(newerKey,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                 expectedRevision: try await store.snapshot().revision, explicit: false)
        #expect(try await store.snapshot().active == newerKey)
    }

    @Test func sameKeyHigherDesktopOrderDoesNotDrainOrRestart() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 9, build: 9)
        )
        let before = try await store.snapshot()
        try await store.activate(runtime.key,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                 expectedRevision: before.revision, explicit: false)
        let after = try await store.snapshot()
        #expect(after.active == runtime.key)
        #expect(after.revision == before.revision + 1)
        #expect(after.runtimes == before.runtimes)

        // A different key with the same now-accepted tuple is conflicting, not a
        // new automatic promotion. A later newer tuple still promotes.
        let conflictKey = try fixture.key()
        try await store.register(fixture.runtime(key: conflictKey))
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await store.activate(conflictKey,
                                     order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                     expectedRevision: after.revision, explicit: false)
        }
        let nextKey = try fixture.key()
        try await store.register(fixture.runtime(key: nextKey))
        try await store.activate(nextKey,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 11, build: 0),
                                 expectedRevision: after.revision, explicit: false)
        #expect(try await store.snapshot().active == nextKey)
    }

    @Test func createReservationRaceAcrossIndependentConnectionsHasOneOwner() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, runtime) = try await fixture.activeStore()
        let second = try fixture.store()
        let record = SessionRecordID()
        let revision = try await first.snapshot().revision
        let firstAllocation = HostAllocation(id: UUID(), recordID: record, terminalID: TerminalSessionID(),
                                             build: runtime.key, activationRevision: revision)
        let secondAllocation = HostAllocation(id: UUID(), recordID: record, terminalID: TerminalSessionID(),
                                              build: runtime.key, activationRevision: revision)
        async let a = succeeded { try await first.reserveCreate(firstAllocation) }
        async let b = succeeded { try await second.reserveCreate(secondAllocation) }
        #expect([await a, await b].filter { $0 }.count == 1)
        #expect(try await first.route(record) == nil)
    }

    @Test func capacityIsGlobalAndUncertainReservationsStayCounted() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore()
        var allocations: [HostAllocation] = []
        for _ in 0..<32 {
            allocations.append(try await fixture.reserveCreate(store: store, runtime: runtime))
        }
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: store, runtime: runtime)
        }
        let started = fixture.reference(hostID: runtime.hostID, terminalID: allocations[2].terminalID)
        try await store.recordAllocationOutcome(id: allocations[2].id, outcome: .started(started))
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: store, runtime: runtime)
        }
        try await store.recordAllocationOutcome(id: allocations[0].id, outcome: .unknown)
        let reopened = try fixture.store()
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: reopened, runtime: runtime)
        }
        try await store.recordAllocationOutcome(id: allocations[1].id, outcome: .ended)
        let replacement = try await fixture.reserveCreate(store: store, runtime: runtime)
        try await store.recordAllocationOutcome(id: replacement.id, outcome: .ended)
        _ = try await fixture.reserveCreate(store: store, runtime: runtime)
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: store, runtime: runtime)
        }
    }

    @Test func sourceEndedUpgradeTransfersItsCapacitySlotWithoutAThirtyThirdAttempt() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let sourceRoute = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        for _ in 0..<31 {
            _ = try await fixture.reserveCreate(store: store, runtime: sourceRuntime)
        }
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: store, runtime: sourceRuntime)
        }

        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let plan = fixture.upgradePlan(route: sourceRoute.route, target: targetKey)
        try await store.reserveUpgrade(plan)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource, source: plan.route.current,
                                                  target: nil, issue: nil), expected: .prepared)
        try await store.recordSourceEnd(fixture.sourceEnd(plan: plan))
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: store, runtime: sourceRuntime)
        }
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded, source: plan.route.current,
                                                  target: nil, issue: nil), expected: .endingSource)
        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .importingTarget, source: plan.route.current,
                                                  target: target, issue: nil), expected: .sourceEnded)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .startingTarget, source: plan.route.current,
                                                  target: target, issue: nil), expected: .importingTarget)
        let targetRoute = HostRecordRoute(recordID: sourceRoute.route.recordID, current: target,
                                          revision: sourceRoute.route.revision + 1)
        try await store.commitRoute(targetRoute, operationID: plan.id)
        #expect(try await store.route(sourceRoute.route.recordID) == targetRoute)
        #expect((try await store.upgrade(plan.id))?.phase == .committed)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM attempts WHERE record_id = '\(sourceRoute.route.recordID.rawValue.uuidString)'") == 1)

        // The moved slot is counted for the target, and the source is not counted
        // a second time: the directory is still full until the target ends.
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: store, runtime: sourceRuntime)
        }
        try await store.recordAllocationOutcome(id: plan.id, outcome: .ended)
        _ = try await fixture.reserveCreate(store: store, runtime: sourceRuntime)
    }

    @Test func upgradeReservationRaceAcrossIndependentConnectionsHasOneOwner() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, sourceRuntime) = try await fixture.activeStore()
        let sourceRoute = try await fixture.startedRoute(store: first, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        try await first.register(fixture.runtime(key: targetKey))
        let second = try fixture.store()
        let firstPlan = fixture.upgradePlan(route: sourceRoute.route, target: targetKey)
        let secondPlan = fixture.upgradePlan(route: sourceRoute.route, target: targetKey)
        async let a = succeeded { try await first.reserveUpgrade(firstPlan) }
        async let b = succeeded { try await second.reserveUpgrade(secondPlan) }
        #expect([await a, await b].filter { $0 }.count == 1)
    }

    @Test func sourceEndReceiptRequiresTheExactCurrentRouteAndIsIdempotent() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let sourceRoute = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        try await store.register(fixture.runtime(key: targetKey))
        let plan = fixture.upgradePlan(route: sourceRoute.route, target: targetKey)
        try await store.reserveUpgrade(plan)

        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.recordSourceEnd(fixture.sourceEnd(plan: plan))
        }
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource, source: plan.route.current,
                                                  target: nil, issue: nil), expected: .prepared)
        let wrongOwner = HostSourceEndReceipt(
            operationID: plan.id,
            source: fixture.reference(hostID: UUID(), terminalID: plan.route.current.terminalID),
            context: plan.context
        )
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.recordSourceEnd(wrongOwner)
        }
        let staleContext = HostRecreateContext(recordID: plan.route.recordID, metadata: plan.context.metadata,
                                               restoration: plan.context.restoration,
                                               sourceRevision: plan.route.revision + 1)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.recordSourceEnd(HostSourceEndReceipt(operationID: plan.id, source: plan.route.current,
                                                                 context: staleContext))
        }
        #expect(try await store.sourceEnd(operationID: plan.id) == nil)

        let receipt = fixture.sourceEnd(plan: plan)
        try await store.recordSourceEnd(receipt)
        #expect(try await store.sourceEnd(operationID: plan.id) == receipt)
        #expect(try await fixture.store().sourceEnd(operationID: plan.id) == receipt)
        try await store.recordSourceEnd(receipt)
        #expect(try await store.sourceEnd(operationID: plan.id) == receipt)

        let conflicting = HostSourceEndReceipt(
            operationID: plan.id, source: plan.route.current,
            context: HostRecreateContext(recordID: plan.route.recordID,
                                         metadata: SessionMetadata(customName: "Different"),
                                         restoration: plan.context.restoration,
                                         sourceRevision: plan.route.revision)
        )
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.recordSourceEnd(conflicting)
        }
        #expect(try await store.sourceEnd(operationID: plan.id) == receipt)

        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded, source: plan.route.current,
                                                  target: nil, issue: nil), expected: .endingSource)
        #expect((try await store.upgrade(plan.id))?.phase == .sourceEnded)
    }

    @Test func upgradeTransitionsAreCompareAndSwapAndRejectInvalidOwnership() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let sourceRoute = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let plan = fixture.upgradePlan(route: sourceRoute.route, target: targetKey)
        try await store.reserveUpgrade(plan)

        await #expect(throws: HostLifecycleIssue.unsupported) {
            try await store.advance(HostUpgradeStatus(id: plan.id, phase: .startingTarget,
                                                      source: plan.route.current, target: nil, issue: nil),
                                    expected: .prepared)
        }
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .prepared)
        // A duplicate observer that observed the same exact source operation at
        // the same phase is progress, not an invalid endingSource -> endingSource
        // transition.
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .endingSource)
        #expect((try await store.upgrade(plan.id))?.phase == .endingSource)
        // A same-phase observation is only a no-op when the full status matches.
        // A nil CURRENT target cannot be replaced by a supplied target, and a
        // changed issue is not progress either. Neither failure may rewrite the
        // row, release ownership or change capacity accounting.
        let suppliedTarget = fixture.reference(hostID: targetRuntime.hostID,
                                               terminalID: TerminalSessionID())
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                      source: plan.route.current,
                                                      target: suppliedTarget, issue: nil),
                                    expected: .endingSource)
        }
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                      source: plan.route.current,
                                                      target: nil, issue: .staleReview),
                                    expected: .endingSource)
        }
        #expect((try await store.upgrade(plan.id))?.phase == .endingSource)
        #expect((try await store.upgrade(plan.id))?.target == nil)
        #expect(try fixture.scalarSQL(
            "SELECT counted FROM operations WHERE id = '\(plan.id.uuidString)'") == 0)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM operations WHERE counted = 1 AND state IN ('pending','live','unknown','sourceEnded')") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT ownership FROM operations WHERE id = '\(plan.id.uuidString)'") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM upgrades WHERE id = '\(plan.id.uuidString)'") == 1)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                                      source: plan.route.current, target: nil, issue: nil),
                                    expected: .prepared)
        }
        await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                                      source: plan.route.current, target: nil, issue: nil),
                                    expected: .endingSource)
        }
        #expect((try await store.upgrade(plan.id))?.phase == .endingSource)
        try await store.recordSourceEnd(fixture.sourceEnd(plan: plan))
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .endingSource)
        await #expect(throws: HostLifecycleIssue.unsupported) {
            try await store.advance(HostUpgradeStatus(id: plan.id, phase: .committed,
                                                      source: plan.route.current, target: nil, issue: nil),
                                    expected: .sourceEnded)
        }
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .importingTarget,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .sourceEnded)
        let wrongTarget = fixture.reference(hostID: UUID(), terminalID: TerminalSessionID())
        await #expect(throws: HostLifecycleIssue.invalidRuntime) {
            try await store.advance(HostUpgradeStatus(id: plan.id, phase: .startingTarget,
                                                      source: plan.route.current, target: wrongTarget, issue: nil),
                                    expected: .importingTarget)
        }
        #expect((try await store.upgrade(plan.id))?.phase == .importingTarget)
        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .startingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .importingTarget)
        #expect((try await store.upgrade(plan.id))?.target == target)
    }

    @Test func reviewedRecoveryIsDistinctAndCommitsTheTargetRoute() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let sourceRoute = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let review = fixture.review(route: sourceRoute.route)
        try await store.reserveRecovery(review)
        #expect(try await store.upgrade(review.id) == nil)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM reviews WHERE id = '\(review.id.uuidString)'") == 1)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.reserveRecovery(fixture.review(
                route: sourceRoute.route,
                reason: .interrupted
            ))
        }
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        let route = HostRecordRoute(recordID: sourceRoute.route.recordID, current: target,
                                    revision: sourceRoute.route.revision + 1)
        try await store.commitRoute(route, operationID: review.id)
        #expect(try await store.route(sourceRoute.route.recordID) == route)

        let anotherFixture = try HostDirectoryFixture(); defer { anotherFixture.remove() }
        let (anotherStore, anotherRuntime) = try await anotherFixture.activeStore()
        let anotherRoute = try await anotherFixture.startedRoute(store: anotherStore, runtime: anotherRuntime)
        let wrongReview = HostRecoveryReview(
            id: UUID(), route: anotherRoute.route, context: anotherFixture.context(route: anotherRoute.route),
            observedOwner: HostReference(hostID: UUID(), generation: UUID()), reason: .interrupted
        )
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await anotherStore.reserveRecovery(wrongReview)
        }
        let staleRoute = HostRecordRoute(recordID: anotherRoute.route.recordID,
                                         current: anotherRoute.route.current,
                                         revision: anotherRoute.route.revision + 1)
        let staleReview = HostRecoveryReview(
            id: UUID(), route: staleRoute,
            context: anotherFixture.context(route: anotherRoute.route),
            observedOwner: anotherRoute.route.current.host, reason: .interrupted
        )
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await anotherStore.reserveRecovery(staleReview)
        }
    }

    @Test func retirementUsesRevisionCompareAndSwapAndKeepsReceipt() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, activeRuntime) = try await fixture.activeStore()
        let activeReference = HostReference(hostID: activeRuntime.hostID, generation: UUID())
        let initial = try await store.snapshot()
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.beginRetirement(activeReference, expectedRevision: initial.revision)
        }
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.beginRetirement(activeReference, expectedRevision: initial.revision + 1)
        }
        let unchanged = try await store.snapshot()
        #expect(unchanged.runtimes.map(\.key) == [activeRuntime.key])
        #expect(unchanged.runtimes.first?.phase == .active)

        let drainingKey = try fixture.key()
        let drainingRuntime = fixture.runtime(key: drainingKey, phase: .draining)
        try await store.register(drainingRuntime)
        let drainingReference = HostReference(hostID: drainingRuntime.hostID, generation: UUID())
        let before = try await store.snapshot()
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.beginRetirement(drainingReference, expectedRevision: before.revision + 1)
        }
        try await store.beginRetirement(drainingReference, expectedRevision: before.revision)
        let began = try await store.snapshot()
        #expect(began.runtimes.first { $0.key == drainingKey }?.phase == .retiring)
        #expect(began.revision == before.revision + 1)
        #expect(try await store.retirement(drainingReference) == nil)

        let staleReceipt = HostRetirementReceipt(host: drainingReference, directoryRevision: before.revision)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.finishRetirement(staleReceipt)
        }
        #expect(try await store.snapshot().runtimes.first { $0.key == drainingKey }?.phase == .retiring)
        let receipt = HostRetirementReceipt(host: drainingReference, directoryRevision: began.revision)
        try await store.finishRetirement(receipt)
        let finished = try await store.snapshot()
        #expect(finished.runtimes.first { $0.key == drainingKey }?.phase == .retired)
        #expect(try await store.retirement(drainingReference) == receipt)
        #expect(try await fixture.store().retirement(drainingReference) == receipt)
        #expect(try await store.snapshot().revision == began.revision + 1)
    }

    @Test func retirementRejectsAnOwnerWithReservedCapacity() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, firstRuntime) = try await fixture.activeStore()
        let started = try await fixture.startedRoute(store: store, runtime: firstRuntime)
        let secondKey = try fixture.key()
        try await store.register(fixture.runtime(key: secondKey))
        try await store.activate(secondKey, order: fixture.order(major: 1, minor: 0, patch: 0, build: 2),
                                 expectedRevision: try await store.snapshot().revision, explicit: false)
        let firstReference = HostReference(hostID: firstRuntime.hostID, generation: started.route.current.host.generation)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.beginRetirement(firstReference, expectedRevision: try await store.snapshot().revision)
        }
        try await store.recordAllocationOutcome(id: started.allocation.id, outcome: .ended)
        try await store.beginRetirement(firstReference, expectedRevision: try await store.snapshot().revision)
        #expect(try await store.snapshot().runtimes.first { $0.key == firstRuntime.key }?.phase == .retiring)
    }

    @Test func allocationOutcomeRejectsWrongOwnerAndInvalidRegressions() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore()
        let secondKey = try fixture.key()
        let secondRuntime = fixture.runtime(key: secondKey, phase: .draining)
        try await store.register(secondRuntime)
        let allocation = try await fixture.reserveCreate(store: store, runtime: runtime)
        let wrongTerminal = fixture.reference(hostID: runtime.hostID, terminalID: TerminalSessionID())
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(wrongTerminal))
        }
        let wrongHost = fixture.reference(hostID: secondRuntime.hostID, terminalID: allocation.terminalID)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(wrongHost))
        }
        let correct = fixture.reference(hostID: runtime.hostID, terminalID: allocation.terminalID)
        try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(correct))
        try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(correct))
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.recordAllocationOutcome(id: allocation.id, outcome: .unknown)
        }
        try await store.recordAllocationOutcome(id: allocation.id, outcome: .ended)
        try await store.recordAllocationOutcome(id: allocation.id, outcome: .ended)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(correct))
        }
    }

    @Test func createOperationDeduplicatesByIDButNotRecord() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore()
        let allocation = try await fixture.reserveCreate(store: store, runtime: runtime)
        try await store.reserveCreate(allocation)
        let otherRecord = HostAllocation(id: allocation.id, recordID: SessionRecordID(),
                                         terminalID: TerminalSessionID(), build: runtime.key,
                                         activationRevision: allocation.activationRevision)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.reserveCreate(otherRecord)
        }
        let duplicateRecord = HostAllocation(id: UUID(), recordID: allocation.recordID,
                                             terminalID: TerminalSessionID(), build: runtime.key,
                                             activationRevision: allocation.activationRevision)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.reserveCreate(duplicateRecord)
        }
    }

    @Test func outOfRangeRevisionsFailBeforeMutation() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore()
        let before = try await store.snapshot()
        await #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            try await store.activate(runtime.key, order: nil, expectedRevision: .max, explicit: true)
        }
        let oversized = HostAllocation(id: UUID(), recordID: SessionRecordID(), terminalID: TerminalSessionID(),
                                       build: runtime.key, activationRevision: .max)
        await #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            try await store.reserveCreate(oversized)
        }
        let allocation = try await fixture.reserveCreate(store: store, runtime: runtime)
        let reference = fixture.reference(hostID: runtime.hostID, terminalID: allocation.terminalID)
        try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(reference))
        let oversizedRoute = HostRecordRoute(recordID: allocation.recordID, current: reference, revision: .max)
        await #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            try await store.commitRoute(oversizedRoute, operationID: allocation.id)
        }
        #expect(try await store.route(allocation.recordID) == nil)
        let drainingKey = try fixture.key()
        let draining = fixture.runtime(key: drainingKey, phase: .draining)
        try await store.register(draining)
        await #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            try await store.beginRetirement(HostReference(hostID: draining.hostID, generation: UUID()),
                                            expectedRevision: .max)
        }
        #expect(try await store.snapshot().revision == before.revision)
    }

    @Test func routeCommitChecksRevisionGapsAndAttemptIdentity() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore()
        let allocation = try await fixture.reserveCreate(store: store, runtime: runtime)
        let reference = fixture.reference(hostID: runtime.hostID, terminalID: allocation.terminalID)
        try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(reference))
        let gap = HostRecordRoute(recordID: allocation.recordID, current: reference, revision: 2)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.commitRoute(gap, operationID: allocation.id)
        }
        let wrongTerminal = HostRecordRoute(
            recordID: allocation.recordID,
            current: fixture.reference(hostID: runtime.hostID, terminalID: TerminalSessionID()),
            revision: 1
        )
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.commitRoute(wrongTerminal, operationID: allocation.id)
        }
        let route = HostRecordRoute(recordID: allocation.recordID, current: reference, revision: 1)
        let activationRevision = try await store.snapshot().revision
        try await store.commitRoute(route, operationID: allocation.id)
        #expect(try await store.route(allocation.recordID) == route)
        #expect(try await store.snapshot().revision == activationRevision)
        try await store.commitRoute(route, operationID: allocation.id)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.commitRoute(HostRecordRoute(recordID: allocation.recordID, current: reference, revision: 2),
                                        operationID: allocation.id)
        }
    }

    @Test func finishRetirementRejectsWorkAddedAfterBegin() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, firstRuntime) = try await fixture.activeStore()
        let started = try await fixture.startedRoute(store: store, runtime: firstRuntime)
        try await store.recordAllocationOutcome(id: started.allocation.id, outcome: .ended)
        let secondKey = try fixture.key()
        try await store.register(fixture.runtime(key: secondKey))
        try await store.activate(secondKey, order: fixture.order(major: 1, minor: 0, patch: 0, build: 2),
                                 expectedRevision: try await store.snapshot().revision, explicit: false)
        let firstReference = HostReference(hostID: firstRuntime.hostID, generation: started.route.current.host.generation)
        try await store.beginRetirement(firstReference, expectedRevision: try await store.snapshot().revision)
        let plan = fixture.upgradePlan(route: started.route, target: secondKey)
        try await store.reserveUpgrade(plan)
        let receipt = HostRetirementReceipt(host: firstReference,
                                            directoryRevision: try await store.snapshot().revision)
        await #expect(throws: HostLifecycleIssue.cleanupIncomplete) {
            try await store.finishRetirement(receipt)
        }
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .cancelled, source: plan.route.current,
                                                  target: nil, issue: nil), expected: .prepared)
        try await store.finishRetirement(receipt)
        #expect(try await store.retirement(firstReference) == receipt)
    }

    @Test func unknownOrIncompleteSchemaFailsClosedBeforeWrites() throws {
        let unknown = try HostDirectoryFixture(); defer { unknown.remove() }
        try unknown.executeSQL("CREATE TABLE unrelated(value TEXT); PRAGMA user_version=999")
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: unknown.root)
        }
        #expect(try unknown.scalarSQL("PRAGMA user_version") == 999)

        let incomplete = try HostDirectoryFixture(); defer { incomplete.remove() }
        try incomplete.executeSQL("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL); PRAGMA user_version=1")
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: incomplete.root)
        }

        let sentinel = try HostDirectoryFixture(); defer { sentinel.remove() }
        try sentinel.executeSQL("PRAGMA user_version=2147483647")
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: sentinel.root)
        }
    }

    @Test func substitutedDatabasePathFailsClosedWithoutMutation() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let firstKey = try fixture.key()
        try await store.register(fixture.runtime(key: firstKey))
        let outside = fixture.root.appendingPathComponent("outside.sqlite")
        try Data().write(to: outside)
        try FileManager.default.removeItem(at: fixture.databaseURL)
        try FileManager.default.createSymbolicLink(at: fixture.databaseURL, withDestinationURL: outside)
        await #expect(throws: HostLifecycleIssue.storageUnavailable) {
            try await store.register(fixture.runtime(key: try fixture.key()))
        }

        let hardlink = try HostDirectoryFixture(); defer { hardlink.remove() }
        let hardlinkStore = try hardlink.store()
        let build = try hardlink.key()
        try await hardlinkStore.register(hardlink.runtime(key: build))
        let secondLink = hardlink.root.appendingPathComponent("second-link.sqlite")
        try FileManager.default.linkItem(at: hardlink.databaseURL, to: secondLink)
        await #expect(throws: HostLifecycleIssue.storageUnavailable) {
            try await hardlinkStore.register(hardlink.runtime(key: try hardlink.key()))
        }
        try FileManager.default.removeItem(at: secondLink)
        let reopened = try hardlink.store()
        #expect(try await reopened.snapshot().runtimes.map(\.key) == [build])
    }

    @Test func substitutedDirectoryFailsClosedWithoutMutation() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let build = try fixture.key()
        try await store.register(fixture.runtime(key: build))
        let moved = fixture.root.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: fixture.root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        await #expect(throws: HostLifecycleIssue.storageUnavailable) {
            try await store.register(fixture.runtime(key: try fixture.key()))
        }
    }

    @Test func uncommittedWriterIsInvisibleAndTheStoreRetries() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore()
        let uncommittedKey = try fixture.key()
        let sql = """
            INSERT INTO runtimes(key, host_id, namespace, bundle_relative_path, phase)
            VALUES('\(uncommittedKey.rawValue)', '\(UUID().uuidString)', '\(fixture.namespace)', 'Runtimes/uncommitted.app', 'ready')
            """
        let writer = try fixture.beginInterruptedWrite(sql)
        await #expect(throws: HostLifecycleIssue.storageUnavailable) {
            try await store.register(fixture.runtime(key: try fixture.key()))
        }
        fixture.rollbackAndClose(writer)
        #expect(try await store.snapshot().runtimes.map(\.key) == [runtime.key])
        try await store.register(fixture.runtime(key: try fixture.key()))
        #expect(try await store.snapshot().runtimes.count == 2)
    }

    @Test func diskFullRollsBackReservationAndAllowsRetry() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let sourceRoute = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        try await store.register(fixture.runtime(key: targetKey))
        let huge = HostRecreateContext(
            recordID: sourceRoute.route.recordID,
            metadata: SessionMetadata(customName: String(repeating: "x", count: 1_000_000)),
            restoration: .shell(directory: "/tmp"),
            sourceRevision: sourceRoute.route.revision
        )
        let plan = fixture.upgradePlan(route: sourceRoute.route, target: targetKey, context: huge)
        let before = try await store.snapshot()
        let pages = try await store.storagePageCountForTesting()
        try await store.limitStorageForTesting(pages: pages)
        await #expect(throws: HostLifecycleIssue.storageUnavailable) {
            try await store.reserveUpgrade(plan)
        }
        #expect(try await store.upgrade(plan.id) == nil)
        #expect(try await store.snapshot().revision == before.revision)
        let retryRevision = try await store.snapshot().revision
        #expect(retryRevision == before.revision)
        try await store.limitStorageForTesting(pages: 0)
        try await store.reserveUpgrade(plan)
        #expect(try await store.upgrade(plan.id)?.phase == .prepared)
    }

    @Test func managedPathsAreBuildScopedPrivateAndRetainLegacy() throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let sockets = fixture.root.appendingPathComponent("sockets")
        let support = fixture.root.appendingPathComponent("support")
        for url in [sockets, support] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let namespace = "org.muxhaven.test.paths"
        let firstKey = try fixture.key(), secondKey = try fixture.key()
        let first = try HostServicePaths.managed(namespace: namespace, build: firstKey, base: sockets)
        let again = try HostServicePaths.managed(namespace: namespace, build: firstKey, base: sockets)
        let second = try HostServicePaths.managed(namespace: namespace, build: secondKey, base: sockets)
        #expect(first.directory == again.directory)
        #expect(first.socket == again.socket)
        #expect(first.directory != second.directory)
        #expect(first.socket.path.utf8.count < 104)
        #expect((try FileManager.default.attributesOfItem(atPath: first.directory.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let legacy = try HostServicePaths(namespace: namespace, base: sockets)
        #expect(legacy.directory != first.directory)
        #expect(try HostServicePaths(namespace: namespace, base: sockets).directory == legacy.directory)

        let catalogue = try HostServicePaths.managedCatalogueDirectory(namespace: namespace, build: firstKey, base: support)
        let catalogueAgain = try HostServicePaths.managedCatalogueDirectory(namespace: namespace, build: firstKey, base: support)
        let catalogueSecond = try HostServicePaths.managedCatalogueDirectory(namespace: namespace, build: secondKey, base: support)
        #expect(catalogue == catalogueAgain)
        #expect(catalogue != catalogueSecond)
        #expect(catalogue.path.hasSuffix("/Hosts/\(namespace)/\(firstKey.rawValue)/Catalogue"))
        #expect(!catalogue.path.contains("/Sessions"))
        #expect((try FileManager.default.attributesOfItem(atPath: catalogue.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        let legacyProduction = try HostServicePaths.catalogueDirectory(namespace: HostDeploymentNamespace.production,
                                                                       base: support)
        let legacyDevelopment = try HostServicePaths.catalogueDirectory(namespace: HostDeploymentNamespace.development,
                                                                        base: support)
        #expect(legacyProduction.path.hasSuffix("/MuxHaven/Sessions"))
        #expect(legacyDevelopment.path.hasSuffix("/MuxHaven/Instances/\(HostDeploymentNamespace.development)"))
        #expect(legacyProduction != catalogue)
        #expect(try HostServicePaths.catalogueDirectory(namespace: HostDeploymentNamespace.production,
                                                        base: support) == legacyProduction)

        #expect(throws: StatusIngressError.unsafeDirectory) {
            _ = try HostServicePaths.managed(namespace: "bad/namespace", build: firstKey, base: sockets)
        }
        #expect(throws: StatusIngressError.unsafeDirectory) {
            _ = try HostServicePaths.managedCatalogueDirectory(namespace: "", build: firstKey, base: support)
        }

        let moved = sockets.appendingPathComponent(first.directory.lastPathComponent + "-original")
        try FileManager.default.moveItem(at: first.directory, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createSymbolicLink(at: first.directory, withDestinationURL: moved)
        #expect(throws: StatusIngressError.unsafeDirectory) {
            _ = try HostServicePaths.managed(namespace: namespace, build: firstKey, base: sockets)
        }
    }

    @Test func schemaSixWriterIsRejectedBeforeInitializationWithoutChangingHistory() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do {
            let store = try fixture.store()
            let build = try fixture.key()
            try await store.register(fixture.runtime(key: build))
            try await store.activate(build, order: fixture.order(), expectedRevision: 0, explicit: true)
        }
        try fixture.executeSQL("PRAGMA journal_mode=DELETE; PRAGMA user_version=6")
        let before = try Data(contentsOf: fixture.databaseURL)
        let mode = try FileManager.default.attributesOfItem(atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try Data(contentsOf: fixture.databaseURL) == before)
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 6)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM runtimes") == 1)
        #expect(try FileManager.default.attributesOfItem(atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber == mode)
    }

    @Test func schemaOneRejectsThePreviousDirectoryColumnSet() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do {
            let store = try fixture.store()
            _ = try await store.snapshot()
        }
        try fixture.executeSQL("ALTER TABLE directory DROP COLUMN selection_channel")
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
    }

    @Test func obsoleteRetryLayoutIsRejectedBeforeMutationAndPreservesData() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let build: HostBuildKey
        do {
            let store = try fixture.store()
            build = try fixture.key()
            try await store.register(fixture.runtime(key: build))
            try await store.activate(build, order: fixture.order(),
                                     expectedRevision: 0, explicit: true)
        }
        // The previous strict writer's layout had no retry-validation table and
        // admitted only user_version 0/1. Removing the amended table produces the
        // exact obsolete representation without any conversion or fixture shortcut.
        try fixture.executeSQL("DROP TABLE retry_validations; PRAGMA user_version=1")
        let modeBefore = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'retry_validations'") == 0)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM runtimes") == 1)
        let modeAfter = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(modeBefore == 0o600)
        #expect(modeAfter == modeBefore)
    }

    @Test func malformedRetryValidationAuthorityLayoutIsRejectedBeforeWal() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do {
            let store = try fixture.store()
            let build = try fixture.key()
            try await store.register(fixture.runtime(key: build))
            _ = try await store.snapshot()
        }
        let version = try fixture.scalarSQL("PRAGMA user_version")
        #expect(version == 7)
        // An extra column and a missing NOT NULL both weaken the exact owning
        // layout. The verifier must reject each before journal/schema mutation.
        try fixture.executeSQL("""
            DROP TABLE retry_validations;
            CREATE TABLE retry_validations(
                operation_id TEXT PRIMARY KEY NOT NULL,
                token TEXT NOT NULL,
                state TEXT NOT NULL,
                unexpected TEXT NOT NULL)
            """)
        try fixture.executeSQL("PRAGMA journal_mode=DELETE")
        let modeBefore = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try fixture.scalarSQL("PRAGMA user_version") == version)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'retry_validations'") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('retry_validations')") == 4)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM runtimes") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_journal_mode WHERE journal_mode = 'delete'") == 1)
        let modeAfter = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(modeBefore == 0o600)
        #expect(modeAfter == modeBefore)

        let nullability = try HostDirectoryFixture(); defer { nullability.remove() }
        do {
            let store = try nullability.store()
            let build = try nullability.key()
            try await store.register(nullability.runtime(key: build))
            _ = try await store.snapshot()
        }
        try nullability.executeSQL("""
            DROP TABLE retry_validations;
            CREATE TABLE retry_validations(
                operation_id TEXT PRIMARY KEY NOT NULL,
                token TEXT,
                state TEXT NOT NULL)
            """)
        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: nullability.root)
        }
        #expect(try nullability.scalarSQL("SELECT count(*) FROM runtimes") == 1)
    }

    @Test func malformedSourceEndAdmissionLayoutIsRejectedBeforeWal() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do {
            let store = try fixture.store()
            let build = try fixture.key()
            try await store.register(fixture.runtime(key: build))
            _ = try await store.snapshot()
        }
        let version = try fixture.scalarSQL("PRAGMA user_version")
        #expect(version == 7)
        try fixture.executeSQL("""
            DROP TABLE IF EXISTS source_end_admissions;
            CREATE TABLE source_end_admissions(
                operation_id TEXT PRIMARY KEY,
                token TEXT NOT NULL,
                record_id TEXT NOT NULL,
                host_id TEXT NOT NULL,
                generation TEXT NOT NULL,
                terminal_id TEXT NOT NULL)
            """)
        try fixture.executeSQL("PRAGMA journal_mode=DELETE")
        let modeBefore = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try fixture.scalarSQL("PRAGMA user_version") == version)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('source_end_admissions')") == 6)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM runtimes") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_journal_mode WHERE journal_mode = 'delete'") == 1)
        let modeAfter = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(modeBefore == 0o600)
        #expect(modeAfter == modeBefore)
    }

    @Test func obsoleteV2RetryLayoutIsRejectedWithoutConvertingConsumedMarker() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let plan: HostUpgradePlan
        let token: UUID
        do {
            let (store, sourceRuntime) = try await fixture.activeStore()
            let source = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
            let targetKey = try fixture.key()
            try await store.register(fixture.runtime(key: targetKey))
            plan = fixture.upgradePlan(route: source.route, target: targetKey)
            try await store.reserveUpgrade(plan)
            try await store.advance(HostUpgradeStatus(
                id: plan.id, phase: .failed, source: source.route.current,
                target: nil, issue: .unsupported), expected: .prepared)
            _ = try await store.retryUpgrade(plan)
            let pending = try #require(try await store.retryValidation(plan.id))
            #expect(pending.state == .pending)
            #expect(try await store.confirmUpgradeRetryTarget(
                plan, token: pending.token) == .consumed)
            token = pending.token
        }
        // The round-4 layout admitted only version 0/2 and had no admission
        // table. Keep its consumed retry marker verbatim: the new writer must
        // reject the obsolete representation rather than infer admission from it.
        try fixture.executeSQL("DROP TABLE IF EXISTS source_end_admissions; PRAGMA user_version=2")
        try fixture.executeSQL("PRAGMA journal_mode=DELETE")
        let modeBefore = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 2)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'source_end_admissions'") == 0)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM retry_validations WHERE operation_id = '\(plan.id.uuidString)' AND token = '\(token.uuidString)' AND state = 'consumed'") == 1)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM runtimes") == 2)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM upgrades") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_journal_mode WHERE journal_mode = 'delete'") == 1)
        let modeAfter = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(modeBefore == 0o600)
        #expect(modeAfter == modeBefore)
    }

    @Test func adoptionLayoutHasNoDowngradePathForTheFormerWriter() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do {
            let store = try fixture.store()
            _ = try await store.snapshot()
        }
        // Version 7 retains the private durable-authority layout. The former strict
        // writer (version 4) rejects this representation before reaching its
        // amended table set; no automatic migration path exists.
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 7)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'retry_validations'") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'source_end_admissions'") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'legacy_adoption'") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'update_reviews'") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'ordinary_end_facts'") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('retry_validations')") == 3)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('source_end_admissions')") == 7)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('legacy_adoption')") == 10)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('update_reviews')") == 7)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('ordinary_end_facts')") == 9)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('runtimes')") == 6)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('maintenance_drivers')") == 2)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_table_info('maintenance_effects')") == 16)
    }

    @Test func obsoleteVersion4LayoutIsRejectedWithoutMutation() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do {
            let store = try fixture.store()
            let build = try fixture.key()
            try await store.register(fixture.runtime(key: build))
        }
        try fixture.executeSQL("DROP TABLE update_reviews; PRAGMA user_version=4")
        try fixture.executeSQL("PRAGMA journal_mode=DELETE")
        let modeBefore = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 4)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'update_reviews'") == 0)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM runtimes") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_journal_mode WHERE journal_mode = 'delete'") == 1)
        let modeAfter = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(modeBefore == 0o600)
        #expect(modeAfter == modeBefore)
    }

    @Test func obsoleteVersion3LayoutIsRejectedWithoutMutation() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        do {
            let store = try fixture.store()
            let build = try fixture.key()
            try await store.register(fixture.runtime(key: build))
        }
        try fixture.executeSQL("DROP TABLE legacy_adoption; PRAGMA user_version=3")
        try fixture.executeSQL("PRAGMA journal_mode=DELETE")
        let modeBefore = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue

        #expect(throws: HostLifecycleIssue.incompatibleSchema) {
            _ = try HostDirectoryStore(directory: fixture.root)
        }
        #expect(try fixture.scalarSQL("PRAGMA user_version") == 3)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM sqlite_master WHERE name = 'legacy_adoption'") == 0)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM runtimes") == 1)
        #expect(try fixture.scalarSQL(
            "SELECT count(*) FROM pragma_journal_mode WHERE journal_mode = 'delete'") == 1)
        let modeAfter = (try FileManager.default.attributesOfItem(
            atPath: fixture.databaseURL.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(modeBefore == 0o600)
        #expect(modeAfter == modeBefore)
    }

    @Test func retryValidationDecisionsAreExactInstanceBound() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let source = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let plan = fixture.upgradePlan(route: source.route, target: targetKey)
        try await store.reserveUpgrade(plan)
        try await store.advance(HostUpgradeStatus(
            id: plan.id, phase: .failed, source: source.route.current,
            target: nil, issue: .unsupported), expected: .prepared)

        _ = try await store.retryUpgrade(plan)
        let first = try #require(try await store.retryValidation(plan.id))
        #expect(first.state == .pending)
        #expect(try await store.failUpgradeRetry(
            plan, token: first.token, issue: .unavailable) == .failed)
        #expect(try await store.upgrade(plan.id)?.issue == .unavailable)

        _ = try await store.retryUpgrade(plan)
        let second = try #require(try await store.retryValidation(plan.id))
        #expect(second.token != first.token)
        #expect(second.state == .pending)
        #expect(try await store.failUpgradeRetry(
            plan, token: first.token, issue: .staleReview) == .stale)
        #expect(try await store.confirmUpgradeRetryTarget(
            plan, token: first.token) == .stale)
        #expect(try await store.upgrade(plan.id)?.phase == .endingSource)
        #expect(try await store.upgrade(plan.id)?.issue == .unavailable)
        #expect(try await store.retryValidation(plan.id)?.token == second.token)
        #expect(try await store.retryValidation(plan.id)?.state == .pending)
        // A pending retry cannot be admitted; only the exact consumed instance
        // may create source-end authority.
        await #expect(throws: HostLifecycleIssue.staleReview) {
            _ = try await store.admitSourceEnd(plan)
        }

        #expect(try await store.confirmUpgradeRetryTarget(
            plan, token: second.token) == .consumed)
        #expect(try await store.upgrade(plan.id)?.phase == .endingSource)
        #expect(try await store.upgrade(plan.id)?.issue == nil)
        #expect(try await store.failUpgradeRetry(
            plan, token: second.token, issue: .unavailable) == .joined)
        #expect(try await store.upgrade(plan.id)?.phase == .endingSource)
        #expect(try await store.upgrade(plan.id)?.issue == nil)
        #expect(try await store.sourceEnd(operationID: plan.id) == nil)

        let admission = try await store.admitSourceEnd(plan)
        #expect(admission.recordID == plan.route.recordID)
        #expect(admission.host == plan.route.current.host)
        #expect(admission.terminalID == plan.route.current.terminalID)
        #expect(admission.contextRevision == plan.context.sourceRevision)
        #expect(try await store.admitSourceEnd(plan) == admission)
        // Once admitted, the same operation cannot be turned into a
        // failed/reopenable successor while its exact result is unknown.
        await #expect(throws: HostLifecycleIssue.sourceEndUnconfirmed) {
            try await store.advance(HostUpgradeStatus(
                id: plan.id, phase: .failed, source: plan.route.current,
                target: nil, issue: .sourceEndUnconfirmed), expected: .endingSource)
        }
        #expect(try await store.upgrade(plan.id)?.phase == .endingSource)

        // A separate directory actor on the same database observes the durable
        // consumed proof and admission after the original actor could have been
        // replaced.
        let restarted = try fixture.store()
        #expect(try await restarted.retryValidation(plan.id)?.token == second.token)
        #expect(try await restarted.retryValidation(plan.id)?.state == .consumed)
        #expect(try await restarted.sourceEndAdmission(plan.id) == admission)
        #expect(try await restarted.route(source.route.recordID) == source.route)
    }

    @Test func pendingUpgradeRetainsTransferredCapacityBeforeTargetWork() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, sourceRuntime) = try await fixture.activeStore()
        let source = try await fixture.startedRoute(store: first, runtime: sourceRuntime)
        for _ in 0..<31 {
            _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
        }
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
        }

        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await first.register(targetRuntime)
        let plan = fixture.upgradePlan(route: source.route, target: targetKey)
        try await first.reserveUpgrade(plan)
        let second = try fixture.store()
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: second, runtime: sourceRuntime)
        }

        // Acknowledging the source end must move the shared slot to the pending
        // upgrade, not hand it to an unrelated create before the target starts.
        try await second.recordAllocationOutcome(id: source.allocation.id, outcome: .ended)
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
        }

        try await first.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .prepared)
        try await first.recordSourceEnd(fixture.sourceEnd(plan: plan))
        try await first.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .endingSource)
        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        try await first.advance(HostUpgradeStatus(id: plan.id, phase: .importingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .sourceEnded)
        try await first.advance(HostUpgradeStatus(id: plan.id, phase: .startingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .importingTarget)
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
        }
        let targetRoute = HostRecordRoute(recordID: source.route.recordID, current: target,
                                          revision: source.route.revision + 1)
        try await first.commitRoute(targetRoute, operationID: plan.id)
        #expect(try await first.route(source.route.recordID) == targetRoute)
        #expect((try await first.upgrade(plan.id))?.phase == .committed)
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: second, runtime: sourceRuntime)
        }
        try await first.recordAllocationOutcome(id: plan.id, outcome: .ended)
        _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
    }

    @Test func pendingRecoveryRetainsTransferredCapacity() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, sourceRuntime) = try await fixture.activeStore()
        let source = try await fixture.startedRoute(store: first, runtime: sourceRuntime)
        for _ in 0..<31 {
            _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
        }
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await first.register(targetRuntime)
        let review = fixture.review(route: source.route)
        try await first.reserveRecovery(review)
        let second = try fixture.store()
        try await second.recordAllocationOutcome(id: source.allocation.id, outcome: .ended)
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
        }

        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        let targetRoute = HostRecordRoute(recordID: source.route.recordID, current: target,
                                          revision: source.route.revision + 1)
        try await first.commitRoute(targetRoute, operationID: review.id)
        #expect(try await first.route(source.route.recordID) == targetRoute)
        await #expect(throws: HostLifecycleIssue.capacityExceeded) {
            _ = try await fixture.reserveCreate(store: second, runtime: sourceRuntime)
        }
        try await first.recordAllocationOutcome(id: review.id, outcome: .ended)
        _ = try await fixture.reserveCreate(store: first, runtime: sourceRuntime)
    }

    @Test func reviewedContextRevisionIsIndependentFromRouteOwnership() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let source = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let independentRevision = source.route.revision + 37
        let plan = fixture.upgradePlan(
            route: source.route, target: targetKey,
            context: fixture.context(route: source.route, sourceRevision: independentRevision)
        )
        try await store.reserveUpgrade(plan)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .prepared)

        let conflicting = HostSourceEndReceipt(
            operationID: plan.id, source: plan.route.current,
            context: fixture.context(route: source.route, sourceRevision: independentRevision + 1)
        )
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.recordSourceEnd(conflicting)
        }
        try await store.recordSourceEnd(fixture.sourceEnd(plan: plan))
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .endingSource)
        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .importingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .sourceEnded)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .startingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .importingTarget)
        let targetRoute = HostRecordRoute(recordID: source.route.recordID, current: target,
                                          revision: source.route.revision + 1)
        try await store.commitRoute(targetRoute, operationID: plan.id)
        #expect((try await store.upgrade(plan.id))?.phase == .committed)

        let staleRoute = HostRecordRoute(recordID: source.route.recordID, current: source.route.current,
                                         revision: source.route.revision + 1)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.reserveUpgrade(fixture.upgradePlan(route: staleRoute, target: targetKey))
        }
    }

    @Test func recoveryContextRevisionIsIndependentFromRouteOwnership() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let source = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let review = HostRecoveryReview(
            id: UUID(), route: source.route,
            context: fixture.context(route: source.route, sourceRevision: source.route.revision + 41),
            observedOwner: source.route.current.host, reason: .interrupted
        )
        try await store.reserveRecovery(review)
        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        let targetRoute = HostRecordRoute(recordID: source.route.recordID, current: target,
                                          revision: source.route.revision + 1)
        try await store.commitRoute(targetRoute, operationID: review.id)
        #expect(try await store.route(source.route.recordID) == targetRoute)
    }

    @Test func createCommitRequiresExactStartedHostGeneration() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, runtime) = try await fixture.activeStore()
        let allocation = try await fixture.reserveCreate(store: store, runtime: runtime)
        let startedGeneration = UUID()
        let started = fixture.reference(hostID: runtime.hostID, generation: startedGeneration,
                                        terminalID: allocation.terminalID)
        try await store.recordAllocationOutcome(id: allocation.id, outcome: .started(started))
        let changed = fixture.reference(hostID: runtime.hostID, generation: UUID(),
                                        terminalID: allocation.terminalID)
        await #expect(throws: HostLifecycleIssue.wrongOwner) {
            try await store.commitRoute(HostRecordRoute(recordID: allocation.recordID,
                                                        current: changed, revision: 1),
                                        operationID: allocation.id)
        }
        #expect(try await store.route(allocation.recordID) == nil)
        let route = HostRecordRoute(recordID: allocation.recordID, current: started, revision: 1)
        try await store.commitRoute(route, operationID: allocation.id)
        #expect(try await store.route(allocation.recordID) == route)
    }

    @Test func cancelledUpgradeReplayCannotReacquireOwnership() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let source = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let firstTargetKey = try fixture.key()
        try await store.register(fixture.runtime(key: firstTargetKey))
        let cancelledPlan = fixture.upgradePlan(route: source.route, target: firstTargetKey)
        try await store.reserveUpgrade(cancelledPlan)
        try await store.advance(HostUpgradeStatus(id: cancelledPlan.id, phase: .cancelled,
                                                  source: cancelledPlan.route.current, target: nil, issue: nil),
                                expected: .prepared)

        let secondTargetKey = try fixture.key()
        let secondTarget = fixture.runtime(key: secondTargetKey)
        try await store.register(secondTarget)
        let secondPlan = fixture.upgradePlan(route: source.route, target: secondTargetKey)
        try await store.reserveUpgrade(secondPlan)
        try await store.reserveUpgrade(secondPlan)
        let currentRoute = try await fixture.completeUpgrade(store: store, plan: secondPlan,
                                                             targetRuntime: secondTarget)
        #expect(try await store.route(source.route.recordID) == currentRoute)

        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.reserveUpgrade(cancelledPlan)
        }
        let thirdTargetKey = try fixture.key()
        try await store.register(fixture.runtime(key: thirdTargetKey))
        let thirdPlan = fixture.upgradePlan(route: currentRoute, target: thirdTargetKey)
        try await store.reserveUpgrade(thirdPlan)
        #expect((try await store.upgrade(thirdPlan.id))?.phase == .prepared)
    }

    @Test func failedUpgradeReplayCannotReacquireOwnership() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, sourceRuntime) = try await fixture.activeStore()
        let source = try await fixture.startedRoute(store: store, runtime: sourceRuntime)
        let targetKey = try fixture.key()
        let targetRuntime = fixture.runtime(key: targetKey)
        try await store.register(targetRuntime)
        let plan = fixture.upgradePlan(route: source.route, target: targetKey)
        try await store.reserveUpgrade(plan)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .endingSource,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .prepared)
        try await store.recordSourceEnd(fixture.sourceEnd(plan: plan))
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .sourceEnded,
                                                  source: plan.route.current, target: nil, issue: nil),
                                expected: .endingSource)
        let target = fixture.reference(hostID: targetRuntime.hostID, terminalID: TerminalSessionID())
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .importingTarget,
                                                  source: plan.route.current, target: target, issue: nil),
                                expected: .sourceEnded)
        try await store.advance(HostUpgradeStatus(id: plan.id, phase: .failed,
                                                  source: plan.route.current, target: target,
                                                  issue: .targetOutcomeUnknown),
                                expected: .importingTarget)
        await #expect(throws: HostLifecycleIssue.staleReview) {
            try await store.reserveUpgrade(plan)
        }
        #expect((try await store.upgrade(plan.id))?.phase == .failed)
    }

    @Test func automaticSelectionRequiresThePersistedSelectionChannel() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, stableRuntime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 9, build: 9)
        )
        let betaKey = try fixture.key()
        try await store.register(fixture.runtime(key: betaKey))
        let beforeBeta = try await store.snapshot().revision
        try await store.activate(betaKey,
                                 order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 0, build: 1),
                                 expectedRevision: beforeBeta, explicit: true)
        #expect(try await store.snapshot().active == betaKey)
        let afterBeta = try await store.snapshot().revision

        let stableCandidate = try fixture.key()
        try await store.register(fixture.runtime(key: stableCandidate))
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await store.activate(stableCandidate,
                                     order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                     expectedRevision: afterBeta, explicit: false)
        }
        #expect(try await store.snapshot().active == betaKey)
        #expect(try await store.snapshot().revision == afterBeta)

        let reopened = try fixture.store()
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await reopened.activate(stableCandidate,
                                        order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                        expectedRevision: afterBeta, explicit: false)
        }

        try await store.activate(stableCandidate,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                 expectedRevision: afterBeta, explicit: true)
        #expect(try await store.snapshot().active == stableCandidate)
        let afterExplicitStable = try await store.snapshot().revision
        let nextStable = try fixture.key()
        try await store.register(fixture.runtime(key: nextStable))
        try await store.activate(nextStable,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 11, build: 0),
                                 expectedRevision: afterExplicitStable, explicit: false)
        #expect(try await store.snapshot().active == nextStable)
        #expect(try await store.snapshot().runtimes.first { $0.key == stableRuntime.key }?.phase == .draining)
    }

    @Test func explicitSameKeyEqualOrderRestoresChannelAcrossReopen() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, stableRuntime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1)
        )
        let betaKey = try fixture.key()
        try await first.register(fixture.runtime(key: betaKey))
        let second = try fixture.store()

        let stableSelection = try await first.snapshot()
        try await second.activate(stableRuntime.key,
                                  order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 0, build: 1),
                                  expectedRevision: stableSelection.revision, explicit: true)
        let betaSelection = try await first.snapshot()
        #expect(betaSelection.active == stableRuntime.key)
        #expect(betaSelection.revision == stableSelection.revision + 1)
        #expect(betaSelection.runtimes == stableSelection.runtimes)

        // Equal to the stable high-water mark and the same key: the tuple does not
        // advance, but the explicit choice must still restore stable provenance.
        try await first.activate(stableRuntime.key,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                 expectedRevision: betaSelection.revision, explicit: true)
        let restored = try await first.snapshot()
        #expect(restored.active == stableRuntime.key)
        #expect(restored.revision == betaSelection.revision + 1)
        #expect(restored.runtimes == betaSelection.runtimes)

        let reopened = try fixture.store()
        #expect(try await reopened.snapshot().revision == restored.revision)
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await reopened.activate(betaKey,
                                        order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 0, build: 2),
                                        expectedRevision: restored.revision, explicit: false)
        }
        let final = try await reopened.snapshot()
        #expect(final.active == stableRuntime.key)
        #expect(final.revision == restored.revision)
        #expect(final.runtimes == restored.runtimes)
    }

    @Test func explicitSameKeyWithoutOrderClearsChannelAcrossReopen() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, stableRuntime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1)
        )
        let candidateKey = try fixture.key()
        try await store.register(fixture.runtime(key: candidateKey))
        let selected = try await store.snapshot()

        try await store.activate(stableRuntime.key, order: nil,
                                 expectedRevision: selected.revision, explicit: true)
        let cleared = try await store.snapshot()
        #expect(cleared.active == stableRuntime.key)
        #expect(cleared.revision == selected.revision + 1)
        #expect(cleared.runtimes == selected.runtimes)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'stable'") == 10)

        let reopened = try fixture.store()
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await reopened.activate(candidateKey,
                                        order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 11, build: 0),
                                        expectedRevision: cleared.revision, explicit: false)
        }
        let final = try await reopened.snapshot()
        #expect(final.active == stableRuntime.key)
        #expect(final.revision == cleared.revision)
        #expect(final.runtimes == cleared.runtimes)
    }

    @Test func explicitSameKeyOlderOrderRestoresChannelWithoutLoweringHighwater() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, stableRuntime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1)
        )
        let betaKey = try fixture.key()
        try await first.register(fixture.runtime(key: betaKey))
        let second = try fixture.store()

        let stableSelection = try await first.snapshot()
        try await second.activate(stableRuntime.key,
                                  order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 0, build: 1),
                                  expectedRevision: stableSelection.revision, explicit: true)
        let betaSelection = try await first.snapshot()

        // Older than the stable high-water mark: the explicit choice restores the
        // channel and revision but must not lower or delete the accepted tuple.
        try await first.activate(stableRuntime.key,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 9, build: 0),
                                 expectedRevision: betaSelection.revision, explicit: true)
        let restored = try await first.snapshot()
        #expect(restored.active == stableRuntime.key)
        #expect(restored.revision == betaSelection.revision + 1)
        #expect(restored.runtimes == betaSelection.runtimes)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'stable'") == 10)
        #expect(try fixture.scalarSQL("SELECT count(*) FROM distribution_orders WHERE channel = 'stable'") == 1)

        let reopened = try fixture.store()
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await reopened.activate(betaKey,
                                        order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 0, build: 2),
                                        expectedRevision: restored.revision, explicit: false)
        }
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await reopened.activate(betaKey,
                                        order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                        expectedRevision: restored.revision, explicit: false)
        }
        #expect(try await reopened.snapshot().revision == restored.revision)
        try await reopened.activate(betaKey,
                                    order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 11, build: 0),
                                    expectedRevision: restored.revision, explicit: false)
        let promoted = try await reopened.snapshot()
        #expect(promoted.active == betaKey)
        #expect(promoted.runtimes.first { $0.key == stableRuntime.key }?.phase == .draining)
        #expect(promoted.runtimes.first { $0.key == betaKey }?.phase == .active)
    }

    @Test func automaticSameKeyProvenanceDoesNotAuthorizeCrossChannelPromotion() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, stableRuntime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1)
        )
        let betaKey = try fixture.key()
        try await first.register(fixture.runtime(key: betaKey))
        let second = try fixture.store()

        // Automatic same-key provenance may record the incoming beta high-water mark,
        // but stable remains the channel that authorizes a future different key.
        let stableSelection = try await first.snapshot()
        try await second.activate(stableRuntime.key,
                                  order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 1, build: 1),
                                  expectedRevision: stableSelection.revision, explicit: false)
        let provenance = try await first.snapshot()
        #expect(provenance.active == stableRuntime.key)
        #expect(provenance.revision == stableSelection.revision + 1)
        #expect(provenance.runtimes == stableSelection.runtimes)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'beta'") == 1)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'stable'") == 10)

        // Reopen reads the same authority: a newer beta tuple cannot promote by
        // itself even though the beta high-water mark now exists.
        let reopened = try fixture.store()
        await #expect(throws: HostLifecycleIssue.approvalRequired) {
            try await reopened.activate(betaKey,
                                        order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 2, build: 2),
                                        expectedRevision: provenance.revision, explicit: false)
        }
        let rejected = try await reopened.snapshot()
        #expect(rejected.active == stableRuntime.key)
        #expect(rejected.revision == provenance.revision)
        #expect(rejected.runtimes == provenance.runtimes)

        // An explicit equal beta tuple establishes beta authority without lowering
        // the high-water mark; a following newer beta tuple then promotes normally.
        try await reopened.activate(stableRuntime.key,
                                    order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 1, build: 1),
                                    expectedRevision: rejected.revision, explicit: true)
        let chosen = try await reopened.snapshot()
        #expect(chosen.active == stableRuntime.key)
        #expect(chosen.revision == rejected.revision + 1)
        #expect(chosen.runtimes == rejected.runtimes)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'beta'") == 1)

        try await reopened.activate(betaKey,
                                    order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 2, build: 2),
                                    expectedRevision: chosen.revision, explicit: false)
        let promoted = try await reopened.snapshot()
        #expect(promoted.active == betaKey)
        #expect(promoted.runtimes.first { $0.key == stableRuntime.key }?.phase == .draining)
        #expect(promoted.runtimes.first { $0.key == betaKey }?.phase == .active)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'beta'") == 2)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'stable'") == 10)
    }

    @Test func automaticSameKeyProvenancePreservesClearedAuthority() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (first, stableRuntime) = try await fixture.activeStore(
            order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1)
        )
        let betaKey = try fixture.key()
        try await first.register(fixture.runtime(key: betaKey))
        let stableSelection = try await first.snapshot()
        try await first.activate(stableRuntime.key, order: nil,
                                 expectedRevision: stableSelection.revision, explicit: true)
        let cleared = try await first.snapshot()
        #expect(cleared.revision == stableSelection.revision + 1)
        let second = try fixture.store()

        // Provenance-only same-key updates keep the cleared authority null while both
        // channels retain monotonic high-water marks.
        try await second.activate(stableRuntime.key,
                                  order: fixture.order(channel: "beta", major: 0, minor: 1, patch: 1, build: 1),
                                  expectedRevision: cleared.revision, explicit: false)
        let betaProvenance = try await second.snapshot()
        try await second.activate(stableRuntime.key,
                                  order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 11, build: 0),
                                  expectedRevision: betaProvenance.revision, explicit: false)
        let provenance = try await second.snapshot()
        #expect(provenance.active == stableRuntime.key)
        #expect(provenance.revision == cleared.revision + 2)
        #expect(provenance.runtimes == cleared.runtimes)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'stable'") == 11)
        #expect(try fixture.scalarSQL("SELECT patch FROM distribution_orders WHERE channel = 'beta'") == 1)

        let reopened = try fixture.store()
        for order in [
            fixture.order(channel: "beta", major: 0, minor: 1, patch: 2, build: 2),
            fixture.order(channel: "stable", major: 0, minor: 1, patch: 12, build: 0),
        ] {
            await #expect(throws: HostLifecycleIssue.approvalRequired) {
                try await reopened.activate(betaKey, order: order,
                                            expectedRevision: provenance.revision, explicit: false)
            }
        }
        let final = try await reopened.snapshot()
        #expect(final.active == stableRuntime.key)
        #expect(final.revision == provenance.revision)
        #expect(final.runtimes == provenance.runtimes)
    }

    @Test func firstAutomaticSelectionWithoutAnActiveKeyEstablishesChannel() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let firstKey = try fixture.key()
        try await store.register(fixture.runtime(key: firstKey))
        try await store.activate(firstKey,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 10, build: 1),
                                 expectedRevision: 0, explicit: false)
        let selected = try await store.snapshot()
        #expect(selected.active == firstKey)
        #expect(selected.revision == 1)

        // The initial automatic selection established stable authority; a newer tuple
        // in that channel is still an ordinary automatic promotion.
        let nextKey = try fixture.key()
        try await store.register(fixture.runtime(key: nextKey))
        try await store.activate(nextKey,
                                 order: fixture.order(channel: "stable", major: 0, minor: 1, patch: 11, build: 0),
                                 expectedRevision: selected.revision, explicit: false)
        #expect(try await store.snapshot().active == nextKey)
        #expect(try await store.snapshot().runtimes.first { $0.key == firstKey }?.phase == .draining)
    }

    @Test func registrationCannotRewriteLifecyclePhases() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let (store, activeRuntime) = try await fixture.activeStore()
        let started = try await fixture.startedRoute(store: store, runtime: activeRuntime)
        let activeReference = HostReference(hostID: activeRuntime.hostID,
                                            generation: started.route.current.host.generation)
        try await store.register(fixture.runtime(key: activeRuntime.key, hostID: activeRuntime.hostID,
                                                 phase: .retired))
        #expect(try await store.snapshot().runtimes.first { $0.key == activeRuntime.key }?.phase == .active)
        #expect(try await store.retirement(activeReference) == nil)

        let drainingKey = try fixture.key()
        let drainingHostID = UUID()
        let drainingRuntime = fixture.runtime(key: drainingKey, hostID: drainingHostID, phase: .draining)
        try await store.register(drainingRuntime)
        let drainingReference = HostReference(hostID: drainingHostID, generation: UUID())
        try await store.beginRetirement(drainingReference,
                                        expectedRevision: try await store.snapshot().revision)
        #expect(try await store.snapshot().runtimes.first { $0.key == drainingKey }?.phase == .retiring)
        try await store.register(fixture.runtime(key: drainingKey, hostID: drainingHostID, phase: .ready))
        #expect(try await store.snapshot().runtimes.first { $0.key == drainingKey }?.phase == .retiring)
        await #expect(throws: HostLifecycleIssue.unavailable) {
            try await store.activate(drainingKey, order: nil,
                                     expectedRevision: try await store.snapshot().revision, explicit: true)
        }

        let receipt = HostRetirementReceipt(host: drainingReference,
                                            directoryRevision: try await store.snapshot().revision)
        try await store.finishRetirement(receipt)
        #expect(try await store.snapshot().runtimes.first { $0.key == drainingKey }?.phase == .retired)
        try await store.register(fixture.runtime(key: drainingKey, hostID: drainingHostID, phase: .ready))
        #expect(try await store.snapshot().runtimes.first { $0.key == drainingKey }?.phase == .retired)
        await #expect(throws: HostLifecycleIssue.unavailable) {
            try await store.activate(drainingKey, order: nil,
                                     expectedRevision: try await store.snapshot().revision, explicit: true)
        }
    }

    /// Durable managed origin: only the surface layout created from positive
    /// clean discovery without an adoption row is a first bootstrap. The
    /// compatibility layout and any adoption row keep the pre-managed path.
    @Test func managedOriginRecordsOnlyVerifiedCleanBootstrap() async throws {
        let fixture = try HostDirectoryFixture(); defer { fixture.remove() }
        let clean = try fixture.store()
        #expect(try await clean.managedOrigin()
            == HostDirectoryStore.ManagedOrigin(isCleanBootstrap: true, adoption: nil))

        let compatibilityRoot = fixture.root.appendingPathComponent("Compatibility")
        try FileManager.default.createDirectory(
            at: compatibilityRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let compatibility = try HostDirectoryStore(
            directory: compatibilityRoot, verifiedFreshNamespace: false)
        #expect(try await compatibility.managedOrigin().isCleanBootstrap == false)

        let adoptionID = UUID(), target = try fixture.key()
        try fixture.executeSQL("""
            INSERT INTO legacy_adoption(
                id, adoption_id, phase, target_key, source_host_id,
                source_record_count, archive_path, archive_sha256, archive_size, updated)
            VALUES(1, '\(adoptionID.uuidString)', 'prepared', '\(target.rawValue)',
                   NULL, 0, NULL, NULL, NULL, 0)
            """)
        let origin = try await clean.managedOrigin()
        #expect(origin.isCleanBootstrap == false)
        #expect(origin.adoption?.id == adoptionID)
        #expect(origin.adoption?.phase == .prepared)
    }
}
#endif
