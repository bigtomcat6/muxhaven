#if os(macOS)
import Foundation
import MuxHavenCore

extension AppModel {
    var quickSwitchOwnsFocus: Bool { quickSwitch != nil || quickSwitchDismissing != nil }

    var quickSwitchRows: [QuickSwitchRow] {
        guard let panel = quickSwitch else { return [] }
        let visible = visibleSessions
        var titles: [GroupKey: String] = [:]
        let candidates = visible.map { session in
            let entry = store.entries[session.id]
            let group = entry?.group ?? .directory(path: session.workingDirectory)
            let project = titles[group] ?? groupTitle(group)
            titles[group] = project
            let activity = session.activity
            // Working membership asks whether a turn is observed, not whether the row
            // shows a pending OpenCode request. A Claude snapshot owns its own state.
            let label = session.claudeCodeSession == nil
                ? StatusLabel.label(for: activity)
                : session.presentedStatusLabel
            let isWorking: Bool
            switch label {
            case .working, .retrying:
                isWorking = session.process.isLive && activity?.ended == false && activity?.status.isStale == false
                    && (activity?.capabilities.contains(.started) == true ||
                        (activity?.status.agent == .retrying && activity?.capabilities.contains(.retry) == true))
            default: isWorking = false
            }
            return QuickSwitchCandidate(id: session.id, recordID: sessionOrderIdentity(session),
                fields: [displayName(session), project, entry?.repository?.displayName ?? "", session.workingDirectory,
                         branch(session.id) ?? "", session.currentHarness.displayName],
                needsYou: needsYouSince(session) != nil, working: isWorking, ended: !session.process.isLive)
        }
        let candidatesByID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sessionsByID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ids = QuickSwitchMatcher.results(candidates: candidates, query: panel.query, filter: panel.filter,
                                            recentIDs: preferences.recentSessionRecords)
        var ranked: [(row: QuickSwitchRow, tier: Int, order: Int)] = ids.enumerated().compactMap { index, id in
            guard let session = sessionsByID[id], let candidate = candidatesByID[id] else { return nil }
            let status: String
            if let spec = StatusIndicatorSpec.make(label: session.presentedStatusLabel, process: session.process) {
                let text = Strings.statusText(spec.kind)
                status = spec.isStale ? Strings.staleStatus(text) : text
            } else { status = session.process.isLive ? Strings.notMonitored : Strings.ended }
            let subtitle = [candidate.fields[1], branch(id) ?? "", session.currentHarness.displayName, status]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            return (QuickSwitchRow(id: .session(id, candidate.recordID), title: displayName(session), subtitle: subtitle),
                    QuickSwitchMatcher.matchTier(fields: candidate.fields, query: panel.query) ?? 3, index)
        }
        if panel.filter == .all {
            for (index, action) in QuickSwitchAction.allCases.enumerated() {
                if action == .showChanges && !canReviewRepository { continue }
                if action == .newWorktree && !canLaunchWorktree { continue }
                if let tier = QuickSwitchMatcher.matchTier(fields: [action.title], query: panel.query) {
                    ranked.append((QuickSwitchRow(id: .action(action), title: action.title, subtitle: ""), tier, 50 + index))
                }
            }
        }
        return ranked.sorted { $0.tier == $1.tier ? $0.order < $1.order : $0.tier < $1.tier }.prefix(50).map(\.row)
    }

    @discardableResult func openQuickSwitch() -> Bool {
        guard !quickSwitchOwnsFocus, !repositoryReviewOwnsFocus, launchPanel == nil, recoveryTarget == nil, !restorePrompt,
              renameTarget == nil, endTarget == nil, takeControlTarget == nil,
              workspaceNamePrompt == nil, claimMovePrompt == nil, deleteWorkspaceTarget == nil else { return false }
        let panel = QuickSwitchModel()
        quickSwitchRestoreFocus = QuickSwitchFocusRestoration.capture(model: self)
        quickSwitch = panel
        panel.highlighted = quickSwitchRows.first?.id
        return true
    }

