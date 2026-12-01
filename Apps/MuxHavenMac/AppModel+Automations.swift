#if os(macOS)
import AppKit
import Foundation
import MuxHavenCore
import MuxHavenHost

extension AppModel {
    /// Opens the singleton Automations window through the closure installed by the main
    /// window's content. A missing closure means no main window has been created yet.
    func openAutomations() {
        openAutomationsWindow?()
    }

    /// Navigates to the exact managed tab verified by the automation jump and
    /// raises the existing main window. The jump's terminal ID alone is not enough:
    /// a two-tab terminal can otherwise surface an unrelated pending tab. This is
    /// navigation only; it never resumes, focuses or controls the target terminal.
    func openAutomationSession(_ jump: OpenCodeAutomationJump, from reference: OpenCodeAutomationReference) async {
        cancelOpenCodeTabIntent()
        guard jump.serviceGeneration == reference.service.serviceGeneration,
              let source = session(jump.terminalID), source.process.isLive,
              let tabs = source.openCodeNativeTabs, tabs.snapshot.complete,
              tabs.snapshot.tabs.contains(where: { $0.sessionID == jump.session }) else {
            openCodeTabActionError = Strings.openCodeTabsUnavailable
            return
        }
        showWindow?()
        route = .session(jump.terminalID)
        let intent = UUID()
        automationJumpIntent = intent
        defer { if automationJumpIntent == intent { automationJumpIntent = nil } }
        // A conversation surface needs its owning runtime capability before the
        // validated tab operation. The route change owns that refresh; wait for
        // it instead of issuing a competing request, then recheck the exact tab.
        await waitForSelectedRuntimeInfo()
        guard !Task.isCancelled, automationJumpIntent == intent else { return }
        // The registry, not a terminal's startup directory, knows the exact
        // root folder of a native tab. Re-read it on the original service.
        let response = await HostAutomationsProvider(appModel: self).perform(.item(reference))
        guard !Task.isCancelled, automationJumpIntent == intent else { return }
        guard route == .session(jump.terminalID),
              let owner = terminalRuntimeInfo[jump.terminalID],
              owner.hostID == reference.service.hostID, owner.generation == reference.service.hostGeneration,
              case .item(let row) = response, row.automationID == reference.automationID,
              row.creatorJump == jump || row.recipientJump == jump,
              let current = session(jump.terminalID), current.process.isLive,
              current.recordID == source.recordID, current.surface == source.surface,
              let currentTabs = current.openCodeNativeTabs, currentTabs.snapshot.complete,
              currentTabs.bridgeID == tabs.bridgeID,
              currentTabs.snapshot.layoutGeneration == tabs.snapshot.layoutGeneration,
              currentTabs.snapshot.route == tabs.snapshot.route,
              currentTabs.snapshot.tabs.contains(where: { $0.sessionID == jump.session }) else {
            openCodeTabActionError = Strings.openCodeTabTargetChanged
            return
        }
        performOpenCodeTabOperation(jump.terminalID, operation: .select(jump.session))
        if showWindow != nil { NSApp.activate(ignoringOtherApps: true) }
    }

    /// Opens a new native OpenCode conversation in a saved folder and seeds an unsent
    /// `/automation` draft. When a service is supplied, the Host must create the
    /// conversation on that exact service generation or fail rather than borrow
    /// another running service. Conversation creation remains Host-owned; no session
    /// or binding is fabricated here.
    func openAutomationDraft(in directory: String,
                             service: OpenCodeAutomationService? = nil) async {
        guard !automationDraftInProgress else { return }
        guard !updatingBackgroundHost else {
            automationDraftProblem = Strings.hostUpdating
            return
        }
        let path = (directory as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            automationDraftProblem = Strings.useFullPath
            return
        }
        automationDraftInProgress = true
        automationDraftProblem = nil
        defer { automationDraftInProgress = false }
        do {
            let created: TerminalSession
            if let service {
                let response = await HostAutomationsProvider(appModel: self).perform(.catalogue(.directory(path)))
                guard !Task.isCancelled else { return }
                guard !updatingBackgroundHost else { automationDraftProblem = Strings.hostUpdating; return }
                let evidence = AutomationsModel.folderEvidence(response, service: service, directory: path)
                guard evidence.gate.isEnabled, evidence.command == true else {
                    automationDraftProblem = evidence.gate.authoringMessage ?? Strings.automationCommandUnavailable
                    return
                }
                created = try await host.createPinnedAutomationDraft(in: path, service: service, operationID: UUID())
            } else {
                guard await host.runtimeInfo()?.supportsConversation == true else {
                    automationDraftProblem = Strings.automationNativeUnavailable
                    return
                }
                try Task.checkCancellation()
                created = try await host.createConversation(.init(workingDirectory: path))
            }
            guard !Task.isCancelled else {
                try? await host.terminate(created.id)
                return
            }
            conversationModel(for: created.id).draft = Self.automationDraftCommand
            adopt(created, launchedIn: path)
            showWindow?()
            if showWindow != nil { NSApp.activate(ignoringOtherApps: true) }
        } catch {
            guard !(error is CancellationError) else { return }
            automationDraftProblem = Self.automationDraftFailure(error)
        }
    }

    static let automationDraftCommand = "/automation "

    private static func automationDraftFailure(_ error: Error) -> String {
        guard let error = error as? TerminalHostError,
              case .launchFailed(let reason) = error else { return Strings.automationNativeUnavailable }
        return OpenCodeLaunchIssue(rawValue: reason).map(Strings.openCodeLaunchIssue)
            ?? Strings.automationNativeUnavailable
    }
}
#endif
