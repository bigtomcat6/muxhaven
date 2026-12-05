import Foundation
import MuxHavenCore
#if canImport(OSLog)
import OSLog
#endif

/// Failure-only structural evidence. Never accept error descriptions or external text.
enum HostFailureDiagnostics {
    enum Role: String { case host, client }
    #if canImport(OSLog)
    private static let logger = Logger(subsystem: "org.muxhaven.local", category: "HostFailure")
    #endif

    static func line(_ cause: StaticString, operation: StaticString = #function, role: Role = .host,
                     request: UUID? = nil, connection: UUID? = nil, terminal: TerminalSessionID? = nil,
                     attachment: UUID? = nil, generation: UUID? = nil, state: TerminalProcessState? = nil,
                     stopped: Bool? = nil, synced: Bool? = nil, controlling: Bool? = nil, count: Int? = nil) -> String {
        let process: String
        switch state {
        case .running?: process = "running"
        case .exited?: process = "exited"
        case .interrupted?: process = "interrupted"
        case .starting?: process = "starting"
        case .failedToStart?: process = "failedToStart"
        case .terminating?: process = "terminating"
        case .unavailable?: process = "unavailable"
        case nil: process = "unknown"
        }
        func uuid(_ value: UUID?) -> String { value?.uuidString ?? "unknown" }
        func flag(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "unknown" }
        // Call-site literals only, additionally bounded to a single injection-safe token.
        func token(_ value: StaticString) -> String {
            String(String(describing: value).utf8.prefix(64).map {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [46, 95].contains($0) ? Character(UnicodeScalar($0)) : "_"
            })
        }
        return "muxhaven-host-failure role=\(role.rawValue) op=\(token(operation)) guard=\(token(cause)) request=\(uuid(request)) connection=\(uuid(connection)) terminal=\(uuid(terminal?.rawValue)) attachment=\(uuid(attachment)) generation=\(uuid(generation)) state=\(process) stopped=\(flag(stopped)) synced=\(flag(synced)) controlling=\(flag(controlling)) count=\(count.map { String(max(0, min($0, 1_000_000))) } ?? "unknown") "
    }

    static func record(_ cause: StaticString, operation: StaticString = #function, role: Role = .host,
                       request: UUID? = nil, connection: UUID? = nil, terminal: TerminalSessionID? = nil,
                       attachment: UUID? = nil, generation: UUID? = nil, state: TerminalProcessState? = nil,
                       stopped: Bool? = nil, synced: Bool? = nil, controlling: Bool? = nil, count: Int? = nil) {
        let message = line(cause, operation: operation, role: role, request: request, connection: connection,
                           terminal: terminal, attachment: attachment, generation: generation, state: state,
                           stopped: stopped, synced: synced, controlling: controlling, count: count)
        #if canImport(OSLog)
        // Only the whitelist above is public; system retention is finite, not a permanent archive.
        logger.error("\(message, privacy: .public)")
        #endif
        do {
            try FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
        } catch {
            // OSLog already received the record; a best-effort mirror failure must not affect the operation.
        }
    }

    static func notRunning(_ cause: StaticString, operation: StaticString = #function, role: Role = .host,
                           request: UUID? = nil, connection: UUID? = nil, terminal: TerminalSessionID? = nil,
                           attachment: UUID? = nil, generation: UUID? = nil, state: TerminalProcessState? = nil,
                           stopped: Bool? = nil, synced: Bool? = nil, controlling: Bool? = nil, count: Int? = nil) -> TerminalHostError {
        record(cause, operation: operation, role: role, request: request, connection: connection,
               terminal: terminal, attachment: attachment, generation: generation, state: state,
               stopped: stopped, synced: synced, controlling: controlling, count: count)
        return .notRunning
    }
}

