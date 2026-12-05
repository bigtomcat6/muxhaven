import Foundation
import MuxHavenCore
@testable import MuxHavenHost
import Testing

@Suite
struct OpenCodeAgentActionGateTests {
    private let root = HarnessSessionID("ses_root")

    @Test func shippedAllowlistAdmitsOnlyReadOnlyActionsOnce() {
        #expect(OpenCodeAgentActionGate.shippedAllowedActions
                == Set(["read", "glob", "grep", "list"]))
        for name in OpenCodeAgentActionGate.shippedAllowedActions {
            #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: name))
                    == .allow(.once))
        }
    }

    @Test func agentAlwaysDecisionIsGatedEvenForSafeRequest() {
        #expect(OpenCodeAgentActionGate.evaluate(
            .replyPermission(id: "per_1", decision: .always, message: nil),
            permission: permission(name: "read", allowAlways: true)
        ) == .gate(.alwaysDecision))
    }

    @Test func agentRejectNeedsNoGrant() {
        #expect(OpenCodeAgentActionGate.evaluate(
            .replyPermission(id: "per_1", decision: .reject, message: "no"),
            permission: permission(name: "bash", body: "rm -rf /")
        ) == .allow(.reject))
    }

    @Test func commandExecutionRequestsAreGated() {
        for name in ["bash", "shell", "command", "exec"] {
            #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: name))
                    == .gate(.commandExecution))
        }
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: "read", body: "bash -c 'echo unsafe'")
        ) == .gate(.commandExecution))
    }

    @Test func fileMutationAndVersionControlAreGated() {
        for name in ["edit", "write", "patch", "delete", "remove", "overwrite"] {
            #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: name))
                    == .gate(.fileMutation))
        }
        #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: "push"))
                == .gate(.versionControl))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: "read", body: "git push origin main")
        ) == .gate(.versionControl))
    }

    @Test func externalAccessAndCostAreGated() {
        #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: "webfetch"))
                == .gate(.externalAccess))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: "read", body: "https://example.invalid")
        ) == .gate(.externalAccess))
        #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: "cost"))
                == .gate(.cost))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: "read", body: "purchase credits")
        ) == .gate(.cost))
    }

    @Test func unknownAndMalformedRequestsAreGated() {
        #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: "fixture"))
                == .gate(.unknownAction))
        #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: "read", body: ""))
                == .gate(.malformedRequest))
        #expect(OpenCodeAgentActionGate.evaluate(once("per_1"), permission: permission(name: "list", body: ""))
                == .allow(.once))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(id: "", name: "read")
        ) == .gate(.malformedRequest))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: "  ")
        ) == .gate(.malformedRequest))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: "read\u{0007}")
        ) == .gate(.malformedRequest))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: String(repeating: "r", count: 300))
        ) == .gate(.malformedRequest))
        #expect(OpenCodeAgentActionGate.evaluate(
            once("per_1"), permission: permission(name: "read", body: String(repeating: "x", count: 8_193))
        ) == .gate(.malformedRequest))
    }

    @Test func actionMustNameTheExactLiveRequest() {
        #expect(OpenCodeAgentActionGate.evaluate(once("per_other"), permission: permission(name: "read"))
                == .gate(.malformedRequest))
    }

    private func once(_ id: String) -> OpenCodeConversationAction {
        .replyPermission(id: id, decision: .once, message: nil)
    }

    private func permission(
        id: String = "per_1",
        name: String,
        body: String = "Sources/File.swift",
        allowAlways: Bool = false
    ) -> OpenCodePendingPermission {
        .init(id: id, sessionID: root, title: name, body: body, allowAlways: allowAlways)
    }
}
