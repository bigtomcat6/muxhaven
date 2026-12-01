import Foundation
import MuxHavenCore
import MuxHavenIngress

extension PersistentTerminalHost {
    // MARK: - Host main launch

    public func createAgentMain(_ request: AgentMainLaunchRequest,
                                operationID: UUID) async throws -> TerminalSession {
        guard agentOrchestrationRevision != nil, agentLaunchAdapter != nil else {
            throw AgentOrchestrationError.unsupported
        }
        guard HostDirectoryStore.isSafeDirectory(request.workingDirectory) else {
            throw AgentOrchestrationError.invalidRequest
        }
        if let firstPrompt = request.firstPrompt {
            guard !firstPrompt.utf8.contains(0) else { throw AgentOrchestrationError.invalidRequest }
        }
        pruneAgentCreateOperations()
        if let existing = agentCreateOperations[operationID] {
            return try await existing.value
        }
        let task = Task { try await self.performCreateAgentMain(request, operationID: operationID) }
        agentCreateOperations[operationID] = task
        agentCreateOperationDates[operationID] = agentNow()
        do {
            return try await task.value
        } catch {
            agentCreateOperations.removeValue(forKey: operationID)
            agentCreateOperationDates.removeValue(forKey: operationID)
            throw error
        }
    }

    private func performCreateAgentMain(_ request: AgentMainLaunchRequest,
                                        operationID: UUID) async throws -> TerminalSession {
        let intent = try AgentOrchestrationRuntime.mainIntent(request)
        let existing = try store.agentOperation(operationID)
        if let existing {
            guard existing.kind == .createMain, existing.intent == intent else {
                throw AgentOrchestrationError.invalidRequest
            }
            switch existing.state {
            case .settled, .started:
                return try await resolveAgentMain(existing)
            case .unknown:
                return try await repairAgentMainWithoutRelaunch(existing)
            case .reserved:
                break
            }
        } else if let catalogue = try store.operation(id: operationID) {
            // A catalogue intent exists without the owning agent row. It is
            // never permission to start another main.
            _ = catalogue
            throw AgentOrchestrationError.unavailable
        }

        guard let socket = agentSocketURL else { throw AgentOrchestrationError.unsupported }
        let credential = agentCredentialGenerator()
        let hash = try AgentOrchestrationRuntime.credentialHash(credential)
        let revision = (existing?.credentialRevision ?? 0) + 1
        _ = try store.beginAgentMain(operationID: operationID, intent: intent,
                                     credentialHash: hash, credentialRevision: revision,
                                     generation: generation, at: agentNow())
        let launch = ClaudeAgentOrchestrationLaunch(
            credential: credential, socket: socket, helperExecutable: agentHelperExecutable)
        let spec = AgentOrchestrationRuntime.mainSpec(request)
        // Cross the dispatch boundary only once. An expired or crashed retry
        // repairs an exact catalogue-started attempt; it never launches again.
        try store.failAgentOperation(operationID, state: .unknown, at: agentNow())
        do {
            let session = try await createAgentTerminal(spec, operationID: operationID,
                                                        launch: .main(launch))
            guard let mainID = session.recordID,
                  let record = try store.record(id: mainID) else {
                throw AgentOrchestrationError.unavailable
            }
            _ = try store.settleAgentMain(operationID: operationID, mainID: mainID,
                                          session: record, generation: generation, at: agentNow())
            return record.terminal
        } catch let error as AgentOrchestrationError {
            try? store.failAgentOperation(operationID, at: agentNow())
            throw error
        } catch {
            try? store.failAgentOperation(operationID, at: agentNow())
            throw error
        }
    }