    func cancelQuickSwitch() {
        guard let panel = quickSwitch else { return }
        quickSwitchDismissing = panel.id
        quickSwitch = nil
    }

    @discardableResult func commitQuickSwitchSelection(_ id: TerminalSessionID, generation: UUID? = nil, recordID: UUID? = nil) -> Bool {
        guard let panel = quickSwitch, generation == nil || generation == panel.id else { return false }
        guard let current = session(id), recordID == nil || recordID == sessionOrderIdentity(current),
              quickSwitchRows.contains(where: { $0.id == .session(id, sessionOrderIdentity(current)) }) else {
            panel.resultsChanged = true
            return false
        }
        committedQuickSwitchSession = windowIsKey ? nil : .session(id, sessionOrderIdentity(current))
        cancelQuickSwitch()
        open(id)
        return true
    }

    @discardableResult func commitQuickSwitchAction(_ action: QuickSwitchAction, generation: UUID) -> Bool {
        guard quickSwitch?.id == generation, quickSwitchRows.contains(where: { $0.id == .action(action) }) else { return false }
        pendingQuickSwitchAction = action
        cancelQuickSwitch()
        return true
    }

    /// Called by the sheet's actual dismissal completion, never when an action merely requests it.
    func finishQuickSwitchDismissal() async {
        guard quickSwitchDismissing != nil else { return }
        quickSwitchRestoreFocus?()
        quickSwitchRestoreFocus = nil
        quickSwitchDismissing = nil
        let selected = committedQuickSwitchSession
        committedQuickSwitchSession = nil
        if case .session(let id, let record) = selected, route == .session(id),
           let current = session(id), sessionOrderIdentity(current) == record {
            // The sheet may have kept the parent non-key at commit. Acknowledge only this
            // explicit selection; its navigation may already be in flight at the Host.
            markShownSessionRead(committingNavigation: true)
        }
        let action = pendingQuickSwitchAction
        pendingQuickSwitchAction = nil
        guard !Task.isCancelled, launchPanel == nil, recoveryTarget == nil else { return }
        switch action {
        case .newSession: showLaunchPanel()
        case .newShell: await newShell()
        case .settings: showSettings()
        case .nextNeedsYou: openNextNeedingYou()
        case .showChanges: openRepositoryReview()
        case .newWorktree: showLaunchPanel(locationMode: .newWorktree)
        case nil: break
        }
    }

    func loadMoreQuickSwitchHistory() async {
        guard let panel = quickSwitch, moreHistory, !panel.loadingHistory else { return }
        panel.loadingHistory = true
        defer { panel.loadingHistory = false }
        await loadMoreHistory()
    }

    func reconcileQuickSwitchHighlight() {
        guard let panel = quickSwitch, let selected = panel.highlighted,
              !quickSwitchRows.contains(where: { $0.id == selected }) else { return }
        panel.highlighted = nil
        panel.resultsChanged = true
    }

    func quickSwitchQueryChanged() {
        guard let panel = quickSwitch else { return }
        panel.resultsChanged = false
        panel.highlighted = quickSwitchRows.first?.id
    }

    func handleQuickSwitchKey(_ key: QuickSwitchKey, generation: UUID) {
        guard let panel = quickSwitch, panel.id == generation else { return }
        switch key {
        case .cancel: cancelQuickSwitch()
        case .up, .down:
            let rows = quickSwitchRows
            guard !rows.isEmpty else { return }
            let index = rows.firstIndex { $0.id == panel.highlighted }
            let next = index.map { max(0, min(rows.count - 1, $0 + (key == .down ? 1 : -1))) }
                ?? (key == .down ? 0 : rows.count - 1)
            panel.highlighted = rows[next].id
        case .commit:
            guard let selected = panel.highlighted, quickSwitchRows.contains(where: { $0.id == selected }) else {
                panel.highlighted = nil; panel.resultsChanged = true
                return
            }
            switch selected {
            case .session(let id, let record): commitQuickSwitchSelection(id, generation: generation, recordID: record)
            case .action(let action): commitQuickSwitchAction(action, generation: generation)
            }
        }
    }
}
#endif
