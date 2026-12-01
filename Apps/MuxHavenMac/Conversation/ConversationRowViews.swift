#if os(macOS)
import Foundation
import MuxHavenCore

enum ConversationGroupKind: String, Equatable, Sendable {
    case exploration, thoughts, instructions
}

struct ConversationGroup: Equatable, Identifiable, Sendable {
    struct ExplorationCounts: Equatable, Sendable {
        let reads: Int
        let searches: Int
        let fetches: Int
    }

    let id: String
    let kind: ConversationGroupKind
    let members: [OpenCodeConversationEntry]
    let completed: Bool

    var explorationCounts: ExplorationCounts {
        var reads = 0
        var searches = 0
        var fetches = 0
        for member in members {
            guard case .tool(let tool) = member.kind else { continue }
            switch tool.display {
            case .read: reads += 1
            case .grep, .glob, .websearch: searches += 1
            case .webfetch: fetches += 1
            default: break
            }
        }
        return ExplorationCounts(reads: reads, searches: searches, fetches: fetches)
    }

    /// The TUI takes each collapsed thought title from the latest reasoning text whose
    /// leading line is `**…**`; a later untitled thought keeps the previous title.
    var thoughtTitle: String? {
        for member in members.reversed() {
            guard case .reasoning(let text) = member.kind,
                  let title = Self.leadingTitle(text) else { continue }
            return title
        }
        return nil
    }

    var thoughtStepCount: Int { members.count }

    /// Only provider reasoning timestamps contribute; a missing start or completion is
    /// unknown and is not replaced with the message clock.
    var thoughtDuration: TimeInterval? {
        var total: TimeInterval = 0
        var found = false
        for member in members {
            guard case .reasoning = member.kind,
                  let start = member.created,
                  let end = member.reasoningCompleted else { continue }
            found = true
            total += max(0, end.timeIntervalSince(start))
        }
        return found ? total : nil
    }

    var instructionFileCount: Int {
        var paths: Set<String> = []
        for member in members {
            guard case .notice(let notice) = member.kind,
                  let values = notice.instructionPaths else { continue }
            paths.formUnion(values)
        }
        return paths.count
    }

    private static func leadingTitle(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = value.range(
            of: #"^\*\*([^*\n]+)\*\*"#, options: .regularExpression
        ) else { return nil }
        let heading = String(value[match].dropFirst(2).dropLast(2))
            .trimmingCharacters(in: .whitespaces)
        return heading.isEmpty ? nil : heading
    }
}

enum ConversationRow: Identifiable, Equatable {
    case entry(OpenCodeConversationEntry)
    case compactionQueued(id: String)
    case runningTurn(OpenCodeRunningTurn)
    case group(ConversationGroup)
    case replyFooter(OpenCodeReplyFooter, isLast: Bool)

    var id: String {
        switch self {
        case .entry(let entry): entry.id
        case .compactionQueued(let id): "compaction-queued:\(id)"
        case .runningTurn: "running-turn"
        case .group(let group): group.id
        case .replyFooter(let footer, _): "reply-footer:\(footer.boundaryMessageID)"
        }
    }
}

enum ConversationRows {
    static func make(_ state: OpenCodeConversationState) -> [ConversationRow] {
        var base: [ConversationRow] = []
        var index = 0
        while index < state.entries.count {
            let entry = state.entries[index]
            guard let kind = groupKind(entry) else {
                base.append(.entry(entry))
                index += 1
                continue
            }
            var run: [OpenCodeConversationEntry] = []
            var next = index
            while next < state.entries.count, groupKind(state.entries[next]) == kind {
                run.append(state.entries[next])
                next += 1
            }
            let blocked = run.filter { isPermissionBlocked($0, state: state) }
            let members = run.filter { !isPermissionBlocked($0, state: state) }
            if !members.isEmpty {
                base.append(.group(ConversationGroup(
                    id: members[0].id,
                    kind: kind,
                    members: members,
                    completed: completed(members, kind: kind)
                )))
            }
            base.append(contentsOf: blocked.map(ConversationRow.entry))
            index = next
        }

        var rows: [ConversationRow] = []
        for row in base {
            rows.append(row)
            for (footerIndex, footer) in state.replyFooters.enumerated()
            where rowContains(row, entryID: footer.lastEntryID) {
                rows.append(.replyFooter(
                    footer, isLast: footerIndex == state.replyFooters.count - 1
                ))
            }
        }
        if let turn = state.currentTurn {
            rows.append(.runningTurn(turn))
        }
        if let pending = state.pendingCompactionID {
            rows.append(.compactionQueued(id: pending))
        }
        return rows
    }

