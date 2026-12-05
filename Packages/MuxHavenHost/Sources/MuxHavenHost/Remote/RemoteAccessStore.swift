#if os(macOS)
import Foundation
import Darwin
import CryptoKit
import CSQLite
import Synchronization
import MuxHavenCore
import MuxHavenIngress

public enum RemoteAccessStoreError: Error, Equatable, Sendable {
    case unsafeLocation, unavailable, incompatibleSchema, invalidRecord, hostChanged, consumedAttempt, accessDisabled, capacityExceeded
    case recoveryRequired, staleTenure, hostUnbound
}

public enum RemoteAccessChange: Sendable, Equatable {
    /// The immediate deny barrier is active; this is not a persistence receipt.
    case revokedInbound(DeviceID)
    case forgotOutbound(DeviceID)
    case accessDisabled
}

private enum RemoteAccessLifecycleState: UInt8, Sendable {
    case clean = 1, dirty = 2, failed = 3
}

/// A durable, one-use clean-shutdown checkpoint. Activation replaces a clean record with
/// a dirty one before the store can be used as trust authority; only cleanShutdown may
/// replace it again. The token makes transitions compare-and-swap, so a superseded owner
/// cannot overwrite a successor's record.
private struct RemoteAccessLifecycleRecord: Equatable, Sendable {
    static let payloadCount = 114
    static let byteCount = payloadCount + 32
    static let magic = Array("MXHLIFE1".utf8)
    static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    var state: RemoteAccessLifecycleState
    var generation: UInt64
    var token: UUID
    var hostID: UUID
    var failedPeer: String?

    init(state: RemoteAccessLifecycleState, generation: UInt64, token: UUID, hostID: UUID, failedPeer: String?) {
        self.state = state
        self.generation = generation
        self.token = token
        self.hostID = hostID
        self.failedPeer = failedPeer
    }

    init?(data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count == Self.byteCount else { return nil }
        let payload = Data(bytes[0..<Self.payloadCount])
        guard Data(SHA256.hash(data: payload)) == Data(bytes[Self.payloadCount..<Self.byteCount]),
              Array(bytes[0..<8]) == Self.magic, bytes[8] == 1,
              let state = RemoteAccessLifecycleState(rawValue: bytes[9]) else { return nil }
        var generation: UInt64 = 0
        for byte in bytes[10..<18] { generation = (generation << 8) | UInt64(byte) }
        guard let token = Self.uuid(bytes[18..<34]), let hostID = Self.uuid(bytes[34..<50]) else { return nil }
        let peerBytes = bytes[50..<114]
        let failedPeer: String?
        if peerBytes.allSatisfy({ $0 == 0 }) {
            failedPeer = nil
        } else {
            guard let text = String(bytes: peerBytes, encoding: .utf8), text.utf8.count == 64,
                  text.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            failedPeer = text
        }
        guard state != .clean || failedPeer == nil else { return nil }
        self.state = state
        self.generation = generation
        self.token = token
        self.hostID = hostID
        self.failedPeer = failedPeer
    }

