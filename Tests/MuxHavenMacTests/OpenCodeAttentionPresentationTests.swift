#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

@MainActor struct OpenCodeAttentionPresentationTests {
    init() { _ = NSApplication.shared }
    @Test func twoRootsCountAsOneTerminalAndDetailsRetainExactChildOwner() {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: true)
        var session = OpenCodeTabsPresentationTests.session()
        let bridge = session.openCodeNativeTabs!.bridgeID, first = Date(timeIntervalSince1970: 100)
        session.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true, targets: [
            .init(key: .init(bridgeID: bridge, kind: .permission, requestID: "p", sessionID: .init("ses-b")), rootSessionID: .init("ses-b"), firstObservedAt: first, admissionOrder: 1),
            .init(key: .init(bridgeID: bridge, kind: .form, requestID: "f", sessionID: .init("ses-child")), rootSessionID: .init("ses-c"), firstObservedAt: first.addingTimeInterval(1), admissionOrder: 2)])
        model.apply([session]); model.windowIsKey = true; model.route = .session(session.id)
        #expect(model.sessionsNeedingYou.map(\.id) == [session.id])
        #expect(model.needsYouSince(session) == first)
        let details = model.openCodeAttentionDetails(session)
        #expect(details.count == 2); #expect(details.last?.owner == .init("ses-child"))
        let spec = StatusIndicatorSpec.make(label: StatusLabel.label(for: session), process: session.process)
        #expect(StatusIndicatorSpec.summary([spec]).waiting == 1)
        session.openCodeAttention?.complete = false; session.openCodeAttention?.navigationAvailable = false
        model.apply([session])
        let degraded = StatusIndicatorSpec.make(label: StatusLabel.label(for: session), process: session.process)
        #expect(StatusIndicatorSpec.summary([degraded]).waiting == 1)
        #expect(degraded?.animates(windowVisible: true, reduceMotion: false) == false)
        #expect(model.openCodeAttentionDetails(session).allSatisfy { !$0.navigationAvailable })
        #expect(model.sessionsNeedingYou.count == 1)
    }
}
#endif
