import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing

struct OpenCodeLiveStatusTests {
    private let session = HarnessSessionID("ses-fixture-1")

    @Test func defaultModelPromptBindsWithoutVariant() {
        #expect(OpenCodeAdapter.parse(OpenCodeFixtures.promptWithoutVariant) == [
            ParsedSignal(.bindSession(session), session: session),
            ParsedSignal(.status(.executionStarted), session: session)])
    }

    @Test func defaultModelCompletionDoesNotRequireVariantOrOptionalTokenTotal() throws {
        let expected = [ParsedSignal(.status(.executionSucceeded), session: session, outcome: "message:msg-fixture-2")]
        #expect(OpenCodeAdapter.parse(OpenCodeFixtures.successWithoutVariant) == expected)
        var event = try #require(JSONSerialization.jsonObject(with: OpenCodeFixtures.successWithoutVariant) as? [String: Any])
        var properties = try #require(event["properties"] as? [String: Any])
        var info = try #require(properties["info"] as? [String: Any])
        var tokens = try #require(info["tokens"] as? [String: Any])
        tokens.removeValue(forKey: "total"); info["tokens"] = tokens
        properties["info"] = info; event["properties"] = properties
        #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: event)) == expected)
    }

    @Test func retryAndPersistentPermissionAnswerAreReported() {
        #expect(OpenCodeAdapter.parse(OpenCodeFixtures.retryScheduled) == [ParsedSignal(.status(.retryScheduled), session: session)])
        #expect(OpenCodeAdapter.parse(OpenCodeFixtures.permissionAlwaysProvided) == [ParsedSignal(.status(.inputProvided), session: session)])
        #expect(OpenCodeAdapter.capabilities.contains(.retry))
    }

    @Test func summaryUpdateAndIncompleteAssistantNeverRestartOrCompleteATurn() throws {
        var event = try #require(JSONSerialization.jsonObject(with: OpenCodeFixtures.promptWithoutVariant) as? [String: Any])
        var properties = try #require(event["properties"] as? [String: Any])
        var info = try #require(properties["info"] as? [String: Any])
        info["summary"] = ["diffs": []]; properties["info"] = info; event["properties"] = properties
        #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: event)).isEmpty)
        event = try #require(JSONSerialization.jsonObject(with: OpenCodeFixtures.successWithoutVariant) as? [String: Any])
        properties = try #require(event["properties"] as? [String: Any]); info = try #require(properties["info"] as? [String: Any])
        for finish in ["tool-calls", "length", "unknown"] {
            info["finish"] = finish; properties["info"] = info; event["properties"] = properties
            #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: event)).isEmpty)
        }
    }
}
