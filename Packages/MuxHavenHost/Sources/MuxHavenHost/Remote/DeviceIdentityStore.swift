import Foundation

#if os(macOS)
import CryptoKit
import Darwin
import Security
import X509
import MuxHavenCore
import MuxHavenIngress

/// Handoff from the owner of managed publication verification, not a request to
/// trust an arbitrary bundle. Pass the URL, trust and tree check from the SAME
/// deployment verification. The check must compare against the captured tree,
/// not accept whichever publication is currently at the URL.
package struct DeviceIdentityEnrollmentEvidence: Sendable {
    let namespace: String
    let hostBundle: URL
    let hostTrust: HostSupportBundleTrust
    let publicationIsUnchanged: @Sendable () throws -> Bool

    package init(namespace: String, hostBundle: URL, hostTrust: HostSupportBundleTrust,
                 publicationIsUnchanged: @escaping @Sendable () throws -> Bool) {
        self.namespace = namespace
        self.hostBundle = hostBundle
        self.hostTrust = hostTrust
        self.publicationIsUnchanged = publicationIsUnchanged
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
    /// handle explicitly. Use a separate development Keychain for ad-hoc
    /// enrollment. Paths, argv and environment are not signing authority.
    ///
    /// `directory` must be the durable per-installation settings directory
    /// shared by the desktop and every managed Host build. Changing the active
    /// build, runtime registration or deployment selection must not move this
    /// directory or the namespace-keyed identity, pairings or grants.
    public init(directory: URL, keychain: SecKeychain,
                hasPairedRecords: @escaping (String) throws -> Bool) {
        self.directory = directory
        self.keychain = SecurityDeviceKeychain(keychain: keychain)
        self.codeVerifier = SecurityDeviceIdentityCodeVerifier()
        self.hasPairedRecords = hasPairedRecords
    }

    /// The administration path authenticates before opening the default Keychain
    /// and only reads existing enrollment. An expired certificate needs separate renewal.
    static func readHostEnrollment(directory: URL, namespace: String) throws -> DeviceTLSIdentity {
        let verifier = SecurityDeviceIdentityCodeVerifier()
        let running = try developmentCode(namespace: namespace, verifier: verifier)
        var handle: SecKeychain?
        let status = SecKeychainCopyDefault(&handle)
        guard status == errSecSuccess, let handle else { throw DeviceIdentityError.security(status) }
        let store = DeviceIdentityStore(directory: directory, keychain: handle, hasPairedRecords: { _ in true })
        return try store.load(namespace: namespace, now: Date(), access: .readOnly(principal(running)))
    }

    init(directory: URL, keychain: any DeviceKeychain,
         verifier: any DeviceIdentityCodeVerifying,
         hasPairedRecords: @escaping (String) throws -> Bool) {
        self.directory = directory
        self.keychain = keychain
        self.codeVerifier = verifier
        self.hasPairedRecords = hasPairedRecords
    }

    /// Owner-scoped LAN enrollment. Authenticate the loaded desktop and require
    /// the managed Host publication to match the owner's deployment evidence.
    ///
    /// Development is the only lane that creates a key today. Signed production
    /// fails with `.signedProductionACLUnverified`: a `SecTrustedApplication`
    /// created from a verified path does not prove the resulting effective ACL
    /// rejects a different code hash at the same path after replacement. That
    /// lane stays closed until a disposable signed trial establishes the exact
    /// ACL behavior.
    package func enroll(_ evidence: DeviceIdentityEnrollmentEvidence) throws -> DeviceTLSIdentity {
        let access = try verifiedAccess(evidence, running: developmentCode(namespace: evidence.namespace))
        return try load(namespace: evidence.namespace, now: Date(), access: access)
    }

    /// Reopens the exact identity already enrolled for `namespace`. This is the
    /// background Host path: it needs no desktop evidence and never creates or
    /// replaces a key when the Keychain item is missing or inaccessible.
    public func loadEnrolled(namespace: String) throws -> DeviceTLSIdentity {
        try reopen(namespace: namespace, now: Date())
    }

    /// Renews the certificate for the exact enrolled key without replacing it.
    public func renewEnrolled(namespace: String, now: Date) throws -> DeviceTLSIdentity {
        try reopen(namespace: namespace, now: now)
    }

    private func reopen(namespace: String, now: Date) throws -> DeviceTLSIdentity {
        let running = try developmentCode(namespace: namespace)
        return try load(namespace: namespace, now: now, access: .existing(Self.principal(running)))
    }

    private func developmentCode(namespace: String) throws -> HostPeerCodeIdentity {
        try Self.developmentCode(namespace: namespace, verifier: codeVerifier)
    }

    private static func developmentCode(namespace: String,
                                        verifier: any DeviceIdentityCodeVerifying) throws -> HostPeerCodeIdentity {
        guard let running = try? verifier.runningCode() else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        // Classify the authenticated process, never the requested namespace or
        // an old marker. Signed code cannot downgrade into development access.
        if running.trust.kind == .developerID { throw DeviceIdentityError.signedProductionACLUnverified }
        guard namespace == HostDeploymentNamespace.development, running.trust.teamIdentifier == nil,
              Self.principal(running).isWellFormed else { throw DeviceIdentityError.invalidEnrollmentEvidence }
        return running
    }

    private func load(namespace: String, now: Date, access: IdentityAccess) throws -> DeviceTLSIdentity {
        try Self.validateNamespace(namespace)
        let name = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
        let settings = try IdentitySettings(directory: directory, name: name, readOnly: access.isReadOnly)
        let enrollment = try settings.read()
        let tag = Data(("com.muxhaven.device-identity." + name).utf8)
        let label = "MuxHaven Device " + name
        let key: SecKey
        let principals: [EnrollmentPrincipal]
        if let enrollment {
            // No migration from legacy or interrupted markers: neither proves
            // the current key was created with these exact principals.
            guard enrollment.version == Enrollment.currentVersion,
                  enrollment.spkiDER != nil, enrollment.certificateDER != nil,
                  let enrolled = enrollment.principals, enrolled.allSatisfy(\.isWellFormed) else {
                throw DeviceIdentityError.enrollmentMismatch
            }
            switch access {
            case .existing(let running), .readOnly(let running):
                guard enrolled.contains(running) else { throw DeviceIdentityError.enrollmentMismatch }
            case .create(let verified, _):
                guard enrolled == verified else { throw DeviceIdentityError.enrollmentMismatch }
            }
            guard let existing = try keychain.key(tag: tag) else { throw DeviceIdentityError.enrolledKeyMissing }
            key = existing
            principals = enrolled
        } else {
            guard case .create(let verified, let evidence) = access else { throw DeviceIdentityError.notEnrolled }
            guard try keychain.key(tag: tag) == nil else { throw DeviceIdentityError.enrollmentMismatch }
            guard try !hasPairedRecords(namespace) else { throw DeviceIdentityError.enrolledKeyMissing }
            guard (try? codeVerifier.desktopOnDisk()).map(Self.principal) == verified.first,
                  (try? evidence.publicationIsUnchanged()) == true else {
                throw DeviceIdentityError.invalidEnrollmentEvidence
            }
            // Reserve before creation; an interrupted attempt is unavailable,
            // not permission to recover or replace a same-tag key.
            try settings.write(Enrollment(version: Enrollment.currentVersion, spkiDER: nil,
                                          certificateDER: nil, principals: verified))
            key = try keychain.createKey(tag: tag, trustedApplications: verified.map(\.executable))
            principals = verified
        }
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
            if !access.isReadOnly && parsed.notValidAfter.timeIntervalSince(now) <= 30 * 86_400 { der = nil }
            else { try DeviceCertificate.validate(certificateDER: existing, now: now) }
        }
        if der == nil {
            guard !access.isReadOnly else { throw DeviceIdentityError.invalidCertificate }
            let issued = try DeviceCertificate.issue(privateKey: key, now: now)
            guard let certificate = SecCertificateCreateWithData(nil, issued as CFData),
                  SecIdentityCreate(nil, certificate, key) != nil else { throw DeviceIdentityError.invalidCertificate }
            try keychain.storeCertificate(certificate, label: label)
            // A successful add must be reusable through an independent Keychain lookup.
            guard try keychain.certificate(label: label, matching: issued) != nil else { throw DeviceIdentityError.certificateMissing }
            try settings.write(Enrollment(version: Enrollment.currentVersion, spkiDER: spki,
                                          certificateDER: issued, principals: principals))
            der = issued
        }
        guard let der, let certificate = try keychain.certificate(label: label, matching: der),
              let identity = SecIdentityCreate(nil, certificate, key) else { throw DeviceIdentityError.invalidCertificate }
        return try DeviceTLSIdentity(deviceID: DeviceCertificate.deviceID(certificateDER: der), certificateDER: der, identity: identity)
    }

    private func verifiedAccess(_ evidence: DeviceIdentityEnrollmentEvidence,
                                running: HostPeerCodeIdentity) throws -> IdentityAccess {
        let host = evidence.hostTrust
        let prefix = HostDeploymentNamespace.development + ".hostruntime."
        guard running.trust.identifier == HostDeploymentNamespace.development,
              (try? codeVerifier.desktopOnDisk()) == running,
              host.main.identifier.hasPrefix(prefix),
              (try? HostBuildKey(rawValue: String(host.main.identifier.dropFirst(prefix.count)))) != nil,
              [host.main, host.hostExecutable, host.hookExecutable].allSatisfy({
                  $0.kind == .adHoc && $0.teamIdentifier == nil
              }), host.hostExecutableIdentity.isWellFormed else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        let hostBundle = try Self.appBundle(evidence.hostBundle)
        let hostExecutable = try Self.hostExecutable(in: hostBundle)
        let hostPrincipal = Self.principal(HostPeerCodeIdentity(
            trust: host.hostExecutable, codeDirectoryHash: host.hostExecutableIdentity.codeDirectoryHash,
            executable: hostExecutable))
        guard hostExecutable.path != running.executable.path, hostPrincipal.isWellFormed else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        try requireUnchangedPublication(evidence)
        return .create([Self.principal(running), hostPrincipal], evidence)
    }

    private func requireUnchangedPublication(_ evidence: DeviceIdentityEnrollmentEvidence) throws {
        let hostExpectation = HostCodeSignatureExpectation(
            identifier: evidence.hostTrust.main.identifier, kind: .adHoc, teamIdentifier: nil)
        guard (try? codeVerifier.publishedHostTrust(bundle: evidence.hostBundle.standardizedFileURL,
                                                    expectation: hostExpectation)) == evidence.hostTrust,
              (try? evidence.publicationIsUnchanged()) == true else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
    }

    private static func principal(_ code: HostPeerCodeIdentity) -> EnrollmentPrincipal {
        EnrollmentPrincipal(executable: code.executable.path, kind: .adHoc,
                            identifier: code.trust.identifier, teamIdentifier: code.trust.teamIdentifier,
                            codeDirectoryHash: code.codeDirectoryHash)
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
    case readOnly(EnrollmentPrincipal)
    case existing(EnrollmentPrincipal)
    case create([EnrollmentPrincipal], DeviceIdentityEnrollmentEvidence)

    var isReadOnly: Bool {
        if case .readOnly = self { return true }
        return false
    }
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
    func runningCode() throws -> HostPeerCodeIdentity
    func desktopOnDisk() throws -> HostPeerCodeIdentity
    func publishedHostTrust(bundle: URL,
                            expectation: HostCodeSignatureExpectation) throws -> HostSupportBundleTrust
}

struct SecurityDeviceIdentityCodeVerifier: DeviceIdentityCodeVerifying {
    func runningCode() throws -> HostPeerCodeIdentity {
        try HostCodeSignatureVerifier.runningCodeIdentity()
    }

    func desktopOnDisk() throws -> HostPeerCodeIdentity {
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        guard bundle.pathExtension == "app", let executable = Bundle.main.executableURL?.standardizedFileURL,
              executable.path.hasPrefix(bundle.path + "/Contents/MacOS/") else {
            throw DeviceIdentityError.invalidEnrollmentEvidence
        }
        let verified = try HostCodeSignatureVerifier.codeIdentity(of: bundle, expectation: .init(
            identifier: HostDeploymentNamespace.development, kind: .adHoc, teamIdentifier: nil))
        return HostPeerCodeIdentity(trust: verified.trust, codeDirectoryHash: verified.codeDirectoryHash,
                                    executable: executable)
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
    private let keychain: SecKeychain

    init(keychain: SecKeychain) {
        self.keychain = keychain
    }

    private func query(_ values: [String: Any]) -> [String: Any] {
        var query = values
        query[kSecMatchSearchList as String] = [keychain]
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return query
    }

    func key(tag: Data) throws -> SecKey? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query([
            kSecClass as String: kSecClassKey, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag as String: tag, kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw DeviceIdentityError.security(status) }
        guard let keys = result as? [SecKey], keys.count == 1 else {
            throw DeviceIdentityError.enrollmentMismatch
        }
        return keys[0]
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
        attributes[kSecUseKeychain as String] = keychain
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
        attributes[kSecUseKeychain as String] = keychain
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
        return kind == .adHoc && teamIdentifier == nil && executable.hasPrefix("/")
            && !executable.utf8.contains(0)
            && executable.utf8.count <= 4096
            && !identifier.isEmpty
            && identifier.utf8.count <= 1024
            && hash.utf8.count == 40
            && hash.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef").contains($0) }
    }
}

private struct Enrollment: Codable {
    static let currentVersion = 1

    let version: Int?
    let spkiDER: Data?
    let certificateDER: Data?
    let principals: [EnrollmentPrincipal]?
}

private final class IdentitySettings {
    private let directory: IngressDirectory
    private let name: String
    private let lock: Int32

    init(directory url: URL, name: String, readOnly: Bool) throws {
        self.directory = try IngressDirectory(url, create: !readOnly)
        self.name = name + ".json"
        let access = readOnly ? O_RDONLY : O_RDWR | O_CREAT
        lock = openat(directory.fd, name + ".lock", access | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw DeviceIdentityError.unsafeSettings }
        var info = stat()
        guard fstat(lock, &info) == 0, Self.safeFile(info),
              flock(lock, readOnly ? LOCK_SH | LOCK_NB : LOCK_EX) == 0 else {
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
                  state.principals.map({ $0.count == 2 }) ?? true else {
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
