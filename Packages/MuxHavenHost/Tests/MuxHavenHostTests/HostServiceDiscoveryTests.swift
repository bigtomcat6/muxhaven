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

    init(namespace: String = "org.muxhaven.test." + UUID().uuidString.prefix(8),
         supportName: String = "Support") throws {
        root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("hsd-" + UUID().uuidString.prefix(12), isDirectory: true)
        support = root.appendingPathComponent(supportName, isDirectory: true)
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

    func contentsByName(_ directory: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try contents(directory) {
            result[name] = try Data(contentsOf: directory.appendingPathComponent(name))
        }
        return result
    }

    /// A real schema-1 catalogue copied from a live WAL-mode writer. The donor
    /// stays open while the files are copied so the destination really carries
    /// an uncheckpointed `-wal`, and optionally a `-shm`, like a crashed or
    /// still-starting legacy Host would.
    func makeWALCatalogue(copyingSharedMemory: Bool, checkpointSchema: Bool = false) throws -> URL {
        let donor = try HostServicePaths.catalogueDirectory(
            namespace: namespace + ".donor", base: support)
        if checkpointSchema { _ = try SessionStore(directory: donor) }
        let store = try SessionStore(directory: donor)
        if checkpointSchema {
            let terminal = TerminalSession(title: "Only in WAL", workingDirectory: "/tmp",
                                           harness: .shell, process: .exited(code: 0))
            try store.save(RetainedSession(generation: UUID(), terminal: terminal))
        }
        let catalogue = try HostServicePaths.catalogueDirectory(
            namespace: namespace, base: support)
        var suffixes = ["", "-wal"]
        if copyingSharedMemory { suffixes.append("-shm") }
        for suffix in suffixes {
            let source = donor.appendingPathComponent("sessions.sqlite" + suffix)
            let destination = catalogue.appendingPathComponent("sessions.sqlite" + suffix)
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
        withExtendedLifetime(store) {}
        return catalogue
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
        let before = try fixture.contentsByName(catalogue)

        let discovery = await fixture.discovery()

        #expect(discovery == .legacy(nil, catalogue: catalogue))
        #expect(try fixture.contentsByName(catalogue) == before)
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

    @Test func unconfirmedWALWithoutSharedMemoryIsUnresolvedAndNeverWrites() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeWALCatalogue(copyingSharedMemory: false)
        let before = try fixture.contentsByName(catalogue)

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.incompatibleSchema))
        #expect(try fixture.contentsByName(catalogue) == before)
    }

    @Test func matchingRegistrationStillRoutesWhenCatalogueNeedsWALRecovery() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeWALCatalogue(copyingSharedMemory: false, checkpointSchema: true)
        let before = try fixture.contentsByName(catalogue)

        // The checkpointed schema looks valid but the newest record is in WAL.
        #expect(await fixture.discovery() == .unresolved(.incompatibleSchema))
        for registration in [HostServiceRegistration.enabled, .requiresApproval] {
            let discovery = await fixture.discovery(registration: registration)
            #expect(discovery == .legacyRoutingOnly(.registered, catalogue: catalogue))
        }
        #expect(try fixture.contentsByName(catalogue) == before)
    }

    @Test(arguments: ["-journal", "-wal"])
    func untrustedSidecarIsUnresolvedEvenWithMatchingRegistration(suffix: String) async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeCatalogue()
        let sidecar = catalogue.appendingPathComponent("sessions.sqlite" + suffix)
        try Data("not a SQLite log".utf8).write(to: sidecar)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar.path)
        let before = try fixture.contentsByName(catalogue)

        #expect(await fixture.discovery(registration: .enabled) == .unresolved(.incompatibleSchema))
        #expect(try fixture.contentsByName(catalogue) == before)
    }

    @Test func newRollbackEvidenceDuringRegistrationInvalidatesWALRouting() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeWALCatalogue(copyingSharedMemory: false)
        let journal = catalogue.appendingPathComponent("sessions.sqlite-journal")

        let discovery = await HostServiceDiscovery.inspect(
            namespace: fixture.namespace, applicationSupport: fixture.support,
            cacheRoot: fixture.cache, temporaryBase: fixture.temporary
        ) {
            do {
                try Data([1]).write(to: journal)
                return .enabled
            } catch {
                Issue.record("failed to add the synthetic rollback journal: \(error)")
                return .unavailable
            }
        }

        #expect(discovery == .unresolved(.incompatibleSchema))
        #expect(try Data(contentsOf: journal) == Data([1]))
    }

    @Test func checkpointedWALModeDatabaseWithNoSidecarsDoesNotCreateThem() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeCatalogue()
        for suffix in ["-wal", "-shm"] {
            try FileManager.default.removeItem(at: catalogue.appendingPathComponent("sessions.sqlite" + suffix))
        }
        let before = try fixture.contentsByName(catalogue)
        let database = try #require(before["sessions.sqlite"])
        #expect(Array(database[18...19]) == [2, 2]) // WAL-mode header survives checkpointing.
        var beforeInfo = stat()
        try #require(lstat(catalogue.path, &beforeInfo) == 0)

        let discovery = await fixture.discovery()

        #expect(discovery == .legacy(nil, catalogue: catalogue))
        #expect(try fixture.contentsByName(catalogue) == before)
        var afterInfo = stat()
        try #require(lstat(catalogue.path, &afterInfo) == 0)
        // Creating and unlinking a transient sidecar also changes the directory.
        #expect(beforeInfo.st_mtimespec.tv_sec == afterInfo.st_mtimespec.tv_sec)
        #expect(beforeInfo.st_mtimespec.tv_nsec == afterInfo.st_mtimespec.tv_nsec)
    }

    @Test func emptyWALWithoutSharedMemoryIsReadWithoutCreatingIt() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeCatalogue()
        // A cleanly closed WAL-mode catalogue keeps a truncated `-wal`; losing
        // its shared-memory index must not recreate one during discovery.
        try FileManager.default.removeItem(
            at: catalogue.appendingPathComponent("sessions.sqlite-shm"))
        let before = try fixture.contentsByName(catalogue)

        let discovery = await fixture.discovery()

        #expect(discovery == .legacy(nil, catalogue: catalogue))
        #expect(try fixture.contentsByName(catalogue) == before)
    }

    @Test func populatedCatalogueIsLegacyEvidenceWithoutWriting() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeCatalogue()
        do {
            let store = try SessionStore(directory: catalogue)
            for index in 0..<2 {
                let terminal = TerminalSession(
                    title: "Fixture \(index)", workingDirectory: "/tmp",
                    harness: .shell, process: .exited(code: 0))
                try store.save(RetainedSession(generation: UUID(), terminal: terminal))
            }
        }
        let before = try fixture.contentsByName(catalogue)

        let discovery = await fixture.discovery()

        #expect(discovery == .legacy(nil, catalogue: catalogue))
        #expect(try fixture.contentsByName(catalogue) == before)
    }

    @Test func applicationSupportPathWithSpacesIsReadWithoutWriting() async throws {
        let fixture = try HostServiceDiscoveryFixture(supportName: "Application Support")
        let catalogue = try fixture.makeCatalogue()
        let before = try fixture.contentsByName(catalogue)

        let discovery = await fixture.discovery()

        #expect(discovery == .legacy(nil, catalogue: catalogue))
        #expect(try fixture.contentsByName(catalogue) == before)
    }

    @Test func sharedMemoryIsUnresolvedAndNeverRewrittenByDiscovery() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let catalogue = try fixture.makeWALCatalogue(copyingSharedMemory: true)
        let before = try fixture.contentsByName(catalogue)

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.incompatibleSchema))
        #expect(try fixture.contentsByName(catalogue) == before)
    }

    @Test func idleRuntimeDebrisDoesNotMaskEnabledRegistration() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        _ = try HostServicePaths(namespace: fixture.namespace, base: fixture.temporary)

        for registration in [HostServiceRegistration.enabled, .requiresApproval] {
            let discovery = await fixture.discovery(registration: registration)
            #expect(discovery == .legacy(nil, catalogue: try fixture.cataloguePath()))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.durableRuntimeRoot.path))
    }

    @Test func unreadableTemporaryLockDoesNotMaskAHeldDurableOwner() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let durable = try HostServicePaths(
            namespace: fixture.namespace,
            base: try HostServicePaths.runtimeBase(cacheRoot: fixture.cache))
        let owner = try HostServiceOwnership(paths: durable)
        let temporary = try HostServicePaths(namespace: fixture.namespace, base: fixture.temporary)
        try FileManager.default.createSymbolicLink(
            at: temporary.directory.appendingPathComponent("l"),
            withDestinationURL: fixture.root.appendingPathComponent("missing-lock"))

        let discovery = await fixture.discovery()

        #expect(discovery == .legacyRoutingOnly(.heldDurable(durable), catalogue: try fixture.cataloguePath()))
        withExtendedLifetime(owner) {}
    }

    @Test func damagedTemporaryDirectoryDoesNotMaskAHeldDurableOwner() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let durable = try HostServicePaths(
            namespace: fixture.namespace,
            base: try HostServicePaths.runtimeBase(cacheRoot: fixture.cache))
        let damaged = try HostServicePaths.prospective(namespace: fixture.namespace,
                                                        base: fixture.temporary).directory
        try Data().write(to: damaged)
        // The strict resolver still refuses the incomplete exclusion set.
        let owner = try HostServiceOwnership(paths: durable)
        defer { withExtendedLifetime(owner) {} }
        #expect(throws: (any Error).self) {
            _ = try HostServicePaths.existingEndpoints(namespace: fixture.namespace,
                temporaryBase: fixture.temporary, cacheRoot: fixture.cache)
        }

        let discovery = await fixture.discovery()

        #expect(discovery == .legacyRoutingOnly(.heldDurable(durable), catalogue: try fixture.cataloguePath()))
    }

    @Test func unsafeCatalogueAncestorIsUnresolvedInsteadOfAbsent() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let muxhaven = fixture.support.appendingPathComponent("MuxHaven", isDirectory: true)
        try FileManager.default.createDirectory(
            at: muxhaven, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(
            at: muxhaven.appendingPathComponent("Instances", isDirectory: true),
            withDestinationURL: fixture.root.appendingPathComponent("missing"))

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.incompatibleSchema))
    }

    @Test func unsafeManagedAncestorIsUnresolvedInsteadOfClean() async throws {
        let fixture = try HostServiceDiscoveryFixture()
        let muxhaven = fixture.support.appendingPathComponent("MuxHaven", isDirectory: true)
        try FileManager.default.createDirectory(
            at: muxhaven, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(
            at: muxhaven.appendingPathComponent("Hosts", isDirectory: true),
            withDestinationURL: fixture.root.appendingPathComponent("missing"))

        let discovery = await fixture.discovery()

        #expect(discovery == .unresolved(.storageUnavailable))
    }
}
#endif
