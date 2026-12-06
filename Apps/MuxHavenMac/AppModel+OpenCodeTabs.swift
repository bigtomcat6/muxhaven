#if os(macOS)
import Foundation
import MuxHavenCore
import MuxHavenHost

struct OpenCodeTabsRendered: Equatable {
    let bridgeID: UUID
    let generation: UInt64
    let sequence: UInt64
}
struct OpenCodeTabsAcknowledgement: Equatable {
    let attachmentID: UUID
    let rendered: OpenCodeTabsRendered
}

enum OpenCodeTabsAttachmentEvent: Sendable {
    case began(UUID)
    case synchronized(owner: UUID, attachment: UUID, controlling: Bool)
    case control(owner: UUID, attachment: UUID, controlling: Bool)
    case lost(UUID)
}

enum SidebarSelectionSource { case pointer, keyboard, programmatic }

struct OpenCodeTabIntent: Sendable {
    let id: UUID
    let terminalID: TerminalSessionID
    let bridgeID: UUID
    let generation: UInt64
    let operation: OpenCodeTabOperation
    var attachmentID: UUID?
}

struct OpenCodeAttentionDetail: Identifiable {
    let target: OpenCodeAttentionTarget
    let title: String
    let navigationAvailable: Bool
    var id: OpenCodeAttentionKey { target.key }
    var owner: HarnessSessionID { target.key.sessionID }
    var kind: String { target.key.kind == .permission ? Strings.openCodePendingPermission : Strings.openCodePendingForm }
}

extension AppModel {
    func openCodeAttentionDetails(_ session: TerminalSession) -> [OpenCodeAttentionDetail] {
        guard let state = session.openCodeAttention else { return [] }
        return state.targets.sorted {
            $0.firstObservedAt == $1.firstObservedAt ? $0.admissionOrder < $1.admissionOrder : $0.firstObservedAt < $1.firstObservedAt
        }.map { target in
            let tab = session.openCodeNativeTabs.flatMap { tabs in
                tabs.bridgeID == state.bridgeID ? tabs.snapshot.tabs.first { $0.sessionID == target.rootSessionID } : nil
            }
            return OpenCodeAttentionDetail(target: target, title: tab.map(OpenCodeNativeTabStrip.title) ?? Strings.openCodeUntitled,
                navigationAvailable: state.complete && state.navigationAvailable)
        }
    }

    func openCodeTabStripState(_ id: TerminalSessionID) -> OpenCodeNativeTabsState? {
        _ = openCodeTabsAttachmentRevision
        // A native conversation owns its own tab strip and never hides a TUI tab bar, so
        // it is independent of the temporarily disabled TUI takeover preference. A PTY
        // still needs the takeover gate; without readiness reports the Host keeps
        // OpenCode's own bar, and this app must not show a competing strip.
        guard route == .session(id), windowIsVisible, let session = session(id), session.process.isLive else { return nil }
        let conversationStrip = session.surface == .conversation
            && terminalRuntimeInfo[id]?.supportsConversation == true
        let tuiStrip = session.surface != .conversation
            && openCodeTabTakeoverAvailable && preferences.openCodeNativeTabs
        guard conversationStrip || tuiStrip,
              let state = session.openCodeNativeTabs, state.controlsAvailable, state.snapshot.complete,
              state.snapshot.enabled, state.snapshot.route != .other,
              session.surface == .conversation || state.presentation != .native,
              session.surface == .conversation || state.presentation != .external || openCodeTabsAttachments[id] != nil else { return nil }
        return state
    }
    func reportOpenCodeTabsAttachmentEvent(_ id: TerminalSessionID, event: OpenCodeTabsAttachmentEvent) {
        switch event {
        case .began(let owner):
            guard openCodeTabsAttachmentOwners[id] != owner else { return }
            openCodeTabsAttachmentOwners[id] = owner
            withdrawOpenCodeTabs(id); openCodeTabsAttachments[id] = nil; openCodeTabsControlGrants[id] = nil
            publishOpenCodeTabsAttachmentChange()
            queueOpenCodeTabsControl(id, owner: owner, attachment: nil, controlling: false)
            if openCodeTabIntent?.terminalID == id, openCodeTabIntent?.attachmentID != nil { cancelOpenCodeTabIntent() }
        case .synchronized(let owner, let attachment, let controlling):
            guard openCodeTabsAttachmentOwners[id] == owner else { return }
            reportOpenCodeTabsAttachment(id, attachmentID: attachment)
            setOpenCodeTabsControl(id, attachmentID: attachment, controlling: controlling)
            queueOpenCodeTabsControl(id, owner: owner, attachment: attachment, controlling: controlling)
        case .control(let owner, let attachment, let controlling):
            guard openCodeTabsAttachmentOwners[id] == owner else { return }
            setOpenCodeTabsControl(id, attachmentID: attachment, controlling: controlling)
            queueOpenCodeTabsControl(id, owner: owner, attachment: attachment, controlling: controlling)
        case .lost(let owner):
            guard openCodeTabsAttachmentOwners[id] == owner else { return }
            controlGenerations[id] = (controlGenerations[id] ?? 0) + 1
            reportOpenCodeTabsAttachment(id, attachmentID: nil)
        }
    }

