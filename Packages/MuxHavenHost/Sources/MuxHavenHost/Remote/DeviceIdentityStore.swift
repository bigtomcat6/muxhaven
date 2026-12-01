import Foundation

#if os(macOS)
import CryptoKit
import Darwin
import Security
import X509
import MuxHavenIngress

/// Serializes enrollment and renewal with an on-disk lock shared by the app and Host.
/// The settings directory is private and persistent, separate from ephemeral Host runtime files.
public final class DeviceIdentityStore {
    private let directory: URL
    private let keychain: any DeviceKeychain
    private let hasPairedRecords: (String) throws -> Bool

    /// The caller must inspect its durable paired records even if the enrollment marker was lost.
    public init(directory: URL, hasPairedRecords: @escaping (String) throws -> Bool) throws {
        let executable = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).standardizedFileURL
        let macOS = executable.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", macOS.deletingLastPathComponent().lastPathComponent == "Contents" else {
            throw DeviceIdentityError.invalidKey
        }
        let paths = ["MuxHavenMac", "muxhaven-host"].map { macOS.appendingPathComponent($0).path }
        guard paths.allSatisfy({ FileManager.default.isExecutableFile(atPath: $0) }) else { throw DeviceIdentityError.invalidKey }
        self.directory = directory
        self.keychain = SecurityDeviceKeychain(keychain: nil, applicationPaths: paths.map(Optional.some))
        self.hasPairedRecords = hasPairedRecords
    }

    init(directory: URL, keychain: any DeviceKeychain, hasPairedRecords: @escaping (String) throws -> Bool) {
        self.directory = directory; self.keychain = keychain; self.hasPairedRecords = hasPairedRecords
    }

    public func loadOrCreate(namespace: String) throws -> DeviceTLSIdentity {
        try load(namespace: namespace, now: Date())
    }

    public func renew(namespace: String, now: Date) throws -> DeviceTLSIdentity {
        try load(namespace: namespace, now: now)
    }

    private func load(namespace: String, now: Date) throws -> DeviceTLSIdentity {
        guard !namespace.isEmpty, namespace.utf8.count <= 256, !namespace.utf8.contains(0) else {
            throw DeviceIdentityError.invalidNamespace
        }
        let name = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
        let settings = try IdentitySettings(directory: directory, name: name)
        var enrollment = try settings.read()
        let tag = Data(("com.muxhaven.device-identity." + name).utf8)
        let label = "MuxHaven Device " + name
        let paired = try hasPairedRecords(namespace)
        var key = try keychain.key(tag: tag)
        if key == nil {
            guard enrollment == nil, !paired else { throw DeviceIdentityError.enrolledKeyMissing }
            // Reserve enrollment before touching Keychain. An interrupted attempt cannot silently replace a key.
            enrollment = Enrollment(spkiDER: nil, certificateDER: nil)
            try settings.write(enrollment!)
            key = try keychain.createKey(tag: tag)
        } else if enrollment == nil && paired {
            // With paired records but no marker we cannot prove that this key was the enrolled key.
            throw DeviceIdentityError.enrollmentMismatch
        }
        guard let key else { throw DeviceIdentityError.enrolledKeyMissing }
        let attributes = SecKeyCopyAttributes(key) as? [String: Any]
        guard attributes?[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              attributes?[kSecAttrKeySizeInBits as String] as? Int == 256,
              attributes?[kSecAttrIsExtractable as String] as? Bool == false else { throw DeviceIdentityError.invalidKey }
        let signer = try Certificate.PrivateKey(key)
        let spki = try DeviceCertificate.canonicalSPKI(signer.publicKey)
        if let expected = enrollment?.spkiDER, expected != spki { throw DeviceIdentityError.enrollmentMismatch }
        var der = enrollment?.certificateDER
        if let existing = der {
            let parsed = try DeviceCertificate.parse(existing)
            guard try DeviceCertificate.canonicalSPKI(parsed.publicKey) == spki else { throw DeviceIdentityError.enrollmentMismatch }
            guard try keychain.certificate(label: label, matching: existing) != nil else { throw DeviceIdentityError.certificateMissing }
            if parsed.notValidAfter.timeIntervalSince(now) <= 30 * 86_400 { der = nil }
            else { try DeviceCertificate.validate(certificateDER: existing, now: now) }
        }
        if der == nil {
            let issued = try DeviceCertificate.issue(privateKey: key, now: now)
            guard let certificate = SecCertificateCreateWithData(nil, issued as CFData),
                  SecIdentityCreate(nil, certificate, key) != nil else { throw DeviceIdentityError.invalidCertificate }
            try keychain.storeCertificate(certificate, label: label)
            // A successful add must be reusable through an independent Keychain lookup.
            guard try keychain.certificate(label: label, matching: issued) != nil else { throw DeviceIdentityError.certificateMissing }
            try settings.write(Enrollment(spkiDER: spki, certificateDER: issued))
            der = issued
        }
        guard let der, let certificate = try keychain.certificate(label: label, matching: der),
              let identity = SecIdentityCreate(nil, certificate, key) else { throw DeviceIdentityError.invalidCertificate }
        // Also seals an existing same-tag key after an interrupted first enrollment, without replacing it.
        if enrollment?.spkiDER == nil { try settings.write(Enrollment(spkiDER: spki, certificateDER: der)) }
        return try DeviceTLSIdentity(deviceID: DeviceCertificate.deviceID(certificateDER: der), certificateDER: der, identity: identity)
    }
}

/// Only external Security operations are injectable; enrollment and certificate policy always run unchanged.
protocol DeviceKeychain {
    func key(tag: Data) throws -> SecKey?
    func createKey(tag: Data) throws -> SecKey
    func certificate(label: String, matching der: Data) throws -> SecCertificate?
    func storeCertificate(_ certificate: SecCertificate, label: String) throws
}

