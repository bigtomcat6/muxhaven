#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import SwiftUI
import Testing
@testable import MuxHavenMac

actor OpenCodeRecordingHost: TerminalHost {
    struct Ready: Equatable, Sendable { let terminal: TerminalSessionID; let attachment: UUID; let bridge: UUID; let generation: UInt64; let sequence: UInt64; let ready: Bool }
    struct Operation: Equatable, Sendable { let terminal: TerminalSessionID; let attachment: UUID; let operation: OpenCodeTabOperation }
    var readiness: [Ready] = [], operations: [Operation] = [], takeControls = 0
    var creates = 0, terminations = 0, cancellations = 0
    private var holdOperations = false
    private var waiters: [(UUID, CheckedContinuation<Void, any Error>)] = []
    func hold() { holdOperations = true }
    func releaseOldest() { if !waiters.isEmpty { waiters.removeFirst().1.resume() } }
    private func noteCancellation() { cancellations += 1 }
    func setOpenCodeTabsPresentation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) async throws {
        readiness.append(.init(terminal: id, attachment: attachmentID, bridge: bridgeID, generation: layoutGeneration, sequence: reportSequence, ready: ready))
    }
    func performOpenCodeTabOperation(_ id: TerminalSessionID, attachmentID: UUID, bridgeID: UUID, layoutGeneration: UInt64, operation: OpenCodeTabOperation) async throws {
        operations.append(.init(terminal: id, attachment: attachmentID, operation: operation))
        if holdOperations {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiters.append((UUID(), $0)) }
            } onCancel: { Task { await self.noteCancellation() } }
        }
    }
    func takeControl(_ id: TerminalSessionID) { takeControls += 1 }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { creates += 1; throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) { terminations += 1 }
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
}

