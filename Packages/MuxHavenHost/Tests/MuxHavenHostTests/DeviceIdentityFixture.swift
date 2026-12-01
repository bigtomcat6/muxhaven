#if os(macOS)
import Darwin
import Foundation
import Security
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Synthetic, verified principal evidence used by identity-store tests. The
/// desktop and managed Host executables are hard links to the test runner so a
/// disposable private Keychain ACL can be exercised without touching the
/// personal Keychain or any installed app.
final class DeviceIdentityFixture {
    enum Lane {
        case development
        case production

        var namespace: String {
            self == .production ? HostDeploymentNamespace.production : HostDeploymentNamespace.development
        }

        var kind: HostCodeSignatureKind { self == .production ? .developerID : .adHoc }
        var teamIdentifier: String? { self == .production ? "ABCDE12345" : nil }
    }

    let root: URL
    let namespace: String
    let keychain: SecKeychain
    let boundary: SecurityDeviceKeychain
    let desktopBundle: URL
    let desktopExecutable: URL
    let hostBundle: URL
    let hostExecutable: URL
    let desktopTrust: HostCodeSignatureTrust
    let hostTrust: HostSupportBundleTrust
    let verifier: StubDeviceIdentityCodeVerifier
    let lane: Lane
    private var extraEvidence: [String: DeviceIdentityEnrollmentEvidence] = [:]

