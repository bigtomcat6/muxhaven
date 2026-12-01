#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import SwiftUI
import Testing
@testable import MuxHavenMac

/// The permission panel is presentation state for one attached terminal. These tests use the real
/// model and view with a boundary channel, covering exact text, actions, nil/ended hiding and the
/// visible-while-watching lifecycle without a live Host or GUI interaction.
@MainActor
@Suite(.serialized)
struct ClaudePermissionPresentationTests {
    private let requestID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let summary = "swift test --filter ClaudePermissionPresentationTests --parallel always"

    private func request(tool: String = "Bash", summary: String? = nil) -> ClaudePermissionRequest {
        ClaudePermissionRequest(id: requestID, toolName: tool, summary: summary ?? self.summary)
    }

    @Test func requestShowsExactToolSummaryAndNamedActions() async throws {
        let owner = UUID()
        let channel = RecordingPermissionChannel(current: request())
        let model = ClaudePermissionModel(channel: channel)
        model.attach(channel, owner: owner)
        model.setEligible(true, owner: owner)
        await waitForPresentation(model)

        let presentation = try #require(model.presentation)
        #expect(presentation.id == requestID)
        #expect(presentation.toolName == "Bash")
        #expect(presentation.summary == summary)
        #expect(presentation.title == Strings.permissionRequest)
        #expect(presentation.toolLabel == Strings.claudePermissionTool)
        #expect(presentation.allowTitle == Strings.claudePermissionAllow)
        #expect(presentation.denyTitle == Strings.claudePermissionDeny)
        #expect(presentation.isSubmitting == false)
    }

    @Test func nilAndFinishedStreamsHideThePanel() async {
        let owner = UUID()
        let channel = RecordingPermissionChannel(current: request())
        let model = ClaudePermissionModel(channel: channel)
        model.attach(channel, owner: owner)
        model.setEligible(true, owner: owner)
        await waitForPresentation(model)

        await channel.send(nil)
        await waitUntil { model.presentation == nil }
        #expect(model.isWatching, "nil clears the panel without unsubscribing")

        await channel.send(request())
        await waitForPresentation(model)
        await channel.finish()
        await waitUntil { !model.isWatching }
        #expect(model.presentation == nil, "An older Host or unavailable viewer yields a finished stream")
    }

    @Test func hidingTheDisplayStopsWatchingClearsAndCannotAnswer() async throws {
        let owner = UUID()
        let channel = RecordingPermissionChannel(current: request())
        let model = ClaudePermissionModel(channel: channel)
        model.attach(channel, owner: owner)
        model.setEligible(true, owner: owner)
        await waitForPresentation(model)
        let rendered = try #require(model.presentation)

        model.setEligible(false, owner: owner)
        #expect(model.presentation == nil)
        #expect(!model.isWatching)
        await model.answer(.allow, for: rendered.id, watchToken: rendered.watchToken)
        let empty = await channel.answers.isEmpty
        #expect(empty, "A hidden display cannot submit a stale request")

        model.setEligible(true, owner: owner)
        for _ in 0..<200 {
            if await channel.starts == 2 { break }
            await Task.yield()
        }
        #expect(await channel.starts == 2, "Becoming visible again starts a fresh subscription")
        await waitForPresentation(model)
    }

    @Test func attachWhileIneligibleWaitsForTheVisibleDisplay() async {
        let owner = UUID()
        let channel = RecordingPermissionChannel(current: request())
        let model = ClaudePermissionModel()
        model.attach(channel, owner: owner)
        let initiallyStarted = await channel.starts
        #expect(initiallyStarted == 0)

        model.setEligible(true, owner: owner)
        for _ in 0..<200 {
            if await channel.starts == 1 { break }
            await Task.yield()
        }
        #expect(await channel.starts == 1)

        model.detach(owner: owner)
        #expect(model.presentation == nil)
        #expect(!model.isWatching)
    }

