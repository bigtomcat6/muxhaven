#if os(macOS)
import Foundation
import Darwin
import Security
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Focused lifecycle checkpoint: policy, exact owner binding, disabled-by-default status and
/// the shutdown fence. No listener, Keychain item or network connection is created here.
@Suite(.serialized)
struct LANSharingServiceTests {
    /// A synthetic in-memory TLS identity. `kSecAttrIsPermanent: false` keeps the key out
    /// of any Keychain, so the fixture never depends on a user account or trust store.
    static func syntheticIdentity() throws -> DeviceTLSIdentity {
        let key = try #require(SecKeyCreateRandomKey([
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: false,
        ] as CFDictionary, nil))
        let der = try DeviceCertificate.issue(privateKey: key, now: Date())
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        let identity = try #require(SecIdentityCreate(nil, certificate, key))
        return try DeviceTLSIdentity(deviceID: DeviceCertificate.deviceID(certificateDER: der),
                                     certificateDER: der, identity: identity)
    }

    struct Fixture {
        let root: URL
        let remote: URL
        let ownership: HostServiceOwnership
        let host: PersistentTerminalHost
        let service: LANSharingService
        let directory: HostDirectoryStore
        let build: HostBuildKey
        let policy: ManagedHostPolicy
        let authorization: LANSharingAuthorization

        init(authorize: Bool = false,
             identityProvider: @escaping @Sendable (String) throws -> DeviceTLSIdentity
                = { _ in throw DeviceIdentityError.signedProductionACLUnverified },
             validateBinding: @escaping @Sendable (LANSharingPolicy) throws -> Void
                = LANSharingService.productionValidateBinding,
             listenerFactory: LANInboundListenerFactory? = nil) throws {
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
            let reference = HostReference(hostID: store.hostID, generation: generation)
            policy = ManagedHostPolicy(directory: directory, build: build, reference: reference)
            authorization = LANSharingAuthorization(owner: reference,
                                                    namespace: ownership.paths.namespace,
                                                    build: build)
            host = try PersistentTerminalHost(local: LocalTerminalHost(configuration: .init(), generation: generation), store: store,
                                              generation: generation, policy: policy)
            service = LANSharingService(host: host, ownership: ownership, directory: remote,
                                        authorization: authorize ? authorization : nil,
                                        identityProvider: identityProvider,
                                        validateBinding: validateBinding,
                                        listenerFactory: listenerFactory)
        }

        /// Live-binding proof for this fixture's exact loopback selection. Tests
        /// that do not model interface churn use the production proof.
        static func loopbackBinding(_ policy: LANSharingPolicy) throws {
            guard policy.interface == "lo0" && policy.address == "127.0.0.1" else {
                throw LANTLSError.invalidBinding
            }
        }

        func publish() async throws {
            try await directory.register(HostRuntimeRecord(key: build, hostID: host.hostID,
                namespace: ownership.paths.namespace,
                bundleRelativePath: "Runtimes/\(build.rawValue)/MuxHavenHostRuntime.app", phase: .ready))
            try await policy.publishExecutingGeneration()
        }

        /// Activates this build so managed creates are admitted. Retirement instead
        /// requires the build to be non-active, so tests choose one path or the other.
        func activate() async throws {
            let revision = try await directory.snapshot().revision
            try await directory.activate(build, order: nil,
                                         expectedRevision: revision, explicit: true)
        }

        /// Writes an enabled policy selecting loopback. The service only opens the
        /// namespace inbound store when this file enables the exact generation's
        /// opt-in, so tests exercising the open path must seed it first.
        func enablePolicy(interface: String = "lo0", address: String = "127.0.0.1") throws {
            let store = try LANSharingPolicyStore(directory: remote,
                                                  namespace: ownership.paths.namespace)
            var value = try store.read()
            value.enabled = true
            value.interface = interface
            value.address = address
            try store.write(value)
        }

        /// Whether the namespace inbound store (and therefore a tenure) exists at all.
        var hasNamespaceStore: Bool {
            ["remote-access.enrolled", "remote-access.sqlite", "remote-access.lifecycle"]
                .contains { FileManager.default.fileExists(atPath: remote.appendingPathComponent($0).path) }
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

    /// An off/unauthorized Host must not create the namespace inbound store or claim
    /// a tenure. The enabled policy file alone is not an authenticated local opt-in.
    @Test func unauthorizedStartNeverCreatesNamespaceStore() async throws {
        let f = try Fixture()
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        #expect(status.problem != nil)
        #expect(!f.hasNamespaceStore)
        #expect(await f.service.trustForTesting() == nil)
        #expect(await f.service.gateway == nil)
        await f.finish()
    }

    /// Authorization for the exact owner is still not enablement: without the durable
    /// policy opt-in the service stays off and touches no namespace resource.
    @Test func authorizedStartWithoutEnabledPolicyStaysOff() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(authorize: true, identityProvider: { _ in identity })
        try await f.publish()
        await f.service.start()
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .disabled)
        #expect(!f.hasNamespaceStore)
        #expect(await f.service.trustForTesting() == nil)
        await f.finish()
    }

    @Test func exactOwnerBindingRejectsAnotherHost() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(authorize: true, identityProvider: { _ in identity })
        try await f.publish()
        try f.enablePolicy()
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
        #expect(await f.service.trustForTesting() == nil)
        await f.finish()
    }

    @Test func legacyLockDoesNotAuthorizeAManagedGeneration() async throws {
        let f = try Fixture()
        try await f.publish()
        let legacy = try HostServiceOwnership(paths: HostServicePaths(
            namespace: f.ownership.paths.namespace, base: f.root))
        let service = LANSharingService(host: f.host, ownership: legacy, directory: f.remote) { _ in
            Issue.record("legacy endpoint reached identity lookup")
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        await service.start()
        #expect(await service.status().availability == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: f.remote.path))
        await service.stop()
        await f.finish()
    }

    @Test func managedStopLeavesTenureDirtyWithoutPublicationProof() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(authorize: true, identityProvider: { _ in identity })
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        let trust = try #require(await f.service.trustForTesting())
        #expect(!(await f.service.status().enabled))

        // A concurrent store cannot silently reuse an active tenure as authority.
        let concurrent = try? RemoteAccessStore(directory: f.remote,
                                                expectedHostID: f.host.hostID)
        #expect(concurrent?.requiresRecovery == true)

        // A matching directory sample and the original lock still don't prove
        // exclusion of publication through the checkpoint commit.
        await f.service.stop()
        #expect(trust.isAccessDisabled)
        let reopened = try RemoteAccessStore(directory: f.remote, expectedHostID: f.host.hostID)
        #expect(reopened.requiresRecovery)
        try reopened.recoverAfterUncleanShutdown(hostID: f.host.hostID)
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
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(authorize: true, identityProvider: { _ in identity })
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        let publisher = try HostDirectoryStore(directory: f.root.appendingPathComponent("directory"))
        try await publisher.publishExecutingGeneration(
            HostReference(hostID: f.host.hostID, generation: UUID()), build: f.build)
        try f.ownership.validateOriginalIdentity()
        await f.service.stop()
        let reopened = try RemoteAccessStore(directory: f.remote, expectedHostID: f.host.hostID)
        #expect(reopened.requiresRecovery)
        await f.finish()
    }

    @Test func developerIDFailureLeavesLocalHostOperational() async throws {
        let f = try Fixture(authorize: true)
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        let status = await f.service.status()
        #expect(!status.enabled && status.boundEndpoint == nil)
        #expect(status.availability == .unavailable)
        #expect(status.problem == String(describing: DeviceIdentityError.signedProductionACLUnverified))
        // The refusal happens before the inbound store opens, so no tenure is claimed.
        #expect(!f.hasNamespaceStore)
        #expect(await f.service.trustForTesting() == nil)
        #expect(await f.host.sessions().isEmpty)
        #expect(await f.host.runtimeInfo() != nil)
        await f.finish()
    }

    /// The fence must refuse LAN work synchronously, before awaited teardown.
    /// Admission is already closed when the fence returns; only the teardown suspends.
    @Test func fenceClosesInboundAdmissionBeforeTeardown() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(authorize: true, identityProvider: { _ in identity })
        try await f.publish()
        try f.enablePolicy()
        await f.service.start()
        let trust = try #require(await f.service.trustForTesting())
        let device = try DeviceID(spkiSHA256: Data(repeating: 31, count: 32))
        try trust.commitPairing(attemptID: UUID(), peer: device, label: "Synthetic viewer")
        #expect(try trust.isTrustedInbound(device))
        #expect(!trust.isAccessDisabled)

        f.service.fenceInboundAdmission()
        // No await between the fence and these reads: the synchronous contract is the point.
        #expect(trust.isAccessDisabled)
        #expect(try !trust.isTrustedInbound(device))
        #expect(!trust.isShutDown)

        await f.service.stop()
        #expect(trust.isAccessDisabled)
        await f.finish()
    }

    /// Idle-stop ordering: the host fence is committed before the awaited local stop, so
    /// a LAN peer can never observe or start work against a Host already tearing down.
    @Test func idleStopFencesLANBeforeAwaitingLocalTeardown() async throws {
        let f = try Fixture()
        try await f.publish()
        let fenced = Mutex<(closed: Bool, localStillLive: Bool)>((false, false))
        await f.host.setLANFenceBarrierForTesting { [host = f.host] in
            let closed = await host.lanSharingClosedForTesting
            let live = !(await host.stopped)
            fenced.withLock { $0 = (closed, live) }
        }
        try await f.host.stopIfIdle()
        #expect(fenced.withLock { $0.closed })
        #expect(fenced.withLock { $0.localStillLive })
        // Committed stop: a later LAN start is refused and creates no namespace store.
        await f.host.startLANSharing(ownership: f.ownership, directory: f.remote)
        #expect(!f.hasNamespaceStore)
        await f.finish()
    }

    /// A refused idle stop is not a committed stop: the live tenure and the LAN fence
    /// state must be exactly what they were before the attempt.
    @Test func refusedIdleStopLeavesLANAuthorityUntouched() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(authorize: true, identityProvider: { _ in identity })
        try await f.publish()
        try await f.activate()
        try f.enablePolicy()
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               authorization: f.authorization,
                                               identityProvider: { _ in identity })
        let service = try #require(await f.host.lanSharingForTesting)
        let trust = try #require(await service.trustForTesting())
        let device = try DeviceID(spkiSHA256: Data(repeating: 47, count: 32))
        try trust.commitPairing(attemptID: UUID(), peer: device, label: "Synthetic viewer")
        #expect(try trust.isTrustedInbound(device))

        let live = try await f.host.create(TerminalLaunchSpec(
            executable: "/bin/sleep", arguments: ["20"], workingDirectory: "/tmp",
            title: "live", harness: .shell))
        await #expect(throws: (any Error).self) { try await f.host.stopIfIdle() }
        #expect(!(await f.host.lanSharingClosedForTesting))
        #expect(!trust.isAccessDisabled)
        #expect(try trust.isTrustedInbound(device))
        try await f.host.terminateForQuit([live.id])
        for _ in 0..<120 {
            if await f.host.sessions().first?.process.isLive == false { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        await f.finish()
    }

    /// Retirement is committed by the durable receipt. Its LAN fence must land
    /// before the awaited local teardown so no peer can stop, end or recreate a
    /// terminal that this generation is retiring.
    @Test func retirementFencesLANBeforeAwaitingLocalTeardown() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(authorize: true, identityProvider: { _ in identity })
        try await f.publish()
        try f.enablePolicy()
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               authorization: f.authorization,
                                               identityProvider: { _ in identity })
        let service = try #require(await f.host.lanSharingForTesting)
        let trust = try #require(await service.trustForTesting())
        let device = try DeviceID(spkiSHA256: Data(repeating: 51, count: 32))
        try trust.commitPairing(attemptID: UUID(), peer: device, label: "Synthetic viewer")

        let fenced = Mutex<(closed: Bool, admissionClosed: Bool)>((false, false))
        let expected = f.authorization.owner
        let directory = f.directory
        await f.host.setManagedRetirementPostReceiptBarrierForTesting { () async throws in
            #expect(try await directory.retirement(expected) != nil)
            let closed = await f.host.lanSharingClosedForTesting
            let admissionClosed = trust.isAccessDisabled
            #expect(try !trust.isTrustedInbound(device))
            fenced.withLock { $0 = (closed, admissionClosed) }
        }
        let receipt = try await f.host.prepareRetirement(
            expected: HostReference(hostID: f.host.hostID, generation: f.host.generation))
        #expect(receipt.host.hostID == f.host.hostID)
        #expect(fenced.withLock { $0.closed })
        #expect(fenced.withLock { $0.admissionClosed })
        #expect(trust.isAccessDisabled)
        await f.finish()
    }

    /// The identity boundary now runs under the durable stop/retirement gate, so a
    /// retirement commit cannot complete while that synchronous write is in flight.
    /// The test proves the wait is real (retirement stays suspended at its post-receipt
    /// barrier) and that no tenure is claimed either way; it never waits for the
    /// receipt while still holding the identity barrier.
    @Test func retirementCannotCommitAcrossASuspendedIdentityWrite() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(validateBinding: Fixture.loopbackBinding)
        try await f.publish()
        try f.enablePolicy()
        let (receiptEntered, receiptReached) = AsyncStream<Void>.makeStream()
        let (releaseReceipt, finishRetirement) = AsyncStream<Void>.makeStream()
        await f.host.setManagedRetirementPostReceiptBarrierForTesting {
            receiptReached.yield(())
            var finish = releaseReceipt.makeAsyncIterator()
            _ = await finish.next()
        }
        let retirement = Task {
            try await f.host.prepareRetirement(expected: f.authorization.owner)
        }
        var receiptArrival = receiptEntered.makeAsyncIterator()
        #expect(await receiptArrival.next() != nil)
        // The durable receipt is committed here; a later authorization must not
        // start identity work or open a store for this retiring generation.
        let identityLoads = Mutex(0)
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               authorization: f.authorization,
                                               identityProvider: { _ in
            identityLoads.withLock { $0 += 1 }
            return identity
        })
        await #expect(throws: (any Error).self) {
            _ = try await f.host.authorizeLANSharing(
                LANSharingSelection(interface: "lo0", address: "127.0.0.1"))
        }
        #expect(identityLoads.withLock { $0 } == 0)
        #expect(!f.hasNamespaceStore)
        #expect(await f.host.lanSharingForTesting?.trustForTesting() == nil)
        finishRetirement.finish()
        _ = try await retirement.value
        #expect(!f.hasNamespaceStore)
        await f.finish()
    }

    @Test func refusedRetirementReceiptLeavesLANOpen() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture()
        try await f.publish()
        try f.enablePolicy()
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               authorization: f.authorization,
                                               identityProvider: { _ in identity })
        let service = try #require(await f.host.lanSharingForTesting)
        let trust = try #require(await service.trustForTesting())
        let device = try DeviceID(spkiSHA256: Data(repeating: 52, count: 32))
        try trust.commitPairing(attemptID: UUID(), peer: device, label: "Synthetic viewer")

        let build = try HostBuildKey(rawValue: String(repeating: "b", count: 64))
        let other = HostRuntimeRecord(key: build, hostID: UUID(), namespace: f.authorization.namespace,
            bundleRelativePath: "Runtimes/\(build.rawValue)/MuxHavenHostRuntime.app", phase: .ready)
        try await f.directory.register(other)
        let publication = HostReference(hostID: other.hostID, generation: UUID())
        await f.host.setManagedRetirementReceiptBarrierForTesting { [directory = f.directory] in
            // Advance the revision after admission, forcing receipt persistence to refuse.
            do { try await directory.publishExecutingGeneration(publication, build: build) }
            catch { Issue.record("Could not advance the directory revision: \(error)") }
        }

        await #expect(throws: (any Error).self) {
            try await f.host.prepareRetirement(expected: f.authorization.owner)
        }
        #expect(try await f.directory.retirement(f.authorization.owner) == nil)
        #expect(!(await f.host.lanSharingClosedForTesting))
        #expect(try trust.isTrustedInbound(device))
        await f.finish()
    }

    // MARK: - Explicit authorization attempts

    /// One reserved attempt owns the authorization. A second overlapping request
    /// must be refused instead of observing the first attempt's store and
    /// reporting it as its own success.
    @Test func overlappingAuthorizationReportsNoForeignSuccess() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(validateBinding: Fixture.loopbackBinding)
        try await f.publish()
        try f.enablePolicy()
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               identityProvider: { _ in identity })
        let service = try #require(await f.host.lanSharingForTesting)
        let (barrierStream, barrier) = AsyncStream<Void>.makeStream()
        let (releaseStream, release) = AsyncStream<Void>.makeStream()
        let arrivals = Mutex(0)
        await service.setAuthorizationBarrierForTesting {
            // Hold only the first request; an overlapping request must be
            // refused by its own reservation, not join this suspension.
            let arrival = arrivals.withLock { value -> Int in value += 1; return value }
            guard arrival == 1 else { return }
            barrier.yield(())
            var iterator = releaseStream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let selection = LANSharingSelection(interface: "lo0", address: "127.0.0.1")
        let first = Task {
            try await service.authorize(selection, owner: f.authorization.owner)
        }
        var arrival = barrierStream.makeAsyncIterator()
        _ = await arrival.next()

        await #expect(throws: DeviceAdministrationError.busy) {
            _ = try await service.authorize(selection, owner: f.authorization.owner)
        }
        #expect(!f.hasNamespaceStore)
        #expect(await service.trustForTesting() == nil)

        release.yield(())
        let status = try await first.value
        #expect(status.availability == .unavailable)
        #expect(status.problem == "LAN listener start is disabled in this build")
        #expect(f.hasNamespaceStore)
        #expect(await service.trustForTesting() != nil)
        await f.finish()
    }

    /// A committed stop while the attempt is suspended must refuse without
    /// publishing authorization, loading/renewing identity or opening tenure.
    @Test func stopWhileAuthorizationSuspendsLoadsNoIdentityOrStore() async throws {
        let f = try Fixture(validateBinding: Fixture.loopbackBinding)
        try await f.publish()
        try f.enablePolicy()
        let identityLoads = Mutex(0)
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               identityProvider: { _ in
            identityLoads.withLock { $0 += 1 }
            throw DeviceIdentityError.signedProductionACLUnverified
        })
        let service = try #require(await f.host.lanSharingForTesting)
        let (barrierStream, barrier) = AsyncStream<Void>.makeStream()
        let (releaseStream, release) = AsyncStream<Void>.makeStream()
        await service.setAuthorizationBarrierForTesting {
            barrier.yield(())
            var iterator = releaseStream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let selection = LANSharingSelection(interface: "lo0", address: "127.0.0.1")
        let attempt = Task {
            try await service.authorize(selection, owner: f.authorization.owner)
        }
        var arrival = barrierStream.makeAsyncIterator()
        _ = await arrival.next()

        await service.stop()
        release.yield(())

        await #expect(throws: DeviceAdministrationError.unavailable) {
            _ = try await attempt.value
        }
        #expect(f.hasNamespaceStore == false)
        #expect(await service.trustForTesting() == nil)
        #expect(await service.gateway == nil)
        #expect(identityLoads.withLock { $0 } == 0)
        let status = await service.status()
        // A committed stop is an availability refusal, not a silent disabled state.
        #expect(status.availability == .unavailable)
        #expect(status.deviceID == nil)
        await f.finish()
    }

    /// A failed attempt publishes no authorization, so the same exact selection
    /// remains retryable and the retry owns the resulting store.
    @Test func failedAuthorizationLeavesRetryPossible() async throws {
        let identity = try Self.syntheticIdentity()
        let attempts = Mutex(0)
        let f = try Fixture(validateBinding: Fixture.loopbackBinding)
        try await f.publish()
        try f.enablePolicy()
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote) { _ in
            let attempt = attempts.withLock { value -> Int in value += 1; return value }
            guard attempt > 1 else { throw DeviceIdentityError.signedProductionACLUnverified }
            return identity
        }
        let service = try #require(await f.host.lanSharingForTesting)
        let selection = LANSharingSelection(interface: "lo0", address: "127.0.0.1")

        await #expect(throws: DeviceAdministrationError.unavailable) {
            _ = try await service.authorize(selection, owner: f.authorization.owner)
        }
        #expect(!f.hasNamespaceStore)
        #expect(await service.trustForTesting() == nil)
        #expect(await service.status().availability == .unavailable)
        #expect(await service.status().deviceID == nil)

        let status = try await service.authorize(selection, owner: f.authorization.owner)
        #expect(status.availability == .unavailable)
        #expect(status.problem == "LAN listener start is disabled in this build")
        #expect(status.deviceID == identity.deviceID)
        #expect(f.hasNamespaceStore)
        #expect(await service.trustForTesting() != nil)
        await f.finish()
    }

    @Test func originalOwnerInvalidatedDuringIdentityReadDoesNotClaimTenure() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(validateBinding: Fixture.loopbackBinding)
        try await f.publish()
        try f.enablePolicy()
        let lock = f.ownership.paths.directory.appendingPathComponent("l")
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               identityProvider: { _ in
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: lock.path)
            return identity
        }, validateBinding: Fixture.loopbackBinding)
        let service = try #require(await f.host.lanSharingForTesting)
        await #expect(throws: DeviceAdministrationError.unavailable) {
            _ = try await service.authorize(.init(interface: "lo0", address: "127.0.0.1"),
                                            owner: f.authorization.owner)
        }
        #expect(!f.hasNamespaceStore)
        #expect(await service.gateway == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lock.path)
        await f.finish()
    }

    @Test func addressUnavailableUnderEnrollmentLockLeavesCheckpointAndAllowsRetry() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture()
        try await f.publish()
        try f.enablePolicy()
        let enrolled = try RemoteAccessStore(directory: f.remote, expectedHostID: f.host.hostID)
        try enrolled.cleanShutdown(hostID: f.host.hostID)
        let checkpoint = f.remote.appendingPathComponent("remote-access.lifecycle")
        let before = try Data(contentsOf: checkpoint)
        let marker = f.remote.appendingPathComponent("remote-access.enrolled")
        let availableThroughout = Mutex(false)
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               identityProvider: { _ in identity }, validateBinding: { policy in
            try Fixture.loopbackBinding(policy)
            guard !availableThroughout.withLock({ $0 }) else { return }
            // Synthetic interface loss at the locked enrollment boundary, not during preflight.
            let probe = open(marker.path, O_RDONLY | O_CLOEXEC)
            guard probe >= 0 else { throw LANTLSError.interfaceUnavailable }
            defer { close(probe) }
            guard flock(probe, LOCK_SH | LOCK_NB) == 0 else { throw LANTLSError.interfaceUnavailable }
        })
        let service = try #require(await f.host.lanSharingForTesting)
        let selection = LANSharingSelection(interface: "lo0", address: "127.0.0.1")
        await #expect(throws: DeviceAdministrationError.unavailable) {
            _ = try await service.authorize(selection, owner: f.authorization.owner)
        }
        #expect(try Data(contentsOf: checkpoint) == before)
        #expect(await service.gateway == nil)

        availableThroughout.withLock { $0 = true }
        let result = try? await service.authorize(selection, owner: f.authorization.owner)
        #expect(result?.deviceID == identity.deviceID)
        #expect(await service.gateway != nil)
        #expect(try Data(contentsOf: checkpoint) != before)
        await f.finish()
    }

    /// The interface disappears while identity work is suspended. The preflight
    /// proof no longer holds, so admission must not open the namespace store.
    @Test func changedLiveBindingAfterPreflightWritesNoStore() async throws {
        let identity = try Self.syntheticIdentity()
        let available = Mutex(true)
        let liveBinding: @Sendable (LANSharingPolicy) throws -> Void = { _ in
            guard available.withLock({ $0 }) else { throw LANTLSError.interfaceUnavailable }
        }
        let f = try Fixture(validateBinding: liveBinding)
        try await f.publish()
        try f.enablePolicy()
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               identityProvider: { _ in
            // The exact live address vanished between preflight and identity reopen.
            available.withLock { $0 = false }
            return identity
        }, validateBinding: liveBinding)
        let service = try #require(await f.host.lanSharingForTesting)

        await #expect(throws: DeviceAdministrationError.unavailable) {
            _ = try await service.authorize(
                LANSharingSelection(interface: "lo0", address: "127.0.0.1"),
                owner: f.authorization.owner)
        }
        #expect(!f.hasNamespaceStore)
        #expect(await service.trustForTesting() == nil)
        #expect(await service.gateway == nil)
        await f.finish()
    }

    /// The durable opt-in is disabled while identity work is suspended. Store
    /// admission must re-read policy and refuse instead of trusting preflight.
    @Test func changedEnabledPolicyAfterPreflightWritesNoStore() async throws {
        let identity = try Self.syntheticIdentity()
        let f = try Fixture(validateBinding: Fixture.loopbackBinding)
        try await f.publish()
        try f.enablePolicy()
        await f.host.startLANSharingForTesting(ownership: f.ownership, directory: f.remote,
                                               identityProvider: { [remote = f.remote, namespace = f.ownership.paths.namespace] _ in
            let store = try LANSharingPolicyStore(directory: remote, namespace: namespace)
            var value = try store.read()
            value.enabled = false
            try store.write(value)
            return identity
        }, validateBinding: Fixture.loopbackBinding)
        let service = try #require(await f.host.lanSharingForTesting)

        await #expect(throws: DeviceAdministrationError.invalidSelection) {
            _ = try await service.authorize(
                LANSharingSelection(interface: "lo0", address: "127.0.0.1"),
                owner: f.authorization.owner)
        }
        #expect(!f.hasNamespaceStore)
        #expect(await service.trustForTesting() == nil)
        #expect(await service.gateway == nil)
        await f.finish()
    }

    /// A refused stop leaves store admission usable; a committed stop does not.
    @Test func storeAdmissionSharesTheDurableStopGate() async throws {
        let access = HostAccessCoordinator(owner: HostReference(hostID: UUID(), generation: UUID()))
        let gate = LANSharingStopGate(access: access)
        let mutations = Mutex(0)

        // A refused stop leaves both gates exactly as they were.
        gate.closeWhen { false }
        #expect(!gate.isClosed)
        #expect(!gate.isClosing)
        let allowed = gate.admitOwnedStore({}) {
            mutations.withLock { $0 += 1 }
            return (value: true, store: nil)
        }
        #expect(allowed == true)

        // A committed stop is irreversible: store admission is refused, not run
        // under stale ownership.
        gate.closeWhen { true }
        #expect(gate.isClosed)
        let refused = gate.admitOwnedStore({}) {
            mutations.withLock { $0 += 1 }
            return (value: true, store: nil)
        }
        #expect(refused == nil)
        #expect(mutations.withLock { $0 } == 1)
    }

    /// An invalid original lock refuses store admission before its operation runs.
    @Test func storeAdmissionRequiresFreshOwnershipProof() throws {
        let access = HostAccessCoordinator(owner: HostReference(hostID: UUID(), generation: UUID()))
        let gate = LANSharingStopGate(access: access)
        let mutations = Mutex(0)
        struct StaleOwnership: Error {}
        #expect(throws: StaleOwnership.self) {
            _ = try gate.admitOwnedStore({ throw StaleOwnership() }) {
                mutations.withLock { $0 += 1 }
                return (value: true, store: nil)
            }
        }
        #expect(mutations.withLock { $0 } == 0)
    }
}
#endif
