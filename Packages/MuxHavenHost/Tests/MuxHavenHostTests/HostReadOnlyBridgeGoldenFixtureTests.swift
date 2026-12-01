#if canImport(Darwin)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Language-neutral JSON payloads for the read-only Host bridge wire.
///
/// The fixtures live at the repository path `Tests/Fixtures/observe-wire/host`
/// so other implementations can read the same bytes. Production Host sockets
/// encode with a fresh `JSONEncoder` and no output formatting; Foundation does
/// not promise a dictionary key order, so these tests add only `.sortedKeys` to
/// get stable bytes. Values, number encoding and optional omission are unchanged.
/// The read-only bridge sends `hello`, `list` and `preview`; it expects `hello`,
/// `sessions`, `preview` and `failure` replies. The failure fixtures cover the
/// normally emitted paths: an incompatible hello, a Host generation change on
/// list, and an unknown or non-PTY preview target.
@Suite("Read-only Host bridge golden fixtures")
struct HostReadOnlyBridgeGoldenFixtureTests {
    private static let fixtureDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/Fixtures/observe-wire/host")

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent(name))
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func expectBody(_ decoded: HostResponse.Body,
                            equals expected: HostResponse.Body,
                            fixture: String) {
        switch (decoded, expected) {
        case (.hello(let actual), .hello(let wanted)):
            expectHello(actual, equals: wanted, fixture: fixture)
        case (.sessions(let actual, let actualMore), .sessions(let wanted, let wantedMore)):
            #expect(actual == wanted, "\(fixture) sessions")
            #expect(actualMore == wantedMore, "\(fixture) moreHistoryAvailable")
        case (.preview(let actual), .preview(let wanted)):
            #expect(actual == wanted, "\(fixture) preview")
        case (.failure(let actual), .failure(let wanted)):
            #expect(actual == wanted, "\(fixture) failure")
        default:
            Issue.record("\(fixture) decoded body case differs")
        }
    }

    /// `HostHello` is deliberately not Equatable in production; compare its
    /// stored fields directly so the fixture test does not need a production
    /// conformance.
    private func expectHello(_ decoded: HostHello,
                             equals expected: HostHello,
                             fixture: String) {
        #expect(decoded.version == expected.version, "\(fixture) version")
        #expect(decoded.hostID == expected.hostID, "\(fixture) hostID")
        #expect(decoded.generation == expected.generation, "\(fixture) generation")
        #expect(decoded.discoveryRevision == expected.discoveryRevision,
                "\(fixture) discoveryRevision")
        #expect(decoded.openCodeTabAttentionRevision == expected.openCodeTabAttentionRevision,
                "\(fixture) openCodeTabAttentionRevision")
        #expect(decoded.openCodeNativeTabsRevision == expected.openCodeNativeTabsRevision,
                "\(fixture) openCodeNativeTabsRevision")
        #expect(decoded.openCodeLaunchRevision == expected.openCodeLaunchRevision,
                "\(fixture) openCodeLaunchRevision")
        #expect(decoded.repositoryRevision == expected.repositoryRevision,
                "\(fixture) repositoryRevision")
        #expect(decoded.worktreeRevision == expected.worktreeRevision,
                "\(fixture) worktreeRevision")
        #expect(decoded.openCodeSharedServiceRevision == expected.openCodeSharedServiceRevision,
                "\(fixture) openCodeSharedServiceRevision")
        #expect(decoded.openCodeConversationRevision == expected.openCodeConversationRevision,
                "\(fixture) openCodeConversationRevision")
        #expect(decoded.hostLifecycleRevision == expected.hostLifecycleRevision,
                "\(fixture) hostLifecycleRevision")
        #expect(decoded.recordTransferRevision == expected.recordTransferRevision,
                "\(fixture) recordTransferRevision")
        #expect(decoded.maintenanceRevision == expected.maintenanceRevision,
                "\(fixture) maintenanceRevision")
        #expect(decoded.surfaceLifecycleRevision == expected.surfaceLifecycleRevision,
                "\(fixture) surfaceLifecycleRevision")
        #expect(decoded.buildIdentity == expected.buildIdentity, "\(fixture) buildIdentity")
    }

    @Test("Bridge request fixtures match production values")
    func requests() throws {
        for item in ObserveWireHostFixtureValues.requests {
            let expected = item.value
            let data = try fixture(item.file)
            #expect(try canonical(expected) == data, "\(item.file)")
            let decoded = try JSONDecoder().decode(HostRequest.self, from: data)
            #expect(decoded.id == expected.id, "\(item.file) id")
            #expect(decoded.generation == expected.generation, "\(item.file) generation")
            #expect(decoded.issuedAt == expected.issuedAt, "\(item.file) issuedAt")
            #expect(decoded.operation == expected.operation, "\(item.file) operation")
        }
    }

    @Test("Bridge response fixtures match production values")
    func responses() throws {
        for item in ObserveWireHostFixtureValues.responses {
            let expected = item.value
            let data = try fixture(item.file)
            #expect(try canonical(expected) == data, "\(item.file)")
            let decoded = try JSONDecoder().decode(HostResponse.self, from: data)
            #expect(decoded.id == expected.id, "\(item.file) id")
            #expect(decoded.generation == expected.generation, "\(item.file) generation")
            #expect(decoded.sequence == expected.sequence, "\(item.file) sequence")
            expectBody(decoded.body, equals: expected.body, fixture: item.file)
        }
    }

    @Test("Nested catalogue and provenance values remain typed")
    func nestedShapes() throws {
        let helloData = try fixture("response-hello.json")
        let hello = try JSONDecoder().decode(HostResponse.self, from: helloData)
        guard case .hello(let provenance) = hello.body else {
            Issue.record("response-hello.json is not a hello response")
            return
        }
        #expect(provenance.version == 1)
        #expect(provenance.hostID == ObserveWireHostFixtureValues.hostID)
        #expect(provenance.buildIdentity?.statusRevision == 5)
        #expect(provenance.buildIdentity?.hostBuild?.inputsSchema == 1)

        let minimalHelloData = try fixture("response-hello-minimal.json")
        let minimalHello = try JSONDecoder().decode(HostResponse.self, from: minimalHelloData)
        guard case .hello(let legacyProvenance) = minimalHello.body else {
            Issue.record("response-hello-minimal.json is not a hello response")
            return
        }
        #expect(legacyProvenance.version == 1)
        #expect(legacyProvenance.buildIdentity == nil)

        let sessionsData = try fixture("response-sessions.json")
        let sessions = try JSONDecoder().decode(HostResponse.self, from: sessionsData)
        guard case .sessions(let catalogue, let moreHistory) = sessions.body else {
            Issue.record("response-sessions.json is not a sessions response")
            return
        }
        #expect(catalogue.count == 2)
        #expect(moreHistory)
        #expect(catalogue[0].createdAt == ObserveWireHostFixtureValues.createdAt)
        #expect(catalogue[0].lastActivityAt == ObserveWireHostFixtureValues.lastActivityAt)
        #expect(catalogue[0].openCodeAttention?.oldest?.firstObservedAt
            == ObserveWireHostFixtureValues.attentionSince)
        #expect(catalogue[0].openCodeNativeTabs?.snapshot.route
            == .session(HarnessSessionID("ses-synthetic-one")))
        #expect(catalogue[0].activity?.status.lastTurnResult?.finishedAt
            == ObserveWireHostFixtureValues.turnFinishedAt)
        #expect(catalogue[1].process == .exited(code: 0))

        let failureData = try fixture("response-failure-not-running.json")
        let failure = try JSONDecoder().decode(HostResponse.self, from: failureData)
        guard case .failure(.notRunning) = failure.body else {
            Issue.record("response-failure-not-running.json is not a runtime failure")
            return
        }
    }

    @Test("Normally emitted hello, list and preview failures stay typed")
    func normalBridgeFailures() throws {
        let incompatibleData = try fixture("response-failure-hello-incompatible.json")
        let incompatible = try JSONDecoder().decode(HostResponse.self, from: incompatibleData)
        guard case .failure(.launchFailed(let incompatibleDetail)) = incompatible.body else {
            Issue.record("response-failure-hello-incompatible.json is not a hello failure")
            return
        }
        #expect(incompatibleDetail == "The app and background Host use incompatible protocols")

        let generationData = try fixture("response-failure-list-generation-changed.json")
        let generation = try JSONDecoder().decode(HostResponse.self, from: generationData)
        guard case .failure(.launchFailed(let generationDetail)) = generation.body else {
            Issue.record("response-failure-list-generation-changed.json is not a list failure")
            return
        }
        #expect(generationDetail
            == "The background Host generation changed; reconnect before continuing")

        // LocalTerminalHost.preview throws this when the listed terminal has
        // disappeared before the bridge asks for its viewport.
        let unknownData = try fixture("response-failure-preview-unknown-terminal.json")
        let unknown = try JSONDecoder().decode(HostResponse.self, from: unknownData)
        guard case .failure(.unknownTerminal) = unknown.body else {
            Issue.record("response-failure-preview-unknown-terminal.json is not an unknown-terminal failure")
            return
        }
    }
}

