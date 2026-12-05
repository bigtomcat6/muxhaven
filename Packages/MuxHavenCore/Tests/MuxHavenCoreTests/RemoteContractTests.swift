import Foundation
import Testing
@testable import MuxHavenCore

@Suite("Remote contracts")
struct RemoteContractTests {
    @Test func isolatesHostSessionReferences() {
        let terminal = TerminalSessionID()
        let referenceOnA = RemoteSessionReference(hostID: UUID(), terminalID: terminal)
        let referenceOnB = RemoteSessionReference(hostID: UUID(), terminalID: terminal)
        #expect(referenceOnA != referenceOnB)
        #expect(Set([referenceOnA, referenceOnB]).count == 2)
    }

    @Test func projectsOnlyDisplayFields() throws {
        let status = TerminalStatus(agent: .completed, monitoring: .lost, isStale: true,
            lastTurnResult: AgentTurnResult(status: .completed, session: nil, outcome: "turn", finishedAt: Date(timeIntervalSince1970: 0), duration: nil),
            evidence: StatusEvidence(source: .codexNotify, event: "completed", ignoredReason: .monitoringGap))
        let activity = HarnessActivity(harness: .codexCLI, capabilities: [.succeeded], status: status)
        let session = TerminalSession(title: "Shell", workingDirectory: "/display/only", harness: .codexCLI, activity: activity)
        let projected = try RemoteSessionDescriptor(hostID: UUID(), session: session, groupDisplay: "Project")
        let encoded = try JSONEncoder().encode(projected)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let encodedCatalogueKeys = Set(object.keys)
        #expect(encodedCatalogueKeys.isDisjoint(with: ["environment", "argv", "configuration", "executable", "recovery", "metadata", "openCodeResume", "openCodeConfiguration"]))
        #expect(projected.activity == activity)
        #expect(projected.workingDirectoryDisplay == "/display/only")
        #expect(projected.reference.terminalID == session.id)
    }

