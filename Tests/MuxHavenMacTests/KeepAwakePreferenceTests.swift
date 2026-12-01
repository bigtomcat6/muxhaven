#if os(macOS)
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

@MainActor
struct KeepAwakePreferenceTests {
    @Test func defaultsOnAndPersistsTheSettingsToggle() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("keep-awake-settings-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let store = PreferencesStore(directory: root)
        let model = AppModel(host: OpenCodeRecordingHost(), isDemo: false, preferencesStore: store)
        #expect(model.preferences.preventIdleSleep)

        model.setPreventIdleSleep(false)
        #expect(!store.load().preventIdleSleep)

        model.setPreventIdleSleep(true)
        #expect(store.load().preventIdleSleep)
    }

    @Test func failedSaveRollsBackTheToggle() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("keep-awake-settings-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }

        let store = PreferencesStore(directory: root)
        let model = AppModel(host: OpenCodeRecordingHost(), isDemo: false, preferencesStore: store)
        model.setPreventIdleSleep(false)
        #expect(!model.preferences.preventIdleSleep)

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        model.setPreventIdleSleep(true)

        #expect(!model.preferences.preventIdleSleep,
                "a failed write must not publish an unsaved toggle as saved")
        #expect(model.preventIdleSleepError == Strings.preventIdleSleepSaveFailed)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        model.setPreventIdleSleep(true)
        #expect(model.preferences.preventIdleSleep)
        #expect(model.preventIdleSleepError == nil)
    }
}
#endif