enum ObserveWireHostFixtureValues {
    static let requestID = uuid("000000001101")
    static let responseID = uuid("000000001102")
    static let generation = uuid("000000001110")
    static let hostID = uuid("000000001120")
    static let sessionID = uuid("000000001201")
    static let minimalSessionID = uuid("000000001202")
    static let bridgeID = uuid("000000001301")
    static let workspaceID = uuid("000000001302")
    static let recordID = uuid("000000001303")
    static let configurationID = uuid("000000001304")
    static let previewSessionID = uuid("000000001305")

    static let issuedAt = Date(timeIntervalSinceReferenceDate: 800_000_000.125)
    static let createdAt = Date(timeIntervalSinceReferenceDate: 790_000_000.25)
    static let lastActivityAt = Date(timeIntervalSinceReferenceDate: 790_000_100.5)
    static let attentionSince = Date(timeIntervalSinceReferenceDate: 790_000_050.75)
    static let activitySince = Date(timeIntervalSinceReferenceDate: 790_000_060)
    static let turnFinishedAt = Date(timeIntervalSinceReferenceDate: 790_000_090)
    static let evidenceObservedAt = Date(timeIntervalSinceReferenceDate: 790_000_070.5)

    static let hostHello = HostHello(
        version: 1,
        hostID: hostID,
        generation: generation,
        discoveryRevision: 1,
        openCodeTabAttentionRevision: 1,
        openCodeNativeTabsRevision: 1,
        openCodeLaunchRevision: 6,
        repositoryRevision: 1,
        worktreeRevision: 1,
        openCodeSharedServiceRevision: 1,
        openCodeConversationRevision: 1,
        hostLifecycleRevision: 1,
        recordTransferRevision: 1,
        maintenanceRevision: 1,
        surfaceLifecycleRevision: 1,
        buildIdentity: RuntimeBuildIdentity(
            version: "0.1.15",
            build: "70",
            sourceRevision: String(repeating: "a", count: 40),
            sourceDirty: false,
            statusRevision: 5,
            hostBuild: HostBuildIdentity(
                key: try! HostBuildKey(rawValue: String(repeating: "b", count: 64)),
                inputsSchema: 1)))

