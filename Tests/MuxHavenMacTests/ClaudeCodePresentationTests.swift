#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

/// Claude presentation reuses the existing title, status, toolbar and sidebar surfaces.
/// These tests pin the four hook-derived states, title fallbacks, and the Restore Session gate
/// without inventing a parallel Claude UI.
@MainActor
struct ClaudeCodePresentationTests {
    private let sessionID = HarnessSessionID("00000000-0000-0000-0000-000000000001")

    private func claude(_ state: ClaudeCodeSessionState, title: String = "",
                        sessionID: HarnessSessionID? = nil,
                        transcriptPath: String = "/synthetic/transcript.jsonl") -> ClaudeCodeSession {
        ClaudeCodeSession(sessionID: sessionID ?? self.sessionID,
                          transcriptPath: transcriptPath, title: title, state: state)
    }

    private func session(_ claudeCodeSession: ClaudeCodeSession?, title: String = "zsh",
                         process: TerminalProcessState = .running,
                         recordID: SessionRecordID? = nil,
                         metadata: SessionMetadata? = nil,
                         activity: HarnessActivity? = nil) -> TerminalSession {
        TerminalSession(title: title, workingDirectory: "/tmp", harness: .claudeCode,
                        activity: activity, process: process, recordID: recordID,
                        metadata: metadata, claudeCodeSession: claudeCodeSession)
    }

    private func activity(_ agent: AgentStatus, attention: String? = nil,
                          since: Date? = nil) -> HarnessActivity {
        HarnessActivity(harness: .claudeCode, capabilities: [.started, .inputRequested, .succeeded, .sessionBinding],
                        status: TerminalStatus(agent: agent, monitoring: .pushOnly,
                                               attention: attention, since: since))
    }

    @Test func verifiedPromptTitleReplacesTheGenericTerminalTitleOnly() {
        _ = NSApplication.shared
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let withTitle = session(claude(.running, title: "Add the parser tests"))
        let withoutEvidence = TerminalSession(title: "zsh", workingDirectory: "/tmp", harness: .claudeCode)
        model.apply([withTitle, withoutEvidence])

        #expect(model.displayName(withTitle) == "Add the parser tests")
        #expect(model.displayName(withoutEvidence) == "zsh", "No bridge evidence keeps the ordinary terminal title")
    }

    @Test func userLabelsWinAndAnEmptyClaudeTitleFallsBack() {
        _ = NSApplication.shared
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let named = session(claude(.idle, title: "Provider title"), title: "Claude Code",
                            metadata: SessionMetadata(customName: "My review session"))
        let empty = session(claude(.idle, title: "  \n\t "), title: "Claude Code")
        model.apply([named, empty])

        #expect(model.displayName(named) == "My review session", "A user label is never replaced by bridge title")
        #expect(model.displayName(empty) == "Claude Code", "An empty title does not replace ordinary display")
    }

    @Test func fourStatesUseTheExistingStatusVocabulary() throws {
        let running = session(claude(.running), activity: activity(.working, since: Date(timeIntervalSince1970: 1_000)))
        let waiting = session(claude(.needsConfirmation), activity: activity(.waitingForInput,
                                                                             attention: "Wants to run: swift test",
                                                                             since: Date(timeIntervalSince1970: 2_000)))
        let idle = session(claude(.idle), activity: activity(.completed))
        let ended = session(claude(.ended), activity: activity(.completed))

        #expect(running.presentedStatusLabel == .working(since: Date(timeIntervalSince1970: 1_000)))
        #expect(waiting.presentedStatusLabel == .waiting(since: Date(timeIntervalSince1970: 2_000), stale: false))
        #expect(idle.presentedStatusLabel == .idle)
        #expect(ended.presentedStatusLabel == .exited)
        #expect(waiting.attentionText == "Wants to run: swift test")

        let runningSpec = try #require(StatusIndicatorSpec.make(label: running.presentedStatusLabel, process: .running))
        #expect(runningSpec.kind == .working && runningSpec.motion == .rotate)
        let waitingSpec = try #require(StatusIndicatorSpec.make(label: waiting.presentedStatusLabel, process: .running))
        #expect(waitingSpec.kind == .waiting && waitingSpec.tint == .orange)
        let idleSpec = try #require(StatusIndicatorSpec.make(label: idle.presentedStatusLabel, process: .running))
        #expect(idleSpec.kind == .idle)
        #expect(StatusIndicatorSpec.make(label: ended.presentedStatusLabel, process: .running) == nil)
    }

