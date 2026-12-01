import Foundation

#if os(macOS)
import CryptoKit
import Darwin
import Security
import X509
import MuxHavenCore
import MuxHavenIngress

/// Verified principal evidence for one explicit, owner-scoped LAN enrollment.
///
/// The desktop composes this value only after it has authenticated:
/// - its own running App bundle as the exact production Developer ID identity
///   (or exact development ad-hoc identity), using
///   `HostCodeSignatureVerifier.trust(of:expectation:)`, and
/// - the managed support bundle it published, using
///   `HostCodeSignatureVerifier.supportBundle(at:expectation:)`, which carries
///   the exact arm64 Host executable CodeDirectory hash.
///
/// It then calls `DeviceIdentityStore.enroll(_:)`. The background Host never
/// constructs this value; it calls `loadEnrolled(namespace:)` and needs no
/// desktop evidence. No caller-selected executable path, argv entry or
/// environment value becomes an authority.
public struct DeviceIdentityEnrollmentEvidence: Equatable, Sendable {
    public let namespace: String
    public let desktopBundle: URL
    public let desktopTrust: HostCodeSignatureTrust
    public let hostBundle: URL
    public let hostTrust: HostSupportBundleTrust

    public init(namespace: String,
                desktopBundle: URL,
                desktopTrust: HostCodeSignatureTrust,
                hostBundle: URL,
                hostTrust: HostSupportBundleTrust) {
        self.namespace = namespace
        self.desktopBundle = desktopBundle
        self.desktopTrust = desktopTrust
        self.hostBundle = hostBundle
        self.hostTrust = hostTrust
    }
}

/// Serializes enrollment and renewal with an on-disk lock shared by the app and Host.
/// The settings directory is private and persistent, separate from ephemeral Host runtime files.
public final class DeviceIdentityStore {
    private let directory: URL
    private let keychain: any DeviceKeychain
    private let codeVerifier: any DeviceIdentityCodeVerifying
    private let hasPairedRecords: (String) throws -> Bool

    /// Opens the persistent identity store. The caller supplies the Keychain
    /// handle explicitly; the store never infers principals from its own
    /// executable location, argv or environment.
    ///
    /// `directory` must be the durable per-installation settings directory
    /// shared by the desktop and every managed Host build. Changing the active
    /// build, runtime registration or deployment selection must not move this
    /// directory or the namespace-keyed identity, pairings or grants.
    public init(directory: URL, keychain: SecKeychain?,
                hasPairedRecords: @escaping (String) throws -> Bool) {
        self.directory = directory
        self.keychain = SecurityDeviceKeychain(keychain: keychain)
        self.codeVerifier = SecurityDeviceIdentityCodeVerifier()
        self.hasPairedRecords = hasPairedRecords
    }

    init(directory: URL, keychain: any DeviceKeychain,
         verifier: any DeviceIdentityCodeVerifying,
         hasPairedRecords: @escaping (String) throws -> Bool) {
        self.directory = directory
        self.keychain = keychain
        self.codeVerifier = verifier
        self.hasPairedRecords = hasPairedRecords
    }

    /// Owner-scoped LAN enrollment. The desktop supplies the already-verified
    /// App and managed Host publication; this method re-verifies both, then
    /// allows exactly those two executables to use one nonextractable key.
    ///
    /// Development is the only lane that creates a key today. Signed production
    /// fails with `.signedProductionACLUnverified`: a `SecTrustedApplication`
    /// created from a verified path does not prove the resulting effective ACL
    /// rejects a different code hash at the same path after replacement. That
    /// lane stays closed until a disposable signed trial establishes the exact
    /// ACL behavior.
    public func enroll(_ evidence: DeviceIdentityEnrollmentEvidence) throws -> DeviceTLSIdentity {
        let access = try verifiedAccess(evidence)
        return try load(namespace: evidence.namespace, now: Date(), access: access)
    }

    /// Reopens the exact identity already enrolled for `namespace`. This is the
    /// background Host path: it needs no desktop evidence and never creates or
    /// replaces a key when the Keychain item is missing or inaccessible.
    public func loadEnrolled(namespace: String) throws -> DeviceTLSIdentity {
        try load(namespace: namespace, now: Date(), access: .existing)
    }

