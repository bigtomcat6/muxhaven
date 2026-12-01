import Foundation
#if canImport(Darwin)
import Darwin

/// A launch-scoped, private identity receipt bridges the shell preparation/exec gap.
/// It contains no configuration, credentials or user arguments.
package enum OpenCodeExecution {
    package static func file(runtime: OpenCodeRuntime, bridge: UUID, directory: URL) throws -> GeneratedFile {
        try runtime.validateExecutable()
        return GeneratedFile(url: directory.appendingPathComponent("opencode-exec-" + bridge.uuidString + ".json"),
            contents: try JSONEncoder().encode(runtime))
    }

    package static func read(bridge: UUID, directory: IngressDirectory, until deadline: ContinuousClock.Instant) throws -> OpenCodeRuntime {
        try directory.validateIdentity()
        let name = "opencode-exec-" + bridge.uuidString + ".json"
        let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw StatusIngressError.unsafeDirectory }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_mode & 0o7777 == 0o600,
              before.st_uid == geteuid(), before.st_nlink == 1, before.st_size > 0, before.st_size <= 16_384 else { throw StatusIngressError.unsafeDirectory }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            guard ContinuousClock.now < deadline else { throw StatusIngressError.timedOut }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, bytes.count + count <= 16_384 else { throw StatusIngressError.unsafeDirectory }
            if count == 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        var after = stat(), entry = stat()
        guard fstat(fd, &after) == 0, after.st_size == before.st_size, after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec, after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              fstatat(directory.fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0, entry.st_dev == before.st_dev,
              entry.st_ino == before.st_ino, entry.st_nlink == 1 else { throw StatusIngressError.unsafeDirectory }
        try directory.validateIdentity()
        let runtime = try JSONDecoder().decode(OpenCodeRuntime.self, from: bytes)
        guard runtime.profile != nil else { throw OpenCodeVersionProbe.Failure.invalidExecutable }
        try runtime.validateExecutable()
        return runtime
    }
}
#endif
