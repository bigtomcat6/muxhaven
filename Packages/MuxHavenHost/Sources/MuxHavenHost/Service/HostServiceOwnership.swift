#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenIngress

/// Refusal reasons for the retirement-only original-lock acquisition. The
/// ordinary owner initializer keeps its existing creation behavior.
public enum HostServiceOwnershipError: Error, Equatable, Sendable {
    case missingOriginalLock
    case originalLockHeld
    case unsafeOriginalIdentity
}

/// Acquire before opening/reconciling a catalogue; a duplicate owner cannot alter live metadata.
public final class HostServiceOwnership: @unchecked Sendable {
    enum LockState: Equatable, Sendable {
        case available, held, unavailable
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    /// Deployment and lock inodes for one endpoint. Retirement proofs compare
    /// both the descriptor and the named entry so a replaced path is refused.
    public struct OriginalLockIdentity: Equatable, Sendable {
        fileprivate let directoryDevice: dev_t
        fileprivate let directoryInode: ino_t
        fileprivate let lockDevice: dev_t
        fileprivate let lockInode: ino_t
    }

    /// Narrow observation for the desktop retirement boundary. The per-build
    /// runtime lock is held by that exact Host instance while it owns the
    /// socket/directory; it is not a system-wide process inventory. `.available`
    /// is therefore only one part of unmapping evidence, never an end receipt.
    public enum ExecutionState: Equatable, Sendable {
        case idle, held, unknown
    }

    public static func executionState(paths: HostServicePaths) -> ExecutionState {
        switch lockState(paths: paths) {
        case .available: .idle
        case .held: .held
        case .unavailable: .unknown
        }
    }

    private struct Acquired {
        let directory: IngressDirectory
        let descriptor: Int32
        let directoryIdentity: FileIdentity
        let lockIdentity: FileIdentity
    }

    private enum Missing {
        /// No writer owns this location; skip it without creating anything.
        case skip
        /// The caller relies on this exact original lock; absence is a refusal.
        case refuse
    }

    let paths: HostServicePaths
    let directory: IngressDirectory
    private let descriptor: Int32
    private let directoryIdentity: FileIdentity
    private let lockIdentity: FileIdentity
    /// Pre-upgrade locations acquired before the primary lock. They stay held
    /// for this object's lifetime so an old writer cannot start beside the
    /// durable endpoint, and so an exit/retirement proof covers every location.
    private let compatibility: [HostServiceOwnership]
    private let lock = NSLock()
    private var listening = false

