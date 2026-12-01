#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

/// Read-only state shown in the toolbar (UI icon spec §6.3): it appears only after persisting for
/// 300 ms, so the read-only report sent while attaching never flashes Take control.
@MainActor struct SessionControlTests {
    init() { _ = NSApplication.shared }

    private func makeModel() -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("session-control-" + UUID().uuidString)
        return AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true,
                        preferencesStore: PreferencesStore(directory: directory))
    }

    @Test func readOnlyAppearsOnlyAfterItPersists() async throws {
        let model = makeModel()
        let id = TerminalSessionID()
        let pending = Task { await model.reportControl(id, controlling: false) }
        try await Task.sleep(for: .milliseconds(100))
        await model.reportControl(id, controlling: true)
        try await Task.sleep(for: .milliseconds(300))
        await pending.value
        #expect(model.readOnlySessions.isEmpty)
    }

    @Test func readOnlyAppearsAfterThreeHundredMilliseconds() async {
        let model = makeModel()
        let id = TerminalSessionID()
        await model.reportControl(id, controlling: false)
        #expect(model.readOnlySessions == [id])
    }

    @Test func onlyTheCurrentAttachmentOwnerMayChangeReadOnlyPresentation() async throws {
        let model = makeModel(), session = OpenCodeTabsPresentationTests.session(), old = UUID(), new = UUID(), oldAttachment = UUID(), newAttachment = UUID()
        model.apply([session]); model.route = .session(session.id)
        model.reportOpenCodeTabsAttachmentEvent(session.id, event: .began(old))
        model.reportOpenCodeTabsAttachmentEvent(session.id, event: .synchronized(owner: old, attachment: oldAttachment, controlling: true))
        model.reportOpenCodeTabsAttachmentEvent(session.id, event: .began(new))
        model.reportOpenCodeTabsAttachmentEvent(session.id, event: .synchronized(owner: new, attachment: newAttachment, controlling: false))
        model.reportOpenCodeTabsAttachmentEvent(session.id, event: .control(owner: old, attachment: oldAttachment, controlling: true))
        try await OpenCodeTabsPresentationTests.settle { model.readOnlySessions.contains(session.id) }
        model.reportOpenCodeTabsAttachmentEvent(session.id, event: .control(owner: new, attachment: newAttachment, controlling: true))
        try await OpenCodeTabsPresentationTests.settle { !model.readOnlySessions.contains(session.id) }
    }

    @Test func regainingControlClearsImmediately() async {
        let model = makeModel()
        let id = TerminalSessionID()
        await model.reportControl(id, controlling: false)
        #expect(model.readOnlySessions == [id])
        await model.reportControl(id, controlling: true)
        #expect(model.readOnlySessions.isEmpty)
    }
}
#endif