@MainActor struct OpenCodeTabsPresentationTests {
    init() { _ = NSApplication.shared }
    @Test func passiveToolbarProbeDoesNotCapturePointerInput() {
        let probe = OpenCodeTabMount.Probe(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
        #expect(probe.hitTest(NSPoint(x: 20, y: 15)) == nil)
    }
    @Test func emptyTabStripKeepsTheFullWidthForReadinessObservation() async throws {
        let model = AppModel(host: OpenCodeRecordingHost(), isDemo: true); model.openCodeTabTakeoverAvailable = true
        var session = Self.session()
        session.openCodeNativeTabs?.snapshot.tabs = []
        session.openCodeNativeTabs?.snapshot.route = .home
        let state = try #require(session.openCodeNativeTabs)
        model.apply([session]); model.route = .session(session.id)
        let view = NSHostingView(rootView: OpenCodeNativeTabStrip(model: model, terminalID: session.id, state: state)
            .frame(width: 400, height: 30))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 30),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
        view.layoutSubtreeIfNeeded()
        func findProbe(_ node: NSView) -> OpenCodeTabMount.Probe? {
            if let probe = node as? OpenCodeTabMount.Probe { return probe }
            return node.subviews.lazy.compactMap(findProbe).first
        }
        let probe = try #require(findProbe(view))
        #expect(abs(probe.bounds.width - 400) < 1)
    }
    static func session(sequence: UInt64 = 1) -> TerminalSession {
        var session = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode, process: .running)
        session.openCodeNativeTabs = .init(bridgeID: UUID(), reportSequence: sequence,
            snapshot: .init(layoutGeneration: 1, enabled: true, route: .session(.init("ses-a")),
                tabs: ["ses-a", "ses-b", "ses-c"].map { .init(sessionID: .init($0), title: $0, active: $0 == "ses-a", busy: $0 == "ses-a", attention: false) },
                canCreate: true, canReopen: true, complete: true), controlsAvailable: true, presentation: .preparing)
        return session
    }
    static func settle(_ condition: () async -> Bool) async throws {
        // A healthy run settles immediately; only the parallel full-suite
        // start-up burst has delayed this condition past two seconds. Match the
        // Host package's progress deadline instead of tuning to expected
        // latency. The condition and yield path are unchanged.
        let until = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < until { await Task.yield() }
        try #require(await condition())
    }
    @Test func onlyActualAttachmentAndExactRenderedSnapshotCanAcknowledge() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false), session = Self.session(); model.openCodeTabTakeoverAvailable = true
        let state = session.openCodeNativeTabs!; model.apply([session]); model.route = .session(session.id)
        model.reportOpenCodeTabsRendered(session.id, bridgeID: state.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: true)
        await Task.yield(); #expect(await host.readiness.isEmpty)
        model.reportOpenCodeTabsRendered(session.id, bridgeID: state.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: false)
        let attachment = UUID(); model.reportOpenCodeTabsAttachment(session.id, attachmentID: attachment)
        model.reportOpenCodeTabsRendered(session.id, bridgeID: state.bridgeID, layoutGeneration: 0, reportSequence: 1, ready: true)
        await Task.yield(); #expect(await host.readiness.isEmpty)
        model.reportOpenCodeTabsRendered(session.id, bridgeID: state.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: true)
        try await Self.settle { await host.readiness.count == 1 }
        #expect(await host.readiness.first == .init(terminal: session.id, attachment: attachment, bridge: state.bridgeID, generation: 1, sequence: 1, ready: true))
        #expect(await host.operations.isEmpty); #expect(await host.takeControls == 0)
    }
    @Test func mountedCandidateAcknowledgesWhenTheFirstSynchronizedAttachmentArrives() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false), session = Self.session(); model.openCodeTabTakeoverAvailable = true
        let state = session.openCodeNativeTabs!; model.apply([session]); model.route = .session(session.id)
        model.reportOpenCodeTabsRendered(session.id, bridgeID: state.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: true)
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: UUID())
        try await Self.settle { await host.readiness.count == 1 }
    }
    @Test func sameRootIDsInAnotherTerminalDoNotMixAndHiddenWindowWithdraws() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false), a = Self.session(), b = Self.session(); model.openCodeTabTakeoverAvailable = true
        model.apply([a, b]); model.route = .session(a.id)
        let state = a.openCodeNativeTabs!
        model.reportOpenCodeTabsAttachment(a.id, attachmentID: UUID())
        model.reportOpenCodeTabsAttachment(b.id, attachmentID: UUID())
        model.reportOpenCodeTabsRendered(b.id, bridgeID: b.openCodeNativeTabs!.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: true)
        #expect(model.openCodeTabStripState(b.id) == nil)
        model.reportOpenCodeTabsRendered(a.id, bridgeID: state.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: true)
        try await Self.settle { await host.readiness.count == 1 }
        model.windowIsVisible = false
        try await Self.settle { await host.readiness.last?.ready == false }
        #expect(await host.readiness.allSatisfy { $0.terminal == a.id })
        #expect(model.sections.flatMap { $0.sessions }.count == 2)
    }
    @Test func heartbeatRequiresNewRenderAndDepartureWithdraws() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false); var session = Self.session(); model.openCodeTabTakeoverAvailable = true
        let bridge = session.openCodeNativeTabs!.bridgeID; model.apply([session]); model.route = .session(session.id)
        model.readOnlySessions.insert(session.id)
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: UUID())
        model.reportOpenCodeTabsRendered(session.id, bridgeID: bridge, layoutGeneration: 1, reportSequence: 1, ready: true)
        try await Self.settle { await host.readiness.count == 1 }
        session.openCodeNativeTabs?.reportSequence = 2; model.apply([session]); await Task.yield()
        #expect(await host.readiness.count == 1)
        model.reportOpenCodeTabsRendered(session.id, bridgeID: bridge, layoutGeneration: 1, reportSequence: 2, ready: true)
        model.reportOpenCodeTabsRendered(session.id, bridgeID: bridge, layoutGeneration: 1, reportSequence: 2, ready: true)
        try await Self.settle { await host.readiness.count == 2 }
        model.route = .home
        try await Self.settle { await host.readiness.last?.ready == false }
        #expect(await host.operations.isEmpty); #expect(await host.takeControls == 0)
    }
    @Test func temporarilyUnavailableTakeoverNeverAsksTheHostToHideOpenCodesTabBar() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false), session = Self.session()
        let bridge = session.openCodeNativeTabs!.bridgeID
        model.apply([session]); model.route = .session(session.id)
        #expect(!model.openCodeTabTakeoverAvailable)
        #expect(model.preferences.openCodeNativeTabs)
        #expect(model.openCodeTabStripState(session.id) == nil)
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: UUID())
        model.reportOpenCodeTabsRendered(session.id, bridgeID: bridge, layoutGeneration: 1, reportSequence: 1, ready: true)
        for _ in 0..<5 { await Task.yield() }
        #expect(await host.readiness.isEmpty)
        #expect(model.sections.flatMap { $0.sessions }.count == 1)
    }
    @Test func nativeTabTakeoverDefaultsOnAndOffKeepsOpenCodesOwnTabs() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: true), session = Self.session(); model.openCodeTabTakeoverAvailable = true
        model.apply([session]); model.route = .session(session.id)
        #expect(model.preferences.openCodeNativeTabs)
        #expect(model.openCodeTabStripState(session.id) != nil)
        model.setOpenCodeNativeTabs(false)
        #expect(!model.preferences.openCodeNativeTabs)
        #expect(model.openCodeTabStripState(session.id) == nil)
        #expect(model.sections.flatMap { $0.sessions }.count == 1)
        model.setOpenCodeNativeTabs(true)
        #expect(model.openCodeTabStripState(session.id) != nil)
    }
    @Test func disablingTakeoverWithdrawsAPriorAcknowledgement() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false), session = Self.session(); model.openCodeTabTakeoverAvailable = true
        let bridge = session.openCodeNativeTabs!.bridgeID
        model.apply([session]); model.route = .session(session.id)
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: UUID())
        model.reportOpenCodeTabsRendered(session.id, bridgeID: bridge, layoutGeneration: 1, reportSequence: 1, ready: true)
        try await Self.settle { await host.readiness.count == 1 }
        model.setOpenCodeNativeTabs(false)
        try await Self.settle { await host.readiness.last?.ready == false }
        #expect(await host.readiness.count == 2)
        #expect(model.sections.flatMap { $0.sessions }.count == 1)
        // The Host still needs the revision-1 attachment for attention navigation.
        #expect(model.openCodeTabsAttachments[session.id] != nil)
    }
    @Test func reconnectAndUnsupportedOrHiddenChromeCannotReuseReadyBits() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false); var session = Self.session(); model.openCodeTabTakeoverAvailable = true
        let state = session.openCodeNativeTabs!; model.apply([session]); model.route = .session(session.id)
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: UUID())
        model.reportOpenCodeTabsRendered(session.id, bridgeID: state.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: true)
        try await Self.settle { await host.readiness.count == 1 }
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: nil)
        try await Self.settle { await host.readiness.last?.ready == false }
        model.reportOpenCodeTabsAttachment(session.id, attachmentID: UUID()); await Task.yield()
        #expect(await host.readiness.count == 2)
        session.openCodeNativeTabs?.presentation = .native; model.apply([session])
        model.reportOpenCodeTabsRendered(session.id, bridgeID: state.bridgeID, layoutGeneration: 1, reportSequence: 1, ready: true)
        #expect(model.openCodeTabStripState(session.id) == nil)
        #expect(await host.readiness.count == 2)
        #expect(model.sections.flatMap { $0.sessions }.count == 1)
    }
}

