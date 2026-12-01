#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
import UniformTypeIdentifiers
@testable import MuxHavenMac

@MainActor struct ProjectOrderTests {
    init() { _ = NSApplication.shared }

    @Test func activatingAndUpdatingAnotherProjectDoesNotReorderHeaders() {
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let a = GroupKey.directory(path: "/synthetic/a")
        let b = GroupKey.directory(path: "/synthetic/b")
        var first = terminal(a, activity: 20)
        var second = terminal(b, activity: 10)
        model.apply([first, second])
        #expect(model.sections.map(\.key) == [a, b])

        model.open(second.id)
        second.lastActivityAt = Date(timeIntervalSince1970: 100)
        first.process = .exited(code: 0)
        model.apply([first, second])
        #expect(model.sections.map(\.key) == [a, b])
    }

    @Test func manualOrderSurvivesRestartPartialCataloguesAndNewProjects() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-order-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PreferencesStore(directory: root)
        let host = DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp"))
        let model = AppModel(host: host, isDemo: true, preferencesStore: store)
        let a = GroupKey.directory(path: "/synthetic/a"), b = GroupKey.directory(path: "/synthetic/b")
        let c = GroupKey.directory(path: "/synthetic/c"), d = GroupKey.directory(path: "/synthetic/d")
        let records = [terminal(a, activity: 30), terminal(b, activity: 20), terminal(c, activity: 10)]
        model.apply(records)
        #expect(model.moveProject(c, relativeTo: a, after: false))
        #expect(model.sections.map(\.key) == [c, a, b])
        #expect(model.sections.flatMap(\.sessions) == [records[2].id, records[0].id, records[1].id])
        #expect(model.sessions == records)

        let restored = AppModel(host: host, isDemo: true, preferencesStore: store)
        restored.apply([records[1]])
        #expect(restored.sections.map(\.key) == [b])
        restored.apply(records + [terminal(d, activity: 1_000)])
        #expect(restored.sections.map(\.key) == [c, a, b, d])
        #expect(restored.moveProject(c, relativeTo: d, after: true))
        #expect(restored.sections.map(\.key) == [a, b, d, c])
        #expect(store.load().projectOrder == [a, b, d, c])
    }

    @Test func emptyWorkspacesKeepTheirPositionWhenSessionsArrive() {
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let a = GroupKey.directory(path: "/synthetic/a")
        let initial = terminal(a, activity: 10)
        model.apply([initial])
        let workspace = model.createWorkspace(named: "Empty project")
        #expect(model.sections.map(\.key) == [a, .workspace(workspace)])
        model.apply([initial, terminal(.workspace(workspace), activity: 1_000)])
        #expect(model.sections.map(\.key) == [a, .workspace(workspace)])
    }

    @Test func invalidMovesAndFailedSaveKeepThePreviousOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-order-" + UUID().uuidString)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let store = PreferencesStore(directory: root)
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true, preferencesStore: store)
        let a = GroupKey.directory(path: "/synthetic/a"), b = GroupKey.directory(path: "/synthetic/b")
        model.apply([terminal(a, activity: 20), terminal(b, activity: 10)])
        #expect(!model.moveProject(.directory(path: "/unknown"), relativeTo: a, after: false))
        #expect(!model.moveProject(a, relativeTo: a, after: true))
        let previous = try Data(contentsOf: root.appendingPathComponent("preferences.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        #expect(!model.moveProject(b, relativeTo: a, after: false))
        #expect(model.sections.map(\.key) == [a, b])
        #expect(model.projectOrderError != nil)
        #expect(try Data(contentsOf: root.appendingPathComponent("preferences.json")) == previous)
    }

    @Test func projectDragIsDistinctFromSessionTextAndPreservesGroupIdentity() async throws {
        let key = GroupKey.repository(commonDirectory: "/synthetic/雪/.git")
        let provider = ProjectDragTransfer.provider(for: key)
        #expect(!provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier))
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
            provider.loadDataRepresentation(forTypeIdentifier: ProjectDragTransfer.contentType.identifier) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
            }
        }
        #expect(try JSONDecoder().decode(GroupKey.self, from: data) == key)
    }

    @Test func releasingCancelledDragProviderEndsItsFeedbackLifetime() async {
        await withCheckedContinuation { continuation in
            var provider: NSItemProvider? = ProjectDragTransfer.provider(for: .directory(path: "/synthetic/a")) {
                continuation.resume()
            }
            #expect(provider != nil)
            provider = nil
        }
    }

    private func terminal(_ group: GroupKey, activity: TimeInterval) -> TerminalSession {
        TerminalSession(title: "Synthetic shell", workingDirectory: "/tmp", harness: .shell,
                        process: .running, createdAt: Date(timeIntervalSince1970: activity),
                        lastActivityAt: Date(timeIntervalSince1970: activity), metadata: SessionMetadata(group: group))
    }
}
#endif