    /// Renews the certificate for the exact enrolled key without replacing it.
    public func renewEnrolled(namespace: String, now: Date) throws -> DeviceTLSIdentity {
        try load(namespace: namespace, now: now, access: .existing)
    }

    private func load(namespace: String, now: Date, access: IdentityAccess) throws -> DeviceTLSIdentity {
        try Self.validateNamespace(namespace)
        let name = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
        let settings = try IdentitySettings(directory: directory, name: name)
        var enrollment = try settings.read()
        // A Host reopen may use only a completed enrollment. The marker is
        // reserved before the first Keychain mutation, so a nil certificate
        // means the enrollment did not finish and is not yet a usable identity.
        if case .existing = access, enrollment?.certificateDER == nil {
            throw DeviceIdentityError.notEnrolled
        }
        let tag = Data(("com.muxhaven.device-identity." + name).utf8)
        let label = "MuxHaven Device " + name
        let paired = try hasPairedRecords(namespace)
        var key = try keychain.key(tag: tag)
        if key == nil {
            guard case .create(let trustedApplications, let principals) = access else {
                throw DeviceIdentityError.enrolledKeyMissing
            }
            guard enrollment == nil, !paired else { throw DeviceIdentityError.enrolledKeyMissing }
            // Reserve enrollment before touching Keychain. An interrupted attempt cannot silently replace a key.
            enrollment = Enrollment(spkiDER: nil, certificateDER: nil, principals: principals)
            try settings.write(enrollment!)
            key = try keychain.createKey(tag: tag, trustedApplications: trustedApplications)
        } else if enrollment == nil && paired {
            // With paired records but no marker we cannot prove that this key was the enrolled key.
            throw DeviceIdentityError.enrollmentMismatch
        }
        if let enrollment, case .create(_, let principals) = access {
            // Re-enrollment must not silently claim new principals: changing the
            // existing key's effective ACL is not implemented and must never
            // replace the one enrolled key.
            guard enrollment.principals == principals else {
                throw DeviceIdentityError.enrollmentMismatch
            }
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
            try settings.write(Enrollment(spkiDER: spki, certificateDER: issued,
                                          principals: enrollment?.principals))
            der = issued
        }
        guard let der, let certificate = try keychain.certificate(label: label, matching: der),
              let identity = SecIdentityCreate(nil, certificate, key) else { throw DeviceIdentityError.invalidCertificate }
        // Also seals an existing same-tag key after an interrupted first enrollment, without replacing it.
        if enrollment?.spkiDER == nil {
            try settings.write(Enrollment(spkiDER: spki, certificateDER: der,
                                          principals: enrollment?.principals))
        }
        return try DeviceTLSIdentity(deviceID: DeviceCertificate.deviceID(certificateDER: der), certificateDER: der, identity: identity)
    }

    /// Validates the publication evidence and returns the only two executables
    /// that may use the enrolled key. Production evidence is fully checked but
    /// then refused before any settings or Keychain mutation.
    private func verifiedAccess(_ evidence: DeviceIdentityEnrollmentEvidence) throws -> IdentityAccess {
        try Self.validateNamespace(evidence.namespace)
        let production = evidence.desktopTrust.kind == .developerID
        let desktopBundle = try Self.appBundle(evidence.desktopBundle)
        let hostBundle = try Self.appBundle(evidence.hostBundle)
        guard desktopBundle != hostBundle else { throw DeviceIdentityError.invalidEnrollmentEvidence }
        let desktopExecutable = try Self.desktopExecutable(in: desktopBundle)
        let hostExecutable = try Self.hostExecutable(in: hostBundle)
        try Self.validateTrust(evidence, production: production)

        let desktopExpectation = HostCodeSignatureExpectation(
            identifier: evidence.desktopTrust.identifier,
            kind: evidence.desktopTrust.kind,
            teamIdentifier: evidence.desktopTrust.teamIdentifier)
        let hostExpectation = HostCodeSignatureExpectation(
            identifier: evidence.hostTrust.main.identifier,
            kind: evidence.hostTrust.main.kind,
            teamIdentifier: evidence.hostTrust.main.teamIdentifier)
        let verifiedDesktop: HostCodeSignatureTrust
        let verifiedHost: HostSupportBundleTrust
        do {
            verifiedDesktop = try codeVerifier.desktopTrust(bundle: desktopBundle,
                                                            expectation: desktopExpectation)
            verifiedHost = try codeVerifier.publishedHostTrust(bundle: hostBundle,
                                                               expectation: hostExpectation)
        } catch {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        guard verifiedDesktop == evidence.desktopTrust,
              verifiedHost == evidence.hostTrust else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }

        if production { throw DeviceIdentityError.signedProductionACLUnverified }
        let principals = [
            Self.principal(executable: desktopExecutable.path, trust: evidence.desktopTrust,
                           codeDirectoryHash: nil),
            Self.principal(executable: hostExecutable.path, trust: evidence.hostTrust.hostExecutable,
                           codeDirectoryHash: evidence.hostTrust.hostExecutableIdentity.codeDirectoryHash)
        ]
        return .create(trustedApplications: [desktopExecutable.path, hostExecutable.path],
                       principals: principals)
    }

