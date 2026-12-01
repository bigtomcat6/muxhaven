import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Checks access without reading configuration contents or blocking on special files.
enum OpenCodeConfigurationFile {
    static func validate(path: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw TerminalHostError.openCodeConfigurationUnavailable
        }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw TerminalHostError.openCodeConfigurationUnavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw TerminalHostError.openCodeConfigurationUnavailable
        }
    }
}
