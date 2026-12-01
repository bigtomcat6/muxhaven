#if os(macOS)
import Foundation
import Darwin
import CSQLite
import Synchronization
import MuxHavenCore
import MuxHavenIngress

public enum RemoteAccessStoreError: Error, Equatable, Sendable {
    case unsafeLocation, unavailable, incompatibleSchema, invalidRecord, hostChanged, consumedAttempt, accessDisabled, capacityExceeded
}

public enum RemoteAccessChange: Sendable, Equatable {
    case revokedInbound(DeviceID)
    case forgotOutbound(DeviceID)
    case accessDisabled
}

/// SQLite is confined to lock. The independent admission barrier is installed before waiting
/// for SQLite, and checked again after reads. Callbacks only publish lifecycle work; the owner
/// must await gateway/grant cleanup using revokeInboundAndClose before claiming completion.
public final class RemoteAccessStore: TLSCurrentTrust, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private struct Admission {
        var denied: Set<DeviceID> = []
        var revisions: [DeviceID: UInt64] = [:]
        var revoking: [DeviceID: Int] = [:]
        var disabled = false
    }
    private let admission = Mutex(Admission())
    private let observers = Mutex<[UUID: AsyncStream<RemoteAccessChange>.Continuation]>([:])
    private let changed: @Sendable (RemoteAccessChange) -> Void
    private let directory: IngressDirectory
    private let file = "remote-access.sqlite"
    private let fileFD: Int32
    private let marker = "remote-access.enrolled"
    private let markerFD: Int32
    private var database: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let recordLimit = 4096

    public init(directory requested: URL, onChange: @escaping @Sendable (RemoteAccessChange) -> Void = { _ in }) throws {
        directory = try IngressDirectory(requested, create: true)
        changed = onChange
        // Reserve first enrollment durably before creating SQLite. A later missing or
        // zeroed database is a visible failure, never a new successful empty trust store.
        let created = openat(directory.fd, marker, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        let fresh = created >= 0
        if fresh { markerFD = created }
        else {
            guard errno == EEXIST else { throw RemoteAccessStoreError.unsafeLocation }
            markerFD = openat(directory.fd, marker, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        var markerInfo = stat()
        guard markerFD >= 0, fstat(markerFD, &markerInfo) == 0, markerInfo.st_mode & S_IFMT == S_IFREG,
              markerInfo.st_uid == geteuid(), markerInfo.st_mode & 0o7777 == 0o600,
              markerInfo.st_nlink == 1, markerInfo.st_size == 0, flock(markerFD, LOCK_EX) == 0 else {
            if markerFD >= 0 { close(markerFD) }; throw RemoteAccessStoreError.unsafeLocation
        }
        let lockedFD = markerFD
        var needsUnlock = true
        defer { if needsUnlock { flock(lockedFD, LOCK_UN) } }
        guard fsync(markerFD) == 0, fsync(directory.fd) == 0 else { needsUnlock = false; close(markerFD); throw RemoteAccessStoreError.unavailable }
        fileFD = openat(directory.fd, file, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (fresh ? O_CREAT | O_EXCL : 0), 0o600)
        guard fileFD >= 0 else { needsUnlock = false; close(markerFD); throw RemoteAccessStoreError.unsafeLocation }
        do { try validateFiles() } catch { close(fileFD); needsUnlock = false; close(markerFD); throw error }
        guard sqlite3_open_v2(directory.url.appendingPathComponent(file).path, &database,
                              SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }; database = nil; close(fileFD); needsUnlock = false; close(markerFD)
            throw RemoteAccessStoreError.unavailable
        }
        do {
            sqlite3_busy_timeout(database, 1000)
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
        } catch {
            sqlite3_close(database); database = nil; close(fileFD); needsUnlock = false; close(markerFD); throw error
        }
    }

    deinit { if let database { sqlite3_close(database) }; close(fileFD); close(markerFD) }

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
            let existing = try savedDevices().first { $0.id == invitation.deviceID }
            if let existing, existing.state == .paired { return existing }
            let value = try SavedDevice(deviceID: invitation.deviceID, confirmedHostID: existing?.confirmedHostID,
                                        label: existing?.label ?? "", endpoint: invitation.serviceEndpoint, state: .pending)
            try write(value); return value
        }
    }

    public func confirmPeer(_ id: DeviceID, hostID: UUID) throws {
        try locked {
            let saved = try requireSaved(id)
            if let previous = saved.confirmedHostID, previous != hostID { throw RemoteAccessStoreError.hostChanged }
            try write(SavedDevice(deviceID: id, confirmedHostID: hostID, label: saved.label, endpoint: saved.endpoint, state: .paired))
        }
    }
    public func updateEndpoint(_ id: DeviceID, endpoint: LANEndpoint) throws {
        try locked { try write(requireSaved(id).updatingEndpoint(endpoint)) }
    }
    public func setLabel(_ id: DeviceID, label: String) throws {
        try locked {
            let saved = try requireSaved(id)
            try write(SavedDevice(deviceID: id, confirmedHostID: saved.confirmedHostID, label: label, endpoint: saved.endpoint, state: saved.state))
        }
    }
    public func isTrustedInbound(_ id: DeviceID) throws -> Bool { try isCurrentlyTrusted(id) }
    public func isCurrentlyTrusted(_ deviceID: DeviceID) throws -> Bool {
        guard admission.withLock({ !$0.disabled && !$0.denied.contains(deviceID) }) else { return false }
        let trusted = try locked { try scalar("SELECT EXISTS(SELECT 1 FROM inbound WHERE id=? AND trusted=1)", [.text(deviceID.fingerprint)]) != 0 }
        return trusted && admission.withLock { !$0.disabled && !$0.denied.contains(deviceID) }
    }

    /// Only the local approval owner calls this with live TLS-bound evidence. A transaction
    /// consumes the attempt and grants one direction before any network acknowledgement.
    public func commitPairing(attemptID: UUID, peer: DeviceID, label: String) throws {
        guard label.utf8.count <= 256 else { throw RemoteAccessStoreError.invalidRecord }
        try locked {
            guard !admission.withLock({ $0.disabled || $0.revoking[peer, default: 0] > 0 }) else { throw RemoteAccessStoreError.accessDisabled }
            let revision = admission.withLock { $0.revisions[peer, default: 0] }
            try transaction {
                guard try scalar("SELECT EXISTS(SELECT 1 FROM consumed WHERE attempt=?)", [.text(attemptID.uuidString)]) == 0 else { throw RemoteAccessStoreError.consumedAttempt }
                try checkBounds()
                try requireCapacity(.consumed, key: attemptID.uuidString)
                try requireCapacity(.inbound, key: peer.fingerprint)
                try execute("INSERT INTO consumed(attempt,peer) VALUES(?,?)", [.text(attemptID.uuidString), .text(peer.fingerprint)])
                try execute("INSERT INTO inbound(id,label,trusted) VALUES(?,?,1) ON CONFLICT(id) DO UPDATE SET label=excluded.label,trusted=1", [.text(peer.fingerprint), .text(label)])
            }
            // A fresh locally approved invitation may restore a revoked key. A concurrent
            // revocation waits for lock, then persists denial after this transaction.
            admission.withLock { if $0.revisions[peer, default: 0] == revision && $0.revoking[peer, default: 0] == 0 { $0.denied.remove(peer) } }
        }
    }

    public func revokeInbound(_ id: DeviceID) throws {
        admission.withLock {
            $0.denied.insert(id); $0.revoking[id, default: 0] += 1; $0.revisions[id, default: 0] &+= 1
        }
        publish(.revokedInbound(id))
        defer {
            admission.withLock {
                $0.revoking[id, default: 0] -= 1
                if $0.revoking[id] == 0 { $0.revoking.removeValue(forKey: id) }
            }
        }
        do {
            try locked {
                try transaction {
                    try checkBounds()
                    try requireCapacity(.inbound, key: id.fingerprint)
                    try execute("INSERT INTO inbound(id,label,trusted) VALUES(?,'',0) ON CONFLICT(id) DO UPDATE SET trusted=0", [.text(id.fingerprint)])
                }
            }
        } catch {
            if error as? RemoteAccessStoreError != .capacityExceeded { disable() }
            throw error
        }
    }

    public func revokeInboundAndClose(_ id: DeviceID, cleanup: @Sendable (DeviceID) async -> Void) async throws {
        // Cleanup is awaited on both paths. Persistence failure keeps admission disabled.
        do { try revokeInbound(id) }
        catch { await cleanup(id); throw error }
        await cleanup(id)
    }
    public func forgetOutbound(_ id: DeviceID) throws {
        publish(.forgotOutbound(id))
        try locked { try execute("DELETE FROM outbound WHERE id=?", [.text(id.fingerprint)]) }
    }
    public func forgetOutboundAndClose(_ id: DeviceID, cleanup: @Sendable (DeviceID) async -> Void) async throws {
        do { try forgetOutbound(id) } catch { await cleanup(id); throw error }
        await cleanup(id)
    }
    public var isAccessDisabled: Bool { admission.withLock { $0.disabled } }
    private func disable() { admission.withLock { $0.disabled = true }; publish(.accessDisabled) }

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
        lock.lock(); defer { lock.unlock() }
        do { try validateFiles(); return try operation() }
        catch {
            if let error = error as? RemoteAccessStoreError,
               error == .hostChanged || error == .consumedAttempt || error == .accessDisabled || error == .capacityExceeded { throw error }
            disable(); throw error
        }
    }
    private func transaction(_ operation: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try operation(); try execute("COMMIT") }
        catch {
            // Preserve the primary failure; an unsuccessful rollback also fails closed.
            if (try? execute("ROLLBACK")) == nil { disable() }
            throw error
        }
    }
    private func validateFiles() throws {
        try directory.validateIdentity()
        var original = stat()
        var enrollment = stat()
        guard fstat(fileFD, &original) == 0, fstat(markerFD, &enrollment) == 0 else { throw RemoteAccessStoreError.unsafeLocation }
        for name in [file, marker, file + "-journal", file + "-wal", file + "-shm"] {
            let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if fd < 0, name != file, name != marker, errno == ENOENT { continue }
            guard fd >= 0 else { throw RemoteAccessStoreError.unsafeLocation }
            var info = stat()
            let safe = fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid()
                && info.st_mode & 0o7777 == 0o600 && info.st_nlink == 1
                && (name != file || (info.st_dev == original.st_dev && info.st_ino == original.st_ino))
                && (name != marker || (info.st_dev == enrollment.st_dev && info.st_ino == enrollment.st_ino && info.st_size == 0))
            close(fd)
            guard safe else { throw RemoteAccessStoreError.unsafeLocation }
        }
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