    static func canGoBack(_ state: OpenCodeConversationState) -> Bool {
        state.parent != nil
    }

    private static func groupKind(_ entry: OpenCodeConversationEntry) -> ConversationGroupKind? {
        switch entry.kind {
        case .tool(let tool):
            switch tool.display {
            case .read, .glob, .grep, .webfetch, .websearch: return .exploration
            default: return nil
            }
        case .reasoning(let text):
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil : .thoughts
        case .notice(let notice):
            guard let paths = notice.instructionPaths, !paths.isEmpty else { return nil }
            return .instructions
        default:
            return nil
        }
    }

    private static func isPermissionBlocked(
        _ entry: OpenCodeConversationEntry, state: OpenCodeConversationState
    ) -> Bool {
        guard case .tool(let tool) = entry.kind else { return false }
        return state.bottom.permission?.toolID == tool.toolID
    }

    private static func completed(
        _ members: [OpenCodeConversationEntry], kind: ConversationGroupKind
    ) -> Bool {
        switch kind {
        case .exploration:
            return members.allSatisfy { member in
                guard case .tool(let tool) = member.kind else { return false }
                switch tool.state {
                case .completed, .failed, .denied: return true
                case .streaming, .running: return false
                }
            }
        case .thoughts:
            return members.allSatisfy { $0.reasoningCompleted != nil }
        case .instructions:
            return true
        }
    }

    private static func rowContains(_ row: ConversationRow, entryID: String) -> Bool {
        switch row {
        case .entry(let entry): entry.id == entryID
        case .group(let group): group.members.contains { $0.id == entryID }
        default: false
        }
    }
}

/// Per-session expansion state. The model owns one store; closing a page keeps it.
struct ConversationExpansionStore: Equatable {
    private var sessions: [String: Set<String>] = [:]

    func isExpanded(_ id: String, session: String?) -> Bool {
        sessions[key(session)]?.contains(id) == true
    }

    mutating func toggle(_ id: String, session: String?) {
        let key = key(session)
        if sessions[key]?.contains(id) == true {
            sessions[key]?.remove(id)
        } else {
            sessions[key, default: []].insert(id)
        }
    }

    mutating func removeSession(_ session: String?) {
        sessions.removeValue(forKey: key(session))
    }

    private func key(_ session: String?) -> String { session ?? "" }
}

enum ConversationToolLayout: Equatable {
    case singleLine, block, generic

    static func forTool(_ tool: OpenCodeToolSummary) -> ConversationToolLayout {
        switch tool.display {
        case .read, .glob, .grep, .webfetch, .websearch, .skill, .subagent, .execute:
            return .singleLine
        case .shell, .write, .edit, .patch:
            return .block
        case .todowrite, .question:
            return tool.state == .completed ? .block : .singleLine
        case .generic:
            return .generic
        }
    }
}

enum ConversationToolStyle: Equatable {
    case normal, running, failed, denied

    var isRunning: Bool { self == .running }
}

enum ConversationToolText {
    static func style(_ tool: OpenCodeToolSummary) -> ConversationToolStyle {
        switch tool.state {
        case .failed: .failed
        case .denied: .denied
        case .streaming, .running: .running
        case .completed: .normal
        }
    }

    static func isMutedStrikethrough(_ tool: OpenCodeToolSummary) -> Bool {
        tool.state == .denied
    }

    static func row(_ tool: OpenCodeToolSummary, detail: OpenCodeToolDetail?) -> String {
        let verb = verb(tool)
        var value = tool.summary.isEmpty ? verb : "\(verb) \(tool.summary)"
        if tool.state == .streaming || tool.state == .running {
            value += "…"
        }
        if tool.state == .failed, let error = detail?.error, !error.isEmpty {
            value += "\n\(error)"
        }
        return value
    }

    static func verb(_ tool: OpenCodeToolSummary) -> String {
        switch tool.display {
        case .read: "Read"
        case .glob: "Glob"
        case .grep: "Grep"
        case .webfetch: "Fetch"
        case .websearch: "Search"
        case .skill: "Skill"
        case .execute: "Run"
        case .subagent: "Subagent"
        case .shell: "Shell"
        case .write: "Write"
        case .edit: "Edit"
        case .patch: "Patch"
        case .todowrite: Strings.openCodeTodos
        case .question: "Question"
        case .generic: titlecase(tool.name)
        }
    }

