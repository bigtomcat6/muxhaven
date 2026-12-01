import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

struct RuntimeIdentityTests {
    @Test func legacyIdentityHasNoHostBuild() throws {
        let legacy = Data(#"{"version":"0.4.0","build":"1","sourceRevision":null,"sourceDirty":null,"statusRevision":4}"#.utf8)
        let decoded = try JSONDecoder().decode(RuntimeBuildIdentity.self, from: legacy)
        #expect(decoded.hostBuild == nil)
        #expect(decoded.statusRevision == 4)
    }

    @Test func hostBuildIsIndependentAndOptionalInRuntimeIdentity() throws {
        let key = try HostBuildKey(rawValue: String(repeating: "b", count: 64))
        let identity = RuntimeBuildIdentity(
            version: "0.4.0", build: "42",
            hostBuild: HostBuildIdentity(key: key, inputsSchema: 1))
        let decoded = try JSONDecoder().decode(RuntimeBuildIdentity.self, from: JSONEncoder().encode(identity))
        #expect(decoded.hostBuild?.key == key)
        #expect(decoded.hostBuild?.inputsSchema == 1)
        #expect(decoded.statusRevision == RuntimeBuildIdentity.currentStatusRevision)
    }

    @Test func bundleReadsOnlyItsOwnHostManifest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try HostBuildKey(rawValue: String(repeating: "c", count: 64))
        let support = root.appendingPathComponent("MuxHavenHostRuntime.app")
        let supportResources = support.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: supportResources, withIntermediateDirectories: true)
        // A full input manifest can exceed the legacy 16 KiB receipt bound.
        let audit = String(repeating: "x", count: 20_000)
        try Data(#"{"key":"\#(key.rawValue)","inputsSchema":1,"schema":1,"audit":"\#(audit)"}"#.utf8)
            .write(to: supportResources.appendingPathComponent("host-build.json"))
        let supportIdentity = RuntimeBuildIdentity.read(bundleURL: support)
        #expect(supportIdentity.hostBuild?.key == key)
        #expect(supportIdentity.version == "unknown")

        // A desktop parent that merely contains a support app does not inherit its key.
        let desktop = root.appendingPathComponent("Desktop.app")
        let helper = desktop.appendingPathComponent("Contents/Helpers/MuxHavenHostRuntime.app")
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Contents/Resources"),
                                                withIntermediateDirectories: true)
        try Data(#"{"key":"\#(key.rawValue)","inputsSchema":1}"#.utf8)
            .write(to: helper.appendingPathComponent("Contents/Resources/host-build.json"))
        #expect(RuntimeBuildIdentity.read(bundleURL: desktop).hostBuild == nil)
    }

