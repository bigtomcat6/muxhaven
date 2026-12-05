#if canImport(Darwin)
import Foundation
import Darwin
import MuxHavenCore
import MuxHavenIngress

/// The endpoint this operation treats as its source, plus every other
/// pre-upgrade location that could still hold a writer of the same identity.
/// `primary` is the one the operation pins for inspect/stop/adoption; companions
/// only broaden the ownership/exit proof.
public struct HostServiceEndpoints: Sendable {
    public let primary: HostServicePaths
    public let companions: [HostServicePaths]

    public init(primary: HostServicePaths, companions: [HostServicePaths]) {
        self.primary = primary
        self.companions = companions
    }

    public var all: [HostServicePaths] { [primary] + companions }
}

public struct HostServicePaths: Sendable {
    public let namespace: String
    public let directory: URL
    public var socket: URL { directory.appendingPathComponent("c") }

    let managedBuild: HostBuildKey?

    /// `confstr` names the per-user cache folder: it is not removed by the
    /// temporary-directory cleaner, only during safe boot. TMPDIR is unsuitable
    /// because dirhelper removes stale entries daily; `~/Library/Caches` and the
    /// user folder have no equivalent lifetime guarantee.
    public static func cacheRoot() throws -> URL {
        var buffer = [CChar](repeating: 0, count: 4_096)
        let size = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        guard size > 1, size <= buffer.count else {
            throw StatusIngressError.unsafeDirectory
        }
        let path = String(cString: buffer)
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw StatusIngressError.unsafeDirectory
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Canonical durable base used by both descriptors and path-only checks.
    public static func runtimeBaseURL(cacheRoot: URL? = nil) throws -> URL {
        let root = try cacheRoot ?? Self.cacheRoot()
        return root.resolvingSymlinksInPath()
            .appendingPathComponent("mh", isDirectory: true)
    }

    /// Prepare only this application's private subdirectory; the system cache
    /// folder itself is validated but never created or chmodded here.
    public static func runtimeBase(cacheRoot: URL? = nil) throws -> URL {
        try PrivateRuntimeDirectory.prepare(at: try runtimeBaseURL(cacheRoot: cacheRoot))
    }

    public init(namespace: String, base: URL? = nil) throws {
        try Self.validate(namespace: namespace)
        self.namespace = namespace
        managedBuild = nil
        let base = try base ?? Self.runtimeBase()
        let requested = base.appendingPathComponent(Self.directoryName(namespace))
        // Validate the canonical final socket before creating anything, so an
        // over-capacity path fails closed and never falls back to TMP.
        try Self.validateSocketPath(requested.appendingPathComponent("c"))
        directory = try PrivateRuntimeDirectory.prepare(at: requested)
        try Self.validateSocketPath(socket)
    }

    private init(namespace: String, preparedDirectory: URL, managedBuild: HostBuildKey? = nil) throws {
        self.namespace = namespace
        self.directory = preparedDirectory
        self.managedBuild = managedBuild
        try Self.validateSocketPath(socket)
    }

    /// Resolves an already-provisioned launch-scoped endpoint from its exact
    /// socket path. The directory must be a private owner-only runtime
    /// directory and the socket must be its `c` entry; nothing is created,
    /// replaced or resolved from a namespace or ambient Host location.
    public init(agentSocket: URL) throws(StatusIngressError) {
        guard agentSocket.isFileURL, agentSocket.path.hasPrefix("/"),
              !agentSocket.path.utf8.contains(0),
              agentSocket.lastPathComponent == "c" else {
            throw .unsafeDirectory
        }
        let directory = try IngressDirectory(
            agentSocket.deletingLastPathComponent(), create: false)
        self.namespace = "agent-helper"
        self.directory = directory.url
        self.managedBuild = nil
        do { try Self.validateSocketPath(socket) }
        catch { throw .socketPathTooLong }
    }

    /// Paths for one managed namespace/build runtime.
    public static func managed(namespace: String, build: HostBuildKey,
                               base: URL? = nil) throws -> HostServicePaths {
        try validate(namespace: namespace)
        let base = try base ?? runtimeBase()
        let requested = base.appendingPathComponent(
            directoryName(namespace + "/" + build.rawValue))
        try validateSocketPath(requested.appendingPathComponent("c"))
        let directory = try PrivateRuntimeDirectory.prepare(at: requested)
        return try HostServicePaths(namespace: namespace, preparedDirectory: directory, managedBuild: build)
    }

    /// Resolve an endpoint left by a pre-upgrade Host in the old temporary
    /// location. Never creates or replaces the directory.
    public static func existing(
        namespace: String,
        base: URL = FileManager.default.temporaryDirectory) throws -> HostServicePaths? {
        try validate(namespace: namespace)
        guard let directory = try existingDirectory(
            base.appendingPathComponent(directoryName(namespace))) else { return nil }
        return try HostServicePaths(namespace: namespace, preparedDirectory: directory)
    }

    /// Every existing endpoint for this identity, in preference order: the
    /// durable location first, the pre-upgrade temporary location as a
    /// companion. `nil` when neither exists.
    public static func existingEndpoints(
        namespace: String,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        cacheRoot: URL? = nil) throws -> HostServiceEndpoints? {
        try validate(namespace: namespace)
        let primaryBase = try runtimeBaseURL(cacheRoot: cacheRoot)
        let durable = try existingDirectory(
            primaryBase.appendingPathComponent(directoryName(namespace)))
        let temporary = try existingDirectory(
            temporaryBase.appendingPathComponent(directoryName(namespace)))
        guard durable != nil || temporary != nil else { return nil }
        let primary = try HostServicePaths(
            namespace: namespace,
            preparedDirectory: durable ?? primaryBase.appendingPathComponent(
                directoryName(namespace)))
        let companions = try temporary.map {
            [try HostServicePaths(namespace: namespace, preparedDirectory: $0)]
        } ?? []
        return HostServiceEndpoints(primary: primary, companions: companions)
    }

    /// The endpoint this operation must use. A held durable endpoint wins even
    /// before it has listened; a held temporary Host is used only while the
    /// durable endpoint is idle. An unreadable location is never treated as
    /// idle and never falls back to the other location.
    public static func active(_ endpoints: HostServiceEndpoints) throws -> HostServicePaths {
        switch HostServiceOwnership.executionState(paths: endpoints.primary) {
        case .held:
            return endpoints.primary
        case .unknown:
            throw StatusIngressError.unsafeDirectory
        case .idle:
            for companion in endpoints.companions {
                switch HostServiceOwnership.executionState(paths: companion) {
                case .held:
                    return companion
                case .unknown:
                    throw StatusIngressError.unsafeDirectory
                case .idle:
                    continue
                }
            }
            return endpoints.primary
        }
    }

    /// A live pre-upgrade Host still owns the catalogue through its lock in the
    /// old temporary location. Resolve the actual source first; the durable
    /// path is used once that lock is released.
    public static func current(
        namespace: String,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        cacheRoot: URL? = nil) throws -> HostServicePaths {
        if let endpoints = try existingEndpoints(
            namespace: namespace, temporaryBase: temporaryBase, cacheRoot: cacheRoot) {
            let selected = try active(endpoints)
            if selected.directory != endpoints.primary.directory { return selected }
            if try existingDirectory(selected.directory) != nil { return selected }
            // The idle legacy endpoint can select a not-yet-created durable
            // directory. Prepare it before a connect checks for a missing socket.
        }
        return try HostServicePaths(
            namespace: namespace, base: runtimeBase(cacheRoot: cacheRoot))
    }

    /// Resolve an existing managed runtime path without creating or replacing
    /// the directory. Retirement uses this so a missing original lock is not
    /// disguised by path preparation; the caller's ownership acquisition still
    /// validates the private directory and lock identity.
    public static func managedExisting(namespace: String, build: HostBuildKey,
                                       base: URL = FileManager.default.temporaryDirectory)
        throws -> HostServicePaths? {
        try validate(namespace: namespace)
        guard let directory = try existingDirectory(
            base.appendingPathComponent(
                directoryName(namespace + "/" + build.rawValue))) else { return nil }
        return try HostServicePaths(namespace: namespace, preparedDirectory: directory, managedBuild: build)
    }

    /// Existing managed endpoints in preference order, without creating either.
    /// A pre-upgrade runtime that only ever ran in the temporary location
    /// resolves there; a durable one resolves at the durable location.
    public static func managedExistingEndpoints(
        namespace: String, build: HostBuildKey,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        cacheRoot: URL? = nil) throws -> HostServiceEndpoints? {
        try validate(namespace: namespace)
        let primaryBase = try runtimeBaseURL(cacheRoot: cacheRoot)
        let durable = try existingDirectory(
            primaryBase.appendingPathComponent(directoryName(namespace + "/" + build.rawValue)))
        let temporary = try existingDirectory(
            temporaryBase.appendingPathComponent(
                directoryName(namespace + "/" + build.rawValue)))
        guard let existingPrimary = durable ?? temporary else { return nil }
        let primary = try HostServicePaths(
            namespace: namespace, preparedDirectory: existingPrimary, managedBuild: build)
        // Only a second existing location is a companion; a pre-upgrade runtime
        // that never ran durably resolves as the primary so retirement can hold
        // its original lock without creating a durable one.
        let companions = try (durable != nil && temporary != nil ? temporary : nil).map {
            [try HostServicePaths(namespace: namespace, preparedDirectory: $0, managedBuild: build)]
        } ?? []
        return HostServiceEndpoints(primary: primary, companions: companions)
    }

    public static func currentManaged(
        namespace: String, build: HostBuildKey,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        cacheRoot: URL? = nil) throws -> HostServicePaths {
        if let endpoints = try managedExistingEndpoints(
            namespace: namespace, build: build,
            temporaryBase: temporaryBase, cacheRoot: cacheRoot) {
            return try active(endpoints)
        }
        return try managed(
            namespace: namespace, build: build,
            base: runtimeBase(cacheRoot: cacheRoot))
    }

    /// Writer startup prepares both locations. Even a clean install must guard
    /// the exact lock a pre-upgrade binary would create on its next launch.
    public static func managedEndpoints(
        namespace: String, build: HostBuildKey,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        cacheRoot: URL? = nil) throws -> HostServiceEndpoints {
        let primary = try managed(
            namespace: namespace, build: build,
            base: runtimeBase(cacheRoot: cacheRoot))
        let companions = [try managed(namespace: namespace, build: build,
                                       base: temporaryBase)]
        return HostServiceEndpoints(primary: primary, companions: companions)
    }

    public static func endpoints(
        namespace: String,
        temporaryBase: URL = FileManager.default.temporaryDirectory,
        cacheRoot: URL? = nil) throws -> HostServiceEndpoints {
        let primary = try HostServicePaths(
            namespace: namespace, base: runtimeBase(cacheRoot: cacheRoot))
        let companions = [try HostServicePaths(namespace: namespace, base: temporaryBase)]
        return HostServiceEndpoints(primary: primary, companions: companions)
    }

    private static func existingDirectory(_ url: URL) throws -> URL? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw StatusIngressError.unsafeDirectory
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw StatusIngressError.unsafeDirectory
        }
        // Canonicalize through the validated descriptor so a /var alias cannot
        // change the byte length checked against sun_path.
        do { return try IngressDirectory(url, create: false).url }
        catch { throw StatusIngressError.unsafeDirectory }
    }

    static func validateSocketPath(_ url: URL) throws {
        let bytes = url.path.utf8.count + 1
        guard bytes <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw StatusIngressError.socketPathTooLong
        }
    }

    public static func managedCatalogueDirectory(namespace: String, build: HostBuildKey) throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return try managedCatalogueDirectory(namespace: namespace, build: build, base: support)
    }

    public static func managedCatalogueDirectory(namespace: String, build: HostBuildKey, base: URL) throws -> URL {
        // An invalid namespace is caller error, not storage failure. Keep its
        // unsafeDirectory classification before mapping preparation failures.
        try validate(namespace: namespace)
        do {
            let namespaced = try managedHostDirectory(namespace: namespace, base: base)
            let keyed = try PrivateRuntimeDirectory.prepare(at: namespaced.appendingPathComponent(build.rawValue))
            return try PrivateRuntimeDirectory.prepare(at: keyed.appendingPathComponent("Catalogue"))
        } catch {
            throw HostLifecycleIssue.storageUnavailable
        }
    }

    /// Private per-namespace directory shared by managed builds for discovery,
    /// routing and capacity state. Staged runtime bundles stay under the separate
    /// immutable `Runtimes/<key>` tree.
    public static func managedHostDirectory(namespace: String) throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return try managedHostDirectory(namespace: namespace, base: support)
    }

    public static func managedHostDirectory(namespace: String, base: URL) throws -> URL {
        try validate(namespace: namespace)
        let root = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("MuxHaven"))
        let hosts = try PrivateRuntimeDirectory.prepare(at: root.appendingPathComponent("Hosts"))
        return try PrivateRuntimeDirectory.prepare(at: hosts.appendingPathComponent(namespace))
    }

    public static func catalogueDirectory(namespace: String) throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return try catalogueDirectory(namespace: namespace, base: support)
    }

    public static func catalogueDirectory(namespace: String, base: URL) throws -> URL {
        try validate(namespace: namespace)
        let root = try PrivateRuntimeDirectory.prepare(at: base.appendingPathComponent("MuxHaven"))
        if namespace == "org.muxhaven.local.app" {
            return try PrivateRuntimeDirectory.prepare(at: root.appendingPathComponent("Sessions"))
        }
        let instances = try PrivateRuntimeDirectory.prepare(at: root.appendingPathComponent("Instances"))
        return try PrivateRuntimeDirectory.prepare(at: instances.appendingPathComponent(namespace))
    }

    private static func validate(namespace: String) throws {
        // "." and ".." are path syntax rather than names; accepting them would
        // resolve a namespace to its parent or the shared root.
        guard !namespace.isEmpty, namespace != ".", namespace != "..",
              namespace.utf8.count <= 150,
              namespace.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)
              }) else {
            throw StatusIngressError.unsafeDirectory
        }
    }

    private static func directoryName(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return "mh-" + String(hash, radix: 16)
    }
}