    private func publishOpenCodeTabsAttachmentChange() {
        // Representable lifecycle callbacks can run inside a SwiftUI update. Keep identity
        // checks immediate, and publish visibility on the next main-queue turn.
        DispatchQueue.main.async { [weak self] in self?.openCodeTabsAttachmentRevision &+= 1 }
    }

    private func queueOpenCodeTabsControl(_ id: TerminalSessionID, owner: UUID, attachment: UUID?, controlling: Bool) {
        let revision = (controlGenerations[id] ?? 0) + 1
        controlGenerations[id] = revision
        Task { [weak self] in
            guard let self, openCodeTabsAttachmentOwners[id] == owner, controlGenerations[id] == revision,
                  attachment.map({ openCodeTabsAttachments[id] == $0 }) ?? true else { return }
            await reportControl(id, controlling: controlling, attachmentID: attachment)
        }
    }

    func reportOpenCodeTabsAttachment(_ id: TerminalSessionID, attachmentID: UUID?) {
        if attachmentID == nil, openCodeTabIntent?.terminalID == id { cancelOpenCodeTabIntent() }
        guard openCodeTabsAttachments[id] != attachmentID else { return }
        openCodeTabsControlGrants[id] = nil
        if let bound = openCodeTabIntent?.attachmentID, openCodeTabIntent?.terminalID == id, bound != attachmentID { cancelOpenCodeTabIntent() }
        let firstAttachment = openCodeTabsAttachments[id] == nil
        let mounted = openCodeTabsRendered[id]
        withdrawOpenCodeTabs(id)
        openCodeTabsAttachments[id] = attachmentID
        publishOpenCodeTabsAttachmentChange()
        if attachmentID != nil { reconcileAgentApprovalNavigation() }
        // A mounted candidate can precede its first canonical frame. A disconnect clears
        // mounted readiness, so reconnection cannot inherit an earlier ready bit.
        if attachmentID != nil, firstAttachment, let mounted {
            reportOpenCodeTabsRendered(id, bridgeID: mounted.bridgeID, layoutGeneration: mounted.generation,
                reportSequence: mounted.sequence, ready: true)
        }
        resumeOpenCodeTabIntent()
    }
    func reportOpenCodeTabsRendered(_ id: TerminalSessionID, bridgeID: UUID, layoutGeneration: UInt64, reportSequence: UInt64, ready: Bool) {
        // A native conversation has no TUI tab bar to hide. Its revision-1 conversation
        // attachment authorizes tab commands directly, so the toolbar strip must not
        // enter the TUI presentation-readiness protocol.
        if session(id)?.surface == .conversation { return }
        let rendered = OpenCodeTabsRendered(bridgeID: bridgeID, generation: layoutGeneration, sequence: reportSequence)
        if !ready {
            guard openCodeTabsRendered[id] == rendered else { return }
            withdrawOpenCodeTabs(id); return
        }
        guard let state = openCodeTabStripState(id), state.bridgeID == bridgeID,
              state.snapshot.layoutGeneration == layoutGeneration, state.reportSequence == reportSequence else { return }
        openCodeTabsRendered[id] = rendered
        guard let attachment = openCodeTabsAttachments[id] else { return }
        let acknowledgement = OpenCodeTabsAcknowledgement(attachmentID: attachment, rendered: rendered)
        guard openCodeTabsAcknowledged[id] != acknowledgement else { return }
        openCodeTabsAcknowledged[id] = acknowledgement
        enqueueTabsReadiness(id, acknowledgement, ready: true)
    }
    func withdrawOpenCodeTabs(_ id: TerminalSessionID) {
        openCodeTabsRendered.removeValue(forKey: id)
        guard let acknowledgement = openCodeTabsAcknowledged.removeValue(forKey: id) else { return }
        enqueueTabsReadiness(id, acknowledgement, ready: false)
    }
    func reconcileOpenCodeTabsPresentation() {
        for id in Array(openCodeTabsAcknowledged.keys) where openCodeTabStripState(id) == nil { withdrawOpenCodeTabs(id) }
    }
    func openCodeTabsRouteChanged(from previous: Route) {
        if previous != route {
            if case .session(let id) = previous { withdrawOpenCodeTabs(id) }
            cancelOpenCodeTabIntent()
        }
    }
    /// Saved immediately for TUI takeover only. Withdrawal leaves the revision-1 attachment
    /// in place, so attention navigation and tab commands still work while OpenCode keeps its
    /// own tab bar. Native conversation tabs are always available and do not read this value.
    func setOpenCodeNativeTabs(_ enabled: Bool) {
        updatePreferences { $0.openCodeNativeTabs = enabled }
        if !enabled { openCodeTabsPresentationProblem = nil }
        reconcileOpenCodeTabsPresentation()
    }
    private func enqueueTabsReadiness(_ id: TerminalSessionID, _ acknowledgement: OpenCodeTabsAcknowledgement, ready: Bool) {
        let previous = openCodeTabsReadinessTasks[id], token = UUID()
        openCodeTabsReadinessTokens[id] = token
        openCodeTabsReadinessTasks[id] = Task { [weak self, host] in
            // Preserve true/withdraw ordering when a route changes during a Host call.
            await previous?.value
            guard let self else { return }
            if ready, openCodeTabsAcknowledged[id] != acknowledgement { return }
            do {
                let rendered = acknowledgement.rendered
                try await host.setOpenCodeTabsPresentation(id, attachmentID: acknowledgement.attachmentID, bridgeID: rendered.bridgeID,
                    layoutGeneration: rendered.generation, reportSequence: rendered.sequence, ready: ready)
                if ready, openCodeTabsAcknowledged[id] == acknowledgement { openCodeTabsPresentationProblem = nil }
            } catch {
                // The Host retains native presentation on failed negotiation. Keep the failure
                // visible in the model without turning a passive heartbeat into a modal alert.
                if ready, openCodeTabsAcknowledged[id] == acknowledgement { openCodeTabsPresentationProblem = Strings.openCodeTabsUnavailable }
            }
            if openCodeTabsReadinessTokens[id] == token { openCodeTabsReadinessTasks[id] = nil; openCodeTabsReadinessTokens[id] = nil }
        }
    }

