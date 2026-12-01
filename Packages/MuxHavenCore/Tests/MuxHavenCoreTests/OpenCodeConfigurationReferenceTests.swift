import Foundation
import Testing
@testable import MuxHavenCore

struct OpenCodeConfigurationReferenceTests {
    let reference = OpenCodeConfigurationReference(name: "Work", path: "/synthetic/配置 a'b.jsonc")

    @Test func legacyPreferencesAndSessionDecode() throws {
        let old = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        #expect(old.openCodeConfigurations.isEmpty)
        #expect(old.lastOpenCodeConfigurationID == nil)
        let session = TerminalSession(title: "Old", workingDirectory: "/tmp", harness: .shell)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        object.removeValue(forKey: "openCodeConfiguration")
        let decoded = try JSONDecoder().decode(TerminalSession.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.openCodeConfiguration == nil)
    }

    @Test func metadataRoundTripsAndSnapshotIsIndependent() throws {
        var preferences = Preferences()
        preferences.openCodeConfigurations = [reference]
        preferences.lastOpenCodeConfigurationID = reference.id
        let encoded = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(Preferences.self, from: encoded)
        #expect(decoded == preferences)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(reference)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "name", "path"])
        let session = TerminalSession(title: "New", workingDirectory: "/tmp", harness: .shell, openCodeConfiguration: reference)
        preferences.openCodeConfigurations[0].name = "Changed"
        #expect(session.openCodeConfiguration?.name == "Work")
    }

    @Test(arguments: HarnessKind.allCases)
    func referenceOnlyLaunchesWithOpenCode(kind: HarnessKind) throws {
        let request = LaunchRequest(harness: kind, directory: "/tmp", openCodeConfiguration: reference)
        let validated = try request.validated(available: Set(HarnessKind.allCases), firstPromptSupported: false)
        #expect(validated.openCodeConfiguration == (kind == .opencode ? reference : nil))
    }
}