    private func resolveAgentMain(_ operation: AgentOperationRow) async throws -> TerminalSession {
        let mainID: SessionRecordID
        if let recorded = operation.mainID {
            mainID = recorded
        } else if let catalogue = try store.operation(id: operation.operationID) {
            mainID = catalogue.recordID
        } else {
            throw AgentOrchestrationError.unavailable
        }
        guard let record = try store.record(id: mainID) else {
            throw AgentOrchestrationError.unavailable
        }
        if operation.state == .started {
            _ = try store.settleAgentMain(operationID: operation.operationID, mainID: mainID,
                                          session: record, generation: generation, at: agentNow())
        }
        return record.terminal
    }

    /// A catalogue-started attempt can be rebound to its stable record without
    /// launching again. Anything short of that exact proof is uncertain.
    private func repairAgentMainWithoutRelaunch(_ operation: AgentOperationRow) async throws -> TerminalSession {
        guard let catalogue = try store.operation(id: operation.operationID),
              catalogue.state == .started,
              let record = try store.record(id: catalogue.recordID) else {
            throw AgentOrchestrationError.unavailable
        }
        _ = try store.settleAgentMain(operationID: operation.operationID,
                                      mainID: catalogue.recordID, session: record,
                                      generation: generation, at: agentNow())
        return record.terminal
    }

    /// Uses the existing managed operation/identity path so a lost reply joins
    /// the same attempt instead of spawning a second one.
    private func createAgentTerminal(_ spec: TerminalLaunchSpec, operationID: UUID,
                                     launch: HostAgentLaunch) async throws -> TerminalSession {
        if policy != nil {
            return try await managedCreate(spec, operationID: operationID, agentLaunch: launch)
        }
        return try await spawn(spec, replacing: nil, reserved: nil, agentLaunch: launch)
    }

    private func pruneAgentCreateOperations() {
        let cutoff = agentNow().addingTimeInterval(-120)
        for (id, date) in agentCreateOperationDates where date < cutoff {
            agentCreateOperations.removeValue(forKey: id)
            agentCreateOperationDates.removeValue(forKey: id)
        }
    }

    // MARK: - Scoped commands

