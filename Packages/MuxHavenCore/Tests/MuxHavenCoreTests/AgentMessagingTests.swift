import Foundation
import MuxHavenCore
import Testing

struct AgentMessagingTests {
    private let terminal = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!.uuidString

    @Test func requestUsesTheStableCrossTaskWireShape() throws {
        let request = AgentMessagingRequest(
            identity: .terminal(id: terminal, credential: "terminal-token"),
            operation: .send(target: "Build API", message: "hello\nworld"))
        let decoded = try JSONDecoder().decode(AgentMessagingRequest.self,
                                                from: JSONEncoder().encode(request))
        #expect(decoded == request)
        #expect(decoded.isWellFormed)
        let object = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(request)) as? [String: Any])
        let identity = try #require(object["identity"] as? [String: Any])
        let operation = try #require(object["operation"] as? [String: Any])
        #expect(object["version"] as? Int == AgentMessagingProtocol.version)
        #expect(identity["type"] as? String == "terminal")
        #expect(identity["id"] as? String == terminal)
        #expect(identity["credential"] as? String == "terminal-token")
        #expect(operation["type"] as? String == "send")
        #expect(operation["target"] as? String == "Build API")
        #expect(operation["message"] as? String == "hello\nworld")

        let openCode = AgentMessagingRequest(
            identity: .openCode(sessionID: "ses_test", credential: "service-token"), operation: .list)
        let openCodeObject = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(openCode)) as? [String: Any])
        let openCodeIdentity = try #require(openCodeObject["identity"] as? [String: Any])
        let list = try #require(openCodeObject["operation"] as? [String: Any])
        #expect(openCodeIdentity["type"] as? String == "openCode")
        #expect(openCodeIdentity["sessionID"] as? String == "ses_test")
        #expect(list["type"] as? String == "list")
    }

    @Test func invalidRequestsAreRejectedAtTheTransportBoundary() {
        #expect(AgentMessagingIdentity.terminal(id: "not-a-uuid", credential: "token").isValid == false)
        #expect(AgentMessagingIdentity.terminal(id: terminal.lowercased(),
                                                credential: "token").isValid)
        #expect(AgentMessagingIdentity.terminal(id: terminal, credential: "").isValid == false)
        #expect(AgentMessagingIdentity.openCode(sessionID: "", credential: "token").isValid == false)
        #expect(AgentMessagingIdentity.openCode(sessionID: "ses\u{0}bad", credential: "token").isValid == false)

        let tooLong = String(repeating: "x", count: AgentMessagingProtocol.maximumMessageBytes + 1)
        #expect(AgentMessagingOperation.send(target: "Build API", message: tooLong).isValid == false)
        #expect(AgentMessagingOperation.send(target: "", message: "hello").isValid == false)
        #expect(AgentMessagingOperation.send(
            target: String(repeating: "x", count: AgentMessagingProtocol.maximumTargetBytes + 1),
            message: "hello").isValid == false)
        #expect(AgentMessagingOperation.send(target: "Build API", message: " \n\t ").isValid == false)
    }

    @Test func responseRequiresExactlyOneTypedPayload() {
        let target = session("Build API")
        let listed = AgentMessagingResponse.listed([target])
        #expect(listed.isValid)
        #expect(listed.sessions == [target])

        let receipt = AgentMessagingReceipt(outcome: .queued, explanation: "Queued — not delivered.")
        let sent = AgentMessagingResponse.receipt(receipt)
        #expect(sent.isValid)
        #expect(sent.receipt == receipt)

        let refused = AgentMessagingResponse.receipt(
            .refused("Not sent — ambiguous target.",
                     candidates: [target, session("Build API")]))
        #expect(refused.isValid)
        #expect(refused.receipt?.candidates.count == 2)

        #expect(!AgentMessagingResponse(sessions: [], receipt: receipt).isValid)
        #expect(!AgentMessagingResponse().isValid)
    }

    @Test func targetLookupIsExactAndReportsAmbiguity() {
        let first = session("Build API", id: "11111111-2222-4333-8444-555555555555")
        let second = session("Build API", id: "22222222-3333-4444-8555-666666666666")
        let unique = session("Docs", id: "33333333-4444-4555-8666-777777777777")
        let all = [first, second, unique]

        #expect(AgentMessagingTarget.candidates(for: "docs", in: all).map(\.terminalID) == [unique.terminalID])
        #expect(AgentMessagingTarget.candidates(for: unique.shortID, in: all).map(\.terminalID) == [unique.terminalID])
        #expect(AgentMessagingTarget.candidates(for: unique.terminalID, in: all).map(\.terminalID) == [unique.terminalID])
        #expect(AgentMessagingTarget.candidates(for: "Build API", in: all).count == 2)
        #expect(AgentMessagingTarget.candidates(for: "missing", in: all).isEmpty)
    }

    @Test func shortIdentifierIsStableForUUIDStrings() {
        #expect(AgentMessagingTarget.shortID(for: "11111111-2222-4333-8444-555555555555") == "11111111")
        #expect(AgentMessagingTarget.shortID(for: "ABC").count == 3)
        #expect(AgentMessagingTarget.shortID(for: "") == "")
    }

    @Test func capabilityRevisionIsExactAndOlderHostsRemainUnsupported() throws {
        let legacy = try JSONDecoder().decode(HostRuntimeInfo.self, from: Data("{\"buildIdentity\":null}".utf8))
        #expect(!legacy.supportsAgentMessaging)
        let current = HostRuntimeInfo(buildIdentity: nil,
                                      agentMessagingRevision: HostRuntimeInfo.currentAgentMessagingRevision)
        #expect(current.supportsAgentMessaging)
        #expect(!HostRuntimeInfo(buildIdentity: nil,
                                 agentMessagingRevision: AgentMessagingProtocol.version - 1)
            .supportsAgentMessaging)
        #expect(!HostRuntimeInfo(buildIdentity: nil,
                                 agentMessagingRevision: AgentMessagingProtocol.version + 1)
            .supportsAgentMessaging)
        #expect(HostRuntimeInfo.currentAgentMessagingRevision == AgentMessagingProtocol.version)
    }

    @Test func requestCarriesItsProtocolVersionAndRejectsMismatch() throws {
        let request = AgentMessagingRequest(
            identity: .terminal(id: terminal, credential: "terminal-token"), operation: .list)
        #expect(request.version == AgentMessagingProtocol.version)
        #expect(request.isWellFormed)
        let object = try #require(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(request)) as? [String: Any])
        #expect(object["version"] as? Int == AgentMessagingProtocol.version)

        // A request from a different build is never well formed, and a legacy
        // frame without the discriminator does not decode at all.
        #expect(!AgentMessagingRequest(version: AgentMessagingProtocol.version + 1,
                                       identity: request.identity, operation: .list).isWellFormed)
        let legacy = Data(#"{"identity":{"type":"terminal","id":"\#(terminal)","credential":"terminal-token"},"operation":{"type":"list"}}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(AgentMessagingRequest.self, from: legacy)
        }
    }

    @Test func unknownReceiptIsValidButNotDelivery() {
        let unknown = AgentMessagingReceipt(
            outcome: .unknown,
            explanation: "Delivery is unknown — do not retry automatically.")
        let response = AgentMessagingResponse.receipt(unknown)
        #expect(response.isValid)
        #expect(response.receipt?.outcome == .unknown)
        #expect(response.receipt?.outcome != .refused)
        #expect(response.receipt?.outcome != .submitted)
    }

    private func session(_ name: String,
                         id: String = "11111111-2222-4333-8444-555555555555") -> AgentMessagingSession {
        AgentMessagingSession(terminalID: id, shortID: AgentMessagingTarget.shortID(for: id),
                              name: name, harness: .claudeCode, directory: "/tmp/repo",
                              branch: "main", status: .idle, availability: .receivesNow)
    }
}
