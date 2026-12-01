import Foundation
import MuxHavenCore
#if canImport(Darwin)
import Darwin
#endif

public enum StatusIngressClient {
    public static func send(_ message: StatusIngressMessage, to socketURL: URL,
                            timeout: Duration) throws(StatusIngressError) {
        try send(message, to: socketURL, until: ContinuousClock.now + timeout)
    }

    package static func send(_ message: StatusIngressMessage, to socketURL: URL,
                             until deadline: ContinuousClock.Instant) throws(StatusIngressError) {
        #if canImport(Darwin)
        guard message.payload.count <= StatusIngressMessage.maximumEncodedBytes else { throw .messageTooLarge }
        let bytes: Data
        do { bytes = try JSONEncoder().encode(message) } catch { throw .socketFailure(EINVAL) }
        guard bytes.count <= StatusIngressMessage.maximumEncodedBytes else { throw .messageTooLarge }
        _ = try IngressSocket.address(socketURL)
        let directory = try IngressDirectory(socketURL.deletingLastPathComponent(), create: false)
        let path = directory.url.appendingPathComponent(socketURL.lastPathComponent)
        var address = try IngressSocket.address(path)
        guard let info = directory.socketInfo(path.lastPathComponent), info.st_mode & S_IFMT == S_IFSOCK,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else { throw .socketFailure(ENOENT) }
        try IngressSocket.checkDeadline(deadline)
        let fd = try IngressSocket.make()
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN || errno == EINTR else { throw .socketFailure(errno) }
            try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: deadline)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { throw .socketFailure(errno) }
            guard error == 0 else { throw .socketFailure(error) }
        }
        guard IngressSocket.isOwner(fd) else { throw .socketFailure(EACCES) }
        guard let current = directory.socketInfo(path.lastPathComponent), current.st_dev == info.st_dev,
              current.st_ino == info.st_ino, current.st_mode == info.st_mode else { throw .socketFailure(EACCES) }
        var offset = 0
        while offset < bytes.count {
            try IngressSocket.checkDeadline(deadline)
            let sent = bytes.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress!.advanced(by: offset), $0.count - offset, 0)
            }
            if sent > 0 { offset += sent }
            else if sent < 0 && errno == EINTR { continue }
            else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                try IngressSocket.wait(fd, events: Int16(POLLOUT), deadline: deadline)
            } else { throw .socketFailure(sent == 0 ? EPIPE : errno) }
        }
        try IngressSocket.checkDeadline(deadline)
        guard shutdown(fd, SHUT_WR) == 0 else { throw .socketFailure(errno) }
        #else
        throw .unsupportedPlatform
        #endif
    }
}

#if canImport(Darwin)
package enum IngressSocket {
    package static func address(_ url: URL) throws(StatusIngressError) -> sockaddr_un {
        guard url.isFileURL, !url.path.utf8.contains(0), !url.absoluteString.contains("%00"), url.path.hasPrefix("/"),
              !url.lastPathComponent.isEmpty else { throw .socketFailure(EINVAL) }
        var address = sockaddr_un()
        let bytes = Array(url.path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw .socketPathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes + [0]) }
        return address
    }

    package static func make() throws(StatusIngressError) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .socketFailure(errno) }
        do { try configure(fd) } catch { close(fd); throw error }
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else {
            let error = errno; close(fd); throw .socketFailure(error)
        }
        return fd
    }

    package static func configure(_ fd: Int32) throws(StatusIngressError) {
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            throw .socketFailure(errno)
        }
    }

    package static func isOwner(_ fd: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
    }

    package static func checkDeadline(_ deadline: ContinuousClock.Instant) throws(StatusIngressError) {
        guard ContinuousClock.now < deadline else { throw .timedOut }
    }

    package static func wait(_ fd: Int32, events: Int16, deadline: ContinuousClock.Instant) throws(StatusIngressError) {
        while true {
            try checkDeadline(deadline)
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds >= 2_000_000 ? Int32.max :
                Int32(max(1, remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000))
            var item = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&item, 1, milliseconds)
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw .socketFailure(errno) }
        }
    }
}
#endif