// Exhaustive extraction deliberately discards every associated payload except local opaque IDs.
extension HostRequest.Operation {
    var failureContext: (name: StaticString, terminal: TerminalSessionID?, attachment: UUID?) {
        switch self {
        case .hello: ("hello", nil, nil)
        case .deviceAdministration: ("deviceAdministration", nil, nil)
        case .list: ("list", nil, nil)
        case .subscribe: ("subscribe", nil, nil)
        case .cancel: ("cancel", nil, nil)
        case .create: ("create", nil, nil)
        case .createAgentMain: ("createAgentMain", nil, nil)
        case .agentCommand: ("agentCommand", nil, nil)
        case .agentUI: ("agentUI", nil, nil)
        case .createWorktree: ("createWorktree", nil, nil)
        case .worktrees: ("worktrees", nil, nil)
        case .repositorySnapshot: ("repositorySnapshot", nil, nil)
        case .repositoryDiff: ("repositoryDiff", nil, nil)
        case .recover(let id, _, _, _): ("recover", id, nil)
        case .mutation(let id, _): ("mutation", id, nil)
        case .metadata(let id, _): ("metadata", id, nil)
        case .attachWithOpenCodeTabs(let id, _): ("attachWithOpenCodeTabs", id, nil)
        case .watchClaudePermission(let id, let attachment, _): ("watchClaudePermission", id, attachment)
        case .answerClaudePermission(let id, let attachment, _, _, _, _): ("answerClaudePermission", id, attachment)
        case .openCodeTabOperation(let id, let attachment, _, _, _): ("openCodeTabOperation", id, attachment)
        case .openCodeTabsPresentation(let id, let attachment, _, _, _, _): ("openCodeTabsPresentation", id, attachment)
        case .createConversation: ("createConversation", nil, nil)
        case .createPinnedAutomationDraft: ("createPinnedAutomationDraft", nil, nil)
        case .attachConversation(let id, _): ("attachConversation", id, nil)
        case .conversationAction(let id, let attachment, _, _): ("conversationAction", id, attachment)
        case .conversationToolDetail(let id, _, _, _): ("conversationToolDetail", id, nil)
        case .conversationLoadOlder(let id, _): ("conversationLoadOlder", id, nil)
        case .conversationFiles(let id, _): ("conversationFiles", id, nil)
        case .openCodeAutomation: ("openCodeAutomation", nil, nil)
        case .switchSurface(let id, _, let attachment, _): ("switchSurface", id, attachment)
        case .attach(let id): ("attach", id, nil)
        case .detach(let attachment): ("detach", nil, attachment)
        case .focus(let attachment, _): ("focus", nil, attachment)
        case .input(let id, let attachment, _): ("input", id, attachment)
        case .resize(let id, let attachment, _, _): ("resize", id, attachment)
        case .takeControl(let id, let attachment): ("takeControl", id, attachment)
        case .terminate(let id): ("terminate", id, nil)
        case .terminateForQuit: ("terminateForQuit", nil, nil)
        case .forget(let id): ("forget", id, nil)
        case .reviewEndAndForget(let id): ("reviewEndAndForget", id, nil)
        case .endAndForget(let review): ("endAndForget", review.route.current.terminalID, nil)
        case .preview(let id, _): ("preview", id, nil)
        case .appearance: ("appearance", nil, nil)
        case .loadMore: ("loadMore", nil, nil)
        case .stopIfIdle: ("stopIfIdle", nil, nil)
        case .reviewForUpgrade: ("reviewForUpgrade", nil, nil)
        case .endForUpgrade(let plan): ("endForUpgrade", plan.route.current.terminalID, nil)
        case .importForUpgrade: ("importForUpgrade", nil, nil)
        case .upgradeStatus: ("upgradeStatus", nil, nil)
        case .prepareRetirement: ("prepareRetirement", nil, nil)
        case .endForMaintenance(let request): ("endForMaintenance", request.identity.terminal.terminalID, nil)
        case .maintenanceStatus(let identity): ("maintenanceStatus", identity.terminal.terminalID, nil)
        }
    }
}