    static let requestHello = HostRequest(
        id: requestID, generation: nil, issuedAt: issuedAt,
        operation: .hello(HostHello.version))
    static let requestList = HostRequest(
        id: requestID, generation: generation, issuedAt: issuedAt, operation: .list)
    static let requestPreview = HostRequest(
        id: requestID, generation: generation, issuedAt: issuedAt,
        operation: .preview(TerminalSessionID(previewSessionID), 10))

    static let helloResponse = HostResponse(
        id: responseID, generation: generation, body: .hello(hostHello))
    static let minimalHelloResponse = HostResponse(
        id: responseID, generation: generation,
        body: .hello(HostHello(version: 1, hostID: hostID, generation: generation)))
    static let sessionsResponse = HostResponse(
        id: responseID, generation: generation,
        body: .sessions([richSession, minimalSession], true))
    static let previewResponse = HostResponse(
        id: responseID, generation: generation,
        body: .preview(["synthetic output line one", "synthetic output line two"]))
    static let notRunningFailure = HostResponse(
        id: responseID, generation: generation, body: .failure(.notRunning))
    static let helloIncompatibleFailure = HostResponse(
        id: responseID, generation: generation,
        body: .failure(.launchFailed("The app and background Host use incompatible protocols")))
    static let listGenerationChangedFailure = HostResponse(
        id: responseID, generation: generation,
        body: .failure(.launchFailed("The background Host generation changed; reconnect before continuing")))
    static let previewUnknownTerminalFailure = HostResponse(
        id: responseID, generation: generation, body: .failure(.unknownTerminal))

    static let requests: [(file: String, value: HostRequest)] = [
        ("request-hello.json", requestHello),
        ("request-list.json", requestList),
        ("request-preview.json", requestPreview),
    ]

    static let responses: [(file: String, value: HostResponse)] = [
        ("response-hello.json", helloResponse),
        ("response-hello-minimal.json", minimalHelloResponse),
        ("response-sessions.json", sessionsResponse),
        ("response-preview.json", previewResponse),
        ("response-failure-not-running.json", notRunningFailure),
        ("response-failure-hello-incompatible.json", helloIncompatibleFailure),
        ("response-failure-list-generation-changed.json", listGenerationChangedFailure),
        ("response-failure-preview-unknown-terminal.json", previewUnknownTerminalFailure),
    ]

