import Foundation
import Testing
@testable import MuxHavenCore

struct OpenCodeRequestNotificationTests {
    private func session() -> TerminalSession {
        var value = TerminalSession(title: "Synthetic", workingDirectory: "/tmp", harness: .opencode, process: .running)
        value.activity = .init(harness: .opencode, capabilities: [.started, .inputRequested], status: .init(agent: .working, monitoring: .live))
        let bridge = UUID()
        value.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true, targets: [])
        value.openCodeNativeTabs = .init(bridgeID: bridge, reportSequence: 1, snapshot: .init(layoutGeneration: 1, enabled: true,
            route: .session(.init("ses-a")), tabs: [], canCreate: true, canReopen: true, complete: true), controlsAvailable: true, presentation: .external)
        return value
    }
    private func add(_ name: String, to value: inout TerminalSession) {
        let bridge = value.openCodeAttention!.bridgeID
        let order = UInt64(value.openCodeAttention!.targets.count + 1)
        value.openCodeAttention?.targets.append(.init(key: .init(bridgeID: bridge, kind: name == "b" ? .permission : .form,
            requestID: name, sessionID: .init("ses-\(name)")), rootSessionID: .init("ses-\(name)"), firstObservedAt: Date(timeIntervalSince1970: 100), admissionOrder: order))
    }
    @Test func exactBackgroundRequestNotifiesOnceAndVisibleOwnerSuppressesIt() throws {
        let before = session(); var current = before; add("b", to: &current)
        current.activity?.status.agent = .waitingForInput
        let transitions = AttentionTransition.between(before, current)
        #expect(transitions.count == 1)
        let transition = try #require(transitions.first)
        #expect(transition.openCodeTarget?.key.sessionID == .init("ses-b"))
        #expect(!transition.visible(in: current, terminalIsVisible: true))
        current.openCodeNativeTabs?.snapshot.route = .session(.init("ses-b"))
        #expect(transition.visible(in: current, terminalIsVisible: true))
        #expect(!transition.visible(in: current, terminalIsVisible: false))
        #expect(AttentionTransition.between(current, current).isEmpty)
        var reordered = current; reordered.openCodeAttention?.scopeGeneration = 2
        #expect(AttentionTransition.between(current, reordered).isEmpty)
        add("c", to: &reordered)
        let next = AttentionTransition.between(current, reordered)
        #expect(next.count == 1); #expect(next.first?.openCodeTarget?.key.sessionID == .init("ses-c"))
    }
    @Test func childVisibilityIsExactAndCoalescingRemainsTerminalBased() throws {
        let before = session(); var current = before; add("b", to: &current)
        current.openCodeAttention?.targets[0].key.sessionID = .init("ses-child")
        current.openCodeNativeTabs?.snapshot.route = .session(.init("ses-b"))
        let b = try #require(AttentionTransition.between(before, current).first)
        #expect(!b.visible(in: current, terminalIsVisible: true))
        current.openCodeNativeTabs?.snapshot.route = .session(.init("ses-child"))
        #expect(b.visible(in: current, terminalIsVisible: true))
        var policy = NotificationPolicy()
        let first = policy.observe(b, visible: false, muted: false, at: Date(timeIntervalSince1970: 100))
        var next = current; add("c", to: &next)
        let c = try #require(AttentionTransition.between(current, next).first)
        let combined = policy.observe(c, visible: false, muted: false, at: Date(timeIntervalSince1970: 101))
        #expect(combined.first?.id == first.first?.id); #expect(combined.first?.transitions == [c])
        #expect(policy.observe(c, visible: false, muted: true, at: Date(timeIntervalSince1970: 102)).isEmpty)
    }
}
