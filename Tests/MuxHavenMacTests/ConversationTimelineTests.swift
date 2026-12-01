#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import Testing
@testable import MuxHavenMac

/// Task 14 pure timeline contracts: row grouping, presentation text and bounded
/// viewport detail selection. These are automated presentation facts, not provider
/// or physical-window acceptance.
@MainActor
struct ConversationTimelineTests {
    init() { _ = NSApplication.shared }

    private let t0 = Date(timeIntervalSince1970: 100)
    private let t1 = Date(timeIntervalSince1970: 200)
    private let t2 = Date(timeIntervalSince1970: 300)

    private func entry(
        _ id: String,
        _ kind: OpenCodeConversationEntry.Kind,
        message: String? = nil,
        created: Date? = nil,
        reasoningCompleted: Date? = nil
    ) -> OpenCodeConversationEntry {
        OpenCodeConversationEntry(
            id: id, messageID: message ?? String(id.split(separator: ":").first ?? "m"),
            kind: kind, created: created, reasoningCompleted: reasoningCompleted
        )
    }

    private func tool(
        _ id: String,
        _ display: OpenCodeToolDisplay,
        _ state: OpenCodeToolSummary.State = .completed,
        summary: String = ""
    ) -> OpenCodeConversationEntry.Kind {
        .tool(OpenCodeToolSummary(
            toolID: id, name: display.rawValue, display: display, summary: summary, state: state
        ))
    }

    private func state(
        _ entries: [OpenCodeConversationEntry],
        messages: [OpenCodeMessageFact] = [],
        footers: [OpenCodeReplyFooter] = [],
        parent: HarnessSessionID? = nil,
        currentTurn: OpenCodeRunningTurn? = nil,
        pendingCompactionID: String? = nil,
        permission: OpenCodePendingPermission? = nil,
        options: OpenCodeConversationOptions = OpenCodeConversationOptions(),
        running: Bool = false,
        hasOlder: Bool = false,
        session: HarnessSessionID = HarnessSessionID("ses_root")
    ) -> OpenCodeConversationState {
        OpenCodeConversationState(
            sessionID: session, entries: entries, messages: messages,
            replyFooters: footers, hasOlder: hasOlder,
            bottom: OpenCodeBottomState(running: running, permission: permission),
            parent: parent, options: options, currentTurn: currentTurn,
            pendingCompactionID: pendingCompactionID
        )
    }

    private func emptyLine(
        agent: String? = nil, provider: String? = nil, model: String? = nil,
        variant: String? = nil, speed: Double? = nil
    ) -> OpenCodeTurnLine {
        OpenCodeTurnLine(
            agent: agent, providerID: provider, modelID: model,
            variant: variant, tokensPerSecond: speed
        )
    }

    // MARK: Rows and grouping

    @Test func toolDisplayChoosesSingleLineBlockOrGeneric() {
        func layout(_ display: OpenCodeToolDisplay, _ state: OpenCodeToolSummary.State = .completed)
            -> ConversationToolLayout {
            ConversationToolLayout.forTool(OpenCodeToolSummary(
                toolID: "t", name: display.rawValue, display: display, summary: "s", state: state
            ))
        }
        #expect(layout(.read) == .singleLine)
        #expect(layout(.glob) == .singleLine)
        #expect(layout(.grep) == .singleLine)
        #expect(layout(.webfetch) == .singleLine)
        #expect(layout(.websearch) == .singleLine)
        #expect(layout(.skill) == .singleLine)
        #expect(layout(.execute) == .singleLine)
        #expect(layout(.shell) == .block)
        #expect(layout(.write) == .block)
        #expect(layout(.edit) == .block)
        #expect(layout(.patch) == .block)
        #expect(layout(.todowrite, .running) == .singleLine)
        #expect(layout(.todowrite, .completed) == .block)
        #expect(layout(.question, .running) == .singleLine)
        #expect(layout(.question, .completed) == .block)
        #expect(layout(.generic) == .generic)
    }