    private static var richSession: TerminalSession {
        var session = TerminalSession(
            id: TerminalSessionID(sessionID),
            title: "Synthetic Agent",
            workingDirectory: "/synthetic/workspace",
            harness: .opencode,
            harnessSessionID: HarnessSessionID("ses-synthetic-root"),
            activity: HarnessActivity(
                harness: .opencode,
                capabilities: [
                    .started, .inputRequested, .inputProvided, .succeeded, .failed,
                    .retry, .sessionBinding, .liveMonitoring,
                ],
                status: TerminalStatus(
                    agent: .waitingForInput,
                    monitoring: .live,
                    boundSession: HarnessSessionID("ses-synthetic-root"),
                    isStale: false,
                    attention: "Approve the synthetic request",
                    since: activitySince,
                    lastTurnDuration: .milliseconds(2_500),
                    attentionSequence: 7,
                    lastTurnResult: AgentTurnResult(
                        status: .completed,
                        session: HarnessSessionID("ses-synthetic-root"),
                        outcome: "synthetic-turn",
                        finishedAt: turnFinishedAt,
                        duration: .seconds(3)),
                    evidence: StatusEvidence(
                        source: .openCodeSSE,
                        event: "synthetic.event",
                        observedAt: evidenceObservedAt,
                        selectedSession: HarnessSessionID("ses-synthetic-root"),
                        rootSession: HarnessSessionID("ses-synthetic-root"),
                        pendingRequests: 1,
                        backgroundTasks: 0,
                        ignoredReason: .staleSequence,
                        permissionTool: "synthetic-tool",
                        transport: "sse")),
                ended: false),
            process: .running,
            createdAt: createdAt,
            lastActivityAt: lastActivityAt,
            openCodeConfiguration: OpenCodeConfigurationReference(
                id: configurationID, name: "synthetic", path: "/synthetic/opencode/config"),
            recordID: SessionRecordID(recordID),
            metadata: SessionMetadata(
                group: .workspace(workspaceID),
                customName: "Synthetic Review",
                pinned: true,
                read: ReadState(
                    unreadSince: lastActivityAt,
                    readAttentionSequence: 3,
                    attentionNoticedAt: attentionSince)),
            openCodeResume: OpenCodeResumeContext(
                sessionID: HarnessSessionID("ses-synthetic-root"),
                launch: OpenCodeLaunchContext(
                    workingDirectory: "/synthetic/workspace", home: "/synthetic/home"),
                configuration: OpenCodeConfigurationReference(
                    id: configurationID, name: "synthetic", path: "/synthetic/opencode/config"),
                observedAt: lastActivityAt,
                evidence: .explicitSelection),
            retentionReason: .naturalExit,
            surface: .conversation,
            openCodeConversationTabs: [
                HarnessSessionID("ses-synthetic-one"),
                HarnessSessionID("ses-synthetic-two"),
            ],
            openCodeConversationSelected: HarnessSessionID("ses-synthetic-one"))
        session.retentionWarning = "Synthetic retention warning."
        session.recoveryHarness = .opencode
        session.openCodeAttention = OpenCodeAttentionState(
            bridgeID: bridgeID,
            scopeGeneration: 4,
            complete: true,
            navigationAvailable: true,
            targets: [
                OpenCodeAttentionTarget(
                    key: OpenCodeAttentionKey(
                        bridgeID: bridgeID, kind: .permission,
                        requestID: "synthetic-request", sessionID: HarnessSessionID("ses-synthetic-one")),
                    rootSessionID: HarnessSessionID("ses-synthetic-one"),
                    firstObservedAt: attentionSince,
                    admissionOrder: 2),
                OpenCodeAttentionTarget(
                    key: OpenCodeAttentionKey(
                        bridgeID: bridgeID, kind: .form,
                        requestID: "synthetic-newer-request", sessionID: HarnessSessionID("ses-synthetic-two")),
                    rootSessionID: HarnessSessionID("ses-synthetic-two"),
                    firstObservedAt: lastActivityAt,
                    admissionOrder: 3),
            ])
        session.openCodeNativeTabs = OpenCodeNativeTabsState(
            bridgeID: bridgeID,
            reportSequence: 9,
            snapshot: OpenCodeNativeTabsSnapshot(
                layoutGeneration: 5,
                enabled: true,
                route: .session(HarnessSessionID("ses-synthetic-one")),
                tabs: [
                    OpenCodeNativeTab(
                        sessionID: HarnessSessionID("ses-synthetic-one"),
                        title: "Synthetic one", active: true, busy: false, attention: true,
                        unread: .activity),
                    OpenCodeNativeTab(
                        sessionID: HarnessSessionID("ses-synthetic-two"),
                        title: "Synthetic two", active: false, busy: true, attention: false),
                ],
                canCreate: true,
                canReopen: true,
                complete: true),
            controlsAvailable: true,
            presentation: .native)
        return session
    }

    private static var minimalSession: TerminalSession {
        TerminalSession(
            id: TerminalSessionID(minimalSessionID),
            title: "Synthetic Shell",
            workingDirectory: "/synthetic/shell",
            harness: .shell,
            process: .exited(code: 0),
            createdAt: createdAt,
            lastActivityAt: lastActivityAt)
    }

    private static func uuid(_ suffix: String) -> UUID {
        UUID(uuidString: "00000000-0000-4000-8000-\(suffix)")!
    }
}
#endif
