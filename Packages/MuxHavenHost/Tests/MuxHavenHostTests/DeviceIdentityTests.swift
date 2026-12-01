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
        let original = try fixture.store().enroll(fixture.enrollmentEvidence)
        let reloaded = try fixture.store().loadEnrolled(namespace: fixture.namespace)
        let certificate = try Certificate(derEncoded: Array(original.certificateDER))
        let renewalDate = certificate.notValidAfter.addingTimeInterval(-29 * 86_400)
        #expect(try fixture.store().renewEnrolled(namespace: fixture.namespace, now: certificate.notValidBefore.addingTimeInterval(86_400)).certificateDER == original.certificateDER)
        let renewed = try fixture.store().renewEnrolled(namespace: fixture.namespace, now: renewalDate)
        #expect(reloaded.deviceID == original.deviceID && renewed.deviceID == original.deviceID)
        #expect(renewed.certificateDER != original.certificateDER)
        let afterRestart = try fixture.store().renewEnrolled(namespace: fixture.namespace, now: renewalDate)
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
            // nil means all applications. The enrollment allows only the exact
            // verified desktop and managed Host executables.
            #expect((applications as? [SecTrustedApplication])?.count == 2)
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
                keychain: reopened,
                hasPairedRecords: { _ in true })
            let identity = try store.loadEnrolled(namespace: #require(environment["MUXHAVEN_IDENTITY_TEST_NAMESPACE"]))
            #expect(identity.deviceID.fingerprint == environment["MUXHAVEN_IDENTITY_TEST_PIN"])
            #expect(Data(SHA256.hash(data: identity.certificateDER)).base64EncodedString() == environment["MUXHAVEN_IDENTITY_TEST_CERT"])
            var key: SecKey?
            #expect(SecIdentityCopyPrivateKey(identity.identity, &key) == errSecSuccess)
            let receipt = [identity.deviceID.fingerprint, Data(SHA256.hash(data: identity.certificateDER)).base64EncodedString()]
            try JSONEncoder().encode(receipt).write(to: URL(fileURLWithPath: path).appendingPathComponent("identity-restarted.json"))
            return
        }
        let fixture = try Fixture()
        let original = try fixture.store().enroll(fixture.enrollmentEvidence)
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        // The current test helper receives the bundle executable path on its command line.
        // Prefer it over guessing SwiftPM's evolving .build layout.
        let arguments = ProcessInfo.processInfo.arguments
        let bundle: String
        if let index = arguments.firstIndex(of: "--test-bundle-path"), arguments.indices.contains(index + 1) {
            bundle = arguments[index + 1]
        } else {
            var repository = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { repository.deleteLastPathComponent() }
            let fallbacks = [".build/out/Products/Debug", ".build/debug", ".build/arm64-apple-macosx/debug"]
                .map { repository.appendingPathComponent($0).appendingPathComponent("MuxHavenHostTests.xctest/Contents/MacOS/MuxHavenHostTests") }
            guard let fallback = fallbacks.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
                Issue.record("Test bundle not found")
                return
            }
            bundle = fallback.path
        }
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

    @Test func managedHostReopensEnrolledIdentityWithoutDesktopEvidence() throws {
        let fixture = try Fixture()
        let enrolled = try fixture.store().enroll(fixture.enrollmentEvidence)
        try FileManager.default.removeItem(at: fixture.desktopBundle)
        let before = (fixture.verifier.desktopCalls, fixture.verifier.hostCalls)
        // The background Host knows only its settings directory, Keychain handle and
        // namespace. It neither locates the desktop nor supplies enrollment evidence.
        let store = DeviceIdentityStore(directory: fixture.settingsDirectory,
                                        keychain: fixture.keychain,
                                        hasPairedRecords: { _ in true })
        let reopened = try store.loadEnrolled(namespace: fixture.namespace)
        #expect(reopened.deviceID == enrolled.deviceID)
        #expect(reopened.certificateDER == enrolled.certificateDER)
        #expect(fixture.verifier.desktopCalls == before.0)
        #expect(fixture.verifier.hostCalls == before.1)
    }

    @Test func signedProductionEnrollmentStaysClosed() throws {
        let fixture = try Fixture(lane: .production)
        let recording = RecordingKeychain(underlying: fixture.boundary)
        #expect(throws: DeviceIdentityError.signedProductionACLUnverified) {
            try fixture.store(boundary: recording).enroll(fixture.enrollmentEvidence)
        }
        // The verified desktop/Host evidence was checked, but no Keychain item or
        // enrollment marker may be created while the effective signed ACL cannot
        // be proven to pin the exact code hash after a same-path replacement.
        #expect(fixture.verifier.desktopCalls == 1)
        #expect(fixture.verifier.hostCalls == 1)
        #expect(recording.creations == 0 && recording.lookups == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.settingsDirectory.path))
    }

    @Test func enrollmentTrustsOnlyVerifiedPrincipals() throws {
        let fixture = try Fixture()
        let recording = RecordingKeychain(underlying: fixture.boundary)
        let identity = try fixture.store(boundary: recording).enroll(fixture.enrollmentEvidence)
        #expect(try fixture.store().loadEnrolled(namespace: fixture.namespace).deviceID == identity.deviceID)
        #expect(recording.creations == 1)
        #expect(recording.trustedApplications == [fixture.desktopExecutable.path,
                                                  fixture.hostExecutable.path])
        #expect(Set(recording.trustedApplications) == [fixture.desktopExecutable.path,
                                                       fixture.hostExecutable.path])
    }

    @Test func repeatedEnrollmentKeepsOneKey() throws {
        let fixture = try Fixture()
        let first = try fixture.store().enroll(fixture.enrollmentEvidence)
        let recording = RecordingKeychain(underlying: fixture.boundary)
        let second = try fixture.store(boundary: recording).enroll(fixture.enrollmentEvidence)
        #expect(second.deviceID == first.deviceID)
        #expect(second.certificateDER == first.certificateDER)
        #expect(recording.creations == 0)
        #expect(try fixture.store().loadEnrolled(namespace: fixture.namespace).deviceID == first.deviceID)
    }

    @Test func buildChangeFailsClosedWithoutMovingKey() throws {
        let fixture = try Fixture()
        let first = try fixture.store().enroll(fixture.enrollmentEvidence)
        let next = try fixture.additionalHostBuild()
        let evidence = DeviceIdentityEnrollmentEvidence(namespace: fixture.namespace,
                                                        desktopBundle: fixture.desktopBundle,
                                                        desktopTrust: fixture.desktopTrust,
                                                        hostBundle: next.bundle,
                                                        hostTrust: next.trust)
        let recording = RecordingKeychain(underlying: fixture.boundary)
        // Changing the active managed build cannot rewrite the existing key's
        // effective ACL through this unattended path. Keep the one key and fail
        // visibly instead of claiming the new principals were allowed.
        #expect(throws: DeviceIdentityError.enrollmentMismatch) {
            try fixture.store(boundary: recording).enroll(evidence)
        }
        #expect(recording.creations == 0)
        #expect(try fixture.store().loadEnrolled(namespace: fixture.namespace).deviceID == first.deviceID)
    }

    @Test func reopenNeverCreatesOrReplacesMissingIdentity() throws {
        let fixture = try Fixture()
        let missing = MissingKeychain()
        #expect(throws: DeviceIdentityError.notEnrolled) {
            try fixture.store(boundary: missing).loadEnrolled(namespace: fixture.namespace)
        }
        #expect(missing.lookups == 0 && missing.creations == 0)

        let original = try fixture.store().enroll(fixture.enrollmentEvidence)
        let missingAfterEnrollment = MissingKeychain()
        #expect(throws: DeviceIdentityError.enrolledKeyMissing) {
            try fixture.store(boundary: missingAfterEnrollment).loadEnrolled(namespace: fixture.namespace)
        }
        #expect(missingAfterEnrollment.creations == 0)

        let locked = LockedKeychain(underlying: fixture.boundary)
        #expect(throws: DeviceIdentityError.security(errSecInteractionNotAllowed)) {
            try fixture.store(boundary: locked).loadEnrolled(namespace: fixture.namespace)
        }
        #expect(locked.creations == 0)
        #expect(try fixture.store().loadEnrolled(namespace: fixture.namespace).deviceID == original.deviceID)
    }

    @Test func rejectsInconsistentEnrollmentEvidence() throws {
        let development = try Fixture()
        var malformed = development.enrollmentEvidence
        malformed = DeviceIdentityEnrollmentEvidence(
            namespace: malformed.namespace,
            desktopBundle: malformed.desktopBundle,
            desktopTrust: malformed.desktopTrust,
            hostBundle: malformed.hostBundle,
            hostTrust: HostSupportBundleTrust(
                main: malformed.hostTrust.main,
                hostExecutable: malformed.hostTrust.hostExecutable,
                hookExecutable: malformed.hostTrust.hookExecutable,
                hostExecutableIdentity: HostExecutableCodeIdentity(
                    architecture: .arm64, codeDirectoryHash: String(repeating: "d", count: 39))))
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try development.store().enroll(malformed)
        }

        let production = try Fixture(lane: .production)
        let evidence = production.enrollmentEvidence
        let wrongTeam = DeviceIdentityEnrollmentEvidence(
            namespace: evidence.namespace,
            desktopBundle: evidence.desktopBundle,
            desktopTrust: evidence.desktopTrust,
            hostBundle: evidence.hostBundle,
            hostTrust: HostSupportBundleTrust(
                main: evidence.hostTrust.main,
                hostExecutable: HostCodeSignatureTrust(
                    kind: evidence.hostTrust.hostExecutable.kind,
                    identifier: evidence.hostTrust.hostExecutable.identifier,
                    teamIdentifier: "ZZZZZ99999"),
                hookExecutable: evidence.hostTrust.hookExecutable,
                hostExecutableIdentity: evidence.hostTrust.hostExecutableIdentity))
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try production.store().enroll(wrongTeam)
        }

        development.verifier.host.removeAll()
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try development.store().enroll(development.enrollmentEvidence)
        }
    }

    @Test func hashesCanonicalSPKINotCertificate() throws {
        let fixture = try Fixture()
        let original = try fixture.store().enroll(fixture.enrollmentEvidence)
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
        let original = try fixture.store().enroll(fixture.enrollmentEvidence)
        let locked = LockedKeychain(underlying: fixture.boundary)
        #expect(throws: DeviceIdentityError.security(errSecInteractionNotAllowed)) {
            try fixture.store(boundary: locked).loadEnrolled(namespace: fixture.namespace)
        }
        #expect(locked.creations == 0)
        #expect(try fixture.store().loadEnrolled(namespace: fixture.namespace).deviceID == original.deviceID)
    }

    @Test func rejectsInvalidCertificateUsage() throws {
        let fixture = try Fixture()
        let identity = try fixture.store().enroll(fixture.enrollmentEvidence)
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
        let identity = try fixture.store().enroll(fixture.enrollmentEvidence)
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
        let identity = try fixture.store().enroll(fixture.enrollmentEvidence)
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
        _ = try fixture.store().enroll(fixture.enrollmentEvidence)
        let missing = MissingKeychain()
        #expect(throws: DeviceIdentityError.enrolledKeyMissing) {
            try fixture.store(boundary: missing).loadEnrolled(namespace: fixture.namespace)
        }
        let fresh = try Fixture()
        #expect(throws: DeviceIdentityError.enrolledKeyMissing) {
            try fresh.store(boundary: missing, paired: true).enroll(fresh.enrollmentEvidence)
        }
        #expect(missing.creations == 0)
    }

    private final class LockedKeychain: DeviceKeychain {
        let underlying: any DeviceKeychain
        var creations = 0
        init(underlying: any DeviceKeychain) { self.underlying = underlying }
        func key(tag: Data) throws -> SecKey? { throw DeviceIdentityError.security(errSecInteractionNotAllowed) }
        func createKey(tag: Data, trustedApplications: [String]) throws -> SecKey {
            creations += 1
            return try underlying.createKey(tag: tag, trustedApplications: trustedApplications)
        }
        func certificate(label: String, matching der: Data) throws -> SecCertificate? { try underlying.certificate(label: label, matching: der) }
        func storeCertificate(_ certificate: SecCertificate, label: String) throws { try underlying.storeCertificate(certificate, label: label) }
    }
    private final class MissingKeychain: DeviceKeychain {
        var lookups = 0
        var creations = 0
        func key(tag: Data) throws -> SecKey? { lookups += 1; return nil }
        func createKey(tag: Data, trustedApplications: [String]) throws -> SecKey {
            creations += 1
            throw DeviceIdentityError.security(errSecInternalError)
        }
        func certificate(label: String, matching der: Data) throws -> SecCertificate? { nil }
        func storeCertificate(_ certificate: SecCertificate, label: String) throws { throw DeviceIdentityError.security(errSecInternalError) }
    }
    private final class RecordingKeychain: DeviceKeychain {
        let underlying: any DeviceKeychain
        var lookups = 0
        var creations = 0
        var trustedApplications: [String] = []
        init(underlying: any DeviceKeychain) { self.underlying = underlying }
        func key(tag: Data) throws -> SecKey? { lookups += 1; return try underlying.key(tag: tag) }
        func createKey(tag: Data, trustedApplications: [String]) throws -> SecKey {
            creations += 1
            self.trustedApplications = trustedApplications
            return try underlying.createKey(tag: tag, trustedApplications: trustedApplications)
        }
        func certificate(label: String, matching der: Data) throws -> SecCertificate? {
            try underlying.certificate(label: label, matching: der)
        }
        func storeCertificate(_ certificate: SecCertificate, label: String) throws {
            try underlying.storeCertificate(certificate, label: label)
        }
    }
}
#endif
