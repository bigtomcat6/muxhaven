import Foundation
import MuxHavenCore

public enum DeviceIdentityError: Error, Equatable {
    case unsupportedPlatform, invalidNamespace, invalidCertificate, invalidKey
    case enrolledKeyMissing, enrollmentMismatch, certificateMissing, unsafeSettings, invalidSettings
    /// The enrollment evidence did not describe the exact verified production
    /// App plus managed Host publication, or the code verifier disagreed.
    case invalidEnrollmentEvidence
    /// The background Host reopened before any completed enrollment existed.
    case notEnrolled
    /// Signed production enrollment stays closed until a disposable signed trial
    /// proves the effective Keychain ACL pins the exact code hash and rejects a
    /// same-path replacement. `SecTrustedApplicationCreateFromPath` alone does
    /// not establish that.
    case signedProductionACLUnverified
    case security(Int32)
}

#if os(macOS)
import CryptoKit
import Security
import SwiftASN1
import X509

/// A Keychain-backed identity. The private key is never represented as application bytes.
/// All fields are immutable. SecIdentity has no mutation API: consumers retain/copy its
/// certificate/key handles or hand it to TLS. Enrollment/renewal are separately serialized
/// by the store's file lock and never mutate this identity or replace its private key.
/// The SDK does not annotate SecIdentity as Sendable, so this immutable wrapper owns that guarantee.
public struct DeviceTLSIdentity: @unchecked Sendable {
    public let deviceID: DeviceID
    public let certificateDER: Data
    public let identity: SecIdentity
}

public enum DeviceCertificate {
    public static func deviceID(certificateDER: Data) throws -> DeviceID {
        let certificate = try parse(certificateDER)
        return try deviceID(publicKey: certificate.publicKey)
    }

    /// Pinned TLS still checks certificate dates, signature and usage; it does not install a trust root.
    public static func validate(certificateDER: Data, now: Date) throws {
        let certificate = try parse(certificateDER)
        guard now >= certificate.notValidBefore, now < certificate.notValidAfter else {
            throw DeviceIdentityError.invalidCertificate
        }
    }

    static func deviceID(publicKey: Certificate.PublicKey) throws -> DeviceID {
        let spki = try canonicalSPKI(publicKey)
        return try DeviceID(spkiSHA256: Data(SHA256.hash(data: spki)))
    }

    static func canonicalSPKI(_ publicKey: Certificate.PublicKey) throws -> Data {
        var serializer = DER.Serializer()
        try serializer.serialize(publicKey)
        let der = Data(serializer.serializedBytes)
        // MuxHaven's device identity algorithm is deliberately limited to P-256.
        guard (try? CryptoKit.P256.Signing.PublicKey(derRepresentation: der)) != nil else {
            throw DeviceIdentityError.invalidCertificate
        }
        return der
    }

    static func parse(_ der: Data) throws -> Certificate {
        do {
            guard !der.isEmpty, der.count <= 16_384 else { throw DeviceIdentityError.invalidCertificate }
            let certificate = try Certificate(derEncoded: Array(der))
            let usage = try certificate.extensions.keyUsage
            let extended = try certificate.extensions.extendedKeyUsage
            guard certificate.version == .v3, certificate.signatureAlgorithm == .ecdsaWithSHA256,
                  certificate.subject == certificate.issuer,
                  usage == KeyUsage(digitalSignature: true),
                  let extended, extended.contains(.clientAuth), extended.contains(.serverAuth),
                  try certificate.extensions.basicConstraints == .notCertificateAuthority,
                  certificate.publicKey.isValidSignature(certificate.signature, for: certificate) else {
                throw DeviceIdentityError.invalidCertificate
            }
            for ext in certificate.extensions where ext.critical {
                guard ext.oid == .X509ExtensionID.keyUsage || ext.oid == .X509ExtensionID.basicConstraints ||
                        ext.oid == .X509ExtensionID.extendedKeyUsage else { throw DeviceIdentityError.invalidCertificate }
            }
            // X509's parser exposes the outer algorithm but does not compare it with the
            // signed TBSCertificate algorithm. Both must be the same canonical DER value.
            let root = try DER.parse(Array(der))
            guard case .constructed(let outerNodes) = root.content else { throw DeviceIdentityError.invalidCertificate }
            let outer = Array(outerNodes)
            guard outer.count == 3, case .constructed(let tbsNodes) = outer[0].content else {
                throw DeviceIdentityError.invalidCertificate
            }
            let tbs = Array(tbsNodes)
            // The v3 version field precedes serialNumber and signature.
            guard tbs.count >= 3, tbs[2].encodedBytes.elementsEqual(outer[1].encodedBytes) else {
                throw DeviceIdentityError.invalidCertificate
            }
            _ = try canonicalSPKI(certificate.publicKey)
            return certificate
        } catch { throw DeviceIdentityError.invalidCertificate }
    }

    static func issue(privateKey: SecKey, now: Date) throws -> Data {
        // The pinned X509 initializer extracts only the PUBLIC key and signs through SecKey.
        let signer = try Certificate.PrivateKey(privateKey)
        let name = try DistinguishedName { CommonName("MuxHaven Device") }
        // X.509 dates have whole-second precision. Round down so issuance cannot start in the future.
        let start = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970))
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: signer.publicKey,
            notValidBefore: start, notValidAfter: start.addingTimeInterval(365 * 86_400),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: .init {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.clientAuth, .serverAuth])
            }, issuerPrivateKey: signer
        )
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return Data(serializer.serializedBytes)
    }
}
#else
/// LAN transport is unsupported on this platform; no alternative TLS implementation is selected.
public enum DeviceCertificate {
    public static func deviceID(certificateDER: Data) throws -> DeviceID {
        throw DeviceIdentityError.unsupportedPlatform
    }
}
#endif
