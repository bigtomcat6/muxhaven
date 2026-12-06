import Foundation
import MuxHavenCore

extension PersistentTerminalHost {
    func spawnManagedAgentChild(mainID: SessionRecordID, directory: String, task: String,
                                operationID: UUID, admission: AgentControlAdmission) async throws -> AgentCommandReply {
        guard let policy else { throw AgentOrchestrationError.unsupported }
        let createID = try childOperationID(operationID, phase: "create")
        let dispatchID = try childOperationID(operationID, phase: "first-task")
        if admission == .settled,
           let spawn = try store.agentOperation(operationID), let childID = spawn.childID,
           let dispatch = try store.agentOperation(dispatchID), dispatch.state == .settled,
           dispatch.kind == .send, dispatch.childID == childID, dispatch.mainID == mainID,
           dispatch.intent == (try AgentOrchestrationRuntime.controlIntent(childID: childID, action: .send(text: task))) {
            return .spawned(childID)
        }
        // Only the initial admission can allocate. Retrying an acknowledged create
        // may repair its publication, but an uncertain create cannot spawn again.
        if admission != .execute {
            guard try store.operation(id: createID)?.state == .started else {
                throw AgentOrchestrationError.unavailable
            }
        } else {
            guard try store.operation(id: createID) == nil, conversationCreateOperations[createID] == nil else {
                throw AgentOrchestrationError.unavailable
            }
        }
        let request = OpenCodeConversationRequest(workingDirectory: directory,
            metadata: SessionMetadata(customName: "Agent child"))
        let created = try await createConversation(
            request, operationID: createID, service: nil, agentChildMain: mainID)
        guard let catalogue = try store.operation(id: createID), catalogue.state == .started,
              let original = catalogue.session, let root = original.openCodeConversationSelected,
              original.openCodeConversationTabs == [root], created.recordID == catalogue.recordID,
              created.id == catalogue.terminalID,
              let record = try store.record(id: catalogue.recordID), record.terminal.id == created.id else {
            throw AgentOrchestrationError.unavailable
        }
        if let barrier = agentChildPublicationBarrier {
            try await barrier(catalogue.recordID)
        }
        let childID = try store.settleAgentSpawn(operationID: operationID, mainID: mainID,
                                                 session: record, at: agentNow())
        let intent = try AgentOrchestrationRuntime.controlIntent(childID: childID, action: .send(text: task))
        let before = agentNow()
        switch try store.admitAgentControl(operationID: dispatchID, mainID: mainID, kind: .send,
                                           childID: childID, intent: intent, at: before) {
        case .settled: return .spawned(childID)
        case .outcomeUnknown: throw AgentOrchestrationError.unavailable
        case .execute: break
        }
        // A transport error leaves the ledger unknown; OpenCode does not expose an
        // idempotent prompt POST, so the same spawn never reposts an uncertain task.
        let store = self.store
        do {
            _ = try await local.performAgentAction(.send(text: task, files: [], requestID: dispatchID),
                                                   for: created.id, operationID: dispatchID, requiredRoot: root) {
                try await policy.validateOwner(recordID: childID, terminalID: created.id)
                guard try store.agentChildMain(childID) == mainID,
                      let parent = try store.record(id: mainID), parent.terminal.process.isLive,
                      let target = try store.record(id: childID), target.terminal.id == created.id,
                      target.terminal.surface == .conversation, target.terminal.process.isLive else {
                    throw AgentOrchestrationError.unavailable
                }
                guard try !store.agentTakeover(childID: childID) else {
                    throw AgentOrchestrationError.userInControl
                }
            }
            try store.settleAgentControl(operationID: dispatchID, mainID: mainID, childID: childID, before: before)
            return .spawned(childID)
        } catch let error as AgentOrchestrationError {
            throw error
        } catch {
            throw AgentOrchestrationError.unavailable
        }
    }

    private func childOperationID(_ spawn: UUID, phase: String) throws -> UUID {
        let digest = try AgentOrchestrationRuntime.intent("agent-child/\(phase)/\(spawn.uuidString)")
        let value = digest.prefix(32)
        let sizes = [8, 4, 4, 4, 12]
        var cursor = value.startIndex
        let segments = sizes.map { count in
            let next = value.index(cursor, offsetBy: count)
            defer { cursor = next }
            return value[cursor..<next]
        }
        guard let id = UUID(uuidString: segments.joined(separator: "-")) else {
            throw AgentOrchestrationError.unavailable
        }
        return id
    }
}
