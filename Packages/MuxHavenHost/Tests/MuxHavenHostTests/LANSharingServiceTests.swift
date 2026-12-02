#if os(macOS)
import Foundation
import Darwin
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Focused lifecycle checkpoint: policy, exact owner binding, disabled-by-default status and
/// the clean-shutdown fence. No listener, Keychain, network or PTY is created here.
@Suite(.serialized)
struct LANSharingServiceTests {
    struct Fixture {
        let root: URL
        let remote: URL
        let ownership: HostServiceOwnership
        let host: PersistentTerminalHost
        let service: LANSharingService
        let directory: HostDirectoryStore
        let build: HostBuildKey
        let policy: ManagedHostPolicy

        init(identityProvider: @escaping @Sendable (String, RemoteAccessStore) throws -> DeviceTLSIdentity
            = { _, _ in throw DeviceIdentityError.signedProductionACLUnverified }) throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("mh-lan-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            let namespace = HostDeploymentNamespace.development
            build = try HostBuildKey(rawValue: String(repeating: "a", count: 64))
            ownership = try HostServiceOwnership(
                paths: try HostServicePaths.managed(namespace: namespace, build: build, base: root))
            remote = root.appendingPathComponent("RemoteAccess", isDirectory: true)
            directory = try HostDirectoryStore(directory: root.appendingPathComponent("directory"))
            let store = try SessionStore(directory: root.appendingPathComponent("sessions"),
                                         managed: true, namespace: namespace,
                                         layout: directory.managedSessionLayout)
            let generation = UUID()
            policy = ManagedHostPolicy(directory: directory, build: build,
                                      reference: HostReference(hostID: store.hostID, generation: generation))
            host = try PersistentTerminalHost(local: LocalTerminalHost(configuration: .init(), generation: generation), store: store,
                                              generation: generation, policy: policy)
            service = LANSharingService(host: host, ownership: ownership, directory: remote,
                                        identityProvider: identityProvider)
        }

        func publish() async throws {
            try await directory.register(HostRuntimeRecord(key: build, hostID: host.hostID,
                namespace: ownership.paths.namespace,
                bundleRelativePath: "Runtimes/\(build.rawValue)/MuxHavenHostRuntime.app", phase: .ready))
            try await policy.publishExecutingGeneration()
        }

        func finish() async {
            await service.stop()
            await host.shutdown()
            try? FileManager.default.removeItem(at: ownership.paths.directory)
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func startsWithSharingOffWithoutRewritingExistingPolicy() async throws {
        let f = try Fixture()
        try await f.publish()
        let store = try LANSharingPolicyStore(directory: f.remote,
                                              namespace: f.ownership.paths.namespace)
        var policy = try store.read()
        policy.enabled = true
        policy.interface = "lo0"
        policy.address = "127.0.0.1"
        try store.write(policy)

        await f.service.start()
        let status = await f.service.status()
        #expect(!status.enabled)
        #expect(status.boundEndpoint == nil)
        #expect(status.deviceID == nil)
        #expect(status.interface == "lo0" && status.address == "127.0.0.1")
        #expect(status.availability == .unavailable)

        let reopened = try store.read()
        #expect(reopened.enabled)
        #expect(reopened.interface == "lo0" && reopened.address == "127.0.0.1")
        await f.finish()
    }

    @Test func exactOwnerBindingRejectsAnotherHost() async throws {
        let f = try Fixture()
        try await f.publish()
        let foreignID = UUID()
        let foreign = try RemoteAccessStore(directory: f.remote, expectedHostID: foreignID)
        try foreign.cleanShutdown(hostID: foreignID)
        // Release the closed handle before the service reopens the same durable directory.
        withExtendedLifetime(foreign) {}

        await f.service.start()
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        #expect(status.problem == String(describing: RemoteAccessStoreError.hostChanged))
        await f.finish()
    }

    @Test func legacyLockDoesNotAuthorizeAManagedGeneration() async throws {
        let f = try Fixture()
        try await f.publish()
        let legacy = try HostServiceOwnership(paths: HostServicePaths(
            namespace: f.ownership.paths.namespace, base: f.root))
        let service = LANSharingService(host: f.host, ownership: legacy, directory: f.remote) { _, _ in
            Issue.record("legacy endpoint reached identity lookup")
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        await service.start()
        #expect(await service.status().availability == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: f.remote.path))
        await service.stop()
        await f.finish()
    }

    @Test func cleanShutdownFencesTheNextTenure() async throws {
        let f = try Fixture()
        try await f.publish()
        await f.service.start()
        #expect(!(await f.service.status().enabled))

        // A concurrent store cannot silently reuse an active tenure as authority.
        let concurrent = try? RemoteAccessStore(directory: f.remote,
                                                expectedHostID: f.host.hostID)
        #expect(concurrent?.requiresRecovery == true)

        // Stopping the only owner writes the one-use clean checkpoint.
        await f.service.stop()
        let reopened = try RemoteAccessStore(directory: f.remote, expectedHostID: f.host.hostID)
        #expect(!reopened.requiresRecovery)
        try reopened.cleanShutdown(hostID: f.host.hostID)
        await f.host.shutdown()
        await f.finish()
    }

    @Test func policyStoreRejectsWildcardDNSAndUnspecifiedAddresses() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-lan-policy-" + String(UUID().uuidString.prefix(8)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LANSharingPolicyStore(directory: root.appendingPathComponent("RemoteAccess"),
                                              namespace: "lan.policy.test")
        for address in ["0.0.0.0", "::", "example.com", "224.0.0.1"] {
            var policy = try store.read()
            policy.interface = "lo0"
            policy.address = address
            #expect(throws: (any Error).self) { try store.write(policy) }
            // A refused policy is never persisted, so the next case starts from default.
            #expect(try store.read().address == nil)
        }
    }

    @Test func unpublishedOwnerCannotOpenTrustOrIdentity() async throws {
        let f = try Fixture()
        await f.service.start()
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.deviceID == nil)
        #expect(status.availability == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: f.remote.path))
        await f.finish()
    }

    @Test func supersededGenerationCannotWriteCleanShutdown() async throws {
        let f = try Fixture()
        try await f.publish()
        await f.service.start()
        try await f.directory.publishExecutingGeneration(
            HostReference(hostID: f.host.hostID, generation: UUID()), build: f.build)
        await f.service.stop()
        let reopened = try RemoteAccessStore(directory: f.remote, expectedHostID: f.host.hostID)
        #expect(reopened.requiresRecovery)
        await f.finish()
    }

    @Test func developerIDFailureLeavesLocalHostOperational() async throws {
        let f = try Fixture()
        try await f.publish()
        await f.service.start()
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        #expect(status.problem == String(describing: DeviceIdentityError.signedProductionACLUnverified))
        #expect(await f.host.sessions().isEmpty)
        #expect(await f.host.runtimeInfo() != nil)
        await f.finish()
    }
}
#endif