    @Test func absentBridgeEvidenceKeepsTheEstablishedActivityStatus() throws {
        let completed = TerminalSession(title: "zsh", workingDirectory: "/tmp", harness: .shell,
                                        activity: activity(.completed), process: .running)
        #expect(completed.presentedStatusLabel == .completed(stale: false))
        #expect(try #require(StatusIndicatorSpec.make(label: completed.presentedStatusLabel, process: .running)).kind == .completed)

        // The legacy Claude launch also continues to use observed activity until a
        // managed snapshot exists; an absent snapshot never invents a Claude state.
        let legacyClaude = session(nil, title: "claude", activity: activity(.completed))
        #expect(legacyClaude.presentedStatusLabel == .completed(stale: false))
    }

    @Test func lostMonitoringAndEndedTerminalsKeepTheirOwnTruth() throws {
        let lostStatus = TerminalStatus(agent: .disconnected, monitoring: .lost, isStale: true,
                                        evidence: StatusEvidence(source: .claudeHook, event: "ingress.lost",
                                                                 ignoredReason: .monitoringGap))
        let lost = session(claude(.running),
                           activity: HarnessActivity(harness: .claudeCode,
                                                     capabilities: [.started, .inputRequested, .succeeded, .sessionBinding],
                                                     status: lostStatus))
        #expect(lost.presentedStatusLabel == .monitoringLost)
        let lostSpec = try #require(StatusIndicatorSpec.make(label: lost.presentedStatusLabel, process: .running))
        #expect(lostSpec.kind == .monitoringLost && lostSpec.motion == .none)

        // A later terminal end must keep the observed turn outcome; the seeded
        // snapshot's running state cannot outrank it.
        let finishedActivity = HarnessActivity(
            harness: .claudeCode, capabilities: [.started, .succeeded],
            status: TerminalStatus(agent: .completed, monitoring: .pushOnly,
                                   since: Date(timeIntervalSince1970: 3_000)), ended: true)
        let finished = session(claude(.running), activity: finishedActivity)
        #expect(finished.presentedStatusLabel == .completed(stale: false))
    }

    @Test func restoreIsOfferedOnlyForARetainedVerifiedClaudeRecord() {
        _ = NSApplication.shared
        let model = AppModel(host: DemoTerminalHost(seedDirectory: URL(fileURLWithPath: "/tmp")), isDemo: true)
        let record = SessionRecordID()
        let retained = session(claude(.ended), process: .interrupted, recordID: record)
        let live = session(claude(.running), process: .running, recordID: record)
        let unverified = session(nil, process: .interrupted, recordID: record)
        let emptyID = session(claude(.ended, sessionID: HarnessSessionID("")), process: .interrupted,
                              recordID: record)
        let controlID = session(claude(.ended, sessionID: HarnessSessionID("bad\u{0}id")),
                                process: .interrupted, recordID: record)
        let nonUUID = session(claude(.ended, sessionID: HarnessSessionID("session-without-uuid")),
                              process: .interrupted, recordID: record)
        let wrongHarness = TerminalSession(title: "OpenCode", workingDirectory: "/tmp", harness: .opencode,
                                           process: .interrupted, recordID: record)
        model.apply([retained, live, unverified, emptyID, controlID, nonUUID, wrongHarness])

        #expect(model.canRestoreClaudeCodeSession(retained))
        #expect(!model.canRestoreClaudeCodeSession(live))
        #expect(!model.canRestoreClaudeCodeSession(unverified))
        #expect(!model.canRestoreClaudeCodeSession(emptyID))
        #expect(!model.canRestoreClaudeCodeSession(controlID))
        #expect(!model.canRestoreClaudeCodeSession(nonUUID))
        #expect(!model.canRestoreClaudeCodeSession(wrongHarness))
    }

