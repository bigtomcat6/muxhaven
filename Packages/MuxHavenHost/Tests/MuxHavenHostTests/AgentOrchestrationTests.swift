import Foundation
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

@Suite(.timeLimit(.minutes(2)))
struct AgentOrchestrationTests {
    // MARK: - Fixtures

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(_ interval: TimeInterval) { lock.withLock { value += interval } }
        func set(_ date: Date) { lock.withLock { value = date } }
    }

    private final class Launches: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(ClaudeAgentOrchestrationLaunch?, TerminalLaunchSpec, TerminalSessionID)] = []
        var all: [(ClaudeAgentOrchestrationLaunch?, TerminalLaunchSpec, TerminalSessionID)] {
            lock.withLock { values }
        }
        var mainCredentials: [String] { all.compactMap { $0.0?.credential } }
        func append(_ value: (ClaudeAgentOrchestrationLaunch?, TerminalLaunchSpec, TerminalSessionID)) {
            lock.withLock { values.append(value) }
        }
    }

    private final class Controls: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(TerminalSessionID, SessionRecordID, AgentControlAction, UUID)] = []
        var all: [(TerminalSessionID, SessionRecordID, AgentControlAction, UUID)] {
            lock.withLock { values }
        }
        func append(_ value: (TerminalSessionID, SessionRecordID, AgentControlAction, UUID)) {
            lock.withLock { values.append(value) }
        }
    }

    private struct Fixture {
        let root: URL
        let catalogue: URL
        let store: SessionStore
        let clock: Clock
        let launches: Launches
        let controls: Controls
        let host: PersistentTerminalHost
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MH-agents-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func fixture(generation: UUID = UUID(), store: SessionStore? = nil,
                         clock: Clock? = nil, launches: Launches? = nil,
                         controls: Controls? = nil) throws -> Fixture {
        let root = try directory()
        let catalogue = root.appendingPathComponent("catalogue")
        try FileManager.default.createDirectory(at: catalogue, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let store = try store ?? SessionStore(directory: catalogue, managed: true)
        let clock = clock ?? Clock(Date(timeIntervalSince1970: 1_000_000))
        let launches = launches ?? Launches()
        let controls = controls ?? Controls()
        let adapter: AgentClaudeLaunchAdapter = { _, terminalID, orchestration in
            TerminalSession(id: terminalID, title: orchestration == nil ? "Agent child" : "Agent main",
                            workingDirectory: "/tmp", harness: .claudeCode,
                            process: .running)
        }
        let host = try PersistentTerminalHost(
            local: LocalTerminalHost(), store: store, generation: generation,
            agentLaunchAdapter: { spec, terminalID, orchestration in
                launches.append((orchestration, spec, terminalID))
                return try await adapter(spec, terminalID, orchestration)
            },
            agentControlPerformer: { terminalID, childID, action, operationID in
                controls.append((terminalID, childID, action, operationID))
            },
            agentSocketURL: URL(fileURLWithPath: "/tmp/mh-agent-\(UUID().uuidString).sock"),
            agentCredentialGenerator: {
                "test-credential-\(UUID().uuidString.lowercased())"
            },
            agentNow: { clock.now })
        return Fixture(root: root, catalogue: catalogue, store: store, clock: clock,
                       launches: launches, controls: controls, host: host)
    }

    private func createMain(_ fixture: Fixture, operationID: UUID = UUID(),
                            prompt: String? = "Lead the work") async throws -> TerminalSession {
        try await fixture.host.createAgentMain(
            AgentMainLaunchRequest(workingDirectory: "/tmp", firstPrompt: prompt),
            operationID: operationID)
    }

    private func spawnChild(_ fixture: Fixture, credential: String,
                            operationID: UUID = UUID(), task: String = "Inspect the tree") async throws -> SessionRecordID {
        let reply = try await fixture.host.agentCommand(
            .spawn(directory: "/tmp", task: task), credential: credential,
            operationID: operationID)
        guard case .spawned(let childID) = reply else {
            Issue.record("Expected a spawned child, got \(reply)")
            throw AgentOrchestrationError.unavailable
        }
        return childID
    }

    private func updateStatus(_ fixture: Fixture, childID: SessionRecordID,
                              agent: AgentStatus, since: Date, sequence: UInt64 = 0,
                              outcome: String? = nil, finished: Date? = nil,
                              at: Date) throws {
        var record = try #require(try fixture.store.record(id: childID))
        var status = TerminalStatus(agent: agent, monitoring: .live, since: since,
                                    attentionSequence: sequence)
        if let outcome {
            status.lastTurnResult = AgentTurnResult(
                status: agent, session: nil, outcome: outcome,
                finishedAt: finished ?? at, duration: nil)
        }
        record.terminal.activity = HarnessActivity(
            harness: .claudeCode, capabilities: [], status: status)
        record.terminal.lastActivityAt = at
        try fixture.store.save(record)
    }

    private func notices(_ fixture: Fixture) throws -> [AgentNoticeRow] {
        try fixture.store.agentNotices(at: fixture.clock.now)
    }

    // MARK: - Main launch and credential ownership

    @Test func mainLaunchPersistsStableRecordAndNeverStoresTheCredential() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        #expect(fixture.host.agentOrchestrationRevision == 1)

        let operation = UUID()
        let first = try await createMain(fixture, operationID: operation)
        let second = try await createMain(fixture, operationID: operation)
        #expect(first.id == second.id)
        #expect(first.recordID != nil)
        #expect(fixture.launches.all.count == 1, "A retry must never launch a second main")
        let credential = try #require(fixture.launches.mainCredentials.first)
        #expect(!credential.isEmpty)

        let mainID = try #require(first.recordID)
        let family = try #require(try fixture.store.agentFamily(mainID: mainID))
        #expect(family.credentialHash != credential)
        #expect(family.credentialRevision == 1)
        #expect(try fixture.store.agentMember(recordID: family.mainID)?.role == .main)

        let serialized = try JSONEncoder().encode(try fixture.store.record(id: family.mainID))
        #expect(!String(decoding: serialized, as: UTF8.self).contains(credential))
        let sqlite = try Data(contentsOf: fixture.catalogue.appendingPathComponent("sessions.sqlite"))
        #expect(!String(decoding: sqlite, as: UTF8.self).contains(credential))
        await fixture.host.shutdown()
    }

    @Test func commandsRejectUnknownCredentialsBeforeTouchingFamilyState() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        await #expect(throws: AgentOrchestrationError.invalidCredential) {
            try await fixture.host.agentCommand(.list, credential: "not-a-token", operationID: UUID())
        }
        #expect(fixture.controls.all.isEmpty)
        await fixture.host.shutdown()
    }

    // MARK: - Children, ownership and takeover

    @Test func ownChildSpawnIsIdempotentAndCrossFamilyControlIsRejected() async throws {
        let first = try fixture()
        let second = try fixture()
        defer {
            try? FileManager.default.removeItem(at: first.root)
            try? FileManager.default.removeItem(at: second.root)
        }
        let firstMain = try await createMain(first)
        let secondMain = try await createMain(second)
        let credential = try #require(first.launches.mainCredentials.first)
        let otherCredential = try #require(second.launches.mainCredentials.first)
        let operation = UUID()

        let child = try await spawnChild(first, credential: credential, operationID: operation)
        let retried = try await spawnChild(first, credential: credential, operationID: operation)
        #expect(child == retried)
        #expect(first.launches.all.filter { $0.0 == nil }.count == 1,
                "A retry must not spawn a second child")

        let children = try await first.host.agentCommand(.list, credential: credential,
                                                          operationID: UUID())
        guard case .children(let list) = children else {
            Issue.record("Expected children")
            await first.host.shutdown(); await second.host.shutdown()
            return
        }
        #expect(list.map(\.childID) == [child])
        #expect(list.first?.parentID == firstMain.recordID)
        #expect(list.first?.isActive == true)

        await #expect(throws: AgentOrchestrationError.notOwned) {
            try await second.host.agentCommand(
                .send(child: child, text: "foreign"), credential: otherCredential,
                operationID: UUID())
        }
        await #expect(throws: AgentOrchestrationError.notOwned) {
            try await second.host.agentCommand(
                .status(child: child), credential: otherCredential, operationID: UUID())
        }
        _ = secondMain
        await first.host.shutdown(); await second.host.shutdown()
    }

    @Test func directGUIInputTakesControlPersistentlyUntilUIReleasesIt() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        let childTerminal = try #require(try fixture.store.record(id: child)?.terminal.id)

        // The synthetic child has no Local PTY, so delivery fails after the
        // durable takeover is committed. The takeover is the accepted GUI write.
        await #expect(throws: (any Error).self) {
            try await fixture.host.sendInput([1], to: childTerminal)
        }
        #expect(try fixture.store.agentTakeover(childID: child) == true)
        await #expect(throws: AgentOrchestrationError.userInControl) {
            try await fixture.host.agentCommand(
                .send(child: child, text: "agent"), credential: credential, operationID: UUID())
        }
        _ = try await fixture.host.agentUI(.returnControl(child: child))
        #expect(try fixture.store.agentTakeover(childID: child) == false)
        let sent = try await fixture.host.agentCommand(
            .send(child: child, text: "agent"), credential: credential, operationID: UUID())
        #expect(sent == .accepted)
        #expect(fixture.controls.all.last?.2 == .send(text: "agent"))
        await fixture.host.shutdown()
    }

    // MARK: - Claims, acknowledgement and restart

    @Test func waitingClaimIsExclusiveIdempotentAndExpiredClaimReassignsTheSameEvent() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        let base = fixture.clock.now
        try updateStatus(fixture, childID: child, agent: .waitingForInput,
                         since: base, at: base)

        let waitA = UUID(), waitB = UUID()
        let first = try await fixture.host.agentCommand(
            .wait(timeoutMilliseconds: 1_000), credential: credential, operationID: waitA)
        guard case .event(let event) = first else {
            Issue.record("Expected a waiting event, got \(first)")
            await fixture.host.shutdown(); return
        }
        #expect(event.kind == .waiting)
        #expect(event.claimID == waitA)

        let retried = try await fixture.host.agentCommand(
            .wait(timeoutMilliseconds: 1_000), credential: credential, operationID: waitA)
        guard case .event(let repeatEvent) = retried else {
            Issue.record("Expected the same claimed event")
            await fixture.host.shutdown(); return
        }
        #expect(repeatEvent.id == event.id)
        #expect(repeatEvent.claimID == waitA)

        let other = try await fixture.host.agentCommand(
            .wait(timeoutMilliseconds: 100), credential: credential, operationID: waitB)
        #expect(other == .timedOut, "A live exclusive claim cannot be delivered twice")

        await #expect(throws: AgentOrchestrationError.invalidRequest) {
            try await fixture.host.agentCommand(
                .acknowledgeEvent(eventID: event.id, claimID: waitB),
                credential: credential, operationID: UUID())
        }

        fixture.clock.advance(31)
        let reassigned = try await fixture.host.agentCommand(
            .wait(timeoutMilliseconds: 1_000), credential: credential, operationID: waitB)
        guard case .event(let redelivered) = reassigned else {
            Issue.record("Expected redelivery after lease expiry")
            await fixture.host.shutdown(); return
        }
        #expect(redelivered.id == event.id, "Expiry redelivers the same event UUID")
        #expect(redelivered.claimID == waitB)

        await #expect(throws: AgentOrchestrationError.invalidRequest) {
            try await fixture.host.agentCommand(
                .acknowledgeEvent(eventID: event.id, claimID: waitA),
                credential: credential, operationID: UUID())
        }
        let ack = try await fixture.host.agentCommand(
            .acknowledgeEvent(eventID: event.id, claimID: waitB),
            credential: credential, operationID: UUID())
        #expect(ack == .accepted)
        let duplicateAck = try await fixture.host.agentCommand(
            .acknowledgeEvent(eventID: event.id, claimID: waitB),
            credential: credential, operationID: UUID())
        #expect(duplicateAck == .accepted, "The same live claim ACK is idempotent")
        let after = try await fixture.host.agentCommand(
            .wait(timeoutMilliseconds: 100), credential: credential, operationID: UUID())
        #expect(after == .timedOut, "An acknowledged event is never redelivered")
        await fixture.host.shutdown()
    }

    @Test func restartInvalidatesTheOldCredentialAndKeepsUnresolvedEventIDs() async throws {
        let generation = UUID()
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalogue = root.appendingPathComponent("catalogue")
        try FileManager.default.createDirectory(at: catalogue, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let clock = Clock(Date(timeIntervalSince1970: 2_000_000))
        let launches = Launches(), controls = Controls()
        var oldCredential: String = ""
        var eventID: UUID = UUID()
        do {
            let store = try SessionStore(directory: catalogue, managed: true)
            let fixture = try fixture(generation: generation, store: store, clock: clock,
                                      launches: launches, controls: controls)
            _ = try await createMain(fixture)
            oldCredential = try #require(launches.mainCredentials.first)
            let child = try await spawnChild(fixture, credential: oldCredential)
            try updateStatus(fixture, childID: child, agent: .completed,
                             since: clock.now, sequence: 2, outcome: "turn-1", at: clock.now)
            let reply = try await fixture.host.agentCommand(
                .wait(timeoutMilliseconds: 1_000), credential: oldCredential,
                operationID: UUID())
            guard case .event(let event) = reply else { throw AgentOrchestrationError.unavailable }
            eventID = event.id
            await fixture.host.shutdown()
        }

        let restartedStore = try SessionStore(directory: catalogue, managed: true)
        let restarted = try fixture(generation: UUID(), store: restartedStore, clock: clock,
                                    launches: launches, controls: controls)
        await #expect(throws: AgentOrchestrationError.invalidCredential) {
            try await restarted.host.agentCommand(.list, credential: oldCredential,
                                                  operationID: UUID())
        }
        let families = try restartedStore.agentFamilies()
        let family = try #require(families.first)
        #expect(family.hostGeneration == restarted.host.generation)
        #expect(family.credentialHash != oldCredential)
        let events = try restartedStore.agentEvents(mainID: family.mainID)
        #expect(events.contains { $0.event.id == eventID },
                "Unresolved events keep their stable IDs across a Host restart")
        await restarted.host.shutdown()
    }

    // MARK: - Targeted resolution and notifications

    @Test func failureEscalatesOnlyAfterTenUnhandledMinutesAndTargetedStatusTreatsIt() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        let start = fixture.clock.now
        try updateStatus(fixture, childID: child, agent: .failed,
                         since: start, outcome: "boom", at: start)
        #expect(try notices(fixture).allSatisfy { $0.kind != .unhandledFailure })

        fixture.clock.advance(599)
        #expect(try notices(fixture).allSatisfy { $0.kind != .unhandledFailure })
        fixture.clock.advance(2)
        #expect(try notices(fixture).contains { $0.kind == .unhandledFailure })

        let claimed = try await fixture.host.agentCommand(
            .wait(timeoutMilliseconds: 1_000), credential: credential, operationID: UUID())
        guard case .event(let failure) = claimed, let claim = failure.claimID else {
            Issue.record("Expected a failure event")
            await fixture.host.shutdown(); return
        }
        _ = try await fixture.host.agentCommand(
            .acknowledgeEvent(eventID: failure.id, claimID: claim),
            credential: credential, operationID: UUID())
        #expect(try notices(fixture).contains { $0.kind == .unhandledFailure },
                "An ACK receipt must not resolve the 10-minute escalation")

        let status = try await fixture.host.agentCommand(
            .status(child: child), credential: credential, operationID: UUID())
        guard case .status(let value) = status else {
            Issue.record("Expected a child status")
            await fixture.host.shutdown(); return
        }
        #expect(value.lastTurnResult?.outcome == "boom")
        #expect(try notices(fixture).allSatisfy { $0.kind != .unhandledFailure },
                "Targeted status treats the exact failed revision")
        let wait = try await fixture.host.agentCommand(
            .wait(timeoutMilliseconds: 100), credential: credential, operationID: UUID())
        #expect(wait == .timedOut, "The failure event is treated with the status read")
        await fixture.host.shutdown()
    }

    @Test func permissionGateIsExactAndReplacedOrAnsweredRequestsClearIt() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        let start = fixture.clock.now
        try updateStatus(fixture, childID: child, agent: .waitingForInput,
                         since: start, at: start)
        _ = try fixture.store.recordAgentPermission(
            childID: child, requestID: "req-1", toolName: "Bash", summary: "ls",
            at: start)
        #expect(try notices(fixture).contains { $0.kind == .approvalRequired && $0.requestID == "req-1" })
        // A pending permission is exact request state, not a notice-based
        // block on every send. The agent may still message the child.
        let send = try await fixture.host.agentCommand(
            .send(child: child, text: "wait"), credential: credential, operationID: UUID())
        #expect(send == .accepted)
        await #expect(throws: AgentOrchestrationError.approvalRequired) {
            try await fixture.host.agentCommand(
                .permit(child: child, requestID: "other", decision: .allow),
                credential: credential, operationID: UUID())
        }
        let permit = try await fixture.host.agentCommand(
            .permit(child: child, requestID: "req-1", decision: .allow),
            credential: credential, operationID: UUID())
        #expect(permit == .accepted)
        #expect(fixture.controls.all.last?.2 == .permit(requestID: "req-1", decision: .allow))
        #expect(try notices(fixture).allSatisfy { $0.kind != .approvalRequired })
        #expect(try fixture.store.agentPendingRequest(childID: child, requestID: "req-1") == false)

        fixture.clock.advance(1)
        _ = try fixture.store.recordAgentPermission(
            childID: child, requestID: "req-2", toolName: "Read", summary: "/tmp/file",
            at: fixture.clock.now)
        #expect(try notices(fixture).contains { $0.kind == .approvalRequired && $0.requestID == "req-2" })
        fixture.clock.advance(1)
        _ = try fixture.store.recordAgentPermission(
            childID: child, requestID: "req-3", toolName: "Read", summary: "/tmp/other",
            at: fixture.clock.now)
        let open = try notices(fixture).filter { $0.kind == .approvalRequired }
        #expect(open.map(\.requestID) == ["req-3"],
                "Replacing the provider request resolves the old exact gate")
        await fixture.host.shutdown()
    }

    @Test func permissionProjectionClearsOnlyOnCompleteProviderEvidence() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        var record = try #require(try fixture.store.record(id: child))
        record.terminal.surface = .conversation
        let bridge = UUID(), root = HarnessSessionID("ses_root"), owner = HarnessSessionID("ses_owner")
        let now = fixture.clock.now
        let target = OpenCodeAttentionTarget(key: .init(bridgeID: bridge, kind: .permission,
            requestID: "per_exact", sessionID: owner), rootSessionID: root, firstObservedAt: now, admissionOrder: 1)
        var tabs = OpenCodeNativeTabsState(bridgeID: bridge, reportSequence: 1,
            snapshot: .init(layoutGeneration: 1, enabled: true, route: .session(root), tabs: [
                .init(sessionID: root, title: "root", active: true, busy: false, attention: true)
            ], canCreate: true, canReopen: false, complete: true), controlsAvailable: true, presentation: .native)
        record.terminal.openCodeNativeTabs = tabs
        record.terminal.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1,
            complete: true, navigationAvailable: true, targets: [target])
        try await fixture.host.persist(record, reconcileAgentPermissions: true)
        let notice = try #require(try notices(fixture).first { $0.kind == .approvalRequired })
        let dismissed = try await fixture.host.agentUI(.acknowledgeNotice(id: notice.id))
        #expect(dismissed.notices.isEmpty)
        #expect(dismissed.children.first?.pendingApprovalID == "per_exact")
        let pending = try fixture.store.agentPendingPermissions(childID: child, terminalID: record.terminal.id,
                                                                generation: record.generation)
        #expect(pending.first?.binding?.session == owner)
        #expect(try fixture.store.agentPendingPermissions(childID: child, terminalID: record.terminal.id,
                                                          generation: UUID()).isEmpty)

        tabs.reportSequence += 1
        tabs.snapshot.complete = false
        record.terminal.openCodeNativeTabs = tabs
        record.terminal.openCodeAttention?.targets = []
        record.terminal.openCodeAttention?.complete = false
        try await fixture.host.persist(record, reconcileAgentPermissions: true)
        #expect(try fixture.store.agentPendingRequest(childID: child, requestID: "per_exact"))

        tabs.reportSequence += 1
        tabs.snapshot.complete = true
        record.terminal.openCodeNativeTabs = tabs
        record.terminal.openCodeAttention?.complete = true
        try await fixture.host.persist(record, reconcileAgentPermissions: true)
        #expect(try !fixture.store.agentPendingRequest(childID: child, requestID: "per_exact"))
        await fixture.host.shutdown()
    }

    @Test func permissionReplayKeepsItsIdentityAfterAcknowledgedEventPruning() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        let mainID = try #require(try fixture.store.agentChildMain(child))
        let firstID = try fixture.store.recordAgentPermission(
            childID: child, requestID: "first", toolName: "Read", summary: "fixture", at: fixture.clock.now)
        for sequence in 1...501 {
            let event = try #require(try fixture.store.claimAgentEvent(
                mainID: mainID, operationID: UUID(), lease: 30, at: fixture.clock.now))
            let claim = try #require(event.event.claimID)
            _ = try fixture.store.acknowledgeAgentEvent(
                mainID: mainID, eventID: event.event.id, claimID: claim, at: fixture.clock.now)
            fixture.clock.advance(1)
            _ = try fixture.store.recordAgentPermission(
                childID: child, requestID: "next-\(sequence)", toolName: "Read",
                summary: "fixture", at: fixture.clock.now)
        }
        #expect(try fixture.store.agentEvents(mainID: mainID, limit: 1_000)
            .allSatisfy { $0.event.id != firstID })
        #expect(try fixture.store.recordAgentPermission(
            childID: child, requestID: "first", toolName: "Read", summary: "fixture",
            at: fixture.clock.now) == firstID)
        #expect(try !fixture.store.agentPendingRequest(childID: child, requestID: "first"))
        #expect(try fixture.store.agentPendingRequest(childID: child, requestID: "next-501"))
        await fixture.host.shutdown()
    }

    @Test func notifyUserIsDurableAndDeduplicated() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        for _ in 0..<2 {
            let reply = try await fixture.host.agentCommand(
                .notifyUser(message: "Integration is ready"), credential: credential,
                operationID: UUID())
            #expect(reply == .accepted)
        }
        let user = try notices(fixture).filter { $0.kind == .userRequested }
        #expect(user.count == 1)
        let snapshot = try await fixture.host.agentUI(.snapshot)
        #expect(snapshot.notices.count == 1)
        _ = try await fixture.host.agentUI(.acknowledgeNotice(id: user[0].id))
        #expect(try notices(fixture).allSatisfy { $0.kind != .userRequested })
        await fixture.host.shutdown()
    }

    @Test func acceptedStatusDeduplicatesReorderedAndStaleEvidence() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        let start = fixture.clock.now
        try updateStatus(fixture, childID: child, agent: .completed,
                         since: start, sequence: 5, outcome: "turn-1", at: start)
        try updateStatus(fixture, childID: child, agent: .completed,
                         since: start, sequence: 5, outcome: "turn-1", at: start)
        let main = try #require(try fixture.store.agentChildMain(child))
        let events = try fixture.store.agentEvents(mainID: main)
        #expect(events.filter { $0.event.kind == .completed }.count == 1,
                "The same accepted turn identity is one event")

        // A stale observation for the same turn, then a genuinely new turn.
        try updateStatus(fixture, childID: child, agent: .completed,
                         since: start.addingTimeInterval(-10), sequence: 5,
                         outcome: "turn-1", finished: start,
                         at: start.addingTimeInterval(-10))
        try updateStatus(fixture, childID: child, agent: .completed,
                         since: start.addingTimeInterval(10), sequence: 6,
                         outcome: "turn-2", at: start.addingTimeInterval(10))
        let updated = try fixture.store.agentEvents(mainID: main)
        #expect(updated.filter { $0.event.kind == .completed }.count == 2)
        #expect(try fixture.store.agentEvents(mainID: main).allSatisfy { $0.event.childID == child })
        await fixture.host.shutdown()
    }

    @Test func successfulSendTreatsOnlyItsOwnEarlierFailure() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await createMain(fixture)
        let credential = try #require(fixture.launches.mainCredentials.first)
        let child = try await spawnChild(fixture, credential: credential)
        let start = fixture.clock.now
        try updateStatus(fixture, childID: child, agent: .failed,
                         since: start, outcome: "boom", at: start)
        fixture.clock.advance(601)
        #expect(try notices(fixture).contains { $0.kind == .unhandledFailure })
        fixture.clock.advance(1)
        let reply = try await fixture.host.agentCommand(
            .send(child: child, text: "retry now"), credential: credential, operationID: UUID())
        #expect(reply == .accepted)
        #expect(try notices(fixture).allSatisfy { $0.kind != .unhandledFailure })
        await fixture.host.shutdown()
    }
}