    private static func titlecase(_ value: String) -> String {
        guard let first = value.first else { return value }
        return first.uppercased() + String(value.dropFirst())
    }
}

enum ConversationGroupText {
    static func exploration(_ group: ConversationGroup, completed: Bool) -> String {
        let counts = group.explorationCounts
        var parts: [String] = []
        if counts.reads > 0 {
            parts.append(counts.reads == 1
                ? Strings.openCodeReadOne
                : String(format: Strings.openCodeReads, counts.reads))
        }
        if counts.searches > 0 {
            parts.append(counts.searches == 1
                ? Strings.openCodeSearchOne
                : String(format: Strings.openCodeSearches, counts.searches))
        }
        if counts.fetches > 0 {
            parts.append(counts.fetches == 1
                ? Strings.openCodeFetchOne
                : String(format: Strings.openCodeFetches, counts.fetches))
        }
        let list = parts.joined(separator: ", ")
        return String(
            format: completed ? Strings.openCodeExplored : Strings.openCodeExploring, list
        )
    }

    static func thoughts(_ group: ConversationGroup) -> String {
        var value = group.completed ? Strings.openCodeThought : Strings.openCodeThinking
        if let title = group.thoughtTitle {
            value += ": \(title)"
        }
        if group.completed {
            if group.thoughtStepCount > 1 {
                value += " · \(String(format: Strings.openCodeSteps, group.thoughtStepCount))"
            }
            if let duration = group.thoughtDuration {
                value += " · \(ConversationDuration.text(duration))"
            }
        }
        return value
    }

    static func instructions(_ group: ConversationGroup) -> String {
        String(format: Strings.openCodeInstructionsFiles, group.instructionFileCount)
    }
}

enum ConversationSubagentText {
    static func row(_ row: OpenCodeSubagentRow) -> String {
        let agent = actor(row)
        let description = row.description ?? ""
        let model = row.model.map { " · \($0)" } ?? ""
        switch row.state {
        case .running, .streaming:
            if row.continued {
                return "↳ \(Strings.openCodeContinueSubagent) — \(description)\(model)"
            }
            return "\(agent) \(Strings.openCodeSubagent) — \(description)\(model)"
        case .completed:
            return "✓ \(agent) \(Strings.openCodeFinished) · \(description)"
        case .failed:
            return "! \(agent) \(Strings.openCodeFailed) · \(description)"
        case .denied:
            return "✓ \(agent) \(Strings.openCodeFinished) · \(description)"
        }
    }

    static func badge(_ row: OpenCodeSubagentRow) -> String? {
        row.background ? Strings.openCodeBackground : nil
    }

    static func opensChild(_ row: OpenCodeSubagentRow) -> Bool {
        row.sessionID != nil && row.state != .denied
    }

    private static func actor(_ row: OpenCodeSubagentRow) -> String {
        guard let agent = row.agent, !agent.isEmpty else { return Strings.openCodeSubagent }
        guard let first = agent.first else { return agent }
        return first.uppercased() + String(agent.dropFirst())
    }
}

enum ConversationCompletionText {
    static func row(_ completion: OpenCodeBackgroundCompletion) -> String {
        let actor: String
        if completion.source == .shell {
            actor = "Shell"
        } else {
            let agent = completion.agent.flatMap { $0.isEmpty ? nil : $0 } ?? Strings.openCodeSubagent
            actor = agent.first.map { $0.uppercased() + String(agent.dropFirst()) } ?? agent
        }
        let status: String
        switch completion.state {
        case .completed: status = Strings.openCodeFinished
        case .failed: status = Strings.openCodeFailed
        case .cancelled: status = Strings.openCodeCancelled
        case .other(let value): status = value.isEmpty ? Strings.openCodeFinished : value
        }
        let icon = completion.state == .completed ? "↳" : "!"
        return "\(icon) \(actor) \(status) · \(completion.description)"
    }

    static func opensChild(_ completion: OpenCodeBackgroundCompletion) -> Bool {
        completion.source == .subagent && completion.childSessionID != nil
    }
}

enum ConversationNoticeTone: Equatable {
    case error, warning, muted, info
}

struct ConversationNoticePresentation: Equatable {
    let text: String
    let tone: ConversationNoticeTone
}

