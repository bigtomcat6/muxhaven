import Foundation
import Testing
@testable import MuxHavenCore

@Suite("SSH observation wire")
struct SSHObservationWireTests {
    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test("A hello carries protocol and Host wire versions without a generation")
    func helloRequest() throws {
        let request = SSHObservationRequest.hello()
        #expect(request.version == SSHObservationWire.version)
        #expect(request.generation == nil)
        try request.validate()
        let decoded = try roundTrip(request)
        #expect(decoded == request)
    }

    @Test("List and preview requests require the observed Host generation")
    func generationIsRequired() throws {
        let generation = UUID()
        #expect(throws: SSHObservationWireError.malformedRequest("generation is required")) {
            try SSHObservationRequest(operation: .list).validate()
        }
        #expect(throws: SSHObservationWireError.malformedRequest("hello request carries a generation")) {
            try SSHObservationRequest(generation: generation, operation: .hello).validate()
        }
        try SSHObservationRequest.list(generation: generation).validate()
        try SSHObservationRequest.preview(TerminalSessionID(), generation: generation).validate()
    }

    @Test("A helper rejects a request carrying another Host generation")
    func staleGeneration() throws {
        let expected = UUID()
        try SSHObservationRequest.list(generation: expected).validate(against: expected)
        #expect(throws: SSHObservationWireError.generationChanged) {
            try SSHObservationRequest.list(generation: UUID()).validate(against: expected)
        }
    }

    @Test("Requests outside the freshness window are rejected")
    func expiry() throws {
        let old = SSHObservationRequest(generation: UUID(),
                                        issuedAt: Date(timeIntervalSinceNow: -180),
                                        operation: .list)
        #expect(throws: SSHObservationWireError.requestExpired) { try old.validate() }
        let future = SSHObservationRequest(generation: UUID(),
                                           issuedAt: Date(timeIntervalSinceNow: 180),
                                           operation: .list)
        #expect(throws: SSHObservationWireError.requestExpired) { try future.validate() }
    }

    @Test("A preview request accepts one through ten lines only")
    func previewLineBounds() throws {
        let generation = UUID()
        let session = TerminalSessionID()
        try SSHObservationRequest.preview(session, lines: 1, generation: generation).validate()
        try SSHObservationRequest.preview(session, lines: 10, generation: generation).validate()
        for lines in [0, 11, 1_000] {
            #expect(throws: SSHObservationWireError.invalidPreviewLineCount(lines)) {
                try SSHObservationRequest.preview(session, lines: lines, generation: generation).validate()
            }
        }
    }

    @Test("Decoding rejects a different protocol version before reading the operation")
    func unsupportedRequestVersion() throws {
        let generation = UUID()
        let encoder = JSONEncoder()
        let request = SSHObservationRequest(operation: .list, version: 2)
        #expect(throws: SSHObservationWireError.unsupportedVersion(2)) {
            try JSONDecoder().decode(SSHObservationRequest.self, from: encoder.encode(request))
        }
        // Complete protocol version 1 is accepted.
        let valid = SSHObservationRequest.list(generation: generation)
        #expect(try roundTrip(valid) == valid)
    }

    @Test("Unknown operations and additional operations are rejected, never ignored")
    func unknownOperation() throws {
        let body = #"{"version":1,"id":"\#(UUID().uuidString)","issuedAt":0,"operation":{"attach":{}}}"#
        #expect(throws: SSHObservationWireError.unsupportedOperation("attach")) {
            try JSONDecoder().decode(SSHObservationRequest.self, from: Data(body.utf8))
        }
        let extra = #"{"version":1,"id":"\#(UUID().uuidString)","issuedAt":0,"operation":{"list":{},"preview":{}}}"#
        #expect(throws: SSHObservationWireError.malformedRequest("operation")) {
            try JSONDecoder().decode(SSHObservationRequest.self, from: Data(extra.utf8))
        }
    }

    @Test("Decoding an eleven-line preview is a protocol violation")
    func previewLineLimitOnDecode() throws {
        let encoded = try JSONEncoder().encode(SSHObservationPreview(lines: Array(repeating: "row", count: 10)))
        #expect(try JSONDecoder().decode(SSHObservationPreview.self, from: encoded).lines.count == 10)
        let eleven = try JSONEncoder().encode([String](repeating: "row", count: 11))
        let object = try #require(JSONSerialization.jsonObject(with: eleven) as? [String])
        let responseBody = try JSONEncoder().encode(["preview": ["lines": object]])
        #expect(throws: SSHObservationWireError.invalidPreviewLineCount(11)) {
            try JSONDecoder().decode(SSHObservationResponse.Body.self, from: responseBody)
        }
    }

    @Test("Preview keeps the newest ten lines and removes control characters")
    func previewSanitizing() {
        let preview = SSHObservationPreview(lines: (0..<20).map { "line-\($0)" })
        #expect(preview.lines.count == 10)
        #expect(preview.lines.first == "line-10")
        let hostile = SSHObservationPreview(lines: ["a\u{001B}[31mb\u{202E}c", ""])
        #expect(hostile.lines == ["a[31mbc", ""])
    }

    @Test("Responses must acknowledge the exact request and generation")
    func responseCorrelation() throws {
        let request = SSHObservationRequest.list(generation: UUID())
        let hello = SSHObservationHello(hostWireVersion: 1, hostID: UUID())
        // A hello reply to a list request is a mismatch even with the right id.
        #expect(throws: SSHObservationWireError.responseMismatch) {
            try SSHObservationResponse(id: UUID(), generation: request.generation,
                                       body: .sessions([])).correlates(with: request)
        }
        #expect(throws: SSHObservationWireError.responseMismatch) {
            try SSHObservationResponse(id: request.id, generation: request.generation,
                                       body: .hello(hello)).correlates(with: request)
        }
        // The same id with a different Host generation is stale, not a match.
        #expect(throws: SSHObservationWireError.generationChanged) {
            try SSHObservationResponse(id: request.id, generation: UUID(),
                                       body: .sessions([])).correlates(with: request)
        }
        // A typed failure still matches so the client can render it.
        try SSHObservationResponse(
            id: request.id, generation: UUID(),
            body: .failure(SSHObservationFailure(code: .hostUnavailable))
        ).correlates(with: request)
    }

    @Test("Encoding and decoding preserve every message shape")
    func messageRoundTrip() throws {
        let request = SSHObservationRequest.preview(
            TerminalSessionID(), lines: 10, generation: UUID())
        #expect(try roundTrip(request) == request)
        let hello = SSHObservationHello(
            hostWireVersion: 1, hostID: UUID(), hostVersion: "0.1.15",
            hostBuild: "70", statusRevision: 5)
        let response = SSHObservationResponse(id: request.id, generation: request.generation,
                                              body: .hello(hello))
        #expect(try roundTrip(response) == response)
        #expect(hello.isCompatible)
        #expect(hello.supportsReliableStatus)
        let incompatible = SSHObservationHello(hostWireVersion: 2, hostID: UUID(), statusRevision: 5)
        #expect(!incompatible.isCompatible)
    }

    @Test("Catalogue projection never exposes launch configuration or resume data")
    func sessionProjection() throws {
        let session = TerminalSession(
            title: "Agent", workingDirectory: "/tmp/work", harness: .opencode,
            openCodeConfiguration: OpenCodeConfigurationReference(name: "work", path: "/secrets/config"),
            metadata: SessionMetadata(customName: "Review", pinned: true),
            openCodeResume: OpenCodeResumeContext(
                sessionID: HarnessSessionID("ses_abc"),
                launch: OpenCodeLaunchContext(workingDirectory: "/tmp/work", home: "/Users/someone"))
        )
        let projection = SSHObservationSession(session)
        #expect(projection.customName == "Review")
        #expect(projection.pinned)
        let text = String(decoding: try JSONEncoder().encode(projection), as: UTF8.self)
        for forbidden in ["openCodeConfiguration", "openCodeResume", "recordID", "metadata",
                          "retentionWarning", "/secrets/config", "Users/someone"] {
            #expect(!text.contains(forbidden))
        }
    }

    @Test("Projected attention takes precedence without changing activity or previous results")
    func attentionProjectionToDisplay() throws {
        let bridge = UUID(), first = Date(timeIntervalSince1970: 100)
        var session = TerminalSession(title: "OpenCode", workingDirectory: "/synthetic", harness: .opencode, process: .running)
        session.activity = .init(harness: .opencode, capabilities: [.started], status: .init(
            agent: .working, monitoring: .live, boundSession: .init("selected"),
            lastTurnResult: .init(status: .completed, session: .init("selected"), outcome: "previous", finishedAt: first, duration: nil)))
        let original = session.activity
        session.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true,
            targets: [.init(key: .init(bridgeID: bridge, kind: .permission, requestID: "private-request", sessionID: .init("other-tab")),
                            rootSessionID: .init("other-tab"), firstObservedAt: first, admissionOrder: 1)])
        for confirmed in [true, false] {
            session.openCodeAttention?.complete = confirmed
            session.openCodeAttention?.navigationAvailable = confirmed
            let projection = try roundTrip(SSHObservationSession(session))
            #expect(projection.statusLabel == StatusLabel.label(for: session))
            #expect(projection.statusLabel == (confirmed ? .waiting(since: first, stale: false) : .waitingUnconfirmed(since: first)))
            #expect(projection.activity == original)
            let text = String(decoding: try JSONEncoder().encode(projection), as: UTF8.self)
            for forbidden in ["private-request", "other-tab", "scopeGeneration", "bridgeID", "navigationAvailable"] {
                #expect(!text.contains(forbidden))
            }
        }
        session.process = .exited(code: 0)
        #expect(try roundTrip(SSHObservationSession(session)).statusLabel == .working(since: nil))
        session.process = .running
        session.openCodeAttention?.targets = []
        #expect(try roundTrip(SSHObservationSession(session)).statusLabel == .working(since: nil))
        // Older helpers omit the optional summary.
        let data = try JSONEncoder().encode(SSHObservationSession(session))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "attention")
        let old = try JSONDecoder().decode(SSHObservationSession.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.attention == nil && old.activity == original)
    }

    @Test("Failure detail is bounded and stripped; unknown codes are rejected")
    func failureSanitizing() throws {
        let failure = SSHObservationFailure(
            code: .hostRejected,
            detail: "bad\u{0007}\u{001B} payload " + String(repeating: "x", count: 400))
        #expect(failure.detail?.hasPrefix("bad payload") == true)
        #expect(failure.detail?.count == SSHObservationWire.maximumFailureDetailLength)
        let decoded = try roundTrip(failure)
        #expect(decoded == failure)
        let unknown = #"{"failure":{"code":"runCommand"}}"#
        #expect(throws: SSHObservationWireError.unsupportedOperation("failure.runCommand")) {
            try JSONDecoder().decode(SSHObservationResponse.Body.self, from: Data(unknown.utf8))
        }
        #expect(SSHObservationFailure(code: .hostUnavailable, detail: "  ").detail == nil)
    }

    @Test("Framing is a four-byte big-endian length plus JSON")
    func framing() throws {
        let request = SSHObservationRequest.list(generation: UUID())
        let frame = try SSHObservationFraming.encode(request)
        #expect(try SSHObservationFraming.bodyLength(fromHeader: Data(frame.prefix(4))) == frame.count - 4)
        #expect(try SSHObservationFraming.decode(SSHObservationRequest.self, from: frame) == request)
    }

    @Test("Framing rejects empty, oversize and truncated bodies")
    func framingBounds() throws {
        #expect(throws: SSHObservationWireError.malformedFrame) {
            try SSHObservationFraming.header(forBodyCount: 0)
        }
        #expect(throws: SSHObservationWireError.messageTooLarge(SSHObservationWire.maximumBodyBytes + 1)) {
            try SSHObservationFraming.header(forBodyCount: SSHObservationWire.maximumBodyBytes + 1)
        }
        let oversized = Data([0x00, 0x10, 0x00, 0x01])
        #expect(throws: SSHObservationWireError.messageTooLarge(1_048_577)) {
            try SSHObservationFraming.bodyLength(fromHeader: oversized)
        }
        #expect(throws: SSHObservationWireError.malformedFrame) {
            try SSHObservationFraming.bodyLength(fromHeader: Data([0, 0, 0]))
        }
        let frame = try SSHObservationFraming.encode(SSHObservationRequest.hello())
        #expect(throws: SSHObservationWireError.malformedFrame) {
            try SSHObservationFraming.decode(SSHObservationRequest.self, from: frame.dropLast())
        }
    }

    @Test("Policy constants keep preview small and polling serial")
    func policy() {
        #expect(SSHObservationWire.maximumPreviewLines == 10)
        #expect(SSHObservationWire.pollInterval == 2)
        #expect(SSHObservationWire.maximumBodyBytes <= 1_048_576)
        #expect(SSHObservationWire.supportedHostWireVersion == 1)
    }
}
