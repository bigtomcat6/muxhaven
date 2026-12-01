import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin

package enum OpenCodeServiceClient {
    package static func authorization(in directory: IngressDirectory, until deadline: ContinuousClock.Instant) throws -> OpenCodeServiceAuthorization {
        try JSONDecoder().decode(OpenCodeServiceAuthorization.self, from: directory.readPrivateFile("opencode-service-auth.json", maximumBytes: 4096, until: deadline))
    }

    package static func request(_ request: OpenCodeServiceRequest, to socketURL: URL,
                                until deadline: ContinuousClock.Instant, beforeConnect: () throws -> Void = {}) throws -> OpenCodeServiceResponse {
        try IngressSocket.checkDeadline(deadline)
        let bytes = try OpenCodeServiceWire.encodeRequest(request)
        let directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
        var address = try IngressSocket.address(socketURL)
        let name = socketURL.lastPathComponent
        guard let original = directory.socketInfo(name), original.st_mode & S_IFMT == S_IFSOCK,
              original.st_uid == geteuid(), original.st_mode & 0o7777 == 0o600 else { throw StatusIngressError.unsafeDirectory }
        let fd = try IngressSocket.make()
        defer { close(fd) }
        try beforeConnect() // External connection boundary, injectable for filesystem-race tests.
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if connected != 0 {
            guard [EINPROGRESS, EAGAIN, EINTR].contains(errno) else { throw OpenCodeServiceError.unavailable }
            try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: deadline)
            var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw OpenCodeServiceError.unavailable }
        }
        try directory.validateIdentity()
        guard IngressSocket.isOwner(fd), let current = directory.socketInfo(name),
              original.st_dev == current.st_dev, original.st_ino == current.st_ino, original.st_mode == current.st_mode else { throw OpenCodeServiceError.invalidRequest }
        var offset = 0
        while offset < bytes.count {
            try IngressSocket.checkDeadline(deadline)
            let sent = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0) }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: deadline) }
            else { throw OpenCodeServiceError.unavailable }
        }
        let header = try read(4, from: fd, until: deadline)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= OpenCodeServiceWire.maximumEncodedBytes else { throw OpenCodeServiceError.invalidRequest }
        let response = try OpenCodeServiceWire.decodeResponse(read(length, from: fd, until: deadline))
        guard response.id == request.id else { throw OpenCodeServiceError.invalidRequest }
        return response
    }

    private static func read(_ length: Int, from fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: min(length, 4096))
        while bytes.count < length {
            try IngressSocket.checkDeadline(deadline)
            let count = recv(fd, &buffer, min(buffer.count, length - bytes.count), 0)
            if count > 0 { bytes.append(contentsOf: buffer.prefix(count)) }
            else if count < 0 && errno == EINTR { continue }
            else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { try IngressSocket.wait(fd, events: Int16(POLLIN), deadline: deadline) }
            else { throw OpenCodeServiceError.unavailable }
        }
        return bytes
    }
}

extension IngressDirectory {
    /// Identity-pinned private control files only; source configuration files have separate rules.
    package func readPrivateFile(_ name: String, maximumBytes: Int, until deadline: ContinuousClock.Instant, consuming: Bool = false) throws -> Data {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { throw StatusIngressError.unsafeDirectory }
        try validateIdentity()
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw StatusIngressError.unsafeDirectory }
        defer { close(file) }
        var before = stat()
        guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_uid == geteuid(),
              before.st_nlink == 1, before.st_mode & 0o7777 == 0o600, before.st_size > 0, before.st_size <= maximumBytes else { throw StatusIngressError.unsafeDirectory }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try IngressSocket.checkDeadline(deadline)
            let count = Darwin.read(file, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, data.count + count <= maximumBytes else { throw StatusIngressError.unsafeDirectory }
            if count == 0 { break }; data.append(contentsOf: buffer.prefix(count))
        }
        var after = stat(), entry = stat()
        guard fstat(file, &after) == 0, fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_dev == entry.st_dev, before.st_ino == entry.st_ino, before.st_size == after.st_size, entry.st_size == after.st_size,
              before.st_mode == after.st_mode, after.st_mode == entry.st_mode, entry.st_uid == geteuid(), entry.st_nlink == 1,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              after.st_mtimespec.tv_sec == entry.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == entry.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == entry.st_ctimespec.tv_sec, after.st_ctimespec.tv_nsec == entry.st_ctimespec.tv_nsec else { throw StatusIngressError.unsafeDirectory }
        try validateIdentity()
        if consuming { guard unlinkat(fd, name, 0) == 0 else { throw StatusIngressError.unsafeDirectory } }
        return data
    }
}
#endif