    /// Observation only: never creates the runtime directory or lock file and
    /// never removes/replaces an existing lock. A held flock is positive
    /// liveness evidence; an empty directory is not a claim either way.
    static func lockState(paths: HostServicePaths) -> LockState {
        guard FileManager.default.fileExists(atPath: paths.directory.path) else { return .available }
        do {
            let directory = try IngressDirectory(paths.directory, create: false)
            let descriptor = openat(directory.fd, "l", O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            if descriptor < 0 {
                return errno == ENOENT ? .available : .unavailable
            }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else {
                return .unavailable
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                return errno == EWOULDBLOCK || errno == EAGAIN ? .held : .unavailable
            }
            return .available
        } catch {
            return .unavailable
        }
    }

    /// The deployment and named lock inodes for an existing endpoint. `nil`
    /// means no directory or no lock entry exists, so there is nothing to prove.
    /// This never creates anything.
    public static func originalIdentity(paths: HostServicePaths) throws
        -> OriginalLockIdentity? {
        guard FileManager.default.fileExists(atPath: paths.directory.path) else { return nil }
        let directory: IngressDirectory
        do { directory = try IngressDirectory(paths.directory, create: false) }
        catch { throw HostServiceOwnershipError.unsafeOriginalIdentity }
        var directoryInfo = stat()
        guard fstat(directory.fd, &directoryInfo) == 0,
              directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == geteuid(),
              directoryInfo.st_mode & 0o7777 == 0o700 else {
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        var lockInfo = stat()
        guard fstatat(directory.fd, "l", &lockInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        guard lockInfo.st_mode & S_IFMT == S_IFREG,
              lockInfo.st_uid == geteuid(),
              lockInfo.st_mode & 0o7777 == 0o600 else {
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        return OriginalLockIdentity(
            directoryDevice: directoryInfo.st_dev, directoryInode: directoryInfo.st_ino,
            lockDevice: lockInfo.st_dev, lockInode: lockInfo.st_ino)
    }

    /// Whether the endpoint still carries exactly the identities captured
    /// before a stop. A replaced, missing or newly created lock is not idle
    /// evidence for the original generation.
    public static func matchesOriginalIdentity(
        paths: HostServicePaths, identity: OriginalLockIdentity?
    ) throws -> Bool {
        try originalIdentity(paths: paths) == identity
    }

    package static func waitForIdle(endpoints: HostServiceEndpoints,
                                    identities: [OriginalLockIdentity?],
                                    timeout: Duration) async throws {
        let paths = endpoints.all
        guard paths.count == identities.count else {
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            var anyHeld = false
            for (path, identity) in zip(paths, identities) {
                guard try matchesOriginalIdentity(paths: path, identity: identity) else {
                    throw HostServiceOwnershipError.unsafeOriginalIdentity
                }
                switch executionState(paths: path) {
                case .idle: continue
                case .unknown: throw HostServiceOwnershipError.unsafeOriginalIdentity
                case .held: anyHeld = true
                }
            }
            if !anyHeld { return }
            guard ContinuousClock.now < deadline else {
                throw HostServiceOwnershipError.originalLockHeld
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Acquire one endpoint's primary lock. The directory must already have
    /// been prepared by `HostServicePaths`; only the lock entry is created here.
    public convenience init(paths: HostServicePaths) throws {
        try self.init(paths: paths, companions: [])
    }

    /// Writer acquisition, in the pre-upgrade order: create/acquire every guard
    /// lock first, then the prepared primary. Both are non-blocking exclusive
    /// flocks held for this object's lifetime. A held endpoint or any failure
    /// releases every descriptor already opened.
    ///
    /// Known residual risk: a pre-upgrade writer that unlinks its temporary
    /// lock while still running keeps an unlinked inode. An unmodified old
    /// binary can then create a different inode; this pre-existing unlink
    /// bypass is not solved here. The catalogue sentinel remains its hard stop.
    public convenience init(paths: HostServicePaths,
                            companions: [HostServicePaths]) throws {
        var held: [HostServiceOwnership] = []
        do {
            for companion in companions {
                guard let acquired = try Self.open(
                    paths: companion, create: true, missing: .refuse) else {
                    throw StatusIngressError.unsafeDirectory
                }
                held.append(HostServiceOwnership(
                    paths: companion, acquired: acquired, compatibility: []))
            }
            guard let acquired = try Self.open(paths: paths, create: true,
                                              missing: .refuse) else {
                throw StatusIngressError.unsafeDirectory
            }
            self.init(paths: paths, acquired: acquired, compatibility: held)
        } catch HostServiceOwnershipError.originalLockHeld {
            throw StatusIngressError.socketExists
        } catch {
            // `held` releases on this path, which releases every companion lock.
            throw StatusIngressError.unsafeDirectory
        }
    }

    /// Retirement only: open the locks that the stopped owner already created.
    /// This never creates the directory or replaces an existing lock, and the
    /// returned instance holds every location until scope exit. A missing
    /// primary original lock is a refusal, never recreated to make proof.
    public static func acquireExistingForRetirement(paths: HostServicePaths) throws
        -> HostServiceOwnership {
        try acquireExistingForRetirement(endpoints: HostServiceEndpoints(
            primary: paths, companions: []))
    }

    public static func acquireExistingForRetirement(endpoints: HostServiceEndpoints) throws
        -> HostServiceOwnership {
        var held: [HostServiceOwnership] = []
        for companion in endpoints.companions {
            guard let acquired = try open(paths: companion, create: false, missing: .skip)
            else { continue }
            held.append(HostServiceOwnership(
                paths: companion, acquired: acquired, compatibility: []))
        }
        guard let acquired = try open(paths: endpoints.primary, create: false,
                                      missing: .refuse) else {
            throw HostServiceOwnershipError.missingOriginalLock
        }
        return HostServiceOwnership(paths: endpoints.primary, acquired: acquired,
                                    compatibility: held)
    }

    private init(paths: HostServicePaths, acquired: Acquired,
                 compatibility: [HostServiceOwnership]) {
        self.paths = paths
        directory = acquired.directory
        descriptor = acquired.descriptor
        directoryIdentity = acquired.directoryIdentity
        lockIdentity = acquired.lockIdentity
        self.compatibility = compatibility
    }

    /// Recheck every held descriptor, named lock entry and runtime directory
    /// path before each destructive step. A replaced pathname, recreated lock
    /// file or unlinked companion lock no longer matches the acquired identity,
    /// so the operation refuses instead of manufacturing proof.
    public func validateOriginalIdentity() throws {
        try Self.validate(paths: paths, acquired: Acquired(
            directory: directory, descriptor: descriptor,
            directoryIdentity: directoryIdentity, lockIdentity: lockIdentity))
        for companion in compatibility { try companion.validateOriginalIdentity() }
    }

    private static func validate(paths: HostServicePaths,
                                 acquired: Acquired) throws {
        var descriptorInfo = stat()
        guard fstat(acquired.descriptor, &descriptorInfo) == 0,
              FileIdentity(descriptorInfo) == acquired.lockIdentity,
              descriptorInfo.st_mode & S_IFMT == S_IFREG,
              descriptorInfo.st_uid == geteuid(),
              descriptorInfo.st_mode & 0o7777 == 0o600 else {
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        var namedInfo = stat()
        guard fstatat(acquired.directory.fd, "l", &namedInfo, AT_SYMLINK_NOFOLLOW) == 0,
              FileIdentity(namedInfo) == acquired.lockIdentity,
              namedInfo.st_mode & S_IFMT == S_IFREG,
              namedInfo.st_uid == geteuid(),
              namedInfo.st_mode & 0o7777 == 0o600 else {
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        var pathInfo = stat()
        guard lstat(paths.directory.path, &pathInfo) == 0,
              FileIdentity(pathInfo) == acquired.directoryIdentity,
              pathInfo.st_mode & S_IFMT == S_IFDIR,
              pathInfo.st_uid == geteuid(),
              pathInfo.st_mode & 0o7777 == 0o700 else {
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        // We already own the lock; re-flocking on the same descriptor proves the
        // descriptor still names the flock object rather than a replacement.
        guard flock(acquired.descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw HostServiceOwnershipError.originalLockHeld
        }
    }

    deinit {
        // A concurrent PTY fork may still hold an alias until exec; ownership
        // ends here, not when that unrelated alias eventually closes.
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    func claimListener() throws {
        try lock.withLock {
            guard !listening else { throw StatusIngressError.socketExists }
            listening = true
        }
    }

    private static func open(paths: HostServicePaths, create: Bool,
                             missing: Missing) throws -> Acquired? {
        guard FileManager.default.fileExists(atPath: paths.directory.path) else {
            if create { throw HostServiceOwnershipError.unsafeOriginalIdentity }
            switch missing {
            case .skip: return nil
            case .refuse: throw HostServiceOwnershipError.missingOriginalLock
            }
        }
        let directory: IngressDirectory
        do { directory = try IngressDirectory(paths.directory, create: false) }
        catch { throw HostServiceOwnershipError.unsafeOriginalIdentity }
        var directoryInfo = stat()
        guard fstat(directory.fd, &directoryInfo) == 0,
              directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == geteuid(),
              directoryInfo.st_mode & 0o7777 == 0o700 else {
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        let descriptor = openat(directory.fd, "l",
                                O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0),
                                0o600)
        guard descriptor >= 0 else {
            if errno == ENOENT, !create {
                switch missing {
                case .skip: return nil
                case .refuse: throw HostServiceOwnershipError.missingOriginalLock
                }
            }
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        var lockInfo = stat()
        guard fstat(descriptor, &lockInfo) == 0,
              lockInfo.st_mode & S_IFMT == S_IFREG,
              lockInfo.st_uid == geteuid(),
              lockInfo.st_mode & 0o7777 == 0o600 else {
            close(descriptor)
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw HostServiceOwnershipError.originalLockHeld
            }
            throw HostServiceOwnershipError.unsafeOriginalIdentity
        }
        return Acquired(directory: directory, descriptor: descriptor,
                        directoryIdentity: FileIdentity(directoryInfo),
                        lockIdentity: FileIdentity(lockInfo))
    }
}
#endif