    @Test func decisionsUseTheExactIDAndNeverClearThePendingPanel() async throws {
        let owner = UUID()
        let channel = RecordingPermissionChannel(current: request(tool: "Read", summary: "/tmp/exact path/with spaces.txt"))
        let model = ClaudePermissionModel(channel: channel)
        model.attach(channel, owner: owner)
        model.setEligible(true, owner: owner)
        await waitForPresentation(model)
        let rendered = try #require(model.presentation)

        await model.answer(.allow, for: rendered.id, watchToken: rendered.watchToken)
        let allow = try #require(await channel.answers.first)
        #expect(allow.id == requestID)
        guard case .allow = allow.decision else {
            Issue.record("Allow must send the allow decision")
            return
        }
        #expect(model.presentation?.id == requestID, "The Host, not the App, clears the request")

        await model.answer(.deny, for: rendered.id, watchToken: rendered.watchToken)
        #expect(await channel.answers.count == 2)
        let last = try #require(await channel.answers.last)
        guard case .deny = last.decision else {
            Issue.record("Deny must send the deny decision")
            return
        }
        #expect(model.presentation?.summary == "/tmp/exact path/with spaces.txt")
    }

    @Test func capturedRenderedRequestCannotAnswerANewerRequest() async throws {
        let owner = UUID()
        let first = request()
        let second = ClaudePermissionRequest(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!,
            toolName: "Read", summary: "/tmp/second-request.txt")
        let channel = RecordingPermissionChannel(current: first)
        let model = ClaudePermissionModel(channel: channel)
        model.attach(channel, owner: owner)
        model.setEligible(true, owner: owner)
        await waitForPresentation(model)
        let rendered = try #require(model.presentation)
        #expect(rendered.id == first.id)

        await channel.send(second)
        await waitUntil { model.presentation?.id == second.id }
        // The Allow button was rendered for the first request. Its action must not redeem the
        // request that replaced it before the action was dispatched.
        model.submit(.allow, for: rendered.id, watchToken: rendered.watchToken)
        await Task.yield()
        let answers = await channel.answers
        #expect(answers.isEmpty)
        #expect(model.presentation?.id == second.id)
    }

    @Test func dispatchGuardSuppressesMinimizedOrSwitchedAwayAnswers() async throws {
        let owner = UUID()
        let channel = RecordingPermissionChannel(current: request())
        let model = ClaudePermissionModel(channel: channel)
        model.attach(channel, owner: owner)
        model.setEligible(true, owner: owner)
        await waitForPresentation(model)
        let rendered = try #require(model.presentation)

        model.setDispatchGuard { false }
        model.submit(.allow, for: rendered.id, watchToken: rendered.watchToken)
        await Task.yield()
        let suppressed = await channel.answers.isEmpty
        #expect(suppressed)
        #expect(model.presentation?.id == rendered.id)

        model.setDispatchGuard { true }
        await model.answer(.allow, for: rendered.id, watchToken: rendered.watchToken)
        #expect(await channel.answers.count == 1)
    }

    @Test func queuedAnswerDoesNotSendWhenTheLiveGuardBecomesFalse() async throws {
        let owner = UUID()
        let channel = RecordingPermissionChannel(current: request())
        let model = ClaudePermissionModel(channel: channel)
        model.attach(channel, owner: owner)
        model.setEligible(true, owner: owner)
        await waitForPresentation(model)
        let rendered = try #require(model.presentation)

        model.submit(.allow, for: rendered.id, watchToken: rendered.watchToken)
        // No MainActor suspension: invalidate the route/window before the queued task can run,
        // without updating watch eligibility (the Host watch can still be live).
        model.setDispatchGuard { false }
        #expect(model.isSubmitting)

        await waitUntil { !model.isSubmitting }
        #expect(await channel.answers.isEmpty)
        #expect(model.isWatching)
        #expect(model.presentation?.id == rendered.id)
    }

