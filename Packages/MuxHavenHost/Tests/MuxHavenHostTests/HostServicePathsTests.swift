#if canImport(Darwin)
import Foundation
import Darwin
import Testing
import MuxHavenCore
import MuxHavenIngress
@testable import MuxHavenHost

/// A disposable cache root and temporary base. Nothing here touches the real
/// per-user cache or pre-upgrade Host locations.
private final class HostServicePathsFixture {
    let root: URL
    let cache: URL
    let temporary: URL
    let namespace: String

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("hsp-" + UUID().uuidString.prefix(12), isDirectory: true)
        cache = root.appendingPathComponent("Cache", isDirectory: true)
        temporary = root.appendingPathComponent("Temporary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: cache, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        namespace = "org.muxhaven.test." + UUID().uuidString.prefix(8)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func mode(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            as? NSNumber)?.intValue
    }

    func endpoints() throws -> HostServiceEndpoints {
        try HostServicePaths.endpoints(
            namespace: namespace, temporaryBase: temporary, cacheRoot: cache)
    }

    func temporaryPaths() throws -> HostServicePaths {
        try HostServicePaths(namespace: namespace, base: temporary)
    }

    func durablePaths() throws -> HostServicePaths {
        try HostServicePaths(
            namespace: namespace, base: HostServicePaths.runtimeBase(cacheRoot: cache))
    }
}

/// Runs a real second process that holds/attempts the exact flock the Host
/// ownership uses. This is the cross-process lock order under test.
private final class HostServiceLockChild {
    private let process: Process

    private init(process: Process) { self.process = process }

    static func hold(lock: URL, marker: URL) async throws -> HostServiceLockChild {
        let script = """
        use Fcntl qw(:flock);
        open(my $fh, '<', $ARGV[0]) or exit 4;
        flock($fh, LOCK_EX|LOCK_NB) or exit 3;
        open(my $m, '>', $ARGV[1]) or exit 5;
        $| = 1; print $m "held"; close($m);
        sleep 30;
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script, lock.path, marker.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path) {
            if !process.isRunning || ContinuousClock.now >= deadline {
                stop(process)
                throw HostServicePathsTestError.childDidNotStart(
                    process.terminationStatus)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return HostServiceLockChild(process: process)
    }

    /// Returns true when the child acquired the lock in its own process.
    static func attempt(lock: URL, create: Bool = false) throws -> Bool {
        let script = """
        use Fcntl qw(:flock O_RDWR O_CREAT);
        if ($ARGV[1]) {
            mkdir($ARGV[2], 0700) unless -d $ARGV[2];
        }
        sysopen(my $fh, $ARGV[0], O_RDWR | ($ARGV[1] ? O_CREAT : 0), 0600) or exit 4;
        flock($fh, LOCK_EX|LOCK_NB) or exit 3;
        exit 0;
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script, lock.path, create ? "1" : "0",
                             lock.deletingLastPathComponent().path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        switch process.terminationStatus {
        case 0: return true
        case 3: return false
        default:
            throw HostServicePathsTestError.childDidNotStart(
                process.terminationStatus)
        }
    }

    func release() { Self.stop(process) }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning && ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
        }
    }
}

private enum HostServicePathsTestError: Error {
    case childDidNotStart(Int32)
    case fixture
}

@Suite(.serialized)
struct HostServicePathsTests {
    @Test func runtimeBaseUsesOnlyThePrivateCacheSubdirectory() throws {
        let fixture = try HostServicePathsFixture()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: fixture.cache.path)
        let cacheModeBefore = try fixture.mode(fixture.cache)