func hostSocketAddress(_ url: URL) throws -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(url.path.utf8CString)
    try HostServicePaths.validateSocketPath(url)
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw StatusIngressError.socketPathTooLong }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in raw.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    return address
}

func hostPeerIsOwner(_ fd: Int32) -> Bool {
    var uid: uid_t = 0, gid: gid_t = 0
    return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
}

/// Positive evidence from a validated Unix endpoint, not an RPC or start refusal.
enum HostEndpointUnavailable: Error, Equatable {
    case missingSocket, connectionRefused
}

/// Owns its descriptor until both read and write work have released the connection.
final class HostSocketConnection: @unchecked Sendable {
    let id = UUID()
    private let descriptor: Int32
    private let maxReceived: Int
    private let failureRole: HostFailureDiagnostics.Role
    private let lock = NSLock()
    private let writes = DispatchQueue(label: "MuxHaven.ipc.write")
    private var closed = false
    private var queued = 0
    private var queuedSnapshots = 0
    private var onFrame: (@Sendable (Data) -> Void)?
    private var onClose: (@Sendable () -> Void)?

    init(descriptor: Int32, maxReceived: Int, failureRole: HostFailureDiagnostics.Role = .host) {
        self.descriptor = descriptor; self.maxReceived = maxReceived; self.failureRole = failureRole
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    deinit { Darwin.close(descriptor) }
    var isClosed: Bool { lock.withLock { closed } }

    func start(onFrame: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {
        lock.withLock { self.onFrame = onFrame; self.onClose = onClose }
        Thread.detachNewThread { [self] in
            while !isClosed {
                guard let header = readExactly(4) else { break }
                let count = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
                guard count > 0, count <= maxReceived else {
                    HostFailureDiagnostics.record("socket.frameSize", role: failureRole, connection: id)
                    break
                }
                guard let frame = readExactly(count) else { break }
                lock.withLock { self.onFrame }?(frame)
            }
            close()
        }
    }

    func send<T: Encodable>(_ value: T, snapshot: Bool = false, completion: (@Sendable (Bool) -> Void)? = nil) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 67_108_864 else { close(failure: "socket.messageTooLarge"); throw StatusIngressError.messageTooLarge }
        let accepted = lock.withLock {
            guard !closed else { return false }
            if data.count > 1_048_576 {
                guard snapshot, queuedSnapshots + data.count <= 67_108_864 else { return false }
                queuedSnapshots += data.count
            } else {
                guard queued + data.count <= 1_048_576 else { return false }
                queued += data.count
            }
            return true
        }
        guard accepted else { close(failure: "socket.sendRejected"); throw StatusIngressError.messageTooLarge }
        writes.async { [self] in
            defer {
                lock.withLock {
                    if data.count > 1_048_576 { queuedSnapshots -= data.count } else { queued -= data.count }
                }
            }
            guard !isClosed else { completion?(false); return }
            var size = UInt32(data.count).bigEndian
            let header = Data(bytes: &size, count: 4)
            let sent = writeAll(header) && writeAll(data)
            completion?(sent)
            if !sent { close(failure: "socket.writeFailed") }
        }
    }

    func close(failure: StaticString? = nil) {
        let callback: (@Sendable () -> Void)? = lock.withLock {
            guard !closed else { return nil }
            if let failure { HostFailureDiagnostics.record(failure, role: failureRole, connection: id) }
            closed = true
            _ = shutdown(descriptor, SHUT_RDWR)
            let callback = onClose
            onFrame = nil; onClose = nil
            return callback
        }
        callback?()
    }

    private func readExactly(_ count: Int) -> Data? {
        var result = Data(); result.reserveCapacity(count)
        var buffer = [UInt8](repeating: 0, count: min(count, 65_536))
        while result.count < count, !isClosed {
            let received = recv(descriptor, &buffer, min(buffer.count, count - result.count), 0)
            if received > 0 { result.append(contentsOf: buffer.prefix(received)) }
            else if received < 0 && errno == EINTR { continue }
            else { return nil }
        }
        return result.count == count ? result : nil
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count, !isClosed {
                let count = Darwin.send(descriptor, base.advanced(by: offset), min(65_536, raw.count - offset), 0)
                if count > 0 { offset += count }
                else if count < 0 && errno == EINTR { continue }
                else { return false }
            }
            return offset == raw.count
        }
    }

    static func connect(paths: HostServicePaths) throws -> HostSocketConnection {
        let directory = try IngressDirectory(paths.directory, create: false)
        var info = stat()
        guard fstatat(directory.fd, "c", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { throw HostEndpointUnavailable.missingSocket }
            throw StatusIngressError.unsafeDirectory
        }
        guard info.st_mode & S_IFMT == S_IFSOCK,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600 else { throw StatusIngressError.unsafeDirectory }
        var address = try hostSocketAddress(paths.socket)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw StatusIngressError.socketFailure(errno) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(descriptor)
            if code == ECONNREFUSED,
               let current = directory.socketInfo("c"),
               current.st_dev == info.st_dev, current.st_ino == info.st_ino,
               current.st_uid == info.st_uid, current.st_mode == info.st_mode {
                throw HostEndpointUnavailable.connectionRefused
            }
            throw StatusIngressError.socketFailure(code)
        }
        guard hostPeerIsOwner(descriptor) else {
            Darwin.close(descriptor)
            throw HostLifecycleIssue.wrongOwner
        }
        return HostSocketConnection(descriptor: descriptor, maxReceived: 67_108_864, failureRole: .client)
    }
}
#endif