    func selectSidebarRoute(_ next: Route, source: SidebarSelectionSource) {
        guard case .session(let id) = next else { route = next; return }
        guard let member = session(id) else { return }
        if source == .keyboard { open(id) }
        else {
            // Pointer selection precedes its explicit tap action; do not focus a tab twice.
            route = next
            rememberSessionSelection(member)
        }
    }

    func openAttention(_ id: TerminalSessionID, preferred: OpenCodeAttentionNavigation? = nil) {
        cancelOpenCodeTabIntent()
        route = .session(id)
        guard let attention = session(id)?.openCodeAttention, !attention.targets.isEmpty else { return }
        guard attention.complete, attention.navigationAvailable else { openCodeTabActionError = Strings.openCodeRequestsUnconfirmed; return }
        guard let target = preferred.flatMap({ navigation in attention.targets.first { $0.key == navigation.key } }) ?? attention.oldest else { return }
        performOpenCodeTabOperation(id, operation: .focusAttention(.init(bridgeID: attention.bridgeID,
            scopeGeneration: attention.scopeGeneration, key: target.key)))
    }

    func performOpenCodeTabOperation(_ id: TerminalSessionID, operation: OpenCodeTabOperation) {
        cancelOpenCodeTabIntent()
        guard route == .session(id), let state = session(id)?.openCodeNativeTabs, state.controlsAvailable, state.snapshot.complete,
              session(id)?.surface != .conversation || terminalRuntimeInfo[id]?.supportsConversation == true,
              state.snapshot.route != .other, session(id)?.process.isLive == true else {
            openCodeTabActionError = Strings.openCodeTabsUnavailable; return
        }
        guard tabOperationIsCurrent(operation, in: id) else { openCodeTabActionError = Strings.openCodeTabTargetChanged; return }
        openCodeTabIntent = OpenCodeTabIntent(id: UUID(), terminalID: id, bridgeID: state.bridgeID,
            generation: state.snapshot.layoutGeneration, operation: operation, attachmentID: openCodeTabsAttachments[id])
        resumeOpenCodeTabIntent()
    }

    func setOpenCodeTabsControl(_ id: TerminalSessionID, attachmentID: UUID, controlling: Bool) {
        guard openCodeTabsAttachments[id] == attachmentID else { return }
        openCodeTabsControlGrants[id] = (attachmentID, controlling)
        if !controlling, openCodeTabIntent?.terminalID == id, openCodeTabIntentTask != nil { cancelOpenCodeTabIntent() }
        else { resumeOpenCodeTabIntent() }
        reconcileAgentApprovalNavigation()
    }

