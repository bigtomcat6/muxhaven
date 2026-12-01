#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor struct SessionOrderTests {
    init() { _ = NSApplication.shared }

    @Test func hoveringReordersSiblingsWithoutSavingAndCancelRestores() throws {
        let f = try Fixture(); defer { f.close() }
        let saved = try f.bytes()
        let token = try #require(f.model.beginSessionDrag(f.ids[0]))
        #expect(f.model.previewSessionMove(to: f.a, relativeTo: f.ids[2], after: true))
        #expect(f.visible(f.a) == [f.ids[1], f.ids[2], f.ids[0]])
        #expect(f.committed(f.a) == f.ids)
        #expect(try f.bytes() == saved)
        f.model.cancelSessionDrag(token)
        #expect(f.visible(f.a) == f.ids)
    }

    @Test func acceptedDropSurvivesCatalogueUpdatesRestartAndTerminalRecovery() async throws {
        let f = try Fixture(); defer { f.close() }
        let token = try #require(f.model.beginSessionDrag(f.ids[0]))
        f.model.previewSessionMove(to: f.a, relativeTo: f.ids[2], after: true)
        #expect(await f.model.commitSessionDrag(token))
        f.model.apply(f.records.reversed())
        #expect(f.committed(f.a) == [f.ids[1], f.ids[2], f.ids[0]])
        let reopened = AppModel(host: f.model.host, isDemo: true, preferencesStore: f.store)
        reopened.apply(f.records)
        #expect(reopened.sections.first { $0.key == f.a }?.sessions == [f.ids[1], f.ids[2], f.ids[0]])
        var recovered = f.records
        recovered[0] = TerminalSession(title: "Recovered", workingDirectory: "/tmp", harness: .shell,
                                       process: .running, recordID: f.records[0].recordID,
                                       metadata: f.records[0].metadata)
        reopened.apply(recovered)
        #expect(reopened.sections.first { $0.key == f.a }?.sessions == [f.ids[1], f.ids[2], recovered[0].id])
    }

    @Test func movingAcrossProjectsKeepsExactPlacementAndProjectOrder() async throws {
        let f = try Fixture(); defer { f.close() }
        let projectOrder = f.model.preferences.projectOrder
        let other = f.records[3].id
        let token = try #require(f.model.beginSessionDrag(f.ids[0]))
        f.model.previewSessionMove(to: f.b, relativeTo: other, after: false)
        #expect(f.visible(f.b) == [f.ids[0], other])
        #expect(f.committed(f.b) == [other])
        #expect(await f.model.commitSessionDrag(token))
        #expect(f.committed(f.a) == [f.ids[1], f.ids[2]])
        #expect(f.committed(f.b) == [f.ids[0], other])
        #expect(f.model.preferences.projectOrder == projectOrder)
    }

    @Test func failedPreferenceSaveDoesNotMoveMembershipOrPositions() async throws {
        let f = try Fixture(); defer { f.close() }
        let saved = try f.bytes()
        let token = try #require(f.model.beginSessionDrag(f.ids[0]))
        f.model.previewSessionMove(to: f.b, relativeTo: f.records[3].id, after: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.root.path)
        #expect(!(await f.model.commitSessionDrag(token)))
        #expect(f.visible(f.a) == f.ids)
        #expect(f.model.store.entries[f.ids[0]]?.group == f.a)
        #expect(f.model.sessionOrderError != nil)
        #expect(try f.bytes() == saved)
    }

    @Test func missingSourceAndInvalidTargetAreRejectedAndStaleCleanupIsIgnored() throws {
        let f = try Fixture(); defer { f.close() }
        let old = try #require(f.model.beginSessionDrag(f.ids[0]))
        f.model.cancelSessionDrag(old)
        let current = try #require(f.model.beginSessionDrag(f.ids[1]))
        f.model.cancelSessionDrag(old)
        #expect(f.model.sessionDrag?.id == current)
        #expect(!f.model.previewSessionMove(to: f.b, relativeTo: f.ids[2], after: true))
        f.model.apply(Array(f.records.dropFirst(2)))
        #expect(!f.model.previewSessionMove(to: f.a, relativeTo: f.ids[2], after: true))
    }

    @Test func invalidFinalTargetCannotAcceptTheLastValidPreview() throws {
        let f = try Fixture(); defer { f.close() }
        var ended = f.records[3]
        ended.process = .exited(code: 0)
        f.model.apply(Array(f.records.prefix(3)) + [ended])
        _ = try #require(f.model.beginSessionDrag(f.ids[0]))
        #expect(f.model.previewSessionMove(to: f.a, relativeTo: f.ids[2], after: true))
        #expect(!f.model.canDropSession(to: f.b, relativeTo: ended.id))
        #expect(f.model.canDropSession(to: f.a, relativeTo: f.ids[0]))
    }

    @Test func hostFailureRestoresSavedOrderAndMembership() async throws {
        let f = try Fixture(host: ControlledSessionMoveHost(fail: true)); defer { f.close() }
        let previous = f.store.load()
        let token = try #require(f.model.beginSessionDrag(f.ids[0]))
        f.model.previewSessionMove(to: f.b, relativeTo: f.records[3].id, after: false)
        #expect(!(await f.model.commitSessionDrag(token)))
        #expect(f.committed(f.a) == f.ids)
        #expect(f.visible(f.a) == f.ids)
        #expect(f.store.load() == previous)
        #expect(f.model.sessionOrderError != nil)
    }

    @Test func acceptedAsyncDropSurvivesNativeCleanupAndQuittingWaitsForIt() async throws {
        let host = ControlledSessionMoveHost(fail: false)
        let f = try Fixture(host: host); defer { f.close() }
        let token = try #require(f.model.beginSessionDrag(f.ids[0]))
        f.model.previewSessionMove(to: f.b, relativeTo: f.records[3].id, after: false)
        #expect(f.model.acceptSessionDrop(token))
        f.model.cancelSessionDrag(token)
        #expect(f.model.sessionDrag?.committing == true)
        #expect(!f.model.acceptSessionDrop(token))
        #expect(f.model.beginSessionDrag(f.ids[1]) == nil)
        for _ in 0..<100 where !(await host.started) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await host.started)
        var quitFinished = false
        let quitting = Task { try await f.model.prepareToQuit(ending: nil); quitFinished = true }
        await Task.yield()
        #expect(!quitFinished)
        await host.finish()
        try await quitting.value
        #expect(quitFinished)
        #expect(f.committed(f.b) == [f.ids[0], f.records[3].id])
        #expect(f.model.sessionDrag == nil)
    }

    @MainActor private struct Fixture {
        let root: URL
        let store: PreferencesStore
        let model: AppModel
        let a: GroupKey
        let b: GroupKey
        let records: [TerminalSession]
        var ids: [TerminalSessionID] { Array(records.prefix(3).map(\.id)) }
        init(host: (any TerminalHost)? = nil) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("session-order-" + UUID().uuidString)
            store = PreferencesStore(directory: root)
            let wa = Workspace(name: "A"), wb = Workspace(name: "B")
            let ga = GroupKey.workspace(wa.id), gb = GroupKey.workspace(wb.id)
            a = ga; b = gb
            records = (0..<4).map { index in
                TerminalSession(title: "Session \(index)", workingDirectory: "/tmp", harness: .shell,
                                process: .running, createdAt: Date(timeIntervalSince1970: Double(index)),
                                recordID: SessionRecordID(), metadata: SessionMetadata(group: index == 3 ? gb : ga))
            }
            model = AppModel(host: host ?? DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true, preferencesStore: store)
            model.updatePreferences { $0.workspaces = [wa, wb] }
            model.apply(records)
        }
        func visible(_ key: GroupKey) -> [TerminalSessionID] { model.sessionSections.first { $0.key == key }?.sessions ?? [] }
        func committed(_ key: GroupKey) -> [TerminalSessionID] { model.sections.first { $0.key == key }?.sessions ?? [] }
        func bytes() throws -> Data { try Data(contentsOf: root.appendingPathComponent("preferences.json")) }
        func close() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private actor ControlledSessionMoveHost: TerminalHost {
    let fail: Bool
    var started = false
    private var pending: CheckedContinuation<Void, Never>?
    init(fail: Bool) { self.fail = fail }
    func mutateMetadata(_ id: TerminalSessionID, mutation: SessionMetadataMutation) async throws {
        if fail { throw TerminalHostError.notRunning }
        started = true
        await withCheckedContinuation { pending = $0 }
    }
    func finish() { pending?.resume(); pending = nil }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
}
#endif
