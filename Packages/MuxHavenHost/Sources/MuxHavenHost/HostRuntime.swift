import Foundation
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
#endif

public struct HostConfiguration: Sendable {
    public var hookExecutable: URL?
    public var shellIntegration: Bool
    public var runtimeBase: URL
    /// The messaging listener is separately owned. The Host still reserves a
    /// dedicated private socket path and launch credentials only when this is on.
    public var agentMessaging: Bool
    /// Operator opt-in for peer answers to pending Claude/OpenCode prompts. This
    /// is fixed for the Host process; there is no agent-socket setter. See
    /// `AgentMessagingOperatorPolicy` for the launch mechanism.
    public var agentMessagingPeerAnswers: Bool

    public init(hookExecutable: URL? = nil, shellIntegration: Bool = false,
                agentMessaging: Bool = false, agentMessagingPeerAnswers: Bool = false,
                runtimeBase: URL = FileManager.default.temporaryDirectory) {
        self.hookExecutable = hookExecutable
        self.shellIntegration = shellIntegration
        self.agentMessaging = agentMessaging
        self.agentMessagingPeerAnswers = agentMessagingPeerAnswers
        self.runtimeBase = runtimeBase
    }

    public init(preferences: Preferences, hookExecutable: URL?,
                runtimeBase: URL = FileManager.default.temporaryDirectory) {
        self.init(hookExecutable: hookExecutable,
                  shellIntegration: preferences.shellIntegration && hookExecutable.map(ZshIntegration.validHook) == true,
                  agentMessaging: false,
                  agentMessagingPeerAnswers: false,
                  runtimeBase: runtimeBase)
    }
}

/// The lock protects directory handles and lifetime; cleanup never follows a replaced pathname.
final class HostRuntime: @unchecked Sendable {
    let root: URL
    let controlSocket: URL
    let generation: UUID
    let openCodeServiceSocket: URL
    /// Dedicated local agent-messaging socket. Its listener is launch-owned and
    /// separate from the Host RPC, remote and observe endpoints.
    let agentMessagingSocket: URL
    let socket: URL
    let zshDirectory: URL
    let hookExecutable: URL?
    private let lock = NSLock()
    private var removed = false
    #if canImport(Darwin)
    private let directory: IngressDirectory
    private let zsh: IngressDirectory
    private let parent: Int32
    private var terminals: [TerminalSessionID: IngressDirectory] = [:]
    private var authorizations: [TerminalSessionID: OpenCodeServiceAuthorization] = [:]
    private var terminalOwners: [TerminalSessionID: OpenCodeServiceClientIdentity] = [:]
    private var ownerWaiters: [TerminalSessionID: [UUID: CheckedContinuation<OpenCodeServiceClientIdentity, any Error>]] = [:]
    #endif

    init(configuration: HostConfiguration, generation: UUID = UUID()) throws {
        self.generation = generation
        let base = configuration.runtimeBase
        guard base.isFileURL, base.host == nil || base.host == "" || base.host == "localhost",
              !base.path.utf8.contains(0), !base.absoluteString.contains("%00") else {
            throw StatusIngressError.unsafeDirectory
        }
        // Keep every runtime socket within the actual sun_path capacity of the
        // durable cache base; 64 random bits distinguish concurrent runtimes.
        let instance = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        let requestedRoot = base.appendingPathComponent("MuxHaven-\(instance)")
        for name in ["s", "b", "g", "a"] {
            try HostServicePaths.validateSocketPath(
                requestedRoot.appendingPathComponent(name))
        }
        let root = try PrivateRuntimeDirectory.prepare(at: requestedRoot)
        self.root = root
        socket = root.appendingPathComponent("s")
        controlSocket = root.appendingPathComponent("b")
        openCodeServiceSocket = root.appendingPathComponent("g")
        agentMessagingSocket = root.appendingPathComponent("a")
        zshDirectory = root.appendingPathComponent("zsh", isDirectory: true)
        #if canImport(Darwin)
        let directory = try IngressDirectory(root, create: false)
        let parent = openat(directory.fd, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw StatusIngressError.unsafeDirectory }
        do {
            zsh = try IngressDirectory(zshDirectory, create: true)
        } catch {
            Self.removeEntry(root.lastPathComponent, from: parent, owned: directory.fd)
            close(parent)
            throw error
        }
        self.directory = directory
        self.parent = parent
        #endif
        if configuration.shellIntegration, let hook = configuration.hookExecutable, ZshIntegration.validHook(hook),
           (try? ZshIntegration.install(in: zshDirectory)) != nil {
            hookExecutable = hook
        } else { hookExecutable = nil }
    }