        let base = try HostServicePaths.runtimeBase(cacheRoot: fixture.cache)
        let expected = fixture.cache.resolvingSymlinksInPath()
            .appendingPathComponent("mh", isDirectory: true)
        #expect(base.standardizedFileURL.path == expected.standardizedFileURL.path)
        #expect(try fixture.mode(base) == 0o700)
        // The system cache folder itself is never created, chmodded or replaced.
        #expect(try fixture.mode(fixture.cache) == cacheModeBefore)
        let temporaryRoot = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath().path
        #expect(!base.path.hasPrefix(temporaryRoot))
    }

    @Test func cacheRootIsTheConfstrPerUserCacheFolder() throws {
        let root = try HostServicePaths.cacheRoot()
        #expect(root.isFileURL)
        #expect(root.path.hasPrefix("/"))
        var info = stat()
        #expect(lstat(root.path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFDIR)
        #expect(info.st_uid == geteuid())
        // A cache root is not the temporary directory the old Host used.
        let temporary = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath().path
        #expect(root.resolvingSymlinksInPath().path != temporary)
    }

    @Test func discoveryPrefersTheHeldDurableEndpointEvenBeforeItListens() throws {
        let fixture = try HostServicePathsFixture()
        let endpoints = try fixture.endpoints()
        let writer = try HostServiceOwnership(
            paths: endpoints.primary, companions: endpoints.companions)
        // Both the durable endpoint and its pre-upgrade guard are held, and the
        // durable endpoint has not listened yet.
        #expect(HostServiceOwnership.executionState(paths: endpoints.primary) == .held)
        #expect(endpoints.companions.allSatisfy {
            HostServiceOwnership.executionState(paths: $0) == .held
        })
        #expect(!FileManager.default.fileExists(atPath: endpoints.primary.socket.path))

        let resolved = try HostServicePaths.current(
            namespace: fixture.namespace, temporaryBase: fixture.temporary,
            cacheRoot: fixture.cache)
        #expect(resolved.directory == endpoints.primary.directory)
        withExtendedLifetime(writer) {}
    }

    @Test func discoveryUsesAHeldTemporaryHostWhileDurableIsIdle() throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        let owner = try HostServiceOwnership(paths: temporary)
        let resolved = try HostServicePaths.current(
            namespace: fixture.namespace, temporaryBase: fixture.temporary,
            cacheRoot: fixture.cache)
        #expect(resolved.directory == temporary.directory)
        // Discovery must not create the durable endpoint merely because the old
        // endpoint is live.
        #expect(!FileManager.default.fileExists(
            atPath: fixture.cache.appendingPathComponent("mh").path))
        withExtendedLifetime(owner) {}
    }

    @Test func discoveryRefusesAnUnreadableLocationInsteadOfFallingBack() throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        try Data().write(to: temporary.directory.appendingPathComponent("l"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: temporary.directory.appendingPathComponent("l").path)

        #expect(throws: (any Error).self) {
            _ = try HostServicePaths.current(
                namespace: fixture.namespace, temporaryBase: fixture.temporary,
                cacheRoot: fixture.cache)
        }
    }

    @Test func prospectiveRuntimePathNamesTheLocationWithoutCreatingIt() throws {
        let fixture = try HostServicePathsFixture()
        let needs = try HostServicePaths.prospective(
            namespace: fixture.namespace, base: fixture.cache)
        #expect(!FileManager.default.fileExists(atPath: needs.directory.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.cache.path).isEmpty)
    }

    @Test func cataloguePathMatchesThePreparedLocationWithoutCreatingIt() throws {
        let fixture = try HostServicePathsFixture()
        let prospective = try HostServicePaths.cataloguePath(
            namespace: fixture.namespace, base: fixture.root)
        #expect(!FileManager.default.fileExists(atPath: prospective.path))
        let prepared = try HostServicePaths.catalogueDirectory(
            namespace: fixture.namespace, base: fixture.root)
        #expect(prepared.standardizedFileURL == prospective.standardizedFileURL)
    }

    @Test func managedDiscoveryPrefersTheHeldDurableBuild() throws {
        let fixture = try HostServicePathsFixture()
        let build = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
        let endpoints = try HostServicePaths.managedEndpoints(
            namespace: fixture.namespace, build: build,
            temporaryBase: fixture.temporary, cacheRoot: fixture.cache)
        let owner = try HostServiceOwnership(
            paths: endpoints.primary, companions: endpoints.companions)

        let resolved = try HostServicePaths.currentManaged(
            namespace: fixture.namespace, build: build,
            temporaryBase: fixture.temporary, cacheRoot: fixture.cache)
        #expect(resolved.directory == endpoints.primary.directory)
        withExtendedLifetime(owner) {}
    }

    @Test func liveTemporaryWriterIsJoinedBeforeTheDurableStoreIsOpened() async throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        try Data().write(to: temporary.directory.appendingPathComponent("l"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.directory.appendingPathComponent("l").path)
        let marker = fixture.root.appendingPathComponent("held")
        let child = try await HostServiceLockChild.hold(
            lock: temporary.directory.appendingPathComponent("l"), marker: marker)
        defer { child.release() }

        let endpoints = try fixture.endpoints()
        let catalogue = fixture.root.appendingPathComponent("Catalogue")
        #expect(throws: StatusIngressError.self) {
            _ = try HostServiceOwnership(
                paths: endpoints.primary, companions: endpoints.companions)
        }
        // The losing writer never reached the primary lock and never opened the
        // catalogue; the existing temporary writer keeps serving.
        #expect(!FileManager.default.fileExists(
            atPath: endpoints.primary.directory.appendingPathComponent("l").path))
        #expect(!FileManager.default.fileExists(atPath: catalogue.path))
        #expect(HostServiceOwnership.executionState(paths: temporary) == .held)
    }

    @Test func companionGuardIsReleasedWhenThePrimaryIsAlreadyHeld() throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        let durable = try fixture.durablePaths()
        let winner = try HostServiceOwnership(paths: durable)

        #expect(throws: StatusIngressError.self) {
            _ = try HostServiceOwnership(paths: durable, companions: [temporary])
        }
        // The failed writer released the temporary guard it had acquired first.
        #expect(HostServiceOwnership.executionState(paths: temporary) == .idle)
        let reacquired = try HostServiceOwnership(paths: temporary)
        withExtendedLifetime(winner) {}
        withExtendedLifetime(reacquired) {}
    }

    @Test func releasingWriterUnlocksGuardsDespiteInheritedDescriptorAliases() throws {
        let fixture = try HostServicePathsFixture()
        let endpoints = try fixture.endpoints()
        var writer: HostServiceOwnership? = try HostServiceOwnership(
            paths: endpoints.primary, companions: endpoints.companions)
        var aliases: [Int32] = []
        defer { for alias in aliases { close(alias) } }
        // A concurrent fork/PTY launch can briefly inherit open file
        // descriptions even though exec will close their CLOEXEC descriptors.
        for paths in endpoints.all {
            var expected = stat()
            try #require(lstat(paths.directory.appendingPathComponent("l").path, &expected) == 0)
            let descriptors = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd")
            let original = try #require(descriptors.compactMap(Int32.init).first { fd in
                var actual = stat()
                return fstat(fd, &actual) == 0 && actual.st_dev == expected.st_dev
                    && actual.st_ino == expected.st_ino
            })
            let alias = fcntl(original, F_DUPFD_CLOEXEC, 0)
            try #require(alias >= 0)
            aliases.append(alias)
        }
        #expect(writer != nil)
        writer = nil
        for paths in endpoints.all {
            #expect(HostServiceOwnership.executionState(paths: paths) == .idle)
        }
    }

    @Test func newWriterHoldsBothLocationsSoAPreUpgradeWriterCannotStart() throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        try Data().write(to: temporary.directory.appendingPathComponent("l"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.directory.appendingPathComponent("l").path)

        let writer = try HostServiceOwnership(
            paths: try fixture.durablePaths(), companions: [temporary])
        #expect(try HostServiceLockChild.attempt(
            lock: temporary.directory.appendingPathComponent("l")) == false)
        #expect(HostServiceOwnership.executionState(paths: temporary) == .held)
        withExtendedLifetime(writer) {}
    }

    @Test(arguments: [false, true], [false, true])
    func cleanStartupExcludesLaterLegacyWriter(directoryExists: Bool, managed: Bool) throws {
        let fixture = try HostServicePathsFixture()
        let build = try HostBuildKey(rawValue: String(repeating: "c", count: 64))
        // Resolve the old binary's exact path, then reproduce either a completely
        // absent endpoint or a directory which has never had a lock.
        let temporary = try managed
            ? HostServicePaths.managed(namespace: fixture.namespace, build: build,
                                       base: fixture.temporary)
            : fixture.temporaryPaths()
        if !directoryExists { try FileManager.default.removeItem(at: temporary.directory) }
        #expect(!FileManager.default.fileExists(
            atPath: temporary.directory.appendingPathComponent("l").path))

        let endpoints = try managed
            ? HostServicePaths.managedEndpoints(namespace: fixture.namespace, build: build,
                                                temporaryBase: fixture.temporary,
                                                cacheRoot: fixture.cache)
            : fixture.endpoints()
        let ownership = try HostServiceOwnership(
            paths: endpoints.primary, companions: endpoints.companions)
        defer { withExtendedLifetime(ownership) {} }
        let catalogue = fixture.root.appendingPathComponent("Catalogue")
        let store = try SessionStore(directory: catalogue)
        var storeOpens = 1
        // A separate old-style process normally mkdirs/opens O_CREAT before its
        // flock. Only a successful acquisition may proceed to store-open.
        if try HostServiceLockChild.attempt(
            lock: temporary.directory.appendingPathComponent("l"), create: true) {
            _ = try SessionStore(directory: catalogue)
            storeOpens += 1
        }
        #expect(storeOpens == 1)
        #expect(endpoints.companions.map(\.directory) == [temporary.directory])
        #expect(HostServiceOwnership.executionState(paths: temporary) == .held)
        #expect(try HostServicePaths.active(endpoints).directory == endpoints.primary.directory)
        #expect(!FileManager.default.fileExists(atPath: temporary.socket.path))
        withExtendedLifetime(store) {}
    }

    @Test func retirementProofCoversEveryLocationAndNeverRecreatesALock() throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        let durable = try fixture.durablePaths()
        for paths in [temporary, durable] {
            do {
                let owner = try HostServiceOwnership(paths: paths)
                #expect(HostServiceOwnership.executionState(paths: paths) == .held)
                withExtendedLifetime(owner) {}
            }
            #expect(HostServiceOwnership.executionState(paths: paths) == .idle)
        }
        let endpoints = HostServiceEndpoints(primary: durable, companions: [temporary])
        let proof = try HostServiceOwnership.acquireExistingForRetirement(
            endpoints: endpoints)
        try proof.validateOriginalIdentity()

        // Replacing the companion lock invalidates both the inode identity and
        // the exit proof; it is never silently accepted.
        let companionLock = temporary.directory.appendingPathComponent("l")
        try FileManager.default.removeItem(at: companionLock)
        try Data().write(to: companionLock)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: companionLock.path)
        #expect(throws: HostServiceOwnershipError.self) {
            try proof.validateOriginalIdentity()
        }
        withExtendedLifetime(proof) {}
    }

    @Test func retirementNeverRecreatesAMissingCompanionOrPrimaryLock() throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        let durable = try fixture.durablePaths()
        let owner = try HostServiceOwnership(paths: durable)
        withExtendedLifetime(owner) {}
        try FileManager.default.removeItem(
            at: durable.directory.appendingPathComponent("l"))
        try Data().write(to: temporary.directory.appendingPathComponent("l"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.directory.appendingPathComponent("l").path)

        // Ensure the durable directory still exists but its original lock is
        // gone: the proof refuses instead of creating it.
        #expect(throws: HostServiceOwnershipError.missingOriginalLock) {
            _ = try HostServiceOwnership.acquireExistingForRetirement(
                endpoints: HostServiceEndpoints(primary: durable,
                                                companions: [temporary]))
        }
        #expect(!FileManager.default.fileExists(
            atPath: durable.directory.appendingPathComponent("l").path))

        // A missing companion is skipped without creating it; the primary
        // original lock is still required.
        var durableOwner: HostServiceOwnership? = try HostServiceOwnership(paths: durable)
        durableOwner = nil
        let missingCompanion = try HostServicePaths(
            namespace: fixture.namespace + ".missing", base: fixture.temporary)
        var companion: HostServiceOwnership? = try HostServiceOwnership(paths: missingCompanion)
        companion = nil
        try FileManager.default.removeItem(
            at: missingCompanion.directory.appendingPathComponent("l"))
        let proof = try HostServiceOwnership.acquireExistingForRetirement(
            endpoints: HostServiceEndpoints(primary: durable,
                                            companions: [missingCompanion]))
        #expect(!FileManager.default.fileExists(
            atPath: missingCompanion.directory.appendingPathComponent("l").path))
        try proof.validateOriginalIdentity()
        withExtendedLifetime(proof) {}
    }

    @Test func retirementResolvesAPreUpgradeOnlyManagedRuntimeAtItsOriginalLock() throws {
        let fixture = try HostServicePathsFixture()
        let build = try HostBuildKey(rawValue: String(repeating: "b", count: 64))
        let temporary = try HostServicePaths.managed(
            namespace: fixture.namespace, build: build, base: fixture.temporary)
        do {
            let owner = try HostServiceOwnership(paths: temporary)
            withExtendedLifetime(owner) {}
        }
        let endpoints = try #require(try HostServicePaths.managedExistingEndpoints(
            namespace: fixture.namespace, build: build,
            temporaryBase: fixture.temporary, cacheRoot: fixture.cache))
        #expect(endpoints.primary.directory == temporary.directory)
        #expect(endpoints.companions.isEmpty)
        do {
            let proof = try HostServiceOwnership.acquireExistingForRetirement(
                endpoints: endpoints)
            try proof.validateOriginalIdentity()
        }

        // Once the durable endpoint also exists, both positions are held by the
        // retirement proof, preferring the durable one as primary.
        let durable = try HostServicePaths.managed(
            namespace: fixture.namespace, build: build,
            base: HostServicePaths.runtimeBase(cacheRoot: fixture.cache))
        do {
            let owner = try HostServiceOwnership(paths: durable)
            withExtendedLifetime(owner) {}
        }
        let both = try #require(try HostServicePaths.managedExistingEndpoints(
            namespace: fixture.namespace, build: build,
            temporaryBase: fixture.temporary, cacheRoot: fixture.cache))
        #expect(both.primary.directory == durable.directory)
        #expect(both.companions.map(\.directory) == [temporary.directory])
        do {
            let bothProof = try HostServiceOwnership.acquireExistingForRetirement(
                endpoints: both)
            try bothProof.validateOriginalIdentity()
        }
    }

    @Test func retirementRefusesWhileACompanionLocationIsStillLive() throws {
        let fixture = try HostServicePathsFixture()
        let temporary = try fixture.temporaryPaths()
        let durable = try fixture.durablePaths()
        let durableOwner = try HostServiceOwnership(paths: durable)
        let temporaryOwner = try HostServiceOwnership(paths: temporary)
        #expect(throws: HostServiceOwnershipError.originalLockHeld) {
            _ = try HostServiceOwnership.acquireExistingForRetirement(
                endpoints: HostServiceEndpoints(primary: durable,
                                                companions: [temporary]))
        }
        withExtendedLifetime(durableOwner) {}
        withExtendedLifetime(temporaryOwner) {}
    }

    @Test func exitProofRequiresTheOriginalLockInode() throws {
        let fixture = try HostServicePathsFixture()
        let durable = try fixture.durablePaths()
        do {
            let owner = try HostServiceOwnership(paths: durable)
            withExtendedLifetime(owner) {}
        }
        let original = try HostServiceOwnership.originalIdentity(paths: durable)
        #expect(try HostServiceOwnership.matchesOriginalIdentity(
            paths: durable, identity: original))

        // Replacing the named lock is a different generation, not idle evidence.
        let lock = durable.directory.appendingPathComponent("l")
        try FileManager.default.removeItem(at: lock)
        try Data().write(to: lock)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: lock.path)
        #expect(try !HostServiceOwnership.matchesOriginalIdentity(
            paths: durable, identity: original))

        // A missing original lock is likewise a refusal, never recreated.
        try FileManager.default.removeItem(at: lock)
        #expect(try !HostServiceOwnership.matchesOriginalIdentity(
            paths: durable, identity: original))
        #expect(!FileManager.default.fileExists(atPath: lock.path))
    }

    @Test func socketBoundaryUsesTheActualSunPathCapacity() throws {
        let fixture = try HostServicePathsFixture()
        let namespace = fixture.namespace
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)

        let fits = try longBase(socketBytes: capacity - 1, namespace: namespace,
                                fixture: fixture)
        let paths = try HostServicePaths(namespace: namespace, base: fits)
        #expect(paths.socket.path.utf8.count == capacity - 1)

        // Bind and connect on that exact canonical path. This proves the
        // acceptance boundary is the real sun_path capacity, not a guess.
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw HostServicePathsTestError.fixture }
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(chmod(paths.socket.path, 0o600) == 0)
        #expect(listen(descriptor, 4) == 0)
        let connection = try HostSocketConnection.connect(paths: paths)
        connection.close()
        Darwin.close(descriptor)

        // One byte over the capacity fails closed: no fallback and no directory
        // is prepared for the rejected endpoint.
        let over = try longBase(socketBytes: capacity, namespace: namespace,
                                fixture: fixture)
        let rejected = over.appendingPathComponent(paths.directory.lastPathComponent)
        #expect(throws: StatusIngressError.socketPathTooLong) {
            _ = try HostServicePaths(namespace: namespace, base: over)
        }
        #expect(!FileManager.default.fileExists(atPath: rejected.path))
    }

    @Test func longMultibyteCanonicalSocketBindsAndConnects() throws {
        let fixture = try HostServicePathsFixture()
        let namespace = fixture.namespace
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        let base = try longBase(socketBytes: capacity - 12, namespace: namespace,
                                fixture: fixture, multibyte: true)
        let paths = try HostServicePaths(namespace: namespace, base: base)
        #expect(paths.socket.path.utf8.count == capacity - 12)
        #expect(paths.socket.path.unicodeScalars.contains { $0.value > 127 })

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw HostServicePathsTestError.fixture }
        var address = try hostSocketAddress(paths.socket)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(chmod(paths.socket.path, 0o600) == 0)
        #expect(listen(descriptor, 4) == 0)
        let connection = try HostSocketConnection.connect(paths: paths)
        connection.close()
        Darwin.close(descriptor)
    }

    /// Build a base whose final socket path is exactly `socketBytes` UTF-8
    /// bytes. Each fixture root is disposable and all created directories are
    /// private 0700.
    private func longBase(socketBytes: Int, namespace: String,
                          fixture: HostServicePathsFixture,
                          multibyte: Bool = false) throws -> URL {
        let probeBase = fixture.root.appendingPathComponent(
            "Probe-" + UUID().uuidString.prefix(8), isDirectory: true)
        try FileManager.default.createDirectory(
            at: probeBase, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let probe = try HostServicePaths(namespace: namespace, base: probeBase)
        let directoryBytes = probe.directory.lastPathComponent.utf8.count
        let parent = fixture.root.appendingPathComponent(
            "Long-" + UUID().uuidString.prefix(8), isDirectory: true)
        try FileManager.default.createDirectory(
            at: parent, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        // socket path = base + "/" + directoryName + "/c"
        let baseBytes = socketBytes - 1 - directoryBytes - 2
        let needed = baseBytes - parent.path.utf8.count - 1
        guard needed > 0, needed <= 255 else { throw HostServicePathsTestError.fixture }
        let component: String
        if multibyte {
            let scalar = "雪"
            let scalarBytes = scalar.utf8.count
            component = String(repeating: scalar, count: needed / scalarBytes)
                + String(repeating: "a", count: needed % scalarBytes)
        } else {
            component = String(repeating: "a", count: needed)
        }
        let base = parent.appendingPathComponent(component, isDirectory: true)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return base
    }
}
#endif
