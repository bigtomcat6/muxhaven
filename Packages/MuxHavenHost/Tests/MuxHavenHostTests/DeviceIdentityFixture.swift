#if os(macOS)
import Foundation
import Security
import Testing
@testable import MuxHavenHost

// A private keychain, never the user's default keychain or search list.
final class DeviceIdentityFixture {
    let root: URL
    let namespace = "test." + UUID().uuidString
    let keychain: SecKeychain
    let boundary: SecurityDeviceKeychain

    init() throws {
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
        boundary = SecurityDeviceKeychain(keychain: keychain, applicationPaths: [nil])
    }
    func store(boundary: (any DeviceKeychain)? = nil, paired: Bool = false) -> DeviceIdentityStore {
        DeviceIdentityStore(directory: root.appendingPathComponent("settings"),
                            keychain: boundary ?? self.boundary, hasPairedRecords: { _ in paired })
    }
    deinit {
        let status = SecKeychainDelete(keychain)
        if status != errSecSuccess { Issue.record("Temporary keychain cleanup status: \(status)") }
        try? FileManager.default.removeItem(at: root)
    }
}

#endif