    @Test func supersededOwnerCannotEnableOrTearDownTheReplacementPanel() async throws {
        let firstOwner = UUID()
        let secondOwner = UUID()
        let first = request()
        let second = ClaudePermissionRequest(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000C3")!,
            toolName: "Read", summary: "/tmp/replacement-owner.txt")
        let channel = RecordingPermissionChannel(current: first)
        let model = ClaudePermissionModel()
        model.attach(channel, owner: firstOwner)
        model.setEligible(true, owner: firstOwner)
        await waitForPresentation(model)
        #expect(model.presentation?.id == first.id)

        await channel.send(second)
        model.attach(channel, owner: secondOwner)
        model.setEligible(true, owner: secondOwner)
        await waitUntil { model.presentation?.id == second.id }
        #expect(await channel.starts == 2)

        // Late callbacks from the superseded coordinator must not stop the live replacement.
        model.setEligible(false, owner: firstOwner)
        model.detach(owner: firstOwner)
        #expect(model.isWatching)
        #expect(model.presentation?.id == second.id)
    }

    @Test func longSummaryIsBoundedForMinimumWindowWhileRemainingExact() throws {
        _ = NSApplication.shared
        let longSummary = (0..<24)
            .map { "swift test --filter ClaudePermissionPresentationTests --skip-build \($0)" }
            .joined(separator: " then ")
        let model = ClaudePermissionModel()
        model.receive(request(tool: "Bash", summary: longSummary))

        let content = VStack(spacing: 0) {
            ClaudePermissionBanner(model: model)
            // Reserve a usable TUI region in the minimum 820 x 520 window.
            Color.clear.frame(minHeight: 240)
        }
        let wide = NSHostingController(rootView: content)
            .sizeThatFits(in: CGSize(width: 700, height: 520)).height
        let narrow = NSHostingController(rootView: content.frame(width: 340))
            .sizeThatFits(in: CGSize(width: 340, height: 520)).height
        #expect(wide <= 520, "The banner must not push the TUI below a usable minimum height")
        #expect(narrow <= 520)
        #expect(model.presentation?.summary == longSummary)
    }

    @Test func permissionActionNamesResolveInBothLocales() throws {
        let appDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Apps/MuxHavenMac")
        for locale in ["en", "zh-Hans"] {
            let table = try #require(NSDictionary(contentsOf: appDirectory.appending(
                path: "Resources/\(locale).lproj/Localizable.strings")) as? [String: String])
            for key in ["Tool", "Allow", "Deny"] {
                #expect(table[key]?.isEmpty == false, "Missing \(locale): \(key)")
            }
        }
        let chinese = try #require(NSDictionary(contentsOf: appDirectory.appending(
            path: "Resources/zh-Hans.lproj/Localizable.strings")) as? [String: String])
        #expect(chinese["Tool"] == "工具")
        #expect(chinese["Allow"] == "允许")
        #expect(chinese["Deny"] == "拒绝")
    }

    private func waitForPresentation(_ model: ClaudePermissionModel) async {
        await waitUntil { model.presentation != nil }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Timed out waiting for the permission presentation")
    }
}

private actor RecordingPermissionChannel: ClaudePermissionChannel {
    struct Answer: Sendable {
        let id: UUID
        let decision: ClaudePermissionDecision
    }

    private var current: ClaudePermissionRequest?
    private var continuation: AsyncStream<ClaudePermissionRequest?>.Continuation?
    private(set) var starts = 0
    private(set) var answers: [Answer] = []

    init(current: ClaudePermissionRequest?) {
        self.current = current
    }

    func claudePermissionRequests() async -> AsyncStream<ClaudePermissionRequest?> {
        starts += 1
        let (stream, continuation) = AsyncStream.makeStream(of: ClaudePermissionRequest?.self)
        self.continuation = continuation
        continuation.yield(current)
        return stream
    }

    func answerClaudePermission(_ requestID: UUID, decision: ClaudePermissionDecision) async {
        answers.append(Answer(id: requestID, decision: decision))
    }

    func send(_ request: ClaudePermissionRequest?) {
        current = request
        continuation?.yield(request)
    }

    func finish() {
        continuation?.finish()
        continuation = nil
    }
}
#endif
