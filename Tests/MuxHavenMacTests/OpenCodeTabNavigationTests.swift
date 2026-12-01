#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

@MainActor struct OpenCodeTabNavigationTests {
    init() { _ = NSApplication.shared }
    @MainActor private struct Fixture {
        let model: AppModel
        let host: OpenCodeRecordingHost
        var session: TerminalSession
        let attachment = UUID()
        init() {
            host = OpenCodeRecordingHost(); model = AppModel(host: host, isDemo: true)
            session = OpenCodeTabsPresentationTests.session()
            let bridge = session.openCodeNativeTabs!.bridgeID
            session.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true,
                targets: ["b", "c"].enumerated().map { i, id in .init(key: .init(bridgeID: bridge, kind: i == 0 ? .permission : .form, requestID: id,
                    sessionID: .init("ses-\(id)")), rootSessionID: .init("ses-\(id)"), firstObservedAt: Date(timeIntervalSince1970: Double(100 + i)), admissionOrder: UInt64(i + 1)) })
            model.apply([session]); model.windowIsKey = true; model.route = .session(session.id)
        }
        func bind(controlling: Bool) async {
            model.reportOpenCodeTabsAttachment(session.id, attachmentID: attachment)
            await model.reportControl(session.id, controlling: controlling, attachmentID: attachment)
        }
        func waitForOperations(_ count: Int) async throws { try await OpenCodeTabsPresentationTests.settle { await host.operations.count == count } }
    }
    @Test func quickSwitchDismissalDoesNotRestartHeldAttentionNavigation() async throws {
        let f = Fixture()
        await f.bind(controlling: true)
        f.model.goHome()
        f.model.windowIsKey = false
        await f.host.hold()
        #expect(f.model.openQuickSwitch())
        #expect(f.model.commitQuickSwitchSelection(f.session.id))
        try await f.waitForOperations(1)
        let intent = try #require(f.model.openCodeTabIntent?.id)
        f.model.windowIsKey = true
        await f.model.finishQuickSwitchDismissal()
        for _ in 0..<30 { await Task.yield() }
        #expect(f.model.openCodeTabIntent?.id == intent)
        #expect(await f.host.operations.count == 1)
        #expect(await f.host.cancellations == 0)
        // Drain every held boundary even on RED, so no continuation escapes the fixture.
        await f.host.releaseOldest()
        await f.host.releaseOldest()
        try await OpenCodeTabsPresentationTests.settle { f.model.openCodeTabIntent == nil }
    }

    @Test func topSelectionDoesNotRedirectAndPassiveRefreshNeverCreatesIntent() async throws {
        var f = Fixture(); await f.bind(controlling: true)
        f.model.performOpenCodeTabOperation(f.session.id, operation: .select(.init("ses-a")))
        try await f.waitForOperations(1)
        #expect(await f.host.operations.first?.operation == .select(.init("ses-a")))
        f.session.openCodeNativeTabs?.reportSequence = 2; f.model.apply([f.session])
        f.model.reportOpenCodeTabsRendered(f.session.id, bridgeID: f.session.openCodeNativeTabs!.bridgeID, layoutGeneration: 1, reportSequence: 2, ready: true)
        f.session.openCodeNativeTabs?.snapshot.route = .session(.init("ses-c"))
        f.session.openCodeNativeTabs?.snapshot.layoutGeneration = 2
        f.model.apply([f.session]); await Task.yield()
        #expect(await f.host.operations.count == 1)
        #expect(await f.host.takeControls == 0)
    }
    @Test func pointerSelectionAndTapProduceOneIntentAndReplyNeedsAnotherExplicitActivation() async throws {
        var f = Fixture(); await f.bind(controlling: true); f.model.route = .home
        f.model.selectSidebarRoute(.session(f.session.id), source: .pointer)
        f.model.open(f.session.id)
        try await f.waitForOperations(1)
        guard case .focusAttention(let b) = await f.host.operations[0].operation else { Issue.record("Expected request navigation"); return }
        #expect(b.key.sessionID == .init("ses-b"))
        f.session.openCodeAttention?.targets.removeFirst(); f.session.openCodeAttention?.scopeGeneration = 2
        f.model.apply([f.session]); await Task.yield(); #expect(await f.host.operations.count == 1)
        f.model.openNextNeedingYou(); try await f.waitForOperations(2)
        guard case .focusAttention(let c) = await f.host.operations[1].operation else { Issue.record("Expected next explicit request"); return }
        #expect(c.key.sessionID == .init("ses-c"))
        f.model.selectSidebarRoute(.session(f.session.id), source: .keyboard); try await f.waitForOperations(3)
    }
    @Test func readOnlyIntentWaitsForAnExplicitGrantAndCanBeReplaced() async throws {
        let f = Fixture(); await f.bind(controlling: false)
        f.model.openAttention(f.session.id)
        f.model.performOpenCodeTabOperation(f.session.id, operation: .select(.init("ses-a")))
        #expect(await f.host.operations.isEmpty); #expect(await f.host.takeControls == 0)
        #expect(f.model.takeControlTarget == f.session.id)
        await f.model.takeControl(f.session.id)
        #expect(await f.host.operations.isEmpty)
        await f.model.reportControl(f.session.id, controlling: true, attachmentID: f.attachment)
        try await f.waitForOperations(1)
        #expect(await f.host.operations.first?.operation == .select(.init("ses-a")))
        #expect(await f.host.takeControls == 1)
    }
    @Test func lateGrantAndDelayedAttachmentAfterDepartureCannotNavigate() async throws {
        let f = Fixture(); await f.bind(controlling: false)
        f.model.openAttention(f.session.id); f.model.goHome()
        await f.model.reportControl(f.session.id, controlling: true, attachmentID: f.attachment)
        #expect(await f.host.operations.isEmpty)
        let g = Fixture(); g.model.openAttention(g.session.id); g.model.goHome(); await g.bind(controlling: true)
        #expect(await g.host.operations.isEmpty)
    }
    @Test(arguments: [false, true]) func closeOrReorderWhileAwaitingControlInvalidatesTheTarget(close: Bool) async throws {
        var f = Fixture(); await f.bind(controlling: false)
        f.model.performOpenCodeTabOperation(f.session.id, operation: .select(.init("ses-b")))
        f.session.openCodeNativeTabs?.snapshot.layoutGeneration = 2
        if close { f.session.openCodeNativeTabs?.snapshot.tabs.removeAll { $0.sessionID == .init("ses-b") } }
        else { f.session.openCodeNativeTabs?.snapshot.tabs.reverse() }
        f.model.apply([f.session])
        await f.model.reportControl(f.session.id, controlling: true, attachmentID: f.attachment)
        #expect(await f.host.operations.isEmpty)
    }
    @Test func externalChromeWithdrawsImmediatelyOnAttachmentLoss() async {
        var f = Fixture(); f.model.openCodeTabTakeoverAvailable = true; await f.bind(controlling: true)
        f.session.openCodeNativeTabs?.presentation = .external; f.model.apply([f.session])
        #expect(f.model.openCodeTabStripState(f.session.id) != nil)
        f.model.reportOpenCodeTabsAttachment(f.session.id, attachmentID: nil)
        #expect(f.model.openCodeTabStripState(f.session.id) == nil)
    }
    @Test func obsoleteAttachmentCallbacksCannotClearOrAuthorizeTheReplacement() async throws {
        let f = Fixture(), old = UUID(), new = UUID(), oldAttachment = UUID()
        f.model.reportOpenCodeTabsAttachmentEvent(f.session.id, event: .began(old))
        f.model.reportOpenCodeTabsAttachmentEvent(f.session.id, event: .synchronized(owner: old, attachment: oldAttachment, controlling: true))
        f.model.reportOpenCodeTabsAttachmentEvent(f.session.id, event: .began(new))
        f.model.reportOpenCodeTabsAttachmentEvent(f.session.id, event: .synchronized(owner: new, attachment: f.attachment, controlling: false))
        f.model.performOpenCodeTabOperation(f.session.id, operation: .select(.init("ses-a")))
        f.model.reportOpenCodeTabsAttachmentEvent(f.session.id, event: .control(owner: old, attachment: oldAttachment, controlling: true))
        f.model.reportOpenCodeTabsAttachmentEvent(f.session.id, event: .lost(old))
        #expect(f.model.openCodeTabsAttachments[f.session.id] == f.attachment)
        #expect(await f.host.operations.isEmpty)
        f.model.reportOpenCodeTabsAttachmentEvent(f.session.id, event: .control(owner: new, attachment: f.attachment, controlling: true))
        try await f.waitForOperations(1)
    }
    @Test func lateReceiptCannotFocusAnObsoleteIntent() async throws {
        let f = Fixture(); await f.bind(controlling: true); await f.host.hold()
        var focuses = 0; f.model.focusOpenCodeTerminal = { _ in focuses += 1 }
        f.model.performOpenCodeTabOperation(f.session.id, operation: .select(.init("ses-b"))); try await f.waitForOperations(1)
        f.model.performOpenCodeTabOperation(f.session.id, operation: .select(.init("ses-c"))); try await f.waitForOperations(2)
        await f.host.releaseOldest(); await Task.yield(); #expect(focuses == 0)
        await f.host.releaseOldest()
        try await OpenCodeTabsPresentationTests.settle { focuses == 1 }
        #expect(await f.host.cancellations >= 1); #expect(await f.host.operations.count == 2)
    }
    @Test func conversationSurfaceKeepsStripWithNativePresentation() async throws {
        var conversation = OpenCodeTabsPresentationTests.session()
        conversation.surface = .conversation
        conversation.openCodeNativeTabs?.presentation = .native
        let host = ConversationTestHost(), model = AppModel(host: host, isDemo: true)
        await host.setSessions([conversation])
        await host.setRuntime(.init(buildIdentity: nil, hostID: UUID(), generation: UUID(),
            openCodeLaunchRevision: 5, openCodeConversationRevision: 1), for: conversation.id)
        model.apply([conversation]); model.route = .session(conversation.id)
        await model.refreshTerminalRuntimeInfo(for: conversation.id)
        try await OpenCodeTabsPresentationTests.settle {
            model.openCodeTabStripState(conversation.id) != nil
        }
        #expect(!model.openCodeTabTakeoverAvailable)
        #expect(model.openCodeTabStripState(conversation.id) != nil)
        // The native conversation strip is not the TUI takeover preference.
        model.setOpenCodeNativeTabs(false)
        #expect(!model.preferences.openCodeNativeTabs)
        #expect(model.openCodeTabStripState(conversation.id) != nil)

        var tui = OpenCodeTabsPresentationTests.session()
        tui.openCodeNativeTabs?.presentation = .native
        model.setOpenCodeNativeTabs(true)
        model.apply([tui]); model.route = .session(tui.id)
        #expect(model.openCodeTabStripState(tui.id) == nil)
    }

    @Test func nativeActionsUseStableIdentityAndLastCloseKeepsTheSidebarAndAttachment() async throws {
        var f = Fixture(); await f.bind(controlling: true)
        f.model.performOpenCodeTabOperation(f.session.id, operation: .move(sessionID: .init("ses-b"), before: .init("ses-c")))
        try await f.waitForOperations(1)
        let lastTab = Array(f.session.openCodeNativeTabs!.snapshot.tabs.prefix(1))
        f.session.openCodeNativeTabs?.snapshot.tabs = lastTab
        f.session.openCodeNativeTabs?.snapshot.layoutGeneration = 2; f.session.openCodeAttention?.targets = []
        f.model.apply([f.session])
        f.model.performOpenCodeTabOperation(f.session.id, operation: .close(.init("ses-a"))); try await f.waitForOperations(2)
        f.session.openCodeNativeTabs?.snapshot.tabs = []; f.session.openCodeNativeTabs?.snapshot.route = .home
        f.session.openCodeNativeTabs?.snapshot.layoutGeneration = 3; f.model.apply([f.session])
        f.model.performOpenCodeTabOperation(f.session.id, operation: .new); try await f.waitForOperations(3)
        f.model.performOpenCodeTabOperation(f.session.id, operation: .reopen); try await f.waitForOperations(4)
        #expect(f.model.sessions.count == 1); #expect(f.model.openCodeTabsAttachments[f.session.id] == f.attachment)
        #expect(await f.host.creates == 0); #expect(await f.host.terminations == 0)
        #expect(await f.host.operations.map(\.operation) == [.move(sessionID: .init("ses-b"), before: .init("ses-c")), .close(.init("ses-a")), .new, .reopen])
    }
}
#endif