@MainActor struct OpenCodeNativeTabStripTests {
    private func tabs(_ count: Int = 12) -> [OpenCodeNativeTab] { (0..<count).map { .init(sessionID: .init("ses-\($0)"), title: "Long title \($0)", active: $0 == 10, busy: false, attention: false) } }
    @Test func narrowStripKeepsSelectedVisibleAndEveryTabExactlyOnceInNativeOrder() {
        let values = tabs(), selected = HarnessSessionID("ses-10")
        for width: CGFloat in [180, 260, 400, 800] {
            let result = OpenCodeTabStripLayout.partition(tabs: values, selectedID: selected, availableWidth: width)
            #expect(result.visible.contains(selected))
            #expect(Set(result.visible + result.overflow).count == values.count)
            #expect(result.visible.count + result.overflow.count == values.count)
            #expect(result.overflow == values.map(\.sessionID).filter { !result.visible.contains($0) })
        }
    }
    @Test func reorderHomeAndAccessibleTitleUseNativeIdentity() {
        let values = tabs().reversed().map { $0 }, ids = values.map(\.sessionID)
        let result = OpenCodeTabStripLayout.partition(tabs: values, selectedID: nil, availableWidth: 260)
        #expect(result.visible + result.overflow == ids)
        #expect(OpenCodeNativeTabStrip.title(for: .init(sessionID: .init("ses-a"), title: "", active: false, busy: false, attention: false)) == Strings.openCodeUntitled)
        #expect(OpenCodeNativeTabStrip.title(for: .init(sessionID: .init("ses-a"), title: "标题 👨‍👩‍👧‍👦\u{1B}", active: false, busy: false, attention: false)) == "标题 👨‍👩‍👧‍👦")
    }
    @Test func keyboardMoveUsesStableNeighborAnchorsAndDisablesEdges() {
        let values = Array(tabs(3))
        #expect(OpenCodeTabStripLayout.move(.init("ses-0"), toward: .left, tabs: values) == nil)
        #expect(OpenCodeTabStripLayout.move(.init("ses-0"), toward: .right, tabs: values) == .move(sessionID: .init("ses-0"), before: .init("ses-2")))
        #expect(OpenCodeTabStripLayout.move(.init("ses-1"), toward: .left, tabs: values) == .move(sessionID: .init("ses-1"), before: .init("ses-0")))
        #expect(OpenCodeTabStripLayout.move(.init("ses-1"), toward: .right, tabs: values) == .move(sessionID: .init("ses-1"), before: nil))
        #expect(OpenCodeTabStripLayout.move(.init("ses-2"), toward: .right, tabs: values) == nil)
        #expect(OpenCodeTabStripLayout.move(.init("ses-foreign"), toward: .left, tabs: values) == nil)
    }
}
#endif
