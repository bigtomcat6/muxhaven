#if os(macOS)
import Darwin
import Foundation
import Security
import Testing
import MuxHavenCore
@testable import MuxHavenHost

/// Synthetic, verified principal evidence used by identity-store tests. The
/// authenticated desktop principal is the actual test process, so the isolated
/// Keychain ACL names the exact executable that signs. The synthetic desktop
/// bundle and managed-Host publication remain on disk for layout checks, and
/// the Host executable is a hard link (or copy) of the same runner so the ACL
/// still exercises two explicit verified principals without touching the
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
    let runnerExecutable: URL
    let desktopBundle: URL
    let desktopExecutable: URL
    let hostBundle: URL
    let hostExecutable: URL
    let desktopTrust: HostCodeSignatureTrust
    let hostTrust: HostSupportBundleTrust
    let verifier: StubDeviceIdentityCodeVerifier
    let lane: Lane
    private var peers: [String: DeviceIdentityFixture] = [:]

    init(lane: Lane = .development) throws {
        self.lane = lane
        namespace = lane.namespace
        runnerExecutable = try Self.currentExecutable()
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("muxhaven-identity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let password = UUID().uuidString
        var created: SecKeychain?
        let keychainPath = root.appendingPathComponent("test.keychain-db").path
        let status = password.withCString {
            SecKeychainCreate(keychainPath,
                              UInt32(password.utf8.count), $0, false, nil, &created)
        }
        try #require(status == errSecSuccess, "SecKeychainCreate status: \(status)")
        keychain = try #require(created)
        boundary = SecurityDeviceKeychain(keychain: keychain)

        let buildKey = String(repeating: "a", count: 64)
        desktopBundle = root.appendingPathComponent("Desktop/MuxHaven.app", isDirectory: true)
        desktopExecutable = desktopBundle.appendingPathComponent("Contents/MacOS/MuxHaven")
        hostBundle = root.appendingPathComponent("Runtimes/\(buildKey)/MuxHavenHostRuntime.app",
                                                 isDirectory: true)
        hostExecutable = hostBundle.appendingPathComponent("Contents/MacOS/muxhaven-host")
        try Self.makeTestExecutable(from: runnerExecutable, at: desktopExecutable)
        try Self.makeTestExecutable(from: runnerExecutable, at: hostExecutable)
        // A headless runner cannot answer a Keychain approval prompt. An ACL
        // mismatch must be refused deterministically instead of freezing the
        // whole test job until its timeout.
        try #require(SecKeychainSetUserInteractionAllowed(false) == errSecSuccess)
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
        let desktop = HostPeerCodeIdentity(trust: desktopTrust, codeDirectoryHash: String(repeating: "d", count: 40),
                                           executable: runnerExecutable)
        verifier = StubDeviceIdentityCodeVerifier(running: desktop, desktop: desktop,
                                                  host: [hostBundle.standardizedFileURL: hostTrust])
    }

    deinit {
        let status = SecKeychainDelete(keychain)
        if status != errSecSuccess { Issue.record("Temporary keychain cleanup status: \(status)") }
        try? FileManager.default.removeItem(at: root)
    }

    var settingsDirectory: URL { root.appendingPathComponent("settings") }

    var enrollmentEvidence: DeviceIdentityEnrollmentEvidence {
        .init(namespace: namespace, hostBundle: hostBundle, hostTrust: hostTrust,
              publicationIsUnchanged: { true })
    }

    var runningHost: HostPeerCodeIdentity {
        .init(trust: hostTrust.hostExecutable, codeDirectoryHash: hostTrust.hostExecutableIdentity.codeDirectoryHash,
              executable: hostExecutable)
    }

    /// Distinct synthetic peers use separate installation storage and Keychains,
    /// not caller-chosen authorization namespaces within one installation.
    func identity(namespace requested: String) throws -> DeviceTLSIdentity {
        let peer = try peers[requested] ?? Self()
        peers[requested] = peer
        return try peer.store().enroll(peer.enrollmentEvidence)
    }

    /// Creates a second exact managed-Host build publication under the same
    /// namespace so a test can prove a build change does not move the key.
    func additionalHostBuild(buildKey: String = String(repeating: "b", count: 64))
        throws -> (bundle: URL, trust: HostSupportBundleTrust) {
        let bundle = root.appendingPathComponent("Runtimes/\(buildKey)/MuxHavenHostRuntime.app",
                                                 isDirectory: true)
        try Self.makeTestExecutable(from: runnerExecutable,
                                    at: bundle.appendingPathComponent("Contents/MacOS/muxhaven-host"))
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

    private static func makeTestExecutable(from source: URL, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if link(source.path, url.path) != 0 {
            try FileManager.default.copyItem(at: source, to: url)
        }
    }

    /// The process that actually runs this test. SwiftPM may load the test
    /// bundle through `swiftpm-testing-helper`; the isolated ACL must name the
    /// signing process rather than depend on a hard link matching it.
    static func currentExecutable() throws -> URL {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        try #require(size > 1)
        var path = [CChar](repeating: 0, count: Int(size))
        try #require(_NSGetExecutablePath(&path, &size) == 0)
        let value = String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: value).resolvingSymlinksInPath()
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
    var running: HostPeerCodeIdentity?
    var desktop: HostPeerCodeIdentity?
    var host: [URL: HostSupportBundleTrust]
    var desktopCalls = 0
    var hostCalls = 0

    init(running: HostPeerCodeIdentity?, desktop: HostPeerCodeIdentity? = nil,
         host: [URL: HostSupportBundleTrust] = [:]) {
        self.running = running
        self.desktop = desktop
        self.host = host
    }

    func runningCode() throws -> HostPeerCodeIdentity {
        guard let running else { throw HostCodeSignatureError.invalidSignature }
        return running
    }

    func desktopOnDisk() throws -> HostPeerCodeIdentity {
        desktopCalls += 1
        guard let desktop else {
            throw HostCodeSignatureError.invalidSignature
        }
        return desktop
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
