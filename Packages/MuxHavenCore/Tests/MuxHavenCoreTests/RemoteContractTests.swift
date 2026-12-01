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
        let decodedOld = try JSONDecoder().decode(HostRuntimeInfo.self, from: JSONEncoder().encode(old))
        #expect(decodedOld.hostID == hostID && decodedOld.generation == generation)
        #expect(!decodedOld.supportsDeviceAccess)
        let current = HostRuntimeInfo(buildIdentity: nil, hostID: hostID, generation: generation, deviceAccessRevision: 1)
        #expect(current.supportsDeviceAccess)
        let decodedCurrent = try JSONDecoder().decode(HostRuntimeInfo.self, from: JSONEncoder().encode(current))
        #expect(decodedCurrent.supportsDeviceAccess)
        // An older client ignores the optional field rather than rejecting the hello.
        struct LegacyHostInfo: Decodable { let hostID: UUID?; let generation: UUID? }
        let legacy = try JSONDecoder().decode(LegacyHostInfo.self, from: JSONEncoder().encode(current))
        #expect(legacy.hostID == hostID && legacy.generation == generation)
    }
}
