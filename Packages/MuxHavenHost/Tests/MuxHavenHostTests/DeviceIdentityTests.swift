#if os(macOS)
import Foundation
import CryptoKit
import Security
import SwiftASN1
import X509
import MuxHavenCore
import Testing
@testable import MuxHavenHost

@Suite(.serialized)
struct DeviceIdentityTests {
    private typealias Fixture = DeviceIdentityFixture

    @Test func identitySurvivesReloadAndRenewal() throws {
        let fixture = try Fixture()
        let original = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        let reloaded = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        let certificate = try Certificate(derEncoded: Array(original.certificateDER))
        let renewalDate = certificate.notValidAfter.addingTimeInterval(-29 * 86_400)
        #expect(try fixture.store().renew(namespace: fixture.namespace, now: certificate.notValidBefore.addingTimeInterval(86_400)).certificateDER == original.certificateDER)
        let renewed = try fixture.store().renew(namespace: fixture.namespace, now: renewalDate)
        #expect(reloaded.deviceID == original.deviceID && renewed.deviceID == original.deviceID)
        #expect(renewed.certificateDER != original.certificateDER)
        let afterRestart = try fixture.store().renew(namespace: fixture.namespace, now: renewalDate)
        #expect(afterRestart.certificateDER == renewed.certificateDER)
        var key: SecKey?
        #expect(SecIdentityCopyPrivateKey(afterRestart.identity, &key) == errSecSuccess)
        let privateKey = try #require(key)
        let attributes = try #require(SecKeyCopyAttributes(privateKey) as? [String: Any])
        #expect(attributes[kSecAttrIsExtractable as String] as? Bool == false)
        var access: SecAccess?
        try #require(SecKeychainItemCopyAccess(privateKey as! SecKeychainItem, &access) == errSecSuccess)
        let keyAccess = try #require(access)
        let signingACLs = try #require(SecAccessCopyMatchingACLList(keyAccess, kSecACLAuthorizationSign) as? [SecACL])
        try #require(!signingACLs.isEmpty)
        for acl in signingACLs {
            var applications: CFArray?
            var description: CFString?
            var prompt = SecKeychainPromptSelector()
            try #require(SecACLCopyContents(acl, &applications, &description, &prompt) == errSecSuccess)
            // nil means all applications. The fixture allows only the current test executable.
            #expect((applications as? [SecTrustedApplication])?.count == 1)
        }
        // Real identity signs, and the persisted certificate verifies that signature.
        let bytes = Data("isolated certificate association".utf8)
        var error: Unmanaged<CFError>?
        let signature = try #require(SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256,
                                                          bytes as CFData, &error))
        let cert = try #require(SecCertificateCreateWithData(nil, afterRestart.certificateDER as CFData))
        let publicKey = try #require(SecCertificateCopyKey(cert))
        #expect(SecKeyVerifySignature(publicKey, .ecdsaSignatureMessageX962SHA256,
                                     bytes as CFData, signature, &error))
    }

    @Test func identitySurvivesProcessRestart() throws {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["MUXHAVEN_IDENTITY_TEST_ROOT"] {
            var keychain: SecKeychain?
            try #require(SecKeychainOpen(URL(fileURLWithPath: path).appendingPathComponent("test.keychain-db").path, &keychain) == errSecSuccess)
            let reopened = try #require(keychain)
            let store = DeviceIdentityStore(
                directory: URL(fileURLWithPath: path).appendingPathComponent("settings"),
                keychain: SecurityDeviceKeychain(keychain: reopened, applicationPaths: [nil]),
                hasPairedRecords: { _ in true })
            let identity = try store.loadOrCreate(namespace: #require(environment["MUXHAVEN_IDENTITY_TEST_NAMESPACE"]))
            #expect(identity.deviceID.fingerprint == environment["MUXHAVEN_IDENTITY_TEST_PIN"])
            #expect(Data(SHA256.hash(data: identity.certificateDER)).base64EncodedString() == environment["MUXHAVEN_IDENTITY_TEST_CERT"])
            var key: SecKey?
            #expect(SecIdentityCopyPrivateKey(identity.identity, &key) == errSecSuccess)
            let receipt = [identity.deviceID.fingerprint, Data(SHA256.hash(data: identity.certificateDER)).base64EncodedString()]
            try JSONEncoder().encode(receipt).write(to: URL(fileURLWithPath: path).appendingPathComponent("identity-restarted.json"))
            return
        }
        let fixture = try Fixture()
        let original = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        // The test bundle location is selected by the current SwiftPM layout; do not
        // hard-code an older .build/debug helper path.
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repository.deleteLastPathComponent() }
        var testBundle = Bundle.allBundles.first { $0.bundleURL.lastPathComponent == "MuxHavenHostTests.xctest" }?.bundleURL
        let knownLayouts = [".build/out/Products/Debug", ".build/debug", ".build/arm64-apple-macosx/debug"]
        for layout in knownLayouts where testBundle == nil {
            let candidate = repository.appendingPathComponent(layout).appendingPathComponent("MuxHavenHostTests.xctest")
            if FileManager.default.fileExists(atPath: candidate.path) { testBundle = candidate }
        }
        if testBundle == nil {
            let enumerator = FileManager.default.enumerator(at: repository.appendingPathComponent(".build"),
                                                            includingPropertiesForKeys: nil)
            while let entry = enumerator?.nextObject() as? URL {
                if entry.lastPathComponent == "MuxHavenHostTests.xctest" { testBundle = entry; break }
            }
        }
        guard let testBundle else { Issue.record("Test bundle not found"); return }
        let bundle = testBundle.appendingPathComponent("Contents/MacOS/MuxHavenHostTests").path
        process.arguments = ["--test-bundle-path", bundle, "--no-parallel", bundle,
                             "--testing-library", "swift-testing", "--filter", "DeviceIdentityTests/identitySurvivesProcessRestart"]
        var childEnvironment = environment
        childEnvironment["MUXHAVEN_IDENTITY_TEST_ROOT"] = fixture.root.path
        childEnvironment["MUXHAVEN_IDENTITY_TEST_NAMESPACE"] = fixture.namespace
        childEnvironment["MUXHAVEN_IDENTITY_TEST_PIN"] = original.deviceID.fingerprint
        childEnvironment["MUXHAVEN_IDENTITY_TEST_CERT"] = Data(SHA256.hash(data: original.certificateDER)).base64EncodedString()
        process.environment = childEnvironment
        let output = Pipe()
        process.standardOutput = output; process.standardError = output
        try process.run()
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, "Isolated child reload failed: \(log)")
        let receipt = try JSONDecoder().decode([String].self, from: Data(contentsOf: fixture.root.appendingPathComponent("identity-restarted.json")))
        #expect(receipt == [original.deviceID.fingerprint, Data(SHA256.hash(data: original.certificateDER)).base64EncodedString()])
    }

    @Test func hashesCanonicalSPKINotCertificate() throws {
        let fixture = try Fixture()
        let original = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        let certificate = try Certificate(derEncoded: Array(original.certificateDER))
        var spki = DER.Serializer()
        try spki.serialize(certificate.publicKey)
        #expect(original.deviceID.spkiSHA256 == Data(SHA256.hash(data: Data(spki.serializedBytes))))
        #expect(original.deviceID.spkiSHA256 != Data(SHA256.hash(data: original.certificateDER)))
        #expect(original.deviceID.spkiSHA256 != Data(SHA256.hash(data: Data(certificate.publicKey.subjectPublicKeyInfoBytes))))
        #expect(try DeviceCertificate.deviceID(certificateDER: original.certificateDER) == original.deviceID)
    }

    @Test func doesNotReplaceIdentityOnKeychainError() throws {
        let fixture = try Fixture()
        let original = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        let locked = LockedKeychain(underlying: fixture.boundary)
        #expect(throws: DeviceIdentityError.security(errSecInteractionNotAllowed)) {
            try fixture.store(boundary: locked).loadOrCreate(namespace: fixture.namespace)
        }
        #expect(locked.creations == 0)
        #expect(try fixture.store().loadOrCreate(namespace: fixture.namespace).deviceID == original.deviceID)
    }

    @Test func rejectsInvalidCertificateUsage() throws {
        let fixture = try Fixture()
        let identity = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        var key: SecKey?
        try #require(SecIdentityCopyPrivateKey(identity.identity, &key) == errSecSuccess)
        let signer = try Certificate.PrivateKey(#require(key))
        let name = try DistinguishedName { CommonName("Synthetic usage fixture") }
        let now = Date()
        let invalidUsages: [Certificate.Extensions] = [
            try .init {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(keyEncipherment: true))
                try ExtendedKeyUsage([.serverAuth, .clientAuth])
            },
            try .init {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
            }
        ]
        for extensions in invalidUsages {
            let invalid = try Certificate(version: .v3, serialNumber: .init(), publicKey: signer.publicKey,
                                          notValidBefore: now.addingTimeInterval(-60),
                                          notValidAfter: now.addingTimeInterval(86_400), issuer: name, subject: name,
                                          signatureAlgorithm: .ecdsaWithSHA256, extensions: extensions,
                                          issuerPrivateKey: signer)
            var der = DER.Serializer()
            try der.serialize(invalid)
            #expect(throws: DeviceIdentityError.invalidCertificate) {
                try DeviceCertificate.validate(certificateDER: Data(der.serializedBytes), now: now)
            }
        }
        var invalidSignature = identity.certificateDER
        invalidSignature[invalidSignature.count - 1] ^= 1
        for invalid in [invalidSignature, Data([0x30]), Data(repeating: 0, count: 16_385)] {
            #expect(throws: DeviceIdentityError.invalidCertificate) {
                try DeviceCertificate.validate(certificateDER: invalid, now: now)
            }
        }
        let valid = try Certificate(derEncoded: Array(identity.certificateDER))
        #expect(throws: DeviceIdentityError.invalidCertificate) {
            try DeviceCertificate.validate(certificateDER: identity.certificateDER, now: valid.notValidBefore.addingTimeInterval(-1))
        }
        #expect(throws: DeviceIdentityError.invalidCertificate) {
            try DeviceCertificate.validate(certificateDER: identity.certificateDER, now: valid.notValidAfter)
        }
    }

    @Test func rejectsMismatchedSignatureAlgorithmFields() throws {
        let fixture = try Fixture()
        let identity = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        var key: SecKey?
        try #require(SecIdentityCopyPrivateKey(identity.identity, &key) == errSecSuccess)
        let privateKey = try #require(key)
        let root = try DER.parse(Array(identity.certificateDER))
        guard case .constructed(let nodes) = root.content else { Issue.record("Expected certificate sequence"); return }
        let children = Array(nodes)
        var tbs = Array(children[0].encodedBytes)
        // Change only the signed TBSCertificate's declared algorithm to ecdsa-with-SHA384.
        let oid: [UInt8] = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]
        let range = try #require((0...(tbs.count - oid.count)).first(where: { Array(tbs[$0..<($0 + oid.count)]) == oid }))
        tbs[range + oid.count - 1] = 0x03
        var error: Unmanaged<CFError>?
        let signature = try #require(SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256,
                                                          Data(tbs) as CFData, &error))
        var serializer = DER.Serializer()
        try serializer.appendConstructedNode(identifier: .sequence) { output in
            output.serializeRawBytes(tbs)
            output.serializeRawBytes(children[1].encodedBytes)
            try output.serialize(ASN1BitString(bytes: Array(signature as Data)[...]))
        }
        #expect(throws: DeviceIdentityError.invalidCertificate) {
            try DeviceCertificate.validate(certificateDER: Data(serializer.serializedBytes), now: Date())
        }
    }

    @Test func issuanceNeverStartsInFuture() throws {
        let fixture = try Fixture()
        let identity = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        var key: SecKey?
        try #require(SecIdentityCopyPrivateKey(identity.identity, &key) == errSecSuccess)
        let now = Date(timeIntervalSince1970: 1_700_000_000.75)
        let der = try DeviceCertificate.issue(privateKey: #require(key), now: now)
        try DeviceCertificate.validate(certificateDER: der, now: now)
        let certificate = try Certificate(derEncoded: Array(der))
        #expect(certificate.notValidBefore <= now)
        #expect(certificate.notValidAfter.timeIntervalSince(certificate.notValidBefore) == 365 * 86_400)
    }

    @Test func enrollmentAndPairedRecordsPreventReplacement() throws {
        let fixture = try Fixture()
        _ = try fixture.store().loadOrCreate(namespace: fixture.namespace)
        let missing = MissingKeychain()
        #expect(throws: DeviceIdentityError.enrolledKeyMissing) {
            try fixture.store(boundary: missing).loadOrCreate(namespace: fixture.namespace)
        }
        let fresh = try Fixture()
        #expect(throws: DeviceIdentityError.enrolledKeyMissing) {
            try fresh.store(boundary: missing, paired: true).loadOrCreate(namespace: fresh.namespace)
        }
        #expect(missing.creations == 0)
    }

    private final class LockedKeychain: DeviceKeychain {
        let underlying: any DeviceKeychain
        var creations = 0
        init(underlying: any DeviceKeychain) { self.underlying = underlying }
        func key(tag: Data) throws -> SecKey? { throw DeviceIdentityError.security(errSecInteractionNotAllowed) }
        func createKey(tag: Data) throws -> SecKey { creations += 1; return try underlying.createKey(tag: tag) }
        func certificate(label: String, matching der: Data) throws -> SecCertificate? { try underlying.certificate(label: label, matching: der) }
        func storeCertificate(_ certificate: SecCertificate, label: String) throws { try underlying.storeCertificate(certificate, label: label) }
    }
    private final class MissingKeychain: DeviceKeychain {
        var creations = 0
        func key(tag: Data) throws -> SecKey? { nil }
        func createKey(tag: Data) throws -> SecKey { creations += 1; throw DeviceIdentityError.security(errSecInternalError) }
        func certificate(label: String, matching der: Data) throws -> SecCertificate? { nil }
        func storeCertificate(_ certificate: SecCertificate, label: String) throws { throw DeviceIdentityError.security(errSecInternalError) }
    }
}
#endif