    func encoded() -> Data {
        var data = Data()
        data.reserveCapacity(Self.byteCount)
        data.append(contentsOf: Self.magic)
        data.append(1)
        data.append(state.rawValue)
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8((generation >> UInt64(shift)) & 0xff))
        }
        data.append(contentsOf: Self.bytes(token))
        data.append(contentsOf: Self.bytes(hostID))
        let peer = failedPeer.map { Array($0.utf8) } ?? []
        data.append(contentsOf: peer)
        data.append(contentsOf: Array(repeating: UInt8(0), count: 64 - peer.count))
        data.append(contentsOf: SHA256.hash(data: Data(data)))
        return data
    }

    private static func bytes(_ uuid: UUID) -> [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }
    private static func uuid(_ slice: ArraySlice<UInt8>) -> UUID? {
        let bytes = Array(slice)
        guard bytes.count == 16 else { return nil }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

private struct RemoteAccessLifecycleSnapshot {
    enum Content {
        case missing
        case malformed(Data, size: Int)
        case record(RemoteAccessLifecycleRecord)
    }

    var content: Content
    var device: dev_t = 0
    var inode: ino_t = 0

    var record: RemoteAccessLifecycleRecord? {
        if case .record(let record) = content { return record }
        return nil
    }
    var isMissing: Bool {
        if case .missing = content { return true }
        return false
    }

    /// Recovery must only advance the exact record it observed. Malformed content is
    /// compared byte-for-byte and inode-for-inode so a replaced file is never overwritten.
    func matches(_ other: RemoteAccessLifecycleSnapshot) -> Bool {
        switch (content, other.content) {
        case (.missing, .missing):
            return true
        case (.record(let first), .record(let second)):
            return first == second
        case (.malformed(let first, let firstSize), .malformed(let second, let secondSize)):
            return first == second && firstSize == secondSize && device == other.device && inode == other.inode
        default:
            return false
        }
    }
}

/// SQLite and tenure transitions are serialized. The independent admission barrier is
/// installed before the revocation write and checked again after reads. Synchronous callbacks
/// must only enqueue lifecycle work, never wait on or reenter a store transition. The owner
/// must await gateway/grant cleanup using revokeInboundAndClose before claiming completion.
///
/// Durable tenure: construction either activates a fresh store or consumes a one-use clean
/// checkpoint, then leaves a dirty record for the whole lifetime. An enrolled store with a
/// missing, malformed, dirty or failed record exposes the inbound roster but requires explicit
/// local recovery; it must not be used as a listener/authority or for inbound trust mutation.
/// `cleanShutdown` is allowed only after the owner has stopped admissions and closed its
/// network connections/leases, and only while this store still owns the current generation.
/// A clean activation only restores trust lookup; the gateway must still require explicit
/// local sharing enablement before starting a listener or reconnecting trusted peers.
public final class RemoteAccessStore: TLSCurrentTrust, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let transition = NSRecursiveLock()
    private var transitionDepth = 0
    private struct Admission {
        var denied: Set<DeviceID> = []
        var revisions: [DeviceID: UInt64] = [:]
        var revoking = false
        var disabled = false
        var closing = false
    }
    private let admission = Mutex(Admission())
    private let observers = Mutex<[UUID: AsyncStream<RemoteAccessChange>.Continuation]>([:])
    private let changed: @Sendable (RemoteAccessChange) -> Void
    private let directory: IngressDirectory
    private let file = "remote-access.sqlite"
    private var fileFD: Int32 = -1
    private let marker = "remote-access.enrolled"
    private var markerFD: Int32 = -1
    private let lifecycle = "remote-access.lifecycle"
    private var database: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let recordLimit = 4096
    private var authorityActive = false
    private var recoveryRequired = false
    private var failed = false
    private var closed = false
    private var tenureToken: UUID?
    private var boundHostID: UUID?
    private var observedLifecycle: RemoteAccessLifecycleSnapshot?

    /// `expectedHostID` is the stable local Host identity (not a runtime generation).
    /// Supplying it binds activation, recovery and clean shutdown to this Host.
    public convenience init(directory requested: URL, expectedHostID: UUID? = nil,
                            onChange: @escaping @Sendable (RemoteAccessChange) -> Void = { _ in }) throws {
        try self.init(directory: requested, expectedHostID: expectedHostID,
                      validateForLANWrite: nil, onChange: onChange)
    }

    /// LAN administration refuses contention or uncertain enrollment rather than
    /// carrying stale ownership/selection across a wait or repairing another tenure.
    init(directory requested: URL, expectedHostID: UUID?, validateForLANWrite: (() throws -> Void)?,
         onChange: @escaping @Sendable (RemoteAccessChange) -> Void = { _ in }) throws {
        let lanAdmission = validateForLANWrite != nil
        directory = try IngressDirectory(requested, create: !lanAdmission)
        changed = onChange
        // Reserve first enrollment durably before creating SQLite. A later missing or
        // zeroed database is a visible failure, never a new successful empty trust store.
        try validateForLANWrite?()
        let reserveLock = lanAdmission ? O_EXLOCK : 0
        let created = openat(directory.fd, marker, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | reserveLock, 0o600)
        let fresh = created >= 0
        if fresh { markerFD = created }
        else {
            guard errno == EEXIST else { throw RemoteAccessStoreError.unsafeLocation }
            markerFD = openat(directory.fd, marker, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        var markerInfo = stat()
        guard markerFD >= 0, fstat(markerFD, &markerInfo) == 0, markerInfo.st_mode & S_IFMT == S_IFREG,
              markerInfo.st_uid == geteuid(), markerInfo.st_mode & 0o7777 == 0o600,
              markerInfo.st_nlink == 1, markerInfo.st_size == 0 else {
            throw RemoteAccessStoreError.unsafeLocation
        }
        try withFileLock(wait: !lanAdmission) {
            try initialize(fresh: fresh, expectedHostID: expectedHostID, validateForLANWrite: validateForLANWrite)
        }
    }

    // The fully initialized instance owns the descriptors even if setup below throws.
    private func initialize(fresh: Bool, expectedHostID: UUID?, validateForLANWrite: (() throws -> Void)?) throws {
        try validateForLANWrite?()
        guard fsync(markerFD) == 0, fsync(directory.fd) == 0 else {
            throw RemoteAccessStoreError.unavailable
        }

        // Read the checkpoint under the enrollment lock before touching SQLite. A fresh
        // enrollment must not inherit a checkpoint from an unrelated earlier directory.
        let snapshot = try readLifecycle()

        var mode: ActivationMode
        var planned: RemoteAccessLifecycleRecord?
        var bound = expectedHostID
        if fresh {
            guard snapshot.isMissing else {
                throw RemoteAccessStoreError.unsafeLocation
            }
            let record = RemoteAccessLifecycleRecord(state: .dirty, generation: 1, token: UUID(),
                                                     hostID: expectedHostID ?? RemoteAccessLifecycleRecord.zeroUUID, failedPeer: nil)
            planned = record
            mode = .activate
        } else if let record = snapshot.record {
            if let expected = expectedHostID, record.hostID != RemoteAccessLifecycleRecord.zeroUUID, record.hostID != expected {
                throw RemoteAccessStoreError.hostChanged
            }
            if bound == nil, record.hostID != RemoteAccessLifecycleRecord.zeroUUID { bound = record.hostID }
            switch record.state {
            case .clean:
                let host = expectedHostID ?? (record.hostID == RemoteAccessLifecycleRecord.zeroUUID ? RemoteAccessLifecycleRecord.zeroUUID : record.hostID)
                planned = RemoteAccessLifecycleRecord(state: .dirty, generation: record.generation &+ 1,
                                                      token: UUID(), hostID: host, failedPeer: nil)
                mode = .activate
            case .dirty, .failed:
                mode = .recovery
            }
        } else {
            // Missing or malformed checkpoint on an enrolled store: preserve SQLite records
            // and require an explicit local recovery transition.
            mode = .recovery
        }

        if let validateForLANWrite {
            guard mode == .activate else { throw RemoteAccessStoreError.recoveryRequired }
            // Opening an uncertain database read/write can itself replay a journal.
            for suffix in ["-journal", "-wal", "-shm"] {
                var info = stat()
                guard fstatat(directory.fd, file + suffix, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                    throw RemoteAccessStoreError.recoveryRequired
                }
            }
            try validateForLANWrite()
        }
        fileFD = openat(directory.fd, file, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (fresh ? O_CREAT | O_EXCL : 0), 0o600)
        guard fileFD >= 0 else { throw RemoteAccessStoreError.unsafeLocation }
        try validateFiles()
        let sqliteCreate = validateForLANWrite == nil ? SQLITE_OPEN_CREATE : 0
        guard sqlite3_open_v2(directory.url.appendingPathComponent(file).path, &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW | sqliteCreate, nil) == SQLITE_OK else {
            throw RemoteAccessStoreError.unavailable
        }
        if validateForLANWrite == nil { sqlite3_busy_timeout(database, 1000) }
        sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 16 * 1024)
        try validateFiles()
        let version = try scalar("PRAGMA user_version")
        guard version == 0 || version == 1 else { throw RemoteAccessStoreError.incompatibleSchema }
        if version == 0 {
            guard fresh else { throw RemoteAccessStoreError.incompatibleSchema }
            guard try scalar("SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'") == 0 else { throw RemoteAccessStoreError.incompatibleSchema }
            try execute("PRAGMA journal_mode=DELETE")
            try execute("PRAGMA synchronous=FULL")
            try transaction {
                try execute("CREATE TABLE outbound (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
                try execute("CREATE TABLE inbound (id TEXT PRIMARY KEY, label TEXT NOT NULL, trusted INTEGER NOT NULL CHECK(trusted IN (0,1)))")
                try execute("CREATE TABLE consumed (attempt TEXT PRIMARY KEY, peer TEXT NOT NULL)")
                try execute("PRAGMA user_version=1")
                try validateForLANWrite?()
            }
        } else {
            guard try scalar("SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('outbound','inbound','consumed')") == 3 else { throw RemoteAccessStoreError.incompatibleSchema }
            try execute("PRAGMA synchronous=FULL")
        }
        let check = try statement("PRAGMA quick_check(1)", [])
        defer { sqlite3_finalize(check) }
        guard sqlite3_step(check) == SQLITE_ROW, let text = sqlite3_column_text(check, 0), String(cString: text) == "ok" else { throw RemoteAccessStoreError.unavailable }
        try checkBounds()
        guard fsync(directory.fd) == 0 else { throw RemoteAccessStoreError.unavailable }

        switch mode {
        case .activate:
            guard let planned else { throw RemoteAccessStoreError.unavailable }
            try writeLifecycle(planned, beforeReplace: validateForLANWrite)
            authorityActive = true
            tenureToken = planned.token
            boundHostID = bound
        case .recovery:
            recoveryRequired = true
            authorityActive = false
            boundHostID = bound
            observedLifecycle = snapshot
        }
        if validateForLANWrite != nil { sqlite3_busy_timeout(database, 1000) }
    }

    deinit { if let database { sqlite3_close(database) }; if fileFD >= 0 { close(fileFD) }; if markerFD >= 0 { close(markerFD) } }

    private enum ActivationMode { case activate, recovery }

    /// True when the enrolled store could not prove a clean transition. Records stay
    /// readable, but callers must not use this store as authority or start a listener.
    /// An explicit local-owner recovery path must call recoverAfterUncleanShutdown.
    public var requiresRecovery: Bool {
        lock.lock(); defer { lock.unlock() }
        return recoveryRequired
    }
    /// True after a successful cleanShutdown. A failed tenure sets requiresRecovery and
    /// isAccessDisabled instead; SQLite operations then fail closed.
    public var isShutDown: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    /// Bounded lifecycle notifications; overflow ends the observer so its owner fails closed.
    func changes() -> AsyncStream<RemoteAccessChange> {
        let id = UUID()
        let pair = AsyncStream<RemoteAccessChange>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let registered = observers.withLock { values in
            guard values.count < 8 else { return false }
            values[id] = pair.continuation
            return true
        }
        pair.continuation.onTermination = { [weak self] _ in _ = self?.observers.withLock { $0.removeValue(forKey: id) } }
        if !registered { pair.continuation.finish() }
        return pair.stream
    }
    private func publish(_ change: RemoteAccessChange) {
        changed(change)
        let subscribers = observers.withLock { Array($0.values) }
        for subscriber in subscribers {
            if case .dropped = subscriber.yield(change) { subscriber.finish() }
        }
    }

    /// This store belongs to one enrollment namespace. Includes pending, consumed and revoked
    /// records, so losing enrollment evidence cannot reset a previously bound identity.
    public func hasPairedRecords() throws -> Bool {
        try locked { try scalar("SELECT EXISTS(SELECT 1 FROM outbound UNION ALL SELECT 1 FROM inbound UNION ALL SELECT 1 FROM consumed)") != 0 }
    }

    public func inboundDevices() throws -> [InboundDevice] {
        try locked {
            try checkBounds()
            let query = try statement("SELECT id,label,trusted FROM inbound ORDER BY id", [])
            defer { sqlite3_finalize(query) }
            var result: [InboundDevice] = []
            while true {
                let step = sqlite3_step(query)
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW, let rawID = sqlite3_column_text(query, 0),
                      let rawLabel = sqlite3_column_text(query, 1) else { throw RemoteAccessStoreError.invalidRecord }
                let hex = String(cString: rawID), label = String(cString: rawLabel)
                guard hex.utf8.count == 64,
                      hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      label.utf8.count <= RemoteProtocolLimits.maximumLabelBytes else { throw RemoteAccessStoreError.invalidRecord }
                var data = Data(), index = hex.startIndex
                for _ in 0..<32 {
                    let end = hex.index(index, offsetBy: 2)
                    guard let byte = UInt8(hex[index..<end], radix: 16) else { throw RemoteAccessStoreError.invalidRecord }
                    data.append(byte); index = end
                }
                let trusted = sqlite3_column_int(query, 2)
                guard trusted == 0 || trusted == 1 else { throw RemoteAccessStoreError.invalidRecord }
                result.append(InboundDevice(deviceID: try DeviceID(spkiSHA256: data), label: label, trusted: trusted == 1))
            }
        }
    }

    public func savedDevices() throws -> [SavedDevice] {
        try locked {
            try checkBounds()
            return try rows("SELECT payload FROM outbound ORDER BY id").map { data in
                guard data.count <= 8192 else { throw RemoteAccessStoreError.invalidRecord }
                return try JSONDecoder().decode(SavedDevice.self, from: data)
            }
        }
    }

    @discardableResult public func savePending(_ invitation: PairingInvitation) throws -> SavedDevice {
        try locked {
            try ensureMutable()
            let existing = try savedDevices().first { $0.id == invitation.deviceID }
            if let existing, existing.state == .paired { return existing }
            let value = try SavedDevice(deviceID: invitation.deviceID, confirmedHostID: existing?.confirmedHostID,
                                        label: existing?.label ?? "", endpoint: invitation.serviceEndpoint, state: .pending)
            try write(value); return value
        }
    }

    public func confirmPeer(_ id: DeviceID, hostID: UUID) throws {
        try locked {
            try ensureMutable()
            let saved = try requireSaved(id)
            if let previous = saved.confirmedHostID, previous != hostID { throw RemoteAccessStoreError.hostChanged }
            try write(SavedDevice(deviceID: id, confirmedHostID: hostID, label: saved.label, endpoint: saved.endpoint, state: .paired))
        }
    }
    public func updateEndpoint(_ id: DeviceID, endpoint: LANEndpoint) throws {
        try locked { try ensureMutable(); try write(requireSaved(id).updatingEndpoint(endpoint)) }
    }
    public func setLabel(_ id: DeviceID, label: String) throws {
        try locked {
            try ensureMutable()
            let saved = try requireSaved(id)
            try write(SavedDevice(deviceID: id, confirmedHostID: saved.confirmedHostID, label: label, endpoint: saved.endpoint, state: saved.state))
        }
    }
    public func isTrustedInbound(_ id: DeviceID) throws -> Bool { try isCurrentlyTrusted(id) }
    public func isCurrentlyTrusted(_ deviceID: DeviceID) throws -> Bool {
        guard admission.withLock({ !$0.disabled && !$0.closing && !$0.denied.contains(deviceID) }) else { return false }
        do {
            let trusted = try locked {
                try verifyAuthority()
                return try scalar("SELECT EXISTS(SELECT 1 FROM inbound WHERE id=? AND trusted=1)", [.text(deviceID.fingerprint)]) != 0
            }
            return trusted && admission.withLock { !$0.disabled && !$0.closing && !$0.denied.contains(deviceID) }
        } catch let error as RemoteAccessStoreError where error == .recoveryRequired || error == .staleTenure || error == .accessDisabled {
            return false
        }
    }

    /// Complements the durable lookup without doing SQLite I/O on the transport queue.
    /// A later fresh pairing restores trust, but never this connection's admission.
    public func writeAdmission(for deviceID: DeviceID) -> LANGatewayWriteAdmission {
        let revision = admission.withLock { $0.revisions[deviceID, default: 0] }
        return { submit in
            try self.admission.withLock { value in
                guard !value.disabled, !value.closing, !value.denied.contains(deviceID),
                      value.revisions[deviceID, default: 0] == revision else {
                    throw LANTLSError.untrustedPeer
                }
                try submit()
            }
        }
    }

    /// Only the local approval owner calls this with live TLS-bound evidence. A transaction
    /// consumes the attempt and grants one direction before any network acknowledgement.
    public func commitPairing(attemptID: UUID, peer: DeviceID, label: String) throws {
        guard label.utf8.count <= 256 else { throw RemoteAccessStoreError.invalidRecord }
        try locked {
            try verifyAuthority()
            guard !admission.withLock({ $0.disabled || $0.closing || $0.revoking }) else { throw RemoteAccessStoreError.accessDisabled }
            try transaction {
                guard try scalar("SELECT EXISTS(SELECT 1 FROM consumed WHERE attempt=?)", [.text(attemptID.uuidString)]) == 0 else { throw RemoteAccessStoreError.consumedAttempt }
                try checkBounds()
                try requireCapacity(.consumed, key: attemptID.uuidString)
                try requireCapacity(.inbound, key: peer.fingerprint)
                try execute("INSERT INTO consumed(attempt,peer) VALUES(?,?)", [.text(attemptID.uuidString), .text(peer.fingerprint)])
                try execute("INSERT INTO inbound(id,label,trusted) VALUES(?,?,1) ON CONFLICT(id) DO UPDATE SET label=excluded.label,trusted=1", [.text(peer.fingerprint), .text(label)])
            }
            // Only a fresh locally approved, committed invitation may restore a revoked key.
            admission.withLock { _ = $0.denied.remove(peer) }
        }
    }

    /// Returns success only after durable denial. Owner integrations must use
    /// revokeInboundAndClose to await peer cleanup before reporting completion.
    public func revokeInbound(_ id: DeviceID) throws {
        try acceptRevocation(id).get()
    }

    public func revokeInboundAndClose(_ id: DeviceID, cleanup: @Sendable (DeviceID) async -> Void) async throws {
        let persistence = try acceptRevocation(id)
        await cleanup(id)
        try persistence.get()
    }

    // Throw before any effects if not accepted. Once accepted, keep checkpointing and
    // handoff excluded through the SQLite commit or failure fence; cleanup runs on either
    // persistence outcome, never on rejection.
    private func acceptRevocation(_ id: DeviceID) throws -> Result<Void, Error> {
        try withFileLock {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { throw RemoteAccessStoreError.accessDisabled }
            // Establish tenure without SQLite, so a database failure cannot skip denial.
            try verifyAuthority()
            let admitted = admission.withLock { state -> Bool in
                guard !state.disabled, !state.closing, !state.revoking else { return false }
                state.denied.insert(id)
                state.revisions[id, default: 0] &+= 1
                state.revoking = true
                return true
            }
            guard admitted else { throw RemoteAccessStoreError.accessDisabled }
            defer { admission.withLock { $0.revoking = false } }
            publish(.revokedInbound(id))
            do {
                try transaction {
                    try checkBounds()
                    try requireCapacity(.inbound, key: id.fingerprint)
                    try execute("INSERT INTO inbound(id,label,trusted) VALUES(?,'',0) ON CONFLICT(id) DO UPDATE SET trusted=0", [.text(id.fingerprint)])
                    guard try scalar("SELECT EXISTS(SELECT 1 FROM inbound WHERE id=? AND trusted=0)", [.text(id.fingerprint)]) != 0 else {
                        throw RemoteAccessStoreError.unavailable
                    }
                }
                return .success(())
            } catch {
                // Capacity is only refused for an absent peer, which already has no trust.
                if error as? RemoteAccessStoreError != .capacityExceeded { failClosed(denying: id) }
                return .failure(error)
            }
        }
    }

    public func forgetOutbound(_ id: DeviceID) throws {
        try locked {
            try ensureMutable()
            publish(.forgotOutbound(id))
            try execute("DELETE FROM outbound WHERE id=?", [.text(id.fingerprint)])
        }
    }
    public func forgetOutboundAndClose(_ id: DeviceID, cleanup: @Sendable (DeviceID) async -> Void) async throws {
        do { try forgetOutbound(id) } catch { await cleanup(id); throw error }
        await cleanup(id)
    }
    public var isAccessDisabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed || recoveryRequired || admission.withLock { $0.disabled || $0.closing }
    }

    /// Proves this enrollment's durable owner binding names the given stable Host identity,
    /// not a runtime generation. A store opened with no bound Host cannot prove ownership,
    /// and a store bound to another Host must never authorize this Host's network peers.
    /// The binding survives restart even when the opener supplies no `expectedHostID`.
    public func verifyOwner(_ hostID: UUID) throws {
        try locked {
            guard let boundHostID else { throw RemoteAccessStoreError.hostUnbound }
            guard boundHostID == hostID else { throw RemoteAccessStoreError.hostChanged }
        }
    }

    /// Serialize stop with durable trust mutations and inbound effects without
    /// converting a dirty tenure to clean. The commit must not reenter the store.
    func closeInboundAdmission(when committed: () -> Bool) -> Bool {
        lock.withLock {
            admission.withLock { state in
                guard committed() else { return false }
                state.closing = true
                return true
            }
        }
    }

    /// Writes the one-use clean-shutdown checkpoint and permanently closes this handle.
    /// The owner must already have stopped the listener and closed connections/leases.
    /// The host identity binds the checkpoint so another Host cannot consume it silently.
    ///
    /// `revalidateAuthority` runs synchronously after this handle's transition lock and
    /// the enrollment file lock are held, immediately before the clean record is
    /// written. The caller must use it to re-prove the exact live owner lock (and any
    /// generation/publication evidence) that authorized this tenure; a sample taken
    /// before acquiring these locks is stale and must not be trusted. A throwing
    /// revalidation leaves the tenure failed/dirty, never clean.
    public func cleanShutdown(hostID: UUID,
                              revalidateAuthority: () throws -> Void = {}) throws {
        try withFileLock {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { throw RemoteAccessStoreError.accessDisabled }
            guard !failed, !recoveryRequired, authorityActive, tenureToken != nil else { throw RemoteAccessStoreError.recoveryRequired }
            if let boundHostID, boundHostID != hostID { throw RemoteAccessStoreError.hostChanged }
            let canClose = admission.withLock { state -> Bool in
                guard !state.disabled, !state.revoking else { return false }
                state.closing = true
                return true
            }
            guard canClose else { throw RemoteAccessStoreError.accessDisabled }
            do {
                try validateFiles()
                try verifyAuthority()
                try revalidateAuthority()
                let current = try readLifecycle()
                guard case .record(let record) = current.content else { throw RemoteAccessStoreError.staleTenure }
                let clean = RemoteAccessLifecycleRecord(state: .clean, generation: record.generation &+ 1,
                                                        token: UUID(), hostID: hostID, failedPeer: nil)
                try writeLifecycle(clean)
                authorityActive = false
                tenureToken = nil
                closed = true
            } catch {
                failClosed()
                throw error
            }
        }
    }

    /// Explicit local-owner recovery from an unclean or legacy tenure. Supply a verified
    /// expectedHostID at open when the checkpoint cannot identify the Host. Before calling,
    /// the owner must obtain local confirmation, stop listeners and sessions, and discard
    /// old invitations and pending inbound approvals (held by the pairing coordinator,
    /// not SQLite). All previous inbound trust is cleared; a peer needs fresh local pairing.
    /// The roster, consumed attempts and independent outbound records are retained.
    public func recoverAfterUncleanShutdown(hostID: UUID) throws {
        try locked {
            guard !closed else { throw RemoteAccessStoreError.accessDisabled }
            guard recoveryRequired, !failed else { throw RemoteAccessStoreError.recoveryRequired }
            guard boundHostID == hostID else { throw RemoteAccessStoreError.hostChanged }
            let current = try readLifecycle()
            guard let observedLifecycle, current.matches(observedLifecycle) else { throw RemoteAccessStoreError.staleTenure }
            // A missing failure marker, or one naming a single peer, cannot prove who
            // was denied. Commit the reset before publishing any new active tenure.
            try transaction {
                try checkBounds()
                try execute("UPDATE inbound SET trusted=0 WHERE trusted=1")
                guard try scalar("SELECT EXISTS(SELECT 1 FROM inbound WHERE trusted=1)") == 0 else {
                    throw RemoteAccessStoreError.unavailable
                }
            }
            let generation = current.record.map { $0.generation &+ 1 } ?? 1
            let next = RemoteAccessLifecycleRecord(state: .dirty, generation: generation, token: UUID(),
                                                   hostID: hostID, failedPeer: nil)
            try writeLifecycle(next)
            authorityActive = true
            recoveryRequired = false
            failed = false
            tenureToken = next.token
            boundHostID = hostID
            admission.withLock { state in
                state.disabled = false; state.closing = false
            }
        }
    }

    private func ensureMutable() throws {
        guard !admission.withLock({ $0.closing }) else { throw RemoteAccessStoreError.accessDisabled }
    }

    private func requireSaved(_ id: DeviceID) throws -> SavedDevice {
        guard let value = try savedDevices().first(where: { $0.id == id }) else { throw RemoteAccessStoreError.invalidRecord }
        return value
    }
    private func write(_ value: SavedDevice) throws {
        let payload = try JSONEncoder().encode(value)
        guard payload.count <= 8192 else { throw RemoteAccessStoreError.invalidRecord }
        try transaction {
            try checkBounds()
            try requireCapacity(.outbound, key: value.id.fingerprint)
            try execute("INSERT INTO outbound(id,payload) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload", [.text(value.id.fingerprint), .data(payload)])
        }
    }
    private enum Table: String {
        case outbound, inbound, consumed
        var keyColumn: String { self == .consumed ? "attempt" : "id" }
    }
    /// Call inside BEGIN IMMEDIATE so another store/connection cannot claim the final slot
    /// between this check and insertion. Existing-row updates do not consume capacity.
    private func requireCapacity(_ table: Table, key: String) throws {
        let exists = try scalar("SELECT EXISTS(SELECT 1 FROM \(table.rawValue) WHERE \(table.keyColumn)=?)", [.text(key)]) != 0
        if exists { return }
        guard try scalar("SELECT count(*) FROM \(table.rawValue)") < Self.recordLimit else {
            throw RemoteAccessStoreError.capacityExceeded
        }
    }
    private func checkBounds() throws {
        for table in ["outbound", "inbound", "consumed"] {
            guard try scalar("SELECT count(*) FROM \(table)") <= Self.recordLimit else { throw RemoteAccessStoreError.invalidRecord }
        }
    }
    private func locked<T>(_ operation: () throws -> T) throws -> T {
        try withFileLock {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { throw RemoteAccessStoreError.accessDisabled }
            do { try validateFiles(); return try operation() }
            catch {
                if let error = error as? RemoteAccessStoreError,
                   [.hostChanged, .hostUnbound, .consumedAttempt, .accessDisabled, .recoveryRequired, .capacityExceeded].contains(error) {
                    throw error
                }
                failClosed(); throw error
            }
        }
    }

    /// Serializes lifecycle read-modify-write and authority checks across store handles
    /// and processes. The enrollment marker's exclusive flock is the existing exact proof
    /// of ownership; it is held only for a transition, never for the whole tenure.
    private func withFileLock<T>(wait: Bool = true, _ operation: () throws -> T) throws -> T {
        transition.lock(); defer { transition.unlock() }
        if transitionDepth == 0 {
            var result: Int32
            repeat { result = flock(markerFD, LOCK_EX | (wait ? 0 : LOCK_NB)) } while result != 0 && errno == EINTR
            guard result == 0 else { throw RemoteAccessStoreError.unavailable }
        }
        transitionDepth += 1
        defer {
            transitionDepth -= 1
            if transitionDepth == 0 { _ = flock(markerFD, LOCK_UN) }
        }
        return try operation()
    }

    private func verifyAuthority() throws {
        guard !closed, !failed, authorityActive, let tenureToken else { throw RemoteAccessStoreError.recoveryRequired }
        let current = try readLifecycle()
        guard let record = current.record, record.state == .dirty, record.token == tenureToken else {
            throw RemoteAccessStoreError.staleTenure
        }
    }

    private func failClosed(denying peer: DeviceID? = nil) {
        do {
            try withFileLock {
                lock.lock(); defer { lock.unlock() }
                applyFailure(denying: peer, persist: true)
            }
        } catch {
            lock.lock(); defer { lock.unlock() }
            applyFailure(denying: peer, persist: false)
        }
    }
    private func applyFailure(denying peer: DeviceID?, persist: Bool) {
        let newlyDisabled = admission.withLock { state -> Bool in
            let wasDisabled = !state.disabled
            state.disabled = true
            return wasDisabled
        }
        failed = true
        recoveryRequired = true
        authorityActive = false
        if persist { persistFailure(denying: peer) }
        if newlyDisabled { publish(.accessDisabled) }
    }
    /// Best-effort diagnostic marker. The tenure record is already dirty from activation,
    /// so a failed checkpoint write still cannot be mistaken for a clean restart.
    private func persistFailure(denying peer: DeviceID?) {
        guard let tenureToken else { return }
        guard let snapshot = try? readLifecycle(), let current = snapshot.record,
              (current.state == .dirty || current.state == .failed), current.token == tenureToken else { return }
        let record = RemoteAccessLifecycleRecord(state: .failed, generation: current.generation, token: current.token,
                                                 hostID: current.hostID, failedPeer: current.failedPeer ?? peer?.fingerprint)
        try? writeLifecycle(record)
    }

    private func transaction(_ operation: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try operation(); try execute("COMMIT") }
        catch {
            // Preserve the primary failure; an unsuccessful rollback also fails closed.
            if (try? execute("ROLLBACK")) == nil { failClosed() }
            throw error
        }
    }

    private func validateFiles() throws {
        try validateEnvelope()
        var original = stat()
        guard fstat(fileFD, &original) == 0 else { throw RemoteAccessStoreError.unsafeLocation }
        try validateNamedFile(file, expected: original, allowMissing: false)
        for name in [file + "-journal", file + "-wal", file + "-shm"] {
            try validateNamedFile(name, expected: nil, allowMissing: true)
        }
    }

    /// Validates only the private directory, enrollment marker and checkpoint name. This
    /// deliberately does not read SQLite, so a failed database write can still persist a
    /// diagnostic failure marker.
    private func validateEnvelope() throws {
        try directory.validateIdentity()
        var enrollment = stat()
        guard fstat(markerFD, &enrollment) == 0 else { throw RemoteAccessStoreError.unsafeLocation }
        try validateNamedFile(marker, expected: enrollment, allowMissing: false)
        try validateNamedFile(lifecycle, expected: nil, allowMissing: true)
    }

    private func validateNamedFile(_ name: String, expected: stat?, allowMissing: Bool) throws {
        let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if allowMissing, errno == ENOENT { return }
            throw RemoteAccessStoreError.unsafeLocation
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1 else { throw RemoteAccessStoreError.unsafeLocation }
        if let expected {
            guard info.st_dev == expected.st_dev, info.st_ino == expected.st_ino, info.st_size == expected.st_size else {
                throw RemoteAccessStoreError.unsafeLocation
            }
        }
    }

    private func readLifecycle() throws -> RemoteAccessLifecycleSnapshot {
        try validateEnvelope()
        let fd = openat(directory.fd, lifecycle, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw RemoteAccessStoreError.unsafeLocation }
            return RemoteAccessLifecycleSnapshot(content: .missing)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1, info.st_size >= 0 else { throw RemoteAccessStoreError.unsafeLocation }
        let size = Int(info.st_size)
        let readSize = min(size, 4096)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: readSize)
        var offset = 0
        while offset < readSize {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress!.advanced(by: offset), readSize - offset)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw RemoteAccessStoreError.unavailable }
            offset += count
        }
        data = Data(buffer)
        let content: RemoteAccessLifecycleSnapshot.Content
        if size <= 4096, let record = RemoteAccessLifecycleRecord(data: data) {
            content = .record(record)
        } else {
            content = .malformed(data, size: size)
        }
        return RemoteAccessLifecycleSnapshot(content: content, device: info.st_dev, inode: info.st_ino)
    }

    /// Atomically replaces the checkpoint and fsyncs both the file and directory before
    /// returning. Any interruption leaves either the old record or the fully written new
    /// record, never a partially trusted state.
    private func writeLifecycle(_ record: RemoteAccessLifecycleRecord, beforeReplace: (() throws -> Void)? = nil) throws {
        try validateEnvelope()
        let data = record.encoded()
        let temporary = ".remote-access.lifecycle-" + UUID().uuidString
        let fd = openat(directory.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw RemoteAccessStoreError.unavailable }
        var identity = stat()
        var renamed = false
        defer {
            close(fd)
            if !renamed {
                var current = stat()
                if fstatat(directory.fd, temporary, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   current.st_dev == identity.st_dev, current.st_ino == identity.st_ino, current.st_nlink == 1 {
                    _ = unlinkat(directory.fd, temporary, 0)
                }
            }
        }
        guard fchmod(fd, 0o600) == 0, fstat(fd, &identity) == 0,
              identity.st_mode & S_IFMT == S_IFREG, identity.st_uid == geteuid(), identity.st_nlink == 1 else {
            throw RemoteAccessStoreError.unsafeLocation
        }
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw RemoteAccessStoreError.unavailable }
            offset += count
        }
        guard fsync(fd) == 0 else { throw RemoteAccessStoreError.unavailable }
        try validateNamedFile(lifecycle, expected: nil, allowMissing: true)
        if let beforeReplace {
            try validateFiles()
            try beforeReplace()
        }
        guard renameat(directory.fd, temporary, directory.fd, lifecycle) == 0 else { throw RemoteAccessStoreError.unavailable }
        renamed = true
        try directory.validateIdentity()
        guard fsync(directory.fd) == 0 else { throw RemoteAccessStoreError.unavailable }
        let check = openat(directory.fd, lifecycle, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard check >= 0 else { throw RemoteAccessStoreError.unsafeLocation }
        var current = stat()
        let valid = fstat(check, &current) == 0
            && current.st_dev == identity.st_dev && current.st_ino == identity.st_ino
            && current.st_size == off_t(data.count)
        close(check)
        guard valid else { throw RemoteAccessStoreError.unsafeLocation }
        observedLifecycle = RemoteAccessLifecycleSnapshot(content: .record(record),
                                                          device: identity.st_dev, inode: identity.st_ino)
    }

    private enum Binding { case text(String), data(Data) }
    private func statement(_ sql: String, _ bindings: [Binding]) throws -> OpaquePointer {
        try validateFiles()
        guard let database else { throw RemoteAccessStoreError.unavailable }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw RemoteAccessStoreError.unavailable }
        for (index, binding) in bindings.enumerated() {
            let status: Int32
            switch binding {
            case .text(let value): status = value.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, transient) }
            case .data(let value): status = value.withUnsafeBytes { sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32(value.count), transient) }
            }
            guard status == SQLITE_OK else { sqlite3_finalize(statement); throw RemoteAccessStoreError.unavailable }
        }
        return statement
    }
    private func execute(_ sql: String, _ bindings: [Binding] = []) throws {
        let stmt = try statement(sql, bindings); defer { sqlite3_finalize(stmt) }
        let result = sqlite3_step(stmt)
        guard result == SQLITE_DONE || result == SQLITE_ROW else { throw RemoteAccessStoreError.unavailable }
    }
    private func scalar(_ sql: String, _ bindings: [Binding] = []) throws -> Int {
        let stmt = try statement(sql, bindings); defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw RemoteAccessStoreError.unavailable }
        return Int(sqlite3_column_int64(stmt, 0))
    }
    private func rows(_ sql: String) throws -> [Data] {
        let stmt = try statement(sql, []); defer { sqlite3_finalize(stmt) }
        var result: [Data] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW, result.count < Self.recordLimit,
                  (0...8192).contains(Int(sqlite3_column_bytes(stmt, 0))), let bytes = sqlite3_column_blob(stmt, 0) else { throw RemoteAccessStoreError.invalidRecord }
            result.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
        }
    }
}
#endif