    init(lane: Lane = .development) throws {
        self.lane = lane
        namespace = lane.namespace
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("muxhaven-identity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        var searchList: CFArray?
        try #require(SecKeychainCopySearchList(&searchList) == errSecSuccess)
        var defaultKeychain: SecKeychain?
        let originalDefaultStatus = SecKeychainCopyDefault(&defaultKeychain)
        // A disposable HOME can legitimately have no default keychain. The fixture still
        // verifies that creating and deleting its private keychain does not install one or
        // alter the caller's search list.
        try #require(originalDefaultStatus == errSecSuccess || originalDefaultStatus == errSecNoDefaultKeychain)
        let password = UUID().uuidString
        var created: SecKeychain?
        let keychainPath = root.appendingPathComponent("test.keychain-db").path
        let status = password.withCString {
            SecKeychainCreate(keychainPath,
                              UInt32(password.utf8.count), $0, false, nil, &created)
        }
        try #require(status == errSecSuccess, "SecKeychainCreate status: \(status)")
        keychain = try #require(created)
        var afterSearchList: CFArray?
        try #require(SecKeychainCopySearchList(&afterSearchList) == errSecSuccess)
        var afterDefault: SecKeychain?
        let afterDefaultStatus = SecKeychainCopyDefault(&afterDefault)
        #expect(CFEqual(searchList, afterSearchList))
        #expect(afterDefaultStatus == originalDefaultStatus)
        if originalDefaultStatus == errSecSuccess { #expect(CFEqual(defaultKeychain, afterDefault)) }
        boundary = SecurityDeviceKeychain(keychain: keychain)

        let buildKey = String(repeating: "a", count: 64)
        desktopBundle = root.appendingPathComponent("Desktop/MuxHaven.app", isDirectory: true)
        desktopExecutable = desktopBundle.appendingPathComponent("Contents/MacOS/MuxHaven")
        hostBundle = root.appendingPathComponent("Runtimes/\(buildKey)/MuxHavenHostRuntime.app",
                                                 isDirectory: true)
        hostExecutable = hostBundle.appendingPathComponent("Contents/MacOS/muxhaven-host")
        try Self.makeTestExecutable(at: desktopExecutable)
        try Self.makeTestExecutable(at: hostExecutable)
        let info: [String: Any] = [
            "CFBundleExecutable": "MuxHaven",
            "CFBundleIdentifier": namespace,
            "CFBundlePackageType": "APPL"
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: desktopBundle.appendingPathComponent("Contents/Info.plist"),
                           options: [.atomic])

        desktopTrust = HostCodeSignatureTrust(kind: lane.kind, identifier: namespace,
                                              teamIdentifier: lane.teamIdentifier)
        hostTrust = Self.hostTrust(buildKey: buildKey, lane: lane, namespace: namespace)
        verifier = StubDeviceIdentityCodeVerifier(
            desktop: [desktopBundle.standardizedFileURL: desktopTrust],
            host: [hostBundle.standardizedFileURL: hostTrust])
    }

    deinit {
        let status = SecKeychainDelete(keychain)
        if status != errSecSuccess { Issue.record("Temporary keychain cleanup status: \(status)") }
        try? FileManager.default.removeItem(at: root)
    }

    var settingsDirectory: URL { root.appendingPathComponent("settings") }

    var enrollmentEvidence: DeviceIdentityEnrollmentEvidence {
        DeviceIdentityEnrollmentEvidence(namespace: namespace,
                                         desktopBundle: desktopBundle,
                                         desktopTrust: desktopTrust,
                                         hostBundle: hostBundle,
                                         hostTrust: hostTrust)
    }

    /// A synthetic identity under an arbitrary test namespace. Production code
    /// uses only the two deployment namespaces; tests use isolated namespaces to
    /// give independent TLS peers distinct keys in one disposable fixture.
    func evidence(namespace requested: String) throws -> DeviceIdentityEnrollmentEvidence {
        if requested == namespace { return enrollmentEvidence }
        if let existing = extraEvidence[requested] { return existing }
        let container = root.appendingPathComponent("Extra/" + requested, isDirectory: true)
        let buildKey = String(repeating: "e", count: 64)
        let desktop = container.appendingPathComponent("Desktop/MuxHaven.app",
                                                       isDirectory: true)
        let host = container.appendingPathComponent("Runtimes/\(buildKey)/MuxHavenHostRuntime.app",
                                                    isDirectory: true)
        try Self.makeTestExecutable(at: desktop.appendingPathComponent("Contents/MacOS/MuxHaven"))
        try Self.makeTestExecutable(at: host.appendingPathComponent("Contents/MacOS/muxhaven-host"))
        let info: [String: Any] = [
            "CFBundleExecutable": "MuxHaven",
            "CFBundleIdentifier": requested,
            "CFBundlePackageType": "APPL"
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: desktop.appendingPathComponent("Contents/Info.plist"), options: [.atomic])
        let desktopTrust = HostCodeSignatureTrust(kind: lane.kind, identifier: requested,
                                                  teamIdentifier: lane.teamIdentifier)
        let hostTrust = Self.hostTrust(buildKey: buildKey, lane: lane, namespace: requested)
        verifier.desktop[desktop.standardizedFileURL] = desktopTrust
        verifier.host[host.standardizedFileURL] = hostTrust
        let evidence = DeviceIdentityEnrollmentEvidence(namespace: requested,
                                                        desktopBundle: desktop,
                                                        desktopTrust: desktopTrust,
                                                        hostBundle: host,
                                                        hostTrust: hostTrust)
        extraEvidence[requested] = evidence
        return evidence
    }

    func identity(namespace requested: String) throws -> DeviceTLSIdentity {
        try store().enroll(evidence(namespace: requested))
    }

    /// Creates a second exact managed-Host build publication under the same
    /// namespace so a test can prove a build change does not move the key.
    func additionalHostBuild(buildKey: String = String(repeating: "b", count: 64))
        throws -> (bundle: URL, trust: HostSupportBundleTrust) {
        let bundle = root.appendingPathComponent("Runtimes/\(buildKey)/MuxHavenHostRuntime.app",
                                                 isDirectory: true)
        try Self.makeTestExecutable(at: bundle.appendingPathComponent("Contents/MacOS/muxhaven-host"))
        let trust = Self.hostTrust(buildKey: buildKey, lane: lane, namespace: namespace)
        verifier.host[bundle.standardizedFileURL] = trust
        return (bundle, trust)
    }

    func store(boundary: (any DeviceKeychain)? = nil, paired: Bool = false) -> DeviceIdentityStore {
        DeviceIdentityStore(directory: settingsDirectory,
                            keychain: boundary ?? self.boundary,
                            verifier: verifier,
                            hasPairedRecords: { _ in paired })
    }

    private static func makeTestExecutable(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let source = try #require(Bundle.main.executableURL)
        if link(source.path, url.path) != 0 {
            try FileManager.default.copyItem(at: source, to: url)
        }
    }

    private static func hostTrust(buildKey: String, lane: Lane, namespace: String) -> HostSupportBundleTrust {
        let identifier = namespace + ".hostruntime." + buildKey
        return HostSupportBundleTrust(
            main: HostCodeSignatureTrust(kind: lane.kind, identifier: identifier,
                                         teamIdentifier: lane.teamIdentifier),
            hostExecutable: HostCodeSignatureTrust(kind: lane.kind, identifier: "muxhaven-host",
                                                   teamIdentifier: lane.teamIdentifier),
            hookExecutable: HostCodeSignatureTrust(kind: lane.kind, identifier: "muxhaven-hook",
                                                   teamIdentifier: lane.teamIdentifier),
            hostExecutableIdentity: HostExecutableCodeIdentity(
                architecture: .arm64, codeDirectoryHash: String(repeating: "c", count: 40)))
    }
}

final class StubDeviceIdentityCodeVerifier: DeviceIdentityCodeVerifying {
    var desktop: [URL: HostCodeSignatureTrust]
    var host: [URL: HostSupportBundleTrust]
    var desktopCalls = 0
    var hostCalls = 0

    init(desktop: [URL: HostCodeSignatureTrust] = [:],
         host: [URL: HostSupportBundleTrust] = [:]) {
        self.desktop = desktop
        self.host = host
    }

    func desktopTrust(bundle: URL,
                      expectation: HostCodeSignatureExpectation) throws -> HostCodeSignatureTrust {
        desktopCalls += 1
        guard let trust = desktop[bundle.standardizedFileURL] else {
            throw HostCodeSignatureError.invalidSignature
        }
        return trust
    }

    func publishedHostTrust(bundle: URL,
                            expectation: HostCodeSignatureExpectation) throws -> HostSupportBundleTrust {
        hostCalls += 1
        guard let trust = host[bundle.standardizedFileURL] else {
            throw HostCodeSignatureError.invalidSignature
        }
        return trust
    }
}

#endif
