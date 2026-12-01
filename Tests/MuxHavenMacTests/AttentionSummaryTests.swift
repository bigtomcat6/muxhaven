#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost
import Testing
@testable import MuxHavenMac

@MainActor
struct AttentionSummaryTests {
    init() { _ = NSApplication.shared }

    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func evidence(permissionTool: String?, transport: String? = nil,
                          event: String = "permission.request") -> StatusEvidence {
        StatusEvidence(source: .claudeHook, event: event, observedAt: t0,
                       selectedSession: HarnessSessionID("ses-fixture-1"),
                       pendingRequests: 1, permissionTool: permissionTool, transport: transport)
    }

    private func session(_ id: TerminalSessionID, since: Date, evidence: StatusEvidence? = nil) -> TerminalSession {
        let activity = HarnessActivity(
            harness: .claudeCode,
            capabilities: [.started, .inputRequested, .succeeded, .sessionBinding],
            status: TerminalStatus(agent: .waitingForInput, monitoring: .pushOnly, since: since,
                                   evidence: evidence)
        )
        return TerminalSession(
            id: id, title: "Synthetic session", workingDirectory: "/tmp/synthetic-\(id.rawValue)",
            harness: .claudeCode, activity: activity, process: .running,
            createdAt: since, lastActivityAt: since
        )
    }

    @Test func nilAndToolFreeEvidenceHaveNoPermissionSummary() {
        #expect(Strings.attentionSummary(nil) == nil)
        #expect(Strings.attentionSummary(evidence(permissionTool: nil)) == nil)
    }

    @Test func knownToolsMapToDistinctStructuralSummariesWithoutArguments() throws {
        let bash = try #require(Strings.attentionSummary(evidence(permissionTool: "Bash")))
        let write = try #require(Strings.attentionSummary(evidence(permissionTool: "Write")))
        let edit = try #require(Strings.attentionSummary(evidence(permissionTool: "Edit")))
        #expect(Set([bash, write, edit]).count == 3)
        for summary in [bash, write, edit] {
            #expect(!summary.contains("synthetic-secret"))
            #expect(!summary.contains("/tmp/"))
            #expect(!summary.contains("\n"))
        }
    }