    func reconcileOpenCodeTabIntent() {
        guard let intent = openCodeTabIntent else { return }
        guard route == .session(intent.terminalID), let state = session(intent.terminalID)?.openCodeNativeTabs,
              session(intent.terminalID)?.surface != .conversation || terminalRuntimeInfo[intent.terminalID]?.supportsConversation == true,
              state.bridgeID == intent.bridgeID else { cancelOpenCodeTabIntent(); return }
        // The Host confirms the expected postcondition while a command is in flight.
        // A waiting UI intent cannot silently bind a later layout/owner instead.
        if openCodeTabIntentTask == nil,
           state.snapshot.layoutGeneration != intent.generation || !state.controlsAvailable || !state.snapshot.complete
            || !tabOperationIsCurrent(intent.operation, in: intent.terminalID) {
            cancelOpenCodeTabIntent(); openCodeTabActionError = Strings.openCodeTabTargetChanged
        }
    }

    func cancelOpenCodeTabIntent() {
        automationJumpIntent = nil
        if let terminal = openCodeTabIntent?.terminalID, takeControlTarget == terminal { takeControlTarget = nil }
        openCodeTabIntent = nil
        openCodeTabIntentTask?.cancel(); openCodeTabIntentTask = nil
        if openCodeTabActionError != nil { openCodeTabActionError = nil }
    }

    private func resumeOpenCodeTabIntent() {
        guard var intent = openCodeTabIntent, openCodeTabIntentTask == nil else { return }
        reconcileOpenCodeTabIntent()
        guard openCodeTabIntent?.id == intent.id, let attachment = openCodeTabsAttachments[intent.terminalID] else { return }
        if let expected = intent.attachmentID, expected != attachment { cancelOpenCodeTabIntent(); return }
        intent.attachmentID = attachment; openCodeTabIntent = intent
        guard let grant = openCodeTabsControlGrants[intent.terminalID], grant.0 == attachment else { return }
        guard grant.1 else { takeControlTarget = intent.terminalID; return }
        let request = intent
        openCodeTabIntentTask = Task { [weak self, host] in
            do {
                try await host.performOpenCodeTabOperation(request.terminalID, attachmentID: attachment, bridgeID: request.bridgeID,
                    layoutGeneration: request.generation, operation: request.operation)
                guard let self, !Task.isCancelled, openCodeTabIntent?.id == request.id,
                      route == .session(request.terminalID), openCodeTabsAttachments[request.terminalID] == attachment else { return }
                if windowIsKey {
                    if let focusOpenCodeTerminal { focusOpenCodeTerminal(request.terminalID) }
                    else { TerminalContainerView.focus(request.terminalID, owner: openCodeTabsAttachmentOwners[request.terminalID]) }
                }
                openCodeTabIntent = nil; openCodeTabIntentTask = nil
            } catch {
                guard let self, openCodeTabIntent?.id == request.id else { return }
                cancelOpenCodeTabIntent()
                switch (error as? TerminalHostError) {
                case .openCodeTabs(.staleTarget): openCodeTabActionError = Strings.openCodeTabTargetChanged
                case .openCodeTabs(.unconfirmed): openCodeTabActionError = Strings.openCodeTabUnconfirmed
                case .openCodeTabs(.readOnly): openCodeTabActionError = Strings.readOnlyTerminal
                case .openCodeTabs(.cancelled): openCodeTabActionError = Strings.cancelled
                default: openCodeTabActionError = Strings.openCodeTabsUnavailable
                }
            }
        }
    }

    private func tabOperationIsCurrent(_ operation: OpenCodeTabOperation, in id: TerminalSessionID) -> Bool {
        guard let state = session(id)?.openCodeNativeTabs else { return false }
        let tabs = state.snapshot, roots = Set(tabs.tabs.map(\.sessionID))
        switch operation {
        case .select(let root), .close(let root): return tabs.enabled && roots.contains(root)
        // Opening a tab is never offered by the GUI tab strip; the Host switch owns it.
        case .open(let root): return tabs.enabled && !roots.contains(root)
        case .move(let root, let before): return tabs.enabled && roots.contains(root) && before != root && (before.map(roots.contains) ?? true)
        case .new: return tabs.canCreate
        case .reopen: return tabs.enabled && tabs.canReopen
        case .focusAttention(let navigation):
            guard let attention = session(id)?.openCodeAttention, attention.complete, attention.navigationAvailable,
                  attention.bridgeID == navigation.bridgeID, attention.scopeGeneration == navigation.scopeGeneration else { return false }
            return attention.targets.contains { $0.key == navigation.key }
        }
    }
}
#endif
