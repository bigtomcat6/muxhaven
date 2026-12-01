import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum StatusIngressError: Error, Equatable {
    case unsupportedPlatform, unsafeDirectory, socketPathTooLong, socketExists
    case socketFailure(Int32), messageTooLarge, timedOut
}

public enum PrivateRuntimeDirectory {
    public static func prepare(at url: URL) throws(StatusIngressError) -> URL {
        #if canImport(Darwin)
        let directory = try IngressDirectory(url, create: true)
        return directory.url
        #else
        throw .unsupportedPlatform
        #endif
    }
}

#if canImport(Darwin)
/// Pins cleanup to the validated directory, not a later replacement of its pathname.
package final class IngressDirectory: @unchecked Sendable {
    package let fd: Int32
    package let url: URL

    package init(_ requested: URL, create: Bool) throws(StatusIngressError) {
        guard requested.isFileURL, !requested.path.utf8.contains(0), !requested.absoluteString.contains("%00"), requested.path != "/" else {
            throw .unsafeDirectory
        }
        let name = requested.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw .unsafeDirectory }
        // Resolve system aliases such as /var, then open every canonical ancestor without following links.
        var prefix = ""
        for part in requested.deletingLastPathComponent().pathComponents {
            prefix = (prefix as NSString).appendingPathComponent(part)
            var info = stat()
            guard lstat(prefix, &info) == 0 else { throw .unsafeDirectory }
            if info.st_mode & S_IFMT == S_IFLNK {
                guard info.st_uid == 0, prefix == "/var" || prefix == "/tmp" else { throw .unsafeDirectory }
            }
        }
        guard let resolved = realpath(requested.deletingLastPathComponent().path, nil) else { throw .unsafeDirectory }
        let parent = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        var parentFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentFD >= 0 else { throw .unsafeDirectory }
        defer { close(parentFD) }
        for part in parent.pathComponents where part != "/" {
            let next = openat(parentFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw .unsafeDirectory }
            close(parentFD); parentFD = next
            var info = stat()
            guard fstat(parentFD, &info) == 0,
                  info.st_uid == 0 || info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0 || (info.st_uid == 0 && info.st_mode & S_ISVTX != 0) else {
                throw .unsafeDirectory
            }
        }
        if create && mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST { throw .unsafeDirectory }
        var before = stat()
        guard fstatat(parentFD, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_mode & S_IFMT == S_IFDIR, before.st_uid == geteuid(),
              before.st_mode & 0o7777 == 0o700 else { throw .unsafeDirectory }
        let opened = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw .unsafeDirectory }
        var after = stat()
        guard fstat(opened, &after) == 0, after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_uid == geteuid(), after.st_mode & 0o7777 == 0o700 else {
            close(opened); throw .unsafeDirectory
        }
        fd = opened
        url = parent.appendingPathComponent(name, isDirectory: true)
    }

    deinit { close(fd) }

    package func socketInfo(_ name: String) -> stat? {
        var info = stat()
        return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }

    package func removeSocket(_ name: String, identity: stat) {
        guard let current = socketInfo(name), current.st_mode & S_IFMT == S_IFSOCK,
              current.st_dev == identity.st_dev, current.st_ino == identity.st_ino,
              current.st_uid == geteuid() else { return }
        _ = unlinkat(fd, name, 0)
    }
}
#endif
