#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

/// Disposable application-support, cache and temporary roots. Nothing here
/// touches the real per-user cache or a live singleton location.
private final class HostServiceDiscoveryFixture {
    let root: URL
    let support: URL
    let cache: URL
    let temporary: URL
    let namespace: String

    init(namespace: String = "org.muxhaven.test." + UUID().uuidString.prefix(8)) throws {
        root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("hsd-" + UUID().uuidString.prefix(12), isDirectory: true)
        support = root.appendingPathComponent("Support", isDirectory: true)
        cache = root.appendingPathComponent("Cache", isDirectory: true)
        temporary = root.appendingPathComponent("Temporary", isDirectory: true)
        for directory in [root, support, cache, temporary] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        self.namespace = namespace
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func cataloguePath() throws -> URL {
        try HostServicePaths.cataloguePath(namespace: namespace, base: support)
    }

    func makeCatalogue() throws -> URL {
        let catalogue = try HostServicePaths.catalogueDirectory(
            namespace: namespace, base: support)
        _ = try SessionStore(directory: catalogue)
        return catalogue
    }

    func discovery(registration: HostServiceRegistration = .notRegistered) async
        -> HostServiceDiscovery {
        await HostServiceDiscovery.inspect(
            namespace: namespace, applicationSupport: support, cacheRoot: cache,
            temporaryBase: temporary, registration: { registration })
    }

    var durableRuntimeRoot: URL { cache.appendingPathComponent("mh", isDirectory: true) }

    func contents(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }
}

@Suite(.serialized)
struct HostServiceDiscoveryTests {
    @Test func verifiedAbsenceIsCleanWithoutCreatingAnything() async throws {
        let fixture = try HostServiceDiscoveryFixture()

        let discovery = await fixture.discovery()

        #expect(discovery == .clean)
        #expect(try fixture.contents(fixture.support).isEmpty)
        #expect(try fixture.contents(fixture.cache).isEmpty)
        #expect(try fixture.contents(fixture.temporary).isEmpty)
    }

    @Test func validZeroRecordCatalogueIsLegacyEvidenceWithoutCreatingAnEndpoint() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeCatalogue()

        let discovery = await fixture.discovery()

        #expect(discovery == .legacy(nil, catalogue: catalogue))
        #expect(!FileManager.default.fileExists(atPath: fixture.durableRuntimeRoot.path))
        #expect(try fixture.contents(fixture.temporary).isEmpty)
        #expect(try fixture.contents(fixture.support)
            == ["MuxHaven"])
    }

    @Test func damagedCatalogueIsUnresolvedInsteadOfFresh() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try HostServicePaths.catalogueDirectory(
            namespace: fixture.namespace, base: fixture.support)
        let database = catalogue.appendingPathComponent("sessions.sqlite")
        try Data("not sqlite".utf8).write(to: database)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: database.path)

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.incompatibleSchema))
        #expect(!FileManager.default.fileExists(atPath: fixture.durableRuntimeRoot.path))
    }

    @Test func emptyEndpointDirectoryIsNeitherLegacyNorClean() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        _ = try HostServicePaths(namespace: fixture.namespace, base: fixture.temporary)

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.unavailable))
        #expect(!FileManager.default.fileExists(atPath: fixture.durableRuntimeRoot.path))
    }

    @Test func heldTemporaryEndpointIsLegacyWithoutCreatingTheDurableEndpoint() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let temporary = try HostServicePaths(namespace: fixture.namespace, base: fixture.temporary)
        let owner = try HostServiceOwnership(paths: temporary)

        let discovery = await fixture.discovery()

        guard case .legacy(let endpoints, let catalogue) = discovery else {
            Issue.record("expected held temporary endpoint to be legacy evidence")
            return
        }
        #expect(endpoints?.primary.directory
            == (try HostServicePaths.prospective(
                namespace: fixture.namespace,
                base: HostServicePaths.runtimeBaseURL(cacheRoot: fixture.cache)).directory))
        #expect(endpoints?.companions.map(\.directory) == [temporary.directory])
        #expect(catalogue == (try fixture.cataloguePath()))
        #expect(!FileManager.default.fileExists(atPath: fixture.durableRuntimeRoot.path))
        withExtendedLifetime(owner) {}
    }

    @Test func unreadableEndpointIsUnresolvedAndNeverFallsBack() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let prospective = try HostServicePaths.prospective(
            namespace: fixture.namespace, base: fixture.temporary)
        try Data().write(to: prospective.directory)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: prospective.directory.path)

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.storageUnavailable))
        #expect(!FileManager.default.fileExists(atPath: fixture.durableRuntimeRoot.path))
    }

    @Test func matchingRegistrationIsLegacyEvidenceWithoutACatalogue() async throws {
        let fixture = try HostServiceDiscoveryFixture()

        for registration in [HostServiceRegistration.enabled, .requiresApproval] {
            let discovery = await fixture.discovery(registration: registration)
            #expect(discovery == .legacy(nil, catalogue: try fixture.cataloguePath()))
        }
        #expect(try fixture.contents(fixture.support).isEmpty)
    }

    @Test func unavailableRegistrationFailsClosedInsteadOfBootstrapping() async throws {
        let fixture = try HostServiceDiscoveryFixture()

        let discovery = await fixture.discovery(registration: .unavailable)

        #expect(discovery == .unresolved(.unavailable))
    }

    @Test func existingManagedDirectoryWinsOverLegacyEvidence() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        _ = try fixture.makeCatalogue()
        _ = try HostDirectoryStore(
            directory: try HostServicePaths.managedHostDirectory(
                namespace: fixture.namespace, base: fixture.support),
            verifiedFreshNamespace: true)

        let discovery = await fixture.discovery()

        #expect(discovery == .managed)
        #expect(!FileManager.default.fileExists(atPath: fixture.durableRuntimeRoot.path))
    }

    @Test func managedStateSurvivesDamagedLegacyEvidence() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        _ = try HostDirectoryStore(
            directory: try HostServicePaths.managedHostDirectory(
                namespace: fixture.namespace, base: fixture.support),
            verifiedFreshNamespace: true)
        let damaged = try HostServicePaths.prospective(
            namespace: fixture.namespace, base: fixture.temporary)
        try Data().write(to: damaged.directory)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: damaged.directory.path)

        let discovery = await fixture.discovery()

        #expect(discovery == .managed)
    }

    @Test func publishedRuntimeWithoutManagedStateIsContradictory() async throws {
        let fixture = try HostServiceDiscoveryFixture(
            namespace: HostDeploymentNamespace.production)
        let runtimes = fixture.support
            .appendingPathComponent("MuxHaven", isDirectory: true)
            .appendingPathComponent("Runtimes", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimes, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.storageUnavailable))
    }
}
#endif
