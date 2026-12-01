import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin

extension IngressDirectory {
    private func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_uid == b.st_uid && a.st_mode == b.st_mode
    }

    package func validateIdentity() throws {
        let current = try IngressDirectory(url, create: false)
        var a = stat(), b = stat()
        guard fstat(fd, &a) == 0, fstat(current.fd, &b) == 0, sameFile(a, b) else { throw StatusIngressError.unsafeDirectory }
    }

    /// Creates exactly one fresh child directory, never replacing a preexisting artifact.
    package func writeOpenCodePlugin(_ artifact: OpenCodePluginDirectory, until deadline: ContinuousClock.Instant, afterWriting: () throws -> Void = {}) throws {
        guard artifact.url.deletingLastPathComponent().path == url.path,
              artifact.url.lastPathComponent.hasPrefix("opencode-tui-"),
              UUID(uuidString: String(artifact.url.lastPathComponent.dropFirst("opencode-tui-".count))) != nil,
              artifact.source.count <= 65_536, ContinuousClock.now < deadline else { throw StatusIngressError.unsafeDirectory }
        try validateIdentity()
        let name = artifact.url.lastPathComponent
        guard mkdirat(fd, name, 0o700) == 0 else { throw StatusIngressError.unsafeDirectory }
        var identity = stat()
        guard fstatat(fd, name, &identity, AT_SYMLINK_NOFOLLOW) == 0 else { throw StatusIngressError.unsafeDirectory }
        var completed = false
        var child: IngressDirectory?
        var written: stat?
        defer {
            if !completed {
                // Never clean a substituted directory or file by pathname.
                if let child, let written, let entry = child.socketInfo("tui.js"), sameFile(written, entry),
                   entry.st_nlink == 1 { _ = unlinkat(child.fd, "tui.js", 0) }
                var current = stat()
                if fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0, sameFile(identity, current) {
                    _ = unlinkat(fd, name, AT_REMOVEDIR)
                }
            }
        }
        let writer = try IngressDirectory(artifact.url, create: false)
        var opened = stat()
        guard fstat(writer.fd, &opened) == 0, sameFile(identity, opened) else { throw StatusIngressError.unsafeDirectory }
        child = writer
        written = try writer.writePrivateFile(GeneratedFile(url: writer.url.appendingPathComponent("tui.js"), contents: artifact.source), until: deadline)
        try afterWriting()
        try validateIdentity()
        try writer.validateIdentity()
        completed = true
    }

    /// Shared by the hook and shell installer; never opens/truncates the destination.
    @discardableResult
    package func writePrivateFile(_ file: GeneratedFile, until deadline: ContinuousClock.Instant) throws -> stat {
        func checkDeadline() throws {
            guard ContinuousClock.now < deadline else { throw StatusIngressError.timedOut }
        }
        guard file.url.deletingLastPathComponent() == url,
              file.contents.count <= StatusIngressMessage.maximumEncodedBytes else { throw StatusIngressError.unsafeDirectory }
        let name = file.url.lastPathComponent
        var previous = stat()
        if fstatat(fd, name, &previous, AT_SYMLINK_NOFOLLOW) == 0 {
            guard previous.st_mode & S_IFMT == S_IFREG, previous.st_mode & 0o7777 == 0o600,
                  previous.st_uid == geteuid(), previous.st_nlink == 1 else { throw StatusIngressError.unsafeDirectory }
        } else if errno != ENOENT { throw StatusIngressError.unsafeDirectory }
        try checkDeadline()
        try validateIdentity()
        let temporary = ".settings-" + UUID().uuidString
        let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw StatusIngressError.unsafeDirectory }
        defer { close(output) }
        var identity = stat()
        guard fchmod(output, 0o600) == 0, fstat(output, &identity) == 0,
              identity.st_mode & S_IFMT == S_IFREG, identity.st_uid == geteuid(), identity.st_nlink == 1 else {
            throw StatusIngressError.unsafeDirectory
        }
        defer {
            var current = stat()
            if fstatat(fd, temporary, &current, AT_SYMLINK_NOFOLLOW) == 0, sameFile(identity, current) {
                _ = unlinkat(fd, temporary, 0)
            }
        }
        var offset = 0
        while offset < file.contents.count {
            try checkDeadline()
            let count = file.contents.withUnsafeBytes {
                Darwin.write(output, $0.baseAddress!.advanced(by: offset), $0.count - offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw StatusIngressError.unsafeDirectory }
            offset += count
        }
        try checkDeadline()
        try validateIdentity()
        var current = stat()
        guard fstatat(fd, temporary, &current, AT_SYMLINK_NOFOLLOW) == 0, sameFile(identity, current),
              current.st_nlink == 1, current.st_size == file.contents.count else { throw StatusIngressError.unsafeDirectory }
        var destination = stat()
        let exists = fstatat(fd, name, &destination, AT_SYMLINK_NOFOLLOW) == 0
        guard exists ? sameFile(previous, destination) && destination.st_nlink == 1 : errno == ENOENT && previous.st_ino == 0,
              renameat(fd, temporary, fd, name) == 0 else { throw StatusIngressError.unsafeDirectory }
        try validateIdentity()
        guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0, sameFile(identity, current),
              current.st_nlink == 1 else { throw StatusIngressError.unsafeDirectory }
        return identity
    }
}
#endif
