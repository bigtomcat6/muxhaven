#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor struct ProjectDragPreviewTests {
    init() { _ = NSApplication.shared }
    private let a = GroupKey.directory(path: "/synthetic/a")
    private let b = GroupKey.directory(path: "/synthetic/b")
    private let c = GroupKey.directory(path: "/synthetic/c")
    private let d = GroupKey.directory(path: "/synthetic/d")

    @Test func hoverChangesOnlySidebarPreviewAndCancellationRestoresIt() throws {
        let f = try Fixture(keys: [a, b, c]); defer { f.close() }
        let saved = try f.bytes()
        let id = try #require(f.model.beginProjectDrag(a))
        #expect(f.model.previewProjectMove(over: c, after: true))
        #expect(f.model.sidebarSections.map(\.key) == [b, c, a])
        #expect(f.model.sections.map(\.key) == [a, b, c])
        #expect(f.model.preferences.projectOrder == [a, b, c])
        #expect(try f.bytes() == saved)
        f.model.cancelProjectDrag(id)
        #expect(f.model.sidebarSections.map(\.key) == [a, b, c])
        #expect(try f.bytes() == saved)
    }

    @Test func dropCommitsPreviewAndOldCleanupCannotCancelAnotherDrag() throws {
        let f = try Fixture(keys: [a, b, c]); defer { f.close() }
        let first = try #require(f.model.beginProjectDrag(a))
        f.model.previewProjectMove(over: c, after: true)
        #expect(f.model.commitProjectDrag(first))
        #expect(f.store.load().projectOrder == [b, c, a])
        let second = try #require(f.model.beginProjectDrag(b))
        f.model.previewProjectMove(over: a, after: true)
        f.model.cancelProjectDrag(first)
        #expect(f.model.sidebarSections.map(\.key) == [c, a, b])
        #expect(f.model.preferences.projectOrder == [b, c, a])
        f.model.cancelProjectDrag(second)
        #expect(f.model.sidebarSections.map(\.key) == [b, c, a])
    }

    @Test func failedDropRestoresOriginalPositionsWithoutChangingSavedBytes() throws {
        let f = try Fixture(keys: [a, b]); defer { f.close() }
        let saved = try f.bytes()
        let id = try #require(f.model.beginProjectDrag(a))
        f.model.previewProjectMove(over: b, after: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.root.path)
        #expect(!f.model.commitProjectDrag(id))
        #expect(f.model.sidebarSections.map(\.key) == [a, b])
        #expect(f.model.preferences.projectOrder == [a, b])
        #expect(f.model.projectOrderError != nil)
        #expect(try f.bytes() == saved)
    }

    @Test func catalogueChangesDuringDragPreserveNewProjectsAndRejectMissingSource() throws {
        let f = try Fixture(keys: [a, b, c]); defer { f.close() }
        let id = try #require(f.model.beginProjectDrag(a))
        f.model.previewProjectMove(over: b, after: true)
        let added = session(d, index: 3)
        f.model.apply(f.records + [added])
        #expect(f.model.sidebarSections.map(\.key) == [b, a, c, d])
        #expect(f.model.commitProjectDrag(id))
        #expect(f.store.load().projectOrder == [b, a, c, d])
        let missing = try #require(f.model.beginProjectDrag(a))
        f.model.previewProjectMove(over: c, after: true)
        f.model.apply([f.records[1], f.records[2], added])
        #expect(!f.model.commitProjectDrag(missing))
        #expect(f.model.preferences.projectOrder == [b, a, c, d])
        #expect(f.model.sidebarSections.map(\.key) == [b, c, d])
    }

    @Test func projectArrivingDuringDragCanBeUsedAsThePlacementTarget() throws {
        let f = try Fixture(keys: [a, b]); defer { f.close() }
        let id = try #require(f.model.beginProjectDrag(a))
        f.model.apply(f.records + [session(c, index: 2)])
        #expect(f.model.previewProjectMove(over: c, after: true))
        #expect(f.model.sidebarSections.map(\.key) == [b, c, a])
        #expect(f.model.commitProjectDrag(id))
        #expect(f.store.load().projectOrder == [b, c, a])
    }

    @MainActor private struct Fixture {
        let root: URL
        let store: PreferencesStore
        let model: AppModel
        let records: [TerminalSession]
        init(keys: [GroupKey]) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("project-drag-" + UUID().uuidString)
            store = PreferencesStore(directory: root)
            model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true, preferencesStore: store)
            records = keys.enumerated().map { session($0.element, index: $0.offset) }
            model.apply(records)
        }
        func bytes() throws -> Data { try Data(contentsOf: root.appendingPathComponent("preferences.json")) }
        func close() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private func session(_ group: GroupKey, index: Int) -> TerminalSession {
    TerminalSession(title: "Synthetic shell", workingDirectory: "/tmp", harness: .shell, process: .running,
                    createdAt: Date(timeIntervalSince1970: Double(100 - index)), metadata: SessionMetadata(group: group))
}
#endif