enum ConversationNoticeText {
    static func presentation(
        _ notice: OpenCodeConversationNotice, now: Date
    ) -> ConversationNoticePresentation {
        switch notice.kind {
        case .error:
            return .init(text: "Error: \(notice.text)", tone: .error)
        case .retry:
            guard let retry = notice.retry else {
                return .init(text: notice.text, tone: .warning)
            }
            let seconds = max(0, Int(ceil(retry.at.timeIntervalSince(now))))
            let lead = seconds > 0
                ? String(format: Strings.openCodeRetryingIn, seconds)
                : Strings.openCodeRetryDue
            return .init(
                text: "\(lead) · \(String(format: Strings.openCodeRetryAttempt, retry.attempt)) · \(notice.text)",
                tone: .warning
            )
        case .freeLimit:
            let reset = notice.resetAt.map { DateFormatter.localizedString(
                from: $0, dateStyle: .none, timeStyle: .short
            ) } ?? ""
            return .init(
                text: reset.isEmpty
                    ? Strings.openCodeFreeLimit
                    : "\(Strings.openCodeFreeLimit) · \(reset)",
                tone: .error
            )
        case .compaction:
            return .init(text: notice.text, tone: .muted)
        case .info:
            return .init(text: "◈ \(notice.text)", tone: .muted)
        case .agentSwitched:
            return .init(text: "\(Strings.openCodeSwitchedAgent) \(notice.text)", tone: .muted)
        case .modelSwitched:
            return .init(text: "\(Strings.openCodeSwitchedModel) \(notice.text)", tone: .muted)
        case .moved:
            return .init(text: "↳ \(Strings.openCodeMovedTo) \(notice.text)", tone: .muted)
        }
    }
}

struct ConversationCompactionPresentation: Equatable {
    let title: String
    let text: String
    let usage: String?
    let failed: Bool
    let cancelled: Bool
    let running: Bool
}

enum ConversationCompactionText {
    static func presentation(
        entry: OpenCodeConversationEntry,
        messages: [OpenCodeMessageFact]
    ) -> ConversationCompactionPresentation? {
        guard case .notice(let notice) = entry.kind, notice.kind == .compaction else {
            return nil
        }
        guard let fact = messages.first(where: { $0.id == entry.messageID }),
              let compaction = fact.compaction else {
            return nil
        }
        switch compaction {
        case .running(let summary):
            return .init(
                title: Strings.openCodeCompaction, text: summary, usage: nil,
                failed: false, cancelled: false, running: true
            )
        case .completed(let summary, let native):
            let usage = fact.compactionTokens.map {
                String(format: Strings.openCodeCompactionUsage, $0.input, $0.output)
            }
            return .init(
                title: native ? Strings.openCodeProviderCompaction : Strings.openCodeCompaction,
                text: summary, usage: usage, failed: false, cancelled: false, running: false
            )
        case .failed(let error):
            return .init(
                title: Strings.openCodeCompaction, text: error, usage: nil,
                failed: true, cancelled: false, running: false
            )
        case .cancelled:
            return .init(
                title: Strings.openCodeCompaction, text: "", usage: nil,
                failed: false, cancelled: true, running: false
            )
        }
    }
}

enum ConversationTurnText {
    static func line(
        _ line: OpenCodeTurnLine,
        options: OpenCodeConversationOptions,
        duration: TimeInterval?,
        speed: Double?
    ) -> String {
        var segments: [String] = []
        if let agent = line.agent, !agent.isEmpty {
            segments.append(agent.first.map { $0.uppercased() + String(agent.dropFirst()) } ?? agent)
        }
        if let providerID = line.providerID, !providerID.isEmpty {
            let model = modelOption(line, options: options)
            segments.append(model?.providerName ?? providerID)
        }
        if let modelID = line.modelID, !modelID.isEmpty {
            segments.append(modelOption(line, options: options)?.name ?? modelID)
        }
        if let variant = line.variant, !variant.isEmpty {
            segments.append(variant)
        }
        if let duration, duration > 0 {
            segments.append(ConversationDuration.text(duration))
        }
        if let speed, speed.isFinite, speed > 0 {
            segments.append(String(
                format: "%.1f tok/s", locale: Locale(identifier: "en_US_POSIX"), speed
            ))
        }
        return segments.joined(separator: " · ")
    }

