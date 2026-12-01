#if os(macOS)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost
@testable import MuxHavenMac

@Suite(.serialized, .timeLimit(.minutes(2)))
struct HostMaintenanceFixtureLifecycleTests {
    private func privateRoot(_ label: String) throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-\(label)-" + String(UUID().uuidString.prefix(12)),
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                              ofItemAtPath: root.path)
        return root
    }

    @Test(arguments: MaintenanceFixtureFailure.allCases)
    func partialConstructionFailureJoinsOwnersBeforePathDeletion(
        _ failure: MaintenanceFixtureFailure
    ) async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("mh-fixture-failure-" + UUID().uuidString,
                                    isDirectory: true)
        do {
            _ = try await HostMaintenanceFixture.make(failure: failure, root: root)
            Issue.record("Fixture assembly unexpectedly completed for \(failure)")
        } catch {
            // The injected failure is the expected exit.
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func replacementHostConstructionFailureKeepsLocalInJoinedCleanup() async throws {
        let root = try privateRoot("replacement-failure")
        let construction = MaintenanceConstruction()
        do {
            let store = try SessionStore(directory: root.appendingPathComponent("Catalogue"),
                                         managed: false)
            try store.execute("DROP TABLE records")
            let local = construction.makeLocal(configuration: HostConfiguration(
                runtimeBase: root.appendingPathComponent("Runtime")))
            do {
                _ = try construction.makeHost(
                    local: local, store: store, generation: UUID(), policy: nil,
                    recoveryValidator: { _, _ in })
                Issue.record("Persistent construction unexpectedly succeeded")
            } catch {
                // The tracked Local remains owned by the construction.
            }
            #expect(construction.retainedOwnerCount() == 1)
            let joined = await construction.shutdownJoined()
            #expect(joined)
            #expect(construction.retainedOwnerCount() == 0)
            guard joined else {
                Issue.record("Retained replacement owners at \(root.path) because the join was inconclusive")
                return
            }
            try? FileManager.default.removeItem(at: root)
        } catch {
            let joined = await construction.shutdownJoined()
            if joined {
                try? FileManager.default.removeItem(at: root)
            } else {
                Issue.record("Retained replacement owners at \(root.path) because the join was inconclusive")
            }
            throw error
        }
    }

    @Test func inconclusiveConstructionJoinRetainsActualOwnersAndPath() async throws {
        let root = try privateRoot("construction-retention")
        let construction = MaintenanceConstruction()
        let gate = MaintenancePeerGate()
        do {
            let store = try SessionStore(directory: root.appendingPathComponent("Catalogue"),
                                         managed: false)
            let local = construction.makeLocal(configuration: HostConfiguration(
                runtimeBase: root.appendingPathComponent("Runtime")))
            _ = try construction.makeHost(
                local: local, store: store, generation: UUID(), policy: nil,
                recoveryValidator: { _, _ in })
            construction.setShutdownBarrierForTesting {
                do { try await gate.arriveAndWait() } catch {}
            }
            let join = Task { await construction.shutdownJoined(timeout: .milliseconds(200)) }
            do {
                try await gate.waitUntilEntered()
                #expect(await join.value == false)
                // The uncertain path retains the actual Persistent owner and the
                // fixture path instead of deleting a half-cleaned tree.
                #expect(construction.retainedOwnerCount() == 1)
                #expect(FileManager.default.fileExists(atPath: root.path))
            } catch {
                await gate.release()
                _ = await join.value
                throw error
            }
            await gate.release()
            await construction.waitUntilShutdownCompleted()
            #expect(construction.retainedOwnerCount() == 0)
        } catch {
            await gate.release()
            await construction.waitUntilShutdownCompleted()
            if construction.retainedOwnerCount() == 0 {
                try? FileManager.default.removeItem(at: root)
            } else {
                Issue.record("Retained construction owners at \(root.path) because cleanup was inconclusive")
            }
            throw error
        }
        guard construction.retainedOwnerCount() == 0 else {
            Issue.record("Retained construction owners at \(root.path) because cleanup was inconclusive")
            return
        }
        try? FileManager.default.removeItem(at: root)
    }

    @Test func originalOwnershipProbeDistinguishesHeldMissingAndUnsafe() throws {
        let root = try privateRoot("ownership-probe")
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try HostBuildKey(rawValue: String(repeating: "e", count: 64))
        let heldPaths = try HostServicePaths.managed(
            namespace: "org.muxhaven.probe", build: key, base: root)
        let lockPath = heldPaths.directory.appendingPathComponent("l")

        do {
            let ownership = try HostServiceOwnership(paths: heldPaths)
            withExtendedLifetime(ownership) {
                #expect(MaintenanceOwnershipProbe.observe(heldPaths) == .held)
            }
        }
        #expect(MaintenanceOwnershipProbe.observe(heldPaths) == .free)

        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: lockPath.path)
        #expect(MaintenanceOwnershipProbe.observe(heldPaths) == .unsafeOriginalIdentity)

        let missingPaths = try HostServicePaths.managed(
            namespace: "org.muxhaven.probe.missing", build: key, base: root)
        try FileManager.default.removeItem(atPath: lockPath.path)
        #expect(MaintenanceOwnershipProbe.observe(heldPaths) == .missingOriginalLock)
        #expect(MaintenanceOwnershipProbe.observe(missingPaths) == .missingOriginalLock)
    }
}
#endif