    private static func principal(executable: String, trust: HostCodeSignatureTrust,
                                  codeDirectoryHash: String?) -> EnrollmentPrincipal {
        EnrollmentPrincipal(executable: executable, kind: trust.kind == .developerID ? .developerID : .adHoc,
                            identifier: trust.identifier, teamIdentifier: trust.teamIdentifier,
                            codeDirectoryHash: codeDirectoryHash)
    }

    private static func validateTrust(_ evidence: DeviceIdentityEnrollmentEvidence,
                                      production: Bool) throws {
        let desktop = evidence.desktopTrust
        let host = evidence.hostTrust
        let kind: HostCodeSignatureKind = production ? .developerID : .adHoc
        guard desktop.identifier == evidence.namespace,
              desktop.kind == kind,
              host.main.kind == kind,
              host.hostExecutable.kind == kind,
              host.hookExecutable.kind == kind,
              host.hostExecutableIdentity.isWellFormed else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        let prefix = evidence.namespace + ".hostruntime."
        guard host.main.identifier.hasPrefix(prefix),
              (try? HostBuildKey(rawValue: String(host.main.identifier.dropFirst(prefix.count)))) != nil else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        if production {
            guard evidence.namespace == HostDeploymentNamespace.production,
                  let team = desktop.teamIdentifier, !team.isEmpty,
                  host.main.teamIdentifier == team,
                  host.hostExecutable.teamIdentifier == team,
                  host.hookExecutable.teamIdentifier == team else {
                throw DeviceIdentityError.invalidEnrollmentEvidence
            }
        } else {
            guard evidence.namespace != HostDeploymentNamespace.production,
                  desktop.teamIdentifier == nil,
                  host.main.teamIdentifier == nil,
                  host.hostExecutable.teamIdentifier == nil,
                  host.hookExecutable.teamIdentifier == nil else {
                throw DeviceIdentityError.invalidEnrollmentEvidence
            }
        }
    }

    private static func validateNamespace(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 256, !value.utf8.contains(0) else {
            throw DeviceIdentityError.invalidNamespace
        }
    }

    private static func appBundle(_ value: URL) throws -> URL {
        let url = value.standardizedFileURL
        guard value.isFileURL, value.host == nil || value.host == "",
              value.path.hasPrefix("/"), !value.path.contains("\0"),
              url.path != "/", url.pathExtension == "app" else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        return URL(fileURLWithPath: url.path, isDirectory: true)
    }

    private static func desktopExecutable(in bundle: URL) throws -> URL {
        let data = try regularData(bundle.appendingPathComponent("Contents/Info.plist"), limit: 65_536)
        guard let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let name = info["CFBundleExecutable"] as? String,
              !name.isEmpty, name.utf8.count <= 255,
              name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        let executable = bundle.appendingPathComponent("Contents/MacOS/" + name).standardizedFileURL
        guard executable.path.hasPrefix(bundle.path + "/"),
              isRegularExecutable(executable),
              Bundle(url: bundle)?.executableURL?.standardizedFileURL == executable else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        return executable
    }

