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

    /// The isolated file Keychain must name the exact process that signs, not
    /// only hard links of it. Headless CI has no way to answer an approval
    /// prompt, so the fixture states the running executable as an explicit ACL
    /// principal instead of relying on hard-link or copy matching.
    @Test func isolatedSigningACLNamesTheActualRunnerAndHost() throws {
        let fixture = try Fixture()
        let runner = fixture.runnerExecutable
        let host = fixture.hostExecutable
        Self.reportRunnerValidity(runner)
        let boundary = RecordingKeychain(underlying: fixture.boundary) { key in
            // Inspect the real key before enrollment can fail at its first signature.
            let matches = Self.signingACLMatches(key, runner: runner, host: host)
            Self.reportSigningDiagnostic("phase=pre-sign aclReadable=\(matches != nil) " +
                "runnerMatch=\(matches?.runner ?? false) hostMatch=\(matches?.host ?? false) " +
                "exactMatch=\(matches?.exact ?? false)")
        }
        _ = try fixture.store(boundary: boundary).enroll(fixture.enrollmentEvidence)
        let name = SHA256.hash(data: Data(fixture.namespace.utf8)).map { String(format: "%02x", $0) }.joined()
        let tag = Data(("com.muxhaven.device-identity." + name).utf8)
        let key = try #require(try fixture.boundary.key(tag: tag))
        let matches = try #require(Self.signingACLMatches(key, runner: runner, host: host),
                                   "Could not inspect the persisted signing ACL")
        #expect(matches.exact)
    }

    private static func reportRunnerValidity(_ runner: URL) {
        var disk: SecStaticCode?
        let staticLookup = SecStaticCodeCreateWithPath(runner as CFURL, [], &disk)
        let staticValidity = disk.map { SecStaticCodeCheckValidity($0, [], nil) }
        var live: SecCode?
        let liveLookup = SecCodeCopySelf([], &live)
        let liveValidity = live.map { SecCodeCheckValidity($0, [], nil) }
        reportSigningDiagnostic("phase=runner staticLookup=\(staticLookup) " +
            "staticValidity=\(staticValidity.map(String.init) ?? "not-run") liveLookup=\(liveLookup) " +
            "liveValidity=\(liveValidity.map(String.init) ?? "not-run")")
    }

    private static func reportSigningDiagnostic(_ line: String) {
        // Best-effort stderr avoids buffering this evidence behind the signing call.
        try? FileHandle.standardError.write(contentsOf: Data("[identity-signing] \(line)\n".utf8))
    }

    private static func signingACLMatches(_ key: SecKey, runner: URL, host: URL)
        -> (runner: Bool, host: Bool, exact: Bool)? {
        var access: SecAccess?
        guard SecKeychainItemCopyAccess(key as! SecKeychainItem, &access) == errSecSuccess,
              let access,
              let acls = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationSign) as? [SecACL],
              let runnerData = trustedApplicationData(path: runner.path),
              let hostData = trustedApplicationData(path: host.path) else { return nil }
        let expected: Set = [runnerData, hostData]
        var matches = (runner: !acls.isEmpty, host: !acls.isEmpty, exact: !acls.isEmpty)
        for acl in acls {
            var applications: CFArray?
            var description: CFString?
            var prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(acl, &applications, &description, &prompt) == errSecSuccess else { return nil }
            // A nil list admits every application, not an explicit principal match.
            guard let applications else { return (false, false, false) }
            guard let listed = applications as? [SecTrustedApplication] else { return nil }
            let listedData = listed.compactMap(Self.trustedApplicationData(application:))
            guard listedData.count == listed.count else { return nil }
            let actual = Set(listedData)
            matches.runner = matches.runner && actual.contains(runnerData)
            matches.host = matches.host && actual.contains(hostData)
            matches.exact = matches.exact && actual == expected
        }
        return matches
    }

    private static func trustedApplicationData(path: String) -> Data? {
        var application: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(path, &application) == errSecSuccess,
              let application else { return nil }
        return trustedApplicationData(application: application)
    }

    private static func trustedApplicationData(application: SecTrustedApplication) -> Data? {
        var data: CFData?
        guard SecTrustedApplicationCopyData(application, &data) == errSecSuccess,
              let data else { return nil }
        return data as Data
    }

    @Test func identitySurvivesProcessRestart() throws {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["MUXHAVEN_IDENTITY_TEST_ROOT"] {
            var keychain: SecKeychain?
            try #require(SecKeychainOpen(URL(fileURLWithPath: path).appendingPathComponent("test.keychain-db").path, &keychain) == errSecSuccess)
            try #require(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess)
            let reopened = try #require(keychain)
            let namespace = try #require(environment["MUXHAVEN_IDENTITY_TEST_NAMESPACE"])
            let syntheticDesktop = HostPeerCodeIdentity(
                trust: .init(kind: .adHoc, identifier: namespace, teamIdentifier: nil),
                codeDirectoryHash: String(repeating: "d", count: 40),
                executable: try Fixture.currentExecutable())
            let store = DeviceIdentityStore(
                directory: URL(fileURLWithPath: path).appendingPathComponent("settings"),
                keychain: SecurityDeviceKeychain(keychain: reopened),
                verifier: StubDeviceIdentityCodeVerifier(running: syntheticDesktop),
                hasPairedRecords: { _ in throw DeviceIdentityError.invalidSettings })
            let identity = try store.loadEnrolled(namespace: namespace)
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
        // The exact Host authenticates itself without locating the desktop or
        // reading the pairing roster.
        fixture.verifier.running = fixture.runningHost
        let store = DeviceIdentityStore(directory: fixture.settingsDirectory,
                                        keychain: fixture.boundary, verifier: fixture.verifier,
                                        hasPairedRecords: { _ in throw DeviceIdentityError.invalidSettings })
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
        // Refuse from the authenticated running code, before consulting paths.
        #expect(fixture.verifier.desktopCalls == 0)
        #expect(fixture.verifier.hostCalls == 0)
        #expect(recording.creations == 0 && recording.lookups == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.settingsDirectory.path))
    }

    @Test(arguments: [false, true]) func signedProductionCannotReopenOrRenewCompletedMarkers(hasPrincipals: Bool) throws {
        let fixture = try Fixture(lane: .production)
        var fields: [String: Any] = [
            "spkiDER": Data([1]).base64EncodedString(),
            "certificateDER": Data([2]).base64EncodedString()
        ]
        if hasPrincipals {
            fields["principals"] = [fixture.runnerExecutable, fixture.hostExecutable].map {
                ["kind": "developerID", "executable": $0.path, "identifier": fixture.namespace]
            }
        }
        let marker = try writeMarker(in: fixture, fields: fields)
        let before = try Data(contentsOf: marker)
        let boundary = MissingKeychain()
        let store = fixture.store(boundary: boundary)
        #expect(throws: DeviceIdentityError.signedProductionACLUnverified) {
            try store.loadEnrolled(namespace: fixture.namespace)
        }
        #expect(throws: DeviceIdentityError.signedProductionACLUnverified) {
            try store.renewEnrolled(namespace: fixture.namespace, now: Date())
        }
        #expect(throws: DeviceIdentityError.signedProductionACLUnverified) {
            try store.loadEnrolled(namespace: HostDeploymentNamespace.development)
        }
        #expect(boundary.lookups == 0 && boundary.creations == 0)
        #expect(try Data(contentsOf: marker) == before)
    }

    @Test(arguments: [false, true]) func refusesUnboundSameTagKey(interrupted: Bool) throws {
        let fixture = try Fixture()
        let tag = Data(("com.muxhaven.device-identity." + namespaceDigest(fixture.namespace)).utf8)
        // Only a synthetic key in the explicitly scoped fixture Keychain.
        let oldKey = try fixture.boundary.createKey(tag: tag, trustedApplications: [fixture.runnerExecutable.path])
        let marker = interrupted ? try writeMarker(in: fixture, fields: ["version": 1, "principals": [
            ["kind": "adHoc", "executable": fixture.runnerExecutable.path, "identifier": fixture.namespace,
             "codeDirectoryHash": String(repeating: "d", count: 40)],
            ["kind": "adHoc", "executable": fixture.hostExecutable.path, "identifier": fixture.hostTrust.hostExecutable.identifier,
             "codeDirectoryHash": fixture.hostTrust.hostExecutableIdentity.codeDirectoryHash]
        ]]) : nil
        let before = try marker.map { try Data(contentsOf: $0) }
        let boundary = RecordingKeychain(underlying: fixture.boundary)
        #expect(throws: DeviceIdentityError.enrollmentMismatch) {
            try fixture.store(boundary: boundary).enroll(fixture.enrollmentEvidence)
        }
        #expect(boundary.creations == 0 && boundary.certificateWrites == 0)
        #expect(try marker.map { try Data(contentsOf: $0) } == before)
        let stored = try fixture.boundary.key(tag: tag)
        let preserved = try #require(stored)
        #expect(SecKeyCopyPublicKey(preserved) == SecKeyCopyPublicKey(oldKey))
    }

    @Test func completedLegacyMarkerNeverAuthorizesKeyAccess() throws {
        let fixture = try Fixture()
        let marker = try writeMarker(in: fixture, fields: [
            "spkiDER": Data([1]).base64EncodedString(), "certificateDER": Data([2]).base64EncodedString()
        ])
        let before = try Data(contentsOf: marker)
        let boundary = MissingKeychain()
        #expect(throws: DeviceIdentityError.enrollmentMismatch) {
            try fixture.store(boundary: boundary).loadEnrolled(namespace: fixture.namespace)
        }
        #expect(boundary.lookups == 0 && boundary.creations == 0)
        #expect(try Data(contentsOf: marker) == before)
    }

    @Test func reopenRequiresAuthenticatedEnrolledProcess() throws {
        let fixture = try Fixture()
        _ = try fixture.store().enroll(fixture.enrollmentEvidence)
        let boundary = MissingKeychain()
        let store = fixture.store(boundary: boundary)
        let host = fixture.runningHost
        fixture.verifier.running = .init(trust: host.trust, codeDirectoryHash: String(repeating: "f", count: 40),
                                         executable: host.executable)
        #expect(throws: DeviceIdentityError.enrollmentMismatch) {
            try store.renewEnrolled(namespace: fixture.namespace, now: Date())
        }
        fixture.verifier.running = nil
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try store.loadEnrolled(namespace: fixture.namespace)
        }
        #expect(boundary.lookups == 0 && boundary.creations == 0)
    }

    @Test func keyAndCertificateLookupsStayInTheWriteKeychain() throws {
        let fixture = try Fixture()
        let other = try Fixture()
        let identity = try fixture.store().enroll(fixture.enrollmentEvidence)
        let name = namespaceDigest(fixture.namespace)
        let tag = Data(("com.muxhaven.device-identity." + name).utf8)
        let label = "MuxHaven Device " + name
        #expect(try fixture.boundary.key(tag: tag) != nil)
        #expect(try fixture.boundary.certificate(label: label, matching: identity.certificateDER) != nil)
        #expect(try other.boundary.key(tag: tag) == nil)
        #expect(try other.boundary.certificate(label: label, matching: identity.certificateDER) == nil)
        #expect(throws: DeviceIdentityError.enrolledKeyMissing) {
            try fixture.store(boundary: other.boundary).loadEnrolled(namespace: fixture.namespace)
        }
    }

    private func namespaceDigest(_ namespace: String) -> String {
        SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func writeMarker(in fixture: Fixture, fields: [String: Any]) throws -> URL {
        try FileManager.default.createDirectory(at: fixture.settingsDirectory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let marker = fixture.settingsDirectory.appendingPathComponent(namespaceDigest(fixture.namespace) + ".json")
        try JSONSerialization.data(withJSONObject: fields).write(to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        return marker
    }

    @Test func enrollmentTrustsOnlyVerifiedPrincipals() throws {
        let fixture = try Fixture()
        let recording = RecordingKeychain(underlying: fixture.boundary)
        let identity = try fixture.store(boundary: recording).enroll(fixture.enrollmentEvidence)
        #expect(try fixture.store().loadEnrolled(namespace: fixture.namespace).deviceID == identity.deviceID)
        #expect(recording.creations == 1)
        #expect(recording.trustedApplications == [fixture.runnerExecutable.path,
                                                  fixture.hostExecutable.path])
        #expect(Set(recording.trustedApplications) == [fixture.runnerExecutable.path,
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
                                                        hostBundle: next.bundle,
                                                        hostTrust: next.trust,
                                                        publicationIsUnchanged: { true })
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
            hostBundle: malformed.hostBundle,
            hostTrust: HostSupportBundleTrust(
                main: malformed.hostTrust.main,
                hostExecutable: malformed.hostTrust.hostExecutable,
                hookExecutable: malformed.hostTrust.hookExecutable,
                hostExecutableIdentity: HostExecutableCodeIdentity(
                    architecture: .arm64, codeDirectoryHash: String(repeating: "d", count: 39))),
            publicationIsUnchanged: { true })
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try development.store().enroll(malformed)
        }

        let evidence = development.enrollmentEvidence
        let wrongTeam = DeviceIdentityEnrollmentEvidence(
            namespace: evidence.namespace,
            hostBundle: evidence.hostBundle,
            hostTrust: HostSupportBundleTrust(
                main: evidence.hostTrust.main,
                hostExecutable: HostCodeSignatureTrust(
                    kind: evidence.hostTrust.hostExecutable.kind,
                    identifier: evidence.hostTrust.hostExecutable.identifier,
                    teamIdentifier: "ZZZZZ99999"),
                hookExecutable: evidence.hostTrust.hookExecutable,
                hostExecutableIdentity: evidence.hostTrust.hostExecutableIdentity),
            publicationIsUnchanged: { true })
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try development.store().enroll(wrongTeam)
        }

        development.verifier.host.removeAll()
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try development.store().enroll(development.enrollmentEvidence)
        }
    }

    @Test func rejectsChangedDesktopOrPublicationBeforeCreatingKey() throws {
        let fixture = try Fixture()
        let boundary = RecordingKeychain(underlying: fixture.boundary)
        let store = fixture.store(boundary: boundary)
        let loaded = try #require(fixture.verifier.running)
        fixture.verifier.desktop = .init(trust: loaded.trust, codeDirectoryHash: String(repeating: "f", count: 40),
                                         executable: loaded.executable)
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) {
            try store.enroll(fixture.enrollmentEvidence)
        }
        fixture.verifier.desktop = loaded
        let evidence = fixture.enrollmentEvidence
        let replaced = DeviceIdentityEnrollmentEvidence(namespace: evidence.namespace, hostBundle: evidence.hostBundle,
                                                        hostTrust: evidence.hostTrust, publicationIsUnchanged: { false })
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) { try store.enroll(replaced) }
        let host = evidence.hostTrust
        fixture.verifier.host[fixture.hostBundle.standardizedFileURL] = .init(
            main: host.main, hostExecutable: host.hostExecutable, hookExecutable: host.hookExecutable,
            hostExecutableIdentity: .init(architecture: .arm64, codeDirectoryHash: String(repeating: "e", count: 40)))
        #expect(throws: DeviceIdentityError.invalidEnrollmentEvidence) { try store.enroll(evidence) }
        #expect(boundary.lookups == 0 && boundary.creations == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.settingsDirectory.path))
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
        private let onCreate: ((SecKey) -> Void)?
        var lookups = 0
        var creations = 0
        var certificateWrites = 0
        var trustedApplications: [String] = []
        init(underlying: any DeviceKeychain, onCreate: ((SecKey) -> Void)? = nil) {
            self.underlying = underlying
            self.onCreate = onCreate
        }
        func key(tag: Data) throws -> SecKey? { lookups += 1; return try underlying.key(tag: tag) }
        func createKey(tag: Data, trustedApplications: [String]) throws -> SecKey {
            creations += 1
            self.trustedApplications = trustedApplications
            let key = try underlying.createKey(tag: tag, trustedApplications: trustedApplications)
            onCreate?(key)
            return key
        }
        func certificate(label: String, matching der: Data) throws -> SecCertificate? {
            try underlying.certificate(label: label, matching: der)
        }
        func storeCertificate(_ certificate: SecCertificate, label: String) throws {
            certificateWrites += 1
            try underlying.storeCertificate(certificate, label: label)
        }
    }
}
#endif
