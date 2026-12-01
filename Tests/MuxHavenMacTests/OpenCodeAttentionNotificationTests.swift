#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
import UserNotifications
@testable import MuxHavenMac

@MainActor struct OpenCodeAttentionNotificationTests {
    init() { _ = NSApplication.shared }
    private func session() -> TerminalSession {
        var session = OpenCodeTabsPresentationTests.session()
        let bridge = session.openCodeNativeTabs!.bridgeID
        session.openCodeAttention = .init(bridgeID: bridge, scopeGeneration: 1, complete: true, navigationAvailable: true,
            targets: ["b", "c"].enumerated().map { i, id in .init(key: .init(bridgeID: bridge, kind: i == 0 ? .permission : .form, requestID: id, sessionID: .init("ses-\(id)")), rootSessionID: .init("ses-\(id)"), firstObservedAt: Date(timeIntervalSince1970: Double(100 + i)), admissionOrder: UInt64(i + 1)) })
        return session
    }
    private func carryingSession(recordID: SessionRecordID, id: TerminalSessionID = TerminalSessionID(),
                                 root: HarnessSessionID = .init("ses-a"), outcome: String = "result-a",
                                 finishedAt: Date = Date(timeIntervalSince1970: 100),
                                 attention: UInt64 = 4) -> TerminalSession {
        let result = AgentTurnResult(status: .completed, session: root, outcome: outcome,
                                     finishedAt: finishedAt, duration: .seconds(2))
        let status = TerminalStatus(agent: .completed, monitoring: .live, boundSession: root,
                                    since: finishedAt, lastTurnDuration: .seconds(2),
                                    attentionSequence: attention, lastTurnResult: result)
        return TerminalSession(
            id: id, title: "OpenCode", workingDirectory: "/tmp/record", harness: .opencode,
            activity: HarnessActivity(harness: .opencode, capabilities: [], status: status),
            process: .running, recordID: recordID
        )
    }

    @Test func recordPredecessorBaselineCarriesTheSameIdentityButNotANewOutcome() {
        let model = AppModel(host: OpenCodeRecordingHost(), isDemo: false)
        let record = SessionRecordID()
        let before = carryingSession(recordID: record)
        let after = carryingSession(recordID: record)
        let baseline = model.attentionPredecessor(for: after, in: [before.id: before])
        #expect(baseline?.id == before.id)
        let baselineActivity: HarnessActivity? = baseline?.activity
        let afterActivity: HarnessActivity? = after.activity
        #expect(AttentionTransition.between(baselineActivity, afterActivity, session: after.id).isEmpty)

        let next = carryingSession(recordID: record, outcome: "result-b",
                                   finishedAt: Date(timeIntervalSince1970: 200), attention: 5)
        #expect(model.attentionPredecessor(for: next, in: [before.id: before]) == nil)
        let previousActivity: HarnessActivity? = before.activity
        let nextActivity: HarnessActivity? = next.activity
        let transitions = AttentionTransition.between(previousActivity, nextActivity, session: next.id)
        #expect(transitions.filter { $0.kind == .completed }.count == 1)
        #expect(transitions.filter { $0.kind == .attention }.count == 1)

        // A different root is a different binding, never a carried baseline.
        let rebound = carryingSession(recordID: record, root: .init("ses-b"))
        #expect(model.attentionPredecessor(for: rebound, in: [before.id: before]) == nil)
    }

    @Test func postedPayloadPreservesOnlyStructuralTargetAndDecodesLegacy() async throws {
        let session = session(), target = session.openCodeAttention!.targets[0], bridge = session.openCodeAttention!.bridgeID
        let transition = AttentionTransition(session: session.id, kind: .waitingForInput,
            openCodeTarget: .init(bridgeID: bridge, scopeGeneration: 1, key: target.key))
        var requests: [UNNotificationRequest] = []
        let notifier = AttentionNotifier(send: { requests.append($0) })
        notifier.notify(transition, about: .init(title: "Private title", name: "Synthetic", body: "Private content"), visible: false, muted: false)
        try await OpenCodeTabsPresentationTests.settle { requests.count == 1 }
        let info = requests[0].content.userInfo
        #expect(AttentionNotifier.decodeTargets(info) == [transition])
        let data = try #require(info["attentionTransitions"] as? Data)
        let encoded = String(decoding: data, as: UTF8.self)
        #expect(!encoded.contains("Private")); #expect(!encoded.contains("Synthetic"))
        let legacy = AttentionNotifier.decodeTargets(["sessions": [session.id.rawValue.uuidString]])
        #expect(legacy.map(\.session) == [session.id]); #expect(legacy.first?.openCodeTarget == nil)
    }
    @Test func notificationClickPrefersOriginalThenOnlyThisTerminalsOldestThenPlainOpen() async throws {
        let host = OpenCodeRecordingHost(), model = AppModel(host: host, isDemo: false); var session = session()
        let b = session.openCodeAttention!.targets[0]
        let notified = AttentionTransition(session: session.id, kind: .waitingForInput,
            openCodeTarget: .init(bridgeID: b.key.bridgeID, scopeGeneration: 1, key: b.key))
        let attachment = UUID()
        model.apply([session]); model.reportOpenCodeTabsAttachment(session.id, attachmentID: attachment)
        await model.reportControl(session.id, controlling: true, attachmentID: attachment)
        model.openFromNotification([notified])
        try await OpenCodeTabsPresentationTests.settle { await host.operations.count == 1 }
        #expect(await host.operations.first?.operation == .focusAttention(notified.openCodeTarget!))
        session.openCodeAttention?.scopeGeneration = 2; session.openCodeAttention?.targets.removeFirst()
        model.apply([session]); model.openFromNotification([notified])
        try await OpenCodeTabsPresentationTests.settle { await host.operations.count == 2 }
        let c = session.openCodeAttention!.targets[0]
        #expect(await host.operations.last?.operation == .focusAttention(.init(bridgeID: c.key.bridgeID, scopeGeneration: 2, key: c.key)))
        var other = self.session(); other.openCodeAttention?.targets[0].firstObservedAt = .distantPast
        session.openCodeAttention?.targets = []; model.apply([session, other]); model.route = .home
        model.openFromNotification([notified]); await Task.yield()
        #expect(model.route == .session(session.id)); #expect(await host.operations.count == 2)
        // A legacy payload opens the original terminal without inventing a request destination.
        model.openFromNotification([other.id]); await Task.yield(); #expect(await host.operations.count == 2)
    }
}
#endif
