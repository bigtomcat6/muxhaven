import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing

struct OpenCodeAdapterTests {
    @Test func onlyCompleteCapturedUserPromptCanAuthorizeBinding() throws {
        let first = HarnessSessionID("ses-fixture-1")
        #expect(OpenCodeAdapter.parse(OpenCodeFixtures.promptReceived) == [
            ParsedSignal(.bindSession(first), session: first), ParsedSignal(.status(.executionStarted), session: first)])
        let object = try #require(JSONSerialization.jsonObject(with: OpenCodeFixtures.promptReceived) as? [String: Any])
        for changed in mutations(object) {
            #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
        for invalid in ["", "\n", "ses-other"] {
            var changed = object
            var properties = try #require(changed["properties"] as? [String: Any])
            var info = try #require(properties["info"] as? [String: Any])
            info["sessionID"] = invalid
            properties["info"] = info; changed["properties"] = properties
            #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
        }
    }

    static let mappings: [(Data, AgentEvent)] = [
        (OpenCodeFixtures.userSubmittedWork, .executionStarted),
        (OpenCodeFixtures.idle, .resynchronized(.idle)),
        (OpenCodeFixtures.inputRequested, .inputRequested),
        (OpenCodeFixtures.inputProvided, .inputProvided),
        (OpenCodeFixtures.permissionRejected, .inputProvided),
        (OpenCodeFixtures.turnSucceeded, .executionSucceeded),
        (OpenCodeFixtures.turnFailed, .executionFailed),
        (OpenCodeFixtures.turnCancelled, .executionCancelled)
    ]

    @Test func observedMappingsAndExactCapabilities() {
        for (data, event) in Self.mappings {
            let outcome: String?
            switch event {
            case .executionSucceeded: outcome = "message:msg-fixture-2"
            case .executionFailed: outcome = "event:evt-fixture-5"
            case .executionCancelled: outcome = "event:evt-fixture-6"
            default: outcome = nil
            }
            #expect(OpenCodeAdapter.parse(data) == [ParsedSignal(.status(event), session: HarnessSessionID("ses-fixture-1"), outcome: outcome)])
        }
        #expect(OpenCodeAdapter.capabilities == [.started, .inputRequested, .inputProvided, .succeeded, .failed, .cancelled, .retry, .liveMonitoring])
        #expect(OpenCodeAdapter.kind == .opencode)
        #expect(OpenCodeAdapter.eventPath == "/event")
        // Unknown or malformed events cannot publish status.
        for data in [OpenCodeFixtures.unknownEvent, OpenCodeFixtures.malformed] {
            #expect(OpenCodeAdapter.parse(data).isEmpty)
        }
    }

    @Test func allObservedFieldRelationshipsAndTypesAreValidated() throws {
        for (data, _) in Self.mappings {
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for changed in mutations(object) {
                #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: changed)).isEmpty)
            }
        }
        var object = try #require(JSONSerialization.jsonObject(with: OpenCodeFixtures.turnSucceeded) as? [String: Any])
        var properties = try #require(object["properties"] as? [String: Any])
        var info = try #require(properties["info"] as? [String: Any])
        for (key, value) in [("sessionID", "ses-fixture-2"), ("role", "user"), ("finish", "tool-calls")] {
            var changed = info; changed[key] = value
            properties["info"] = changed; object["properties"] = properties
            #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: object)).isEmpty)
        }
        info["time"] = ["created": 2, "completed": 1]; properties["info"] = info; object["properties"] = properties
        #expect(OpenCodeAdapter.parse(try JSONSerialization.data(withJSONObject: object)).isEmpty)
    }

    // Required fields fail closed; documented optional fields may be absent, but never mistyped.
    private func mutations(_ object: [String: Any], path: String = "") -> [[String: Any]] {
        var result: [[String: Any]] = []
        for (key, value) in object {
            let fieldPath = path + "/" + key
            let optional = ["/properties/info/model/variant", "/properties/info/variant", "/properties/info/tokens/total"]
            var changed = object
            if !optional.contains(fieldPath) { changed.removeValue(forKey: key); result.append(changed) }
            changed = object; changed[key] = NSNull(); result.append(changed)
            if key == "sessionID" || key == "id" || key == "requestID" {
                changed = object; changed[key] = "\n"; result.append(changed)
            }
            if let child = value as? [String: Any], !["metadata", "responseHeaders"].contains(key) {
                for mutation in mutations(child, path: fieldPath) { changed = object; changed[key] = mutation; result.append(changed) }
            }
        }
        var newer = object; newer["syntheticNewerField"] = true; result.append(newer)
        return result
    }
}