    @Test func unknownToolsUseGenericPermissionTextWithoutEchoingInput() throws {
        let unknown = try #require(Strings.attentionSummary(
            evidence(permissionTool: "synthetic-secret", event: "synthetic-secret")))
        let longUnknown = try #require(Strings.attentionSummary(
            evidence(permissionTool: String(repeating: "synthetic-secret", count: 100),
                     event: String(repeating: "synthetic-secret", count: 100))))
        #expect(!unknown.contains("synthetic-secret"))
        #expect(!longUnknown.contains("synthetic-secret"))
        #expect(longUnknown.count < 512)
        #expect(unknown == longUnknown)
    }

    @Test func capabilitySummaryReportsObservedCoverageAndKeepsLimitsVisible() {
        #expect(Strings.capabilitySummary([]) == Strings.notMonitored)
        #expect(Strings.capabilitySummary([.succeeded, .sessionBinding]) == Strings.completionOnly)

        let claude: AdapterCapabilities = [.started, .inputRequested, .succeeded, .sessionBinding]
        let summary = Strings.capabilitySummary(claude)
        #expect(!summary.isEmpty)
        #expect(summary != Strings.completionOnly)
        #expect(summary != Strings.capabilitySummary([.succeeded, .sessionBinding]))

        let unknown = Strings.capabilitySummary(AdapterCapabilities(rawValue: 1 << 15))
        #expect(unknown != Strings.notMonitored)
        #expect(unknown != summary)
    }

    /// A GUI newer than the running Host must say which status detail it cannot explain here.
    @Test func olderAndUnknownHostsExplainLimitedStatusDetails() throws {
        let limitation = try #require(Strings.hostStatusDetailLimitation(statusRevision: 3))
        #expect(limitation == Strings.hostStatusDetailLimitation(statusRevision: nil))
        #expect(Strings.hostStatusDetailLimitation(statusRevision: RuntimeBuildIdentity.currentStatusRevision) == nil)
        #expect(Strings.hostStatusDetailLimitation(
            statusRevision: RuntimeBuildIdentity.currentStatusRevision + 1) == nil)
        // The base problem and the one operations-guidance sentence are localized
        // separately; each resolved message composes them. Nothing restarts by itself.
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Apps/MuxHavenMac/Resources")
        let baseKey = "The running Host does not support the latest monitoring details."
        let guideKey = "Existing terminals keep running on the Host that owns them; new terminals use the available background service. Old Hosts retire after their own safe-idle check; no terminal needs to end."
        let english = try #require(NSDictionary(contentsOf: app.appending(path: "en.lproj/Localizable.strings")) as? [String: String])
        let chinese = try #require(NSDictionary(contentsOf: app.appending(path: "zh-Hans.lproj/Localizable.strings")) as? [String: String])
        let enBase = try #require(english[baseKey], "missing en problem: \(baseKey)")
        let zhBase = try #require(chinese[baseKey], "missing zh-Hans problem: \(baseKey)")
        let enGuide = try #require(english[guideKey], "missing en guidance: \(guideKey)")
        let zhGuide = try #require(chinese[guideKey], "missing zh-Hans guidance: \(guideKey)")
        #expect(enBase.contains("latest monitoring details"))
        #expect(!enBase.contains("Upgrade terminal") && !enBase.contains("Review End All Terminals and Update"))
        #expect(!zhBase.contains("终端"))
        #expect(enGuide.contains("Existing terminals keep running on the Host that owns them")
                && enGuide.contains("new terminals use the available background service")
                && !enGuide.contains("Review End All Terminals and Update"))
        #expect(zhGuide.contains("现有终端会在拥有它们的 Host 上继续运行")
                && zhGuide.contains("新终端使用可用的后台服务")
                && !zhGuide.contains("结束所有终端并更新"))
        #expect([enBase + " " + enGuide, zhBase + " " + zhGuide].contains(limitation))
    }

    /// Provider turn correlation is not established; only the observed Claude/Codex paths say so.
    @Test func lateCompletionLimitationOnlyAppliesToObservedProviderCapabilities() {
        let claude = Strings.correlationLimitation(
            harness: .claudeCode, capabilities: [.started, .inputRequested, .succeeded, .sessionBinding])
        #expect(claude == Strings.lateCompletionUnsupported)
        #expect(Strings.correlationLimitation(harness: .codexCLI, capabilities: [.succeeded, .sessionBinding])
                == Strings.lateCompletionUnsupported)
        #expect(Strings.correlationLimitation(harness: .opencode,
            capabilities: [.started, .inputRequested, .succeeded, .liveMonitoring]) == nil)
        #expect(Strings.correlationLimitation(harness: .shell, capabilities: []) == nil)
        #expect(Strings.correlationLimitation(harness: .claudeCode, capabilities: [.started]) == nil)
    }

    /// A newer GUI with an older Host keeps working; the limitation is selected from the same
    /// status revision that gates the Host, and it points at the existing explicit update action.
    @Test func olderHostKeepsWorkingAndSelectsTheVisibleLimitation() async {
        let host = AttentionNavigationHost(statusRevision: 3)
        let model = AppModel(host: host, isDemo: false)
        await model.refreshRuntimeInfo()
        #expect(model.hostStatusCompatibility == .older)
        let limitation = Strings.hostStatusDetailLimitation(
            statusRevision: model.hostRuntimeInfo?.buildIdentity?.statusRevision)
        #expect(limitation == Strings.hostStatusDetailLimitation(statusRevision: 3))
        #expect(limitation != nil)
        // A same-revision Host reports no limitation.
        #expect(Strings.hostStatusDetailLimitation(
            statusRevision: RuntimeBuildIdentity.currentStatusRevision) == nil)
    }

    @Test func notificationClickSelectsTheExactSessionWithoutSendingInput() async {
        let host = AttentionNavigationHost()
        let model = AppModel(host: host, isDemo: false)
        let older = session(TerminalSessionID(), since: t0)
        let newer = session(TerminalSessionID(), since: t0.addingTimeInterval(30))
        model.adopt(older, launchedIn: older.workingDirectory)
        model.adopt(newer, launchedIn: newer.workingDirectory)
        model.goHome()

        model.openFromNotification([newer.id, older.id])

        #expect(model.route == .session(older.id))
        #expect(await host.sentInputs.isEmpty)
    }

    @Test func commandJSelectsTheOldestSessionWithoutSendingInput() async {
        let host = AttentionNavigationHost()
        let model = AppModel(host: host, isDemo: false)
        let older = session(TerminalSessionID(), since: t0)
        let newer = session(TerminalSessionID(), since: t0.addingTimeInterval(30))
        model.adopt(newer, launchedIn: newer.workingDirectory)
        model.adopt(older, launchedIn: older.workingDirectory)
        model.goHome()

        model.openNextNeedingYou()

        #expect(model.route == .session(older.id))
        #expect(await host.sentInputs.isEmpty)
    }
}

private actor AttentionNavigationHost: TerminalHost {
    private(set) var sentInputs: [(TerminalSessionID, [UInt8])] = []
    private let statusRevision: Int?

    init(statusRevision: Int? = nil) { self.statusRevision = statusRevision }

    func runtimeInfo() -> HostRuntimeInfo? {
        guard let statusRevision else { return nil }
        return HostRuntimeInfo(buildIdentity: RuntimeBuildIdentity(
            version: "0.4.0", build: "1", statusRevision: statusRevision), openCodeLaunchRevision: 2)
    }
    func create(_ spec: TerminalLaunchSpec) throws -> TerminalSession { throw TerminalHostError.notRunning }
    func sessions() -> [TerminalSession] { [] }
    func attach(_ id: TerminalSessionID) throws -> TerminalAttachment { throw TerminalHostError.notRunning }
    func detach(_ id: UUID) {}
    func setFocus(_ id: UUID, focused: Bool) {}
    func sendInput(_ bytes: [UInt8], to id: TerminalSessionID) { sentInputs.append((id, bytes)) }
    func resize(_ id: TerminalSessionID, columns: Int, rows: Int) {}
    func terminate(_ id: TerminalSessionID) {}
    func forget(_ id: TerminalSessionID) {}
    func preview(_ id: TerminalSessionID, lines: Int) -> [String] { [] }
    func setAppearance(_ appearance: TerminalAppearance) {}
    func sessionUpdates() -> AsyncStream<[TerminalSession]> { AsyncStream { $0.finish() } }
}
#endif