    public func agentCommand(_ command: AgentCommand, credential: String,
                             operationID: UUID) async throws -> AgentCommandReply {
        guard agentOrchestrationRevision != nil else {
            throw AgentOrchestrationError.unsupported
        }
        let family = try authenticatedAgentMain(credential)
        switch command {
        case .spawn(let directory, let task):
            return try await spawnAgentChild(mainID: family.mainID, directory: directory,
                                             task: task, operationID: operationID)
        case .send(let child, let text):
            return try await performAgentControl(
                family: family, childID: child, operationID: operationID,
                action: .send(text: text), resolution: "control")
        case .answer(let child, let requestID, let values):
            return try await performAgentControl(
                family: family, childID: child, operationID: operationID,
                action: .answer(requestID: requestID, values: values), resolution: "control")
        case .permit(let child, let requestID, let decision):
            return try await performAgentControl(
                family: family, childID: child, operationID: operationID,
                action: .permit(requestID: requestID, decision: decision),
                resolution: "control")
        case .stop(let child):
            return try await performAgentControl(
                family: family, childID: child, operationID: operationID,
                action: .stop, resolution: "control")
        case .list:
            let members = try store.agentChildren(mainID: family.mainID)
            return .children(try members.map { try agentChildStatus($0) })
        case .status(let child):
            let member = try ownedChild(child, family: family)
            try store.resolveAgentMemberEvents(
                mainID: family.mainID, childID: child, before: agentNow(),
                resolution: "status", at: agentNow())
            return .status(try agentChildStatus(member))
        case .wait(let timeoutMilliseconds):
            return try await waitForAgentEvent(mainID: family.mainID, operationID: operationID,
                                               timeoutMilliseconds: timeoutMilliseconds)
        case .acknowledgeEvent(let eventID, let claimID):
            guard try store.acknowledgeAgentEvent(
                mainID: family.mainID, eventID: eventID, claimID: claimID,
                at: agentNow()) else {
                throw AgentOrchestrationError.invalidRequest
            }
            return .accepted
        case .notifyUser(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= AgentOrchestrationRuntime.maximumTextBytes else {
                throw AgentOrchestrationError.invalidRequest
            }
            _ = try store.insertAgentNotice(
                mainID: family.mainID, childID: nil, kind: .userRequested,
                message: trimmed, at: agentNow())
            return .accepted
        }
    }

    private func authenticatedAgentMain(_ credential: String) throws -> AgentFamilyRow {
        let hash = try AgentOrchestrationRuntime.credentialHash(credential)
        guard let family = try store.agentFamily(forCredentialHash: hash, generation: generation),
              let member = try store.agentMember(recordID: family.mainID),
              member.role == .main else {
            throw AgentOrchestrationError.invalidCredential
        }
        guard let record = try store.record(id: family.mainID),
              record.generation == generation, record.terminal.process.isLive else {
            invalidateAgentMainCredential(family.mainID)
            throw AgentOrchestrationError.invalidCredential
        }
        guard !pendingInitialPublication.contains(record.terminal.id) else {
            throw AgentOrchestrationError.invalidCredential
        }
        return family
    }

    private func invalidateAgentMainCredential(_ mainID: SessionRecordID) {
        // The credential is already unusable once the main is not live or the
        // family is missing. A failed digest write cannot grant access.
        do {
            let hash = try AgentOrchestrationRuntime.credentialHash(agentCredentialGenerator())
            try store.rotateAgentCredential(mainID: mainID, hash: hash,
                                            generation: generation, at: agentNow())
        } catch {
            // Rotation is cleanup for a credential that must no longer work.
        }
    }

    private func ownedChild(_ childID: SessionRecordID,
                            family: AgentFamilyRow) throws -> AgentMemberRow {
        guard let member = try store.agentMember(recordID: childID),
              member.role == .child, member.mainID == family.mainID else {
            throw AgentOrchestrationError.notOwned
        }
        guard let record = try store.record(id: childID), record.terminal.process.isLive else {
            throw AgentOrchestrationError.unavailable
        }
        return member
    }

    private func spawnAgentChild(mainID: SessionRecordID, directory: String, task: String,
                                  operationID: UUID) async throws -> AgentCommandReply {
        guard HostDirectoryStore.isSafeDirectory(directory),
              !task.isEmpty, !task.utf8.contains(0),
              task.utf8.count <= AgentOrchestrationRuntime.maximumTextBytes else {
            throw AgentOrchestrationError.invalidRequest
        }
        let intent = try AgentOrchestrationRuntime.spawnIntent(
            mainID: mainID, directory: directory, task: task)
        let admission = try store.beginAgentSpawn(operationID: operationID, mainID: mainID,
                                                  intent: intent, at: agentNow())
        if policy != nil {
            return try await spawnManagedAgentChild(mainID: mainID, directory: directory, task: task,
                                                    operationID: operationID, admission: admission)
        }
        // Only the injected, policy-less Host fixture has an agent schema without
        // a managed directory. Production never uses the Claude adapter for children.
        switch admission {
        case .settled:
            guard let operation = try store.agentOperation(operationID),
                  let childID = operation.childID else {
                throw AgentOrchestrationError.unavailable
            }
            return .spawned(childID)
        case .outcomeUnknown:
            return try repairAgentSpawnWithoutRelaunch(mainID: mainID, operationID: operationID)
        case .execute:
            break
        }
        let spec = AgentOrchestrationRuntime.childSpec(directory: directory, task: task)
        do {
            let session = try await createAgentTerminal(spec, operationID: operationID, launch: .child)
            guard let recordID = session.recordID,
                  let record = try store.record(id: recordID) else {
                throw AgentOrchestrationError.unavailable
            }
            let childID = try store.settleAgentSpawn(
                operationID: operationID, mainID: mainID, session: record, at: agentNow())
            return .spawned(childID)
        } catch let error as AgentOrchestrationError {
            throw error
        } catch {
            throw error
        }
    }

    private func repairAgentSpawnWithoutRelaunch(mainID: SessionRecordID,
                                                 operationID: UUID) throws -> AgentCommandReply {
        guard let catalogue = try store.operation(id: operationID),
              catalogue.state == .started,
              let record = try store.record(id: catalogue.recordID) else {
            throw AgentOrchestrationError.unavailable
        }
        let childID = try store.settleAgentSpawn(
            operationID: operationID, mainID: mainID, session: record, at: agentNow())
        return .spawned(childID)
    }

    private func performAgentControl(family: AgentFamilyRow, childID: SessionRecordID,
                                     operationID: UUID, action: AgentControlAction,
                                     resolution: String) async throws -> AgentCommandReply {
        _ = try ownedChild(childID, family: family)
        if try store.agentTakeover(childID: childID) {
            throw AgentOrchestrationError.userInControl
        }
        guard let record = try store.record(id: childID),
              record.generation == generation, record.terminal.process.isLive else {
            throw AgentOrchestrationError.unavailable
        }
        let intent = try AgentOrchestrationRuntime.controlIntent(childID: childID, action: action)
        let kind: AgentOperationKind
        switch action {
        case .send: kind = .send
        case .answer: kind = .answer
        case .permit: kind = .permit
        case .stop: kind = .stop
        }
        if let previous = try store.agentOperation(operationID), previous.state == .settled {
            guard previous.kind == kind, previous.mainID == family.mainID,
                  previous.childID == childID, previous.intent == intent else {
                throw AgentOrchestrationError.invalidRequest
            }
            return .accepted
        }
        let binding: AgentPermissionBinding?
        if case .permit(let requestID, _) = action {
            let matches = try store.agentPendingPermissions(childID: childID, terminalID: record.terminal.id,
                                                            generation: generation).filter { $0.id == requestID }
            guard matches.count == 1, policy == nil || matches[0].binding != nil else {
                throw AgentOrchestrationError.approvalRequired
            }
            binding = matches[0].binding
        } else { binding = nil }
        switch try store.admitAgentControl(operationID: operationID, mainID: family.mainID,
                                           kind: kind, childID: childID, intent: intent,
                                           at: agentNow()) {
        case .settled:
            return .accepted
        case .outcomeUnknown:
            throw AgentOrchestrationError.unavailable
        case .execute:
            break
        }
        guard let performer = agentControlPerformer else {
            throw AgentOrchestrationError.unsupported
        }
        let startedAt = agentNow()
        do {
            if let binding, let policy, case .permit(let id, let decision) = action {
                let store = self.store
                let key = OpenCodeAttentionKey(bridgeID: binding.bridgeID, kind: .permission,
                                               requestID: id, sessionID: binding.session)
                _ = try await local.performAgentAction(
                    .replyPermission(id: id, decision: decision == .allow ? .once : .reject, message: nil),
                    for: binding.terminalID, operationID: operationID,
                    requiredRoot: binding.root, requiredPermission: key
                ) {
                    try await policy.validateOwner(recordID: childID, terminalID: binding.terminalID)
                    guard try store.agentChildMain(childID) == family.mainID,
                          let current = try store.record(id: childID),
                          current.generation == binding.generation, current.terminal.id == binding.terminalID,
                          current.terminal.process.isLive else { throw AgentOrchestrationError.notOwned }
                    guard try !store.agentTakeover(childID: childID) else {
                        throw AgentOrchestrationError.userInControl
                    }
                    let matches = try store.agentPendingPermissions(childID: childID, terminalID: binding.terminalID,
                                                                    generation: binding.generation).filter { $0.id == id }
                    guard matches.count == 1, matches[0].binding == binding else {
                        throw AgentOrchestrationError.approvalRequired
                    }
                }
            } else {
                try await performer(record.terminal.id, childID, action, operationID)
            }
            try store.settleAgentControl(operationID: operationID, mainID: family.mainID,
                                         childID: childID, before: startedAt)
            if policy == nil, case .permit(let requestID, _) = action {
                try store.resolveAgentPermission(childID: childID, requestID: requestID,
                                                 resolution: resolution, at: agentNow())
            }
            return .accepted
        } catch let error as AgentOrchestrationError {
            throw error
        } catch let error as OpenCodeAgentActionError {
            switch error {
            case .gated, .stalePermission:
                throw AgentOrchestrationError.approvalRequired
            default:
                throw AgentOrchestrationError.unavailable
            }
        } catch {
            throw AgentOrchestrationError.unavailable
        }
    }

    private func waitForAgentEvent(mainID: SessionRecordID, operationID: UUID,
                                   timeoutMilliseconds: Int) async throws -> AgentCommandReply {
        let bounded = max(0, min(timeoutMilliseconds, 30_000))
        // Wall-clock deadline: the injected observation time may be frozen in
        // tests and must not control how long the caller actually blocks.
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(bounded)
        while true {
            if let stored = try store.claimAgentEvent(
                mainID: mainID, operationID: operationID, lease: 30,
                at: agentNow()) {
                return .event(stored.event)
            }
            if clock.now >= deadline || Task.isCancelled { return .timedOut }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - UI projection

    public func agentUI(_ request: AgentUIRequest) async throws -> AgentFamilySnapshot {
        guard store.supportsAgentOrchestration else {
            throw AgentOrchestrationError.unsupported
        }
        switch request {
        case .snapshot:
            return try agentSnapshot()
        case .returnControl(let child):
            guard let member = try store.agentMember(recordID: child),
                  member.role == .child else {
                throw AgentOrchestrationError.invalidRequest
            }
            try store.setAgentTakeover(childID: child, mainID: member.mainID,
                                       takeover: false, at: agentNow())
            return try agentSnapshot()
        case .acknowledgeNotice(let id):
            try store.resolveAgentNotice(id: id, resolution: "dismissed", at: agentNow())
            return try agentSnapshot()
        }
    }

    private func agentSnapshot() throws -> AgentFamilySnapshot {
        let now = agentNow()
        let families = try store.agentFamilies()
        let children = try families.flatMap { family -> [AgentChildStatus] in
            try store.agentChildren(mainID: family.mainID).map { try agentChildStatus($0, at: now) }
        }
        let notices = try store.agentNotices(at: now).map { row in
            AgentNotice(id: row.id, parentID: row.mainID, childID: row.childID,
                        kind: row.kind, message: row.message, requestID: row.requestID,
                        createdAt: row.createdAt)
        }
        return AgentFamilySnapshot(mainIDs: families.map(\.mainID),
                                   children: children, notices: notices)
    }

    private func agentChildStatus(_ member: AgentMemberRow, at now: Date? = nil) throws -> AgentChildStatus {
        let record = try store.record(id: member.recordID)
        let notices = try store.agentNotices(mainID: member.mainID, at: now ?? agentNow())
            .filter { $0.childID == member.recordID }
        let events = try store.agentEvents(mainID: member.mainID).filter {
            $0.event.childID == member.recordID
        }
        let approval: String?
        if let record, record.generation == generation, record.terminal.process.isLive {
            approval = try store.agentPendingPermissions(childID: member.recordID, terminalID: record.terminal.id,
                                                         generation: generation).first?.id
        } else { approval = nil }
        return AgentChildStatus(
            parentID: member.mainID,
            childID: member.recordID,
            terminalID: record?.terminal.id,
            title: member.title,
            activity: record?.terminal.activity?.status.agent,
            lastTurnResult: record?.terminal.activity?.status.lastTurnResult,
            isActive: record?.terminal.process.isLive ?? false,
            isUserControlled: try store.agentTakeover(childID: member.recordID),
            pendingApprovalID: approval,
            latestUpdate: events.last?.event.detail,
            recentMessages: [],
            pendingRequestDescriptions: notices.map(\.message),
            changedFiles: [])
    }
}
