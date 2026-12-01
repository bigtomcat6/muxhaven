#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
import UserNotifications
@testable import MuxHavenMac

actor AgentOrchestrationTestClient: AgentOrchestrationClient {
    var info: HostRuntimeInfo?
    var family = AgentFamilySnapshot()
    /// Set to model a failed/unrelated Host family query without changing the
    /// catalogue or the active Host capability.
    var snapshotError: AgentOrchestrationError?
    private(set) var snapshotCalls = 0
    private(set) var snapshotFailures = 0
    private(set) var createCalls: [(request: AgentMainLaunchRequest, operationID: UUID)] = []
    private(set) var returnCalls: [SessionRecordID] = []
    private(set) var acknowledgedNotices: [UUID] = []
    private(set) var runtimeInfoCalls = 0

    init(info: HostRuntimeInfo? = nil) {
        self.info = info
    }

    func setInfo(_ value: HostRuntimeInfo?) { info = value }
    func setFamily(_ value: AgentFamilySnapshot) { family = value }
    func setSnapshotError(_ value: AgentOrchestrationError?) { snapshotError = value }

    func runtimeInfo() -> HostRuntimeInfo? {
        runtimeInfoCalls += 1
        return info
    }

    func createMain(_ request: AgentMainLaunchRequest, operationID: UUID) throws -> TerminalSession {
        createCalls.append((request, operationID))
        return TerminalSession(
            title: "Synthetic main", workingDirectory: request.workingDirectory,
            harness: .claudeCode, process: .running, recordID: SessionRecordID())
    }

    func snapshot() throws -> AgentFamilySnapshot {
        snapshotCalls += 1
        if let snapshotError {
            snapshotFailures += 1
            throw snapshotError
        }
        return family
    }

    func returnControl(child: SessionRecordID) { returnCalls.append(child) }
    func acknowledgeNotice(id: UUID) { acknowledgedNotices.append(id) }
}

/// Minimal Host boundary for the ordinary launch path: one synthetic terminal
/// per `create`, no attachments, process or socket.
private actor OrdinarySessionHost: TerminalHost {
    private var records: [TerminalSession] = []

    func create(_ spec: TerminalLaunchSpec) -> TerminalSession {
        let created = TerminalSession(
            title: "Synthetic ordinary", workingDirectory: spec.workingDirectory,
            harness: .shell, process: .running, recordID: SessionRecordID())
        records.append(created)
        return created
    }

    func sessions() -> [TerminalSession] { records }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
}

@MainActor
struct AgentOrchestrationModelTests {
    init() { _ = NSApplication.shared }

    final class NotificationRecorder {
        var requests: [UNNotificationRequest] = []
    }

    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func runtime(_ revision: Int?) -> HostRuntimeInfo {
        HostRuntimeInfo(buildIdentity: nil, hostID: UUID(), generation: UUID(),
                        agentOrchestrationRevision: revision)
    }

    private func makeModel(host: any TerminalHost, client: AgentOrchestrationTestClient,
                           recorder: NotificationRecorder) -> AppModel {
        let notifier = AttentionNotifier(send: { recorder.requests.append($0) })
        return AppModel(host: host, isDemo: false, notifier: notifier, agentClient: client)
    }

    private func activity(_ status: AgentStatus, since: Date) -> HarnessActivity {
        HarnessActivity(harness: .claudeCode, capabilities: [.started, .succeeded],
                        status: TerminalStatus(agent: status, monitoring: .live, since: since))
    }

    private func session(_ id: TerminalSessionID = TerminalSessionID(), record: SessionRecordID,
                         title: String, status: AgentStatus, since: Date = Date(timeIntervalSince1970: 1_000),
                         harness: HarnessKind = .claudeCode,
                         process: TerminalProcessState = .running) -> TerminalSession {
        TerminalSession(
            id: id, title: title, workingDirectory: "/tmp/agent-\(record.rawValue)",
            harness: harness, activity: activity(status, since: since),
            process: process, createdAt: since, lastActivityAt: since, recordID: record)
    }