    @Test func gridUsesCanonicalLimitsAndDecodeValidates() throws {
        _ = try TerminalGrid(columns: 2, rows: 2)
        _ = try TerminalGrid(columns: 512, rows: 256)
        for (columns, rows) in [(1, 24), (513, 24), (80, 257), (80, 1)] {
            #expect(throws: (any Error).self) { try TerminalGrid(columns: columns, rows: rows) }
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(TerminalGrid.self, from: Data(#"{"columns":0,"rows":24}"#.utf8))
        }
    }

    @Test func roundTripsExplicitMessageTags() throws {
        let reference = RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID())
        let attachment = UUID()
        let grid = try TerminalGrid(columns: 80, rows: 24)
        let device = try DeviceID(spkiSHA256: Data(repeating: 2, count: 32))
        let connection = UUID(), generation = UUID()
        let request = ControlRequest(id: UUID(), deviceID: device, connectionID: connection, generation: generation, session: reference, attachmentID: attachment)
        let grant = ControlGrant(deviceID: device, connectionID: connection, generation: generation, session: reference, attachmentID: attachment, epoch: UUID(), nextInputSequence: 1)
        let payloads: [(String, RemoteMessage.Payload)] = [
            ("hello", .hello(RemoteHello(minimumVersion: 1, maximumVersion: 1, hostID: reference.hostID, build: RuntimeBuildIdentity(version: "test", build: "1"), capabilities: [.view, .requestControl]))),
            ("catalogue", .catalogue(.subscribe)), ("history", .history(.request(cursor: nil, limit: 100))),
            ("preview", .preview(.request(session: reference, lines: 200))),
            ("attach", .attach(.request(session: reference))),
            ("detach", .detach(RemoteAttachmentReference(session: reference, attachmentID: attachment))),
            ("snapshot", .snapshot(RemoteSnapshotChunk(session: reference, attachmentID: attachment, snapshotID: UUID(), grid: grid, chunkIndex: 0, totalBytes: 1, bytes: Data([1]), isLast: true))),
            ("delta", .delta(RemotePresentationDelta(session: reference, attachmentID: attachment, bytes: Data([2])))),
            ("request-control", .requestControl(request)), ("release", .release(grant)),
            ("input", .input(RemoteInput(grant: grant, inputSequence: 1, event: .resize(grid)))),
            ("ack", .ack(.input(attachmentID: attachment, epoch: grant.epoch, acceptedSequence: 1))),
            ("heartbeat", .heartbeat(.ping(UUID()))), ("error", .error(.accessDenied))
        ]
        for (tag, payload) in payloads {
            let message = try RemoteMessage(requestID: UUID(), connectionID: connection, generation: generation, sequence: 1, payload: payload)
            let data = try JSONEncoder().encode(message)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["tag"] as? String == tag)
            #expect(object["authorization"] == nil)
            #expect(try JSONDecoder().decode(RemoteMessage.self, from: data) == message)
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(RemoteMessage.self, from: Data(#"{"version":1,"tag":"terminate","payload":{}}"#.utf8))
        }
    }

    @Test func boundsWirePayloads() throws {
        let reference = RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID())
        func envelope(_ payload: RemoteMessage.Payload) throws -> RemoteMessage {
            try RemoteMessage(requestID: UUID(), connectionID: UUID(), generation: UUID(), sequence: 1, payload: payload)
        }
        #expect(throws: (any Error).self) { try envelope(.history(.request(cursor: nil, limit: 101))) }
        #expect(throws: (any Error).self) { try envelope(.preview(.request(session: reference, lines: 201))) }
        #expect(throws: (any Error).self) {
            try envelope(.snapshot(RemoteSnapshotChunk(session: reference, attachmentID: UUID(), snapshotID: UUID(), grid: try TerminalGrid(columns: 80, rows: 24), chunkIndex: 0, totalBytes: 262_145, bytes: Data(repeating: 1, count: 262_145), isLast: true)))
        }
        let session = TerminalSession(title: "test", workingDirectory: "/display", harness: .shell)
        let descriptor = try RemoteSessionDescriptor(hostID: reference.hostID, session: session)
        #expect(throws: (any Error).self) { try envelope(.history(.page(records: Array(repeating: descriptor, count: 101), nextCursor: nil))) }
        #expect(throws: (any Error).self) { try envelope(.preview(.lines(session: reference, lines: Array(repeating: "", count: 201)))) }
        #expect(throws: (any Error).self) { try envelope(.delta(RemotePresentationDelta(session: reference, attachmentID: UUID(), bytes: Data(repeating: 0, count: 1_048_577)))) }
        _ = try envelope(.history(.request(cursor: nil, limit: 100)))
        _ = try envelope(.preview(.request(session: reference, lines: 200)))
    }
    @Test func validatesInputBindingSequencesAndDecodedPayloads() throws {
        let connection = UUID(), generation = UUID()
        let reference = RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID())
        let device = try DeviceID(spkiSHA256: Data(repeating: 4, count: 32))
        let grant = ControlGrant(deviceID: device, connectionID: connection, generation: generation,
            session: reference, attachmentID: UUID(), epoch: UUID(), nextInputSequence: 1)
        func message(_ bytes: Data, inputSequence: UInt64 = 1, connectionID: UUID? = nil) throws -> RemoteMessage {
            try RemoteMessage(requestID: UUID(), connectionID: connectionID ?? connection, generation: generation, sequence: 1,
                payload: .input(RemoteInput(grant: grant, inputSequence: inputSequence, event: .input(bytes))))
        }
        let valid = try message(Data(repeating: 0, count: 65_536))
        #expect(try RemoteMessage.decodeFrame(valid.encodedFrame()) == valid)
        #expect(throws: (any Error).self) { try message(Data(repeating: 0, count: 65_537)) }
        #expect(throws: (any Error).self) { try message(Data([1]), inputSequence: 0) }
        #expect(throws: (any Error).self) { try message(Data([1]), connectionID: UUID()) }
        var encoded = try #require(JSONSerialization.jsonObject(with: valid.encodedFrame()) as? [String: Any])
        encoded["version"] = 2
        #expect(throws: (any Error).self) { try RemoteMessage.decodeFrame(JSONSerialization.data(withJSONObject: encoded)) }
        encoded["version"] = 1
        encoded["tag"] = "terminate"
        #expect(throws: (any Error).self) { try RemoteMessage.decodeFrame(JSONSerialization.data(withJSONObject: encoded)) }
        let history = try RemoteMessage(requestID: UUID(), connectionID: connection, generation: generation, sequence: 1,
            payload: .history(.request(cursor: nil, limit: 100)))
        var historyObject = try #require(JSONSerialization.jsonObject(with: history.encodedFrame()) as? [String: Any])
        historyObject["payload"] = ["request": ["limit": 101]]
        #expect(throws: (any Error).self) { try RemoteMessage.decodeFrame(JSONSerialization.data(withJSONObject: historyObject)) }
    }

    @Test func boundsEncodedFramesAndSnapshotDeclarations() throws {
        let reference = RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID())
        let grid = try TerminalGrid(columns: 80, rows: 24)
        func snapshot(total: Int, bytes: Int, index: Int = 0, last: Bool = true) throws -> RemoteMessage {
            try RemoteMessage(requestID: UUID(), connectionID: UUID(), generation: UUID(), sequence: 1,
                payload: .snapshot(RemoteSnapshotChunk(session: reference, attachmentID: UUID(), snapshotID: UUID(), grid: grid,
                    chunkIndex: index, totalBytes: total, bytes: Data(repeating: 0, count: bytes), isLast: last)))
        }
        _ = try snapshot(total: 67_108_864, bytes: 262_144, last: false)
        for (total, bytes, index, last) in [(67_108_865, 1, 0, false), (-1, 0, 0, true), (1, 2, 0, true), (2, 1, -1, false), (2, 1, 0, true)] {
            #expect(throws: (any Error).self) { try snapshot(total: total, bytes: bytes, index: index, last: last) }
        }
        let large = try RemoteMessage(requestID: UUID(), connectionID: UUID(), generation: UUID(), sequence: 1,
            payload: .preview(.lines(session: reference, lines: [String(repeating: "x", count: 1_048_576)])))
        #expect(throws: (any Error).self) { try large.encodedFrame() }
        #expect(throws: (any Error).self) { try RemoteMessage.decodeFrame(Data(repeating: 32, count: 1_048_577)) }
    }


    @Test func negotiatesOptionalDeviceAccessRevision() throws {
        let hostID = UUID(), generation = UUID()
        let old = HostRuntimeInfo(buildIdentity: nil, hostID: hostID, generation: generation)
        let oldObject = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        #expect(oldObject["deviceAccessRevision"] == nil)
        #expect(oldObject["deviceAccessAdministrationRevision"] == nil)
        let decodedOld = try JSONDecoder().decode(HostRuntimeInfo.self, from: JSONEncoder().encode(old))
        #expect(decodedOld.hostID == hostID && decodedOld.generation == generation)
        #expect(!decodedOld.supportsDeviceAccess)
        #expect(!decodedOld.supportsDeviceAccessAdministration)
        let current = HostRuntimeInfo(buildIdentity: nil, hostID: hostID, generation: generation, deviceAccessRevision: 1)
        #expect(current.supportsDeviceAccess)
        #expect(!current.supportsDeviceAccessAdministration)
        // The additive administration revision requires the existing control
        // revision and exactly revision 1; a future or lone value stays closed.
        let administrationOnly = HostRuntimeInfo(
            buildIdentity: nil, hostID: hostID, generation: generation,
            deviceAccessAdministrationRevision: 1)
        #expect(!administrationOnly.supportsDeviceAccessAdministration)
        let withAdministration = HostRuntimeInfo(
            buildIdentity: nil, hostID: hostID, generation: generation,
            deviceAccessRevision: 1, deviceAccessAdministrationRevision: 1)
        #expect(withAdministration.supportsDeviceAccessAdministration)
        let futureAdministration = HostRuntimeInfo(
            buildIdentity: nil, hostID: hostID, generation: generation,
            deviceAccessRevision: 1, deviceAccessAdministrationRevision: 2)
        #expect(!futureAdministration.supportsDeviceAccessAdministration)
        let decodedCurrent = try JSONDecoder().decode(HostRuntimeInfo.self, from: JSONEncoder().encode(withAdministration))
        #expect(decodedCurrent.supportsDeviceAccessAdministration)
        // An older client ignores the optional field rather than rejecting the hello.
        struct LegacyHostInfo: Decodable { let hostID: UUID?; let generation: UUID? }
        let legacy = try JSONDecoder().decode(LegacyHostInfo.self, from: JSONEncoder().encode(withAdministration))
        #expect(legacy.hostID == hostID && legacy.generation == generation)
    }

    // MARK: - Dormant T1 snapshot continuity

    private func continuityFixture() throws -> (session: RemoteSessionReference, attachment: UUID,
                                                predecessor: UUID, successor: UUID) {
        (RemoteSessionReference(hostID: UUID(), terminalID: TerminalSessionID()),
         UUID(), UUID(), UUID())
    }

    @Test func roundTripsDormantSnapshotContinuityRecords() throws {
        let fixture = try continuityFixture()
        let predecessor = PassiveStreamPosition(attachmentID: fixture.attachment,
                                                snapshotID: fixture.predecessor, position: 7)
        let successor = PassiveStreamPosition(attachmentID: fixture.attachment,
                                             snapshotID: fixture.successor, position: 9)
        let transition = SnapshotLifetimeTransition(
            session: fixture.session, attachmentID: fixture.attachment,
            predecessor: predecessor, successor: successor)
        let applied = AppliedSnapshot(
            session: fixture.session, attachmentID: fixture.attachment, applied: successor)
        let initial = SnapshotLifetimeTransition(
            session: fixture.session, attachmentID: fixture.attachment, predecessor: nil,
            successor: PassiveStreamPosition(attachmentID: fixture.attachment,
                                             snapshotID: fixture.successor, position: 1))
        let connection = UUID(), generation = UUID()
        let payloads: [(String, RemoteMessage.Payload)] = [
            ("continuity-transition", .continuityTransition(transition)),
            ("applied-snapshot", .appliedSnapshot(applied))
        ]
        for (tag, payload) in payloads {
            let message = try RemoteMessage(requestID: UUID(), connectionID: connection,
                                            generation: generation, sequence: 1, payload: payload)
            let data = try JSONEncoder().encode(message)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["tag"] as? String == tag)
            #expect(object["authorization"] == nil)
            #expect(try JSONDecoder().decode(RemoteMessage.self, from: data) == message)
        }
        _ = try RemoteMessage(requestID: UUID(), connectionID: connection, generation: generation,
                              sequence: 1, payload: .continuityTransition(initial))

        // The continuation capability is distinct and remains unadvertised by base version-1
        // view/control negotiation in this checkpoint.
        #expect(RemoteCapabilities.snapshotContinuity.rawValue == (1 << 2))
        #expect(RemoteCapabilities.snapshotContinuity != .view)
        #expect(RemoteCapabilities.snapshotContinuity != .requestControl)
        #expect(!RemoteCapabilities([.view, .requestControl]).contains(.snapshotContinuity))
    }

    @Test func boundsSnapshotContinuityLifetimesAndIdentity() throws {
        let fixture = try continuityFixture()
        func envelope(_ payload: RemoteMessage.Payload) throws -> RemoteMessage {
            try RemoteMessage(requestID: UUID(), connectionID: UUID(), generation: UUID(),
                              sequence: 1, payload: payload)
        }
        let zero = PassiveStreamPosition(attachmentID: fixture.attachment,
                                        snapshotID: fixture.successor, position: 0)
        let otherAttachment = UUID()
        let mismatched = PassiveStreamPosition(attachmentID: otherAttachment,
                                               snapshotID: fixture.successor, position: 1)
        #expect(throws: RemoteContractError.invalidPayload) {
            try envelope(.appliedSnapshot(AppliedSnapshot(
                session: fixture.session, attachmentID: fixture.attachment, applied: zero)))
        }
        #expect(throws: RemoteContractError.invalidPayload) {
            try envelope(.appliedSnapshot(AppliedSnapshot(
                session: fixture.session, attachmentID: fixture.attachment, applied: mismatched)))
        }
        let successor = PassiveStreamPosition(attachmentID: fixture.attachment,
                                              snapshotID: fixture.successor, position: 4)
        // The transition itself must name the same attachment in the record and in both
        // lifetime positions; the predecessor position must strictly precede the successor.
        #expect(throws: RemoteContractError.invalidPayload) {
            try envelope(.continuityTransition(SnapshotLifetimeTransition(
                session: fixture.session, attachmentID: fixture.attachment,
                predecessor: PassiveStreamPosition(attachmentID: otherAttachment,
                                                   snapshotID: fixture.predecessor, position: 1),
                successor: successor)))
        }
        #expect(throws: RemoteContractError.invalidPayload) {
            try envelope(.continuityTransition(SnapshotLifetimeTransition(
                session: fixture.session, attachmentID: fixture.attachment,
                predecessor: PassiveStreamPosition(attachmentID: fixture.attachment,
                                                   snapshotID: fixture.predecessor, position: 4),
                successor: successor)))
        }
        #expect(throws: RemoteContractError.invalidPayload) {
            try envelope(.continuityTransition(SnapshotLifetimeTransition(
                session: fixture.session, attachmentID: fixture.attachment,
                predecessor: PassiveStreamPosition(attachmentID: fixture.attachment,
                                                   snapshotID: fixture.successor, position: 1),
                successor: successor)))
        }
        // A decoded record is validated before dispatch, including zero producer positions.
        let valid = try envelope(.continuityTransition(SnapshotLifetimeTransition(
            session: fixture.session, attachmentID: fixture.attachment, predecessor: nil,
            successor: PassiveStreamPosition(attachmentID: fixture.attachment,
                                             snapshotID: fixture.successor, position: 1))))
        var object = try #require(JSONSerialization.jsonObject(with: valid.encodedFrame()) as? [String: Any])
        var payload = try #require(object["payload"] as? [String: Any])
        var successorObject = try #require(payload["successor"] as? [String: Any])
        successorObject["position"] = 0
        payload["successor"] = successorObject
        object["payload"] = payload
        #expect(throws: RemoteContractError.invalidPayload) {
            try RemoteMessage.decodeFrame(JSONSerialization.data(withJSONObject: object))
        }
    }

    @Test func bindsControlAndInputToAppliedSnapshotIdentity() throws {
        let fixture = try continuityFixture()
        let appliedPosition = PassiveStreamPosition(attachmentID: fixture.attachment,
                                                    snapshotID: fixture.successor, position: 3)
        let applied = AppliedSnapshot(
            session: fixture.session, attachmentID: fixture.attachment, applied: appliedPosition)
        let connection = UUID(), generation = UUID()
        let device = try DeviceID(spkiSHA256: Data(repeating: 6, count: 32))
        let request = ControlRequest(id: UUID(), deviceID: device, connectionID: connection,
                                     generation: generation, session: fixture.session,
                                     attachmentID: fixture.attachment, appliedSnapshot: applied)
        let grant = ControlGrant(deviceID: device, connectionID: connection, generation: generation,
                                 session: fixture.session, attachmentID: fixture.attachment,
                                 epoch: UUID(), nextInputSequence: 1)
        let input = RemoteInput(grant: grant, inputSequence: 1, event: .focus(true),
                                appliedSnapshot: applied)
        _ = try RemoteMessage(requestID: UUID(), connectionID: connection, generation: generation,
                              sequence: 1, payload: .requestControl(request))
        _ = try RemoteMessage(requestID: UUID(), connectionID: connection, generation: generation,
                              sequence: 1, payload: .input(input))

        let foreignSession = RemoteSessionReference(hostID: UUID(), terminalID: fixture.session.terminalID)
        let wrongSession = AppliedSnapshot(
            session: foreignSession, attachmentID: fixture.attachment, applied: appliedPosition)
        let wrongAttachment = AppliedSnapshot(
            session: fixture.session, attachmentID: UUID(), applied: appliedPosition)
        for binding in [wrongSession, wrongAttachment] {
            let wrongRequest = ControlRequest(id: UUID(), deviceID: device, connectionID: connection,
                                              generation: generation, session: fixture.session,
                                              attachmentID: fixture.attachment, appliedSnapshot: binding)
            #expect(throws: RemoteContractError.invalidPayload) {
                try RemoteMessage(requestID: UUID(), connectionID: connection, generation: generation,
                                  sequence: 1, payload: .requestControl(wrongRequest))
            }
            let wrongInput = RemoteInput(grant: grant, inputSequence: 1, event: .focus(true),
                                         appliedSnapshot: binding)
            #expect(throws: RemoteContractError.invalidPayload) {
                try RemoteMessage(requestID: UUID(), connectionID: connection, generation: generation,
                                  sequence: 1, payload: .input(wrongInput))
            }
        }
        // The undecorated legacy shapes stay byte-compatible: the optional binding is omitted.
        let legacyRequest = ControlRequest(id: UUID(), deviceID: device, connectionID: connection,
                                           generation: generation, session: fixture.session,
                                           attachmentID: fixture.attachment)
        let legacyInput = RemoteInput(grant: grant, inputSequence: 1, event: .focus(true))
        for (value, key) in [(try JSONEncoder().encode(legacyRequest), "appliedSnapshot"),
                             (try JSONEncoder().encode(legacyInput), "appliedSnapshot")] {
            let object = try #require(JSONSerialization.jsonObject(with: value) as? [String: Any])
            #expect(object[key] == nil)
        }
        // Old encoded inputs without the optional field still decode.
        let requestID = UUID()
        let legacyFrame = try RemoteMessage(requestID: requestID, connectionID: connection,
                                            generation: generation, sequence: 1,
                                            payload: .input(legacyInput)).encodedFrame()
        #expect(try RemoteMessage.decodeFrame(legacyFrame) ==
                RemoteMessage(requestID: requestID, connectionID: connection, generation: generation,
                              sequence: 1, payload: .input(legacyInput)))
    }
}