/// Immutable Keychain handle and ACL paths; Security serializes operations on the handle.
final class SecurityDeviceKeychain: DeviceKeychain, @unchecked Sendable {
    private let keychain: SecKeychain?
    private let applicationPaths: [String?]

    init(keychain: SecKeychain?, applicationPaths: [String?]) {
        self.keychain = keychain; self.applicationPaths = applicationPaths
    }

    private func query(_ values: [String: Any]) -> [String: Any] {
        var query = values
        if let keychain { query[kSecMatchSearchList as String] = [keychain] }
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return query
    }

    func key(tag: Data) throws -> SecKey? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query([
            kSecClass as String: kSecClassKey, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag as String: tag, kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let result, CFGetTypeID(result) == SecKeyGetTypeID() else {
            throw DeviceIdentityError.security(status)
        }
        return (result as! SecKey)
    }

    func createKey(tag: Data) throws -> SecKey {
        guard !applicationPaths.isEmpty else { throw DeviceIdentityError.invalidKey }
        let applications = try applicationPaths.map { path -> SecTrustedApplication in
            var application: SecTrustedApplication?
            let status = SecTrustedApplicationCreateFromPath(path, &application)
            guard status == errSecSuccess, let application else { throw DeviceIdentityError.security(status) }
            return application
        }
        var access: SecAccess?
        let status = SecAccessCreate("MuxHaven device TLS identity" as CFString, applications as CFArray, &access)
        guard status == errSecSuccess, let access else { throw DeviceIdentityError.security(status) }
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: true, kSecAttrApplicationTag as String: tag,
            kSecAttrIsExtractable as String: false, kSecAttrIsSensitive as String: true,
            kSecAttrLabel as String: "MuxHaven device TLS key", kSecAttrAccess as String: access,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: true,
                                          kSecAttrIsExtractable as String: false, kSecAttrIsSensitive as String: true]
        ]
        if let keychain { attributes[kSecUseKeychain as String] = keychain }
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw DeviceIdentityError.security(Int32(error.map { CFErrorGetCode($0.takeRetainedValue()) } ?? Int(errSecInternalError)))
        }
        return key
    }

    func certificate(label: String, matching der: Data) throws -> SecCertificate? {
        guard let expected = SecCertificateCreateWithData(nil, der as CFData),
              let issuer = SecCertificateCopyNormalizedIssuerSequence(expected),
              let serial = SecCertificateCopySerialNumberData(expected, nil) else {
            throw DeviceIdentityError.invalidCertificate
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query([
            kSecClass as String: kSecClassCertificate, kSecAttrIssuer as String: issuer,
            kSecAttrSerialNumber as String: serial,
            kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitAll
        ]) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let certificates = result as? [SecCertificate] else {
            throw DeviceIdentityError.security(status)
        }
        return certificates.first { SecCertificateCopyData($0) as Data == der }
    }

    func storeCertificate(_ certificate: SecCertificate, label: String) throws {
        var attributes: [String: Any] = [kSecClass as String: kSecClassCertificate,
                                       kSecValueRef as String: certificate, kSecAttrLabel as String: label]
        if let keychain { attributes[kSecUseKeychain as String] = keychain }
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw DeviceIdentityError.security(status) }
    }
}

private struct Enrollment: Codable {
    let spkiDER: Data?
    let certificateDER: Data?
}

private final class IdentitySettings {
    private let directory: IngressDirectory
    private let name: String
    private let lock: Int32

    init(directory url: URL, name: String) throws {
        self.directory = try IngressDirectory(url, create: true)
        self.name = name + ".json"
        lock = openat(directory.fd, name + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DeviceIdentityError.unsafeSettings }
        var info = stat()
        guard fstat(lock, &info) == 0, Self.safeFile(info), flock(lock, LOCK_EX) == 0 else {
            close(lock); throw DeviceIdentityError.unsafeSettings
        }
    }

    deinit { flock(lock, LOCK_UN); close(lock) }

    private static func safeFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_mode & 0o7777 == 0o600 && info.st_nlink == 1
    }

    func read() throws -> Enrollment? {
        let input = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if input < 0 && errno == ENOENT { return nil }
        guard input >= 0 else { throw DeviceIdentityError.unsafeSettings }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, Self.safeFile(info), info.st_size > 0, info.st_size <= 32_768 else {
            throw DeviceIdentityError.unsafeSettings
        }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress, $0.count) }
        guard count == data.count else { throw DeviceIdentityError.invalidSettings }
        do {
            let state = try JSONDecoder().decode(Enrollment.self, from: data)
            guard (state.spkiDER == nil) == (state.certificateDER == nil),
                  state.spkiDER.map({ $0.count <= 256 }) ?? true else { throw DeviceIdentityError.invalidSettings }
            return state
        } catch { throw DeviceIdentityError.invalidSettings }
    }

    func write(_ value: Enrollment) throws {
        // Revalidate the old file; never follow or overwrite an unsafe entry.
        _ = try read()
        let bytes = try JSONEncoder().encode(value)
        let temporary = "." + UUID().uuidString
        let output = openat(directory.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw DeviceIdentityError.unsafeSettings }
        defer { close(output); unlinkat(directory.fd, temporary, 0) }
        let written = bytes.withUnsafeBytes { Darwin.write(output, $0.baseAddress, $0.count) }
        guard written == bytes.count, fsync(output) == 0,
              renameat(directory.fd, temporary, directory.fd, name) == 0, fsync(directory.fd) == 0 else {
            throw DeviceIdentityError.unsafeSettings
        }
    }
}
#endif
