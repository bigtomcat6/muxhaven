#if os(macOS)
import Foundation
import Darwin
import MuxHavenIngress

struct LANSharingPolicy: Codable, Equatable {
    let namespace: String
    var enabled = false
    var interface: String?
    var address: String?
    var port: UInt16?

    func selectedBinding() throws -> LANListenerBinding? {
        guard let interface, let address else {
            guard !enabled, interface == nil, address == nil, port == nil else {
                throw DeviceIdentityError.invalidSettings
            }
            return nil
        }
        return try LANListenerBinding(selectedAddress: address, port: port, interface: interface)
    }
}

/// Host-owned atomic policy. Every operation rechecks the pinned private directory and file.
/// This checkpoint is the smallest durable seam required before the service can decide
/// whether to start a listener; it never enables sharing on its own.
final class LANSharingPolicyStore {
    private let directory: IngressDirectory
    private let namespace: String
    private let name = "lan-sharing.json"

    init(directory: URL, namespace: String, create: Bool = true) throws {
        self.directory = try IngressDirectory(directory, create: create)
        self.namespace = namespace
    }

    /// Read the existing policy without creating the namespace directory or file.
    /// A Host that is not explicitly opted in must not turn a mere status read into
    /// a durable namespace mutation.
    static func readExisting(directory: URL, namespace: String) throws -> LANSharingPolicy {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return LANSharingPolicy(namespace: namespace)
        }
        return try LANSharingPolicyStore(directory: directory, namespace: namespace,
                                         create: false).read()
    }

    private func validateDirectory() throws {
        let current = try IngressDirectory(directory.url, create: false)
        var before = stat(), after = stat()
        guard fstat(directory.fd, &before) == 0, fstat(current.fd, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino else {
            throw DeviceIdentityError.unsafeSettings
        }
    }

    private func validate(_ value: LANSharingPolicy) throws {
        guard value.namespace == namespace else { throw DeviceIdentityError.invalidSettings }
        _ = try value.selectedBinding()
    }

    func read() throws -> LANSharingPolicy {
        try validateDirectory()
        let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return LANSharingPolicy(namespace: namespace) }
        guard fd >= 0 else { throw DeviceIdentityError.unsafeSettings }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1, info.st_size > 0, info.st_size <= 4096 else {
            throw DeviceIdentityError.unsafeSettings
        }
        var data = Data(count: Int(info.st_size))
        guard data.withUnsafeMutableBytes({ Darwin.read(fd, $0.baseAddress, $0.count) }) == data.count else {
            throw DeviceIdentityError.invalidSettings
        }
        let value = try JSONDecoder().decode(LANSharingPolicy.self, from: data)
        try validate(value)
        return value
    }

    func write(_ value: LANSharingPolicy) throws {
        _ = try read()
        try validate(value)
        let bytes = try JSONEncoder().encode(value), temporary = ".lan-" + UUID().uuidString
        let fd = openat(directory.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DeviceIdentityError.unsafeSettings }
        defer { close(fd); unlinkat(directory.fd, temporary, 0) }
        guard bytes.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == bytes.count,
              fsync(fd) == 0 else { throw DeviceIdentityError.unsafeSettings }
        try validateDirectory()
        guard renameat(directory.fd, temporary, directory.fd, name) == 0, fsync(directory.fd) == 0 else {
            throw DeviceIdentityError.unsafeSettings
        }
    }
}
#endif
