import Foundation
import MuxHavenCore
import MuxHavenIngress
#if canImport(Darwin)
import Darwin
import CryptoKit
#endif

/// Equality uses complete inputs; hashes are never persisted or used as public identifiers.
struct OpenCodeServiceKey: Hashable, Sendable {
    struct Source: Hashable, Sendable { let path: String; let target: String; let digest: Data? }
    let executable: String
    let executableIdentity: [Int64]
    let version: String
    let environment: [String: String]
    let sources: [Source]
}

struct OpenCodeServiceSnapshot: Sendable {
    let key: OpenCodeServiceKey
    let runtime: OpenCodeRuntime
    let serverEnvironment: [String: String]
    let workingDirectory: String

    static func capture(runtime: OpenCodeRuntime, environment: [String: String], workingDirectory: String,
                        until deadline: ContinuousClock.Instant,
                        systemDirectory: URL = URL(fileURLWithPath: "/Library/Application Support/opencode"),
                        preferenceSources: [URL] = [URL(fileURLWithPath: "/Library/Managed Preferences/" + NSUserName() + "/ai.opencode.managed.plist"),
                                                    URL(fileURLWithPath: "/Library/Managed Preferences/ai.opencode.managed.plist")]) throws -> Self {
        #if canImport(Darwin)
        try check(deadline)
        try runtime.validateExecutable()
        guard runtime.profile?.isV2 == true, let version = runtime.version else { throw OpenCodeServiceError.unsupported }
        let cwd = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        // `_P9K_*` names are powerlevel10k's per-terminal scratch values rather than inputs the core reads.
        let excluded: Set<String> = ["_", "SHLVL", "PWD", "OLDPWD", "TERM", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "WINDOWID",
                                     "_P9K_TTY", "_P9K_SSH_TTY",
                                     "OPENCODE_CLI_CONFIG_CONTENT", "OPENCODE_TUI_CONFIG", "OPENCODE_PASSWORD", "OPENCODE_SERVER_PASSWORD", "OPENCODE_PTY_HANDOFF"]
        var env = environment.filter { !$0.key.hasPrefix("MUXHAVEN_") && !excluded.contains($0.key) }
        guard let home = env["HOME"], !home.isEmpty else { throw OpenCodeServiceError.invalidRequest }
        for key in ["HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "OPENCODE_CONFIG_DIR", "OPENCODE_CONFIG", "OPENCODE_DB", "ZDOTDIR"] {
            if let path = env[key], !path.isEmpty {
                guard !path.utf8.contains(0) else { throw OpenCodeServiceError.invalidRequest }
                env[key] = URL(fileURLWithPath: path, relativeTo: cwd).standardizedFileURL.path
            }
        }
        if let path = env["PATH"] {
            env["PATH"] = path.split(separator: ":", omittingEmptySubsequences: false).map {
                URL(fileURLWithPath: $0.isEmpty ? "." : String($0), relativeTo: cwd).standardizedFileURL.path
            }.joined(separator: ":")
        }
        let serverDirectory = try requiredPath(env["HOME"])
        let global = env["OPENCODE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }.map { URL(fileURLWithPath: $0) }
            ?? env["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }.map { URL(fileURLWithPath: $0).appendingPathComponent("opencode") }
            ?? URL(fileURLWithPath: serverDirectory).appendingPathComponent(".config/opencode")
        var sources: [OpenCodeServiceKey.Source] = []
        for directory in [global, systemDirectory] {
            for name in ["opencode.json", "opencode.jsonc"] {
                sources.append(try fingerprint(directory.appendingPathComponent(name), required: false, until: deadline))
            }
        }
        for path in preferenceSources {
            let source = try fingerprint(path, required: false, until: deadline)
            sources.append(source)
            if source.digest != nil { break }
        }
        if let source = env["OPENCODE_CONFIG"], !source.isEmpty {
            sources.append(try fingerprint(URL(fileURLWithPath: source), required: true, until: deadline))
        }
        var executable = stat()
        guard stat(runtime.executable.path, &executable) == 0 else { throw OpenCodeServiceError.unavailable }
        try runtime.validateExecutable()
        try check(deadline)
        let identity = [Int64(executable.st_dev), Int64(bitPattern: executable.st_ino), executable.st_size,
                        Int64(executable.st_mtimespec.tv_sec), Int64(executable.st_mtimespec.tv_nsec),
                        Int64(executable.st_ctimespec.tv_sec), Int64(executable.st_ctimespec.tv_nsec)]
        return Self(key: .init(executable: runtime.executable.path, executableIdentity: identity, version: version, environment: env, sources: sources),
                    runtime: runtime, serverEnvironment: env, workingDirectory: serverDirectory)
        #else
        throw OpenCodeServiceError.unsupported
        #endif
    }

    private static func requiredPath(_ value: String?) throws -> String {
        guard let value, value.hasPrefix("/"), !value.utf8.contains(0) else { throw OpenCodeServiceError.invalidRequest }
        return value
    }

    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw OpenCodeServiceError.startupTimedOut }
    }

    #if canImport(Darwin)
    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size && a.st_mode == b.st_mode && a.st_uid == b.st_uid &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    private static func fingerprint(_ source: URL, required: Bool, until deadline: ContinuousClock.Instant) throws -> OpenCodeServiceKey.Source {
        try check(deadline)
        let path = source.standardizedFileURL.path
        var original = stat()
        if lstat(path, &original) != 0 {
            guard !required, errno == ENOENT else { throw OpenCodeServiceError.unavailable }
            return .init(path: path, target: path, digest: nil)
        }
        let target = source.resolvingSymlinksInPath().standardizedFileURL.path
        let descriptor = open(target, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw OpenCodeServiceError.unavailable }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw OpenCodeServiceError.unavailable }
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            try check(deadline)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw OpenCodeServiceError.unavailable }
            if count == 0 { break }
            hash.update(data: Data(buffer.prefix(count)))
        }
        var after = stat(), entry = stat(), sourceAfter = stat()
        guard fstat(descriptor, &after) == 0, lstat(target, &entry) == 0, lstat(path, &sourceAfter) == 0,
              same(before, after), same(before, entry), same(original, sourceAfter),
              source.resolvingSymlinksInPath().standardizedFileURL.path == target else { throw OpenCodeServiceError.unavailable }
        return .init(path: path, target: target, digest: Data(hash.finalize()))
    }
    #endif
}