    private static func regularData(_ url: URL, limit: Int) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DeviceIdentityError.invalidEnrollmentEvidence }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= off_t(limit) else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        guard count == data.count else { throw DeviceIdentityError.invalidEnrollmentEvidence }
        return data
    }

    private static func hostExecutable(in bundle: URL) throws -> URL {
        let executable = bundle.appendingPathComponent("Contents/MacOS/muxhaven-host")
            .standardizedFileURL
        guard executable.path.hasPrefix(bundle.path + "/"),
              isRegularExecutable(executable) else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        return executable
    }

    private static func isRegularExecutable(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
            && info.st_mode & S_IFMT == S_IFREG
            && FileManager.default.isExecutableFile(atPath: url.path)
    }
}

private enum IdentityAccess {
    case existing
    case create(trustedApplications: [String], principals: [EnrollmentPrincipal])
}

/// Only external Security operations are injectable; enrollment and certificate policy always run unchanged.
protocol DeviceKeychain {
    func key(tag: Data) throws -> SecKey?
    func createKey(tag: Data, trustedApplications: [String]) throws -> SecKey
    func certificate(label: String, matching der: Data) throws -> SecCertificate?
    func storeCertificate(_ certificate: SecCertificate, label: String) throws
}

/// External code-signature verification is injectable only for isolated tests;
/// the default reads Security for the exact expected identity.
protocol DeviceIdentityCodeVerifying {
    func desktopTrust(bundle: URL,
                      expectation: HostCodeSignatureExpectation) throws -> HostCodeSignatureTrust
    func publishedHostTrust(bundle: URL,
                            expectation: HostCodeSignatureExpectation) throws -> HostSupportBundleTrust
}

struct SecurityDeviceIdentityCodeVerifier: DeviceIdentityCodeVerifying {
    func desktopTrust(bundle: URL,
                      expectation: HostCodeSignatureExpectation) throws -> HostCodeSignatureTrust {
        try HostCodeSignatureVerifier.trust(of: bundle, expectation: expectation)
    }

    func publishedHostTrust(bundle: URL,
                            expectation: HostCodeSignatureExpectation) throws -> HostSupportBundleTrust {
        try HostCodeSignatureVerifier.supportBundle(at: bundle, expectation: expectation)
    }
}

/// Immutable Keychain handle; Security serializes operations on the handle.
/// Trusted application paths are supplied once per key creation and are never
/// stored as ambient authority for a later process.
final class SecurityDeviceKeychain: DeviceKeychain, @unchecked Sendable {
    private let keychain: SecKeychain?

    init(keychain: SecKeychain?) {
        self.keychain = keychain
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

    func createKey(tag: Data, trustedApplications: [String]) throws -> SecKey {
        guard !trustedApplications.isEmpty else { throw DeviceIdentityError.invalidKey }
        let applications = try trustedApplications.map { path -> SecTrustedApplication in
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
                                          kSecAttrIsExtractable as String: false,
                                          kSecAttrIsSensitive as String: true]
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

private struct EnrollmentPrincipal: Codable, Equatable {
    enum Kind: String, Codable {
        case adHoc, developerID
    }

    let executable: String
    let kind: Kind
    let identifier: String
    let teamIdentifier: String?
    let codeDirectoryHash: String?

    var isWellFormed: Bool {
        let hash = codeDirectoryHash ?? ""
        return executable.hasPrefix("/")
            && !executable.utf8.contains(0)
            && executable.utf8.count <= 4096
            && !identifier.isEmpty
            && identifier.utf8.count <= 1024
            && (teamIdentifier?.utf8.count ?? 0) <= 64
            && (codeDirectoryHash == nil
                || (hash.utf8.count == 40
                    && hash.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef").contains($0) }))
    }
}

private struct Enrollment: Codable {
    let spkiDER: Data?
    let certificateDER: Data?
    let principals: [EnrollmentPrincipal]?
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
                  state.spkiDER.map({ $0.count <= 256 }) ?? true,
                  state.principals.map({ $0.count == 2 && $0.allSatisfy(\.isWellFormed) }) ?? true else {
                throw DeviceIdentityError.invalidSettings
            }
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
