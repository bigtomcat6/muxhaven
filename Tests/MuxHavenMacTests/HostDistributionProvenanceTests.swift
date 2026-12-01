#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor
struct HostDistributionProvenanceTests {
    @Test func settingsUseCatalogDistributionVersionInsteadOfBundledHostVersion() async throws {
        _ = NSApplication.shared
        let fixture = try await CatalogFixture(order: HostDistributionOrder(
            channel: HostDeploymentNamespace.production, major: 0, minor: 1,
            patch: 19, build: 57))
        defer { fixture.close() }

        let model = AppModel(
            host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")),
            isDemo: true,
            captureBuildIdentity: {
                RuntimeBuildIdentity(version: "0.1.19", build: "57")
            })
        model.hostDistributionCatalogReader = fixture.reader
        model.hostRuntimes = [fixture.summary]
        await model.refreshHostDistributionOrders()

        #expect(model.hostDistributionBuild(for: fixture.summary) == "0.1.19 (57)")
        #expect(model.hostExecutionDistributionBuild(for: fixture.summary.info?.buildIdentity)
                == "0.1.19 (57)")
        // The bundled support app still reports its fixed placeholder identity.
        #expect(fixture.summary.info?.buildIdentity?.version == "1.0")
        #expect(fixture.summary.info?.buildIdentity?.build == "1")
    }

    @Test func missingCatalogOrderDoesNotClaimTheDesktopOrHostVersion() async throws {
        _ = NSApplication.shared
        let fixture = try await CatalogFixture(order: nil)
        defer { fixture.close() }

        let model = AppModel(
            host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")),
            isDemo: true,
            captureBuildIdentity: {
                RuntimeBuildIdentity(version: "0.1.19", build: "57")
            })
        model.hostDistributionCatalogReader = fixture.reader
        model.hostRuntimes = [fixture.summary]
        await model.refreshHostDistributionOrders()

        #expect(model.hostDistributionBuild(for: fixture.summary) == Strings.unknownBuild)
        #expect(model.hostExecutionDistributionBuild(for: fixture.summary.info?.buildIdentity)
                == Strings.unknownBuild)
        #expect(model.hostDistributionBuild(for: fixture.summary) != "1.0 (1)")
        #expect(model.hostDistributionBuild(for: fixture.summary) != "0.1.19 (57)")
    }

    @Test func catalogMatchesTheRuntimeKeyAndChannelExactly() async throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try HostDirectoryStore(directory: root)
        let first = try Self.key("a")
        let second = try Self.key("b")
        try await directory.register(Self.runtime(first))
        try await directory.register(Self.runtime(second))
        let firstOrder = HostDistributionOrder(
            channel: HostDeploymentNamespace.production, major: 0, minor: 1,
            patch: 19, build: 57)
        try await directory.activate(first, order: firstOrder,
                                     expectedRevision: try await directory.snapshot().revision,
                                     explicit: true)
        let secondOrder = HostDistributionOrder(
            channel: HostDeploymentNamespace.production, major: 0, minor: 1,
            patch: 20, build: 58)
        try await directory.activate(second, order: secondOrder,
                                     expectedRevision: try await directory.snapshot().revision,
                                     explicit: true)

        let reader = HostDistributionCatalogReader(
            databaseURL: root.appendingPathComponent("directory.sqlite"))
        let catalog = try reader.read()

        #expect(catalog.order(for: second, channel: HostDeploymentNamespace.production)
                == secondOrder)
        // The channel's high-water row now names the newer key, so the older key
        // is unknown rather than inheriting the current desktop version.
        #expect(catalog.order(for: first, channel: HostDeploymentNamespace.production) == nil)

        let betaOrder = HostDistributionOrder(
            channel: "beta", major: 0, minor: 1, patch: 18, build: 51)
        try await directory.activate(first, order: betaOrder,
                                     expectedRevision: try await directory.snapshot().revision,
                                     explicit: true)
        let updated = try reader.read()
        #expect(updated.order(for: first, channel: "beta") == betaOrder)
        #expect(updated.order(for: first, channel: HostDeploymentNamespace.production) == nil)
    }

    private static func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-distribution-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return root
    }

    private static func key(_ character: Character) throws -> HostBuildKey {
        try HostBuildKey(rawValue: String(repeating: String(character), count: 64))
    }

    private static func runtime(_ key: HostBuildKey) -> HostRuntimeRecord {
        HostRuntimeRecord(
            key: key, hostID: UUID(), namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready)
    }
}

private final class CatalogFixture {
    let root: URL
    let summary: HostRuntimeSummary
    let reader: HostDistributionCatalogReader

    init(order: HostDistributionOrder?) async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-distribution-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let directory = try HostDirectoryStore(directory: root)
        let key = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
        let record = HostRuntimeRecord(
            key: key, hostID: UUID(), namespace: HostDeploymentNamespace.production,
            bundleRelativePath: "Runtimes/\(key.rawValue)/MuxHavenHostRuntime.app",
            phase: .ready)
        try await directory.register(record)
        try await directory.activate(
            key, order: order,
            expectedRevision: try await directory.snapshot().revision, explicit: true)
        let snapshot = try await directory.snapshot()
        let activated = snapshot.runtimes.first { $0.key == key } ?? record
        self.root = root
        self.summary = HostRuntimeSummary(
            runtime: activated,
            info: HostRuntimeInfo(
                buildIdentity: RuntimeBuildIdentity(
                    version: "1.0", build: "1",
                    hostBuild: HostBuildIdentity(key: key, inputsSchema: 1))),
            liveCount: 1, problem: nil)
        self.reader = HostDistributionCatalogReader(
            databaseURL: root.appendingPathComponent("directory.sqlite"))
    }

    func close() {
        try? FileManager.default.removeItem(at: root)
    }
}
#endif