    @Test func consecutiveShellToolsStaySeparate() {
        let rows = ConversationRows.make(state([
            entry("a:0", tool("t1", .shell, summary: "make")),
            entry("a:1", tool("t2", .shell, summary: "make test"))
        ]))
        #expect(rows.count == 2)
        #expect(rows.allSatisfy {
            if case .entry = $0 { return true } else { return false }
        })
    }

    @Test func adjacentExplorationToolsGroupWithCountsAndClose() {
        let exploration: [OpenCodeConversationEntry] = [
            entry("a:0", tool("t1", .read, summary: "a.swift")),
            entry("a:1", tool("t2", .read, summary: "b.swift")),
            entry("a:2", tool("t3", .grep, summary: "needle")),
            entry("a:3", tool("t4", .webfetch, summary: "https://example.test"))
        ]
        let rows = ConversationRows.make(state(exploration))
        #expect(rows.count == 1)
        guard case .group(let group) = rows[0] else {
            Issue.record("expected one exploration group")
            return
        }
        #expect(group.kind == .exploration)
        #expect(group.id == "a:0")
        #expect(group.members.map(\.id) == ["a:0", "a:1", "a:2", "a:3"])
        #expect(group.explorationCounts == .init(reads: 2, searches: 1, fetches: 1))
        #expect(group.completed)

        let closed = ConversationRows.make(state([
            exploration[0], exploration[1],
            entry("a:2", .text("The answer"))
        ]))
        #expect(closed.count == 2)
        guard case .group = closed[0] else {
            Issue.record("text must follow a closed exploration group")
            return
        }
        #expect(closed[1] == .entry(entry("a:2", .text("The answer"))))
    }

    @Test func explorationGroupShowsExploringUntilEveryMemberCompletes() {
        let rows = ConversationRows.make(state([
            entry("a:0", tool("t1", .read, .completed)),
            entry("a:1", tool("t2", .grep, .running))
        ]))
        guard case .group(let group) = rows.first else {
            Issue.record("expected an exploration group")
            return
        }
        #expect(!group.completed)
        #expect(ConversationGroupText.exploration(group, completed: false).hasPrefix("Exploring"))
        #expect(ConversationGroupText.exploration(group, completed: true).hasPrefix("Explored"))
    }

    @Test func permissionBlockedToolStaysVisibleBelowItsGroup() {
        let blocked = OpenCodePendingPermission(
            id: "per", sessionID: HarnessSessionID("ses_root"), title: "Run",
            body: "rm -rf", allowAlways: false, toolID: "t2"
        )
        let rows = ConversationRows.make(state([
            entry("a:0", tool("t1", .read)),
            entry("a:1", tool("t2", .read)),
            entry("a:2", tool("t3", .grep))
        ], permission: blocked))
        #expect(rows.count == 2)
        guard case .group(let group) = rows[0] else {
            Issue.record("expected the non-blocked exploration members to group")
            return
        }
        #expect(group.members.map(\.id) == ["a:0", "a:2"])
        guard case .entry(let pending) = rows[1] else {
            Issue.record("the permission-blocked tool must stay visible below the group")
            return
        }
        #expect(pending.id == "a:1")
    }

    @Test func questionNeverGroups() {
        let rows = ConversationRows.make(state([
            entry("a:0", tool("q1", .question, .completed)),
            entry("a:1", tool("q2", .question, .completed))
        ]))
        #expect(rows.count == 2)
        #expect(rows.allSatisfy {
            if case .entry = $0 { return true } else { return false }
        })
    }

    @Test func adjacentThoughtsGroupWithTitleStepsAndDuration() {
        let rows = ConversationRows.make(state([
            entry("a:0", .reasoning("**Inspecting the model**\n\nbody"),
                  created: t0, reasoningCompleted: t0.addingTimeInterval(4)),
            entry("a:1", .reasoning("**Second step**"), created: t1,
                  reasoningCompleted: t1.addingTimeInterval(8)),
            entry("a:2", .reasoning("unfinished"), created: t2)
        ]))
        guard case .group(let group) = rows.first else {
            Issue.record("expected a thoughts group")
            return
        }
        #expect(group.kind == .thoughts)
        #expect(group.thoughtTitle == "Second step")
        #expect(group.thoughtStepCount == 3)
        #expect(group.thoughtDuration == 12)
        #expect(!group.completed)

        let single = ConversationRows.make(state([
            entry("a:0", .reasoning("**Only**"), created: t0,
                  reasoningCompleted: t0.addingTimeInterval(2))
        ]))
        guard case .group(let only) = single.first else {
            Issue.record("expected a thoughts group")
            return
        }
        #expect(only.thoughtTitle == "Only")
        #expect(only.thoughtStepCount == 1)
        #expect(only.thoughtDuration == 2)
    }

    @Test func instructionLoadsGroupByDistinctPath() {
        let first = OpenCodeConversationNotice(
            kind: .info, text: "loaded",
            instructionPaths: ["/repo/AGENTS.md", "/repo/README.md"]
        )
        let second = OpenCodeConversationNotice(
            kind: .info, text: "loaded again",
            instructionPaths: ["/repo/README.md", "/repo/SECURITY.md"]
        )
        let rows = ConversationRows.make(state([
            entry("a:0", .notice(first)), entry("a:1", .notice(second)),
            entry("a:2", .notice(.init(kind: .info, text: "ordinary notice")))
        ]))
        guard case .group(let group) = rows.first else {
            Issue.record("expected an instructions group")
            return
        }
        #expect(group.kind == .instructions)
        #expect(group.members.count == 2)
        #expect(group.instructionFileCount == 3)
    }

    @Test func groupExpansionIsPerSession() {
        var store = ConversationExpansionStore()
        #expect(!store.isExpanded("a:0", session: "ses_a"))
        store.toggle("a:0", session: "ses_a")
        #expect(store.isExpanded("a:0", session: "ses_a"))
        #expect(!store.isExpanded("a:0", session: "ses_b"))
        store.toggle("a:0", session: "ses_a")
        #expect(!store.isExpanded("a:0", session: "ses_a"))
        store.toggle("a:0", session: "ses_a")
        store.removeSession("ses_a")
        #expect(!store.isExpanded("a:0", session: "ses_a"))
    }

    @Test func shellBlockKeepsCommandAndTailWithEarlierLineCount() {
        let output = (1...20).map { "line \($0)" }.joined(separator: "\n")
        let display = ConversationShellDisplay.collapse(
            command: "swift test", output: output, maxLines: 10
        )
        #expect(display.command == "swift test")
        #expect(display.hiddenLines == 13)
        #expect(display.output.contains("(13 earlier lines)"))
        #expect(display.output.contains("line 20"))
        #expect(display.output.split(separator: "\n").count <= 9)
        #expect(display.lines.count <= 10)

        let short = ConversationShellDisplay.collapse(
            command: "ls", output: "a\nb", maxLines: 10
        )
        #expect(short.hiddenLines == 0)
        #expect(short.output == "a\nb")
    }

    @Test func childSessionTodoWriteRendersAsTodoBlock() throws {
        let input = """
        {"todos":[
          {"content":"Read plan","status":"completed"},
          {"content":"Implement","status":"in_progress"},
          {"content":"Verify","status":"pending"}
        ]}
        """
        let block = try #require(ConversationTodoText.block(input: input))
        #expect(block.first == "# Todos")
        #expect(block.contains("- [x] Read plan"))
        #expect(block.contains("- [>] Implement"))
        #expect(block.contains("- [ ] Verify"))
        #expect(ConversationTodoText.block(input: "not json") == nil)
    }

    @Test func failedToolExpandsErrorAndDeniedIsMuted() {
        let failed = OpenCodeToolSummary(
            toolID: "t", name: "read", display: .read, summary: "a.swift", state: .failed
        )
        #expect(ConversationToolText.style(failed) == .failed)
        let failedText = ConversationToolText.row(
            failed, detail: .init(error: "boom", files: nil)
        )
        #expect(failedText.contains("boom"))
        let denied = OpenCodeToolSummary(
            toolID: "d", name: "question", display: .question, summary: "ask", state: .denied
        )
        #expect(ConversationToolText.style(denied) == .denied)
        #expect(ConversationToolText.isMutedStrikethrough(denied))
    }

    @Test func subagentRowStatesAndBackgroundBadge() {
        func row(_ state: OpenCodeSubagentRow.State, background: Bool = false,
                 continued: Bool = false) -> OpenCodeSubagentRow {
            OpenCodeSubagentRow(
                toolID: "t", sessionID: HarnessSessionID("ses_child"), agent: "General",
                description: "Review auth", model: "GPT-5.5", continued: continued,
                background: background, state: state
            )
        }
        #expect(ConversationSubagentText.row(row(.running))
            == "General \(Strings.openCodeSubagent) — Review auth · GPT-5.5")
        #expect(ConversationSubagentText.row(row(.completed)).hasPrefix("✓"))
        #expect(ConversationSubagentText.row(row(.failed)).hasPrefix("!"))
        #expect(ConversationSubagentText.row(row(.failed)).contains("failed"))
        #expect(ConversationSubagentText.row(row(.denied)).hasPrefix("✓"))
        #expect(ConversationSubagentText.badge(row(.completed, background: true)) == "Background")
        #expect(ConversationSubagentText.badge(row(.running)) == nil)
        #expect(ConversationSubagentText.row(row(.running, continued: true))
            .hasPrefix("↳ Continue subagent"))
        #expect(ConversationSubagentText.opensChild(row(.completed)))
    }

    @Test func completionRowOpensChildOnlyForSubagent() {
        let child = HarnessSessionID("ses_child")
        let subagent = OpenCodeBackgroundCompletion(
            source: .subagent, agent: "General", state: .completed,
            description: "Review auth", childSessionID: child
        )
        let shell = OpenCodeBackgroundCompletion(
            source: .shell, agent: nil, state: .failed,
            description: "npm test", childSessionID: nil
        )
        #expect(ConversationCompletionText.row(subagent)
            == "↳ General \(Strings.openCodeFinished) · Review auth")
        #expect(ConversationCompletionText.opensChild(subagent))
        #expect(ConversationCompletionText.row(shell)
            .hasPrefix("! Shell \(Strings.openCodeFailed)"))
        #expect(!ConversationCompletionText.opensChild(shell))
        let cancelled = OpenCodeBackgroundCompletion(
            source: .subagent, agent: "General", state: .cancelled,
            description: "Review", childSessionID: child
        )
        #expect(ConversationCompletionText.row(cancelled).contains("cancelled"))
    }

    @Test func errorRetryFreeLimitAndInterruptedRowsMatchSpec() {
        let retry = OpenCodeRetryNotice(attempt: 2, at: t0.addingTimeInterval(8))
        let error = ConversationNoticeText.presentation(
            .init(kind: .error, text: "boom"), now: t0
        )
        #expect(error.text == "Error: boom")
        #expect(error.tone == .error)
        let retrying = ConversationNoticeText.presentation(
            .init(kind: .retry, text: "capacity", retry: retry), now: t0
        )
        #expect(retrying.text.contains("Retrying in 8s"))
        #expect(retrying.text.contains("attempt 2"))
        #expect(retrying.text.contains("capacity"))
        #expect(retrying.tone == .warning)
        let due = ConversationNoticeText.presentation(
            .init(kind: .retry, text: "capacity", retry: retry),
            now: t0.addingTimeInterval(10)
        )
        #expect(due.text.hasPrefix("Retry due"))
        let free = ConversationNoticeText.presentation(
            .init(kind: .freeLimit, text: "free limit", resetAt: t1), now: t0
        )
        #expect(free.text.contains("Free limit"))
        #expect(free.tone == .error)
        let info = ConversationNoticeText.presentation(
            .init(kind: .info, text: "instructions loaded"), now: t0
        )
        #expect(info.text == "◈ instructions loaded")
        #expect(info.tone == .muted)

        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "idle", lastEntryID: "a:0", finished: t1,
            line: emptyLine(), duration: nil, interrupted: true
        )
        #expect(ConversationTurnText.footer(footer, options: .init()).hasSuffix("interrupted"))
        let rows = ConversationRows.make(state(
            [entry("a:0", .text("answer"))],
            footers: [footer]
        ))
        #expect(!rows.contains {
            guard case .entry(let entry) = $0 else { return false }
            guard case .notice = entry.kind else { return false }
            return true
        })
    }

    @Test func retryRowCountsDownThenShowsRetryDue() {
        let retry = OpenCodeRetryNotice(attempt: 1, at: t0.addingTimeInterval(8))
        let notice = OpenCodeConversationNotice(kind: .retry, text: "later", retry: retry)
        let first = ConversationNoticeText.presentation(notice, now: t0)
        let later = ConversationNoticeText.presentation(
            notice, now: t0.addingTimeInterval(5)
        )
        let due = ConversationNoticeText.presentation(
            notice, now: t0.addingTimeInterval(9)
        )
        #expect(first.text.contains("8s"))
        #expect(later.text.contains("3s"))
        #expect(due.text.hasPrefix("Retry due"))
    }

    @Test func compactionDividerStatesAndQueuedRow() throws {
        func fact(_ id: String, _ value: OpenCodeCompactionFact,
                  tokens: OpenCodeCompactionTokens? = nil) -> OpenCodeMessageFact {
            OpenCodeMessageFact(
                id: id, kind: .compaction, created: t0, compaction: value,
                compactionTokens: tokens
            )
        }
        func divider(_ value: OpenCodeCompactionFact,
                     tokens: OpenCodeCompactionTokens? = nil) throws
            -> ConversationCompactionPresentation? {
            let entry = entry("m:0", .notice(.init(kind: .compaction, text: "")), message: "m")
            return ConversationCompactionText.presentation(
                entry: entry, messages: [fact("m", value, tokens: tokens)]
            )
        }
        let running = try #require(try divider(.running(summary: "working")))
        #expect(running.running)
        #expect(running.title == "Compaction")
        let completed = try #require(try divider(
            .completed(summary: "done", native: false),
            tokens: .init(input: 12, output: 3)
        ))
        #expect(completed.usage == "12 in · 3 out")
        let provider = try #require(try divider(.completed(summary: "done", native: true)))
        #expect(provider.title == "Provider compaction")
        let failed = try #require(try divider(.failed(error: "boom")))
        #expect(failed.failed)
        #expect(failed.text == "boom")
        let cancelled = try #require(try divider(.cancelled))
        #expect(cancelled.cancelled)

        let rows = ConversationRows.make(state(
            [entry("a:0", .text("answer"))], pendingCompactionID: "inbox_1"
        ))
        #expect(rows.last == .compactionQueued(id: "inbox_1"))
    }

    @Test func turnLineShowsAgentProviderModelVariantDurationSpeedAndInterrupted() {
        let options = OpenCodeConversationOptions(models: [
            .init(providerID: "openai", providerName: "OpenAI", id: "gpt", name: "GPT-5.5", variants: ["high"])
        ])
        let line = emptyLine(
            agent: "build", provider: "openai", model: "gpt", variant: "high", speed: 42.1
        )
        let text = ConversationTurnText.line(
            line, options: options, duration: 83, speed: 42.1
        )
        #expect(text == "Build · OpenAI · GPT-5.5 · high · 1m 23s · 42.1 tok/s")
        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "idle", lastEntryID: "a:0", finished: t1,
            line: line, duration: 83, interrupted: true
        )
        #expect(ConversationTurnText.footer(footer, options: options)
            == "Build · OpenAI · GPT-5.5 · high · 1m 23s · 42.1 tok/s · interrupted")
    }

    @Test func turnLineFallsBackToIDsAndOmitsMissingVariantAndSpeed() {
        let line = emptyLine(agent: "build", provider: "unknown-provider", model: "unknown-model")
        #expect(ConversationTurnText.line(line, options: .init(), duration: nil, speed: nil)
            == "Build · unknown-provider · unknown-model")
        #expect(ConversationTurnText.line(
            emptyLine(agent: nil, provider: "p", model: "m"), options: .init(),
            duration: nil, speed: nil
        ) == "p · m")
    }

    @Test func runningRowCountsFromTurnStartAndBecomesFooterAtIdle() {
        let line = emptyLine(agent: "build", provider: "p", model: "m")
        let running = OpenCodeRunningTurn(line: line, startedAt: t0)
        var state = state([entry("a:0", .text("working"))], currentTurn: running)
        var rows = ConversationRows.make(state)
        #expect(rows.last == .runningTurn(running))
        let text = ConversationTurnText.running(running, options: .init(), now: t0.addingTimeInterval(65))
        #expect(text == "Build · p · m · 1m 5s")

        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "idle", lastEntryID: "a:0", finished: t1,
            line: line, duration: 65, interrupted: false
        )
        state.currentTurn = nil
        state.replyFooters = [footer]
        rows = ConversationRows.make(state)
        #expect(rows.last == .replyFooter(footer, isLast: true))
        #expect(!rows.contains {
            if case .runningTurn = $0 { return true } else { return false }
        })
    }

    @Test func runningRowBeforeFirstAssistantShowsOnlyTime() {
        let running = OpenCodeRunningTurn(line: emptyLine(), startedAt: t0)
        let text = ConversationTurnText.running(running, options: .init(), now: t0.addingTimeInterval(5))
        #expect(text == "5s")
    }

    @Test func blockDetailLoadsOnlyNearViewportAndDropsAfter() {
        let rows: [ConversationRow] = [
            .entry(entry("a:0", tool("t1", .shell, summary: "make"))),
            .entry(entry("b:0", .text("middle"))),
            .entry(entry("c:0", tool("t2", .edit, summary: "a.swift")))
        ]
        let nearEnd = ConversationViewportSelection.detailRequests(
            rows: rows, visibleRange: 2..<3,
            expandedGroups: [], expandedTools: [], session: "ses_root"
        )
        #expect(nearEnd.map(\.toolID) == ["t2"])
        let nearStart = ConversationViewportSelection.detailRequests(
            rows: rows, visibleRange: 0..<1,
            expandedGroups: [], expandedTools: [], session: "ses_root"
        )
        #expect(nearStart.map(\.toolID) == ["t1"])
        let singleLine = ConversationViewportSelection.detailRequests(
            rows: [.entry(entry("a:0", tool("t3", .read, summary: "a.swift")))],
            visibleRange: 0..<1, expandedGroups: [], expandedTools: [], session: "ses_root"
        )
        #expect(singleLine.isEmpty)
    }

    @Test func blockContentLimitsUntilClicked() {
        let text = (1...15).map { "line \($0)" }.joined(separator: "\n")
        let detail = OpenCodeToolDetail(input: "", content: [.text(text)])
        let collapsed = ConversationToolDetailText.contentLines(
            detail, limit: 10, clicked: false
        )
        #expect(collapsed.count == 10)
        #expect(collapsed.first == "line 1")
        #expect(collapsed.last == "line 10")
        let expanded = ConversationToolDetailText.contentLines(
            detail, limit: 10, clicked: true
        )
        #expect(expanded.count == 15)
    }

    @Test func unifiedDiffRendersForEditAndPatch() {
        let file = OpenCodeToolFileDiff(
            path: "a.swift", additions: 1, deletions: 1,
            lines: [
                .init(kind: .header, text: "@@ -1 +1 @@"),
                .init(kind: .removed, text: "old"),
                .init(kind: .added, text: "new"),
                .init(kind: .context, text: "same")
            ]
        )
        let lines = ConversationDiffText.unified([file], limit: 40)
        #expect(lines.contains("@@ a.swift (+1 −1) @@"))
        #expect(lines.contains("- old"))
        #expect(lines.contains("+ new"))
        #expect(lines.contains("  same"))
        let limited = ConversationDiffText.unified([file], limit: 2)
        #expect(limited.count == 2)
    }

    @Test func footerOnlyOnFinishedReplies() {
        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "idle", lastEntryID: "a:0", finished: t1,
            line: emptyLine(), duration: nil, interrupted: false
        )
        let unanswered = ConversationRows.make(state([entry("a:0", .text("answer"))]))
        #expect(!unanswered.contains {
            if case .replyFooter = $0 { return true } else { return false }
        })
        let answered = ConversationRows.make(state(
            [entry("a:0", .text("answer")), entry("b:0", .text("later"))],
            footers: [footer]
        ))
        #expect(answered[1] == .replyFooter(footer, isLast: true))
        #expect(answered[2] == .entry(entry("b:0", .text("later"))))
    }

    @Test func footerNextMessageIDForFork() {
        let last = OpenCodeReplyFooter(
            boundaryMessageID: "idle2", lastEntryID: "a:0", nextMessageID: nil,
            finished: t1, line: emptyLine(), duration: nil, interrupted: false
        )
        let earlier = OpenCodeReplyFooter(
            boundaryMessageID: "idle1", lastEntryID: "a:0", nextMessageID: "msg_next",
            finished: t0, line: emptyLine(), duration: nil, interrupted: false
        )
        #expect(ConversationReplyAction.forkMessageID(last) == nil)
        #expect(ConversationReplyAction.forkMessageID(earlier) == "msg_next")
        let state = state(
            [entry("a:0", .text("answer"))], messages: [
                OpenCodeMessageFact(id: "a", kind: .assistant, created: t0),
                OpenCodeMessageFact(id: "idle1", kind: .idle, created: t1)
            ], footers: [earlier]
        )
        #expect(ConversationReplyAction.copyText(state, footer: earlier) == "answer")
    }

    @Test func revertedEntriesAbsent() {
        let rows = ConversationRows.make(state([
            entry("b:0", .text("kept"))
        ]))
        #expect(rows.count == 1)
        #expect(rows.first == .entry(entry("b:0", .text("kept"))))
    }

    @Test func unknownRowOffersSwitchToTUI() {
        #expect(ConversationRowText.unknownAction == Strings.openCodeSwitchToTUI)
        #expect(ConversationRowText.unknown == Strings.openCodeSwitchToTUI)
        let rows = ConversationRows.make(state([entry("a:0", .unknown)]))
        #expect(rows == [.entry(entry("a:0", .unknown))])
    }

    @Test func fragmentEndedReplacementReloadsOnlyAffectedRows() {
        let view = ConversationTimelineView(frame: .init(x: 0, y: 0, width: 700, height: 400))
        let first = [
            ConversationRow.entry(entry("a:0", .text("one"))),
            .entry(entry("b:0", .text("two")))
        ]
        view.apply(rows: first)
        #expect(view.rowIDs == ["a:0", "b:0"])
        let replacement = [
            ConversationRow.entry(entry("a:0", .text("one"))),
            .entry(entry("b:0", .text("two replaced")))
        ]
        view.apply(rows: replacement)
        #expect(view.lastReloadedRowIDs == ["b:0"])
    }

    @Test func olderPageKeepsAnchorRow() {
        let view = ConversationTimelineView(frame: .init(x: 0, y: 0, width: 700, height: 400))
        view.apply(rows: [
            .entry(entry("b:0", .text("b"))),
            .entry(entry("c:0", .text("c")))
        ])
        view.captureAnchor(rowID: "b:0")
        view.apply(rows: [
            .entry(entry("a:0", .text("a"))),
            .entry(entry("b:0", .text("b"))),
            .entry(entry("c:0", .text("c")))
        ])
        view.restoreAnchor()
        #expect(view.lastRestoredAnchorRowID == "b:0")
        #expect(view.index(ofRowID: "b:0") == 1)
    }

    private func postBoundsChange(_ view: ConversationTimelineView) {
        guard let scrollView = view.subviews.compactMap({ $0 as? NSScrollView }).first else {
            Issue.record("missing timeline scroll view")
            return
        }
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    @Test func olderPagingOwnsCompletionRetryAndSelectionFences() async {
        let view = ConversationTimelineView(frame: .init(x: 0, y: 0, width: 700, height: 400))
        let gate = OlderPageGate()
        view.onLoadOlder = { await gate.load() }
        let rows = [ConversationRow.entry(entry("b:0", .text("b")))]
        view.apply(rows: rows, state: state(
            [entry("b:0", .text("b"))], hasOlder: true
        ))

        postBoundsChange(view)
        await gate.waitForCalls(1)
        #expect(view.olderRequested)
        view.requestOlderPageIfNeeded()
        #expect(gate.calls == 1)

        gate.complete(success: true)
        await settle { !view.olderRequested }
        // A completed page re-arms the next older page.
        view.requestOlderPageIfNeeded()
        await gate.waitForCalls(2)
        gate.complete(success: true)
        await settle { !view.olderRequested }

        // Failure re-arms ownership but suppresses an immediate top retry.
        view.requestOlderPageIfNeeded()
        await gate.waitForCalls(3)
        gate.complete(success: false)
        await settle { !view.olderRequested }
        #expect(view.olderRetryBlocked)
        view.requestOlderPageIfNeeded()
        #expect(gate.calls == 3)
        view.viewportMovedAwayFromTop()
        view.requestOlderPageIfNeeded()
        await gate.waitForCalls(4)
        gate.complete(success: true)
        await settle { !view.olderRequested }

        // Selection change cancels/fences the active read and starts a new lifetime.
        view.requestOlderPageIfNeeded()
        await gate.waitForCalls(5)
        #expect(view.olderRequested)
        view.apply(rows: rows, state: state(
            [entry("b:0", .text("b"))], hasOlder: true,
            session: HarnessSessionID("ses_other")
        ))
        #expect(!view.olderRequested)
        view.requestOlderPageIfNeeded()
        await gate.waitForCalls(6)

        gate.complete(success: true) // stale completion from the old selection
        await Task.yield()
        #expect(view.olderRequested)
        #expect(gate.calls == 6)
        gate.complete(success: true)
        await settle { !view.olderRequested }
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<80 {
            if condition() { return }
            await Task.yield()
        }
    }

    @Test func emptyTabShowsNewConversationPage() {
        #expect(ConversationRows.make(state([])).isEmpty)
        #expect(ConversationPageText.empty == Strings.openCodeConversationEmpty)
        #expect(!ConversationPageText.empty.isEmpty)
    }

    @Test func childSessionShowsBackControl() {
        #expect(!ConversationRows.canGoBack(state([])))
        #expect(ConversationRows.canGoBack(state([], parent: HarnessSessionID("ses_parent"))))
        #expect(ConversationPageText.back == Strings.openCodeConversationBack)
    }

    @Test func footerUsesExplicitFactsNotRunningOrAssistantCompletion() {
        let assistant = OpenCodeMessageFact(
            id: "a", kind: .assistant, created: t0, assistantCompleted: t1
        )
        let running = state(
            [entry("a:0", .text("answer"))], messages: [assistant], running: true
        )
        #expect(!ConversationRows.make(running).contains {
            if case .replyFooter = $0 { return true } else { return false }
        })
        let footer = OpenCodeReplyFooter(
            boundaryMessageID: "idle", lastEntryID: "a:0", finished: t2,
            line: emptyLine(agent: "build"), duration: 2, interrupted: false
        )
        let bounded = state(
            [entry("a:0", .text("answer"))],
            messages: [assistant, .init(id: "idle", kind: .idle, created: t2)],
            footers: [footer]
        )
        #expect(ConversationRows.make(bounded).contains(.replyFooter(footer, isLast: true)))
    }

    @Test func toolDetailShowsUnavailableDiffAndLocalLimitTruthfully() {
        let detail = OpenCodeToolDetail(
            input: #"{"filePath":"a.swift"}"#,
            content: [.text("body")], error: nil, files: nil,
            locallyLimited: true, providerCompleteness: .unknown
        )
        let lines = ConversationToolDetailText.lines(detail, display: .edit, clicked: false)
        #expect(lines.contains(Strings.openCodeDiffUnavailable))
        #expect(lines.contains(Strings.openCodeLocallyLimited))
        #expect(lines.contains(Strings.openCodeProviderCompletenessUnknown))
        let completed = OpenCodeToolDetail(
            content: [.text("body")], files: [
                .init(path: "a.swift", additions: 1, deletions: 0,
                      lines: [.init(kind: .added, text: "new")])
            ],
            locallyLimited: false, providerCompleteness: .unknown
        )
        let diffLines = ConversationToolDetailText.lines(
            completed, display: .patch, clicked: true
        )
        #expect(diffLines.contains("+ new"))
        #expect(!diffLines.contains(Strings.openCodeDiffUnavailable))
    }

    @Test func toolDetailFileReferenceDoesNotReadURI() {
        let detail = OpenCodeToolDetail(content: [
            .file(uri: "file:///private/does-not-exist/report.pdf", mime: "application/pdf",
                  name: "report.pdf")
        ])
        let lines = ConversationToolDetailText.lines(detail, display: .read, clicked: false)
        #expect(lines.contains("report.pdf"))
        #expect(lines.contains(Strings.openCodeFileReferenceNotRead))
    }
}

@MainActor
private final class OlderPageGate {
    private(set) var calls = 0
    private var continuations: [CheckedContinuation<Bool, Never>] = []

    func load() async -> Bool {
        calls += 1
        return await withCheckedContinuation { continuations.append($0) }
    }

    func waitForCalls(_ count: Int) async {
        for _ in 0..<80 where calls < count {
            await Task.yield()
        }
    }

    func complete(success: Bool) {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: success)
    }
}
#endif
