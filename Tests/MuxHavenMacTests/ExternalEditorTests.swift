#if os(macOS)
import AppKit
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenMac

@MainActor struct ExternalEditorTests {
    @Test func bundleIsResolvedOnEveryUseAndMissingApplicationDoesNotOpen() async throws {
        var installed = true, identifiers: [String] = [], opened: [(URL, URL)] = []
        let app = URL(fileURLWithPath: "/Applications/Synthetic Editor.app")
        let editor = ExternalEditor(resolveApplication: { id in identifiers.append(id); return installed ? app : nil },
            openItem: { item, app in opened.append((item, app)) })
        let root = URL(fileURLWithPath: "/private/tmp/repo '雪 $(literal)")
        try await editor.open(directory: root, bundleIdentifier: "test.editor")
        #expect(opened.count == 1 && opened.first?.0 == root && opened.first?.1 == app)
        installed = false
        await #expect(throws: ExternalEditor.Problem.missingApplication) { try await editor.open(directory: root, bundleIdentifier: "test.editor") }
        #expect(identifiers == ["test.editor", "test.editor"] && opened.count == 1)
    }
    @Test func invalidURLsAndLaunchErrorsRemainVisible() async {
        let editor = ExternalEditor(resolveApplication: { _ in URL(fileURLWithPath: "/Synthetic.app") }, openItem: { _, _ in throw CocoaError(.fileReadNoSuchFile) })
        await #expect(throws: ExternalEditor.Problem.invalidLocation) { try await editor.open(directory: URL(string: "https://example.invalid")!, bundleIdentifier: "test.editor") }
        await #expect(throws: ExternalEditor.Problem.openFailed) { try await editor.open(directory: URL(fileURLWithPath: "/synthetic"), bundleIdentifier: "test.editor") }
    }
    @Test func editorPreferenceSaveFailureKeepsPreviousChoice() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PreferencesStore(directory: directory)
        var preferences = Preferences(); preferences.externalEditorBundleIdentifier = "old.editor"; try store.save(preferences)
        let model = AppModel(host: QuickSwitchTestHost(), isDemo: true, preferencesStore: store)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(!model.setExternalEditor("new.editor"))
        #expect(model.preferences.externalEditorBundleIdentifier == "old.editor" && model.externalEditorError != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(store.load().externalEditorBundleIdentifier == "old.editor")
        #expect(model.setExternalEditor("new.editor"))
        #expect(store.load().externalEditorBundleIdentifier == "new.editor" && model.externalEditorError == nil)
    }
}
#endif