    deinit {
        removeAll()
        #if canImport(Darwin)
        close(parent)
        #endif
    }

    func terminalDirectory(_ id: TerminalSessionID) throws -> URL {
        try lock.withLock {
            guard !removed else { throw StatusIngressError.unsafeDirectory }
            #if canImport(Darwin)
            let current = try IngressDirectory(root, create: false)
            guard Self.sameDirectory(current.fd, directory.fd) else { throw StatusIngressError.unsafeDirectory }
            let name = id.rawValue.uuidString
            let url = root.appendingPathComponent(name, isDirectory: true)
            if let existing = terminals[id] {
                let current = try IngressDirectory(url, create: false)
                guard Self.sameDirectory(current.fd, existing.fd) else { throw StatusIngressError.unsafeDirectory }
                return existing.url
            }
            // Do not adopt a pre-existing directory, even one owned by this user.
            guard mkdirat(directory.fd, name, 0o700) == 0 else { throw StatusIngressError.unsafeDirectory }
            let terminal = try IngressDirectory(url, create: false)
            let authorization = OpenCodeServiceAuthorization(hostGeneration: generation, token: UUID())
            do {
                try terminal.writePrivateFile(.init(url: url.appendingPathComponent("opencode-service-auth.json"),
                    contents: JSONEncoder().encode(authorization)), until: .now + .milliseconds(250))
            } catch {
                Self.removeEntry(name, from: directory.fd, owned: terminal.fd)
                throw error
            }
            terminals[id] = terminal; authorizations[id] = authorization
            return terminal.url
            #else
            throw StatusIngressError.unsupportedPlatform
            #endif
        }
    }

    func removeTerminal(_ id: TerminalSessionID) {
        #if canImport(Darwin)
        let pending = lock.withLock { () -> [CheckedContinuation<OpenCodeServiceClientIdentity, any Error>] in
            authorizations.removeValue(forKey: id); terminalOwners.removeValue(forKey: id)
            return Array(ownerWaiters.removeValue(forKey: id)?.values ?? [:].values)
        }
        for waiter in pending { waiter.resume(throwing: OpenCodeServiceError.cancelled) }
        lock.withLock {
            guard !removed, let terminal = terminals[id] else { return }
            if Self.removeEntry(id.rawValue.uuidString, from: directory.fd, owned: terminal.fd) {
                terminals.removeValue(forKey: id)
            } else { Self.logCleanupFailure() }
        }
        #else
        _ = id
        #endif
    }

    func removeAll() {
        #if canImport(Darwin)
        let pending = lock.withLock { () -> [CheckedContinuation<OpenCodeServiceClientIdentity, any Error>] in
            let pending = ownerWaiters.values.flatMap { $0.values }
            ownerWaiters.removeAll(); authorizations.removeAll(); terminalOwners.removeAll()
            return pending
        }
        for waiter in pending { waiter.resume(throwing: OpenCodeServiceError.cancelled) }
        #endif
        lock.withLock {
            guard !removed else { return }
            removed = true
            #if canImport(Darwin)
            var succeeded = true
            for (id, terminal) in terminals {
                if !Self.removeEntry(id.rawValue.uuidString, from: directory.fd, owned: terminal.fd) { succeeded = false }
            }
            if !Self.removeEntry("zsh", from: directory.fd, owned: zsh.fd) { succeeded = false }
            if succeeded { succeeded = Self.removeEntry(root.lastPathComponent, from: parent, owned: directory.fd) }
            terminals.removeAll()
            if !succeeded { Self.logCleanupFailure() }
            #endif
        }
    }

    #if canImport(Darwin)
    func registerTerminalOwner(_ id: TerminalSessionID, pid: Int32) throws {
        let identity = try OpenCodeClientProcess.identity(of: pid)
        let pending = try lock.withLock { () -> [CheckedContinuation<OpenCodeServiceClientIdentity, any Error>] in
            guard !removed, terminals[id] != nil, authorizations[id] != nil else { throw OpenCodeServiceError.invalidRequest }
            terminalOwners[id] = identity
            return Array(ownerWaiters.removeValue(forKey: id)?.values ?? [:].values)
        }
        for waiter in pending { waiter.resume(returning: identity) }
    }

