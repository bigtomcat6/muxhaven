#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

/// Task 13 app-side contract: the conversation model owns its attachment and projection,
/// while the Host keeps the surface and core alive across view detach.
@MainActor
struct ConversationModelTests {
    init() { _ = NSApplication.shared }

    private func state(
        session: HarnessSessionID? = HarnessSessionID("ses_root"),
        entries: [OpenCodeConversationEntry] = [],
        messages: [OpenCodeMessageFact] = [],
        footers: [OpenCodeReplyFooter] = [],
        revertedAt: String? = nil,
        selectionGeneration: UInt64 = 0
    ) -> OpenCodeConversationState {
        OpenCodeConversationState(
            sessionID: session, entries: entries, messages: messages,
            replyFooters: footers, revertedAt: revertedAt,
            selectionGeneration: selectionGeneration
        )
    }

    private func assistantMessage(_ id: String, at time: TimeInterval = 1) -> OpenCodeMessageFact {
        OpenCodeMessageFact(id: id, kind: .assistant, created: Date(timeIntervalSince1970: time))
    }

    private func textEntry(_ id: String, message: String, _ text: String) -> OpenCodeConversationEntry {
        OpenCodeConversationEntry(id: id, messageID: message, kind: .text(text))
    }

    private func tuiSession(
        version: String, record: SessionRecordID = SessionRecordID()
    ) -> TerminalSession {
        var launch = OpenCodeLaunchContext(workingDirectory: "/tmp", home: "/tmp")
        launch.profile = .v2_1_4
        launch.reportedVersion = version
        let resume = OpenCodeResumeContext(
            sessionID: HarnessSessionID("ses_tui"), launch: launch, evidence: .lastPrompt
        )
        var session = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record, openCodeResume: resume
        )
        session.openCodeNativeTabs = .init(
            bridgeID: UUID(), reportSequence: 1,
            snapshot: .init(
                layoutGeneration: 1, enabled: true, route: .session(.init("ses_tui")),
                tabs: [.init(sessionID: .init("ses_tui"), title: "TUI", active: true, busy: false, attention: false)],
                canCreate: true, canReopen: true, complete: true
            ),
            controlsAvailable: true, presentation: .native
        )
        return session
    }

    private func conversationSession(
        record: SessionRecordID = SessionRecordID(),
        selected: HarnessSessionID? = HarnessSessionID("ses_root")
    ) -> TerminalSession {
        var session = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record, surface: .conversation,
            openCodeConversationTabs: [HarnessSessionID("ses_root"), HarnessSessionID("ses_other")],
            openCodeConversationSelected: selected
        )
        session.openCodeNativeTabs = .init(
            bridgeID: UUID(), reportSequence: 1,
            snapshot: .init(
                layoutGeneration: 1, enabled: true, route: selected.map { .session($0) } ?? .home,
                tabs: [HarnessSessionID("ses_root"), HarnessSessionID("ses_other")].map {
                    .init(sessionID: $0, title: $0.rawValue, active: $0 == selected, busy: false, attention: false)
                },
                canCreate: false, canReopen: false, complete: true
            ),
            controlsAvailable: true, presentation: .native
        )
        return session
    }

    private func waitUntil(
        _ timeout: Duration = .seconds(2), _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            await Task.yield()
        }
    }

    @Test func updatesApplyInSequence() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [textEntry("a:0", message: "a", "one")], messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state != nil }

        await host.yield(.entries(
            sequence: 2,
            upserts: [textEntry("a:0", message: "a", "updated"), textEntry("b:0", message: "b", "two")],
            removed: [], messages: [assistantMessage("b", at: 2)], replyFooters: []
        ), to: terminal)
        try await waitUntil { model.state?.entries.last?.id == "b:0" }
        #expect(model.state?.entries.first?.kind == .text("updated"))
        #expect(model.state?.messages.map(\.id) == ["b"])

        await model.detach()
    }

    @Test func sequenceGapReattaches() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: terminal)
        try await waitUntil { model.state != nil }

        await host.yield(.snapshot(sequence: 3, state(session: HarnessSessionID("ses_new"))), to: terminal)
        try await waitUntil { await host.attachCount == 2 }
        #expect(await host.detachCount == 1)
        await model.detach()
    }

    @Test func atomicEntriesUpdateReplacesFactsAndFooters() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "a", lastEntryID: "a:0", finished: Date(timeIntervalSince1970: 1),
            line: .init(agent: nil, providerID: nil, modelID: nil, variant: nil, tokensPerSecond: nil),
            duration: nil, interrupted: false
        )
        await host.yield(.snapshot(sequence: 1, state(
            entries: [textEntry("a:0", message: "a", "one"), textEntry("b:0", message: "b", "two")],
            messages: [assistantMessage("a")], footers: [footer]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 2 }

        let replacement = OpenCodeReplyFooter(
            boundaryMessageID: "b", lastEntryID: "b:0", finished: Date(timeIntervalSince1970: 2),
            line: .init(agent: nil, providerID: nil, modelID: nil, variant: nil, tokensPerSecond: nil),
            duration: 1, interrupted: false
        )
        await host.yield(.entries(
            sequence: 2, upserts: [textEntry("b:0", message: "b", "replaced")],
            removed: ["a:0"], messages: [assistantMessage("b", at: 2)], replyFooters: [replacement]
        ), to: terminal)
        try await waitUntil { model.state?.messages.map(\.id) == ["b"] }
        #expect(model.state?.entries.map(\.id) == ["b:0"])
        #expect(model.state?.entries.first?.kind == .text("replaced"))
        #expect(model.state?.replyFooters == [replacement])
        await model.detach()
    }

    @Test func detachOnViewDisappearKeepsSurface() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        await host.setSessions([conversationSession()])
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        let attachment = try #require(model.attachmentID)
        await model.detach()
        #expect(await host.detached == [attachment])
        #expect(await host.terminateCalls.isEmpty)
        #expect(await host.sessions().first?.process.isLive == true)
    }

    @Test func copyWritesPasteboardMarkdownSource() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal, pasteboard: pasteboard)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [textEntry("a:0", message: "a", "**bold** source")],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state != nil }
        #expect(model.copyReply(through: "a") == .copied)
        #expect(pasteboard.string(forType: .string) == "**bold** source")
        await model.detach()
    }

    @Test func copyNoTextReportsWithoutWriting() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal, pasteboard: pasteboard)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [textEntry("a:0", message: "a", "")],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state != nil }
        let before = pasteboard.changeCount
        #expect(model.copyReply(through: "a") == .noText)
        #expect(pasteboard.changeCount == before)
        #expect(model.copyReply(through: "missing") == .noReply)
        await model.detach()
    }

    @Test func copyUsesMessageFactsWithExclusiveRevertBoundary() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal, pasteboard: pasteboard)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [textEntry("a:0", message: "a", "kept"), textEntry("b:0", message: "b", "reverted")],
            messages: [assistantMessage("a"), assistantMessage("b", at: 2)],
            revertedAt: "b"
        )), to: terminal)
        try await waitUntil { model.state != nil }
        #expect(model.copyReply(through: nil) == .copied)
        #expect(pasteboard.string(forType: .string) == "kept")
        await model.detach()
    }

    @Test func conversationModelRejectsLateOldAttachmentUpdates() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        let old = try #require(await host.latestContinuation(for: terminal))
        await host.yield(.snapshot(sequence: 1, state(session: HarnessSessionID("ses_old"))), to: terminal)
        try await waitUntil { model.state?.sessionID == HarnessSessionID("ses_old") }

        await model.detach()
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(session: HarnessSessionID("ses_new"))), to: terminal)
        try await waitUntil { model.state?.sessionID == HarnessSessionID("ses_new") }
        old.yield(.snapshot(sequence: 2, state(session: HarnessSessionID("ses_stale"))))
        await Task.yield()
        #expect(model.state?.sessionID == HarnessSessionID("ses_new"))
        await model.detach()
    }

    @Test func newTabUsesConversationByDefaultOnAllowlist() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("conversation-launch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let model = AppModel(host: host, isDemo: true)
        #expect(model.preferences.openCodeNewTabSurface == .conversation)
        model.showLaunchPanel()
        let error = await model.launch(
            LaunchRequest(harness: .opencode, directory: root.path), available: [.opencode]
        )
        #expect(error == nil)
        #expect(await host.conversationCreateCalls.count == 1)
        #expect(await host.createCalls.isEmpty)
        #expect(await host.conversationCreateCalls.first?.workingDirectory == root.path)
    }

    @Test func olderHostRefusesUnknownCreationAndHidesToggle() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 3,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: nil))
        let session = tuiSession(version: "2.2.5")
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        #expect(model.openCodeSurfaceToggle(session.id) == nil)

        model.showLaunchPanel()
        let error = await model.launch(
            LaunchRequest(harness: .opencode, directory: "/tmp"), available: [.opencode]
        )
        #expect(error == Strings.openCodeLaunchIssue(.olderHost))
        #expect(await host.conversationCreateCalls.isEmpty)
        #expect(await host.createCalls.isEmpty)
    }

    @Test func nonOpenCodeSessionHidesToggle() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let session = TerminalSession(title: "Shell", workingDirectory: "/tmp", harness: .shell, process: .running)
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        #expect(model.openCodeSurfaceToggle(session.id) == nil)
    }

    @Test func version214HidesToggle() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let session = tuiSession(version: "2.1.4")
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        #expect(model.openCodeSurfaceToggle(session.id) == nil)
    }

    @Test(arguments: [nil, 0, 2] as [Int?])
    func owningHostMustAdvertiseExactSurfaceLifecycle(revision: Int?) async throws {
        let host = ConversationTestHost()
        await host.setRuntime(surfaceRuntime())
        let session = conversationSession()
        await host.setSessions([session])
        await host.setRuntime(surfaceRuntime(revision: revision), for: session.id)
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()

        #expect(model.openCodeSurfaceToggle(session.id) == nil)
        await model.switchSurface(session.id, to: .tui, draft: "keep")
        #expect(await host.switchCalls.isEmpty)
        #expect(model.route == .session(session.id))
    }

    @Test func ownerCapabilityDoesNotUseNewWorkDefaultAndSurvivesFocusChange() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(nil)
        let conversation = conversationSession(), tui = tuiSession(version: "2.2.5")
        await host.setSessions([conversation, tui])
        await host.setRuntime(surfaceRuntime(), for: conversation.id)
        await host.setRuntime(surfaceRuntime(), for: tui.id)
        let model = AppModel(host: host, isDemo: true)
        model.apply([conversation, tui]); model.route = .session(conversation.id)
        await model.refreshRuntimeInfo()
        #expect(model.hostRuntimeInfo == nil)
        #expect(model.openCodeSurfaceToggle(conversation.id) == .tui)
        let projection = model.conversationModel(for: conversation.id)
        projection.draft = "retained"

        model.route = .session(tui.id)
        try await waitUntil { model.openCodeSurfaceToggle(tui.id) == .conversation }
        #expect(model.openCodeSurfaceToggle(tui.id) == .conversation)
        model.route = .session(conversation.id)
        try await waitUntil { model.openCodeSurfaceToggle(conversation.id) == .tui }
        #expect(model.conversationModel(for: conversation.id) === projection)
        #expect(projection.draft == "retained")
        #expect(model.openCodeSurfaceToggle(conversation.id) == .tui)
    }

    @Test func switchRechecksUnavailableOrChangedGenerationBeforeMutation() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(surfaceRuntime())
        let session = conversationSession()
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let projection = model.conversationModel(for: session.id)
        projection.draft = "not delivered"
        await host.setRuntime(surfaceRuntime(), for: session.id)
        await model.switchSurface(session.id, to: .tui, draft: projection.draft)
        #expect(await host.switchCalls.isEmpty)

        await host.setRuntime(nil, for: session.id)
        await model.switchSurface(session.id, to: .tui, draft: projection.draft)
        #expect(await host.switchCalls.isEmpty)
        #expect(model.terminalRuntimeInfo[session.id] == nil)
        #expect(projection.draft == "not delivered")
        #expect(model.conversationModel(for: session.id) === projection)
    }

    @Test func unavailableConversationOwnerHidesTabsWithoutChangingPTYTabs() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(surfaceRuntime())
        let conversation = conversationSession(), tui = tuiSession(version: "2.2.5")
        await host.setSessions([conversation, tui])
        await host.setRuntime(nil, for: conversation.id)
        let model = AppModel(host: host, isDemo: true)
        model.apply([conversation, tui]); model.route = .session(conversation.id)
        await model.refreshRuntimeInfo()
        #expect(model.openCodeTabStripState(conversation.id) == nil)
        model.performOpenCodeTabOperation(conversation.id, operation: .new)
        #expect(model.openCodeTabIntent == nil)
        #expect(await host.tabCalls.isEmpty)
        #expect(model.session(conversation.id)?.openCodeConversationSelected == conversation.openCodeConversationSelected)
        #expect(model.session(conversation.id)?.openCodeConversationTabs == conversation.openCodeConversationTabs)
        #expect(await host.terminateCalls.isEmpty)

        model.route = .session(tui.id)
        await model.refreshRuntimeInfo()
        #expect(model.openCodeSurfaceToggle(tui.id) == .conversation)
        #expect(model.session(tui.id)?.openCodeNativeTabs == tui.openCodeNativeTabs)
    }

    @Test func lateRuntimeReplyCannotReviveRemovedLifetimeOrOverwriteNewGeneration() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(surfaceRuntime())
        let session = conversationSession()
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session])
        await host.holdNextRuntimeInfo()
        let old = Task { await model.refreshTerminalRuntimeInfo(for: session.id) }
        await host.waitForRuntimeInfoStart()
        let current = surfaceRuntime()
        await host.setRuntime(current, for: session.id)
        await model.refreshTerminalRuntimeInfo(for: session.id)
        await host.releaseRuntimeInfo()
        _ = await old.value
        #expect(model.terminalRuntimeInfo[session.id] == current)

        await host.holdNextRuntimeInfo()
        let removed = Task { await model.refreshTerminalRuntimeInfo(for: session.id) }
        await host.waitForRuntimeInfoStart()
        model.apply([])
        await host.releaseRuntimeInfo()
        _ = await removed.value
        #expect(model.terminalRuntimeInfo[session.id] == nil)
    }

    private func surfaceRuntime(revision: Int? = 1) -> HostRuntimeInfo {
        HostRuntimeInfo(buildIdentity: nil, hostID: UUID(), generation: UUID(),
            openCodeLaunchRevision: 5, openCodeTabAttentionRevision: 1,
            openCodeNativeTabsRevision: 1, openCodeSharedServiceRevision: 1,
            openCodeConversationRevision: 1, hostLifecycleRevision: 1,
            recordTransferRevision: 1, surfaceLifecycleRevision: revision)
    }

    @Test func verified225TUIShowsConversationToggle() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let tui = tuiSession(version: "2.2.5")
        let conversation = conversationSession()
        await host.setSessions([tui, conversation])
        let model = AppModel(host: host, isDemo: true)
        model.apply([tui, conversation])

        model.route = .session(tui.id)
        await model.refreshRuntimeInfo()
        #expect(model.openCodeSurfaceToggle(tui.id) == .conversation)

        model.route = .session(conversation.id)
        await model.refreshRuntimeInfo()
        #expect(model.openCodeSurfaceToggle(conversation.id) == .tui)
    }

    @Test func ownerLaunchRevisionSelectsNative24Admission() async throws {
        // Revision 6 admitted the 2.4 TUI, but only revision 7 admits its native
        // conversation. The toggle follows the owning Host, not this App build.
        for (revision, expected) in ([(6, nil), (7, OpenCodeSurface.conversation)]
            as [(Int, OpenCodeSurface?)]) {
            let host = ConversationTestHost()
            await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: revision,
                openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
                openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
                hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
            let tui = tuiSession(version: "2.4.0")
            await host.setSessions([tui])
            let model = AppModel(host: host, isDemo: true)
            model.apply([tui])
            model.route = .session(tui.id)
            await model.refreshRuntimeInfo()
            #expect(model.openCodeSurfaceToggle(tui.id) == expected, "revision \(revision)")
        }
    }

    @Test func bothLaunchPanelEntryPointsUseVerified225ConversationPolicy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("conversation-panels-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let model = AppModel(host: host, isDemo: true)
        let reference = try model.registerOpenCodeConfiguration(name: "Work", file: root.appendingPathComponent("a.json"))
        let existing = TerminalSession(
            title: "Existing", workingDirectory: root.path, harness: .opencode,
            process: .running, openCodeConfiguration: reference
        )

        model.showOpenCodeLaunchPanel(from: existing)
        _ = await model.launch(
            LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: reference),
            available: [.opencode]
        )
        model.showLaunchPanel()
        _ = await model.launch(
            LaunchRequest(harness: .opencode, directory: root.path, openCodeConfiguration: reference),
            available: [.opencode]
        )

        #expect(await host.conversationCreateCalls.count == 2)
        #expect(await host.conversationCreateCalls.allSatisfy { $0.workingDirectory == root.path })
        #expect(await host.conversationCreateCalls.allSatisfy { $0.configuration == reference })
        #expect(await host.createCalls.isEmpty)
    }

    @Test func shellLaunchRemainsShell() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let model = AppModel(host: host, isDemo: true)
        model.showLaunchPanel()
        _ = await model.launch(LaunchRequest(harness: .shell, directory: "/tmp"), available: [.shell])
        #expect(await host.createCalls.count == 1)
        #expect(await host.createCalls.first?.startup == nil)
        #expect(await host.conversationCreateCalls.isEmpty)
    }

    @Test func newTabSurfacePreferenceUsesTUIWithoutConversationPreflight() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let model = AppModel(host: host, isDemo: true)
        model.setOpenCodeNewTabSurface(.tui)
        #expect(model.preferences.openCodeNewTabSurface == .tui)
        model.showLaunchPanel()
        let error = await model.launch(
            LaunchRequest(harness: .opencode, directory: "/tmp"), available: [.opencode]
        )
        #expect(error == nil)
        #expect(await host.conversationCreateCalls.isEmpty)
        #expect(await host.createCalls.count == 1)
        #expect(await host.createCalls.first?.startup?.harness == .opencode)
        #expect(model.openCodeSurfaceNotice == nil)
    }

    @Test func newTabSurfacePreferenceDoesNotChangeExistingTabsOrShells() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let session = conversationSession()
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        await model.refreshTerminalRuntimeInfo(for: session.id)
        model.setOpenCodeNewTabSurface(.tui)
        #expect(model.session(session.id)?.surface == .conversation)
        #expect(model.openCodeSurfaceToggle(session.id) == .tui)

        model.showLaunchPanel()
        _ = await model.launch(LaunchRequest(harness: .shell, directory: "/tmp"), available: [.shell])
        #expect(await host.createCalls.count == 1)
        #expect(await host.conversationCreateCalls.isEmpty)
    }

    @Test func non225VersionFallsBackSilentlyToTUI() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        await host.setConversationCreateError(.launchFailed(OpenCodeLaunchIssue.unsupportedRuntime.rawValue))
        let model = AppModel(host: host, isDemo: true)
        model.showLaunchPanel()
        let error = await model.launch(
            LaunchRequest(harness: .opencode, directory: "/tmp"), available: [.opencode]
        )
        #expect(error == nil)
        #expect(await host.conversationCreateCalls.count == 1)
        #expect(await host.createCalls.count == 1)
        #expect(model.openCodeSurfaceNotice == nil)
        #expect(await host.createCalls.first?.startup?.harness == .opencode)
    }

    @Test func cancelledNativeCreateDoesNotLaunchFallback() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        await host.setHoldConversationCreate()
        let model = AppModel(host: host, isDemo: true)
        model.showLaunchPanel()
        let task = Task {
            await model.launch(LaunchRequest(harness: .opencode, directory: "/tmp"), available: [.opencode])
        }
        await host.waitForConversationCreateStart()
        model.launchPanel = nil
        model.showLaunchPanel()
        await host.releaseConversationCreate()
        _ = await task.value
        #expect(await host.createCalls.isEmpty)
        #expect(await host.terminateCalls.count == 1)
        #expect(model.launchPanel != nil)
    }

    @Test func unconfirmedSwitchReconcilesCatalogueAndKeepsDraftsWithoutReplay() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        await host.setSessions([session])
        await host.setSwitchError(.surfaceSwitchOutcomeUnknown)
        await host.setHoldSwitch()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.drafts = ["ses_root": "captured handoff", "ses_other": "unsent other tab"]
        let captured = conversation.draft
        let switching = Task { await model.switchSurface(session.id, to: .tui, draft: captured) }
        await host.waitForSwitchStart()
        // The Host committed even though its reply missed the deadline.
        await host.setSessions([replacement])
        await host.releaseSwitch()
        await switching.value

        #expect(await host.switchCalls.count == 1)
        #expect(model.openCodeTabActionError == nil)
        #expect(model.openCodeSurfaceNotice == Strings.openCodeSwitchOutcomeUnconfirmed)
        #expect(model.sessions.map(\.id) == [replacement.id])
        let destination = try #require(model.conversationModels[replacement.id])
        #expect(destination.drafts["ses_root"] == "captured handoff")
        #expect(destination.drafts["ses_other"] == "unsent other tab")
        #expect(conversation.drafts.isEmpty)
    }

    @Test func lostSwitchReplyAfterCatalogueReplacementKeepsCapturedDraft() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        await host.setSessions([session])
        await host.setSwitchError(.notRunning)
        await host.setHoldSwitch()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.drafts = ["ses_root": "captured handoff", "ses_other": "unsent other tab"]
        let captured = conversation.draft
        let switching = Task { await model.switchSurface(session.id, to: .tui, draft: captured) }
        await host.waitForSwitchStart()
        // The catalogue confirms the replacement before the reply is lost.
        model.apply([replacement])
        await host.releaseSwitch()
        await switching.value

        #expect(await host.switchCalls.count == 1)
        #expect(model.openCodeTabActionError != nil)
        let destination = try #require(model.conversationModels[replacement.id])
        #expect(destination.drafts["ses_root"] == "captured handoff")
        #expect(destination.drafts["ses_other"] == "unsent other tab")
        #expect(conversation.drafts.isEmpty)
    }

    @Test func failedSwitchKeepsDraftAndShowsReason() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let session = conversationSession()
        await host.setSessions([session])
        await host.setSwitchError(.stillRunning)
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.draft = "keep me"

        await model.switchSurface(session.id, to: .tui, draft: conversation.draft)
        #expect(model.openCodeTabActionError != nil)
        #expect(conversation.drafts[conversation.draftKey] == "keep me")
        #expect(model.route == .session(session.id))
        await conversation.detach()
    }

    @Test func successfulSwitchClearsDraftAndFollowsRoute() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        await host.setSessions([session])
        await host.setSwitchResult(replacement)
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.draft = "handoff"

        await model.switchSurface(session.id, to: .tui, draft: conversation.draft)
        #expect(model.openCodeTabActionError == nil)
        #expect(model.route == .session(replacement.id))
        #expect(conversation.drafts[conversation.draftKey] == nil)
        #expect(await host.switchCalls.count == 1)
        #expect(await host.switchCalls.first?.draft == "handoff")
    }

    @Test func switchPreservesRecordReadBaseline() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let read = ReadState(unreadSince: Date(timeIntervalSince1970: 10), readAttentionSequence: 7)
        let metadata = SessionMetadata(customName: "Keep", pinned: true, read: read)
        var session = conversationSession(record: record)
        session.metadata = metadata
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record, metadata: metadata
        )
        await host.setSessions([session])
        await host.setSwitchResult(replacement)
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()

        await model.switchSurface(session.id, to: .tui, draft: nil)
        let entry = try #require(model.store.entries[replacement.id])
        #expect(entry.read.readAttentionSequence == 7)
        #expect(entry.pinned)
        #expect(entry.customName == "Keep")
        #expect(model.route == .session(replacement.id))
    }

    @Test func conversationDetachCancelsPendingTabWorkWithoutEndingCore() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let session = conversationSession()
        await host.setSessions([session])
        await host.setHoldTabOperations()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { model.openCodeTabsAttachments[session.id] != nil }
        model.performOpenCodeTabOperation(session.id, operation: .select(.init("ses_other")))
        try await waitUntil { await host.tabCalls.count == 1 }

        await conversation.detach()
        try await waitUntil { await host.tabCancellations == 1 }
        #expect(model.openCodeTabIntent == nil)
        #expect(await host.terminateCalls.isEmpty)
        #expect(await host.sessions().first?.process.isLive == true)
        await host.releaseOldestTabOperation()
    }

    @Test func surfaceSwitchClearsOnlyCapturedDraftAndPreservesOtherDrafts() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        await host.setSessions([session])
        await host.setSwitchResult(replacement)
        await host.setHoldSwitch()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.draft = "A handoff"
        let captured = conversation.draft
        let switching = Task { await model.switchSurface(session.id, to: .tui, draft: captured) }
        await host.waitForSwitchStart()

        // The user selects and edits another tab while the switch is suspended.
        await host.yield(.snapshot(sequence: 2, state(session: HarnessSessionID("ses_other"))), to: session.id)
        try await waitUntil { conversation.state?.sessionID == HarnessSessionID("ses_other") }
        conversation.draft = "B edited during await"
        await host.releaseSwitch()
        await switching.value

        #expect(model.openCodeTabActionError == nil)
        #expect(conversation.drafts[HarnessSessionID("ses_root").rawValue] == nil)
        let replacementModel = model.conversationModel(for: replacement.id)
        #expect(replacementModel.drafts[HarnessSessionID("ses_other").rawValue] == "B edited during await")
        #expect(replacementModel.drafts[HarnessSessionID("ses_root").rawValue] == nil)
    }

    @Test func catalogueReplacementBeforeReplyCarriesDraftsAndClearsCaptured() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        await host.setSessions([session])
        await host.setSwitchResult(replacement)
        await host.setHoldSwitch()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        let capturedKey = HarnessSessionID("ses_root").rawValue
        let editedKey = HarnessSessionID("ses_other").rawValue
        let destinationKey = "ses_previous"
        conversation.drafts[capturedKey] = "A handoff"
        conversation.drafts[editedKey] = "B before"
        conversation.drafts[destinationKey] = "C source"
        let captured = conversation.drafts[capturedKey]
        let switching = Task { await model.switchSurface(session.id, to: .tui, draft: captured) }
        await host.waitForSwitchStart()

        // The Host publishes the committed replacement before the switch reply arrives.
        model.apply([replacement])
        #expect(model.conversationModels[session.id] == nil)
        #expect(model.route == .session(replacement.id))
        let destination = model.conversationModel(for: replacement.id)
        destination.drafts[destinationKey] = "C destination newer"
        conversation.drafts[editedKey] = "B edited after catalogue"

        await host.releaseSwitch()
        await switching.value

        #expect(model.openCodeTabActionError == nil)
        #expect(model.conversationModels[replacement.id] === destination)
        #expect(destination.drafts[capturedKey] == nil)
        #expect(destination.drafts[editedKey] == "B edited after catalogue")
        #expect(destination.drafts[destinationKey] == "C destination newer")
        #expect(conversation.drafts.isEmpty)
        #expect(model.route == .session(replacement.id))
    }

    @Test func catalogueReplacementBeforeReplyKeepsEditedCapturedDraft() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        await host.setSessions([session])
        await host.setSwitchResult(replacement)
        await host.setHoldSwitch()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.draft = "A handoff"
        let captured = conversation.draft
        let switching = Task { await model.switchSurface(session.id, to: .tui, draft: captured) }
        await host.waitForSwitchStart()

        model.apply([replacement])
        conversation.draft = "A edited after capture"
        await host.releaseSwitch()
        await switching.value

        let destination = try #require(model.conversationModels[replacement.id])
        #expect(model.openCodeTabActionError == nil)
        #expect(destination.drafts[HarnessSessionID("ses_root").rawValue] == "A edited after capture")
        #expect(conversation.drafts.isEmpty)
    }

    @Test(arguments: [false, true])
    func staleSwitchReplyCannotReplaceNewerRecordLifetime(editedCaptured: Bool) async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        let newer = TerminalSession(
            title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
            process: .running, recordID: record
        )
        await host.setSessions([session])
        await host.setSwitchResult(replacement)
        await host.setHoldSwitch()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.drafts = [
            "ses_root": "captured handoff", "ses_other": "unsent other tab",
            "ses_conflict": "older source edit", "": "unsent Home"
        ]
        let captured = conversation.draft
        let switching = Task { await model.switchSurface(session.id, to: .tui, draft: captured) }
        await host.waitForSwitchStart()

        model.apply([replacement])
        model.apply([newer])
        #expect(model.conversationModels[session.id] == nil)
        let destination = model.conversationModel(for: newer.id)
        destination.drafts = ["ses_conflict": "current lifetime edit", "ses_new": "current only"]
        conversation.drafts["ses_other"] = "late other tab edit"
        if editedCaptured { conversation.drafts["ses_root"] = "edited captured draft" }
        await host.releaseSwitch()
        await switching.value

        #expect(model.sessions.map(\.id) == [newer.id])
        #expect(model.route == .session(newer.id))
        #expect(model.conversationModels[newer.id] === destination)
        #expect(model.conversationModels[session.id] == nil)
        #expect(model.conversationModels[replacement.id] == nil)
        #expect(destination.drafts == [
            "ses_other": "late other tab edit", "ses_conflict": "current lifetime edit",
            "ses_new": "current only", "": "unsent Home"
        ].merging(editedCaptured ? ["ses_root": "edited captured draft"] : [:]) { _, new in new })
        #expect(conversation.drafts.isEmpty)
    }

    @Test(arguments: [false, true])
    func switchCleanupCannotAdoptStaleReplyOrLoseLateDrafts(recordRemoved: Bool) async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let record = SessionRecordID()
        let session = conversationSession(record: record)
        let replacement = tuiSession(version: "2.2.5", record: record)
        let newer = conversationSession(record: record)
        let current = conversationSession(record: record)
        await host.setSessions([session])
        await host.setSwitchResult(replacement)
        await host.setHoldSwitch()
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        conversation.drafts = ["ses_root": "captured handoff", "ses_other": "unsent other tab"]
        let captured = conversation.draft
        let switching = Task { await model.switchSurface(session.id, to: .tui, draft: captured) }
        await host.waitForSwitchStart()
        await host.setHoldNextDetach()
        await host.releaseSwitch()
        await host.waitForDetachStart()

        // Cleanup suspends the real switch while the catalogue advances B → C → D.
        model.apply([replacement])
        model.apply([newer])
        model.apply(recordRemoved ? [] : [current])
        let destination: ConversationModel?
        if recordRemoved { destination = nil }
        else {
            destination = model.conversationModel(for: current.id)
            destination?.drafts = ["ses_other": "D wins", "ses_new": "D only"]
        }
        conversation.drafts["ses_root"] = "edited during cleanup"
        conversation.drafts["ses_late"] = "added during cleanup"
        await host.releaseDetach()
        await switching.value

        #expect(model.sessions.map(\.id) == (recordRemoved ? [] : [current.id]))
        #expect(model.route == (recordRemoved ? .home : .session(current.id)))
        #expect(model.conversationModels[session.id] == nil)
        #expect(model.conversationModels[replacement.id] == nil)
        #expect(model.conversationModels[newer.id] == nil)
        if recordRemoved {
            #expect(model.conversationModels.isEmpty)
        } else {
            #expect(model.conversationModels[current.id] === destination)
            #expect(destination?.drafts == [
                "ses_root": "edited during cleanup", "ses_other": "D wins",
                "ses_late": "added during cleanup", "ses_new": "D only"
            ])
            #expect(conversation.drafts.isEmpty)
        }
    }

    @Test func takeControlActionGrantsConversationAttachmentAndResumesPendingIntentOnce() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let session = conversationSession()
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        let attachment = try #require(model.openCodeTabsAttachments[session.id])

        model.setOpenCodeTabsControl(session.id, attachmentID: attachment, controlling: false)
        model.performOpenCodeTabOperation(session.id, operation: .select(HarnessSessionID("ses_other")))
        #expect(model.takeControlTarget == session.id)
        #expect(await host.tabCalls.isEmpty)

        await model.takeControl(session.id)
        try await waitUntil { await host.tabCalls.count == 1 }
        #expect(model.openCodeTabsControlGrants[session.id]?.0 == attachment)
        #expect(model.openCodeTabsControlGrants[session.id]?.1 == true)
        #expect(model.takeControlTarget == nil)
        #expect(await host.tabCalls.count == 1)
        #expect(await host.tabCalls.first?.operation == .select(HarnessSessionID("ses_other")))
        await conversation.detach()
    }

    @Test func staleTakeControlCompletionCannotGrantReplacementAttachment() async throws {
        let host = ConversationTestHost()
        await host.setRuntime(.init(buildIdentity: nil, openCodeLaunchRevision: 5,
            openCodeTabAttentionRevision: 1, openCodeNativeTabsRevision: 1,
            openCodeSharedServiceRevision: 1, openCodeConversationRevision: 1,
            hostLifecycleRevision: 1, recordTransferRevision: 1, surfaceLifecycleRevision: 1))
        let session = conversationSession()
        await host.setSessions([session])
        let model = AppModel(host: host, isDemo: true)
        model.apply([session]); model.route = .session(session.id)
        await model.refreshRuntimeInfo()
        let conversation = model.conversationModel(for: session.id)
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil { conversation.state != nil }
        let first = try #require(model.openCodeTabsAttachments[session.id])

        await host.setHoldTakeControl()
        let action = Task { await model.takeControl(session.id) }
        await host.waitForTakeControlStart()
        await conversation.detach()
        await conversation.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: session.id)
        try await waitUntil {
            model.openCodeTabsAttachments[session.id] != nil
                && model.openCodeTabsAttachments[session.id] != first
        }
        let replacement = try #require(model.openCodeTabsAttachments[session.id])
        model.setOpenCodeTabsControl(session.id, attachmentID: replacement, controlling: false)
        await host.releaseTakeControl()
        await action.value
        #expect(model.openCodeTabsControlGrants[session.id]?.0 != first)
        #expect(model.openCodeTabsControlGrants[session.id]?.1 != true)

        await model.takeControl(session.id)
        try await waitUntil {
            model.openCodeTabsControlGrants[session.id]?.0 == replacement
                && model.openCodeTabsControlGrants[session.id]?.1 == true
        }
        #expect(await host.takeControlCalls == 2)
        await conversation.detach()
    }

    @Test func sequenceGapRecoveryCannotReattachAfterViewDisappears() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state()), to: terminal)
        try await waitUntil { model.state != nil }

        await host.setHoldNextDetach()
        await host.yield(.snapshot(sequence: 3, state(session: HarnessSessionID("ses_late"))), to: terminal)
        await host.waitForDetachStart()
        await model.detach()
        await host.releaseDetach()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(await host.attachCount == 1)
        #expect(model.attachmentID == nil)

        await model.attach()
        #expect(await host.attachCount == 2)
        #expect(model.attachmentID != nil)
        await model.detach()
    }

    @Test func refreshButtonUsesCurrentSessionTokenAndAttachmentSequence() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [textEntry("a:0", message: "a", "one")],
            messages: [assistantMessage("a")], selectionGeneration: 7
        )), to: terminal)
        try await waitUntil { model.state?.selectionGeneration == 7 }
        #expect(model.canRefresh)

        await model.refresh()
        let calls = await host.conversationActions
        let first = try #require(calls.first)
        #expect(first.action == .refresh(
            sessionID: HarnessSessionID("ses_root"), selectionGeneration: 7
        ))
        #expect(first.sequence == 1)
        #expect(first.attachment == model.attachmentID)

        await host.setHoldRefresh()
        let held = Task { await model.refresh() }
        await host.waitForRefreshStart()
        await model.refresh()
        #expect(await host.conversationActions.count == 2)
        await host.releaseRefresh()
        await held.value
        let afterHeld = await host.conversationActions
        #expect(afterHeld.last?.sequence == 2)

        await host.yield(.snapshot(
            sequence: 2, state(entries: [], selectionGeneration: 8)
        ), to: terminal)
        try await waitUntil { model.state?.selectionGeneration == 8 }
        await model.refresh()
        let afterGeneration = await host.conversationActions
        #expect(afterGeneration.last?.action == .refresh(
            sessionID: HarnessSessionID("ses_root"), selectionGeneration: 8
        ))

        await host.yield(.snapshot(sequence: 3, state(session: nil)), to: terminal)
        try await waitUntil { model.state?.sessionID == nil }
        #expect(!model.canRefresh)
        let before = await host.conversationActions.count
        await model.refresh()
        #expect(await host.conversationActions.count == before)
        await model.detach()
    }

    @Test func refreshAfterFinalFollowupMutationRecoversWithoutNewEvent() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [textEntry("a:0", message: "a", "stale")],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.first?.kind == .text("stale") }

        let fresh = textEntry("a:0", message: "a", "authoritative")
        await host.setRefreshResponse(.entries(
            sequence: 2, upserts: [fresh], removed: [], messages: [assistantMessage("a")],
            replyFooters: []
        ))
        await model.refresh()
        try await waitUntil { model.state?.entries.first?.kind == .text("authoritative") }
        #expect(model.actionError == nil)
        await model.detach()
    }

    @Test func viewportDepartureCancelsAndRejectsLateDetailResult() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [
                OpenCodeConversationEntry(
                    id: "a:0", messageID: "a",
                    kind: .tool(OpenCodeToolSummary(
                        toolID: "t1", name: "shell", display: .shell,
                        summary: "make", state: .completed
                    ))
                ),
                OpenCodeConversationEntry(
                    id: "a:1", messageID: "a",
                    kind: .tool(OpenCodeToolSummary(
                        toolID: "t2", name: "shell", display: .shell,
                        summary: "make test", state: .completed
                    ))
                )
            ],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 2 }

        let request = ConversationToolDetailRequest(
            rowID: "a:0", messageID: "a", toolID: "t1"
        )
        await host.setHoldToolDetail()
        await host.setToolDetail(.init(input: "late"), for: "t1")
        model.updateToolDetailViewport([request])
        await host.waitForToolDetailStart("t1")
        model.updateToolDetailViewport([])
        await host.releaseToolDetail("t1")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.toolDetail(for: request) == nil)
        #expect(model.toolDetailCacheBytes == 0)

        // A selection change also fences a late result from the old session.
        await host.setHoldToolDetail()
        model.updateToolDetailViewport([request])
        await host.waitForToolDetailStart("t1")
        await host.yield(.snapshot(sequence: 2, state(
            session: HarnessSessionID("ses_other"), entries: [], messages: []
        )), to: terminal)
        try await waitUntil { model.state?.sessionID == HarnessSessionID("ses_other") }
        await host.releaseToolDetail("t1")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.toolDetail(for: request) == nil)

        // The aggregate cache, not each row, stays within 16 MiB.
        await host.yield(.snapshot(sequence: 3, state(
            entries: [
                OpenCodeConversationEntry(
                    id: "a:0", messageID: "a",
                    kind: .tool(OpenCodeToolSummary(
                        toolID: "t1", name: "shell", display: .shell,
                        summary: "make", state: .completed
                    ))
                ),
                OpenCodeConversationEntry(
                    id: "a:1", messageID: "a",
                    kind: .tool(OpenCodeToolSummary(
                        toolID: "t2", name: "shell", display: .shell,
                        summary: "make test", state: .completed
                    ))
                )
            ],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 2 }
        let first = ConversationToolDetailRequest(rowID: "a:0", messageID: "a", toolID: "t1")
        let second = ConversationToolDetailRequest(rowID: "a:1", messageID: "a", toolID: "t2")
        await host.setHoldToolDetail(false)
        await host.setToolDetail(.init(input: String(repeating: "a", count: 9 << 20)), for: "t1")
        await host.setToolDetail(.init(input: String(repeating: "b", count: 9 << 20)), for: "t2")
        model.updateToolDetailViewport([first, second])
        try await waitUntil { model.toolDetail(for: second) != nil }
        #expect(model.toolDetailCacheBytes <= 16 << 20)
        #expect(model.toolDetail(for: first) == nil)
        await model.detach()
    }

    @Test func reexpansionRefetchesStreamingToolDetail() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [
                OpenCodeConversationEntry(
                    id: "a:0", messageID: "a",
                    kind: .tool(OpenCodeToolSummary(
                        toolID: "t1", name: "shell", display: .shell,
                        summary: "make", state: .running
                    ))
                )
            ],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 1 }
        let request = ConversationToolDetailRequest(
            rowID: "a:0", messageID: "a", toolID: "t1"
        )
        await host.setToolDetail(.init(input: "partial"), for: "t1")
        model.updateToolDetailViewport([request])
        try await waitUntil { model.toolDetail(for: request)?.input == "partial" }
        model.updateToolDetailViewport([])
        #expect(model.toolDetail(for: request) == nil)

        await host.setToolDetail(.init(input: "complete"), for: "t1")
        model.updateToolDetailViewport([request])
        try await waitUntil { model.toolDetail(for: request)?.input == "complete" }
        #expect(await host.toolDetailCalls.count == 2)
        await model.detach()
    }

    // MARK: - Final review regressions

    private func toolEntry(
        _ id: String,
        message: String = "a",
        toolID: String,
        display: OpenCodeToolDisplay = .shell,
        summary: String = "make",
        state: OpenCodeToolSummary.State = .completed
    ) -> OpenCodeConversationEntry {
        OpenCodeConversationEntry(
            id: id, messageID: message,
            kind: .tool(OpenCodeToolSummary(
                toolID: toolID, name: display.rawValue, display: display,
                summary: summary, state: state
            ))
        )
    }

    @Test func budgetEvictionDefersAutomaticRefetchUntilViewportChanges() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [
                toolEntry("a:0", toolID: "t1"),
                toolEntry("a:1", toolID: "t2")
            ],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 2 }
        let first = ConversationToolDetailRequest(rowID: "a:0", messageID: "a", toolID: "t1")
        let second = ConversationToolDetailRequest(rowID: "a:1", messageID: "a", toolID: "t2")

        await host.setHoldToolDetail()
        let nineMiB = String(repeating: "a", count: 9 << 20)
        await host.setToolDetail(.init(input: nineMiB), for: "t1")
        await host.setToolDetail(.init(input: nineMiB), for: "t2")
        model.updateToolDetailViewport([first, second])

        await host.waitForToolDetailStart("t1")
        await host.releaseToolDetail("t1")
        try await waitUntil { model.toolDetail(for: first) != nil }
        await host.waitForToolDetailStart("t2")
        await host.releaseToolDetail("t2")
        try await waitUntil { model.toolDetail(for: second) != nil }

        // A budget eviction must leave the row deferred, not start an automatic loop.
        for _ in 0..<40 where !(await host.hasToolDetailGate("t1")) {
            await Task.yield()
        }
        let looped = await host.hasToolDetailGate("t1")
        if looped { await host.releaseToolDetail("t1") }
        let afterSecond = await host.toolDetailCalls.map(\.toolID)
        if afterSecond.count > 2 {
            await host.setHoldToolDetail(false)
            await model.detach()
        }
        try #require(!looped)
        #expect(afterSecond == ["t1", "t2"])
        #expect(model.toolDetail(for: first) == nil)
        #expect(model.toolDetail(for: second) != nil)

        // Re-publishing the same viewport is not a change and stays deferred.
        model.updateToolDetailViewport([first, second])
        try await waitUntil { model.toolDetail(for: second) != nil }
        #expect(await host.toolDetailCalls.map(\.toolID) == ["t1", "t2"])

        // Neither snapshot ticks nor duplicate upserts may re-arm budget evictions.
        await host.yield(.snapshot(sequence: 2, state(
            entries: [toolEntry("a:0", toolID: "t1"), toolEntry("a:1", toolID: "t2")],
            messages: [assistantMessage("a")], selectionGeneration: 2
        )), to: terminal)
        await host.yield(.entries(
            sequence: 3, upserts: [toolEntry("a:0", toolID: "t1")], removed: [],
            messages: [assistantMessage("duplicate")], replyFooters: []
        ), to: terminal)
        try await waitUntil { model.state?.messages.first?.id == "duplicate" }
        model.updateToolDetailViewport([first, second])
        await Task.yield()
        #expect(await host.toolDetailCalls.map(\.toolID) == ["t1", "t2"])
        #expect(model.toolDetail(for: first) == nil)
        #expect(model.toolDetail(for: second) != nil)

        // A real viewport change re-arms exactly the newly visible read.
        await host.setHoldToolDetail(false)
        model.updateToolDetailViewport([first])
        try await waitUntil { model.toolDetail(for: first) != nil }
        #expect(await host.toolDetailCalls.filter { $0.toolID == "t1" }.count == 2)
        await model.detach()
    }

    @Test func lateToolDetailSuccessCannotClearRestartedAttempt() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [toolEntry("a:0", toolID: "t1")],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 1 }
        let request = ConversationToolDetailRequest(rowID: "a:0", messageID: "a", toolID: "t1")

        await host.setHoldToolDetail()
        await host.setToolDetail(.init(input: "late"), for: "t1")
        model.updateToolDetailViewport([request])
        await host.waitForToolDetailStart("t1")
        model.updateToolDetailViewport([])
        model.updateToolDetailViewport([request])
        for _ in 0..<40 where (await host.toolDetailCalls.count) < 2 {
            await Task.yield()
        }
        try #require(await host.toolDetailCalls.count == 2)

        // The cancelled first attempt ignores its cancellation (fake Host), then the
        // restarted second attempt must not be cleared by that late success.
        await host.releaseToolDetail("t1")
        for _ in 0..<40 { await Task.yield() }
        let afterLateSuccess = await host.toolDetailCalls.count
        if afterLateSuccess > 2 { await host.releaseToolDetail("t1") }
        try #require(afterLateSuccess == 2)

        await host.setToolDetail(.init(input: "fresh"), for: "t1")
        await host.releaseToolDetail("t1")
        for _ in 0..<80 where model.toolDetail(for: request)?.input != "fresh" {
            await Task.yield()
        }
        #expect(model.toolDetail(for: request)?.input == "fresh")
        #expect(await host.toolDetailCalls.count == 2)
        await model.detach()
    }

    @Test func lateToolDetailFailureCannotClobberRestartedAttempt() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [toolEntry("a:0", toolID: "t1")],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 1 }
        let request = ConversationToolDetailRequest(rowID: "a:0", messageID: "a", toolID: "t1")

        await host.setHoldToolDetail()
        await host.clearToolDetail(for: "t1")
        model.updateToolDetailViewport([request])
        await host.waitForToolDetailStart("t1")
        model.updateToolDetailViewport([])
        model.updateToolDetailViewport([request])
        for _ in 0..<40 where (await host.toolDetailCalls.count) < 2 {
            await Task.yield()
        }
        try #require(await host.toolDetailCalls.count == 2)

        await host.releaseToolDetail("t1")
        for _ in 0..<40 { await Task.yield() }
        await host.setToolDetail(.init(input: "fresh"), for: "t1")
        await host.releaseToolDetail("t1")
        for _ in 0..<80 where model.toolDetail(for: request)?.input != "fresh" {
            await Task.yield()
        }
        #expect(model.toolDetail(for: request)?.input == "fresh")
        #expect(await host.toolDetailCalls.count == 2)
        await model.detach()
    }

    @Test func completedToolUpsertInvalidatesRunningDetail() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [toolEntry("a:0", toolID: "t1", state: .running)],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 1 }
        let request = ConversationToolDetailRequest(rowID: "a:0", messageID: "a", toolID: "t1")

        await host.setToolDetail(.init(input: "running"), for: "t1")
        model.updateToolDetailViewport([request])
        try await waitUntil { model.toolDetail(for: request)?.input == "running" }

        await host.setToolDetail(.init(input: "completed"), for: "t1")
        await host.yield(.entries(
            sequence: 2,
            upserts: [toolEntry("a:0", toolID: "t1", state: .completed)],
            removed: [], messages: [assistantMessage("a")], replyFooters: []
        ), to: terminal)
        try await waitUntil { model.toolDetail(for: request)?.input == "completed" }
        #expect(await host.toolDetailCalls.count == 2)
        await model.detach()
    }

    @Test(arguments: [false, true])
    func completedToolSnapshotRefreshesOnlyChangedDetail(expanded: Bool) async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        let running = toolEntry("a:0", toolID: "t1", state: .running)
        let completed = toolEntry("a:0", toolID: "t1", state: .completed)
        let unrelated = toolEntry("a:1", toolID: "t2")
        let request = ConversationToolDetailRequest(rowID: "a:0", messageID: "a", toolID: "t1")
        let other = ConversationToolDetailRequest(rowID: "a:1", messageID: "a", toolID: "t2")
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [running, unrelated], messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 2 }
        if expanded { model.toggleTool("a:0") }

        await host.setHoldToolDetail()
        await host.setToolDetail(.init(input: ""), for: "t1")
        await host.setToolDetail(.init(input: "unrelated"), for: "t2")
        model.updateToolDetailViewport([request, other])
        await host.waitForToolDetailStart("t1")
        await host.releaseToolDetail("t1")
        await host.waitForToolDetailStart("t2")
        await host.releaseToolDetail("t2")
        try await waitUntil { model.toolDetail(for: other) != nil }
        #expect(model.toolDetail(for: request)?.content == [])

        await host.setToolDetail(.init(input: "", content: [.text("fresh shell output")]), for: "t1")
        // Production flushTick sends the same session/row/message/tool tuple in a snapshot.
        await host.yield(.snapshot(sequence: 2, state(
            entries: [completed, unrelated], messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { await host.hasToolDetailGate("t1") }
        let refreshStarted = await host.hasToolDetailGate("t1")
        #expect(refreshStarted)
        if !refreshStarted {
            #expect(model.toolDetail(for: request)?.content == [.text("fresh shell output")])
            await model.detach()
            return
        }
        #expect(model.toolDetail(for: request) == nil)
        #expect(model.toolDetail(for: other)?.input == "unrelated")

        // Metadata-only snapshots and identical entries must not cancel/restart the read.
        await host.yield(.snapshot(sequence: 3, state(
            entries: [completed, unrelated], messages: [assistantMessage("a")],
            selectionGeneration: 3
        )), to: terminal)
        await host.yield(.entries(
            sequence: 4, upserts: [completed], removed: [],
            messages: [assistantMessage("duplicate")], replyFooters: []
        ), to: terminal)
        try await waitUntil { model.state?.messages.first?.id == "duplicate" }
        await host.releaseToolDetail("t1")
        try await waitUntil { model.toolDetail(for: request)?.content == [.text("fresh shell output")] }
        #expect(await host.toolDetailCalls.map(\.toolID) == ["t1", "t2", "t1"])

        // The same duplicates after caching must also remain coalesced without interaction.
        await host.yield(.snapshot(sequence: 5, state(
            entries: [completed, unrelated], messages: [assistantMessage("a")],
            selectionGeneration: 5
        )), to: terminal)
        await host.yield(.entries(
            sequence: 6, upserts: [completed], removed: [],
            messages: [assistantMessage("cached duplicate")], replyFooters: []
        ), to: terminal)
        try await waitUntil { model.state?.messages.first?.id == "cached duplicate" }
        model.updateToolDetailViewport([request, other])
        await Task.yield()
        #expect(model.toolDetail(for: request)?.content == [.text("fresh shell output")])
        #expect(model.toolDetail(for: other)?.input == "unrelated")
        #expect(await host.toolDetailCalls.map(\.toolID) == ["t1", "t2", "t1"])
        #expect(await host.attachCount == 1)
        await model.detach()
        // Release any unexpectedly restarted read so a failed assertion cannot leak a gate.
        while await host.hasToolDetailGate("t1") { await host.releaseToolDetail("t1") }
        while await host.hasToolDetailGate("t2") { await host.releaseToolDetail("t2") }
    }

    @Test func toolDisclosureReexpansionRefetchesDetail() async throws {
        let host = ConversationTestHost()
        let terminal = TerminalSessionID()
        let model = ConversationModel(host: host, terminalID: terminal)
        await model.attach()
        await host.yield(.snapshot(sequence: 1, state(
            entries: [toolEntry("a:0", toolID: "t1")],
            messages: [assistantMessage("a")]
        )), to: terminal)
        try await waitUntil { model.state?.entries.count == 1 }
        let request = ConversationToolDetailRequest(rowID: "a:0", messageID: "a", toolID: "t1")

        await host.setToolDetail(.init(input: "collapsed"), for: "t1")
        model.updateToolDetailViewport([request])
        try await waitUntil { model.toolDetail(for: request)?.input == "collapsed" }
        #expect(!model.isToolExpanded("a:0"))

        await host.setToolDetail(.init(input: "expanded"), for: "t1")
        model.toggleTool("a:0")
        try await waitUntil { model.toolDetail(for: request)?.input == "expanded" }
        #expect(await host.toolDetailCalls.count == 2)

        // Collapsing keeps the collapsed summary's detail; it must not churn.
        model.toggleTool("a:0")
        for _ in 0..<20 { await Task.yield() }
        #expect(await host.toolDetailCalls.count == 2)

        // Re-expansion is an explicit interaction: fetch the current detail again.
        await host.setToolDetail(.init(input: "reexpanded"), for: "t1")
        model.toggleTool("a:0")
        try await waitUntil { model.toolDetail(for: request)?.input == "reexpanded" }
        #expect(await host.toolDetailCalls.count == 3)
        await model.detach()
    }
}
actor ConversationTestHost: TerminalHost {
    private var runtime: HostRuntimeInfo?
    private var terminalRuntimes: [TerminalSessionID: HostRuntimeInfo] = [:]
    private var holdRuntimeInfo = false
    private var runtimeInfoGate: CheckedContinuation<Void, Never>?
    private var runtimeInfoStarted: CheckedContinuation<Void, Never>?
    private var records: [TerminalSession] = []
    private var continuationByTerminal: [TerminalSessionID: [AsyncStream<OpenCodeConversationUpdate>.Continuation]] = [:]
    private(set) var attachCount = 0
    private(set) var detachCount = 0
    private(set) var detached: [UUID] = []
    private(set) var createCalls: [TerminalLaunchSpec] = []
    private(set) var conversationCreateCalls: [OpenCodeConversationRequest] = []
    private(set) var terminateCalls: [TerminalSessionID] = []
    private(set) var tabCalls: [(attachment: UUID, operation: OpenCodeTabOperation)] = []
    private(set) var tabCancellations = 0
    private(set) var switchCalls: [(id: TerminalSessionID, target: OpenCodeSurface, draft: String?)] = []
    private(set) var takeControlCalls = 0
    private var conversationCreateError: TerminalHostError?
    private var holdConversationCreate = false
    private var conversationCreateGate: CheckedContinuation<Void, Never>?
    private var conversationCreateStarted: CheckedContinuation<Void, Never>?
    private var holdTabOperations = false
    private var tabWaiters: [CheckedContinuation<Void, any Error>] = []
    private var switchResult: Result<TerminalSession, TerminalHostError>?
    private var holdSwitch = false
    private var switchGate: CheckedContinuation<Void, Never>?
    private var switchStarted: CheckedContinuation<Void, Never>?
    private var holdTakeControl = false
    private var takeControlGate: CheckedContinuation<Void, Never>?
    private var takeControlStarted: CheckedContinuation<Void, Never>?
    private var holdNextDetach = false
    private var detachGate: CheckedContinuation<Void, Never>?
    private var detachStarted: CheckedContinuation<Void, Never>?
    private(set) var conversationActions: [(attachment: UUID, sequence: UInt64, action: OpenCodeConversationAction)] = []
    private(set) var fileSearchCalls: [(terminal: TerminalSessionID, query: String)] = []
    private var fileSearchResults: [String] = []
    private var holdFileSearch = false
    private var fileSearchGate: CheckedContinuation<Void, Never>?
    private var fileSearchStarted: CheckedContinuation<Void, Never>?
    private var refreshResponse: OpenCodeConversationUpdate?
    private var holdRefresh = false
    private var refreshGate: CheckedContinuation<Void, Never>?
    private var refreshStarted: CheckedContinuation<Void, Never>?
    private(set) var toolDetailCalls: [(session: HarnessSessionID, messageID: String, toolID: String)] = []
    private var toolDetailByID: [String: OpenCodeToolDetail] = [:]
    private var holdToolDetail = false
    private var toolDetailGates: [(toolID: String, continuation: CheckedContinuation<Void, Never>)] = []
    private var toolDetailStartWaiters: [(toolID: String, continuation: CheckedContinuation<Void, Never>)] = []

    func setRefreshResponse(_ value: OpenCodeConversationUpdate?) { refreshResponse = value }
    func setHoldRefresh() { holdRefresh = true }
    func setFileSearchResults(_ values: [String]) { fileSearchResults = values }
    func setHoldFileSearch() { holdFileSearch = true }
    func setHoldToolDetail(_ value: Bool = true) { holdToolDetail = value }
    func setToolDetail(_ value: OpenCodeToolDetail, for toolID: String) {
        toolDetailByID[toolID] = value
    }

    func clearToolDetail(for toolID: String) {
        toolDetailByID[toolID] = nil
    }

    func hasToolDetailGate(_ toolID: String) -> Bool {
        toolDetailGates.contains { $0.toolID == toolID }
    }

    func waitForRefreshStart() async {
        if refreshGate != nil { return }
        await withCheckedContinuation { refreshStarted = $0 }
    }

    func releaseRefresh() {
        refreshGate?.resume()
        refreshGate = nil
    }

    func waitForFileSearchStart() async {
        if fileSearchGate != nil { return }
        await withCheckedContinuation { fileSearchStarted = $0 }
    }

    func releaseFileSearch() {
        fileSearchGate?.resume()
        fileSearchGate = nil
    }

    func waitForToolDetailStart(_ toolID: String) async {
        if toolDetailGates.contains(where: { $0.toolID == toolID }) { return }
        await withCheckedContinuation { toolDetailStartWaiters.append((toolID, $0)) }
    }

    func releaseToolDetail(_ toolID: String) {
        guard let index = toolDetailGates.firstIndex(where: { $0.toolID == toolID }) else { return }
        toolDetailGates.remove(at: index).continuation.resume()
    }

    func setRuntime(_ value: HostRuntimeInfo?) { runtime = value }
    func setSessions(_ value: [TerminalSession]) {
        records = value
        terminalRuntimes = Dictionary(uniqueKeysWithValues: value.compactMap { row in
            runtime.map { (row.id, $0) }
        })
    }
    func setRuntime(_ value: HostRuntimeInfo?, for id: TerminalSessionID) { terminalRuntimes[id] = value }
    func holdNextRuntimeInfo() { holdRuntimeInfo = true }
    func waitForRuntimeInfoStart() async {
        if runtimeInfoGate != nil { return }
        await withCheckedContinuation { runtimeInfoStarted = $0 }
    }
    func releaseRuntimeInfo() {
        runtimeInfoGate?.resume(); runtimeInfoGate = nil
    }
    func runtimeInfo(for id: TerminalSessionID) async -> HostRuntimeInfo? {
        let captured = terminalRuntimes[id]
        if holdRuntimeInfo {
            holdRuntimeInfo = false
            await withCheckedContinuation {
                runtimeInfoGate = $0; runtimeInfoStarted?.resume(); runtimeInfoStarted = nil
            }
        }
        return captured
    }
    func setConversationCreateError(_ value: TerminalHostError?) { conversationCreateError = value }
    func setHoldConversationCreate() { holdConversationCreate = true }
    func setHoldTabOperations() { holdTabOperations = true }
    func setHoldSwitch() { holdSwitch = true }
    func setHoldTakeControl() { holdTakeControl = true }
    func setHoldNextDetach() { holdNextDetach = true }
    func setSwitchError(_ error: TerminalHostError) { switchResult = .failure(error) }
    func setSwitchResult(_ session: TerminalSession) { switchResult = .success(session) }

    func runtimeInfo() -> HostRuntimeInfo? { runtime }
    func sessions() -> [TerminalSession] { records }

    func create(_ spec: TerminalLaunchSpec) async throws -> TerminalSession {
        createCalls.append(spec)
        let session = TerminalSession(
            title: "Synthetic", workingDirectory: spec.workingDirectory,
            harness: spec.startup?.harness ?? .shell, process: .running,
            openCodeConfiguration: spec.openCodeConfiguration
        )
        records.append(session)
        return session
    }

    func createConversation(_ request: OpenCodeConversationRequest) async throws -> TerminalSession {
        conversationCreateCalls.append(request)
        if holdConversationCreate {
            await withCheckedContinuation { continuation in
                conversationCreateGate = continuation
                conversationCreateStarted?.resume()
                conversationCreateStarted = nil
            }
        }
        if let conversationCreateError { throw conversationCreateError }
        let session = TerminalSession(
            title: "OpenCode", workingDirectory: request.workingDirectory,
            harness: .opencode, process: .running,
            openCodeConfiguration: request.configuration, surface: .conversation
        )
        records.append(session)
        return session
    }

    func attachConversation(_ id: TerminalSessionID) async throws -> OpenCodeConversationAttachment {
        attachCount += 1
        let pair = AsyncStream<OpenCodeConversationUpdate>.makeStream()
        continuationByTerminal[id, default: []].append(pair.continuation)
        return OpenCodeConversationAttachment(
            terminalID: id, controlling: true, updates: pair.stream
        )
    }

    func yield(_ update: OpenCodeConversationUpdate, to id: TerminalSessionID) {
        continuationByTerminal[id]?.last?.yield(update)
    }

    func latestContinuation(for id: TerminalSessionID) -> AsyncStream<OpenCodeConversationUpdate>.Continuation? {
        continuationByTerminal[id]?.last
    }

    func waitForConversationCreateStart() async {
        if conversationCreateGate != nil { return }
        await withCheckedContinuation { conversationCreateStarted = $0 }
    }

    func releaseConversationCreate() {
        conversationCreateGate?.resume()
        conversationCreateGate = nil
    }

    func performConversationAction(
        _ id: TerminalSessionID, attachmentID: UUID, requestSequence: UInt64,
        action: OpenCodeConversationAction
    ) async throws {
        conversationActions.append((attachmentID, requestSequence, action))
        if case .refresh = action {
            if let refreshResponse {
                yield(refreshResponse, to: id)
            }
            if holdRefresh {
                holdRefresh = false
                await withCheckedContinuation { continuation in
                    refreshGate = continuation
                    refreshStarted?.resume()
                    refreshStarted = nil
                }
            }
        }
    }

    func conversationFiles(_ id: TerminalSessionID, query: String) async throws -> [String] {
        fileSearchCalls.append((id, query))
        if holdFileSearch {
            holdFileSearch = false
            await withCheckedContinuation { continuation in
                fileSearchGate = continuation
                fileSearchStarted?.resume()
                fileSearchStarted = nil
            }
        }
        return fileSearchResults
    }

    func conversationToolDetail(
        _ id: TerminalSessionID, session: HarnessSessionID,
        messageID: String, toolID: String
    ) async throws -> OpenCodeToolDetail {
        toolDetailCalls.append((session, messageID, toolID))
        if holdToolDetail {
            await withCheckedContinuation { continuation in
                toolDetailGates.append((toolID, continuation))
                for waiter in toolDetailStartWaiters where waiter.toolID == toolID {
                    waiter.continuation.resume()
                }
                toolDetailStartWaiters.removeAll { $0.toolID == toolID }
            }
        }
        guard let result = toolDetailByID[toolID] else {
            throw TerminalHostError.notRunning
        }
        return result
    }

    func performOpenCodeTabOperation(
        _ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
        layoutGeneration: UInt64, operation: OpenCodeTabOperation
    ) async throws {
        tabCalls.append((attachmentID, operation))
        if holdTabOperations {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { tabWaiters.append($0) }
            } onCancel: {
                Task { await self.noteTabCancellation() }
            }
        }
    }

    private func noteTabCancellation() { tabCancellations += 1 }

    func releaseOldestTabOperation() {
        guard !tabWaiters.isEmpty else { return }
        tabWaiters.removeFirst().resume()
    }

    func waitForSwitchStart() async {
        if switchGate != nil { return }
        await withCheckedContinuation { switchStarted = $0 }
    }

    func releaseSwitch() {
        holdSwitch = false
        switchGate?.resume()
        switchGate = nil
    }

    func waitForTakeControlStart() async {
        if takeControlGate != nil { return }
        await withCheckedContinuation { takeControlStarted = $0 }
    }

    func releaseTakeControl() {
        holdTakeControl = false
        takeControlGate?.resume()
        takeControlGate = nil
    }

    func waitForDetachStart() async {
        if detachGate != nil { return }
        await withCheckedContinuation { detachStarted = $0 }
    }

    func releaseDetach() {
        holdNextDetach = false
        detachGate?.resume()
        detachGate = nil
    }

    func switchSurface(
        _ id: TerminalSessionID, to target: OpenCodeSurface,
        operationID: UUID, draft: String?
    ) async throws -> TerminalSession {
        switchCalls.append((id, target, draft))
        if holdSwitch {
            holdSwitch = false
            await withCheckedContinuation { continuation in
                switchGate = continuation
                switchStarted?.resume()
                switchStarted = nil
            }
        }
        guard let switchResult else { throw TerminalHostError.notRunning }
        let replacement = try switchResult.get()
        records = records.filter { $0.id != id }
        records.append(replacement)
        return replacement
    }

    func detach(_ attachmentID: UUID) async {
        detachCount += 1
        detached.append(attachmentID)
        if holdNextDetach {
            holdNextDetach = false
            await withCheckedContinuation { continuation in
                detachGate = continuation
                detachStarted?.resume()
                detachStarted = nil
            }
        }
    }

    func terminate(_ id: TerminalSessionID) async throws {
        terminateCalls.append(id)
        if let index = records.firstIndex(where: { $0.id == id }) {
            records[index].process = .exited(code: nil)
        }
    }

    func takeControl(_ id: TerminalSessionID) async throws {
        takeControlCalls += 1
        if holdTakeControl {
            holdTakeControl = false
            await withCheckedContinuation { continuation in
                takeControlGate = continuation
                takeControlStarted?.resume()
                takeControlStarted = nil
            }
        }
    }
    func attach(_ id: TerminalSessionID) async throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func setFocus(_ attachmentID: UUID, focused: Bool) async {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) async throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) async throws {}
    func forget(_ id: TerminalSessionID) async throws {}
    func preview(_ id: TerminalSessionID, lines: Int) async throws -> [String] { [] }
    func sessionUpdates() async -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) async {}
    func setOpenCodeTabsPresentation(
        _ terminalID: TerminalSessionID, attachmentID: UUID, bridgeID: UUID,
        layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool
    ) async throws {}
}
#endif
