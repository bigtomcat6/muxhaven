import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing

struct CodexAdapterTests {
    @Test func onlyCompletionIsObservedAndSessionScoped() throws {
        let at = Date(timeIntervalSince1970: 100)
        let session = HarnessSessionID("ses-fixture-1")
        #expect(CodexAdapter.capabilities == [.succeeded, .sessionBinding])
        #expect(CodexAdapter.kind == .codexCLI)
        let evidence = StatusEvidence(
            source: .codexNotify, event: "turn.completed", observedAt: at,
            selectedSession: session, rootSession: session, transport: "notify"
        )
        #expect(CodexAdapter.parse(CodexFixtures.turnSucceeded, at: at) == [
            ParsedSignal(.status(.executionSucceeded), session: session, outcome: "turn:turn-fixture-1"),
            ParsedSignal(.evidence(evidence), session: session)
        ])
        let encoded = try #require(String(data: JSONEncoder().encode(evidence), encoding: .utf8))
        #expect(!encoded.contains("synthetic"))
        #expect(CodexAdapter.parse(CodexFixtures.unknownEvent).isEmpty)
        #expect(CodexAdapter.parse(CodexFixtures.malformed).isEmpty)
    }

    @Test func unknownNewerMissingAndWrongFieldsAreIgnored() throws {
        let object = try #require(JSONSerialization.jsonObject(with: CodexFixtures.turnSucceeded) as? [String: Any])
        for key in object.keys {
            var changed = object; changed.removeValue(forKey: key)
            #expect(CodexAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
            changed = object; changed[key] = NSNull()
            #expect(CodexAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
        for (key, value) in [("schema_version", 2 as Any), ("thread-id", "\n" as Any),
                             ("turn-id", "" as Any), ("input-messages", [1] as Any)] {
            var changed = object; changed[key] = value
            #expect(CodexAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
        #expect(CodexAdapter.parse(Data(repeating: 32, count: 65_537)).isEmpty)
    }
}