    func authorizeServiceLaunch(_ acquire: OpenCodeServiceAcquire, peer: OpenCodeServiceClientIdentity) async throws -> OpenCodeRuntime {
        let directory = try lock.withLock { () -> IngressDirectory in
            guard !removed, acquire.hostGeneration == generation,
                  authorizations[acquire.launch.terminalID]?.token == acquire.authorization,
                  let directory = terminals[acquire.launch.terminalID] else { throw OpenCodeServiceError.invalidRequest }
            return directory
        }
        let owner = try await terminalOwner(acquire.launch.terminalID)
        guard OpenCodeClientProcess.isDescendant(peer, of: owner) else { throw OpenCodeServiceError.invalidRequest }
        let runtime = try OpenCodeExecution.read(bridge: acquire.launch.bridgeID, directory: directory, until: .now + .milliseconds(250))
        guard runtime.executable.path == acquire.executablePath, runtime.version == acquire.reportedVersion,
              runtime.profile?.isV2 == true, OpenCodeClientProcess.isDescendant(peer, of: owner) else { throw OpenCodeServiceError.invalidRequest }
        return runtime
    }

    private func terminalOwner(_ id: TerminalSessionID) async throws -> OpenCodeServiceClientIdentity {
        try await withCheckedThrowingContinuation { continuation in
            let token = UUID()
            let immediate = lock.withLock { () -> Result<OpenCodeServiceClientIdentity, any Error>? in
                guard !removed, authorizations[id] != nil else { return .failure(OpenCodeServiceError.invalidRequest) }
                if let owner = terminalOwners[id] { return .success(owner) }
                ownerWaiters[id, default: [:]][token] = continuation
                return nil
            }
            if let immediate { continuation.resume(with: immediate); return }
            // A helper can connect immediately after fork, before the parent publishes shellPid.
            // Wait for that one publication; never block the terminal's queue or poll the process tree.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { [self] in
                let pending = lock.withLock { ownerWaiters[id]?.removeValue(forKey: token) }
                pending?.resume(throwing: OpenCodeServiceError.unavailable)
            }
        }
    }

    private static func sameIdentity(_ one: stat, _ two: stat) -> Bool {
        one.st_dev == two.st_dev && one.st_ino == two.st_ino && one.st_uid == two.st_uid
            && one.st_mode & S_IFMT == two.st_mode & S_IFMT
    }

    private static func sameDirectory(_ one: Int32, _ two: Int32) -> Bool {
        var a = stat(), b = stat()
        return fstat(one, &a) == 0 && fstat(two, &b) == 0 && sameIdentity(a, b)
    }

    /// Enumerate through pinned descriptors; unlink links themselves, never their targets.
    @discardableResult
    private static func removeEntry(_ name: String, from parent: Int32, owned: Int32? = nil) -> Bool {
        var before = stat()
        guard fstatat(parent, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard before.st_uid == geteuid() else { return false }
        if let owned {
            var identity = stat()
            guard fstat(owned, &identity) == 0, sameIdentity(before, identity) else { return false }
        }
        let isDirectory = before.st_mode & S_IFMT == S_IFDIR
        if isDirectory {
            guard before.st_mode & 0o7777 == 0o700 else { return false }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, sameIdentity(before, opened) else { return false }
            let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard duplicate >= 0 else { return false }
            guard let entries = fdopendir(duplicate) else { close(duplicate); return false }
            defer { closedir(entries) }
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    if errno != 0 { return false }
                    break
                }
                let child = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                if child != ".", child != "..", !removeEntry(child, from: fd) { return false }
            }
        }
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0, sameIdentity(before, current) else { return false }
        return unlinkat(parent, name, isDirectory ? AT_REMOVEDIR : 0) == 0
    }

    private static func logCleanupFailure() {
        FileHandle.standardError.write(Data("MuxHaven: runtime cleanup failed; unsafe or replaced entries were left intact.\n".utf8))
    }
    #endif
}
