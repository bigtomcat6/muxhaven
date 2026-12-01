#if os(macOS)
import Foundation
import Darwin
import CSQLite
import Synchronization
import Testing
import MuxHavenCore
@testable import MuxHavenHost

struct RemoteAccessStoreTests {
    @Test func directionalRecordsSurviveRestartAndNeverDowngrade() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 7, count: 32))
        let endpoint = try LANEndpoint(address: "127.0.0.1", port: 4000, scope: nil)
        let invitation = try PairingInvitation(deviceID: peer, pairingEndpoint: endpoint, serviceEndpoint: endpoint, secret: Data(repeating: 9, count: 32))
        let store = try RemoteAccessStore(directory: root)
        _ = try store.savePending(invitation)
        #expect(try !store.isTrustedInbound(peer))
        let host = UUID()
        try store.confirmPeer(peer, hostID: host)
        _ = try store.savePending(invitation)
        #expect(try store.savedDevices().first?.state == .paired)
        #expect(throws: RemoteAccessStoreError.hostChanged) { try store.confirmPeer(peer, hostID: UUID()) }
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        try store.forgetOutbound(peer)
        try store.cleanShutdown(hostID: UUID())
        let reloaded = try RemoteAccessStore(directory: root)
        #expect(try reloaded.savedDevices().isEmpty)
        #expect(try reloaded.isTrustedInbound(peer))
        try reloaded.revokeInbound(peer)
        #expect(try !reloaded.isTrustedInbound(peer))
        #expect(try reloaded.hasPairedRecords())
    }

    @Test func crashBeforeCommitDoesNotCreateTrust() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 8, count: 32))
        var store: RemoteAccessStore? = try RemoteAccessStore(directory: root)
        var database: OpaquePointer?
        #expect(sqlite3_open(root.appendingPathComponent("remote-access.sqlite").path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        #expect(sqlite3_exec(database, "CREATE TRIGGER fail_commit BEFORE INSERT ON inbound BEGIN SELECT RAISE(ABORT, 'test transaction failure'); END", nil, nil, nil) == SQLITE_OK)
        let attempt = UUID()
        #expect(throws: (any Error).self) { try store?.commitPairing(attemptID: attempt, peer: peer, label: "Peer") }
        #expect(try !store!.isTrustedInbound(peer))
        #expect(sqlite3_exec(database, "DROP TRIGGER fail_commit", nil, nil, nil) == SQLITE_OK)
        store = nil
        let recovered = try RemoteAccessStore(directory: root)
        #expect(recovered.requiresRecovery)
        try recovered.recoverAfterUncleanShutdown(hostID: UUID())
        try recovered.commitPairing(attemptID: attempt, peer: peer, label: "Peer")
        #expect(try recovered.isTrustedInbound(peer))
        #expect(throws: RemoteAccessStoreError.consumedAttempt) { try recovered.commitPairing(attemptID: attempt, peer: peer, label: "Peer") }
    }

    @Test func revocationFailureKeepsAdmissionDisabledAndAwaitsCleanup() async throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 12, count: 32))
        let changes = Mutex<[RemoteAccessChange]>([])
        let store = try RemoteAccessStore(directory: root, onChange: { change in changes.withLock { $0.append(change) } })
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        #expect(chmod(root.appendingPathComponent("remote-access.sqlite").path, 0o644) == 0)
        let cleaned = Mutex(false)
        await #expect(throws: (any Error).self) {
            try await store.revokeInboundAndClose(peer) { _ in
                do { #expect(try !store.isCurrentlyTrusted(peer)) } catch { Issue.record(error) }
                cleaned.withLock { $0 = true }
            }
        }
        #expect(store.isAccessDisabled)
        #expect(cleaned.withLock { $0 })
        #expect(changes.withLock { $0.first == .revokedInbound(peer) && $0.contains(.accessDisabled) })
    }

    @Test func deniesHardlinksCorruptionSidecarLinksAndReplacedDatabase() throws {
        for mode in 0..<4 {
            let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let store = try RemoteAccessStore(directory: root)
            let file = root.appendingPathComponent("remote-access.sqlite")
            switch mode {
            case 0:
                #expect(link(file.path, root.appendingPathComponent("alias").path) == 0)
                #expect(throws: (any Error).self) { _ = try RemoteAccessStore(directory: root) }
            case 1:
                try Data("not a database".utf8).write(to: file)
                #expect(throws: (any Error).self) { _ = try RemoteAccessStore(directory: root) }
            case 2:
                try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("remote-access.sqlite-journal"), withDestinationURL: file)
                #expect(throws: (any Error).self) { _ = try store.hasPairedRecords() }
            default:
                try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("old"))
                try Data().write(to: file)
                #expect(chmod(file.path, 0o600) == 0)
                #expect(throws: (any Error).self) { _ = try store.hasPairedRecords() }
            }
        }
    }

    @Test func missingTrustDatabaseDoesNotResetEnrollment() throws {
        for replaceWithEmptyFile in [false, true] {
            let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let store = try RemoteAccessStore(directory: root)
            let peer = try DeviceID(spkiSHA256: Data(repeating: 17, count: 32))
            try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
            let file = root.appendingPathComponent("remote-access.sqlite")
            try FileManager.default.removeItem(at: file)
            if replaceWithEmptyFile {
                try Data().write(to: file)
                #expect(chmod(file.path, 0o600) == 0)
            }
            #expect(throws: (any Error).self) { _ = try RemoteAccessStore(directory: root) }
        }
    }

    @Test func concurrentRevocationKeepsBarrierUntilEveryWriterCompletes() async throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 21, count: 32))
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let store = try RemoteAccessStore(directory: root, onChange: { change in
            guard case .revokedInbound = change else { return }
            let index = calls.withLock { $0 += 1; return $0 }
            if index == 1 {
                // Suspend a real revocation just after its immediate deny barrier. A
                // later revocation can finish first without clearing the earlier one.
                entered.signal(); release.wait()
            }
        })
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        let earlier = Task.detached { try store.revokeInbound(peer) }
        let arrived = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + 3)) }
        }
        defer { release.signal() }
        try #require(arrived == .success)
        try store.revokeInbound(peer)
        #expect(throws: RemoteAccessStoreError.accessDisabled) { try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer") }
        #expect(try !store.isCurrentlyTrusted(peer))
        release.signal()
        try await earlier.value
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Fresh local approval")
        #expect(try store.isCurrentlyTrusted(peer))
    }

    @Test func lastPairingSlotSurvivesReadAndReopen() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try RemoteAccessStore(directory: root)
        try seedTrustCapacity(root, inbound: 4095, consumed: 4095)
        let peer = try capacityPeer(5000)
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Last allowed peer")
        #expect(try store.isTrustedInbound(peer))
        #expect(try store.savedDevices().isEmpty)
        try store.cleanShutdown(hostID: UUID())
        let reloaded = try RemoteAccessStore(directory: root)
        #expect(try reloaded.isTrustedInbound(peer))
        #expect(try reloaded.hasPairedRecords())
        #expect(try trustRowCount(root, table: "inbound") == 4096)
        #expect(try trustRowCount(root, table: "consumed") == 4096)
    }

    @Test func outboundSaturationAllowsExistingUpdatesAndForgetting() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try RemoteAccessStore(directory: root)
        try seedTrustCapacity(root, outbound: 4095, inbound: 4096, consumed: 4096)
        let invitation = try capacityInvitation(5000)
        _ = try store.savePending(invitation)
        #expect(try store.savedDevices().count == 4096)
        let host = UUID()
        try store.confirmPeer(invitation.deviceID, hostID: host)
        try store.setLabel(invitation.deviceID, label: "Updated at capacity")
        let endpoint = try LANEndpoint(address: "127.0.0.1", port: 5001, scope: nil)
        try store.updateEndpoint(invitation.deviceID, endpoint: endpoint)
        #expect(try store.savePending(invitation).state == .paired)
        try store.revokeInbound(capacityPeer(0))
        #expect(try !store.isTrustedInbound(capacityPeer(0)))
        #expect(throws: RemoteAccessStoreError.capacityExceeded) { _ = try store.savePending(capacityInvitation(5001)) }
        #expect(!store.isAccessDisabled)
        #expect(try store.savedDevices().count == 4096)
        try store.forgetOutbound(capacityPeer(0))
        _ = try store.savePending(capacityInvitation(5001))
        try store.cleanShutdown(hostID: UUID())
        let reloaded = try RemoteAccessStore(directory: root)
        #expect(try reloaded.savedDevices().count == 4096)
        let updated = try #require(reloaded.savedDevices().first { $0.id == invitation.deviceID })
        #expect(updated.confirmedHostID == host && updated.label == "Updated at capacity" && updated.endpoint == endpoint)
    }

    @Test(arguments: [false, true]) func overflowDoesNotPartiallyCommitOrDisableTrust(inboundFull: Bool) throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try RemoteAccessStore(directory: root)
        try seedTrustCapacity(root, inbound: inboundFull ? 4096 : 4095, consumed: inboundFull ? 4095 : 4096)
        let attempt = UUID()
        let peer = try capacityPeer(5000)
        #expect(throws: RemoteAccessStoreError.capacityExceeded) { try store.commitPairing(attemptID: attempt, peer: peer, label: "Overflow") }
        #expect(!store.isAccessDisabled)
        #expect(try !store.isTrustedInbound(peer))
        #expect(try trustRowCount(root, table: "inbound") == (inboundFull ? 4096 : 4095))
        #expect(try trustRowCount(root, table: "consumed") == (inboundFull ? 4095 : 4096))
        #expect(try trustRowCount(root, table: "consumed", attempt: attempt) == 0)
        if !inboundFull { try store.revokeInbound(peer) } // The final denial row is permitted.
        #expect(throws: RemoteAccessStoreError.capacityExceeded) { try store.revokeInbound(capacityPeer(5001)) }
        #expect(!store.isAccessDisabled)
        #expect(try trustRowCount(root, table: "inbound") == 4096)
        try store.revokeInbound(capacityPeer(0)) // Existing denial updates remain possible.
        try store.cleanShutdown(hostID: UUID())
        let reloaded = try RemoteAccessStore(directory: root)
        #expect(try !reloaded.isTrustedInbound(capacityPeer(0)))
        #expect(try reloaded.isTrustedInbound(capacityPeer(1)))
    }

    @Test func simultaneousLastOutboundSlotHasOneWinner() async throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try RemoteAccessStore(directory: root)
        let second = try RemoteAccessStore(directory: root)
        try seedTrustCapacity(root, outbound: 4095)
        let invitationA = try capacityInvitation(5000)
        let invitationB = try capacityInvitation(5001)
        let a = Task.detached { Result { try first.savePending(invitationA) } }
        let b = Task.detached { Result { try second.savePending(invitationB) } }
        let results = [await a.value, await b.value]
        #expect(results.filter { if case .success = $0 { return true }; return false }.count == 1)
        for result in results {
            if case .failure(let error) = result { #expect(error as? RemoteAccessStoreError == .capacityExceeded) }
        }
        #expect(!first.isAccessDisabled)
        #expect(second.requiresRecovery)
        #expect(try trustRowCount(root, table: "outbound") == 4096)
        #expect(try RemoteAccessStore(directory: root).savedDevices().count == 4096)
    }

    @Test func unsafeTrustFilesFailClosed() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("remote-access.sqlite")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("target"))
        #expect(throws: (any Error).self) { _ = try RemoteAccessStore(directory: root) }
        let secureRoot = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: secureRoot) }
        let store = try RemoteAccessStore(directory: secureRoot)
        #expect(chmod(secureRoot.appendingPathComponent("remote-access.sqlite").path, 0o644) == 0)
        #expect(throws: (any Error).self) { _ = try store.hasPairedRecords() }
    }

    @Test func cleanShutdownConsumesCheckpointOnceAndKeepsTrustedRecords() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 31, count: 32))
        let host = UUID()
        let store = try RemoteAccessStore(directory: root, expectedHostID: host)
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        #expect(try store.isCurrentlyTrusted(peer))
        try store.cleanShutdown(hostID: host)
        #expect(store.isShutDown)
        #expect(throws: (any Error).self) { try store.cleanShutdown(hostID: host) }

        let restarted = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(!restarted.requiresRecovery)
        #expect(try restarted.isCurrentlyTrusted(peer))
        let records = try restarted.inboundDevices()
        #expect(records.contains { $0.deviceID == peer && $0.trusted })

        // The checkpoint was consumed by restarted. A second live store must not
        // inherit authority from an already active tenure.
        let second = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(second.requiresRecovery)
        #expect(second.isAccessDisabled)
        #expect(try !second.isCurrentlyTrusted(peer))
        #expect(try second.inboundDevices().contains { $0.deviceID == peer && $0.trusted })
        #expect(throws: RemoteAccessStoreError.recoveryRequired) {
            try second.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        }
    }

    @Test func uncleanTenureRequiresExplicitLocalRecovery() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 32, count: 32))
        let host = UUID()
        var store: RemoteAccessStore? = try RemoteAccessStore(directory: root, expectedHostID: host)
        try store?.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        store = nil // Process ends without a clean-shutdown checkpoint.

        let reopened = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(reopened.requiresRecovery)
        #expect(try !reopened.isCurrentlyTrusted(peer))
        #expect(try reopened.inboundDevices().contains { $0.deviceID == peer && $0.trusted })
        #expect(throws: RemoteAccessStoreError.recoveryRequired) {
            try reopened.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        }

        try reopened.recoverAfterUncleanShutdown(hostID: host)
        #expect(!reopened.requiresRecovery)
        #expect(try reopened.isCurrentlyTrusted(peer))
        try reopened.cleanShutdown(hostID: host)
        let clean = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(!clean.requiresRecovery)
        #expect(try clean.isCurrentlyTrusted(peer))
    }

    @Test(arguments: [false, true]) func missingOrMalformedCheckpointOnEnrolledStoreRequiresRecovery(malformed: Bool) throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 33, count: 32))
        let host = UUID()
        let store = try RemoteAccessStore(directory: root)
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        try store.cleanShutdown(hostID: host)
        let checkpoint = root.appendingPathComponent("remote-access.lifecycle")
        if malformed {
            let valid = try Data(contentsOf: checkpoint)
            try Data(valid.prefix(valid.count / 2)).write(to: checkpoint)
            #expect(chmod(checkpoint.path, 0o600) == 0)
        } else {
            try FileManager.default.removeItem(at: checkpoint)
        }

        let reopened = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(reopened.requiresRecovery)
        #expect(try !reopened.isCurrentlyTrusted(peer))
        #expect(try reopened.inboundDevices().contains { $0.deviceID == peer && $0.trusted })
        try reopened.recoverAfterUncleanShutdown(hostID: host)
        #expect(try reopened.isCurrentlyTrusted(peer))
    }

    @Test func failedRevocationPersistsFailureIntentAndNeverLooksClean() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 34, count: 32))
        let host = UUID()
        var store: RemoteAccessStore? = try RemoteAccessStore(directory: root, expectedHostID: host)
        try store?.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        let file = root.appendingPathComponent("remote-access.sqlite")
        #expect(chmod(file.path, 0o644) == 0)
        defer { _ = chmod(file.path, 0o600) }
        #expect(throws: (any Error).self) { try store?.revokeInbound(peer) }
        #expect(store?.isAccessDisabled == true)
        #expect(store?.requiresRecovery == true)
        #expect(throws: (any Error).self) { try store?.cleanShutdown(hostID: host) }
        #expect(chmod(file.path, 0o600) == 0)
        store = nil

        let reopened = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(reopened.requiresRecovery)
        #expect(try !reopened.isCurrentlyTrusted(peer))
        // The denial row could not be written, so the trusted row is preserved.
        #expect(try reopened.inboundDevices().contains { $0.deviceID == peer && $0.trusted })
        try reopened.recoverAfterUncleanShutdown(hostID: host)
        #expect(try !reopened.isCurrentlyTrusted(peer))
    }

    @Test func failedRowAndFailureMarkerWriteBothFailLeavesDirtyTenure() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 35, count: 32))
        let host = UUID()
        var store: RemoteAccessStore? = try RemoteAccessStore(directory: root, expectedHostID: host)
        try store?.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        #expect(chmod(root.path, 0o500) == 0)
        defer { _ = chmod(root.path, 0o700) }
        #expect(throws: (any Error).self) { try store?.revokeInbound(peer) }
        #expect(store?.isAccessDisabled == true)
        #expect(chmod(root.path, 0o700) == 0)
        store = nil

        // Neither the denial row nor a failure record survived, but the dirty
        // tenure record from startup must still prevent a clean restart.
        let reopened = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(reopened.requiresRecovery)
        #expect(try !reopened.isCurrentlyTrusted(peer))
        #expect(try reopened.inboundDevices().contains { $0.deviceID == peer && $0.trusted })
    }

    @Test func staleOwnerCannotMarkSuccessorClean() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 36, count: 32))
        let host = UUID()
        let first = try RemoteAccessStore(directory: root, expectedHostID: host)
        try first.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")

        let successor = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(successor.requiresRecovery)
        try successor.recoverAfterUncleanShutdown(hostID: host)
        #expect(try successor.isCurrentlyTrusted(peer))

        #expect(throws: (any Error).self) { try first.cleanShutdown(hostID: host) }
        #expect(first.isAccessDisabled)
        let verification = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(verification.requiresRecovery)
        #expect(try !verification.isCurrentlyTrusted(peer))

        try successor.cleanShutdown(hostID: host)
        let clean = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(!clean.requiresRecovery)
        #expect(try clean.isCurrentlyTrusted(peer))
    }

    @Test func cleanCheckpointBindsHostIdentity() throws {
        let root = try trustTestDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let peer = try DeviceID(spkiSHA256: Data(repeating: 37, count: 32))
        let host = UUID()
        let other = UUID()
        let store = try RemoteAccessStore(directory: root, expectedHostID: host)
        try store.commitPairing(attemptID: UUID(), peer: peer, label: "Peer")
        #expect(throws: RemoteAccessStoreError.hostChanged) { try store.cleanShutdown(hostID: other) }
        #expect(try store.isCurrentlyTrusted(peer))
        try store.cleanShutdown(hostID: host)

        #expect(throws: RemoteAccessStoreError.hostChanged) {
            _ = try RemoteAccessStore(directory: root, expectedHostID: other)
        }
        let restarted = try RemoteAccessStore(directory: root, expectedHostID: host)
        #expect(!restarted.requiresRecovery)
        #expect(try restarted.isCurrentlyTrusted(peer))
    }
}

func trustTestDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("muxhaven-trust-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return url
}

private func capacityPeer(_ index: Int) throws -> DeviceID {
    var bytes = Data(repeating: 0, count: 32)
    bytes[28] = UInt8((index >> 24) & 255); bytes[29] = UInt8((index >> 16) & 255)
    bytes[30] = UInt8((index >> 8) & 255); bytes[31] = UInt8(index & 255)
    return try DeviceID(spkiSHA256: bytes)
}
private func capacityInvitation(_ index: Int) throws -> PairingInvitation {
    let endpoint = try LANEndpoint(address: "127.0.0.1", port: 4000, scope: nil)
    return try PairingInvitation(deviceID: capacityPeer(index), pairingEndpoint: endpoint, serviceEndpoint: endpoint,
                                 secret: Data(repeating: 0, count: 32))
}

// Populate valid synthetic rows efficiently in a real SQLite transaction. All behavior under
// test (last-slot admission, updates, rollback, read, reopen) uses the production store APIs.
private func seedTrustCapacity(_ root: URL, outbound: Int = 0, inbound: Int = 0, consumed: Int = 0) throws {
    var database: OpaquePointer?
    try #require(sqlite3_open(root.appendingPathComponent("remote-access.sqlite").path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    try #require(sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (table, count) in [("outbound", outbound), ("inbound", inbound), ("consumed", consumed)] where count > 0 {
        let sql = table == "outbound" ? "INSERT INTO outbound(id,payload) VALUES(?,?)"
            : table == "inbound" ? "INSERT INTO inbound(id,label,trusted) VALUES(?,'Peer',1)"
            : "INSERT INTO consumed(attempt,peer) VALUES(?,?)"
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        for index in 0..<count {
            let peer = try capacityPeer(index)
            let key = table == "consumed" ? UUID().uuidString : peer.fingerprint
            try #require(key.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) } == SQLITE_OK)
            if table == "outbound" {
                let invitation = try capacityInvitation(index)
                let value = try SavedDevice(deviceID: peer, confirmedHostID: nil, label: "Peer", endpoint: invitation.serviceEndpoint, state: .pending)
                let payload = try JSONEncoder().encode(value)
                try #require(payload.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(payload.count), transient) } == SQLITE_OK)
            } else if table == "consumed" {
                try #require(peer.fingerprint.withCString { sqlite3_bind_text(statement, 2, $0, -1, transient) } == SQLITE_OK)
            }
            try #require(sqlite3_step(statement) == SQLITE_DONE)
            try #require(sqlite3_reset(statement) == SQLITE_OK)
        }
    }
    try #require(sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK)
}
private func trustRowCount(_ root: URL, table: String, attempt: UUID? = nil) throws -> Int {
    try #require(["outbound", "inbound", "consumed"].contains(table))
    var database: OpaquePointer?
    try #require(sqlite3_open(root.appendingPathComponent("remote-access.sqlite").path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    let sql = "SELECT count(*) FROM " + table + (attempt.map { " WHERE attempt='" + $0.uuidString + "'" } ?? "")
    var statement: OpaquePointer?
    try #require(sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    try #require(sqlite3_step(statement) == SQLITE_ROW)
    return Int(sqlite3_column_int64(statement, 0))
}

#endif
