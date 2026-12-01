import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenHost
#if canImport(Darwin)
import Darwin

struct LaunchPreferencesTests {
    private final class Fixture {
        let root: URL
        let support: URL
        let directory: URL
        let hook: URL
        let store: PreferencesStore

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("launch-prefs-" + UUID().uuidString)
            support = root.appendingPathComponent("Application Support", isDirectory: true)
            directory = support.appendingPathComponent("MuxHaven", isDirectory: true)
            store = PreferencesStore.applicationStore(in: support)
            hook = root.appendingPathComponent("muxhaven-hook")
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: hook)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func configuration(hook: URL?) -> HostConfiguration {
            HostConfiguration(preferences: store.load(), hookExecutable: hook, runtimeBase: root)
        }
    }

    @Test func savedOffSurvivesValidHookAndUsesAppOwnedPath() throws {
        let fixture = try Fixture()
        try fixture.store.save(Preferences(shellIntegration: false))
        let file = fixture.directory.appendingPathComponent("preferences.json")
        let bytes = try Data(contentsOf: file)
        let configuration = fixture.configuration(hook: fixture.hook)
        #expect(!configuration.shellIntegration)
        #expect(configuration.hookExecutable == fixture.hook)
        #expect(configuration.runtimeBase == fixture.root)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func missingPreferencesDefaultOnWithoutCreatingFiles() throws {
        let fixture = try Fixture()
        #expect(fixture.configuration(hook: fixture.hook).shellIntegration)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }

    @Test(arguments: [true, false])
    func absentOrUnsafeHookCannotEnableIntegration(saved: Bool) throws {
        let fixture = try Fixture()
        try fixture.store.save(Preferences(shellIntegration: saved))
        #expect(!fixture.configuration(hook: nil).shellIntegration)
        #expect(!fixture.configuration(hook: fixture.root.appendingPathComponent("missing")).shellIntegration)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: fixture.hook.path)
        #expect(!fixture.configuration(hook: fixture.hook).shellIntegration)
    }

    @Test(arguments: [0o600, 0])
    func invalidStoreUsesExistingQuarantineAndDefaults(mode: Int) throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = fixture.directory.appendingPathComponent("preferences.json")
        let bytes = Data("{broken synthetic preferences".utf8)
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        #expect(fixture.configuration(hook: fixture.hook).shellIntegration)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let backup = fixture.directory.appendingPathComponent("preferences.json.corrupt")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        #expect(try Data(contentsOf: backup) == bytes)
    }
}
#endif