    @Test func legacyHelloExplainsUnknownStatusImplementation() throws {
        let data = Data(#"{"version":1,"hostID":"00000000-0000-0000-0000-000000000001","generation":"00000000-0000-0000-0000-000000000002","discoveryRevision":1}"#.utf8)
        let hello = try JSONDecoder().decode(HostHello.self, from: data)
        #expect(hello.buildIdentity == nil)
        #expect(!hello.supportsReliableStatus)
    }

    // Status revision 5 separates snapshot authority from transport health; wire, discovery and OpenCode
    // launch revisions stay where the integrated baseline left them.
    @Test func statusRevisionFiveOnlyGatesTheStatusImplementation() throws {
        #expect(RuntimeBuildIdentity.currentStatusRevision == 5)
        let older = RuntimeBuildIdentity(version: "0.4.0", build: "1", statusRevision: 4)
        let current = RuntimeBuildIdentity(version: "0.4.0", build: "2", statusRevision: 5)
        #expect(!HostRuntimeInfo(buildIdentity: older, openCodeLaunchRevision: 2).supportsReliableStatus)
        #expect(HostRuntimeInfo(buildIdentity: current, openCodeLaunchRevision: 2).supportsReliableStatus)
        #expect(HostRuntimeInfo(buildIdentity: current, openCodeLaunchRevision: 1).openCodeLaunchRevision == 1)

        let olderHello = try JSONDecoder().decode(HostHello.self, from: JSONEncoder().encode(
            HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                      openCodeLaunchRevision: 2, openCodeSharedServiceRevision: 1, buildIdentity: older)))
        #expect(!olderHello.supportsReliableStatus)
        try olderHello.validateOpenCodeLaunch(required: true)
        try olderHello.validateDiscovery(.recover(TerminalSessionID(), nil, nil, false))

        let hello = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                              openCodeLaunchRevision: 2, buildIdentity: current)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any])
        #expect(encoded["version"] as? Int == 1)
        #expect(encoded["discoveryRevision"] as? Int == 1)
        #expect(encoded["openCodeLaunchRevision"] as? Int == 2)
        #expect((encoded["buildIdentity"] as? [String: Any])?["statusRevision"] as? Int == 5)
        #expect(try JSONDecoder().decode(HostHello.self, from: JSONEncoder().encode(hello)).supportsReliableStatus)
        // A current status contract does not imply the independent shared-service capability.
        #expect(throws: TerminalHostError.self) { try hello.validateOpenCodeLaunch(required: true) }
    }

    @Test func repositoryCapabilityIsIndependentAndAbsentMeansUnsupported() throws {
        let legacy = try JSONDecoder().decode(HostRuntimeInfo.self, from: Data("{\"buildIdentity\":null}".utf8))
        #expect(legacy.repositoryRevision == nil && !legacy.supportsRepositoryReview)
        let current = HostRuntimeInfo(buildIdentity: nil, openCodeLaunchRevision: 2, repositoryRevision: 1)
        #expect(current.supportsRepositoryReview && !current.supportsReliableStatus)
        let decoded = try JSONDecoder().decode(HostRuntimeInfo.self, from: JSONEncoder().encode(current))
        #expect(decoded.repositoryRevision == 1 && decoded.openCodeLaunchRevision == 2)
    }

    @Test func claudeRecoveryCapabilityIsExactAndRequiresLifecycleTransfer() throws {
        let legacy = try JSONDecoder().decode(HostHello.self, from: Data(
            #"{"version":1,"hostID":"00000000-0000-0000-0000-000000000001","generation":"00000000-0000-0000-0000-000000000002","hostLifecycleRevision":1,"recordTransferRevision":1}"#.utf8))
        #expect(!legacy.supportsClaudeRecovery)
        let legacyInfo = try JSONDecoder().decode(HostRuntimeInfo.self, from: Data(
            #"{"buildIdentity":null,"hostLifecycleRevision":1,"recordTransferRevision":1}"#.utf8))
        #expect(!legacyInfo.supportsClaudeRecovery)

        let hello = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                              hostLifecycleRevision: 1, recordTransferRevision: 1,
                              claudeRecoveryRevision: 1)
        #expect(hello.supportsClaudeRecovery)
        let info = HostRuntimeInfo(buildIdentity: nil, hostLifecycleRevision: 1,
                                   recordTransferRevision: 1, claudeRecoveryRevision: 1)
        #expect(info.supportsClaudeRecovery)
        #expect(!HostRuntimeInfo(buildIdentity: nil, hostLifecycleRevision: 1,
                                 recordTransferRevision: 1, claudeRecoveryRevision: 2)
            .supportsClaudeRecovery)
        #expect(!HostRuntimeInfo(buildIdentity: nil, hostLifecycleRevision: 1,
                                 claudeRecoveryRevision: 1).supportsClaudeRecovery)
    }

    @Test func endAndForgetCapabilityIsExactAndAbsentMeansUnsupported() throws {
        let legacyHello = try JSONDecoder().decode(HostHello.self, from: Data(
            #"{"version":1,"hostID":"00000000-0000-0000-0000-000000000001","generation":"00000000-0000-0000-0000-000000000002","hostLifecycleRevision":1}"#.utf8))
        #expect(!legacyHello.supportsEndAndForget)
        let legacyInfo = try JSONDecoder().decode(HostRuntimeInfo.self, from: Data(
            #"{"buildIdentity":null,"hostLifecycleRevision":1}"#.utf8))
        #expect(!legacyInfo.supportsEndAndForget)

        let hello = HostHello(version: HostHello.version, hostID: UUID(), generation: UUID(),
                              hostLifecycleRevision: 1, endAndForgetRevision: 1)
        #expect(hello.supportsEndAndForget)
        let info = HostRuntimeInfo(buildIdentity: nil, hostLifecycleRevision: 1,
                                   endAndForgetRevision: 1)
        #expect(info.supportsEndAndForget)
        let unknown = HostRuntimeInfo(buildIdentity: nil, hostLifecycleRevision: 1,
                                      endAndForgetRevision: 2)
        #expect(!unknown.supportsEndAndForget)
        let unmanaged = HostRuntimeInfo(buildIdentity: nil, endAndForgetRevision: 1)
        #expect(!unmanaged.supportsEndAndForget)
    }

    @Test func bundleReceiptIsCapturedWithoutGuessingCheckoutIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("Fixture.app")
        let resources = root.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let plist: [String: Any] = ["CFBundleShortVersionString": "0.4.0", "CFBundleVersion": "42"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("Contents/Info.plist"))
        let receipt = resources.appendingPathComponent("release-source.json")
        try Data(#"{"commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","tag":"v0.4.0"}"#.utf8).write(to: receipt)
        let identity = RuntimeBuildIdentity.read(bundleURL: root)
        #expect(identity.version == "0.4.0")
        #expect(identity.build == "42")
        #expect(identity.sourceRevision == String(repeating: "a", count: 40))
        try Data(#"{"commit":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8).write(to: receipt)
        #expect(identity.sourceRevision == String(repeating: "a", count: 40))
        try Data(#"{"commit":"unverified checkout"}"#.utf8).write(to: receipt)
        #expect(RuntimeBuildIdentity.read(bundleURL: root).sourceRevision == nil)
    }
}
