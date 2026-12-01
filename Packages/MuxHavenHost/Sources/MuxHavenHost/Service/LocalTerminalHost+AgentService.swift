import Foundation
import MuxHavenCore

extension LocalTerminalHost {
    package nonisolated func agentControlPerformer(store: SessionStore,
                                                    policy: ManagedHostPolicy?) -> AgentControlPerformer {
        { terminalID, childID, action, operationID in
            let providerAction: OpenCodeConversationAction = switch action {
            case .send(let text): .send(text: text, files: [], requestID: operationID)
            case .answer(let requestID, let values): .replyForm(id: requestID, values: values)
            case .permit(let requestID, let decision):
                .replyPermission(id: requestID, decision: decision == .allow ? .once : .reject, message: nil)
            case .stop: .interrupt
            }
            _ = try await self.performAgentAction(providerAction, for: terminalID, operationID: operationID) {
                try await policy?.validateOwner(recordID: childID, terminalID: terminalID)
                guard let member = try store.agentMember(recordID: childID), member.role == .child,
                      let child = try store.record(id: childID), child.terminal.id == terminalID,
                      child.terminal.surface == .conversation, child.terminal.process.isLive else {
                    throw AgentOrchestrationError.notOwned
                }
                guard try !store.agentTakeover(childID: childID) else {
                    throw AgentOrchestrationError.userInControl
                }
            }
        }
    }
}