    @Test func hostUpgradeRequiresTheExactVerifiedSnapshot() throws {
        let verified = session(claude(.running), title: "Claude Code", process: .running,
                               recordID: SessionRecordID())
        let restoration = try #require(try AppModel.restorationForHostUpgrade(verified, explicit: nil))
        guard case .claudeCode(let snapshot, let directory) = restoration else {
            Issue.record("A verified Claude record must keep its snapshot for the replacement PTY")
            return
        }
        #expect(snapshot == verified.claudeCodeSession)
        #expect(directory == "/tmp")
        #expect(Strings.hostRestorationKind(restoration) == Strings.restorationClaude)
        #expect(Strings.hostRestorationDirectory(restoration) == "/tmp")

        let unverified = session(nil, recordID: SessionRecordID())
        #expect(throws: (any Error).self) {
            _ = try AppModel.restorationForHostUpgrade(unverified, explicit: nil)
        }
        let nonUUID = session(claude(.ended, sessionID: HarnessSessionID("not-a-uuid")),
                              recordID: SessionRecordID())
        #expect(throws: (any Error).self) {
            _ = try AppModel.restorationForHostUpgrade(nonUUID, explicit: nil)
        }
    }

    @Test func restoreUsesTheExistingNilTargetRecoveryCall() async throws {
        _ = NSApplication.shared
        let record = SessionRecordID()
        let retained = session(claude(.ended), title: "Claude Code", process: .interrupted, recordID: record)
        let replacement = session(claude(.running), title: "Claude Code", process: .running, recordID: record)
        let host = RecoveryRecordingHost(values: [retained], replacement: replacement)
        let model = AppModel(host: host, isDemo: false)
        model.apply([retained])
        #expect(model.canRestoreClaudeCodeSession(retained))

        try await model.recover(retained, configuration: nil, target: nil, newConversation: false)

        let recorded = await host.lastRecovery
        let call = try #require(recorded)
        #expect(call.id == retained.id)
        #expect(call.configuration == nil)
        #expect(call.target == nil)
        #expect(call.newConversation == false)
    }

    @Test func startFreshIsDistinctFromRestoringTheSavedConversation() async {
        var call: (target: OpenCodeResumeContext?, configuration: OpenCodeConfigurationReference?, newConversation: Bool)?
        let flow = RecoveryFormModel(preflight: {}) { target, configuration, newConversation in
            call = (target, configuration, newConversation)
        }
        await flow.restore(target: nil, configuration: nil, newConversation: true)

        #expect(call?.target == nil)
        #expect(call?.configuration == nil)
        #expect(call?.newConversation == true)
        #expect(flow.problem == nil)
    }
}

private actor RecoveryRecordingHost: TerminalHost {
    struct Call: Equatable, Sendable {
        let id: TerminalSessionID
        let configuration: OpenCodeConfigurationReference?
        let target: OpenCodeResumeContext?
        let newConversation: Bool
    }

    private var values: [TerminalSession]
    private let replacement: TerminalSession
    private(set) var lastRecovery: Call?

    init(values: [TerminalSession], replacement: TerminalSession) {
        self.values = values
        self.replacement = replacement
    }

    func runtimeInfo() -> HostRuntimeInfo? { nil }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] { values }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) throws {}
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) throws {}
    func terminate(_ id: TerminalSessionID) throws {}
    func forget(_ id: TerminalSessionID) throws {}
    func preview(_ id: TerminalSessionID, lines: Int) throws -> [String] { [] }
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func recover(_ id: TerminalSessionID, configuration: OpenCodeConfigurationReference?,
                 operationID: UUID, target: OpenCodeResumeContext?,
                 newConversation: Bool) throws -> TerminalSession {
        lastRecovery = Call(id: id, configuration: configuration, target: target,
                            newConversation: newConversation)
        values = [replacement]
        return replacement
    }
    func takeControl(_ id: TerminalSessionID) throws {}
}
#endif