    static func footer(
        _ footer: OpenCodeReplyFooter, options: OpenCodeConversationOptions
    ) -> String {
        var value = line(
            footer.line, options: options, duration: footer.duration,
            speed: footer.line.tokensPerSecond
        )
        if footer.interrupted {
            value += value.isEmpty
                ? Strings.openCodeInterrupted
                : " · \(Strings.openCodeInterrupted)"
        }
        return value
    }

    static func running(
        _ turn: OpenCodeRunningTurn,
        options: OpenCodeConversationOptions,
        now: Date
    ) -> String {
        var segments: [String] = []
        let values = line(turn.line, options: options, duration: nil, speed: nil)
        if !values.isEmpty { segments.append(values) }
        if let startedAt = turn.startedAt {
            segments.append(ConversationDuration.text(max(0, now.timeIntervalSince(startedAt))))
        }
        return segments.joined(separator: " · ")
    }

    private static func modelOption(
        _ line: OpenCodeTurnLine, options: OpenCodeConversationOptions
    ) -> OpenCodeModelOption? {
        guard let providerID = line.providerID, let modelID = line.modelID else {
            return nil
        }
        return options.models.first {
            $0.providerID == providerID && $0.id == modelID
        }
    }
}

enum ConversationDuration {
    static func text(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes < 60 { return "\(minutes)m \(remainder)s" }
        let hours = minutes / 60
        return "\(hours)h \(minutes % 60)m"
    }
}

struct ConversationShellDisplay: Equatable {
    let command: String
    let output: String
    let hiddenLines: Int

    var lines: [String] {
        var values: [String] = []
        if !command.isEmpty { values.append(contentsOf: command.split(
            separator: "\n", omittingEmptySubsequences: false
        ).map(String.init)) }
        if !output.isEmpty { values.append(contentsOf: output.split(
            separator: "\n", omittingEmptySubsequences: false
        ).map(String.init)) }
        return values
    }

    static func collapse(
        command: String, output: String, maxLines: Int
    ) -> ConversationShellDisplay {
        let maxLines = max(2, maxLines)
        let commandLines = command.isEmpty
            ? []
            : command.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let shownCommand = Array(commandLines.prefix(min(2, maxLines)))
        var commandText = shownCommand.joined(separator: "\n")
        if commandLines.count > shownCommand.count {
            commandText += "…"
        }
        let outputLines = output.isEmpty
            ? []
            : output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !outputLines.isEmpty else {
            return .init(command: commandText, output: "", hiddenLines: 0)
        }
        let limit = max(1, maxLines - max(1, shownCommand.count) - 1)
        if outputLines.count <= limit {
            return .init(
                command: commandText, output: outputLines.joined(separator: "\n"),
                hiddenLines: 0
            )
        }
        let tailCount = max(0, limit - 1)
        let hidden = outputLines.count - tailCount
        let label = String(
            format: hidden == 1 ? Strings.openCodeEarlierLine : Strings.openCodeEarlierLines,
            hidden
        )
        let tail = tailCount == 0 ? [] : Array(outputLines.suffix(tailCount))
        let outputText = ([label] + tail).joined(separator: "\n")
        return .init(command: commandText, output: outputText, hiddenLines: hidden)
    }
}

enum ConversationDiffText {
    static func unified(_ files: [OpenCodeToolFileDiff], limit: Int) -> [String] {
        var lines: [String] = []
        for file in files {
            lines.append("@@ \(file.path) (+\(file.additions) −\(file.deletions)) @@")
            for line in file.lines {
                switch line.kind {
                case .header: lines.append(line.text)
                case .removed: lines.append("- \(line.text)")
                case .added: lines.append("+ \(line.text)")
                case .context: lines.append("  \(line.text)")
                }
            }
        }
        return limit >= 0 ? Array(lines.prefix(limit)) : lines
    }
}

enum ConversationToolDetailText {
    static func contentLines(
        _ detail: OpenCodeToolDetail, limit: Int, clicked: Bool
    ) -> [String] {
        var lines: [String] = []
        for content in detail.content {
            switch content {
            case .text(let text):
                let values = text.split(separator: "\n", omittingEmptySubsequences: false)
                lines.append(contentsOf: values.map(String.init))
            case .file(_, _, let name):
                if let name { lines.append(name) }
            }
        }
        guard !clicked, limit >= 0 else { return lines }
        return Array(lines.prefix(limit))
    }

