import Foundation
import MuxHavenCore

/// Why the shipped hard gate refused an agent-requested permission decision.
///
/// The reason is deliberately coarse and carries no provider payload. The exact live
/// `OpenCodePendingPermission` accompanies it in `OpenCodeAgentActionError.gated` so the
/// owning Host can persist a durable review highlight without re-reading the provider.
public enum OpenCodeAgentGateReason: String, Codable, Equatable, Sendable {
    /// The caller tried to grant a persistent provider approval. Agent callers may only
    /// answer once; the GUI keeps the separate `allowAlways` contract.
    case alwaysDecision
    /// The live request had no bounded, well-formed identity or description.
    case malformedRequest
    /// The request's action is not one of the shipped read-only allowlisted actions.
    case unknownAction
    /// The request asks to run a command or shell.
    case commandExecution
    /// The request asks to create, change, delete or overwrite files.
    case fileMutation
    /// The request asks to change repository history or remotes.
    case versionControl
    /// The request asks for network, browser or other external access.
    case externalAccess
    /// The request may incur provider or external cost.
    case cost
}

/// Typed refusal or state failure for a credential-scoped agent action. Gate failures
/// retain the exact live permission that was examined.
public enum OpenCodeAgentActionError: Error, Equatable, Sendable {
    case gated(permission: OpenCodePendingPermission, reason: OpenCodeAgentGateReason)
    case stalePermission(requestID: String)
    case staleForm(requestID: String)
    case requestSessionMismatch(String)
    case noSelectedSession
    case foreignSession
    case unsupportedForm
    case operationInFlight
    case operationMismatch
    case notRunning
}

/// Successful agent action result. A permission reply returns the exact request it
/// answered so the owning Host can correlate the result with its durable ledger.
public enum OpenCodeAgentActionResult: Equatable, Sendable {
    case applied
    case permissionApplied(OpenCodePendingPermission)
}

/// The shipped conservative permission policy for non-UI agent callers.
///
/// This is intentionally an exact allowlist, not a broad heuristic approval engine.
/// Only read-only listing and reading tools are eligible, and only a `.once` decision
/// can grant them. Everything else, including an unknown provider action or an
/// allowlisted label carrying shell/mutation/external/cost content, stays gated for a
/// human decision in the existing GUI permission path.
enum OpenCodeAgentActionGate {
    /// Changing this list is a security decision. It must remain read-only OpenCode
    /// tool actions; do not add shell, edit, web, task, skill, question or cost tools.
    static let shippedAllowedActions: Set<String> = ["read", "glob", "grep", "list"]

    enum Decision: Equatable {
        case allow(OpenCodePermissionDecision)
        case gate(OpenCodeAgentGateReason)
    }

    static func evaluate(
        _ action: OpenCodeConversationAction,
        permission: OpenCodePendingPermission
    ) -> Decision {
        guard case .replyPermission(let id, let decision, _) = action,
              id == permission.id else {
            return .gate(.malformedRequest)
        }
        if decision == .always { return .gate(.alwaysDecision) }
        // A rejection grants nothing, so it needs no content allowlist, but it still
        // names this exact live request and is delivered as `.reject` only.
        if decision == .reject { return .allow(.reject) }

        guard isWellFormed(permission) else { return .gate(.malformedRequest) }
        let name = permission.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let reason = unsafeActionReason(name) { return .gate(reason) }
        guard shippedAllowedActions.contains(name) else { return .gate(.unknownAction) }
        let body = permission.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty, name != "list" { return .gate(.malformedRequest) }
        if let reason = unsafeContentReason(body) { return .gate(reason) }
        // Agent callers only ever get a single-use grant.
        return .allow(.once)
    }

    private static func isWellFormed(_ permission: OpenCodePendingPermission) -> Bool {
        let title = permission.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !permission.id.isEmpty, permission.id.utf8.count <= 512,
              !permission.sessionID.rawValue.isEmpty, !title.isEmpty,
              title.utf8.count <= 256, permission.body.utf8.count <= 8_192 else {
            return false
        }
        guard !title.unicodeScalars.contains(where: {
            $0.value < 0x20 || (0x7F...0x9F).contains($0.value)
        }) else { return false }
        return !permission.body.unicodeScalars.contains(where: {
            ($0.value < 0x20 && $0.value != 0x09 && $0.value != 0x0A)
                || (0x7F...0x9F).contains($0.value)
        })
    }

    private static func unsafeActionReason(_ name: String) -> OpenCodeAgentGateReason? {
        let tokens = tokens(in: name)
        if !tokens.isDisjoint(with: commandTokens) { return .commandExecution }
        if !tokens.isDisjoint(with: mutationTokens) { return .fileMutation }
        if !tokens.isDisjoint(with: versionControlTokens) { return .versionControl }
        if !tokens.isDisjoint(with: externalTokens) { return .externalAccess }
        if !tokens.isDisjoint(with: costTokens) { return .cost }
        return nil
    }

    private static func unsafeContentReason(_ body: String) -> OpenCodeAgentGateReason? {
        let lowered = body.lowercased()
        // Command composition or redirection in a supposedly read-only request is
        // never admitted. This also covers shell syntax hidden behind an allowlisted
        // action label.
        if ["&&", "||", ";", "|", "$(", "`", ">", "<"]
            .contains(where: lowered.contains) {
            return .commandExecution
        }
        if lowered.contains("http://") || lowered.contains("https://") {
            return .externalAccess
        }
        let values = tokens(in: lowered)
        if !values.isDisjoint(with: commandTokens) { return .commandExecution }
        if !values.isDisjoint(with: mutationTokens) { return .fileMutation }
        if !values.isDisjoint(with: versionControlTokens) { return .versionControl }
        if !values.isDisjoint(with: externalTokens) { return .externalAccess }
        if !values.isDisjoint(with: costTokens) { return .cost }
        return nil
    }

    private static func tokens(in value: String) -> Set<String> {
        Set(value.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private static let commandTokens: Set<String> = [
        "bash", "shell", "sh", "zsh", "fish", "command", "commands", "exec",
        "execute", "execute_bash", "spawn", "terminal", "pty", "sudo", "su",
        "eval", "source", "script", "subprocess"
    ]
    private static let mutationTokens: Set<String> = [
        "edit", "write", "patch", "apply_patch", "delete", "remove", "rm", "mv",
        "cp", "truncate", "overwrite", "mkdir", "touch", "chmod", "chown",
        "create", "writefile", "write_file", "deletefile", "delete_file"
    ]
    private static let versionControlTokens: Set<String> = [
        "push", "commit", "merge", "rebase", "reset", "checkout", "tag", "remote",
        "fetch", "pull", "branch"
    ]
    private static let externalTokens: Set<String> = [
        "webfetch", "websearch", "fetch", "http", "https", "url", "curl", "wget",
        "ssh", "scp", "rsync", "network", "browser", "net"
    ]
    private static let costTokens: Set<String> = [
        "cost", "costs", "billing", "payment", "purchase", "charge", "spend",
        "price", "pricing", "subscription"
    ]
}
