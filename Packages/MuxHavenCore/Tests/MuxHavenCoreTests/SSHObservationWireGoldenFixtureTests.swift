import Foundation
import Testing
@testable import MuxHavenCore

/// Language-neutral JSON payloads for the SSH observation protocol.
///
/// The fixtures live at the repository path `Tests/Fixtures/observe-wire/ssh`
/// rather than in a SwiftPM resource bundle so other implementations can read
/// the same bytes. Production framing uses `JSONEncoder` with `.sortedKeys`, so
/// each payload is deterministic; the raw body is stored without the four-byte
/// frame header.
@Suite("SSH observation wire golden fixtures")
struct SSHObservationWireGoldenFixtureTests {
    private static let fixtureDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/Fixtures/observe-wire/ssh")

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent(name))
    }

    @Test("Request fixtures match framed production bytes and decode to the typed value")
    func requests() throws {
        for item in ObserveWireSSHFixtureValues.requests {
            let expected = item.value
            let data = try fixture(item.file)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            #expect(try encoder.encode(expected) == data, "\(item.file)")
            let frame = try SSHObservationFraming.encode(expected)
            #expect(Data(frame.dropFirst(SSHObservationFraming.headerBytes)) == data,
                    "\(item.file) framing body")
            #expect(try JSONDecoder().decode(SSHObservationRequest.self, from: data) == expected,
                    "\(item.file) raw decode")
            #expect(try SSHObservationFraming.decode(SSHObservationRequest.self, from: frame) == expected,
                    "\(item.file) framed decode")
        }
    }

    @Test("Response fixtures match framed production bytes and decode to the typed value")
    func responses() throws {
        for item in ObserveWireSSHFixtureValues.responses {
            let expected = item.value
            let data = try fixture(item.file)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            #expect(try encoder.encode(expected) == data, "\(item.file)")
            let frame = try SSHObservationFraming.encode(expected)
            #expect(Data(frame.dropFirst(SSHObservationFraming.headerBytes)) == data,
                    "\(item.file) framing body")
            #expect(try JSONDecoder().decode(SSHObservationResponse.self, from: data) == expected,
                    "\(item.file) raw decode")
            #expect(try SSHObservationFraming.decode(SSHObservationResponse.self, from: frame) == expected,
                    "\(item.file) framed decode")
        }
    }

    @Test("Every failure code remains wire-decodable")
    func failureCodes() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for code in SSHObservationFailure.Code.allCases {
            let expected = SSHObservationFailure(code: code)
            let data = try encoder.encode(expected)
            #expect(try JSONDecoder().decode(SSHObservationFailure.self, from: data) == expected)
        }
    }

    @Test("Nested activity, attention and dates stay in the projected catalogue payload")
    func nestedCatalogueShape() throws {
        let data = try fixture("response-sessions.json")
        let response = try JSONDecoder().decode(SSHObservationResponse.self, from: data)
        guard case .sessions(let sessions) = response.body else {
            Issue.record("response-sessions.json is not a sessions response")
            return
        }
        #expect(sessions.count == 2)
        #expect(sessions[0].attention?.since == ObserveWireSSHFixtureValues.attentionSince)
        #expect(sessions[0].activity?.status.lastTurnResult?.finishedAt == ObserveWireSSHFixtureValues.turnFinishedAt)
        #expect(sessions[0].activity?.status.evidence?.observedAt == ObserveWireSSHFixtureValues.evidenceObservedAt)
        #expect(sessions[0].createdAt == ObserveWireSSHFixtureValues.createdAt)
        #expect(sessions[0].lastActivityAt == ObserveWireSSHFixtureValues.lastActivityAt)
        #expect(sessions[0].attention != nil)
        #expect(sessions[1].attention == nil)
        #expect(sessions[1].activity == nil)
        #expect(sessions[1].process == .exited(code: 0))
    }
}

enum ObserveWireSSHFixtureValues {
    static let requestID = uuid("000000000101")
    static let responseID = uuid("000000000102")
    static let generation = uuid("000000000110")
    static let hostID = uuid("000000000120")
    static let sessionID = uuid("000000000201")
    static let minimalSessionID = uuid("000000000202")
    static let bridgeID = uuid("000000000301")
    static let workspaceID = uuid("000000000302")
    static let recordID = uuid("000000000303")
    static let configurationID = uuid("000000000304")
    static let previewSessionID = uuid("000000000305")

    static let issuedAt = Date(timeIntervalSinceReferenceDate: 800_000_000.125)
    static let createdAt = Date(timeIntervalSinceReferenceDate: 790_000_000.25)
    static let lastActivityAt = Date(timeIntervalSinceReferenceDate: 790_000_100.5)
    static let attentionSince = Date(timeIntervalSinceReferenceDate: 790_000_050.75)
    static let activitySince = Date(timeIntervalSinceReferenceDate: 790_000_060)
    static let turnFinishedAt = Date(timeIntervalSinceReferenceDate: 790_000_090)
    static let evidenceObservedAt = Date(timeIntervalSinceReferenceDate: 790_000_070.5)

    static let hello = SSHObservationRequest(
        id: requestID, generation: nil, issuedAt: issuedAt, operation: .hello)
    static let list = SSHObservationRequest(
        id: requestID, generation: generation, issuedAt: issuedAt, operation: .list)
    static let preview = SSHObservationRequest(
        id: requestID, generation: generation, issuedAt: issuedAt,
        operation: .preview(TerminalSessionID(previewSessionID), 10))

    static let helloResponse = SSHObservationResponse(
        id: responseID, generation: generation,
        body: .hello(SSHObservationHello(
            hostWireVersion: 1, hostID: hostID, hostVersion: "0.1.15",
            hostBuild: "70", statusRevision: 5)))
    static let minimalHelloResponse = SSHObservationResponse(
        id: responseID, generation: generation,
        body: .hello(SSHObservationHello(hostWireVersion: 1, hostID: hostID)))
    static let sessionsResponse = SSHObservationResponse(
        id: responseID, generation: generation,
        body: .sessions([SSHObservationSession(richSession), SSHObservationSession(minimalSession)]))
    static let previewResponse = SSHObservationResponse(
        id: responseID, generation: generation,
        body: .preview(SSHObservationPreview(lines: [
            "synthetic output line one",
            "synthetic output line two",
        ])))
    static let failureResponse = SSHObservationResponse(
        id: responseID, generation: generation,
        body: .failure(SSHObservationFailure(code: .hostUnavailable)))
    static let detailFailureResponse = SSHObservationResponse(
        id: responseID, generation: generation,
        body: .failure(SSHObservationFailure(
            code: .hostRejected, detail: "The synthetic Host refused the read-only request")))
    static let noGenerationFailureResponse = SSHObservationResponse(
        id: responseID, generation: nil,
        body: .failure(SSHObservationFailure(code: .hostUnavailable)))

    static let requests: [(file: String, value: SSHObservationRequest)] = [
        ("request-hello.json", hello),
        ("request-list.json", list),
        ("request-preview.json", preview),
    ]

    static let responses: [(file: String, value: SSHObservationResponse)] = [
        ("response-hello.json", helloResponse),
        ("response-hello-minimal.json", minimalHelloResponse),
        ("response-sessions.json", sessionsResponse),
        ("response-preview.json", previewResponse),
        ("response-failure.json", failureResponse),
        ("response-failure-detail.json", detailFailureResponse),
        ("response-failure-no-generation.json", noGenerationFailureResponse),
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