    static func lines(
        _ detail: OpenCodeToolDetail, display: OpenCodeToolDisplay, clicked: Bool
    ) -> [String] {
        var lines: [String] = []
        if !detail.input.isEmpty {
            lines.append(detail.input)
        }
        let showsDiff = display == .edit || display == .patch
        if showsDiff {
            if let files = detail.files {
                lines.append(contentsOf: ConversationDiffText.unified(
                    files, limit: clicked ? -1 : 40
                ))
            } else {
                lines.append(Strings.openCodeDiffUnavailable)
            }
        }
        lines.append(contentsOf: contentLines(
            detail, limit: clicked ? -1 : 10, clicked: clicked
        ))
        for content in detail.content {
            if case .file = content {
                lines.append(Strings.openCodeFileReferenceNotRead)
            }
        }
        if detail.locallyLimited {
            lines.append(Strings.openCodeLocallyLimited)
        }
        if detail.providerCompleteness == .unknown {
            lines.append(Strings.openCodeProviderCompletenessUnknown)
        }
        if let error = detail.error, !error.isEmpty {
            lines.append(error)
        }
        var seen: Set<String> = []
        return lines.filter { seen.insert($0).inserted }
    }
}

enum ConversationTodoText {
    static func block(input: String) -> [String]? {
        guard let data = input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let todos = object["todos"] as? [[String: Any]] else { return nil }
        var lines = ["# \(Strings.openCodeTodos)"]
        for todo in todos {
            let content = todo["content"] as? String ?? ""
            let status = todo["status"] as? String ?? "pending"
            let marker: String
            switch status {
            case "completed": marker = "x"
            case "in_progress": marker = ">"
            default: marker = " "
            }
            lines.append("- [\(marker)] \(content)")
        }
        return lines.count > 1 ? lines : nil
    }
}

enum ConversationQuestionText {
    static func block(input: String) -> [String]? {
        guard let data = input.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let questions = object["questions"] as? [[String: Any]] else { return nil }
        let values = questions.compactMap { $0["question"] as? String }
        guard !values.isEmpty else { return nil }
        var lines = [String(format: Strings.openCodeAskedQuestions, values.count)]
        lines.append(contentsOf: values)
        return lines
    }
}

enum ConversationRowText {
    static var unknownAction: String { Strings.openCodeSwitchToTUI }
    static var unknown: String { Strings.openCodeSwitchToTUI }
}

enum ConversationPageText {
    static var empty: String { Strings.openCodeConversationEmpty }
    static var back: String { Strings.openCodeConversationBack }
}

enum ConversationReplyAction {
    static func copyText(
        _ state: OpenCodeConversationState, footer: OpenCodeReplyFooter
    ) -> String? {
        state.replyText(through: footer.boundaryMessageID)
    }

    static func forkMessageID(_ footer: OpenCodeReplyFooter) -> String? {
        footer.nextMessageID
    }
}

enum ConversationViewportSelection {
    static func detailRequests(
        rows: [ConversationRow],
        visibleRange: Range<Int>,
        expandedGroups: Set<String>,
        expandedTools: Set<String>,
        session: String?
    ) -> [ConversationToolDetailRequest] {
        var requests: [ConversationToolDetailRequest] = []
        var seen: Set<ConversationToolDetailRequest> = []
        let lower = max(rows.startIndex, visibleRange.lowerBound)
        let upper = min(rows.endIndex, visibleRange.upperBound)
        guard lower < upper else { return [] }
        for index in lower..<upper {
            let row = rows[index]
            switch row {
            case .entry(let entry):
                append(
                    entry: entry, expandedTools: expandedTools,
                    requests: &requests, seen: &seen
                )
            case .group(let group):
                guard expandedGroups.contains(group.id) else { continue }
                for member in group.members {
                    append(
                        entry: member, expandedTools: expandedTools,
                        requests: &requests, seen: &seen
                    )
                }
            default:
                continue
            }
        }
        return requests
    }

    private static func append(
        entry: OpenCodeConversationEntry,
        expandedTools: Set<String>,
        requests: inout [ConversationToolDetailRequest],
        seen: inout Set<ConversationToolDetailRequest>
    ) {
        guard case .tool(let tool) = entry.kind else { return }
        switch ConversationToolLayout.forTool(tool) {
        case .singleLine:
            return
        case .generic:
            guard expandedTools.contains(entry.id) else { return }
        case .block:
            break
        }
        let request = ConversationToolDetailRequest(
            rowID: entry.id, messageID: entry.messageID, toolID: tool.toolID
        )
        if seen.insert(request).inserted {
            requests.append(request)
        }
    }
}
#endif