    private func makeChild(_ record: SessionRecordID, terminal: TerminalSessionID,
                       parent: SessionRecordID, title: String = "Synthetic child",
                       status: AgentStatus = .working, active: Bool = true,
                       pendingApprovalID: String? = nil) -> AgentChildStatus {
        AgentChildStatus(
            parentID: parent, childID: record, terminalID: terminal, title: title,
            activity: status, isActive: active, isUserControlled: false,
            pendingApprovalID: pendingApprovalID, latestUpdate: "Synthetic latest update",
            pendingRequestDescriptions: pendingApprovalID == nil ? [] : ["Synthetic approval"],
            changedFiles: ["/tmp/agent-file"])
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for condition")
            await Task.yield()
        }
    }

    @Test func oldHostKeepsAgentActionsAndProjectionAbsent() async {
        let client = AgentOrchestrationTestClient(info: runtime(nil))
        let recorder = NotificationRecorder()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)

        await model.refreshAgentOrchestrationSupport()
        #expect(!model.agentOrchestrationSupport)
        #expect(model.agentFamily == nil)
        #expect(await client.snapshotCalls == 0)

        await model.newAgentMain()
        #expect(model.launchError == Strings.agentOrchestrationUnsupported)
        #expect(await client.createCalls.isEmpty)

        // A snapshot can never be applied without the negotiated revision.
        model.applyAgentFamily(AgentFamilySnapshot(mainIDs: [SessionRecordID()]))
        #expect(model.agentFamily == nil)
        #expect(recorder.requests.isEmpty)
    }

    @Test func newMainLaunchesOnlyAfterTheActiveHostAdvertisesRevisionOne() async throws {
        let client = AgentOrchestrationTestClient(info: runtime(1))
        let recorder = NotificationRecorder()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)

        await model.newAgentMain()
        model.stopAgentOrchestrationPolling()

        #expect(model.launchError == nil)
        let calls = await client.createCalls
        let call = try #require(calls.first)
        #expect(call.request.workingDirectory == model.suggestedDirectory.path)
        #expect(model.sessions.count == 1)
        guard case .session(let id) = model.route else {
            Issue.record("Expected the created main to open")
            return
        }
        #expect(id == model.sessions[0].id)
    }

    @Test func unknownRuntimeRevisionIsAlsoUnsupported() async {
        let client = AgentOrchestrationTestClient(info: runtime(2))
        let recorder = NotificationRecorder()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        await model.refreshAgentOrchestrationSupport()
        #expect(!model.agentOrchestrationSupport)
        await model.newAgentMain()
        #expect(model.launchError == Strings.agentOrchestrationUnsupported)
    }

    @Test func ordinaryChildTransitionsAreSuppressedAndMainWaitingYieldsToActiveChild() async throws {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working, since: t0)
        let child = session(childID, record: childRecord, title: "Child", status: .working,
                            since: t0.addingTimeInterval(1), harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, child])

        model.agentOrchestrationSupport = true
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord], children: [makeChild(childRecord, terminal: childID, parent: mainRecord)]))

        // No ordinary transition of an active child reaches the user.
        let completed = session(childID, record: childRecord, title: "Child", status: .completed,
                                since: t0.addingTimeInterval(10), harness: .opencode)
        model.announce([completed], previous: [child.id: child])
        let waiting = session(childID, record: childRecord, title: "Child", status: .waitingForInput,
                              since: t0.addingTimeInterval(20), harness: .opencode)
        model.announce([waiting], previous: [completed.id: completed])
        await Task.yield()
        #expect(recorder.requests.isEmpty)

        // A main with an active child yields its waiting notice...
        let mainWaiting = session(mainID, record: mainRecord, title: "Main", status: .waitingForInput,
                                  since: t0.addingTimeInterval(30))
        model.announce([mainWaiting], previous: [main.id: main])
        await Task.yield()
        #expect(recorder.requests.isEmpty)

        // ...while its other outcomes remain visible to the existing policy.
        let mainCompleted = session(mainID, record: mainRecord, title: "Main", status: .completed,
                                    since: t0.addingTimeInterval(40))
        model.announce([mainCompleted], previous: [mainWaiting.id: mainWaiting])
        try await waitUntil { recorder.requests.count == 1 }
        #expect(recorder.requests.first?.content.subtitle == Strings.completed)
    }

    @Test func newSessionNoticeWaitsForOneSnapshotThenChildSuppressionApplies() async throws {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let childID = TerminalSessionID()
        let waitingChild = session(childID, record: childRecord, title: "Child", status: .waitingForInput,
                                   since: t0.addingTimeInterval(5), harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        await client.setFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord, status: .waitingForInput)]))
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.agentOrchestrationSupport = true

        model.apply([waitingChild])
        #expect(recorder.requests.isEmpty)
        try await waitUntil { await client.snapshotCalls > 0 }
        try await waitUntil { model.agentFamily != nil }
        #expect(recorder.requests.isEmpty)

        // A new unrelated session is only delayed until the snapshot says it is
        // not a child; its ordinary notification is then delivered.
        let otherRecord = SessionRecordID()
        let other = session(record: otherRecord, title: "Other", status: .completed,
                            since: t0.addingTimeInterval(8))
        await client.setFamily(AgentFamilySnapshot(mainIDs: [mainRecord]))
        model.apply([waitingChild, other])
        #expect(recorder.requests.isEmpty)
        try await waitUntil { recorder.requests.count == 1 }
        #expect(recorder.requests.first?.content.subtitle == Strings.completed)
    }

    @Test func ordinaryLaunchedSessionNoticeDoesNotWaitForAFailingFamilySnapshot() async throws {
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient(info: runtime(1))
        await client.setSnapshotError(.unavailable)
        let host = OrdinarySessionHost()
        let model = makeModel(host: host, client: client, recorder: recorder)
        defer { model.stopAgentOrchestrationPolling() }
        await model.refreshAgentOrchestrationSupport()
        #expect(model.agentOrchestrationSupport)

        // The family query is already failing when the user launches an
        // ordinary terminal. That create path proves the session is not a
        // Host-owned child, so its later transition must not wait for a
        // snapshot that may never answer.
        try await waitUntil { await client.snapshotFailures > 0 }
        try await waitUntil { model.agentOrchestrationProblem != nil }
        await model.newShell()
        let launched = try #require(model.sessions.first)
        #expect(model.agentClassifiedSessionIDs.contains(launched.id))

        let record = try #require(launched.recordID)
        let completed = session(launched.id, record: record, title: "Ordinary",
                                status: .completed, since: t0.addingTimeInterval(10))
        model.apply([completed])
        try await waitUntil { recorder.requests.count == 1 }
        #expect(recorder.requests.first?.content.subtitle == Strings.completed)
        #expect(model.agentDeferredAnnouncements[launched.id] == nil)
    }

    @Test func failingFamilySnapshotStillHoldsAnUnprovenSessionNotice() async throws {
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient(info: runtime(1))
        await client.setSnapshotError(.unavailable)
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        defer { model.stopAgentOrchestrationPolling() }
        await model.refreshAgentOrchestrationSupport()
        #expect(model.agentOrchestrationSupport)

        // A session this window did not launch has no proof yet: it could be a
        // just-created Host-owned child, so its notice stays held while the
        // snapshot fails instead of leaking as an ordinary alert.
        let record = SessionRecordID(), id = TerminalSessionID()
        let working = session(id, record: record, title: "Unproven", status: .working)
        model.apply([working])
        let waiting = session(id, record: record, title: "Unproven", status: .waitingForInput,
                              since: t0.addingTimeInterval(10))
        model.apply([waiting])
        try await waitUntil { await client.snapshotFailures > 0 }
        try await waitUntil { model.agentOrchestrationProblem != nil }
        try await waitUntil { !model.agentRefreshInFlight }
        await Task.yield()
        #expect(recorder.requests.isEmpty)
        #expect(model.agentDeferredAnnouncements[id]?.count == 1)

        // Once a snapshot answers, the held notice is delivered as ordinary.
        await client.setSnapshotError(nil)
        await model.refreshAgentFamily()
        try await waitUntil { recorder.requests.count == 1 }
        #expect(recorder.requests.first?.content.subtitle == Strings.waitingForYou)
        #expect(model.agentDeferredAnnouncements[id] == nil)
    }

    @Test func multiplexedAttentionUsesTheTerminalOwnersFamilyEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try HostDirectoryStore(directory: root.appendingPathComponent("Directory"))
        let ordinary = session(record: SessionRecordID(), title: "Restored ordinary", status: .completed)
        let child = session(record: SessionRecordID(), title: "Healthy owner's child", status: .waitingForInput)
        let unknownChild = session(record: SessionRecordID(), title: "Failed owner's child", status: .waitingForInput)
        let main = SessionRecordID()
        let notice = AgentNotice(id: UUID(), parentID: main, childID: nil, kind: .userRequested,
                                 message: "Retained notice", requestID: nil, createdAt: t0)
        let childStatus = makeChild(try #require(child.recordID), terminal: TerminalSessionID(), parent: main)

        func register(_ keyDigit: String, rows: [TerminalSession], family: AgentFamilySnapshot?) async throws
            -> (HostBuildKey, StubPeer) {
            let key = try HostBuildKey(rawValue: String(repeating: keyDigit, count: 64))
            let owner = HostReference(hostID: UUID(), generation: UUID())
            let info = HostRuntimeInfo(buildIdentity: RuntimeBuildIdentity(
                version: "1", build: "1", hostBuild: HostBuildIdentity(key: key, inputsSchema: 1)),
                hostID: owner.hostID, generation: owner.generation, agentOrchestrationRevision: 1)
            try await directory.register(HostRuntimeRecord(
                key: key, hostID: owner.hostID, namespace: HostDeploymentNamespace.production,
                bundleRelativePath: keyDigit, phase: .ready))
            try await directory.activate(key, order: nil,
                                         expectedRevision: try await directory.snapshot().revision, explicit: true)
            for row in rows {
                try await directory.publishCurrentRouteForTesting(
                    recordID: try #require(row.recordID),
                    current: HostedTerminalReference(host: owner, terminalID: row.id), revision: 1)
            }
            return (key, StubPeer(info: info, rows: rows, family: family))
        }

        let (healthyKey, healthy) = try await register("b", rows: [ordinary, child],
            family: AgentFamilySnapshot(mainIDs: [main], children: [childStatus], notices: [notice]))
        // This peer is queried first and advertises support, but its family read fails.
        let (failedKey, failed) = try await register("a", rows: [unknownChild], family: nil)
        let host = MultiplexedTerminalHost(directory: directory) { record in
            if record.key == healthyKey { return healthy }
            if record.key == failedKey { return failed }
            throw TerminalHostError.notRunning
        }
        let recorder = NotificationRecorder()
        let model = AppModel(host: host, isDemo: false,
                             notifier: AttentionNotifier(send: { recorder.requests.append($0) }))
        defer { model.stopAgentOrchestrationPolling() }
        await model.refreshAgentOrchestrationSupport()
        await model.refreshSessionCatalogue()
        #expect(Set(model.sessions.map(\.id)) == [ordinary.id, child.id, unknownChild.id])
        await model.refreshAgentFamily()
        try await waitUntil { !model.agentRefreshInFlight && model.agentScheduledRefresh == nil }
        await Task.yield()

        let ordinaryRequests = recorder.requests.filter { $0.content.userInfo["agentNotice"] == nil }
        #expect(ordinaryRequests.map(\.content.subtitle) == [Strings.completed])
        #expect(recorder.requests.contains { $0.identifier == "agent-notice-\(notice.id.uuidString)" })
        #expect(model.agentOrchestrationProblem != nil)
        #expect(model.agentDeferredAnnouncements[unknownChild.id]?.count == 1)
        try await waitUntil {
            model.agentAcknowledgedNotices.contains(notice.id) && !model.agentPendingNoticeAcks.contains(notice.id)
        }

        // Losing active-host compatibility is not proof about this child.
        model.updateAgentOrchestrationSupport(false)
        #expect(model.agentDeferredAnnouncements[unknownChild.id]?.count == 1)

        // Recovery resolves the held transition as a child, not an ordinary alert.
        let unknownMain = SessionRecordID()
        let nowKnown = makeChild(try #require(unknownChild.recordID), terminal: unknownChild.id, parent: unknownMain)
        await failed.setFamily(AgentFamilySnapshot(mainIDs: [unknownMain], children: [nowKnown]))
        await model.refreshAgentFamily()
        try await waitUntil { !model.agentRefreshInFlight && model.agentScheduledRefresh == nil }
        await Task.yield()
        #expect(model.agentOrchestrationProblem == nil)
        #expect(model.agentDeferredAnnouncements.isEmpty)
        #expect(recorder.requests.count == 2)
    }

    @Test func adoptingARacedCatalogueRowReleasesItsHeldOrdinaryNotice() async throws {
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient(info: runtime(1))
        await client.setSnapshotError(.unavailable)
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        defer { model.stopAgentOrchestrationPolling() }
        await model.refreshAgentOrchestrationSupport()
        #expect(model.agentOrchestrationSupport)

        let record = SessionRecordID(), id = TerminalSessionID()
        let working = session(id, record: record, title: "Raced", status: .working)
        model.apply([working])
        let waiting = session(id, record: record, title: "Raced", status: .waitingForInput,
                              since: t0.addingTimeInterval(10))
        model.apply([waiting])
        #expect(recorder.requests.isEmpty)
        #expect(model.agentDeferredAnnouncements[id]?.count == 1)

        // The catalogue row can precede the creation call's adoption. Adoption
        // proves the session ordinary and releases the transition it held.
        model.adopt(waiting, launchedIn: "/tmp/agent-raced")
        try await waitUntil { recorder.requests.count == 1 }
        #expect(recorder.requests.first?.content.subtitle == Strings.waitingForYou)
        #expect(model.agentDeferredAnnouncements[id] == nil)
    }

    @Test func agentMainAdoptionStillWaitsForTheFamilySnapshot() async throws {
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient(info: runtime(1))
        await client.setSnapshotError(.unavailable)
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        defer { model.stopAgentOrchestrationPolling() }
        await model.newAgentMain()
        let main = try #require(model.sessions.first)
        #expect(!model.agentClassifiedSessionIDs.contains(main.id))
        try await waitUntil { await client.snapshotFailures > 0 }
        try await waitUntil { model.agentOrchestrationProblem != nil }

        // An agent main is not an ordinary launch. Its waiting notice still
        // waits for the snapshot that can prove its record is a main.
        let record = try #require(main.recordID)
        let waiting = session(main.id, record: record, title: "Main",
                              status: .waitingForInput, since: t0.addingTimeInterval(10))
        model.apply([waiting])
        await Task.yield()
        #expect(recorder.requests.isEmpty)
        #expect(model.agentDeferredAnnouncements[main.id]?.count == 1)
    }

    @Test func midUpdateChildCompletionBeforeTheSnapshotIsDeferred() async throws {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working, since: t0)
        let child = session(childID, record: childRecord, title: "Child", status: .working,
                            since: t0.addingTimeInterval(1), harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, child])
        model.agentOrchestrationSupport = true
        await client.setFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord, status: .completed)]))

        // The child's first catalogue row had no transition. Its completion
        // arrives before any family snapshot; it must still be deferred.
        let completed = session(childID, record: childRecord, title: "Child", status: .completed,
                                since: t0.addingTimeInterval(10), harness: .opencode)
        model.announce([completed], previous: [child.id: child])
        #expect(recorder.requests.isEmpty)
        try await waitUntil { await client.snapshotCalls > 0 }
        try await waitUntil { model.agentFamily != nil }
        await Task.yield()
        #expect(recorder.requests.isEmpty)
    }

    @Test func confirmedOldHostKeepsLegacyOrdinaryNotifications() async throws {
        let childRecord = SessionRecordID(), childID = TerminalSessionID()
        let child = session(childID, record: childRecord, title: "Child", status: .working,
                            since: t0, harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient(info: runtime(nil))
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([child])
        await model.refreshAgentOrchestrationSupport()
        #expect(!model.agentOrchestrationSupport)

        let completed = session(childID, record: childRecord, title: "Child", status: .completed,
                                since: t0.addingTimeInterval(10), harness: .opencode)
        model.announce([completed], previous: [child.id: child])
        try await waitUntil { recorder.requests.count == 1 }
        #expect(recorder.requests.first?.content.subtitle == Strings.completed)
    }

    @Test func agentNoticesRespectMuteButNotTheSelectedMainVisibility() async throws {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let childSession = session(childID, record: childRecord, title: "Child", status: .working,
                                   harness: .opencode)
        let notice = AgentNotice(
            parentID: mainRecord, kind: .userRequested,
            message: "Explicit user request", createdAt: t0)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, childSession])
        model.agentOrchestrationSupport = true
        model.windowIsKey = true
        model.route = .session(mainID)

        // Visible selection alone never drops an explicit Host notice.
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord], children: [],
            notices: [notice]))
        try await waitUntil { recorder.requests.count == 1 }
        try await waitUntil { await client.acknowledgedNotices == [notice.id] }

        // The existing group mute applies to a later notice.
        let group = try #require(model.store.entries[mainID]?.group)
        model.setMuted(group, true)
        let mutedNotice = AgentNotice(
            parentID: mainRecord, kind: .userRequested,
            message: "Muted request", createdAt: t0.addingTimeInterval(10))
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord], children: [], notices: [mutedNotice]))
        await Task.yield()
        #expect(recorder.requests.count == 1)
        #expect(await client.acknowledgedNotices == [notice.id])

        model.setMuted(group, false)
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord], children: [], notices: [mutedNotice]))
        try await waitUntil { recorder.requests.count == 2 }
    }

    @Test func visibleExactApprovalDoesNotDuplicateAndPostsAfterLeaving() async throws {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let childSession = session(childID, record: childRecord, title: "Child", status: .working)
        let notice = AgentNotice(
            parentID: mainRecord, childID: childRecord, kind: .approvalRequired,
            message: "Visible approval", requestID: "request-1", createdAt: t0)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, childSession])
        model.agentOrchestrationSupport = true
        model.windowIsKey = true
        model.windowIsVisible = true
        model.route = .session(childID)

        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord,
                                 status: .waitingForInput, pendingApprovalID: "request-1")],
            notices: [notice]))
        await Task.yield()
        #expect(recorder.requests.isEmpty)
        #expect(await client.acknowledgedNotices.isEmpty)

        model.route = .home
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord,
                                 status: .waitingForInput, pendingApprovalID: "request-1")],
            notices: [notice]))
        try await waitUntil { recorder.requests.count == 1 }
        try await waitUntil { await client.acknowledgedNotices == [notice.id] }
        #expect(AttentionNotifier.decodeAgentNotice(recorder.requests[0].content.userInfo) == notice)
    }

    @Test func noticesPostOnceAndAcknowledgeOnlyAfterAcceptance() async throws {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let childSession = session(childID, record: childRecord, title: "Child", status: .working,
                                   harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let notice = AgentNotice(
            parentID: mainRecord, childID: childRecord, kind: .approvalRequired,
            message: "Synthetic approval", requestID: "request-1", createdAt: t0)
        await client.setFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord,
                              status: .waitingForInput, pendingApprovalID: "request-1")],
            notices: [notice]))
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, childSession])
        model.agentOrchestrationSupport = true

        model.applyAgentFamily(try await client.snapshot())
        // The send callback is synchronous, but acceptance is reported on the
        // next main-actor turn; acknowledgement must not precede it.
        #expect(await client.acknowledgedNotices.isEmpty)
        try await waitUntil { await client.acknowledgedNotices == [notice.id] }
        #expect(recorder.requests.count == 1)
        let request = try #require(recorder.requests.first)
        #expect(request.content.title == Strings.agentNoticeTitle(.approvalRequired))
        #expect(request.content.body == "Synthetic approval")
        #expect(request.content.subtitle == model.displayName(main))
        #expect(AttentionNotifier.decodeAgentNotice(request.content.userInfo) == notice)

        // A repeated durable notice is neither posted nor acknowledged twice.
        model.applyAgentFamily(try await client.snapshot())
        await Task.yield()
        #expect(recorder.requests.count == 1)
        #expect(await client.acknowledgedNotices == [notice.id])
    }

    @Test func failureNoticeExistsOnlyWhenTheHostSuppliesIt() async throws {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let childSession = session(childID, record: childRecord, title: "Child", status: .working,
                                   harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, childSession])
        model.agentOrchestrationSupport = true
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord, status: .failed)]))

        // A failed child status without a Host notice never becomes a GUI failure notice.
        let failed = session(childID, record: childRecord, title: "Child", status: .failed,
                             since: t0.addingTimeInterval(10), harness: .opencode)
        model.announce([failed], previous: [childSession.id: childSession])
        await Task.yield()
        #expect(recorder.requests.isEmpty)

        let notice = AgentNotice(
            parentID: mainRecord, childID: childRecord, kind: .unhandledFailure,
            message: "Durable failure notice", createdAt: t0.addingTimeInterval(600))
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord, status: .failed)],
            notices: [notice]))
        try await waitUntil { recorder.requests.count == 1 }
        #expect(recorder.requests.first?.content.title == Strings.agentNoticeTitle(.unhandledFailure))
    }

    @Test func noticeClicksOpenTheMainAndTheExactChildRequestOwner() {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let childSession = session(childID, record: childRecord, title: "Child", status: .waitingForInput,
                                   harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, childSession])
        model.agentOrchestrationSupport = true
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord,
                              status: .waitingForInput, pendingApprovalID: "request-1")]))

        model.openAgentNotice(AgentNotice(
            parentID: mainRecord, kind: .userRequested, message: "Notify user", createdAt: t0))
        #expect(model.route == .session(mainID))

        model.openAgentNotice(AgentNotice(
            parentID: mainRecord, childID: childRecord, kind: .approvalRequired,
            message: "Approve", requestID: "request-1", createdAt: t0))
        #expect(model.route == .session(childID))
    }

    @Test func approvalNoticeFocusesTheExactChildRequestWithoutTabTakeover() async throws {
        let host = OpenCodeRecordingHost()
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let template = OpenCodeTabsPresentationTests.session()
        let bridge = try #require(template.openCodeNativeTabs?.bridgeID)
        var childSession = TerminalSession(
            id: childID, title: "Child", workingDirectory: "/tmp/agent-child",
            harness: .opencode, process: .running, recordID: childRecord)
        childSession.openCodeNativeTabs = template.openCodeNativeTabs
        let olderKey = OpenCodeAttentionKey(
            bridgeID: bridge, kind: .permission, requestID: "older-request",
            sessionID: HarnessSessionID("ses-other"))
        let key = OpenCodeAttentionKey(
            bridgeID: bridge, kind: .permission, requestID: "request-1",
            sessionID: HarnessSessionID("ses-child"))
        childSession.openCodeAttention = OpenCodeAttentionState(
            bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true,
            targets: [
                OpenCodeAttentionTarget(
                    key: olderKey, rootSessionID: HarnessSessionID("ses-other"),
                    firstObservedAt: t0, admissionOrder: 1),
                OpenCodeAttentionTarget(
                    key: key, rootSessionID: HarnessSessionID("ses-child"),
                    firstObservedAt: t0.addingTimeInterval(1), admissionOrder: 2)
            ])
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: host, client: client, recorder: recorder)
        model.apply([main, childSession])
        model.agentOrchestrationSupport = true
        model.applyAgentFamily(AgentFamilySnapshot(
            mainIDs: [mainRecord],
            children: [makeChild(childRecord, terminal: childID, parent: mainRecord,
                                 status: .waitingForInput, pendingApprovalID: "request-1")]))

        // The snapshot may be missing while the durable child and its exact
        // request are already known. The click must wait for that request's
        // attachment instead of opening the main or the older pending target.
        model.agentFamily = AgentFamilySnapshot()
        model.openAgentNotice(AgentNotice(
            parentID: mainRecord, childID: childRecord, kind: .approvalRequired,
            message: "Approve", requestID: "request-1", createdAt: t0))
        #expect(model.route == .session(childID))
        await Task.yield()
        #expect(await host.operations.isEmpty)

        let attachment = UUID()
        model.reportOpenCodeTabsAttachment(childID, attachmentID: attachment)
        await model.reportControl(childID, controlling: true, attachmentID: attachment)
        try await waitUntil { await host.operations.count == 1 }
        let operation = try #require(await host.operations.first?.operation)
        #expect(operation == .focusAttention(OpenCodeAttentionNavigation(
            bridgeID: bridge, scopeGeneration: 1, key: key)))
        #expect(model.route == .session(childID))
        #expect(await host.takeControls == 0)
        #expect(await host.creates == 0)
        #expect(await host.terminations == 0)
    }

    @Test func childRowsFollowTheStableRecordAndHideEveryOldLifetime() async {
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), oldID = TerminalSessionID(), newID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let oldChild = session(oldID, record: childRecord, title: "Old child", status: .completed,
                               since: t0, harness: .opencode, process: .exited(code: 0))
        let newChild = session(newID, record: childRecord, title: "New child", status: .working,
                               since: t0.addingTimeInterval(10), harness: .opencode)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: UnavailableTerminalHost(), client: client, recorder: recorder)
        model.apply([main, oldChild, newChild])
        model.agentOrchestrationSupport = true
        let stale = AgentChildStatus(
            parentID: mainRecord, childID: childRecord, terminalID: oldID,
            title: "Snapshot title", activity: .working, isActive: true)
        model.applyAgentFamily(AgentFamilySnapshot(mainIDs: [mainRecord], children: [stale]))

        // The current live record supplies the name and target even though the
        // snapshot still names the previous terminal.
        #expect(model.agentChildName(stale) == "New child")
        #expect(model.isPlacedAgentChild(oldChild))
        #expect(model.isPlacedAgentChild(newChild))
        #expect(model.agentChildren(of: main) == [stale])
        model.openAgentChild(stale)
        #expect(model.route == .session(newID))
    }

    @Test func childNavigationAndReturnUseTheStableRecordWithoutTabTakeover() async {
        let host = OpenCodeRecordingHost()
        let mainRecord = SessionRecordID(), childRecord = SessionRecordID()
        let mainID = TerminalSessionID(), childID = TerminalSessionID()
        let main = session(mainID, record: mainRecord, title: "Main", status: .working)
        let childSession = session(childID, record: childRecord, title: "Child", status: .working,
                                   harness: .opencode)
        let agentChild = makeChild(childRecord, terminal: childID, parent: mainRecord)
        let recorder = NotificationRecorder()
        let client = AgentOrchestrationTestClient()
        let model = makeModel(host: host, client: client, recorder: recorder)
        model.apply([main, childSession])
        model.agentOrchestrationSupport = true
        model.applyAgentFamily(AgentFamilySnapshot(mainIDs: [mainRecord], children: [agentChild]))

        #expect(model.agentChildren(of: main) == [agentChild])
        #expect(model.isPlacedAgentChild(childSession))
        model.openAgentChild(agentChild)
        #expect(model.route == .session(childID))

        let replacementID = TerminalSessionID()
        let replacement = session(replacementID, record: mainRecord, title: "Main replacement", status: .working,
                                  since: t0.addingTimeInterval(10))
        model.apply([replacement, childSession])
        await model.returnAgentChildToMain(agentChild)
        #expect(await client.returnCalls == [childRecord])
        #expect(model.route == .session(replacementID))
        #expect(await host.takeControls == 0)
        #expect(await host.operations.isEmpty)
        #expect(await host.creates == 0)
        #expect(await host.terminations == 0)
    }

    @Test func agentPresentationStringsResolveInBothLocales() throws {
        let keys = [
            "New Main Session", "Agent children", "Return to Main",
            "Return control to the main agent", "Latest update",
            "This Host does not support agent orchestration. Update the background Host before starting a main session.",
            "Agent orchestration is temporarily unavailable.", "Couldn't start the main agent.",
            "The child agent terminal is no longer available.", "Could not return control to the main agent.",
            "The main agent session is no longer available.", "Agent needs you", "Approval required",
            "Agent task failed", "An agent main asked for your attention.",
            "An agent child is waiting for approval.",
            "An agent child stopped after an unhandled failure."
        ]
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Apps/MuxHavenMac")
        for locale in ["en", "zh-Hans"] {
            let table = try #require(NSDictionary(contentsOf: app.appending(
                path: "Resources/\(locale).lproj/Localizable.strings")) as? [String: String])
            for key in keys { #expect(table[key]?.isEmpty == false, "Missing \(locale): \(key)") }
        }

        let statuses: [AgentStatus] = [.idle, .working, .retrying, .waitingForInput,
                                       .completed, .failed, .cancelled, .disconnected]
        for status in statuses { #expect(!Strings.agentStatus(status).isEmpty) }
        #expect(Strings.agentStatus(.waitingForInput) == Strings.waitingForYou)
        #expect(Strings.agentStatus(.disconnected) == Strings.monitoringLost)
        for kind in [AgentNotice.Kind.userRequested, .approvalRequired, .unhandledFailure] {
            #expect(!Strings.agentNoticeTitle(kind).isEmpty)
            #expect(!Strings.agentNoticeFallback(kind).isEmpty)
        }
    }
}
#endif
